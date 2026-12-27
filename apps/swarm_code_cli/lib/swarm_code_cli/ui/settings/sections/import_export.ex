defmodule SwarmCodeCLI.UI.Settings.Sections.ImportExport do
  @moduledoc """
  pass74 U3-13 (spec §2.22, sketch §4.15): Import & export.

    * `▸ Export settings…` opens the export page: the file (default
      `~/ncode-settings-YYYY-MM-DD.json`), one toggle per scope (global
      values, terminal, this project, providers and search providers without
      keys, MCP servers, pricing, language servers, desktop keys), *include
      plain MCP values* (off: every MCP env/header value is written as
      `<secret: set>`; secret-shaped values always are), then `▸ Export`.
      Never secrets.
    * `▸ Import settings…` asks for a file, reads it (`import.preview`) and
      shows `key · now · after` with ticks, paged from the task's result;
      `Enter` applies the ticked rows only (scalars as one undoable batch;
      records never carry keys: paste the key after import).
    * `▸ Reset everything to defaults…` asks for the typed word `reset`.

  The pages' own state (the path, the scopes, the ticks) lives in the page's
  `sub`, so it is pure and survives a redraw.
  """

  use SwarmCodeCLI.UI.Settings.Section, id: :import_export

  alias SwarmCodeCLI.UI.Settings.{Confirm, Page, Row, Rows}
  alias SwarmCodeCLI.UI.Settings.IntegrationRows, as: R

  # pass 89a (B13): `awaiting` is the `{action, target}` of the preview this
  # page asked for until its answer binds `task_id` (`Responses.bind_page/3`);
  # `answered` holds the task ids of that wait's answers, newest first.
  @fresh_import %{path: "", awaiting: nil, answered: [], task_id: nil, ticks: nil, cursor: nil}
  @name_export "Type the file to export"

  @scopes [
    {"global", "Global values", true},
    {"terminal", "Terminal (cli.json)", true},
    {"project", "This project (approvals, always-allowed commands)", true},
    {"providers", "Providers (no keys)", true},
    {"search", "Search providers (no keys)", true},
    {"mcp", "MCP servers", true},
    {"pricing", "Pricing", true},
    {"lsp", "Language servers", true},
    {"desktop_keys", "Desktop keys", true}
  ]

  @impl true
  def loads(_ctx), do: []

  @impl true
  def rows(ctx) do
    Rows.registry(ctx, :import_export)
    |> Enum.map(fn
      %Row{key: "transfer.reset_everything"} = row ->
        %Row{row | lines: row.lines ++ [[{"asks you to type reset · not undoable", :text_faint}]]}

      row ->
        row
    end)
  end

  @impl true
  def title(%{page: %Page{sub: {:export, _}}}), do: "Import & export › Export"
  def title(%{page: %Page{sub: {:import, _}}}), do: "Import & export › Import"
  def title(_ctx), do: "Import & export"

  # --------------------------------------------------------------- export

  @doc "The export page's starting state (the date comes from `ctx.now`)."
  @spec export_state(integer()) :: map()
  def export_state(now_ms) do
    date = now_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date() |> Date.to_iso8601()

    %{
      path: "~/ncode-settings-#{date}.json",
      scopes: for({id, _label, on?} <- @scopes, on?, do: id),
      plain: false,
      overwrite: false
    }
  end

  @impl true
  def sub_rows(_ctx, {:export, state}) do
    [
      %Row{
        id: "exp:path",
        kind: :setting,
        label: "File",
        value: [{state.path, :text_primary}],
        editor: {SwarmCodeCLI.UI.Settings.Editors.Text, %{value: state.path}},
        keys: [{"Enter", :enter, "change the file"}],
        target: {:export, :path}
      },
      Row.heading("what goes in · never secrets")
    ] ++
      Enum.map(@scopes, fn {id, label, _} ->
        on? = id in state.scopes

        %Row{
          id: "exp:scope:" <> id,
          kind: :setting,
          label: label,
          value: [
            {if(on?, do: "[✓]", else: "[ ]"), if(on?, do: :text_primary, else: :text_muted)}
          ],
          target: {:export, {:scope, id}},
          keys: [{"Space", :toggle, "include or leave out"}]
        }
      end) ++
      [
        %Row{
          id: "exp:plain",
          kind: :setting,
          label: "Include plain MCP values",
          value: [{if(state.plain, do: "[✓] on", else: "[ ] off"), :text_muted}],
          lines: [
            [
              {"off: every MCP env and header value is written as <secret: set>; values shaped like secrets always are",
               :text_faint}
            ]
          ],
          target: {:export, :plain},
          keys: [{"Space", :toggle, "switch"}]
        },
        %Row{
          id: "exp:overwrite",
          kind: :setting,
          label: "Replace the file if it exists",
          value: [{if(state.overwrite, do: "[✓] yes", else: "[ ] no"), :text_muted}],
          target: {:export, :overwrite},
          keys: [{"Space", :toggle, "switch"}]
        },
        %Row{
          id: "exp:go",
          kind: :action,
          label: "Export",
          value: [{"#{length(state.scopes)} parts to #{state.path}", :text_muted}],
          target: {:export, :go},
          keys: [{"Enter", :enter, "export now"}]
        }
      ]
  end

  def sub_rows(ctx, {:import, state}), do: import_rows(ctx, state)
  def sub_rows(_ctx, _sub), do: []

  @impl true
  def act(ctx, %Row{key: "transfer.export"}, verb) when verb in [:open, :enter, :open_row],
    do: [{:open, %Page{section: :import_export, sub: {:export, export_state(ctx.now)}}}]

  def act(_ctx, %Row{key: "transfer.import"}, verb) when verb in [:open, :enter, :open_row],
    do: [{:open, %Page{section: :import_export, sub: {:import, @fresh_import}}}]

  def act(ctx, %Row{key: "transfer.reset_everything"}, verb)
      when verb in [:open, :enter, :open_row] do
    cli_keys = Map.keys(ctx.prefs || %{}) -- ["x-unknown"]

    [
      {:confirm,
       %Confirm{
         id: "reset-everything",
         title: "Reset everything to defaults?",
         lines: [
           "Every global value and every terminal preference goes back to its default.",
           "Secrets, providers, MCP servers, sessions and projects are not touched.",
           "#{length(cli_keys)} terminal preferences in cli.json · keys this CLI does not know are kept."
         ],
         safe: "Cancel",
         danger: "R  Reset everything",
         letter: "R",
         undoable?: false,
         typed: "reset",
         opener: "key:transfer.reset_everything"
       }, then: reset_everything_ops(ctx)}
    ]
  end

  def act(ctx, %Row{target: {:export, part}} = row, verb) do
    state = sub_state(ctx, :export)

    case {part, verb} do
      {{:scope, id}, v} when v in [:toggle, :open, :enter, :open_row] ->
        scopes =
          if id in state.scopes, do: List.delete(state.scopes, id), else: state.scopes ++ [id]

        reopen(:export, %{state | scopes: order(scopes)}, row.id)

      {:plain, v} when v in [:toggle, :open, :enter, :open_row] ->
        reopen(:export, %{state | plain: not state.plain}, row.id)

      {:overwrite, v} when v in [:toggle, :open, :enter, :open_row] ->
        reopen(:export, %{state | overwrite: not state.overwrite}, row.id)

      {:go, v} when v in [:open, :enter, :open_row] ->
        case {state.scopes, local_path(state.path, ctx.launch_facts)} do
          {[], _} ->
            [{:toast, "Pick at least one part to export", :warning}]

          # pass 89a (GB3-F102): an empty name is never the current folder.
          {_, {:ok, ""}} ->
            [{:toast, @name_export, :warning}]

          {_, {:error, words}} ->
            [{:toast, words, :warning}]

          {_, {:ok, path}} ->
            [
              {:task, "export", %{"path" => path},
               %{
                 "scopes" => state.scopes,
                 "terminal" => if("terminal" in state.scopes, do: ctx.prefs || %{}, else: %{}),
                 "mcp_plain_values" => state.plain,
                 "overwrite" => state.overwrite
               }}
            ]
        end

      _ ->
        :default
    end
  end

  def act(ctx, %Row{target: {:import, part}} = row, verb), do: import_act(ctx, row, part, verb)

  def act(_ctx, _row, _verb), do: :default

  @impl true
  def commit(ctx, %Row{target: {:export, :path}} = row, value) when is_binary(value) do
    case String.trim(value) do
      # pass 89a (GB3-F102): clearing the name keeps the file it had.
      "" ->
        [{:toast, @name_export, :warning}]

      path ->
        state = sub_state(ctx, :export)
        reopen(:export, %{state | path: path}, row.id)
    end
  end

  def commit(ctx, %Row{target: {:import, :path}}, value) when is_binary(value) do
    path = String.trim(value)

    case local_path(path, ctx.launch_facts) do
      {:ok, ""} ->
        [{:toast, "Type the file to import", :warning}]

      {:error, words} ->
        [{:toast, words, :warning}]

      {:ok, absolute} ->
        state = sub_state(ctx, :import)
        target = %{"path" => absolute}

        # pass 89a (B13, GB3-F101): the page waits for this very preview; the
        # answer binds its task id here (`Responses`), so an older preview, of
        # this file or the one typed before, is never shown or applied.
        state =
          Map.merge(state, %{
            path: path,
            awaiting: {"import.preview", target},
            answered: [],
            task_id: nil,
            ticks: nil
          })

        # The terminal rows compare with this terminal's cli.json (QA F-20).
        [{:task, "import.preview", target, %{"terminal" => ctx.prefs || %{}}}] ++
          reopen(:import, state, "imp:path")
    end
  end

  def commit(_ctx, _row, _value), do: :default

  @doc """
  pass 89a (Gate B C00, F42): the path a settings command reads or writes.

  The command runs where the session's backend runs, which is ncode serve's VM
  when attached, so a relative name or `~` is made absolute here, against the
  terminal's own folder and home. Both are owner facts (`launch_facts` `cwd`
  and `home`, from `PersistedSession.launch_facts/3`): this reads no
  environment and no working folder, so the same state and action give the
  same command. `~` and `~/…` are the home; any other relative name (`~name`
  included, as `Path.expand/1` reads it) is under the folder. An empty name
  stays empty. A fact that is missing, or not absolute, refuses the name with
  words (an absolute name still works). The row keeps the name as typed.
  """
  @spec local_path(String.t(), map() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def local_path(path, facts) when is_binary(path) do
    facts = facts || %{}

    cond do
      path == "" ->
        {:ok, ""}

      path == "~" or String.starts_with?(path, "~/") ->
        under(facts, :home, String.replace_prefix(path, "~", "."))

      Path.type(path) == :absolute ->
        {:ok, Path.expand(path, "/")}

      true ->
        under(facts, :cwd, path)
    end
  end

  defp under(facts, fact, relative) do
    case Map.get(facts, fact) do
      base when is_binary(base) and base != "" ->
        if Path.type(base) == :absolute,
          do: {:ok, Path.expand(relative, base)},
          else: unknown(fact)

      _ ->
        unknown(fact)
    end
  end

  defp unknown(:home), do: {:error, "Type the whole path: this terminal's home is not known"}
  defp unknown(:cwd), do: {:error, "Type the whole path: this terminal's folder is not known"}

  # --------------------------------------------------------------- import

  defp import_rows(ctx, state) do
    path_row = %Row{
      id: "imp:path",
      kind: :setting,
      label: "File",
      value: [
        {if(state.path == "", do: "type the file to read", else: state.path),
         if(state.path == "", do: :text_ghost, else: :text_primary)}
      ],
      editor: {SwarmCodeCLI.UI.Settings.Editors.Text, %{value: state.path}},
      target: {:import, :path},
      keys: [{"Enter", :enter, "choose the file"}]
    }

    case preview(ctx, state) do
      nil ->
        [path_row | task_line(ctx, state)]

      {task_id, rows, summary} ->
        ticks = ticks(state, rows)
        count = Enum.count(rows, &(&1.status == "change" and MapSet.member?(ticks, &1.id)))

        head = %Row{
          id: "imp-head",
          kind: :heading,
          label: "",
          columns: [
            {"✓", :text_faint, 1},
            {"key or record", :text_faint, 1},
            {"now", :text_faint, 2},
            {"after", :text_faint, 2}
          ]
        }

        body = Enum.map(rows, &preview_row(&1, ticks))

        apply_row = %Row{
          id: "imp:apply",
          kind: :action,
          label: "Apply #{count} #{if count == 1, do: "change", else: "changes"}",
          value: [{"scalars are one undo step · records never carry keys", :text_muted}],
          target: {:import, {:apply, task_id}},
          keys: [{"Enter", :enter, "apply the ticked rows"}]
        }

        # A page opened afresh shows this terminal's newest preview: it names
        # that preview's file, the page has none typed.
        shown = if state.path == "", do: task_path(ctx, task_id), else: state.path

        [Row.info("imp-summary", summary_words(summary, shown)), path_row, head] ++
          body ++ [apply_row] ++ applied_rows(ctx, task_id, rows)
    end
  end

  # What became of the preview's newest import: how much was written, what was
  # refused and why, and what is left to paste.
  defp applied_rows(ctx, preview_id, rows) do
    applied =
      ctx
      |> R.tasks()
      |> Enum.filter(fn {_id, t} ->
        R.field(t, "action") == "import.apply" and
          get(R.field(t, "attributes"), :preview_id) == preview_id
      end)
      |> Enum.max_by(fn {_id, t} -> R.field(t, "received_at_ms") || 0 end, fn -> nil end)

    with {id, _task} <- applied, %{state: state} = task <- task(ctx, id) do
      case state do
        "running" ->
          [Row.info("imp-applied", "◷ importing", role: :info)]

        "done" ->
          view = ctx.data |> Map.get(:task_views, %{}) |> Map.get(id)
          results = (get(view, :pages) || %{}) |> Map.values() |> Enum.concat()
          answer_rows(results, view |> get(:summary) |> get(:counts), rows)

        _ ->
          words = task.message || "the import did not finish"
          [Row.info("imp-applied", "✗ " <> words, role: :error)]
      end
    else
      _ -> []
    end
  end

  defp answer_rows([], _counts, _rows), do: []

  # The counts are of the whole import, the results its first page: the
  # service puts first what there is to read.
  defp answer_rows(results, counts, rows) do
    names = Map.new(rows, &{&1.id, &1.key})
    counts = counts || Enum.frequencies_by(results, &get(&1, :status))
    all = counts |> Map.values() |> Enum.sum()
    done = (get(counts, :accepted) || 0) + (get(counts, :unchanged) || 0)

    [
      Row.info(
        "imp-applied",
        "✓ Imported: #{done} changed, #{all - done} not",
        role: :success
      )
      | Enum.flat_map(results, fn result ->
          id = to_string(get(result, :id))
          message = get(result, :message)
          words = Enum.join([names[id] || id | List.wrap(message)], " · ")

          cond do
            get(result, :status) not in ["accepted", "unchanged"] ->
              [Row.info("imp-applied:" <> id, "✗ " <> words, role: :error)]

            message != nil ->
              [Row.info("imp-applied:" <> id, words, role: :warning)]

            true ->
              []
          end
        end)
    ]
  end

  defp task_path(ctx, task_id) do
    target = R.field(Map.get(R.tasks(ctx), task_id), "target")
    to_string(R.field(target, "path") || "")
  end

  defp task_line(ctx, state) do
    case state.task_id && task(ctx, state.task_id) do
      %{state: "failed", message: message} ->
        [Row.info("imp-failed", "✗ " <> (message || "Couldn't read that file"), role: :error)]

      %{state: s} when s in ["running", :running] ->
        [Row.info("imp-running", "◷ reading #{state.path}", role: :info)]

      # pass 89a: the "reading" line went away without a word when its
      # preview ran out of time (the service's 10 s) or was stopped (a later
      # start for the same file, `Tasks.start/2`, or a `task.cancel`).
      %{state: "timeout", message: message} ->
        [Row.info("imp-failed", "✗ " <> (message || "no answer in time"), role: :error)]

      %{state: "cancelled"} ->
        [
          Row.info("imp-failed", "✗ stopped before it finished reading #{state.path}",
            role: :error
          )
        ]

      _ ->
        []
    end
  end

  defp preview_row(row, ticks) do
    tickable? = row.status == "change"
    on? = tickable? and MapSet.member?(ticks, row.id)

    {mark, after_text, after_role} =
      case row.status do
        "change" -> {if(on?, do: "[✓]", else: "[ ]"), row.after, :text_primary}
        "same" -> {"   ", "#{row.after}   same", :text_faint}
        "invalid" -> {"  ✗", "#{row.after}   #{row.message || "not applied"}", :error}
        "secret_skipped" -> {"   ", "paste the key after import", :text_faint}
        _ -> {"   ", row.after, :text_muted}
      end

    %Row{
      id: "imp:" <> row.id,
      kind: :record,
      label: row.key,
      columns: [
        {mark, if(on?, do: :text_primary, else: :text_muted), 1},
        {row.key, :text_primary, 1},
        {row.now, :text_muted, 2},
        {after_text, after_role, 2}
      ],
      state: if(tickable?, do: :normal, else: :readonly),
      target: {:import, {:tick, row.id}},
      keys: if(tickable?, do: [{"Space", :toggle, "tick"}, {"A", :all_on, "tick all"}], else: [])
    }
  end

  defp import_act(ctx, row, part, verb) do
    state = sub_state(ctx, :import)

    # pass 89a (B13 round 4): ticks belong to the preview shown, so a tick
    # binds the page to it (`task_id`): a page opened afresh draws this
    # terminal's newest preview at every draw, and a newer one arriving later
    # took the ticks, which name rows by their place. With no preview shown
    # there is nothing to tick.
    case {part, verb, preview(ctx, state)} do
      {{:tick, id}, v, {shown, rows, _}} when v in [:toggle, :open, :enter, :open_row] ->
        ticks = ticks(state, rows)

        ticks =
          if MapSet.member?(ticks, id), do: MapSet.delete(ticks, id), else: MapSet.put(ticks, id)

        reopen(:import, %{state | ticks: ticks, task_id: shown}, row.id)

      {_, :all_on, {shown, rows, _}} ->
        ids = for r <- rows, r.status == "change", into: MapSet.new(), do: r.id
        reopen(:import, %{state | ticks: ids, task_id: shown}, row.id)

      {{:apply, task_id}, v, shown} when v in [:open, :enter, :open_row] ->
        {_task, rows, _} = shown || {nil, [], nil}

        ids =
          for r <- rows, r.status == "change", MapSet.member?(ticks(state, rows), r.id), do: r.id

        cond do
          ids == [] ->
            [{:toast, "Nothing is ticked", :info}]

          length(ids) > 20 and state.cursor != :confirmed ->
            [
              {:confirm,
               %Confirm{
                 id: "import-apply",
                 title: "Apply #{length(ids)} changes?",
                 lines: [
                   "The table above is what changes. Scalars are one undo step; records are not undoable."
                 ],
                 safe: "Cancel",
                 danger: "A  Apply #{length(ids)} changes",
                 letter: "A",
                 opener: row.id
               }, then: apply_ops(task_id, ids, rows)}
            ]

          true ->
            apply_ops(task_id, ids, rows)
        end

      _ ->
        :default
    end
  end

  defp apply_ops(task_id, ids, rows) do
    task = {:task, "import.apply", nil, %{"preview_id" => task_id, "rows" => ids}}

    # the terminal's rows are this client's cli.json (§2.22: client-side apply)
    cli =
      for row <- rows,
          row.id in ids,
          row.scope == "terminal",
          name = cli_name(row.key),
          name != nil,
          into: %{},
          do: {name, row.raw_after}

    if cli == %{}, do: [task], else: [task, {:cli_write, cli}]
  end

  defp cli_name(key) do
    case SwarmCode.Settings.Registry.fetch(key) do
      {:ok, %{storage: {:cli, name}}} -> name
      _ -> nil
    end
  end

  @doc false
  # pass 89a (B13): the preview is the task the page's own answer bound
  # (`task_id`); while that answer is awaited, none (never an older one of
  # this file or of the file typed before); on a page opened afresh, this
  # terminal's newest preview that read its file, until a tick binds the page
  # to the one shown (`import_act/4`).
  #
  # A table is drawn only for a preview whose task is done (B13 round 3): the
  # end of a task that failed, timed out or was stopped also asks for its
  # view, which the service answers with no rows, so the page drew an empty
  # table and "Apply 0 changes" over the task's ✗ line (`task_line/2`).
  def preview(ctx, state) do
    task_id =
      cond do
        is_binary(Map.get(state, :task_id)) -> state.task_id
        Map.get(state, :awaiting) != nil -> nil
        true -> latest_preview(ctx)
      end

    with id when is_binary(id) <- task_id,
         %{state: "done"} <- task(ctx, id),
         %{} = view <- ctx.data |> Map.get(:task_views, %{}) |> Map.get(id) do
      rows =
        view
        |> Map.get(:pages, %{})
        |> Enum.sort_by(fn {cursor, _} -> to_string(cursor) end)
        |> Enum.flat_map(fn {_cursor, rows} -> rows end)
        |> Enum.map(&preview_item/1)

      {id, rows, Map.get(view, :summary)}
    else
      _ -> nil
    end
  end

  # The layer's task entries are string-keyed (`Responses.track/4`); only a
  # preview this terminal asked for (`mine`) is one it may apply, and only one
  # that read its file (`done`) has rows: a newer one that failed, timed out
  # or was stopped is passed over, never drawn as an empty table.
  defp latest_preview(ctx) do
    ctx
    |> R.tasks()
    |> Enum.filter(fn {_id, t} ->
      R.field(t, "action") == "import.preview" and R.field(t, "mine") == true and
        to_string(R.field(t, "state")) == "done"
    end)
    |> Enum.max_by(fn {_id, t} -> R.field(t, "received_at_ms") || 0 end, fn -> nil end)
    |> case do
      nil -> nil
      {id, _} -> id
    end
  end

  defp preview_item(row) do
    %{
      id: to_string(get(row, :id)),
      key: to_string(get(row, :key_or_record) || get(row, :key) || "?"),
      now: words(get(row, :now)),
      after: words(get(row, :after)),
      status: to_string(get(row, :status) || "change"),
      message: get(row, :message),
      scope: to_string(get(row, :scope) || ""),
      raw_after: get(row, :after)
    }
  end

  defp ticks(%{ticks: %MapSet{} = ticks}, _rows), do: ticks

  defp ticks(_state, rows),
    do: for(r <- rows, r.status == "change", into: MapSet.new(), do: r.id)

  @count_words [
    {:values, "value", "values"},
    {:providers, "provider", "providers"},
    {:search_providers, "search provider", "search providers"},
    {:mcp_servers, "MCP server", "MCP servers"},
    {:pricing, "price", "prices"},
    {:lsp_servers, "language server", "language servers"},
    {:desktop_keys, "desktop key", "desktop keys"}
  ]

  # pass 89a: the service's import preview summary is the rows by status
  # (`Transfer`'s `%{"counts" => %{status => n}, "rows" => n}`).
  @status_words [
    {"change", "change", "changes"},
    {"same", "same", "same"},
    {"invalid", "not applied", "not applied"},
    {"secret_skipped", "key to paste", "keys to paste"}
  ]

  @doc """
  The preview's header words: `Import · <path> · 2 changes, 1 same` from the
  service's counts by status, or `· 71 values, 3 providers` from counts by kind.
  """
  @spec summary_words(map() | nil, String.t()) :: String.t()
  def summary_words(summary, path) do
    summary = summary || %{}
    by_status = get(summary, :counts)
    by_status = if is_map(by_status), do: by_status, else: %{}

    counts =
      for {key, one, many} <- @count_words,
          n = get(summary, key),
          is_integer(n) and n > 0,
          do: "#{n} #{if n == 1, do: one, else: many}"

    counts =
      counts ++
        for {status, one, many} <- @status_words,
            n = Map.get(by_status, status),
            is_integer(n) and n > 0,
            do: "#{n} #{if n == 1, do: one, else: many}"

    Enum.join(
      ["Import", path] ++ if(counts == [], do: [], else: [Enum.join(counts, ", ")]),
      " · "
    )
  end

  defp words(nil), do: "—"
  defp words(value) when is_binary(value), do: value
  defp words(value) when is_boolean(value), do: if(value, do: "on", else: "off")
  defp words(value) when is_number(value), do: to_string(value)
  defp words(value) when is_list(value), do: Enum.map_join(value, ", ", &words/1)
  defp words(value), do: value |> inspect() |> String.slice(0, 60)

  # ---------------------------------------------------------------- helpers

  @reset_words "Every value is back to its default · no undo"

  # §3.3.4: the reset names every changed global value with its snapshot base
  # (a value changed since conflicts and nothing is written); the cli.json half
  # says nothing when the database half speaks, so the last word is the reset's.
  defp reset_everything_ops(ctx) do
    keys = changed_global_keys(ctx)
    cli = reset_cli(ctx)

    values =
      if keys == [],
        do: [],
        else: [
          {:command, "values.reset", nil, %{"keys" => keys},
           %{expected: Map.new(keys, &{&1, base(ctx, &1)}), toast: @reset_words, undo: false}}
        ]

    cli =
      case cli do
        [] ->
          []

        [{:cli_write, changes}] ->
          [{:cli_write, changes, %{toast: if(values == [], do: @reset_words)}}]
      end

    case values ++ cli do
      [] -> [{:toast, "Nothing to reset: every value is its default", :text_muted}]
      ops -> ops
    end
  end

  defp changed_global_keys(ctx) do
    values = (ctx.data && ctx.data.values) || %{}

    for entry <- SwarmCode.Settings.Registry.all(),
        entry.home == :global and entry.resettable and
          SwarmCode.Settings.Entry.writable?(entry) and not match?({:cli, _}, entry.storage),
        %{winner: winner} <- [Map.get(values, entry.key)],
        winner not in [:default, nil],
        do: entry.key
  end

  defp base(ctx, key) do
    case Map.get(ctx.data.values, key) do
      %{base: base} when base not in [nil, :absent] -> base
      _ -> %{"$any" => true}
    end
  end

  defp reset_cli(ctx) do
    known = known_cli_names()

    changes =
      for {name, _} <- ctx.prefs || %{}, name in known, into: %{}, do: {name, :remove}

    if changes == %{}, do: [], else: [{:cli_write, changes}]
  end

  defp known_cli_names,
    do: for(%{storage: {:cli, name}} <- SwarmCode.Settings.Registry.cli_entries(), do: name)

  defp reopen(kind, state, cursor),
    do: [:back, {:open, %Page{section: :import_export, sub: {kind, state}, cursor: cursor}}]

  defp sub_state(%{page: %Page{sub: {kind, state}}}, kind), do: state

  defp sub_state(ctx, :export), do: export_state(ctx.now)
  defp sub_state(_ctx, :import), do: @fresh_import

  defp order(scopes), do: for({id, _, _} <- @scopes, id in scopes, do: id)

  # The layer keeps a task as a string-keyed map (`Responses.track/4`).
  defp task(ctx, id) do
    case Map.get(R.tasks(ctx), id) do
      nil -> nil
      t -> %{state: to_string(R.field(t, "state")), message: R.field(t, "message")}
    end
  end

  defp get(nil, _key), do: nil
  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp get(_other, _key), do: nil
end
