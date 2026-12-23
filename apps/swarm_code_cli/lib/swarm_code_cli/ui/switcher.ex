defmodule SwarmCodeCLI.UI.Switcher.Entry do
  @moduledoc "Stable switcher catalogue row with a stored semantic target."
  # `title` and `detail` are the two halves of `label` ("Fix login" and
  # "3 runs · live") for a surface that draws them apart; `current?` marks the
  # conversation or model in use.
  # `order` keeps a source's own order among equally good matches (the
  # service lists conversations newest first); 0 for everything else.
  # `search` holds extra words a query may match (cli74: a setting's key
  # and synonyms), never drawn.
  defstruct [
    :id,
    :label,
    :kind,
    :target,
    :title,
    :detail,
    recent?: false,
    current?: false,
    # cli020 E9: listed before every other match (the retry of a failed run).
    pinned?: false,
    # cli020 E20: words at the row's right edge (a conversation's age) and a
    # dim second line under it (its last prompt).
    right: nil,
    subline: nil,
    order: 0,
    search: nil
  ]

  @type t :: %__MODULE__{}
end

defmodule SwarmCodeCLI.UI.Switcher do
  @moduledoc "Closed-prefix, deterministic switcher over destinations supported by this spike."
  alias SwarmCodeCLI.UI.{
    Drafts,
    Editor,
    FieldEditors,
    ModelPicker,
    MutationState,
    RequestResolver,
    State
  }

  alias SwarmCodeCLI.UI.Projector.Panel.Model
  alias SwarmCodeCLI.UI.Reducer.Commands
  alias SwarmCodeCLI.UI.Switcher.Entry

  @kinds [
    :command,
    :conversation,
    :research,
    :run,
    :action,
    :settings,
    # cli020 E9: `/search` hits (C8), under the `?` prefix.
    :search
  ]

  # cli74: one row per setting, listed only once two characters are typed or
  # under `>settings:`, and always below every other row.
  @setting_min_query 2
  def open(state, _opener), do: {:switcher, elem(State.next_id(state, :layer), 0)}

  def field_key({kind, id}) when kind in [:switcher, :jump, :action_menu],
    do: {:layer_query, id, kind}

  def field_key({:region_filter, id}), do: {:region_filter, id}
  def field_key({:model_picker, _, _} = layer), do: ModelPicker.field_key(layer)
  def field_key(_), do: nil

  def catalogue(state) do
    local = [
      entry("Activity", :action, {:local, {:navigate, :activity}}, true),
      entry("Help", :action, {:local, {:open_layer, :help}}, true),
      %{
        entry("Keys: see or change one", :action, {:local, :key_window}, true)
        | search: "keys keybindings keyboard shortcuts bindings remap change"
      },
      %{
        entry("Run mode: next", :action, {:local, {:cycle_run_mode}})
        | search: "run mode build plan ultra consensus assistant next"
      },
      %{
        entry("Sessions: rename, archive, delete…", :action, {:local, :open_sessions}, true)
        | search: "sessions conversations rename archive delete export fork pin manage"
      },
      entry("Quit", :action, {:local, {:quit_requested, :detach}}),
      entry("New conversation", :conversation, {:local, :new_conversation}),
      # pass 89a (Gate B B09): the plain presenter cannot attach to ncode serve.
      unless(Map.get(state, :attached?, false),
        do: entry("Plain presenter", :action, {:local, {:presenter_handoff_requested, :plain}})
      ),
      entry("Side panel: next shape", :action, {:local, {:panel_mode, :cycle}}),
      entry("Side panel: full", :action, {:local, {:panel_mode, :full}}),
      entry("Side panel: compact", :action, {:local, {:panel_mode, :compact}}),
      entry("Side panel: hidden", :action, {:local, {:panel_mode, :hidden}}),
      %{
        entry("Inspect agents", :action, {:local, :open_agent_picker}, true)
        | detail: "F3 · Lead & sub-agents",
          search: "agents subagents workers lead inspect overlay"
      },
      entry("Open visual companion", :action, {:local, :open_companion}),
      vim_mode_entry(state)
    ]

    local = Enum.reject(local, &is_nil/1)

    # pass73-K: the /approval picker's rows (T7) and the display toggles
    # (T1, T2, T9), each naming the state it is in.
    local = local ++ approval_entries(state) ++ display_entries(state) ++ stash_entries()

    # Both pickers open on the same next layer id: only one of them ever does.
    models =
      for target <- ModelPicker.targets(),
          do:
            entry(
              ModelPicker.label(target),
              :action,
              {:local, {:open_layer, ModelPicker.open(state, target)}}
            )

    runs = state.read_model.runs |> Map.values() |> Enum.sort_by(& &1.id)

    libraries =
      if state.banner in [:live_banner, :persisted_banner] do
        Enum.map(SwarmCodeCLI.UI.Library.features(), fn feature ->
          entry(
            SwarmCodeCLI.UI.Library.title(feature),
            :action,
            {:local, {:open_layer, {:library, feature}}}
          )
        end)
      else
        []
      end

    local ++
      models ++
      libraries ++
      settings_entries(state) ++
      local_entries(state) ++
      domain_entries(state) ++
      conversation_entries(state) ++
      agent_entries(state) ++
      search_entries(state) ++
      Enum.map(runs, &entry(run_label(&1), :run, {:local, {:navigate, {:run, &1.id}}}))
  end

  defp agent_entries(state) do
    runs = Model.runs(state) ++ Model.earlier(state, 10)
    multiple_runs? = length(runs) > 1
    current_node = state.overlay && state.overlay.node_id

    runs
    |> Enum.flat_map(fn run ->
      run_title = Model.title(run)

      state
      |> Model.agents(run)
      |> Enum.map(fn view -> {run, run_title, view} end)
    end)
    |> Enum.with_index(-500)
    |> Enum.map(fn {{run, run_title, view}, order} ->
      indent = if(view.depth > 0, do: String.duplicate("  ", min(view.depth, 3)), else: "")
      title = indent <> view.display
      state_word = agent_state_word(view.state)

      snippet =
        cond do
          is_binary(view.finding) and view.finding != "" -> view.finding
          is_binary(view.summary) and view.summary != "" -> view.summary
          is_binary(view.status_text) and view.status_text != "" -> view.status_text
          true -> nil
        end

      detail =
        [state_word, snippet, if(multiple_runs?, do: run_title)]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(" · ")

      right =
        [Model.clock(view.elapsed), Model.tokens(view.tokens)]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" · ")
        |> case do
          "" -> nil
          words -> words
        end

      search =
        [view.id, view.name, view.display, to_string(view.role), state_word, run_title, snippet]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(" ")

      %{
        entry(view.display <> " · " <> detail, :agent, {:local, {:overlay_open, run.id, view.id}})
        | id: "agent:" <> run.id <> ":" <> view.id,
          title: title,
          detail: detail,
          right: right,
          current?: current_node == view.id,
          order: order,
          search: search
      }
    end)
  end

  defp agent_state_word(:needs_you), do: "needs you"
  defp agent_state_word(:turn_limit), do: "turn limit"
  defp agent_state_word(state), do: Atom.to_string(state)

  # cli020 E9 (tui-code-11): the last `/search`'s hits (C8's `{:select,
  # %{subject: :search, options}}`, kept by the reducer as
  # `state.search_results`), newest first as the service sent them; Enter
  # opens the hit's conversation.
  defp search_entries(state) do
    case Map.get(state, :search_results) do
      %{options: options} when is_list(options) ->
        now = Map.get(state, :now)

        options
        |> Enum.take(50)
        |> Enum.with_index(-1_000)
        |> Enum.flat_map(fn {hit, order} ->
          id = Map.get(hit, :conversation_id)

          if is_binary(id) and SwarmCodeCLI.UI.Intent.valid_id?(id) do
            title = to_string(Map.get(hit, :title) || "Untitled")

            detail =
              [Map.get(hit, :snippet), ago(Map.get(hit, :at), now)]
              |> Enum.reject(&(&1 in [nil, ""]))
              |> Enum.join(" · ")

            [
              %{
                entry(title <> " · " <> detail, :search, {:local, {:open_conversation, id}})
                | title: title,
                  detail: detail,
                  order: order,
                  search: Map.get(state.search_results, :query)
              }
            ]
          else
            []
          end
        end)

      _ ->
        []
    end
  end

  # The project's conversations by title, newest first, as the service listed
  # them; the one on screen is marked rather than offered as a switch.
  # The others come first in the service's order (newest first), then the
  # one on screen, then "New conversation": Enter after /resume opens the
  # most recent other conversation.
  defp conversation_entries(%{conversations: %{items: items}} = state) when is_list(items) do
    {current, others} = Enum.split_with(items, &(&1.current == true))
    now = Map.get(state, :now)

    (others ++ current)
    |> Enum.with_index(-1_000)
    |> Enum.map(fn {item, order} ->
      title = conversation_title(item)
      detail = conversation_detail(item)

      right = if item.current, do: "open", else: ago(Map.get(item, :updated_at), now)

      prompt =
        case Map.get(item, :last_prompt) do
          text when is_binary(text) ->
            text |> String.split(["\r\n", "\n"]) |> hd() |> String.trim()

          _ ->
            nil
        end

      %{
        entry(title <> " · " <> detail, :conversation, {:local, {:open_conversation, item.id}})
        | title: title,
          detail: detail,
          current?: item.current == true,
          right: right,
          subline: if(prompt in [nil, ""], do: nil, else: prompt),
          order: order
      }
    end)
  end

  defp conversation_entries(_state), do: []

  defp conversation_title(%{title: title}) when is_binary(title) do
    case String.trim(title) do
      "" -> "Untitled conversation"
      trimmed -> trimmed
    end
  end

  defp conversation_title(_item), do: "Untitled conversation"

  defp conversation_detail(item) do
    runs =
      case item.run_count do
        1 -> "1 run"
        count -> "#{count} runs"
      end

    [
      runs,
      if(item.live, do: "live"),
      # cli020 E20: when it last moved is the row's right edge (`right`).
      if(is_integer(item.waiting) and item.waiting > 0, do: "#{item.waiting} waiting")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  # pass70 Q10: when a conversation last moved, as people say it, so the
  # resume list reads like a list of recent work rather than of run counts.
  @doc false
  def ago(at, now) when is_integer(at) and at > 0 and is_integer(now) and now >= at do
    minutes = div(now - at, 60_000)

    cond do
      minutes < 1 -> "just now"
      minutes < 60 -> "#{minutes} min ago"
      minutes < 48 * 60 -> "#{div(minutes, 60)} h ago"
      true -> "#{div(minutes, 24 * 60)} d ago"
    end
  end

  def ago(_at, _now), do: nil

  defp run_label(%{title: title}) when is_binary(title) and title != "",
    do: "Run: " <> String.trim(title)

  defp run_label(_run), do: "Run: untitled"

  def entries(state, table \\ %{}) do
    intents =
      table
      |> Map.values()
      |> Enum.uniq()
      |> Enum.flat_map(fn
        {:intent, intent} = target ->
          [entry(label(intent), :action, target)]

        {:local, action} = target ->
          case local_label(action) do
            nil -> []
            label -> [entry(label, :action, target)]
          end

        _ ->
          []
      end)

    (catalogue(state) ++ intents)
    |> Enum.uniq_by(& &1.id)
    |> pin_retry(state)
  end

  # cli020 E9 (ux-live-4): "Retry failed run" of the newest run comes first
  # when that run failed or stopped, so `r retries · Ctrl-P Retry failed run`
  # finds it at the top.
  defp pin_retry(entries, state) do
    newest =
      state.read_model.runs
      |> Map.values()
      |> Enum.max_by(&{&1.created_sequence, &1.id}, fn -> nil end)

    case newest do
      %{id: id, state: run_state} when run_state in [:failed, :stopped] ->
        Enum.map(entries, fn
          %Entry{target: {:intent, {:retry_run, ^id, _}}} = entry -> %{entry | pinned?: true}
          entry -> entry
        end)

      _ ->
        entries
    end
  end

  def visible(state, table \\ %{}) do
    case state.layers do
      [layer | _] ->
        case field_key(layer) do
          nil -> entries(state, table)
          key -> rank(FieldEditors.fetch(state.field_editors, key), entries(state, table))
        end

      _ ->
        entries(state, table)
    end
  end

  def rank(editor, entries) do
    {kinds, query} = prefix(Editor.text(editor))
    query = String.downcase(String.trim(query))

    # cli74: a setting's own row waits for two typed characters (or the
    # `>settings:` prefix) and then ranks below every other kind.
    # Agent rows appear under `>agents:` or once two characters are typed.
    kinds =
      kinds
      |> then(fn list ->
        if :setting in list or String.length(query) >= @setting_min_query,
          do: list ++ [:setting],
          else: list
      end)
      |> then(fn list ->
        if :agent in list or String.length(query) >= @setting_min_query,
          do: list ++ [:agent],
          else: list
      end)
      |> Enum.uniq()

    limit =
      cond do
        query != "" -> 512
        kinds == [:agent] -> 128
        true -> 24
      end

    entries
    |> Enum.filter(&(&1.kind in kinds))
    |> Enum.flat_map(fn entry ->
      label = String.downcase(entry.label)
      search = String.downcase(entry.search || "")

      score =
        cond do
          query == "" ->
            if(entry.recent?, do: 0, else: 1)

          String.starts_with?(label, query) ->
            0

          Enum.any?(String.split(label), &String.starts_with?(&1, query)) ->
            1

          String.contains?(label, query) or String.contains?(String.downcase(entry.id), query) ->
            2

          search != "" and
              (String.contains?(search, query) or
                 Enum.any?(String.split(search), &String.starts_with?(&1, query))) ->
            2

          true ->
            nil
        end

      if is_nil(score),
        do: [],
        else: [
          {{if(entry.pinned?, do: 0, else: 1),
            if(entry.kind in [:setting, :agent], do: 1, else: 0), score,
            Enum.find_index(@kinds, &(&1 == entry.kind)) || 99, entry.order, label, entry.id},
           entry}
        ]
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
    |> Enum.take(limit)
  end

  def repair_selection(id, previous_index, entries) do
    cond do
      Enum.any?(entries, &(&1.id == id)) -> id
      entries == [] -> "query"
      true -> Enum.at(entries, min(max(previous_index, 0), length(entries) - 1)).id
    end
  end

  defp local_entries(state) do
    details =
      for item <-
            Map.values(state.read_model.transcript) ++ Map.values(state.read_model.interactions),
          ref <- SwarmCodeCLI.UI.DataSource.DTO.Details.refs(item),
          do: {:open_detail, item.run_id, ref.id}

    inspectors =
      for {id, _} <- state.read_model.runs, do: {:open_layer, {:run_inspector, id, :overview}}

    interactions =
      for {id, item} <- state.read_model.interactions,
          item.state == :pending,
          do: {:open_layer, {item.kind, id}}

    tabs = for tab <- SwarmCodeCLI.UI.Keymap.Bindings.inspector_tabs(), do: {:set_tab, tab}

    # Only the inspector is offered: a "navigator width" command would mutate a
    # preference no pane reads any more.
    layouts =
      for preset <- [:compact, :balanced, :wide],
          do: {:layout_adjust, :inspector, {:preset, preset}}

    Enum.map(
      details ++ inspectors ++ interactions ++ tabs ++ layouts ++ [{:composer_height, :reset}],
      fn action -> entry(local_label(action), :action, {:local, action}) end
    )
  end

  defp local_label({:open_detail, _, _}), do: "Full detail"
  defp local_label({:detail_page, direction}), do: "Detail " <> Atom.to_string(direction)
  defp local_label({:open_layer, {:run_inspector, _, _}}), do: "Inspect run"
  defp local_label({:open_layer, {:question, _}}), do: "Open question"
  defp local_label({:open_layer, {:approval, _}}), do: "Open approval"
  defp local_label({:set_tab, tab}), do: "Tab " <> Atom.to_string(tab)

  defp local_label({:layout_adjust, dock, {:preset, preset}}),
    do: Atom.to_string(dock) <> " width " <> Atom.to_string(preset)

  defp local_label({:composer_height, :reset}), do: "Composer height reset"

  defp local_label({:retry_page, slot, direction}),
    do: "Retry " <> Atom.to_string(slot) <> " " <> Atom.to_string(direction)

  defp local_label(_), do: nil

  defp domain_entries(state) do
    slot = if state.destination == :activity, do: :activity, else: :workspace

    if match?(%{status: :ready}, state.watches[slot]) do
      domain_candidates(state)
      |> Enum.uniq()
      |> Enum.filter(fn intent ->
        with {:ok, context} <- Commands.context(state, intent),
             false <- MutationState.pending?(state.mutations[context.origin]),
             false <-
               match?({:interaction, _, _}, context.origin) and
                 match?({:settled, _, :accepted}, state.mutations[context.origin]),
             :ok <- RequestResolver.authorize(intent, context),
             do: true,
             else: (_ -> false)
      end)
      |> Enum.map(fn intent ->
        kind = if match?({:dispatch, :queue, _, _, _}, intent), do: :command, else: :action
        entry(label(intent), kind, {:intent, intent})
      end)
    else
      []
    end
  end

  defp domain_candidates(state) do
    dispatch =
      case State.current_draft_key(state) do
        nil ->
          []

        key ->
          draft = Drafts.fetch(state.drafts, key)

          if Map.has_key?(state.drafts.pending, key) or
               not Enum.all?(draft.attachments, &(&1.status == :ready)) or
               match?({:invalid, _}, draft.staged_validation) do
            []
          else
            for op <- [:send, :queue],
                do:
                  {:dispatch, op, Editor.text(draft.editor),
                   SwarmCodeCLI.UI.Keymap.dispatch_target(state, draft, op),
                   Enum.map(draft.attachments, & &1.reference)}
          end
      end

    runs =
      Enum.flat_map(state.read_model.runs, fn {id, run} ->
        [
          {:retry_run, id, run.revision}
          | Enum.map([:pause, :continue, :resume, :stop], &{:run_control, &1, id})
        ]
      end)

    agents =
      Enum.map(state.read_model.agents, fn {id, agent} ->
        {:stop_agent, agent.run_id, id, agent.revision}
      end)

    interactions =
      Enum.flat_map(state.read_model.interactions, fn {id, item} ->
        case item do
          %{state: :pending, kind: :question, question: %{options: options, multiple: multiple}} ->
            choices =
              if multiple,
                do: [Map.get(state.selection, {:question, id}, [])],
                else: Enum.map(options, &[&1.id])

            for choice <- choices,
                choice != [],
                do:
                  {:answer_question, item.run_id, item.node_id, id, item.expected_revision,
                   choice}

          %{state: :pending, kind: :approval} ->
            for decision <- [:approve, :deny, :always_allow],
                do:
                  {:resolve_approval, item.run_id, item.node_id, id, item.expected_revision,
                   decision}

          _ ->
            []
        end
      end)

    dispatch ++ runs ++ agents ++ interactions
  end

  defp prefix("/" <> query), do: {[:command], query}
  # cli020 E9: the hits of the last `/search` (C8), each opening its conversation.
  defp prefix("?" <> query), do: {[:search], query}
  # `#` is the resume list: conversations and researches. Runs have their own
  # switcher (Ctrl-R) and only buried the conversations (pass70 Q10).
  defp prefix("#" <> query), do: {[:conversation, :research], query}
  # pass73 G2 (QA Q2-08): typing in the /approval picker filters its three
  # rows by their mode ("au" is Auto); the query had no space where the
  # labels do, so any typed text left "NO RESULTS".
  defp prefix(">approvals:" <> typed), do: {[:action], "approvals: " <> String.trim(typed)}
  # cli74: every setting, section and the Settings row itself.
  defp prefix(">settings:" <> typed), do: {[:settings, :setting], typed}
  defp prefix(">agents:" <> typed), do: {[:agent], typed}
  defp prefix(">" <> query), do: {[:action], query}
  defp prefix(query), do: {@kinds, query}

  @doc "The switcher query that lists only settings rows (cli74)."
  def settings_query, do: ">settings:"

  @doc "The switcher query that lists every agent and sub-agent of this conversation."
  def agents_query, do: ">agents:"

  # cli74: "Settings" (the Overview), one row per section and one per scalar
  # setting ("Settings › Theme  light"), each opening the layer there.
  defp settings_entries(state) do
    sections =
      for %{id: id, title: title} <- SwarmCodeCLI.UI.Settings.Sections.all(), id != :overview do
        %{
          entry("Settings › " <> title, :settings, {:local, {:settings_open, {:section, id}}})
          | title: "Settings › " <> title
        }
      end

    settings =
      for entry <- SwarmCode.Settings.Registry.all(),
          SwarmCode.Settings.Entry.scalar?(entry) do
        value = setting_value(state, entry)
        label = "Settings › " <> entry.label

        %{
          entry(
            if(value, do: label <> "  " <> value, else: label),
            :setting,
            {:local, {:settings_open, {:key, entry.key}}}
          )
          | title: label,
            detail: value,
            search: Enum.join([entry.key | entry.synonyms], " ")
        }
      end

    [
      %{
        entry("Settings", :settings, {:local, {:settings_open, {:section, :overview}}})
        | search: "preferences config configure options"
      }
      | sections
    ] ++ settings
  end

  # The value a row can name without asking the daemon: this terminal's.
  defp setting_value(state, %{storage: {:cli, name}} = entry) do
    case Map.fetch(state.prefs, name) do
      {:ok, value} -> SwarmCode.Settings.TextValue.format(entry, value)
      :error -> nil
    end
  end

  defp setting_value(_state, _entry), do: nil

  @approval_modes [
    {:read_only, "read-only", "nothing is written or run without you"},
    {:auto, "auto", "edits go ahead, commands ask"},
    {:full_access, "full access", "nothing asks first"}
  ]

  @doc "The switcher query that shows only the /approval picker's rows (T7)."
  def approval_query, do: ">approvals:"

  # pass73 T7: `/approval` without an argument opens these three rows, the
  # project's current mode checked.
  defp approval_entries(state) do
    current =
      case Map.get(state.read_model.snapshots, :workspace) do
        %{} = workspace -> Map.get(workspace, :approval_mode)
        _ -> nil
      end

    # The label carries the query's word; the row draws the mode as its
    # title (so the query's highlight does not dim it), least to most
    # permissive.
    for {{mode, words, detail}, order} <- Enum.with_index(@approval_modes, 1) do
      %{
        entry(
          "Approvals: " <> words <> " · " <> detail,
          :action,
          {:local, {:approval_mode, mode}}
        )
        | title: words,
          detail: detail,
          current?: mode == current,
          order: order
      }
    end
  end

  defp display_entries(state) do
    [
      entry(
        if(Map.get(state, :show_diffs, true), do: "Diffs: shown", else: "Diffs: hidden"),
        :action,
        {:local, {:show_diffs, :toggle}}
      ),
      entry(
        "Tool calls: #{Map.get(state, :tool_calls, :verbose)}",
        :action,
        {:local, {:tool_calls, :next}}
      ),
      entry(
        if(Map.get(state, :theme_mode, :dark) == :light,
          do: "Theme: light",
          else: "Theme: dark"
        ),
        :action,
        {:local, {:theme_mode, :toggle}}
      ),
      entry(
        if(Map.get(state, :mouse?, true), do: "Mouse wheel: on", else: "Mouse wheel: off"),
        :action,
        {:local, {:mouse, :toggle}}
      )
    ]
  end

  # cli020 E9 (competitors-19): D19's stash actions.
  defp stash_entries do
    for {label, action} <- [{"Stash draft", {:stash_draft}}, {"Restore stash", {:restore_stash}}],
        do: entry(label, :action, {:local, action})
  end

  # The one place the vim keymap is switched from inside the shell. The label
  # names the state it is in, the target the state it will be in.
  defp vim_mode_entry(%{keymap: :vim}),
    do: entry("Vim mode: on", :action, {:local, {:set_keymap, :default}})

  defp vim_mode_entry(_state),
    do: entry("Vim mode: off", :action, {:local, {:set_keymap, :vim}})

  defp entry(label, kind, target, recent? \\ false),
    do: %Entry{
      id:
        :crypto.hash(:sha256, :erlang.term_to_binary(target)) |> Base.url_encode64(padding: false),
      label: label,
      kind: kind,
      target: target,
      recent?: recent?
    }

  defp label({:dispatch, :send, _, _, _}), do: "Send"
  defp label({:dispatch, :queue, _, _, _}), do: "Queue"
  defp label({:steer, _, _, _, _}), do: "Steer"

  defp label({:run_control, operation, _}),
    do: String.capitalize(Atom.to_string(operation)) <> " run"

  defp label({:retry_run, _, _}), do: "Retry failed run"
  defp label({:stop_agent, _, _, _}), do: "Stop agent"
  defp label({:answer_question, _, _, _, _, _}), do: "Answer question"

  defp label({:resolve_approval, _, _, _, _, decision}),
    do: String.capitalize(Atom.to_string(decision))

  defp label({:mark_seen, _, _, _}), do: "Mark read"
end
