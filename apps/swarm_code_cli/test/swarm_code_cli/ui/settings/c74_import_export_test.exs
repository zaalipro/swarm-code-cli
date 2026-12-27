defmodule SwarmCodeCLI.UI.Settings.C74ImportExportTest do
  @moduledoc "cli74 U3-13: Import & export (§2.22, sketch §4.15 Import preview)."
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.C74U3Helpers

  alias SwarmCodeCLI.UI.DataSource.{Delivery, Delta, DTO}
  alias SwarmCodeCLI.UI.DataSource.Fake.Settings, as: FakeSettings
  alias SwarmCodeCLI.UI.Settings.{Confirm, Layer, Nav, Page, Sections}
  alias SwarmCodeCLI.UI.Settings.Sections.ImportExport

  @path "~/ncode-settings-2026-09-20.json"

  # pass 89a (F42): the terminal's folder and home, as the owner hands them to
  # the reducer (`PersistedSession.launch_facts/3`). Neither exists on this
  # machine, so a path read from the VM's own folder or HOME cannot match.
  @facts %{cwd: "/nc-term/work", home: "/nc-home/u"}

  defp base(facts \\ @facts) do
    {state, _fake} = opened(:import_export, put: [launch_facts: facts])
    Nav.ctx(state)
  end

  defp preview_rows do
    [
      %{
        "id" => "1",
        "scope" => "global",
        "key_or_record" => "limits.max_concurrent_agents",
        "now" => 6,
        "after" => 8,
        "status" => "change"
      },
      %{
        "id" => "2",
        "scope" => "terminal",
        "key_or_record" => "terminal.panel",
        "now" => "compact",
        "after" => "full",
        "status" => "change"
      },
      %{
        "id" => "3",
        "scope" => "global",
        "key_or_record" => "research.max_live",
        "now" => 12,
        "after" => 12,
        "status" => "same"
      },
      %{
        "id" => "4",
        "scope" => "desktop",
        "key_or_record" => "desktop.theme",
        "now" => "carbon",
        "after" => "nord",
        "status" => "invalid",
        "message" => "is invalid · not applied"
      }
    ]
  end

  defp import_ctx(rows \\ preview_rows(), ticks \\ nil) do
    ctx = base()

    view = %{
      summary: %{"values" => 71, "providers" => 3, "mcp_servers" => 1},
      pages: %{nil => rows}
    }

    data = %{ctx.data | task_views: %{"t1" => view}}
    sub = {:import, %{path: @path, task_id: "t1", ticks: ticks, cursor: nil}}

    # The view of a task is loaded when the task ends (`Responses.delta/2`):
    # this preview's task read the file, as the layer's entry for it says.
    task = %{"task_id" => "t1", "action" => "import.preview", "state" => "done", "mine" => true}
    layer = %{ctx.layer | tasks: Map.put(ctx.layer.tasks, "t1", task)}

    %{ctx | data: data, layer: layer, page: %Page{section: :import_export, sub: sub}}
  end

  defp import_rows(ctx), do: Sections.sub_rows(:import_export, ctx, ctx.page.sub)
  defp find(rows, id), do: Enum.find(rows, &(&1.id == id))

  test "Export opens its page with today's file and every part ticked; Export sends the task" do
    ctx = base()
    export = Enum.find(Sections.rows(:import_export, ctx), &(&1.key == "transfer.export"))

    assert [{:open, %Page{sub: {:export, state}}}] =
             Sections.act(:import_export, ctx, export, :open_row)

    assert state.path =~ ~r/\A~\/ncode-settings-\d{4}-\d{2}-\d{2}\.json\z/
    assert "terminal" in state.scopes
    refute state.plain

    ctx = %{
      ctx
      | prefs: %{"panel" => "compact"},
        page: %Page{section: :import_export, sub: {:export, state}}
    }

    rows = Sections.sub_rows(:import_export, ctx, {:export, state})
    assert Enum.any?(rows, &(&1.label == "what goes in · never secrets"))

    scope = find(rows, "exp:scope:pricing")

    assert [:back, {:open, %Page{sub: {:export, off}}}] =
             Sections.act(:import_export, ctx, scope, :toggle)

    refute "pricing" in off.scopes

    go = find(rows, "exp:go")

    assert [{:task, "export", %{"path" => path}, attrs}] =
             Sections.act(:import_export, ctx, go, :open_row)

    # pass 89a C00/F42: `~` is the terminal's home, a fact the owner gave the reducer.
    assert path == String.replace_prefix(state.path, "~", @facts.home)
    assert attrs["terminal"] == %{"panel" => "compact"}
    assert attrs["mcp_plain_values"] == false
  end

  test "Import reads the typed file with import.preview" do
    ctx = base()
    import = Enum.find(Sections.rows(:import_export, ctx), &(&1.key == "transfer.import"))

    assert [{:open, %Page{sub: {:import, state}} = page}] =
             Sections.act(:import_export, ctx, import, :open_row)

    ctx = %{ctx | page: page}

    path_row =
      ctx |> then(&Sections.sub_rows(:import_export, &1, {:import, state})) |> find("imp:path")

    # cli74 G1 (QA F-20): the preview compares terminal keys with this cli.json.
    expanded = "/nc-home/u/ncode-settings-2026-09-20.json"

    assert [{:task, "import.preview", %{"path" => ^expanded}, %{"terminal" => terminal}} | _] =
             Sections.commit(:import_export, ctx, path_row, "  " <> @path <> " ")

    assert terminal == ctx.prefs

    assert [{:toast, _, :warning}] = Sections.commit(:import_export, ctx, path_row, " ")
  end

  # The export page of `ctx` with `typed` committed as its file: the ops of
  # the commit and the ops of `Export` on the page that commit reopened.
  defp export_as(ctx, typed) do
    export = Enum.find(Sections.rows(:import_export, ctx), &(&1.key == "transfer.export"))
    [{:open, %Page{sub: {:export, state}}}] = Sections.act(:import_export, ctx, export, :open_row)
    ectx = %{ctx | page: %Page{section: :import_export, sub: {:export, state}}}
    path_row = ectx |> page_rows({:export, state}) |> find("exp:path")

    case Sections.commit(:import_export, ectx, path_row, typed) do
      [:back, {:open, %Page{sub: {:export, typed_state} = sub} = page}] ->
        # The row keeps the name as typed.
        assert typed_state.path == String.trim(typed)
        tctx = %{ectx | page: page}

        {:ok,
         Sections.act(:import_export, tctx, tctx |> page_rows(sub) |> find("exp:go"), :open_row)}

      refused ->
        {:refused, refused}
    end
  end

  defp page_rows(ctx, sub), do: Sections.sub_rows(:import_export, ctx, sub)

  # The ops of committing `typed` as the import page's file.
  defp import_as(ctx, typed) do
    import = Enum.find(Sections.rows(:import_export, ctx), &(&1.key == "transfer.import"))
    [{:open, %Page{sub: sub} = page}] = Sections.act(:import_export, ctx, import, :open_row)
    ictx = %{ctx | page: page}
    path_row = ictx |> page_rows(sub) |> find("imp:path")
    Sections.commit(:import_export, ictx, path_row, typed)
  end

  # pass 89a (Gate B C00, F42): attached, the settings command runs in ncode
  # serve's VM, so a relative name or `~` is made absolute before the command
  # is built, against the terminal's folder and home: owner facts the reducer
  # is handed (`launch_facts`), never its own VM's working folder or HOME.
  test "a relative or ~ path is sent absolute against the terminal's folder and home" do
    ctx = base()

    for {typed, expected} <- [
          {"out/s.json", "/nc-term/work/out/s.json"},
          {"./out/../s.json", "/nc-term/work/s.json"},
          {"~/s.json", "/nc-home/u/s.json"},
          {"~", "/nc-home/u"},
          {"~name/s.json", "/nc-term/work/~name/s.json"},
          {"/abs/x/../s.json", "/abs/s.json"}
        ] do
      assert {:ok, [{:task, "export", %{"path" => ^expected}, _}]} = export_as(ctx, typed)

      assert [{:task, "import.preview", %{"path" => ^expected}, _} | reopened] =
               import_as(ctx, typed)

      assert [:back, {:open, %Page{sub: {:import, %{path: ^typed}}}}] = reopened
    end
  end

  test "the same action and facts give the same command; other facts give theirs" do
    other = base(%{cwd: "/elsewhere/dir", home: "/other/home"})

    assert import_as(base(), "in/s.json") == import_as(base(), "in/s.json")

    for {ctx, folder, home} <- [
          {base(), "/nc-term/work", "/nc-home/u"},
          {other, "/elsewhere/dir", "/other/home"}
        ] do
      assert {:ok, [{:task, "export", %{"path" => path}, _}]} = export_as(ctx, "a.json")
      assert path == folder <> "/a.json"
      assert {:ok, [{:task, "export", %{"path" => path}, _}]} = export_as(ctx, "~/a.json")
      assert path == home <> "/a.json"
    end

    assert ImportExport.local_path("a/b.json", %{cwd: "/x", home: "/y"}) == {:ok, "/x/a/b.json"}
    assert ImportExport.local_path("~/b.json", %{cwd: "/x", home: "/y"}) == {:ok, "/y/b.json"}
    assert ImportExport.local_path("/abs/./a.json", nil) == {:ok, "/abs/a.json"}
    assert ImportExport.local_path("", @facts) == {:ok, ""}
  end

  # No fact, no guess: the reducer never falls back to its VM's own folder.
  test "without the terminal's folder or home a relative name is refused with words" do
    ctx = base(%{})
    folder = "Type the whole path: this terminal's folder is not known"
    home = "Type the whole path: this terminal's home is not known"

    assert [{:toast, ^folder, :warning}] = import_as(ctx, "in/s.json")
    assert [{:toast, ^home, :warning}] = import_as(ctx, "~/s.json")
    assert {:ok, [{:toast, ^folder, :warning}]} = export_as(ctx, "out/s.json")
    assert {:ok, [{:toast, ^home, :warning}]} = export_as(ctx, "~/s.json")

    # A fact that is not an absolute folder is no fact.
    assert {:error, ^folder} = ImportExport.local_path("a.json", %{cwd: "rel/dir"})

    # An absolute name needs neither.
    assert [{:task, "import.preview", %{"path" => "/abs/s.json"}, _} | _] =
             import_as(ctx, "/abs/s.json")
  end

  # pass 89a (GB3-F102): an emptied file name was expanded into the folder
  # itself and sent as the export's file.
  test "an empty export name is refused, never sent as the folder" do
    ctx = base()
    words = "Type the file to export"

    assert {:refused, [{:toast, ^words, :warning}]} = export_as(ctx, "   ")

    # A page whose name is empty, however it got there, does not export.
    export = Enum.find(Sections.rows(:import_export, ctx), &(&1.key == "transfer.export"))
    [{:open, %Page{sub: {:export, state}}}] = Sections.act(:import_export, ctx, export, :open_row)
    sub = {:export, %{state | path: ""}}
    ectx = %{ctx | page: %Page{section: :import_export, sub: sub}}
    go = ectx |> page_rows(sub) |> find("exp:go")
    assert [{:toast, ^words, :warning}] = Sections.act(:import_export, ectx, go, :open_row)
  end

  # ------------------------------------------------- through the reducer

  defp page_sub(state), do: Layer.page(state.settings).sub

  defp preview_request(effects) do
    assert [request] = for(r <- sent(effects), params(r)["action"] == "import.preview", do: r)
    request
  end

  # Enter on the file row, the name typed key by key (after Ctrl-U), Enter.
  defp type_path(state, text) do
    {state, _} = press(state, "imp:path", :enter)
    state = act!(state, {:settings, {:key, {:ctrl, "u"}}})
    state = Enum.reduce(String.graphemes(text), state, &act!(&2, {:settings, {:text, &1}}))
    verb(state, :enter)
  end

  # The service's answer to the import.preview command: it started `task_id`.
  defp answer(state, request, task_id) do
    deliver(state, request, %DTO.SettingsResult{
      request_id: request.request_id,
      status: :accepted,
      task: %{task_id: task_id, action: "import.preview"}
    })
  end

  # The task's `settings_task` delta on the shell watch.
  defp task_delta(state, task_id, task_state, message \\ nil) do
    watch = state.watches.shell
    sequence = watch.sequence + 1

    task = %DTO.SettingsTask{
      task_id: task_id,
      action: "import.preview",
      state: task_state,
      elapsed_ms: 3,
      message: message
    }

    act(
      state,
      {:data,
       %Delivery{
         kind: :delta,
         watch_ref: watch.watch_ref,
         request_id: nil,
         scope: watch.scope,
         generation: watch.generation,
         revision: 50,
         sequence: sequence,
         # A settings task's delta is named by its task id (`Delta` checks it).
         body: %Delta{
           kind: :settings_task,
           entity_id: task_id,
           body: task,
           sequence: sequence,
           revision: 50
         }
       }}
    )
  end

  # The task view the delta's end asked for, answered with `rows` and the
  # summary the service keeps for an import preview (`Transfer`'s TaskSpec
  # `summary`: the rows by status and their number; the view of a task that
  # holds secrets shows that summary, `Tasks.view_body/2`).
  defp load_view({state, effects}, task_id, rows) do
    assert [request] = for(r <- sent(effects), params(r)["view"] == "task", do: r)
    assert params(request)["id"] == task_id

    view = %DTO.SettingsTaskView{
      task_id: task_id,
      action: "import.preview",
      state: :done,
      summary: %{
        "counts" => Enum.frequencies_by(rows, & &1["status"]),
        "rows" => length(rows)
      },
      rows: rows,
      total: length(rows)
    }

    deliver(state, request, %DTO.SettingsSnapshot{
      request_id: request.request_id,
      view: :task,
      body: view
    })
  end

  # The task view a stopped preview's end asked for, in the shape the service
  # answers it (`Tasks.view_body/2` of a task that failed, timed out or was
  # cancelled: its state and message, no summary, no rows, a total of 0).
  defp load_stopped_view({state, effects}, task_id, task_state, message \\ nil) do
    assert [request] = for(r <- sent(effects), params(r)["view"] == "task", do: r)
    assert params(request)["id"] == task_id

    view = %DTO.SettingsTaskView{
      task_id: task_id,
      action: "import.preview",
      state: task_state,
      message: message,
      summary: nil,
      rows: [],
      total: 0
    }

    deliver(state, request, %DTO.SettingsSnapshot{
      request_id: request.request_id,
      view: :task,
      body: view
    })
  end

  defp no_table!(state) do
    refute row(state, "imp:apply")
    refute row(state, "imp-head")
    refute row(state, "imp-summary")
  end

  # pass 89a (B13, GB3-F101, GB3-F103): the page started with no task id and
  # looked one up by atom keys in string-keyed task entries, comparing the
  # absolute target with the typed name, so it never showed the preview.
  test "an import preview reaches its Apply row through the reducer's own answers" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "in/s.json")

    request = preview_request(effects)
    target = %{"path" => "/nc-term/work/in/s.json"}
    assert params(request)["target"] == target

    assert {:import, %{path: "in/s.json", task_id: nil, awaiting: {"import.preview", ^target}}} =
             page_sub(state)

    {state, _} = answer(state, request, "pv1")
    assert {:import, %{path: "in/s.json", task_id: "pv1", awaiting: nil}} = page_sub(state)

    assert %{"action" => "import.preview", "target" => ^target, "mine" => true} =
             state.settings.tasks["pv1"]

    assert page_text(state) =~ "◷ reading in/s.json"
    refute row(state, "imp:apply")

    {state, _} = state |> task_delta("pv1", :done) |> load_view("pv1", preview_rows())

    # The header counts what the service's summary carries (the rows by
    # status); it read only per-kind counts, which the service never sends,
    # so against the service it said no count at all.
    assert page_text(state) =~ "Import · in/s.json · 2 changes, 1 same, 1 not applied"

    assert %{label: "Apply 2 changes", target: {:import, {:apply, "pv1"}}} =
             row(state, "imp:apply")

    {state, effects} = press(state, "imp:apply", :enter)

    assert [%{"attributes" => %{"preview_id" => "pv1", "rows" => ["1", "2"]}}] =
             commands(effects, "import.apply")

    # Opened again from the section, the page shows this terminal's newest
    # preview and names its file.
    {state, _} = verb(state, :back)
    {state, _} = press(state, "key:transfer.import", :enter)
    assert {:import, %{path: "", task_id: nil, awaiting: nil}} = page_sub(state)

    assert %{label: "Apply 2 changes", target: {:import, {:apply, "pv1"}}} =
             row(state, "imp:apply")

    assert page_text(state) =~ "Import · /nc-term/work/in/s.json"
  end

  test "the page says what an import refused and what is left to paste" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "in/s.json")
    {state, _} = answer(state, preview_request(effects), "pv1")
    {state, _} = state |> task_delta("pv1", :done) |> load_view("pv1", preview_rows())
    {state, _} = press(state, "imp:apply", :enter)
    refute page_text(state) =~ "Imported"

    applied = fn task_state, rows ->
      tasks =
        Map.put(state.settings.tasks, "ap1", %{
          "task_id" => "ap1",
          "action" => "import.apply",
          "attributes" => %{"preview_id" => "pv1", "rows" => ["1", "2"]},
          "state" => task_state,
          "message" => nil,
          "received_at_ms" => 9
        })

      views =
        if rows,
          do:
            Map.put(state.settings.data.task_views, "ap1", %{
              summary: %{"counts" => %{"accepted" => 300, "rejected" => 1}},
              pages: %{nil => rows}
            }),
          else: state.settings.data.task_views

      data = %{state.settings.data | task_views: views}
      page_text(%{state | settings: %{state.settings | tasks: tasks, data: data}})
    end

    assert applied.("running", nil) =~ "◷ importing"

    text =
      applied.("done", [
        %{"id" => "1", "status" => "rejected", "message" => "must be 1 to 64"},
        %{"id" => "2", "status" => "accepted", "message" => "paste --api-key after import"}
      ])

    assert text =~ "✓ Imported: 300 changed, 1 not"
    assert text =~ "✗ limits.max_concurrent_agents · must be 1 to 64"
    assert text =~ "terminal.panel · paste --api-key after import"
  end

  test "a file typed again waits for its own preview, never the one before" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "a.json")
    first = preview_request(effects)
    {state, effects} = type_path(state, "~/b.json")
    second = preview_request(effects)
    assert params(second)["target"] == %{"path" => "/nc-home/u/b.json"}

    # The first file's answer and its rows arrive late: the page waits on.
    {state, _} = answer(state, first, "pa")
    {state, _} = state |> task_delta("pa", :done) |> load_view("pa", preview_rows())
    assert {:import, %{path: "~/b.json", task_id: nil}} = page_sub(state)
    refute row(state, "imp:apply")

    {state, _} = answer(state, second, "pb")
    {state, _} = state |> task_delta("pb", :done) |> load_view("pb", tl(preview_rows()))
    assert {:import, %{task_id: "pb"}} = page_sub(state)
    assert %{label: "Apply 1 change", target: {:import, {:apply, "pb"}}} = row(state, "imp:apply")

    # The ticks are the shown preview's: a new file starts from its own.
    {state, _} = press(state, "imp:2", :toggle)
    assert %{label: "Apply 0 changes"} = row(state, "imp:apply")
    {state, effects} = type_path(state, "c.json")
    refute row(state, "imp:apply")
    {state, _} = answer(state, preview_request(effects), "pc")
    {state, _} = state |> task_delta("pc", :done) |> load_view("pc", preview_rows())

    assert %{label: "Apply 2 changes", target: {:import, {:apply, "pc"}}} =
             row(state, "imp:apply")
  end

  test "a preview that fails says why on the page" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "bad.json")
    {state, _} = answer(state, preview_request(effects), "pf")
    words = "that is not an ncode settings file"
    {state, effects} = task_delta(state, "pf", :failed, words)

    assert page_text(state) =~ "✗ that is not an ncode settings file"
    refute row(state, "imp:apply")

    # pass 89a (B13 round 3): the end asks for the task's view, which the
    # service answers with no rows; stored as the page's preview, it drew an
    # empty table with "Apply 0 changes" over the ✗ line.
    {state, _} = load_stopped_view({state, effects}, "pf", :failed, words)
    assert {:import, %{task_id: "pf"}} = page_sub(state)
    assert Map.has_key?(state.settings.data.task_views, "pf")
    assert page_text(state) =~ "✗ that is not an ncode settings file"
    no_table!(state)
  end

  # pass 89a (B13 round 2): the page matched an answer by `{action, target}`
  # alone, so the same file asked twice bound the first answer and dropped the
  # second's task. The service runs one preview per file: the second start
  # cancels the first (`Tasks.start/2`), and the page stayed on a cancelled
  # task with no rows, or on the older preview of a file edited since.
  test "the same file asked twice binds the preview the service kept, never the one it stopped" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "a.json")
    first = preview_request(effects)
    {state, effects} = type_path(state, "./a.json")
    second = preview_request(effects)
    target = %{"path" => "/nc-term/work/a.json"}
    assert params(first)["target"] == target
    assert params(second)["target"] == target

    # The first answer, while the second is on its way: the page waits on.
    {state, _} = answer(state, first, "t1")
    assert {:import, %{task_id: nil, awaiting: {"import.preview", ^target}}} = page_sub(state)

    # The service replaced the first task with the second one's.
    {state, _} = task_delta(state, "t1", :cancelled)
    assert {:import, %{task_id: nil, awaiting: {"import.preview", ^target}}} = page_sub(state)
    refute page_text(state) =~ "✗"

    {state, _} = answer(state, second, "t2")
    assert {:import, %{task_id: "t2", awaiting: nil}} = page_sub(state)
    assert page_text(state) =~ "◷ reading ./a.json"

    {state, _} = state |> task_delta("t2", :done) |> load_view("t2", tl(preview_rows()))
    assert %{label: "Apply 1 change", target: {:import, {:apply, "t2"}}} = row(state, "imp:apply")
  end

  # The answer that arrives last is not the one started last (round 4 below);
  # here the service started t2, then t1, which stopped t2, and the page
  # binds t1 however the answers are ordered against the requests.
  test "answers of one file that come back the other way round bind the one still running" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "a.json")
    first = preview_request(effects)
    {state, effects} = type_path(state, "a.json")
    second = preview_request(effects)

    {state, _} = answer(state, second, "t2")
    assert {:import, %{task_id: nil}} = page_sub(state)

    {state, _} = answer(state, first, "t1")
    {state, _} = task_delta(state, "t2", :cancelled)
    assert {:import, %{task_id: "t1", awaiting: nil}} = page_sub(state)

    {state, _} = state |> task_delta("t1", :done) |> load_view("t1", preview_rows())

    assert %{label: "Apply 2 changes", target: {:import, {:apply, "t1"}}} =
             row(state, "imp:apply")
  end

  # The import page with one file typed twice before either answer came.
  defp ask_twice(path) do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, path)
    first = preview_request(effects)
    {state, effects} = type_path(state, path)
    {state, {first, preview_request(effects)}}
  end

  defp step(state, {first, _second}, {:answer, :first, task_id}),
    do: state |> answer(first, task_id) |> elem(0)

  defp step(state, {_first, second}, {:answer, :second, task_id}),
    do: state |> answer(second, task_id) |> elem(0)

  defp step(state, _requests, {:ended, task_id, task_state}) do
    {state, effects} = task_delta(state, task_id, task_state)

    case task_state do
      :done -> load_view({state, effects}, task_id, preview_rows())
      other -> load_stopped_view({state, effects}, task_id, other)
    end
    |> elem(0)
  end

  # pass 89a (B13 round 4): the service started tA, then tB, which stopped tA
  # (`Tasks.start/2`). Each request runs in its own process on the service
  # (`Connection.start_request/3`), so the two answers, and tA's `cancelled`
  # delta, can reach the terminal in any order. The page bound the answer that
  # arrived last: with tA's last it said "stopped before it finished reading"
  # and never showed tB's preview, which had read the file.
  test "two answers of one file bind the preview the service kept, in whatever order they come" do
    orders = [
      answers_then_stop: [
        {:answer, :first, "tB"},
        {:answer, :second, "tA"},
        {:ended, "tA", :cancelled}
      ],
      stop_first: [{:ended, "tA", :cancelled}, {:answer, :first, "tB"}, {:answer, :second, "tA"}],
      stop_between: [
        {:answer, :first, "tB"},
        {:ended, "tA", :cancelled},
        {:answer, :second, "tA"}
      ],
      start_order: [{:answer, :first, "tA"}, {:answer, :second, "tB"}, {:ended, "tA", :cancelled}]
    ]

    for {name, steps} <- orders do
      {state, requests} = ask_twice("a.json")
      state = Enum.reduce(steps, state, &step(&2, requests, &1))

      assert match?({:import, %{task_id: "tB", awaiting: nil}}, page_sub(state)),
             "#{name}: #{inspect(page_sub(state))}"

      refute row(state, "imp-failed"), "#{name}"
      refute page_text(state) =~ "stopped before", "#{name}"
      assert page_text(state) =~ "◷ reading a.json", "#{name}"

      state = step(state, requests, {:ended, "tB", :done})

      assert %{label: "Apply 2 changes", target: {:import, {:apply, "tB"}}} =
               row(state, "imp:apply")

      # (the table's invalid row draws its own ✗ mark; the ✗ line is `imp-failed`)
      refute row(state, "imp-failed"), "#{name}"
      refute page_text(state) =~ "stopped before", "#{name}"
      {_state, effects} = press(state, "imp:apply", :enter)
      assert [%{"attributes" => %{"preview_id" => "tB"}}] = commands(effects, "import.apply")
    end
  end

  # The first preview read the file before the second started (so the service
  # stopped nothing), and its answer came last: the second, which reads the
  # file again, is the newer one, and the page follows it once the first ends.
  test "a file asked twice follows the newer preview when the older one had already read the file" do
    {state, requests} = ask_twice("a.json")
    state = step(state, requests, {:answer, :second, "t2"})
    state = step(state, requests, {:answer, :first, "t1"})
    state = step(state, requests, {:ended, "t1", :done})
    assert {:import, %{task_id: "t2"}} = page_sub(state)
    assert page_text(state) =~ "◷ reading a.json"
    refute row(state, "imp:apply")

    {state, _} = state |> task_delta("t2", :done) |> load_view("t2", tl(preview_rows()))
    assert %{label: "Apply 1 change", target: {:import, {:apply, "t2"}}} = row(state, "imp:apply")
  end

  # A user's own stop of the preview the page shows keeps its ✗ line: the
  # other answer of the same file had already read it, and it is the older.
  test "a stop of the bound preview keeps its line when the other one of its file had ended" do
    {state, requests} = ask_twice("a.json")
    state = step(state, requests, {:answer, :first, "t1"})
    state = step(state, requests, {:ended, "t1", :done})
    state = step(state, requests, {:answer, :second, "t2"})
    assert {:import, %{task_id: "t2"}} = page_sub(state)

    state = step(state, requests, {:ended, "t2", :cancelled})
    assert {:import, %{task_id: "t2"}} = page_sub(state)
    assert page_text(state) =~ "✗ stopped before it finished reading a.json"
    no_table!(state)
  end

  # Answers to an import.preview request that start no task: the settings
  # pool full (`Jobs.busy_reply/2`), the task set full (`Tasks.start/2`, a
  # `busy` error), a refusal, a ledger outcome or a Connection deadline
  # (`SettingsResult.from_outcome/2`), a request the data source could not
  # complete (`{:settings_failed, …}`), and an answer that names no task.
  @no_task [:pool_busy, :tasks_busy, :rejected, :outcome, :failed, :unchanged]

  defp no_task(:pool_busy, request),
    do: refusal(request, :busy, "Settings is busy; try again in a moment.")

  defp no_task(:tasks_busy, request),
    do:
      refusal(
        request,
        :busy,
        "Eight settings checks are already running; wait for one to finish."
      )

  defp no_task(:rejected, request), do: refusal(request, :rejected, "name a file")

  defp no_task(:outcome, request),
    do: DTO.SettingsResult.from_outcome(%{"status" => "unavailable"}, request.request_id)

  defp no_task(:failed, request),
    do: {:settings_failed, request.request_id, "Couldn't read settings right now."}

  defp no_task(:unchanged, request),
    do: %DTO.SettingsResult{request_id: request.request_id, status: :unchanged}

  defp refusal(request, status, message),
    do: %DTO.SettingsResult{request_id: request.request_id, status: status, message: message}

  # pass 89a (B13 round 5): the first ask of a file answered while the second
  # was on its way, so the page kept the answer and waited on; only an answer
  # that named a task ended that wait. When the second was refused or failed,
  # the page kept its path row alone for good and never showed the preview the
  # first one started, even once it had read the file.
  test "a refused or failed second ask of one file shows the preview the first one started" do
    for name <- @no_task, ended_first? <- [false, true] do
      label = "#{name}, t1 ended first: #{ended_first?}"
      {state, {_first, second} = requests} = ask_twice("a.json")
      state = step(state, requests, {:answer, :first, "t1"})
      state = if ended_first?, do: step(state, requests, {:ended, "t1", :done}), else: state
      assert {:import, %{task_id: nil, awaiting: {"import.preview", _}}} = page_sub(state)
      no_table!(state)

      {state, _} = deliver(state, second, no_task(name, second))

      assert match?({:import, %{task_id: "t1", awaiting: nil}}, page_sub(state)),
             "#{label}: #{inspect(page_sub(state))}"

      state =
        if ended_first? do
          state
        else
          assert page_text(state) =~ "◷ reading a.json", label
          step(state, requests, {:ended, "t1", :done})
        end

      assert %{label: "Apply 2 changes", target: {:import, {:apply, "t1"}}} =
               row(state, "imp:apply")

      refute row(state, "imp-failed"), label

      {_state, effects} = press(state, "imp:apply", :enter)
      assert [%{"attributes" => %{"preview_id" => "t1"}}] = commands(effects, "import.apply")

      # Opened again from the section, the page shows the same preview.
      {reopened, _} = verb(state, :back)
      {reopened, _} = press(reopened, "key:transfer.import", :enter)
      assert {:import, %{path: "", task_id: nil, awaiting: nil}} = page_sub(reopened)
      assert %{target: {:import, {:apply, "t1"}}} = row(reopened, "imp:apply")
    end
  end

  # The task set was full when the second ask came: the service stopped the
  # first one's task before it refused the second (`Tasks.start/2`), and the
  # page says so instead of nothing.
  test "a second ask refused after it stopped the first one's preview says it stopped" do
    {state, {_first, second} = requests} = ask_twice("a.json")
    state = step(state, requests, {:answer, :first, "t1"})
    state = step(state, requests, {:ended, "t1", :cancelled})
    {state, _} = deliver(state, second, no_task(:tasks_busy, second))

    assert {:import, %{task_id: "t1", awaiting: nil}} = page_sub(state)
    assert page_text(state) =~ "✗ stopped before it finished reading a.json"
    no_table!(state)
  end

  # The other order already settled: the refusal comes while the first ask is
  # still on its way, so the page waits for it and binds its answer.
  test "a second ask of one file refused before the first answers binds the first's preview" do
    {state, {first, second}} = ask_twice("a.json")

    for name <- @no_task do
      {refused, _} = deliver(state, second, no_task(name, second))
      assert {:import, %{task_id: nil, awaiting: {"import.preview", _}}} = page_sub(refused)

      {refused, _} = answer(refused, first, "t1")

      assert match?({:import, %{task_id: "t1", awaiting: nil}}, page_sub(refused)),
             "#{name}: #{inspect(page_sub(refused))}"

      {refused, _} = refused |> task_delta("t1", :done) |> load_view("t1", preview_rows())
      assert %{target: {:import, {:apply, "t1"}}} = row(refused, "imp:apply")
    end
  end

  # With no answer that started a task the page stays as it is, its path row
  # alone: never the table of an older preview (here one of another file that
  # read it), never an empty one.
  test "a refused ask with no other answer leaves the page with no table" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "good.json")
    {state, _} = answer(state, preview_request(effects), "pg")
    {state, _} = state |> task_delta("pg", :done) |> load_view("pg", preview_rows())
    assert %{target: {:import, {:apply, "pg"}}} = row(state, "imp:apply")

    {state, effects} = type_path(state, "a.json")
    single = preview_request(effects)

    for name <- @no_task do
      {refused, _} = deliver(state, single, no_task(name, single))

      assert match?(
               {:import, %{path: "a.json", task_id: nil, awaiting: {_, _}, answered: []}},
               page_sub(refused)
             ),
             "#{name}: #{inspect(page_sub(refused))}"

      no_table!(refused)
      refute page_text(refused) =~ "good.json", "#{name}"
      refute row(refused, "imp-failed"), "#{name}"
    end

    # Both asks of one file refused: nothing to show either.
    {state, {first, second}} = ask_twice("a.json")

    for name <- @no_task do
      {refused, _} = deliver(state, first, no_task(name, first))
      {refused, _} = deliver(refused, second, no_task(name, second))
      assert {:import, %{task_id: nil, awaiting: {_, _}, answered: []}} = page_sub(refused)
      no_table!(refused)
    end
  end

  # pass 89a (B13 round 4): a page opened afresh shows this terminal's newest
  # preview again at every draw, and its ticks were kept apart from it, so a
  # newer preview that read its file while the page was open (a file typed on
  # a page the user had left) took the table and the ticks: row ids are the
  # rows' places, so the ticks then picked other keys of another file.
  test "ticks on a page opened afresh stay with the preview they were made on" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "a.json")
    {state, _} = answer(state, preview_request(effects), "pa")
    {state, _} = state |> task_delta("pa", :done) |> load_view("pa", preview_rows())

    # b.json is typed, and the page is left while its preview reads it.
    {state, effects} = type_path(state, "b.json")
    {state, _} = answer(state, preview_request(effects), "pb")
    {state, _} = verb(state, :back)
    {state, _} = press(state, "key:transfer.import", :enter)
    assert {:import, %{path: "", task_id: nil, awaiting: nil}} = page_sub(state)
    assert %{target: {:import, {:apply, "pa"}}} = row(state, "imp:apply")

    # A tick binds the page to the preview it was made on.
    {state, _} = press(state, "imp:1", :toggle)
    assert {:import, %{task_id: "pa"}} = page_sub(state)
    assert %{label: "Apply 1 change"} = row(state, "imp:apply")

    other = [
      %{
        "id" => "1",
        "scope" => "global",
        "key_or_record" => "research.max_live",
        "now" => 12,
        "after" => 4,
        "status" => "change"
      },
      %{
        "id" => "2",
        "scope" => "global",
        "key_or_record" => "limits.max_turns",
        "now" => 50,
        "after" => 80,
        "status" => "change"
      }
    ]

    state = %{state | now: state.now + 1_000}
    {state, _} = state |> task_delta("pb", :done) |> load_view("pb", other)

    assert state.settings.tasks["pb"]["received_at_ms"] >
             state.settings.tasks["pa"]["received_at_ms"]

    assert %{label: "Apply 1 change", target: {:import, {:apply, "pa"}}} =
             row(state, "imp:apply")

    assert page_text(state) =~ "Import · /nc-term/work/a.json"
    refute page_text(state) =~ "limits.max_turns"

    {_state, effects} = press(state, "imp:apply", :enter)

    assert [%{"attributes" => %{"preview_id" => "pa", "rows" => ["2"]}}] =
             commands(effects, "import.apply")

    # Tick all binds too; untouched, a page opened afresh still follows the
    # newest preview.
    {fresh, _} = verb(state, :back)
    {fresh, _} = press(fresh, "key:transfer.import", :enter)
    assert %{target: {:import, {:apply, "pb"}}} = row(fresh, "imp:apply")
    {all, _} = press(fresh, "imp:1", :all_on)
    assert {:import, %{task_id: "pb"}} = page_sub(all)
    assert %{label: "Apply 2 changes", target: {:import, {:apply, "pb"}}} = row(all, "imp:apply")
  end

  # While the page waits for its preview there are no rows to tick: tick all
  # (A works on any row) stored an empty set, so the preview then showed with
  # nothing ticked.
  test "tick all while the preview is on its way leaves the preview's own ticks" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "a.json")
    request = preview_request(effects)
    {state, _} = press(state, "imp:path", :all_on)
    assert {:import, %{ticks: nil}} = page_sub(state)

    {state, _} = answer(state, request, "pa")
    {state, _} = state |> task_delta("pa", :done) |> load_view("pa", preview_rows())

    assert %{label: "Apply 2 changes", target: {:import, {:apply, "pa"}}} =
             row(state, "imp:apply")
  end

  # The "reading" line went away without a word when its preview timed out or
  # was stopped.
  test "a preview that times out or is stopped says so on the page" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "slow.json")
    {state, _} = answer(state, preview_request(effects), "ts")
    {timed_out, effects} = task_delta(state, "ts", :timeout, "no answer in 10 s")

    assert page_text(timed_out) =~ "✗ no answer in 10 s"
    refute page_text(timed_out) =~ "◷ reading"
    refute row(timed_out, "imp:apply")

    # pass 89a (B13 round 3): and still once the view the end asked for is in.
    {timed_out, _} =
      load_stopped_view({timed_out, effects}, "ts", :timeout, "no answer in 10 s")

    assert Map.has_key?(timed_out.settings.data.task_views, "ts")
    assert page_text(timed_out) =~ "✗ no answer in 10 s"
    no_table!(timed_out)

    {stopped, effects} = task_delta(state, "ts", :cancelled)
    assert page_text(stopped) =~ "✗ stopped before it finished reading slow.json"
    refute page_text(stopped) =~ "◷ reading"

    {stopped, _} = load_stopped_view({stopped, effects}, "ts", :cancelled)
    assert Map.has_key?(stopped.settings.data.task_views, "ts")
    assert page_text(stopped) =~ "✗ stopped before it finished reading slow.json"
    no_table!(stopped)
  end

  # pass 89a (B13 round 3): a page opened afresh took this terminal's newest
  # preview whatever its state, so after a failed one it drew an empty table.
  test "a page opened again after a failed newest preview shows the last good one, or none" do
    {state, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {state, _} = press(state, "key:transfer.import", :enter)
    {state, effects} = type_path(state, "good.json")
    {state, _} = answer(state, preview_request(effects), "pg")
    {state, _} = state |> task_delta("pg", :done) |> load_view("pg", preview_rows())
    assert %{label: "Apply 2 changes"} = row(state, "imp:apply")

    # The owner's clock moves on: the failed preview's delta comes later.
    state = %{state | now: state.now + 1_000}
    {state, effects} = type_path(state, "bad.json")
    {state, _} = answer(state, preview_request(effects), "pf")
    words = "that is not an ncode settings file"
    {state, effects} = task_delta(state, "pf", :failed, words)
    {state, _} = load_stopped_view({state, effects}, "pf", :failed, words)
    no_table!(state)

    # The failed preview is the newest; the page opened again shows the one
    # that worked, with its own file.
    {state, _} = verb(state, :back)
    {state, _} = press(state, "key:transfer.import", :enter)
    assert {:import, %{path: "", task_id: nil, awaiting: nil}} = page_sub(state)

    assert state.settings.tasks["pf"]["received_at_ms"] >
             state.settings.tasks["pg"]["received_at_ms"]

    assert %{label: "Apply 2 changes", target: {:import, {:apply, "pg"}}} =
             row(state, "imp:apply")

    assert page_text(state) =~ "Import · /nc-term/work/good.json"
    refute page_text(state) =~ "bad.json"

    # With no preview that worked, the page opened again draws no table.
    {only_failed, _fake} = opened(:import_export, put: [launch_facts: @facts])
    {only_failed, _} = press(only_failed, "key:transfer.import", :enter)
    {only_failed, effects} = type_path(only_failed, "bad.json")
    {only_failed, _} = answer(only_failed, preview_request(effects), "pf")
    {only_failed, effects} = task_delta(only_failed, "pf", :failed, words)
    {only_failed, _} = load_stopped_view({only_failed, effects}, "pf", :failed, words)
    {only_failed, _} = verb(only_failed, :back)
    {only_failed, _} = press(only_failed, "key:transfer.import", :enter)
    assert {:import, %{path: "", task_id: nil}} = page_sub(only_failed)
    no_table!(only_failed)
  end

  test "the preview (sketch): key · now · after with ticks, same and invalid rows" do
    rows = import_rows(import_ctx())
    text = Enum.map_join(rows, "\n", &all_words/1)

    assert text =~ "Import · #{@path} · 71 values, 3 providers, 1 MCP server"
    assert text =~ "[✓] limits.max_concurrent_agents 6 8"
    assert text =~ "[✓] terminal.panel compact full"
    assert text =~ "research.max_live 12 12   same"
    assert text =~ "✗ desktop.theme carbon nord   is invalid · not applied"
    assert %{label: "Apply 2 changes"} = find(rows, "imp:apply")
  end

  test "Space unticks; Enter applies the ticked rows and writes the terminal's to cli.json" do
    ctx = import_ctx()
    rows = import_rows(ctx)

    assert [:back, {:open, %Page{sub: {:import, %{ticks: ticks}}}}] =
             Sections.act(:import_export, ctx, find(rows, "imp:1"), :toggle)

    refute MapSet.member?(ticks, "1")

    apply = find(rows, "imp:apply")

    assert [
             {:task, "import.apply", nil, %{"preview_id" => "t1", "rows" => ["1", "2"]}},
             {:cli_write, %{"panel" => "full"}}
           ] = Sections.act(:import_export, ctx, apply, :open_row)

    unticked = import_ctx(preview_rows(), MapSet.new(["1"]))
    apply = unticked |> import_rows() |> find("imp:apply")

    assert [{:task, "import.apply", nil, %{"rows" => ["1"]}}] =
             Sections.act(:import_export, unticked, apply, :open_row)
  end

  test "more than 20 changes need the table as their confirmation" do
    many =
      for n <- 1..21,
          do: %{
            "id" => "#{n}",
            "scope" => "global",
            "key_or_record" => "k#{n}",
            "now" => 1,
            "after" => 2,
            "status" => "change"
          }

    ctx = import_ctx(many)
    apply = ctx |> import_rows() |> find("imp:apply")

    assert [
             {:confirm, %Confirm{title: "Apply 21 changes?"},
              then: [{:task, "import.apply", _, _}]}
           ] =
             Sections.act(:import_export, ctx, apply, :open_row)
  end

  test "Reset everything asks for the typed word and keeps unknown cli.json keys" do
    ctx = %{base() | prefs: %{"panel" => "compact", "future_key" => 1}}
    row = Enum.find(Sections.rows(:import_export, ctx), &(&1.key == "transfer.reset_everything"))

    assert [{:confirm, %Confirm{typed: "reset", undoable?: false}, then: then}] =
             Sections.act(:import_export, ctx, row, :open_row)

    # cli74 F32 (found in the sandbox): `scope: "all"` went without `expected`, the
    # service refused it (every reset key needs its base) and only cli.json was
    # reset. The reset names the changed global keys with their snapshot bases, and
    # the cli.json half is quiet so the last word is the reset's.
    assert [
             {:command, "values.reset", nil, %{"keys" => keys}, %{expected: expected} = opts},
             {:cli_write, changes, %{toast: nil}}
           ] = then

    assert changes == %{"panel" => :remove}
    assert keys != [] and Enum.sort(Map.keys(expected)) == Enum.sort(keys)
    assert opts.toast =~ "back to its default"

    for key <- keys do
      entry = SwarmCode.Settings.Registry.fetch!(key)
      assert entry.home == :global and entry.resettable, key
      setting = ctx.data.values[key]
      assert setting.winner not in [:default, nil], key
      assert expected[key] == (setting.base || %{"$any" => true}), key
    end
  end

  test "Reset everything through the layer puts every global value back (Fake)" do
    {state, fake} = opened(:import_export)
    assert Enum.count(state.settings.data.values, &global_changed?/1) > 0

    {state, _} = state |> Nav.put_cursor("key:transfer.reset_everything") |> verb(:enter)
    state = Enum.reduce(String.graphemes("reset"), state, &act!(&2, {:settings, {:text, &1}}))
    before = for {key, _} = pair <- state.settings.data.values, global_changed?(pair), do: key
    {state, fake} = state |> verb(:enter) |> serve(fake)

    assert state.settings.popover == nil
    assert state.settings.status.text =~ "back to its default"

    # What the service now answers for each value that had changed.
    for key <- before do
      entry = SwarmCode.Settings.Registry.fetch!(key)
      assert %{"winner" => "default"} = FakeSettings.setting_value(fake, entry, nil), key
    end
  end

  defp global_changed?({key, %{winner: winner}}) do
    case SwarmCode.Settings.Registry.fetch(key) do
      {:ok, entry} -> entry.home == :global and entry.resettable and winner not in [:default, nil]
      :error -> false
    end
  end

  defp global_changed?(_), do: false

  test "summary words" do
    assert ImportExport.summary_words(nil, "a.json") == "Import · a.json"
    assert ImportExport.summary_words(%{values: 1}, "a.json") == "Import · a.json · 1 value"

    # The service's preview summary: the rows by status (`Transfer`).
    summary = %{
      "counts" => %{"change" => 1, "same" => 4, "invalid" => 2, "secret_skipped" => 1},
      "rows" => 8
    }

    assert ImportExport.summary_words(summary, "a.json") ==
             "Import · a.json · 1 change, 4 same, 2 not applied, 1 key to paste"

    assert ImportExport.summary_words(%{"counts" => %{"change" => 0}, "rows" => 0}, "a.json") ==
             "Import · a.json"
  end
end
