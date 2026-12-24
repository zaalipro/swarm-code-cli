defmodule SwarmCodeCLI.Release.SessionsE2ETest do
  @moduledoc """
  The /sessions page end to end, with nothing fake on the wire: a fixture database, the
  persisted backend, its Unix socket, the terminal's own transport and codec, and the
  real session runtime driven by keys. What the page shows is read from its state, what
  it did from the database.
  """
  use ExUnit.Case, async: false
  import Ecto.Query

  alias SwarmCode.Daemon.Service.PersistedBackend, as: Backend
  alias SwarmCode.Daemon.Service.SessionSelection
  alias SwarmCode.Domain.{Cache, Conversations, Repo, UIState}
  alias SwarmCode.Domain.Conversations.{Conversation, Message, Node, Run}
  alias SwarmCodeCLI.UI.{Capabilities, Init, SessionRuntime, Sessions, Size}
  alias SwarmCodeCLI.UI.DataSource
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns

  @moduletag timeout: 120_000
  @size %Size{columns: 140, rows: 40}

  setup do
    base = Path.join(System.tmp_dir!(), "sessions-e2e-#{System.unique_integer([:positive])}")
    config = Path.join(base, "config")

    for dir <- [config, Path.join(base, "downloads"), Path.join(base, "sock")],
        do: File.mkdir_p!(dir)

    for dir <- [base, config, Path.join(base, "sock")], do: File.chmod!(dir, 0o700)

    prior = Application.get_env(:swarm_code_daemon, :domain_config_dir)
    Application.put_env(:swarm_code_daemon, :domain_config_dir, config)
    Application.put_env(:swarm_code_daemon, :export_dir, Path.join(base, "downloads"))

    on_exit(fn ->
      Cache.clear()
      Application.delete_env(:swarm_code_daemon, :export_dir)

      if prior,
        do: Application.put_env(:swarm_code_daemon, :domain_config_dir, prior),
        else: Application.delete_env(:swarm_code_daemon, :domain_config_dir)

      File.rm_rf!(base)
    end)

    start_supervised!(
      {Repo,
       database: Path.join(base, "fixture.db"),
       domain_fixture: true,
       pool_size: 1,
       journal_mode: :wal,
       log: false}
    )

    Ecto.Migrator.run(
      Repo,
      Application.app_dir(:swarm_code_daemon, "priv/domain_repo/migrations"),
      :up,
      all: true,
      log: false
    )

    Cache.clear()
    unless Process.whereis(UIState), do: start_supervised!(UIState)

    here = root!(base, "shop")
    there = root!(base, "notes")
    elsewhere = session!(there, "Elsewhere", 50)
    for n <- 1..70, do: session!(here, "Session #{n}", 100 + n)
    login = session!(here, "Fix login bug", 3)
    parser = session!(here, "Parser", 2)
    open = session!(here, "Open one", 1)

    Map.merge(start!(base, here), %{
      base: base,
      elsewhere: elsewhere,
      login: login,
      parser: parser,
      open: open
    })
  end

  defp root!(base, name) do
    path = Path.join(base, name)
    File.mkdir_p!(path)
    {:ok, real} = SwarmCode.Domain.Tools.Path.real_path(path)
    real
  end

  # A session of the project at `root`, last used `minutes` ago.
  defp session!(root, title, minutes) do
    {:ok, %{conversation: %{id: id}}} = SessionSelection.open(root, conversation: :new)
    text = "please: " <> title
    {:ok, _} = Conversations.create_message(%{conversation_id: id, role: "user", content: text})

    Repo.update_all(from(c in Conversation, where: c.id == ^id),
      set: [title: title, updated_at: DateTime.add(DateTime.utc_now(), -minutes * 60, :second)]
    )

    id
  end

  # As `PersistedSession.run_ui/3` starts them.
  defp start!(base, root) do
    {:ok, session} = SessionSelection.open(root, conversation: :latest)
    epoch = Ecto.UUID.generate()
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    path = Path.join([base, "sock", "s"])

    backend =
      start_supervised!(
        {Backend,
         mode: :persisted,
         repo: Repo,
         project_root: root,
         project_id: session.project.id,
         conversation_id: session.conversation.id,
         source_epoch: epoch}
      )

    start_supervised!(
      {SwarmCode.Daemon.Service,
       socket_path: path, nonce: nonce, source_epoch: epoch, backend: backend}
    )

    client =
      start_supervised!(
        {DataSource.Daemon, socket_path: path, nonce: nonce, source_epoch: epoch, timeout: 30_000}
      )

    caps = %Capabilities{size: @size, full_screen?: true}

    init = %Init{
      focus: "composer",
      size: @size,
      capabilities: caps,
      source_epoch: epoch,
      destination: {:conversation, session.conversation.id},
      now: System.system_time(:millisecond),
      launch_facts: %{cli_version: "1.0.0", project_root: root, home: base}
    }

    runtime =
      start_supervised!({SessionRuntime, init: init, data_source: client, frame_ms: 60_000})

    {:ok, _slot} = SessionRuntime.register_terminal(runtime, self(), 1, caps)
    until(runtime, &is_map(&1.read_model.snapshots[:workspace]))
    %{backend: backend, runtime: runtime}
  end

  # Polls the state until `check` holds; each poll is a call, nothing sleeps.
  defp until(runtime, check, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 15_000
    ui = SessionRuntime.snapshot(runtime)

    cond do
      check.(ui) ->
        ui

      System.monotonic_time(:millisecond) > deadline ->
        flunk("never; the screen is:\n" <> words(ui))

      true ->
        until(runtime, check, deadline)
    end
  end

  defp type(c, text) do
    for letter <- String.graphemes(text),
        do: :ok = SessionRuntime.input(c.runtime, {:text_fragment, :press, letter, []})
  end

  defp key(c, key, mods \\ []),
    do: :ok = SessionRuntime.input(c.runtime, {:key, :press, key, mods})

  # The screen as it is painted.
  defp words(ui), do: SwarmCodeCLI.Cli020EHelpers.screen_text(ui)

  defp page!(c) do
    type(c, "/sessions")
    key(c, :enter)
    until(c.runtime, &(&1.sessions != nil and Sessions.selected(&1.sessions) != nil))
  end

  defp title(ui), do: ui.sessions && (Sessions.selected(ui.sessions) || %{title: nil}).title
  defp stored(id), do: Repo.get(Conversation, id)
  defp says(text), do: &(words(&1) =~ text)

  test "rename, pin, search, archive, bring back, fork, export and delete", c do
    ui = page!(c)
    assert title(ui) == "Open one"
    assert words(ui) =~ "This project"

    # The preview comes once the selection rests.
    key(c, :down)
    until(c.runtime, says("please: Parser"))

    type(c, "r")
    key(c, :backspace)
    type(c, "s")
    key(c, :enter)
    until(c.runtime, says("Renamed to “Parses”"))
    assert stored(c.parser).title == "Parses"

    type(c, "p")
    until(c.runtime, says("Pinned “Parses”"))
    assert stored(c.parser).pinned_at

    # The search reads the user's messages of the whole tab.
    type(c, "/")
    type(c, "please: fix login")
    ui = until(c.runtime, &(title(&1) == "Fix login bug"))
    assert ui.sessions.selected == c.login
    key(c, :enter)
    type(c, "a")
    until(c.runtime, says("Archived “Fix login bug”"))
    assert stored(c.login).archived_at

    key(c, :escape)
    key(c, :tab)
    until(c.runtime, &(title(&1) == "Fix login bug"))
    type(c, "a")
    until(c.runtime, says("Brought back “Fix login bug”"))
    assert stored(c.login).archived_at == nil

    key(c, :tab)
    until(c.runtime, says("Elsewhere"))
    key(c, :tab)
    until(c.runtime, &(title(&1) == "Parses"))
    type(c, "f")
    until(c.runtime, says("Forked “Parses”"))
    ui = until(c.runtime, says("Fork: Parses"))
    # The terminal stays in the session it shows.
    assert ui.destination == {:conversation, c.open}

    type(c, "e")
    until(c.runtime, says("Exported"))
    assert [file] = File.ls!(Path.join(c.base, "downloads"))
    assert File.read!(Path.join([c.base, "downloads", file])) =~ "please: Parser"
  end

  test "a delete asks with the session's numbers, and a marked set is told what was left", c do
    page!(c)
    key(c, :down)
    until(c.runtime, &(title(&1) == "Parser"))
    type(c, "d")
    until(c.runtime, says("0 runs, 1 message and the saved"))
    type(c, "y")
    until(c.runtime, says("Deleted “Parser”"))
    assert stored(c.parser) == nil
    until(c.runtime, &(title(&1) == "Fix login bug"))

    {:ok, _} = Conversations.append_queued(c.login, "later")
    type(c, " ")
    type(c, " ")
    type(c, "d")
    until(c.runtime, says("Delete 2 sessions?"))
    type(c, "y")
    until(c.runtime, says("Deleted 1. 1 was skipped: it has queued messages."))
    assert stored(c.login)
    # Nobody but this page left: the session went on.
    assert Process.alive?(c.backend)
  end

  test "the list goes on past its first page, and opening one closes the page", c do
    page!(c)
    key(c, :end)
    until(c.runtime, &(length(Sessions.rows(&1.sessions)) == 73))
    key(c, :end)
    until(c.runtime, &(title(&1) == "Session 70"))
    key(c, :enter)
    ui = until(c.runtime, &(&1.sessions == nil and &1.destination != {:conversation, c.open}))
    {:conversation, opened} = ui.destination
    assert stored(opened).title == "Session 70"
    until(c.runtime, says("please: Session 70"))
  end

  # A turn of `count` steps, one a second, in the session `id`.
  defp long_turn!(id, count, start \\ ~U[2026-01-01 00:00:00.000000Z]) do
    at = &DateTime.add(start, &1, :second)
    stamps = &[inserted_at: at.(&1), updated_at: at.(&1)]
    run = struct!(%Run{conversation_id: id, kind: "chat", status: "done"}, stamps.(0))
    run = Repo.insert!(%{run | started_at: at.(0), finished_at: at.(count)})

    for {role, n} <- [{"user", 1}, {"assistant", 2}] do
      message = %Message{conversation_id: id, run_id: run.id, role: role, position: 1_000 + n}
      Repo.insert!(struct!(%{message | content: "the #{role}'s words"}, stamps.(n)))
    end

    for n <- 1..count do
      node = %Node{run_id: run.id, kind: "op", op_type: "read_file", name: "read_file"}
      node = %{node | title: "step #{n}.", status: "done", result: "ok", position: n}
      Repo.insert!(struct!(node, stamps.(2 + n)))
    end
  end

  test "a long session opens at its newest rows, and paging up reads the older ones", c do
    long_turn!(c.parser, 300)
    page!(c)
    key(c, :down)
    until(c.runtime, &(title(&1) == "Parser"))
    key(c, :enter)

    ui = until(c.runtime, says("300. "))
    assert map_size(ui.read_model.transcript) == 200
    texts = &Enum.map(Turns.order(&1), fn id -> &1.read_model.transcript[id].text end)
    assert ["the user's words", "the assistant's words" | _] = texts.(ui)

    refute Enum.any?(
             Map.values(ui.read_model.transcript),
             &(&1.tool && &1.tool.title == "step 90.")
           )

    ui = page_up(c, ui)
    # Everything is there once, in its order, under the question.
    titles = for id <- Turns.order(ui), tool = ui.read_model.transcript[id].tool, do: tool.title
    assert titles == for(n <- 1..300, do: "step #{n}.")
    assert ["the user's words", "the assistant's words" | _] = texts.(ui)
    assert ui.watches.workspace.status == :ready
  end

  # Presses PgUp to the first row on hand, and waits for the ones before it.
  defp page_up(c, ui, left \\ 200) do
    cond do
      ui.pages.workspace.status == :loading_before or map_size(ui.read_model.transcript) > 200 ->
        until(c.runtime, &(map_size(&1.read_model.transcript) > 200))

      left == 0 ->
        flunk("no older rows were asked for; the screen is:\n" <> words(ui))

      true ->
        key(c, :page_up)
        page_up(c, SessionRuntime.snapshot(c.runtime), left - 1)
    end
  end

  test "a rewind in a fork leaves only what came before, older pages included", c do
    for n <- 1..239 do
      role = if rem(n, 2) == 1, do: "assistant", else: "user"

      message = %{
        conversation_id: c.parser,
        role: role,
        content: "message #{n}.",
        position: n + 1
      }

      {:ok, _} = Conversations.create_message(message)
    end

    {:ok, fork} = Conversations.fork(stored(c.parser), 1_000)
    long_turn!(fork.id, 100, DateTime.add(DateTime.utc_now(), 60, :second))
    page!(c)
    key(c, :up)
    until(c.runtime, &(title(&1) == "Fork: Parser"))
    key(c, :enter)
    ui = page_up(c, until(c.runtime, says("100. ")))
    texts = &Enum.map(Turns.view_order(&1), fn id -> &1.read_model.transcript[id].text end)
    assert ["please: Parser", "message 1." | _] = texts.(ui)

    # The fork's own turn is the first of the list, then the prompts it copied.
    type(c, "/rewind")
    key(c, :enter)
    until(c.runtime, &match?([{:rewind, _} | _], &1.layers))
    for _ <- 1..60, do: key(c, :down)
    until(c.runtime, says("message 120."))
    key(c, :enter)
    until(c.runtime, &match?([{:rewind_confirm, _} | _], &1.layers))
    type(c, "c")

    before = &for(n <- &1..119, do: "message #{n}.")
    ui = until(c.runtime, &(texts.(&1) == before.(22)))
    # The rows before these are read as ever.
    assert texts.(page_up(c, ui)) == ["please: Parser" | before.(1)]
  end

  test "deleting the open session opens the next one", c do
    page!(c)
    type(c, "d")
    until(c.runtime, says("Delete “Open one”?"))
    type(c, "y")
    ui = until(c.runtime, &(&1.sessions == nil and &1.destination != {:conversation, c.open}))
    assert ui.destination == {:conversation, c.parser}
    assert stored(c.open) == nil

    # The screen follows: what is typed now goes to the session on it.
    until(c.runtime, says("please: Parser"))
    assert :sys.get_state(c.backend).opts[:conversation_id] == c.parser
  end

  test "a fork opens with the messages it copied, and its keys work on them", c do
    {:ok, _} =
      Conversations.create_message(%{
        conversation_id: c.parser,
        role: "assistant",
        content: "Parsed all of it. " <> String.duplicate("Line by line. ", 900) <> "The end.",
        position: 2
      })

    page!(c)
    key(c, :down)
    until(c.runtime, &(title(&1) == "Parser"))
    type(c, "f")
    until(c.runtime, &(title(&1) == "Fork: Parser"))
    key(c, :enter)
    ui = until(c.runtime, &(&1.sessions == nil and &1.destination != {:conversation, c.open}))
    {:conversation, fork} = ui.destination
    assert stored(fork).title == "Fork: Parser"
    ui = until(c.runtime, says("Ctrl-T, Enter opens it all"))
    assert Enum.any?(Map.values(ui.read_model.transcript), &(&1.text == "please: Parser"))

    # Select mode walks over them, and Enter opens the long one whole.
    :ok = SessionRuntime.input(c.runtime, {:text_fragment, :press, "t", [:control]})
    ui = until(c.runtime, &(&1.focus == "main"))
    [_prompt, answer] = Enum.sort_by(Map.values(ui.read_model.transcript), & &1.created_sequence)
    for _ <- 1..2, do: key(c, :up)
    key(c, :down)
    until(c.runtime, &(&1.selection["main"] == answer.id))
    key(c, :enter)
    ui = until(c.runtime, &(&1.detail != nil and &1.detail.window != nil))
    assert ui.detail.window.text =~ "The end."
    key(c, :escape)
    until(c.runtime, &(&1.detail == nil))

    # The prompt is above it. No run is behind them, so there is nothing to retry.
    key(c, :up)
    until(c.runtime, says("please: Parser"))
    type(c, "r")
    until(c.runtime, says("please: Parser"))
    assert Process.alive?(c.runtime)
  end

  test "a session that deletes itself on opening leaves the screen on the next one", c do
    {:ok, _} = Conversations.append_queued(c.parser, "/delete")
    page!(c)
    # A queued message moves its session to the top.
    key(c, :up)
    until(c.runtime, &(title(&1) == "Parser"))
    key(c, :enter)

    until(c.runtime, fn ui ->
      ui.sessions == nil and stored(c.parser) == nil and
        ui.destination == {:conversation, c.open} and words(ui) =~ "please: Open one"
    end)

    # The session is alive: what is typed now goes on.
    page!(c)
  end

  test "a change of another terminal shows on the page", c do
    page!(c)
    {:ok, _} = Conversations.arrange(c.parser, %{title: "Renamed elsewhere"})
    until(c.runtime, says("Renamed elsewhere"))
  end
end
