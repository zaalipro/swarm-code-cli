defmodule SwarmCode.Domain.StorageTest do
  @moduledoc """
  First coverage of `SwarmCode.Domain.Storage`'s execution paths (mission
  `complete-inflight-storage-gates`).

  Fixture databases only: every test starts its own `Repo` on a temp-dir file
  with `domain_fixture: true` and runs all migrations there. The canonical
  database path is never referenced.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias SwarmCode.Domain.Conversations.{Node, Run}
  alias SwarmCode.Domain.Workflows.JournalEntry
  alias SwarmCode.Domain.Workflows.Run, as: WorkflowRun
  alias SwarmCode.Domain.{Conversations, Projects, Repo, Storage}

  setup do
    path =
      Path.join(System.tmp_dir!(), "swarm-storage-#{System.unique_integer([:positive])}")

    File.mkdir_p!(path)
    File.chmod!(path, 0o700)
    prior = Application.get_env(:swarm_code_daemon, :domain_config_dir)
    Application.put_env(:swarm_code_daemon, :domain_config_dir, Path.join(path, "config"))

    start_supervised!(
      {Repo,
       database: Path.join(path, "storage.db"),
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

    on_exit(fn ->
      if prior,
        do: Application.put_env(:swarm_code_daemon, :domain_config_dir, prior),
        else: Application.delete_env(:swarm_code_daemon, :domain_config_dir)

      File.rm_rf!(path)
    end)

    :ok = Storage.subscribe()
    %{path: path}
  end

  # cli74 F42 (found in the sandbox): the path came from Repo.config()[:database],
  # which a repo started without it (the guarded one) never has: `0 B on disk`.
  test "the sizes on disk are the file the repo has open", %{path: path} do
    assert Path.basename(Storage.db_path()) == "storage.db"
    assert File.exists?(Storage.db_path())
    assert Storage.db_path() |> Path.dirname() |> File.stat!() == File.stat!(path)
    assert Storage.file_bytes().db > 0
    assert Storage.overview().db_bytes == File.stat!(Storage.db_path()).size
  end

  test "a clean sweep emits the plain storage_done event with no errors" do
    {:ok, project} = Projects.create(%{name: "Fixture", root_path: fixture_root()})
    {:ok, conversation} = Conversations.create(project.id)
    assert conversation.id != nil

    plan = Storage.plan(%{journal_days: 30}, Storage.sessions())
    assert %{count: 0} = Storage.run_sync(plan, &send(self(), &1))

    assert_received {:storage_done, result}
    assert result.count == 0
    assert result.errors == []
    assert is_integer(result.bytes_freed)
  end

  test "a refused batch ends the clean-up and is said once, nothing is counted" do
    journal_ids = seed_journal_fixture!()
    refuse("DELETE", "workflow_journal")

    plan = Storage.plan(%{journal_days: 30}, Storage.sessions())
    assert plan.total_count == length(journal_ids)

    {result, log} = with_log(fn -> Storage.run_sync(plan, &send(self(), &1)) end)

    assert %{count: 0, bytes_freed: 0, errors: [%{step: "Workflow journals"}]} = result
    assert log =~ "Workflow journals failed after 0 items"
    assert_received {:storage_failed, %{step: "Workflow journals", count: 0, reason: reason}}
    assert %Exqlite.Error{} = reason
    refute_received {:storage_done, _}
    assert Repo.aggregate(JournalEntry, :count) == length(journal_ids)
  end

  test "a prune that is refused leaves its run as it was" do
    run_id = seed_prune_fixture!()
    refuse("UPDATE", "runs")

    plan = Storage.plan(%{prune_days: 30}, Storage.sessions())
    assert plan.total_count == 1

    {result, _log} = with_log(fn -> Storage.run_sync(plan, &send(self(), &1)) end)
    assert %{count: 0, errors: [%{step: "Agent details"}]} = result
    assert_received {:storage_failed, %{step: "Agent details"}}

    # The run is untouched: payloads still present, pruned flag still false.
    node = Repo.one!(from(n in Node, where: n.run_id == ^run_id, select: n))
    assert node.result != nil
    refute Repo.get!(Run, run_id).pruned
  end

  test "a clean-up that ends in any other way says so too" do
    capture_log(fn ->
      assert {:ok, pid} = Storage.run(%{vacuum: false})
      ref = Process.monitor(pid)

      assert_receive {:storage_failed, %KeyError{}}
      assert_receive {:DOWN, ^ref, :process, ^pid, {{:badkey, :total_count, _}, _}}
    end)
  end

  test "the batches before a refused one stay deleted" do
    # Room for the first batch of 500 only.
    seed_journal_fixture!(count: 1)
    seed_more_journal!(500)
    refuse("DELETE", "workflow_journal", "(SELECT count(*) FROM workflow_journal) <= 1")

    plan = Storage.plan(%{journal_days: 30}, Storage.sessions())
    assert plan.total_count == 501

    {result, _log} = with_log(fn -> Storage.run_sync(plan, &send(self(), &1)) end)

    assert %{count: 500, errors: [%{step: "Workflow journals"}]} = result
    assert_received {:storage_failed, %{count: 500}}
    refute_received {:storage_done, _}
    assert Repo.aggregate(JournalEntry, :count) == 1
  end

  # The database refuses every `change` of `table` while `condition` holds, as a full disk does.
  defp refuse(change, table, condition \\ "1") do
    Repo.query!("""
    CREATE TRIGGER refuse BEFORE #{change} ON #{table} WHEN #{condition}
    BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END
    """)
  end

  # `count` more journal rows of the run that `seed_journal_fixture!/1` made.
  defp seed_more_journal!(count) do
    row = Repo.one!(from(j in JournalEntry, limit: 1))

    rows =
      for n <- 1..count do
        row
        |> Map.take(JournalEntry.__schema__(:fields))
        |> Map.merge(%{id: Ecto.UUID.generate(), seq: row.seq + n, fingerprint: row.seq + n})
      end

    for chunk <- Enum.chunk_every(rows, 100), do: Repo.insert_all(JournalEntry, chunk)
  end

  defp fixture_root do
    root =
      Path.join(System.tmp_dir!(), "swarm-storage-project-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    root
  end

  defp old_timestamp(days_ago) do
    DateTime.utc_now()
    |> DateTime.add(-days_ago * 86_400, :second)
    |> DateTime.truncate(:microsecond)
  end

  # Seeds `count` journal rows old enough to prune, each joined to a finished
  # run and a workflow run row so `prunable_journals/3` resolves them. Returns
  # the journal row ids.
  defp seed_journal_fixture!(opts \\ []) do
    count = Keyword.get(opts, :count, 2)
    {:ok, project} = Projects.create(%{name: "Journals", root_path: fixture_root()})
    {:ok, conversation} = Conversations.create(project.id)
    finished = old_timestamp(60)

    for seq <- 1..count do
      {:ok, run} =
        Conversations.create_run(%{
          conversation_id: conversation.id,
          kind: "workflow",
          status: "done",
          started_at: finished,
          finished_at: finished
        })

      Repo.insert!(%WorkflowRun{
        run_id: run.id,
        conversation_id: conversation.id,
        display_name: "fixture",
        source: "fixture",
        budget: 1,
        max_live: 1
      })

      %JournalEntry{}
      |> JournalEntry.changeset(%{
        run_id: run.id,
        seq: seq,
        slot: 0,
        fingerprint: seq,
        kind: "call",
        result: "exhaust-#{seq}",
        inserted_at: finished
      })
      |> Repo.insert!()
      |> Map.fetch!(:id)
    end
  end

  # Seeds one finished swarm run with a payload node old enough to prune.
  # Returns the run id.
  defp seed_prune_fixture! do
    {:ok, project} = Projects.create(%{name: "Prune", root_path: fixture_root()})
    {:ok, conversation} = Conversations.create(project.id)
    finished = old_timestamp(60)

    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: conversation.id,
        kind: "swarm",
        status: "done",
        started_at: finished,
        finished_at: finished
      })

    {:ok, _node} =
      Conversations.insert_node(%{
        run_id: run.id,
        kind: "op",
        op_type: "run_command",
        status: "done",
        result: String.duplicate("x", 1024)
      })

    run.id
  end
end
