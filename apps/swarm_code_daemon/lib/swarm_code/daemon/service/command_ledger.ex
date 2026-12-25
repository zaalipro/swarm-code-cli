defmodule SwarmCode.Daemon.Service.CommandLedger do
  @moduledoc """
  CLI-only durable mutation identity ledger. It is created in the admitted Repo
  connection with `IF NOT EXISTS`; it is intentionally outside the canonical web
  migration manifest. A processing row is never replayed after a restart.
  """
  require Logger
  alias SwarmCode.Domain.Repo
  alias Ecto.Adapters.SQL

  def ensure! do
    {:ok, :ok} =
      Repo.transaction(fn ->
        alias SwarmCode.Daemon.Schema.CliMetadata

        case SQL.query!(Repo, CliMetadata.query(), []).rows |> CliMetadata.validate_rows!() do
          :absent ->
            SQL.query!(Repo, CliMetadata.table_sql(), [])
            SQL.query!(Repo, CliMetadata.index_sql(), [])
            SQL.query!(Repo, updated_only_index_if_not_exists_sql(), [])
            SQL.query!(Repo, CliMetadata.attachments_table_sql(), [])
            SQL.query!(Repo, CliMetadata.attachments_index_sql(), [])
            :ok

          :legacy ->
            SQL.query!(Repo, updated_only_index_if_not_exists_sql(), [])
            SQL.query!(Repo, CliMetadata.attachments_table_sql(), [])
            SQL.query!(Repo, CliMetadata.attachments_index_sql(), [])
            :ok

          :present_without_updated_only_idx ->
            SQL.query!(Repo, updated_only_index_if_not_exists_sql(), [])
            :ok

          :present ->
            :ok
        end
      end)

    :ok
  end

  defp updated_only_index_if_not_exists_sql do
    "CREATE INDEX IF NOT EXISTS cli_command_ledger_updated_only_idx ON cli_command_ledger(updated_at)"
  end

  @doc "Persist an attachment staged for the next message in this conversation."
  def stage_attachment(project_id, conversation_id, attachment_id)
      when is_binary(project_id) and is_binary(conversation_id) and is_binary(attachment_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond) |> DateTime.to_iso8601()

    SQL.query(
      Repo,
      "INSERT OR IGNORE INTO cli_attachment_staging (project_id, conversation_id, attachment_id, inserted_at) VALUES (?, ?, ?, ?)",
      [project_id, conversation_id, attachment_id, now]
    )

    :ok
  end

  @doc """
  Load staged attachment ids for a conversation after a backend restart.

  cli020 C2 (bugs-4): a row whose attachment file is gone (the desktop's
  24-hour prune, a manual delete) is deleted here instead of being returned,
  so it cannot refuse every later send.
  """
  def staged_attachments(project_id, conversation_id)
      when is_binary(project_id) and is_binary(conversation_id) do
    case SQL.query(
           Repo,
           "SELECT attachment_id FROM cli_attachment_staging WHERE project_id = ? AND conversation_id = ? ORDER BY inserted_at, attachment_id LIMIT 64",
           [project_id, conversation_id]
         ) do
      {:ok, %{rows: rows}} ->
        {present, gone} =
          rows
          |> Enum.map(&List.first/1)
          |> Enum.split_with(&match?({:ok, _, _}, SwarmCode.Domain.Attachments.path(&1)))

        consume_attachments(project_id, conversation_id, gone)
        Enum.take(present, 4)

      _ ->
        []
    end
  end

  @doc """
  cli020 C2: every attachment id still staged in any conversation, so the boot
  prune of abandoned attachments keeps them (A'3). Bounded to 10,000 ids.
  """
  @spec staged_attachment_ids() :: [String.t()]
  def staged_attachment_ids do
    case SQL.query(
           Repo,
           "SELECT DISTINCT attachment_id FROM cli_attachment_staging ORDER BY attachment_id LIMIT 10000",
           []
         ) do
      {:ok, %{rows: rows}} -> Enum.map(rows, &List.first/1)
      _ -> []
    end
  end

  @doc "Consume staged attachment ids after a message starts."
  def consume_attachments(project_id, conversation_id, attachment_ids)
      when is_binary(project_id) and is_binary(conversation_id) and is_list(attachment_ids) do
    ids = attachment_ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if ids != [] do
      placeholders = Enum.map_join(ids, ",", fn _ -> "?" end)

      SQL.query(
        Repo,
        "DELETE FROM cli_attachment_staging WHERE project_id = ? AND conversation_id = ? AND attachment_id IN (" <>
          placeholders <> ")",
        [project_id, conversation_id | ids]
      )
    end

    :ok
  end

  @prune_days 7
  @prune_batch 5_000
  # A request lives at most 600 s (`timeout_ms`); an earlier session's
  # unresolved row older than this can no longer be retried by its client.
  @stale_processing_s 3_600

  @doc """
  cli020 C3 (bugs-19): delete ledger rows untouched for 7 days before `now`,
  and `processing` rows of an earlier session: last touched before
  `epoch_started_at` (the table has no epoch column; the session's start
  stands for it) and more than an hour before it, longer than any request
  lives, so a client retrying one still gets `outcome_unknown` and never a
  second execution. At most 5,000 rows per call; the count deleted.
  """
  @spec prune(DateTime.t(), DateTime.t() | nil) :: non_neg_integer()
  def prune(%DateTime{} = now, epoch_started_at \\ nil) do
    cutoff = now |> DateTime.add(-@prune_days * 86_400) |> stamp()

    epoch =
      if epoch_started_at,
        do: epoch_started_at |> DateTime.add(-@stale_processing_s) |> stamp(),
        else: ""

    case SQL.query(
           Repo,
           """
           DELETE FROM cli_command_ledger WHERE rowid IN (
             SELECT rowid FROM cli_command_ledger
             WHERE updated_at < ?1 OR (status = 'processing' AND updated_at < ?2)
             LIMIT ?3)
           """,
           [cutoff, epoch, @prune_batch]
         ) do
      {:ok, %{num_rows: n}} -> n
      _ -> 0
    end
  end

  defp stamp(at), do: at |> DateTime.truncate(:microsecond) |> DateTime.to_iso8601()

  @doc "Admit a mutation exactly once; a processing row is unresolved and never replayed."
  def admit(project_id, request_id, scope, fingerprint) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond) |> DateTime.to_iso8601()

    result =
      SQL.query(
        Repo,
        """
          INSERT INTO cli_command_ledger
            (project_id, request_id, scope_kind, scope_id, scope_generation, fingerprint, status, inserted_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, 'processing', ?, ?)
        """,
        [
          project_id,
          request_id,
          Atom.to_string(scope.kind),
          scope.id,
          scope.generation,
          fingerprint,
          now,
          now
        ]
      )

    case result do
      {:ok, %{num_rows: 1}} -> :new
      {:error, _} -> existing(project_id, request_id, fingerprint)
    end
  end

  # The largest answer a row holds (`existing/3` reads no larger one).
  @max_response_bytes 131_072

  @doc """
  Record the answer of a command that has run. The command cannot be taken back,
  so nothing here fails it: an answer over the size bound completes its row
  without the answer, and a row that was not written is logged. Either way the
  same request again has an unknown outcome and never runs a second time.
  """
  @spec complete(String.t(), String.t(), {:ok, map()} | {:error, map()}) :: :ok
  def complete(project_id, request_id, response) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond) |> DateTime.to_iso8601()

    case SQL.query(
           Repo,
           "UPDATE cli_command_ledger SET status = 'completed', response_json = ?, updated_at = ? WHERE project_id = ? AND request_id = ? AND status = 'processing'",
           [stored(response), now, project_id, request_id]
         ) do
      {:ok, %{num_rows: 1}} ->
        :ok

      {:ok, %{num_rows: rows}} ->
        Logger.warning("cli ledger: a command's row was not completed (#{rows} rows matched)")

      {:error, error} ->
        Logger.warning(
          "cli ledger: a command's row was not completed (#{inspect(error.__struct__)})"
        )
    end
  end

  defp stored(response) do
    encoded = Jason.encode!(pack(response))

    if byte_size(encoded) <= @max_response_bytes do
      encoded
    else
      Logger.warning(
        "cli ledger: a command's answer is too large to keep (#{byte_size(encoded)} bytes)"
      )

      nil
    end
  end

  defp pack({:ok, body}), do: %{"tag" => "ok", "body" => body}
  defp pack({:error, body}), do: %{"tag" => "error", "body" => body}
  defp unpack(%{"tag" => "ok", "body" => body}), do: {:ok, body}
  defp unpack(%{"tag" => "error", "body" => body}), do: {:error, body}

  defp existing(project_id, request_id, fingerprint) do
    case SQL.query(
           Repo,
           "SELECT fingerprint, status, CASE WHEN length(cast(response_json as blob)) <= #{@max_response_bytes} THEN response_json END FROM cli_command_ledger WHERE project_id = ? AND request_id = ?",
           [project_id, request_id]
         ) do
      {:ok, %{rows: [[^fingerprint, "completed", json]]}} when is_binary(json) ->
        case Jason.decode(json) do
          {:ok, %{"tag" => tag, "body" => body} = packed}
          when tag in ["ok", "error"] and is_map(body) ->
            {:replay, unpack(packed)}

          _ ->
            {:unresolved, :unknown_outcome}
        end

      {:ok, %{rows: [[^fingerprint, "completed", _]]}} ->
        {:unresolved, :unknown_outcome}

      {:ok, %{rows: [[^fingerprint, "processing", _]]}} ->
        {:unresolved, :unknown_outcome}

      {:ok, %{rows: [[_other, _, _]]}} ->
        {:conflict, :request_conflict}

      _ ->
        {:unresolved, :unknown_outcome}
    end
  end
end
