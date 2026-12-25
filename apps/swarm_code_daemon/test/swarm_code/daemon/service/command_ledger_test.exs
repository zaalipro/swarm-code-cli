defmodule SwarmCode.Daemon.Service.CommandLedgerTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias SwarmCode.Domain.Repo
  alias SwarmCode.Daemon.Schema.{CliMetadata, Gate, MigrationManifest, Probe}
  alias SwarmCode.Daemon.Service.CommandLedger
  alias SwarmCode.Protocol.Scope

  setup do
    path = SchemaFixture.database!(:current)

    start_supervised!(
      {Repo, database: path, domain_fixture: true, pool_size: 4, journal_mode: :wal, log: false}
    )

    %{path: path, manifest: MigrationManifest.load!()}
  end

  test "exact CLI extension preserves audited Gate admission across reconnect", c do
    :ok = CommandLedger.ensure!()
    assert {:ok, %{status: :ready}} = Gate.check_bound(c.path, c.manifest, "0.1.0", [])
    :ok = CommandLedger.ensure!()
    assert {:ok, %{status: :ready}} = Gate.check_bound(c.path, c.manifest, "0.1.0", [])
  end

  test "CliMetadata accepts legacy, pre-index, and post-index states and preserves Probe hash",
       c do
    assert :absent =
             Ecto.Adapters.SQL.query!(Repo, CliMetadata.query(), []).rows
             |> CliMetadata.validate_rows!()

    {:ok, absent_probe} = Probe.inspect(c.path)

    # Legacy (table + composite index only)
    Ecto.Adapters.SQL.query!(Repo, CliMetadata.table_sql(), [])
    Ecto.Adapters.SQL.query!(Repo, CliMetadata.index_sql(), [])

    assert :legacy =
             Ecto.Adapters.SQL.query!(Repo, CliMetadata.query(), []).rows
             |> CliMetadata.validate_rows!()

    {:ok, legacy_probe} = Probe.inspect(c.path)
    assert legacy_probe.schema_sha256 == absent_probe.schema_sha256

    # Pre-index (both tables + composite and staging indexes, missing updated_only_idx)
    Ecto.Adapters.SQL.query!(Repo, CliMetadata.attachments_table_sql(), [])
    Ecto.Adapters.SQL.query!(Repo, CliMetadata.attachments_index_sql(), [])

    assert :present_without_updated_only_idx =
             Ecto.Adapters.SQL.query!(Repo, CliMetadata.query(), []).rows
             |> CliMetadata.validate_rows!()

    {:ok, pre_index_probe} = Probe.inspect(c.path)
    assert pre_index_probe.schema_sha256 == absent_probe.schema_sha256

    # ensure!/0 upgrades pre-index DB cleanly in place
    :ok = CommandLedger.ensure!()

    assert :present =
             Ecto.Adapters.SQL.query!(Repo, CliMetadata.query(), []).rows
             |> CliMetadata.validate_rows!()

    {:ok, post_index_probe} = Probe.inspect(c.path)
    assert post_index_probe.schema_sha256 == absent_probe.schema_sha256
    assert {:ok, %{status: :ready}} = Gate.check_bound(c.path, c.manifest, "0.1.0", [])
  end

  test "malformed same-name metadata refuses without treating it as a CLI extension", c do
    Ecto.Adapters.SQL.query!(Repo, "CREATE TABLE cli_command_ledger(unexpected TEXT)", [])

    assert {:error, %{code: :schema_incompatible}} =
             Gate.check_bound(c.path, c.manifest, "0.1.0", [])

    assert_raise RuntimeError, "CLI metadata schema mismatch", fn -> CommandLedger.ensure!() end
  end

  test "additional triggers on metadata are refused", c do
    :ok = CommandLedger.ensure!()

    Ecto.Adapters.SQL.query!(
      Repo,
      "CREATE TRIGGER cli_extra AFTER INSERT ON cli_command_ledger BEGIN SELECT 1; END",
      []
    )

    assert {:error, %{code: :schema_incompatible}} =
             Gate.check_bound(c.path, c.manifest, "0.1.0", [])
  end

  # cli020 C2 (bugs-4): a staged image whose file is gone (the 24 h prune)
  # leaves the staging table instead of poisoning every later send.
  test "a staged row whose attachment file is gone is removed", c do
    :ok = CommandLedger.ensure!()
    dir = Path.join(Path.dirname(c.path), "c2-config-#{System.unique_integer([:positive])}")
    prior = Application.get_env(:swarm_code_daemon, :domain_config_dir)
    Application.put_env(:swarm_code_daemon, :domain_config_dir, dir)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:swarm_code_daemon, :domain_config_dir, prior),
        else: Application.delete_env(:swarm_code_daemon, :domain_config_dir)

      File.rm_rf!(dir)
    end)

    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0::64>>
    {:ok, kept} = SwarmCode.Domain.Attachments.store("a.png", "image/png", Base.encode64(png))
    {:ok, gone} = SwarmCode.Domain.Attachments.store("b.png", "image/png", Base.encode64(png))
    project = Ecto.UUID.generate()
    conversation = Ecto.UUID.generate()
    :ok = CommandLedger.stage_attachment(project, conversation, kept["id"])
    :ok = CommandLedger.stage_attachment(project, conversation, gone["id"])
    File.rm!(gone["path"])

    assert CommandLedger.staged_attachments(project, conversation) == [kept["id"]]
    assert CommandLedger.staged_attachment_ids() == [kept["id"]]

    assert %{rows: [[1]]} =
             Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM cli_attachment_staging", [])
  end

  # cli020 C3 (bugs-19): the ledger is pruned: rows untouched for 7 days, and
  # unresolved rows of an earlier session, at most 5,000 per call.
  test "prune drops rows older than 7 days and earlier sessions' processing rows" do
    :ok = CommandLedger.ensure!()
    project = Ecto.UUID.generate()
    scope = %Scope{kind: :conversation, id: Ecto.UUID.generate(), generation: 1}
    now = ~U[2026-10-07 12:00:00.000000Z]
    old = DateTime.add(now, -8 * 86_400) |> DateTime.to_iso8601()

    for id <- ["old-1", "old-2", "old-3", "new-1", "stuck-1"],
        do: :new = CommandLedger.admit(project, id, scope, "f")

    for id <- ["old-1", "old-2", "old-3"],
        do: :ok = CommandLedger.complete(project, id, {:ok, %{"value" => %{}}})

    :ok = CommandLedger.complete(project, "new-1", {:ok, %{"value" => %{}}})

    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE cli_command_ledger SET updated_at = ? WHERE request_id LIKE 'old-%'",
      [old]
    )

    # A session that started a minute later keeps the unresolved row (its
    # client may still retry it and must read outcome_unknown) ...
    assert CommandLedger.prune(now, DateTime.add(DateTime.utc_now(), 60)) == 3
    # ... one that started over an hour later drops it.
    assert CommandLedger.prune(now, DateTime.add(DateTime.utc_now(), 3_700)) == 1

    assert %{rows: [["new-1"]]} =
             Ecto.Adapters.SQL.query!(Repo, "SELECT request_id FROM cli_command_ledger", [])
  end

  test "atomic durable reservation admits only one concurrent caller and preserves unknown outcomes" do
    :ok = CommandLedger.ensure!()
    project = Ecto.UUID.generate()
    scope = %Scope{kind: :conversation, id: Ecto.UUID.generate(), generation: 4}

    answers =
      1..8
      |> Task.async_stream(
        fn _ -> CommandLedger.admit(project, "stable", scope, "fingerprint") end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, value} -> value end)

    assert Enum.count(answers, &(&1 == :new)) == 1
    assert Enum.count(answers, &(&1 == {:unresolved, :unknown_outcome})) == 7

    assert {:unresolved, :unknown_outcome} =
             CommandLedger.admit(project, "stable", %{scope | generation: 5}, "fingerprint")

    response = {:ok, %{"op" => "result", "value" => %{"status" => "accepted"}}}
    :ok = CommandLedger.complete(project, "stable", response)

    assert {:replay, ^response} =
             CommandLedger.admit(project, "stable", %{scope | generation: 5}, "fingerprint")

    assert {:conflict, :request_conflict} =
             CommandLedger.admit(project, "stable", scope, "different")
  end

  # The command has run by the time its answer is recorded, so an answer the
  # table cannot hold still completes the row: the same request again has an
  # unknown outcome and is never admitted a second time.
  test "an answer over the size bound completes its row without the answer" do
    :ok = CommandLedger.ensure!()
    project = Ecto.UUID.generate()
    scope = %Scope{kind: :conversation, id: Ecto.UUID.generate(), generation: 1}
    :new = CommandLedger.admit(project, "large", scope, "f")
    large = {:ok, %{"op" => "result", "value" => %{"text" => String.duplicate("x", 140 * 1024)}}}

    assert capture_log(fn -> assert :ok = CommandLedger.complete(project, "large", large) end) =~
             "too large"

    assert %{rows: [["completed", nil]]} =
             Ecto.Adapters.SQL.query!(
               Repo,
               "SELECT status, response_json FROM cli_command_ledger",
               []
             )

    assert {:unresolved, :unknown_outcome} = CommandLedger.admit(project, "large", scope, "f")

    assert {:conflict, :request_conflict} =
             CommandLedger.admit(project, "large", scope, "different")
  end

  test "completing a row that is gone or already completed is logged, not raised" do
    :ok = CommandLedger.ensure!()
    project = Ecto.UUID.generate()
    scope = %Scope{kind: :conversation, id: Ecto.UUID.generate(), generation: 1}
    response = {:ok, %{"op" => "result", "value" => %{"text" => "private words"}}}

    log =
      capture_log(fn -> assert :ok = CommandLedger.complete(project, "never", response) end)

    assert log =~ "a command's row was not completed"
    refute log =~ "private words"

    :new = CommandLedger.admit(project, "once", scope, "f")
    :ok = CommandLedger.complete(project, "once", response)
    other = {:ok, %{"op" => "result", "value" => %{"text" => "other"}}}

    assert capture_log(fn -> assert :ok = CommandLedger.complete(project, "once", other) end) =~
             "a command's row was not completed"

    assert {:replay, ^response} = CommandLedger.admit(project, "once", scope, "f")
  end
end
