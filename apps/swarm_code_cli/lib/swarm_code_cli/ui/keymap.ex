defmodule SwarmCodeCLI.UI.Keymap do
  @moduledoc """
  Single-action input resolution, driven by one table.

  `UI.Keymap.Bindings` is the grammar; this module is only the machine that
  runs it:

    1. lifecycle inputs (focus, resize, paste, rejections) answer first,
    2. `UI.Keymap.Context.of/1` names the one context this keystroke is read
       against,
    3. the table is looked up for `{context, {code, mods}}`; a literal action is
       validated and returned, `{:editor_op, op}` is aimed at whichever editor
       the context owns, and `{:special, name}` goes to `UI.Keymap.Special`,
    4. anything unbound — or a binding that declined, or an auto-repeat of a
       binding that does not repeat — falls through to typing: the composer, a
       field editor, or a picker's filter,
    5. `:ignore`.

  A text fragment carries its shift in the character itself, so a lone `:shift`
  is dropped before lookup (`"G"` is a code, not `"g"` plus a modifier). A
  `:shift` alongside a command modifier is kept: `Ctrl-Shift-Z` is not
  `Ctrl-Z`.
  """

  alias SwarmCodeCLI.UI.{
    Action,
    Draft,
    Drafts,
    Editor,
    Input,
    Layout,
    MainView,
    ModelPicker,
    Question,
    State,
    Switcher,
    WorkflowKeyword
  }

  alias SwarmCodeCLI.UI.Keymap.{Bindings, Context, Special}
  alias SwarmCodeCLI.UI.Projector.Workspace.Turns
  alias SwarmCodeCLI.UI.Settings

  # cli74 U1-2: the settings layer's contexts (spec §3.9.1).
  @settings_contexts Settings.contexts()
  # Vim's j, k and G in the settings pages (never in a typing context).
  @settings_vim %{"j" => :down, "k" => :up, "G" => :last}

  @spec resolve(term(), map(), map()) :: {:ok, Action.t()} | :ignore
  def resolve(input, state, table) when is_map(table) do
    case Input.validate(input) do
      {:ok, input} -> route(input, state, table)
      _ -> :ignore
    end
  end

  def resolve(_, _, _), do: :ignore

  @doc """
  Whether `input` is plain typing into the composer: a printable fragment or a
  Backspace that no binding of the composer claims, outside the grace and
  confirmation paths. Such a key resolves to an edit of the draft without
  looking at the action table, so the session may apply it before the table
  of the previous keystroke has been projected (pass70 Q4).
  """
  @spec typing?(term(), map()) :: boolean()
  def typing?({:text_fragment, phase, text, mods}, state)
      when phase in [:press, :repeat] and is_binary(text),
      do: plain_typing?(text, fragment_mods(mods), phase, state)

  def typing?({:key, phase, :backspace, []}, state) when phase in [:press, :repeat],
    do: plain_typing?(:backspace, [], phase, state)

  def typing?(_input, _state), do: false

  @doc """
  Whether `input` may take the frame-coalesced path in `SessionRuntime`:
  plain typing or scroll inputs (trackpad/wheel bursts and PageUp/PageDown)
  that never read the action table, so rapid scrolling paints once per frame
  instead of projecting synchronously on every event.
  """
  @spec coalescable?(term(), map()) :: boolean()
  def coalescable?({:scroll, _, _}, _state), do: true

  def coalescable?({:mouse, kind, _, _, _, _}, _state) when kind in [:wheel_up, :wheel_down],
    do: true

  def coalescable?({:key, phase, code, []}, %{settings: nil})
      when phase in [:press, :repeat] and code in [:page_up, :page_down],
      do: true

  def coalescable?(input, state), do: typing?(input, state)

  # The agent overlay's composer types the same way (pass72): its own
  # letters (`o [ ] y a …`) are bindings and take the full path.
  defp plain_typing?(code, mods, phase, state) do
    context = Context.of(state)

    mods == [] and context in [:composer, :overlay] and not tiny_unsent?(state) and
      not confirm_exit?(code, mods, phase, state) and not grace?(state) and
      Bindings.lookup(context, code, mods, overrides(state)) == nil and
      match?({:ok, _}, Input.validate(input_of(code, phase)))
  end

  defp input_of(:backspace, phase), do: {:key, phase, :backspace, []}
  defp input_of(text, phase), do: {:text_fragment, phase, text, []}

  def activate(target, state, table) do
    if Enum.any?(table, fn {_, current} -> current == target end) do
      case target do
        {:intent, {:dispatch, :send, _, _, _}} -> send_drawn(target, state)
        {:local, action} -> result(action)
        {:intent, _intent} -> invoke(target, state)
        _ -> :ignore
      end
    else
      :ignore
    end
  end

  # The palette's Send sends the draft too, so it goes where Enter sends it.
  defp send_drawn({:intent, {:dispatch, :send, text, _, _}} = target, state) do
    if text == draft_text(state),
      do: composer_send(state, fn -> send_target(target, state) end),
      else: send_target(target, state)
  end

  @doc """
  Runs in frames: what Enter does with the draft, decided here alone: a
  message for the lead of the run on screen (`MainView.target/1`) steers it, or
  says why it cannot go yet; a `!` command runs, under an approval card too, as
  the input line says; everything else is the send of `otherwise`, which goes to
  the conversation.
  """
  @spec composer_send(map(), (-> {:ok, Action.t()} | :ignore)) :: {:ok, Action.t()} | :ignore
  def composer_send(state, otherwise) do
    if state.overlay == nil and MainView.many?(state) and
         SwarmCodeCLI.UI.Composer.shell?(state),
       do: result(:shell_send),
       else: message_send(state, otherwise)
  end

  defp message_send(state, otherwise) do
    with true <- state.overlay == nil and SwarmCodeCLI.UI.Composer.message?(state),
         %{to: {:lead, run_id, agent_id}} <- MainView.target(state) do
      draft = Drafts.fetch(state.drafts, State.current_draft_key(state))
      text = Editor.text(draft.editor)

      result(
        case held(state, draft, text, agent_id) do
          nil ->
            {:invoke, {:steer, run_id, agent_id, text, []},
             elem(State.next_id(state, :request), 0)}

          reason ->
            {:send_held, reason}
        end
      )
    else
      _ -> otherwise.()
    end
  end

  # What a run takes with one message; the service refuses more.
  @steer_bytes 65_000

  defp held(state, draft, text, agent_id) do
    workspace = Map.get(state.read_model.snapshots, :workspace) || %{}

    cond do
      state.watches.workspace.status != :ready -> :loading
      draft.attachments != [] or Map.get(workspace, :staged_images, 0) > 0 -> :images
      agent_id == nil -> :starting
      steer_too_long?(text, draft.pastes) -> :too_long
      true -> nil
    end
  end

  defp steer_too_long?(text, pastes) do
    case Draft.Pastes.expanded_bytes(text, pastes) do
      {:ok, bytes} -> bytes > @steer_bytes
      {:error, :too_large} -> true
    end
  end

  @doc """
  What Send does with the current draft, as if its drawn Send target had been
  activated: the action a deferred Enter replays once the workspace is ready
  (pass71 R2). `:ignore` when there is no draft or it is blank.
  """
  @spec draft_send(map()) :: {:ok, Action.t()} | :ignore
  def draft_send(state) do
    case draft_dispatch(state, :send) do
      {:ok, {:invoke, intent, _id}} -> send_target({:intent, intent}, state)
      :ignore -> :ignore
    end
  end

  defp send_target({:intent, {:dispatch, :send, "/workflows", :main, []}}, state)
       when state.banner == :live_banner,
       do: result({:open_layer, {:library, :workflows}})

  defp send_target({:intent, {:dispatch, :send, text, :main, []}}, state)
       when state.banner == :live_banner and text in ["/deep_research", "/deep_research "],
       do: result({:open_layer, {:library, :research}})

  # A bare `/model` or `/worker_model` has nothing to send yet: it opens the
  # picker, whichever surface pressed Send. The reducer clears the draft as
  # the layer opens. The session's own commands (/help, /quit, /new, /resume,
  # /queue …) never reach the daemon either.
  defp send_target({:intent, {:dispatch, :send, text, _, []}} = target, state)
       when is_binary(text) do
    case {local_command(text), ModelPicker.opener(text)} do
      {command, _} when not is_nil(command) -> result({:slash_local, command})
      {nil, nil} -> invoke(workflow_route(target, state), state)
      {nil, picker} -> result({:open_layer, ModelPicker.open(state, picker)})
    end
  end

  defp send_target(target, state), do: invoke(target, state)

  # pass73 T5: a message that names a workflow (`WorkflowKeyword`) goes as
  # `/create-workflow <text>`; the opt-out key (`:send_plain`) skips this.
  defp workflow_route({:intent, {:dispatch, :send, text, _, []}} = target, state) do
    routed = {:dispatch, :send, WorkflowKeyword.command(text), :main, []}

    if SwarmCodeCLI.UI.Composer.routes?(state) and
         match?({:ok, _}, SwarmCodeCLI.UI.Intent.validate(routed)),
       do: {:intent, routed},
       else: target
  end

  @doc """
  Whether an Enter that found no Send target should wait for the workspace:
  a conversation is in view, its watch is still loading, and the draft holds
  text that is not already on its way.
  """
  @spec deferrable_send?(map()) :: boolean()
  def deferrable_send?(state) do
    with {:conversation, _} <- state.destination,
         %{status: status} when status in [:frozen, :resyncing] <-
           Map.get(state.watches, :workspace),
         key when not is_nil(key) <- State.current_draft_key(state),
         false <- Map.has_key?(state.drafts.pending, key) do
      String.trim(draft_text(state)) != ""
    else
      _ -> false
    end
  end

  @local_commands %{
    "/help" => :help,
    "/quit" => :quit,
    "/exit" => :quit,
    "/new" => :new,
    "/clear" => :new,
    "/resume" => :resume,
    "/conversations" => :conversations,
    # orbit: Home, the startup dashboard.
    "/home" => :home,
    "/sessions" => :sessions
  }

  @doc """
  The slash commands the client answers itself, from the draft's text: a bare
  `/help`, `/quit` (`/exit`), `/new` (`/clear`), `/resume`, `/conversations`, `/home`,
  `/sessions`,
  `/trust`, and `/queue`, `/approval`, `/panel`, `/diff`, `/logs`,
  `/theme` and `/mouse` with or without their argument.
  """
  @spec local_command(binary()) :: atom() | {:effort, :chat | :swarm} | nil
  def local_command(text) when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      Map.has_key?(@local_commands, trimmed) -> Map.fetch!(@local_commands, trimmed)
      # cli020 D10/D20: bare /rewind and /undo are the client's.
      trimmed == "/rewind" -> :rewind
      trimmed == "/undo" -> :undo
      # cli020 D18/D20: bare /effort and /worker_effort open the picker
      # (cli021 B2: `/swarm_effort` is the worker command's hidden old name).
      trimmed == "/effort" -> {:effort, :chat}
      trimmed in ["/worker_effort", "/swarm_effort"] -> {:effort, :swarm}
      trimmed == "/delete" -> :delete
      command?(trimmed, "/queue") -> :queue
      command?(trimmed, "/approval") -> :approval
      command?(trimmed, "/panel") -> :panel
      command?(trimmed, "/diff") -> :diff
      command?(trimmed, "/logs") -> :logs
      command?(trimmed, "/theme") -> :theme
      command?(trimmed, "/mouse") -> :mouse
      settings_command?(trimmed) -> :settings
      trimmed == "/trust" -> :trust
      true -> nil
    end
  end

  def local_command(_text), do: nil

  defp command?(text, name), do: text == name or String.starts_with?(text, name <> " ")

  @doc """
  cli74: whether `text` is `/settings`, `/config` or `/prefs`, with or
  without an argument.
  """
  @spec settings_command?(term()) :: boolean()
  def settings_command?(text) when is_binary(text) do
    trimmed = String.trim(text)

    command?(trimmed, "/settings") or command?(trimmed, "/config") or
      command?(trimmed, "/prefs")
  end

  def settings_command?(_text), do: false

  defp invoke({:intent, intent}, state) do
    if destructive?(intent) and not match?([{:confirm_intent, ^intent} | _], state.layers),
      do: result({:open_layer, {:confirm_intent, intent}}),
      else: result({:invoke, intent, elem(State.next_id(state, :request), 0)})
  end

  # ---------------------------------------------------------------- routing

  defp route({:key, :release, _, _}, _, _), do: :ignore
  defp route({:text_fragment, :release, _, _}, _, _), do: :ignore

  defp route({:mouse, kind, _, column, row, _}, state, _) when kind in [:wheel_up, :wheel_down],
    do: wheel(kind, column, row, state)

  defp route({:mouse, _, _, _, _, _}, _, _), do: :ignore

  # cli020 D5: alternate scroll's arrow burst is the wheel without a
  # position: what takes the wheel today takes it, the pane is the transcript.
  defp route({:scroll, direction, count}, state, _) do
    lines = count * wheel_lines(state)
    wheel_delta(if(direction == :up, do: -lines, else: lines), nil, nil, state)
  end

  defp route(:focus_gained, state, _),
    do: result({:terminal_focus, :gained, state.terminal_generation})

  defp route(:focus_lost, state, _),
    do: result({:terminal_focus, :lost, state.terminal_generation})

  defp route({:resize, size}, _, _), do: result({:resize, size})
  defp route({:rejected, reason}, _, _), do: result({:input_rejected, reason})

  defp route({:paste, text}, state, _) do
    cond do
      # cli74 U1-2: a paste over the settings layer is the layer's (a secret's
      # paste target, a text editor, the search); never the draft beneath.
      settings_input?(state) -> result({:settings, {:paste, text}})
      # The /sessions page's text field, or nothing: never a draft beneath it.
      sessions_input?(state) -> result({:sessions, {:paste, text}})
      grace?(state) -> draft_edit(state, {:paste, text})
      true -> edit(state, {:paste, text})
    end
  end

  # Ctrl-Space reaches the port as NUL (pass72, K1): it is the chord the
  # table names Ctrl-Space.
  defp route({:key, phase, :null, mods}, state, table),
    do: dispatch(" ", Enum.sort([:control | mods -- [:control]]), phase, state, table)

  defp route({:key, phase, code, mods}, state, table),
    do: dispatch(code, Enum.sort(mods), phase, state, table)

  defp route({:text_fragment, phase, text, mods}, state, table),
    do: dispatch(text, fragment_mods(mods), phase, state, table)

  # Shift is already spelled in the character. It only survives when another
  # modifier is present, where it really is a distinct chord.
  defp fragment_mods([:shift]), do: []
  defp fragment_mods(mods), do: Enum.sort(mods)

  # cli020 lane D: the layers D opens take their own keys first.
  defp dispatch(code, mods, phase, state, table) do
    case phase in [:press, :repeat] and SwarmCodeCLI.UI.Keymap.Layers.key(code, mods, state) do
      result when result in [false, :pass] -> dispatch_table(code, mods, phase, state, table)
      result -> result
    end
  end

  defp dispatch_table(code, mods, phase, state, table) do
    cond do
      phase not in [:press, :repeat] ->
        :ignore

      tiny_unsent?(state) ->
        tiny_exit(code, mods, phase, state)

      # The quit confirmation says "X CONFIRM EXIT" at every size, so X
      # confirms it at every size (pass70 F), not only at :too_small.
      confirm_exit?(code, mods, phase, state) ->
        tiny_exit(code, mods, phase, state)

      grace?(state) ->
        grace(code, mods, state)

      typing_over_card?(code, mods, state) ->
        draft_edit(state, if(code == :backspace, do: :delete_backward, else: {:insert, code}))

      # pass73 finisher: Enter under an approval card sends the draft typed
      # there (steers the turn, starts a run…); the card stays (G2: whether
      # it opened by itself or the user focused it).
      # pass73 G1 (QA Q1-01): the `/` list is open there too, so Enter first
      # completes or runs its highlighted command, as it does without a card.
      sending_under_card?(code, mods, state) ->
        send_under_card(state)

      # pass73 G1 (QA Q1-02): the rest of the composer's editing and sending
      # keys reach that draft as well; Esc, PgUp/PgDn and the rest stay the
      # card's.
      composing_under_card?(code, mods, state) ->
        dispatch_table(code, mods, phase, composer_view(state), table)

      # cli74 U1-2: Ctrl-F's badges on the settings rail take the next key,
      # whatever it is (Ctrl-C still interrupts).
      settings_jump?(code, mods, state) ->
        result({:settings, {:raw, {code, mods}}})

      settings_vim?(code, mods, state) ->
        result({:settings, {:verb, Map.fetch!(@settings_vim, code)}})

      true ->
        context = Context.of(state)

        case Bindings.lookup(context, code, mods, overrides(state)) do
          nil ->
            fallthrough(context, code, mods, state)

          binding ->
            case bind(binding, {code, mods}, phase, state, table) do
              # A key select mode uses but that declined here (a held "x", "]"
              # with no inspector) is not typing either.
              :ignore when context in [:main, :inspector] -> :ignore
              :ignore -> fallthrough(context, code, mods, state)
              resolved -> resolved
            end
        end
    end
  end

  # An auto-repeat of a binding that does not repeat is not the binding: a held
  # "q" types into a picker filter rather than closing the layer once per frame.
  defp bind(%{repeat: false}, _key, :repeat, _state, _table), do: :ignore

  defp bind(binding, key, _phase, state, table) do
    case binding.action do
      {:special, name} -> Special.run(name, key, state, table)
      {:editor_op, operation} -> edit(state, operation)
      action -> result(action)
    end
  end

  defp fallthrough(context, code, mods, state)
       when context in [:composer, :field, :overlay, :home_composer, :home_list],
       do: editor_fallthrough(code, mods, state)

  defp fallthrough(context, code, mods, _state) when context in @settings_contexts,
    do: settings_fallthrough(context, code, mods)

  # The text fields of the /sessions page keep their own text.
  defp fallthrough(:sessions_text, code, [], _state) when is_binary(code),
    do: result({:sessions, {:text, code}})

  defp fallthrough(:sessions_text, code, mods, _state) do
    key = settings_key(code, mods)

    if SwarmCodeCLI.UI.Sessions.verb?({:key, key}),
      do: result({:sessions, {:key, key}}),
      else: :ignore
  end

  # Hint mode takes every key: a printable one that is no badge ends it (the
  # reducer says nothing matched), anything else simply ends it. A hint key
  # never reaches the composer or an approval.
  defp fallthrough(:hint, code, [], _state) when is_binary(code),
    do: result({:hint, {:key, code}})

  defp fallthrough(:hint, _code, _mods, _state), do: result({:hint, :cancel})

  defp fallthrough(:picker, code, mods, state), do: picker_fallthrough(code, mods, state)

  # Select mode is a mode, not a trap: a printable key it does not use goes
  # back to the composer and types there.
  defp fallthrough(context, code, [], %{layers: []})
       when context in [:main, :inspector] and is_binary(code),
       do: result({:compose, code})

  defp fallthrough(_context, _code, _mods, _state), do: :ignore

  # ------------------------------------------------------------ settings

  # cli74 U1-2: the key-capture editor takes every key as data; the typing
  # contexts (search, editors, the paste target, pickers, popovers) get text
  # and the editor keys; browsing ignores what it does not bind.
  defp settings_fallthrough(:settings_capture, code, mods),
    do: result({:settings, {:raw, {code, mods}}})

  defp settings_fallthrough(:settings, _code, _mods), do: :ignore

  defp settings_fallthrough(_context, code, []) when is_binary(code),
    do: result({:settings, {:text, code}})

  defp settings_fallthrough(_context, code, mods) do
    case settings_key(code, mods) do
      nil -> :ignore
      key -> result({:settings, {:key, key}})
    end
  end

  defp settings_key(:back_tab, []), do: :backtab
  defp settings_key(code, []) when is_atom(code), do: code
  defp settings_key(code, [:shift]) when is_atom(code), do: {:shift, code}

  defp settings_key(code, [:control]) when is_binary(code) and byte_size(code) == 1,
    do: {:ctrl, String.downcase(code)}

  defp settings_key(_code, _mods), do: nil

  # The layer owns keys and pastes while it is open and no shell layer (the
  # quit confirmation, say) sits over it.
  defp settings_input?(state), do: Context.of(state) in @settings_contexts

  defp sessions_input?(state), do: State.surface(state) == :sessions

  defp settings_jump?(code, mods, %{settings: %Settings.Layer{jump: %{}}} = state),
    do: {code, mods} != {"c", [:control]} and Context.of(state) == :settings

  defp settings_jump?(_code, _mods, _state), do: false

  # Vim's j, k and G move in the settings pages too (never in a typing
  # context); `g g` is `settings_goto`'s, which the layer reads twice.
  defp settings_vim?(code, [], %{keymap: :vim} = state) when is_map_key(@settings_vim, code),
    do: Context.of(state) == :settings

  defp settings_vim?(_code, _mods, _state), do: false

  @doc false
  # The user's key overrides (cli74 §3.9.3); `nil` until the state has them.
  def overrides(state), do: Map.get(state, :key_overrides)

  defp editor_fallthrough(code, mods, state) do
    operation =
      cond do
        code == :backspace and mods == [] -> :delete_backward
        code == :delete and mods == [] -> :delete_forward
        code == :backspace and mods == [:alt] -> :delete_word_backward
        code == :delete and mods == [:alt] -> :delete_word_forward
        code in [:left, :right, :up, :down, :home, :end] -> movement(code, mods)
        # cli020 D1: macOS Option-arrows arrive as ESC b / ESC f (the port
        # decodes them as the letter with Alt), Option-Delete as ESC d.
        code == "b" and mods == [:alt] -> {:move, :word_left}
        code == "f" and mods == [:alt] -> {:move, :word_right}
        code == "d" and mods == [:alt] -> :delete_word_forward
        is_binary(code) and mods == [] -> {:insert, code}
        true -> nil
      end

    if operation, do: edit(state, operation), else: :ignore
  end

  # The run views keep a plain query string rather than a cursor, so a keystroke
  # is an append or a delete of the last grapheme.
  defp picker_fallthrough(code, mods, %{layers: [{kind, _} | _]})
       when kind in [:runs_dashboard, :run_palette] do
    cond do
      code == :backspace and mods == [] -> result({:dashboard_filter, :backspace})
      is_binary(code) and mods == [] -> result({:dashboard_filter, {:append, code}})
      true -> :ignore
    end
  end

  # The go-to popup is a which-key list. There is nothing to type into it.
  defp picker_fallthrough(_code, _mods, %{layers: [{:jump, _} | _]}), do: :ignore

  defp picker_fallthrough(code, mods, state), do: editor_fallthrough(code, mods, state)

  defp movement(code, mods) do
    base = Enum.reject(mods, &(&1 == :shift))

    movement =
      case {code, base} do
        {:left, [:alt]} -> :word_left
        {:right, [:alt]} -> :word_right
        {:left, [:control]} -> :word_left
        {:right, [:control]} -> :word_right
        {:home, [:control]} -> :buffer_start
        {:end, [:control]} -> :buffer_end
        {:home, []} -> :line_start
        {:end, []} -> :line_end
        {code, []} when code in [:left, :right, :up, :down] -> code
        _ -> nil
      end

    if movement, do: {if(:shift in mods, do: :extend_selection, else: :move), movement}
  end

  # ------------------------------------------------------------ grace window

  # An approval or question that opened by itself does not take the keys that
  # were already on their way to the draft: until the user pauses, printable
  # keys and Backspace keep typing underneath it, Esc dismisses it, and
  # everything else (Enter above all) waits.
  # Hint mode, opened over the card, reads its own keys (pass72 F).
  defp grace?(%{hint: %{}}), do: false

  defp grace?(%{interaction_grace: grace, auto_opened: id, layers: [{kind, id} | _]})
       when not is_nil(grace) and kind in [:approval, :question],
       do: true

  defp grace?(_state), do: false

  defp grace(:escape, [], _state), do: result(:close_top_layer)
  defp grace(:backspace, [], state), do: draft_edit(state, :delete_backward)
  defp grace(code, [], state) when is_binary(code), do: draft_edit(state, {:insert, code})
  # pass72 F: the hint chord is deliberate and its keys never answer, so it
  # opens hint mode over a card that has just appeared, as it does later.
  defp grace(code, mods, _state) when mods != [] do
    case Bindings.lookup(:composer, code, mods) do
      %{id: :hint_mode, action: action} -> result(action)
      _ -> :ignore
    end
  end

  defp grace(_code, _mods, _state), do: :ignore

  # pass72 G10 (QA Q11): a card that opened by itself answers only to its
  # own keys while the draft is empty. Any other character, or any character
  # once the draft has text, types into the composer under the card, where
  # the user sees it; "abc" used to approve a command with its "a". pass73
  # finisher (V1's request K3): its own keys are the decisions it offers (`n`
  # walks to the next one), so the "A" of "Also add …" types when the card
  # offers no "always". pass73 G2 (QA Q2-01): a card the user focused (^N,
  # `n`, a badge) is the same card over the same composer, so it follows the
  # same rule; it used to keep the whole dialog grammar, and "hey" typed at
  # it swallowed "h" and "e" and approved a command with its "y".
  defp typing_over_card?(_code, _mods, %{hint: %{}}), do: false

  defp typing_over_card?(code, mods, %{layers: [{:approval, id} | _]} = state)
       when is_binary(id) and (mods == [] or mods == [:shift]) do
    typing? = String.trim(draft_text(state)) != ""

    cond do
      code == :backspace -> typing?
      not is_binary(code) -> false
      not String.printable?(code) or String.length(code) != 1 or code == " " -> typing?
      typing? -> true
      true -> code not in card_answers(state, id)
    end
  end

  defp typing_over_card?(_code, _mods, _state), do: false

  # The letters a pending approval answers to: one per decision it offers,
  # `n` (the next one) and `?` (the keys, pass73 G2: the status row offers
  # "? keys" on an empty draft, and `?` used to type there instead).
  defp card_answers(state, id) do
    case Map.get(state.read_model.interactions, id) do
      %{kind: :approval} = item ->
        offered = decisions(item)

        [
          {"y", :approve in offered},
          {"Y", :approve_run in offered},
          {"A", :always_prefix in offered or :always_allow in offered},
          {"d", :deny in offered},
          {"D", :deny_stop in offered},
          {"n", true},
          {"?", true}
        ]
        |> Enum.flat_map(fn {key, offered?} -> if offered?, do: [key], else: [] end)

      _ ->
        ["n", "?"]
    end
  end

  @doc """
  pass73 finisher: whether Enter sends the composer's draft although an
  approval card is open: the draft under the card holds text. The card stays
  open. pass73 G2 (QA Q2-01): whether the card opened by itself or the user
  focused it (^N, `n`, a badge).
  """
  @spec typing_under_card?(map()) :: boolean()
  def typing_under_card?(%{hint: %{}}), do: false

  def typing_under_card?(%{layers: [{:approval, id} | _]} = state) when is_binary(id),
    do: String.trim(draft_text(state)) != ""

  def typing_under_card?(_state), do: false

  defp sending_under_card?(:enter, [], state), do: typing_under_card?(state)
  defp sending_under_card?(_code, _mods, _state), do: false

  defp send_under_card(state) do
    case SwarmCodeCLI.UI.SlashPalette.enter_completion(state) do
      {:complete, name} ->
        result({:complete_command, SwarmCodeCLI.UI.SlashPalette.action_name(name)})

      {:run, name} ->
        result({:run_command, SwarmCodeCLI.UI.SlashPalette.action_name(name)})

      {:run_argument, text} ->
        result({:run_argument, text})

      nil ->
        composer_send(state, fn -> draft_send(state) end)
    end
  end

  # pass73 G1 (QA Q1-02): the composer keys that act on a draft typed under
  # an approval card (G2: opened by itself or focused): the caret and selection moves, the line
  # and word deletions, undo, a new line, Tab's completion, and the two
  # other ways to send (Ctrl-S plain, Alt-Enter queue). Ctrl-C clears that
  # draft first in the reducer. Esc ("later"), PgUp/PgDn (the card's
  # command) and the global chords keep their meaning on the card.
  @composer_under_card [
    :complete,
    :composer_up,
    :composer_down,
    :composer_line_start,
    :composer_line_end,
    :composer_half_up,
    :composer_delete_word_backward,
    :composer_word_left,
    :composer_word_right,
    :composer_delete_word_forward,
    :composer_newline,
    :composer_undo,
    :composer_redo,
    :send_plain,
    :queue
  ]

  defp composing_under_card?(code, mods, state) do
    if typing_under_card?(state) do
      view = composer_view(state)
      context = Context.of(view)

      case Bindings.lookup(context, code, mods, overrides(state)) do
        %{id: id} -> id in @composer_under_card
        nil -> context == :composer and editor_fallthrough(code, mods, view) != :ignore
      end
    else
      false
    end
  end

  # The state as the composer sees it with the card set aside: no layer, the
  # caret in the draft. Only key resolution reads it; the reducer applies
  # the result to the real state, card and all.
  defp composer_view(state), do: %{state | layers: [], focus: "composer"}

  defp draft_edit(state, operation) do
    case State.current_draft_key(state) do
      nil -> :ignore
      key -> result({:editor, key, operation})
    end
  end

  # ------------------------------------------------------------ mouse wheel

  # pass70 F (E6's second half): a wheel notch scrolls three lines of what is
  # under the pointer and never moves focus. pass73 T9: wheel reports are on
  # by default, and the pane under the pointer is the transcript, the side
  # panel, the agent overlay or the pager. A modal layer (help, a report, the
  # pager) takes the wheel while it is open; the approval card is not modal,
  # so it takes the wheel only under the pointer; any other layer (a picker,
  # a form) ignores it.
  # cli020 D13: cli.json's `terminal.wheel_lines` (1..10, 3 by default).
  defp wheel_lines(state) do
    case Map.get(state, :wheel_lines) do
      lines when is_integer(lines) -> min(max(lines, 1), 10)
      _ -> 3
    end
  end

  defp wheel(kind, column, row, state) do
    lines = wheel_lines(state)
    wheel_delta(if(kind == :wheel_up, do: -lines, else: lines), column, row, state)
  end

  defp wheel_delta(delta, column, row, state) do
    case state.layers do
      # cli74 U1-2: the settings layer scrolls the region under the pointer.
      [] when is_map_key(state, :settings) and is_struct(state.settings, Settings.Layer) ->
        result({:settings, {:wheel, delta, column || 0, row || 0}})

      [] when is_struct(state.sessions, SwarmCodeCLI.UI.Sessions) ->
        result({:sessions, {:wheel, delta}})

      [:help | _] ->
        result({:scroll, "dialog", {:line, delta}})

      [{:command_report, _} | _] ->
        result({:scroll, "dialog", {:line, delta}})

      [{:detail, _, _} | _] ->
        result({:scroll, "detail", {:line, delta}})

      [{:approval, _} | _] ->
        if in_dialog?(column, row, state),
          do: result({:scroll, "dialog", {:line, delta}}),
          else: pane_wheel(column, row, delta, state)

      [_ | _] ->
        :ignore

      [] ->
        pane_wheel(column, row, delta, state)
    end
  end

  defp pane_wheel(_column, _row, delta, %{overlay: %{}}),
    do: result({:overlay, {:scroll, delta}})

  defp pane_wheel(nil, nil, delta, _state), do: result({:scroll, "main", {:line, delta}})

  defp pane_wheel(column, row, delta, state),
    do: result({:scroll, wheel_region(column, row, state), {:line, delta}})

  # The side panel docks in the inspector's rectangle (pass 72).
  defp wheel_region(column, row, state) do
    case state.size && Layout.for_state(state).rects do
      %{inspector: rect} ->
        if inside?(rect, column, row), do: "panel", else: "main"

      _ ->
        "main"
    end
  end

  defp in_dialog?(nil, nil, _state), do: false

  defp in_dialog?(column, row, state) do
    case SwarmCodeCLI.UI.Projector.Dialog.project(state, Layout.classify(state.size)) do
      %{rect: %{} = rect} -> inside?(rect, column, row)
      _ -> false
    end
  rescue
    _ -> false
  end

  defp inside?(%{x: x, y: y, width: w, height: h}, column, row),
    do: column >= x and column < x + w and row >= y and row < y + h

  # ------------------------------------------------------- tiny exit escape

  # At :too_small there is no dialog to read and no focus ring to walk, so the
  # unsent-changes confirmation accepts exactly one key and nothing else.
  defp tiny_unsent?(%{layers: [{:unsent_changes, _} | _]} = state),
    do: Layout.for_state(state).class == :too_small

  defp tiny_unsent?(_state), do: false

  defp confirm_exit?("X", [], :press, %{layers: [{:unsent_changes, kind} | _], exit_pending: kind}),
       do: true

  defp confirm_exit?(_code, _mods, _phase, _state), do: false

  defp tiny_exit("X", _mods, :press, %{
         layers: [{:unsent_changes, kind} | _],
         exit_pending: kind
       }) do
    if kind == :plain,
      do: result({:presenter_handoff_confirmed, :plain}),
      else: result({:quit_confirmed, :detach})
  end

  defp tiny_exit(:escape, [], :press, _state), do: result(:close_top_layer)
  defp tiny_exit(_code, _mods, _phase, _state), do: :ignore

  # ------------------------------------------------------------- activation

  @doc false
  # pass73 finisher (V1's request K1): Enter on the approval card with the
  # draft blank shows every line of a command the card cut ("… N more lines
  # · Enter shows all"), and folds it back once shown. Of a call the service
  # sent only a part of, it opens the whole.
  def modal_activate({:approval, id}, state, table) when is_binary(id) do
    whole = whole_call(state, id)

    cond do
      whole != nil -> result(whole)
      show_all?(state, id) -> result({:approval_show_all, id})
      true -> modal_focus_activate({:approval, id}, state, table)
    end
  end

  def modal_activate(layer, state, table), do: modal_focus_activate(layer, state, table)

  @doc "Whether Enter is the approval card's: it is the open layer and no message is typed."
  @spec enter_on_card?(map(), binary()) :: boolean()
  def enter_on_card?(state, id),
    do: match?([{:approval, ^id} | _], state.layers) and String.trim(draft_text(state)) == ""

  @doc """
  What opens the whole call the approval card `id` shows a part of, when Enter on
  the card does; nil when the card shows all of it, a decision has the focus, or
  the approval is drawn as a dialog, which has a row for it.
  """
  @spec whole_call(map(), binary()) :: {:open_detail, binary(), binary()} | nil
  def whole_call(state, id) do
    with true <- enter_on_card?(state, id) and state.focus in ["cancel", "approval_details"],
         %{run_id: run, approval: %{arguments_detail_ref: %{id: ref}}} <-
           Map.get(state.read_model.interactions, id),
         %{} <- state.size,
         %{} <- Map.get(Layout.for_state(state).rects, :composer) do
      {:open_detail, run, ref}
    else
      _ -> nil
    end
  end

  @doc """
  pass73 finisher: whether Enter on the open approval card `id` shows (or
  folds back) its whole command: the draft is blank, and the card cut lines
  or already shows them all.
  """
  @spec show_all?(map(), binary()) :: boolean()
  def show_all?(state, id) do
    with [{:approval, ^id} | _] <- state.layers,
         "" <- String.trim(draft_text(state)),
         %{} = item <- Map.get(state.read_model.interactions, id),
         nil <- item.approval && item.approval.arguments_detail_ref,
         %{} <- state.size do
      width = Layout.for_state(state).rects.main.width

      SwarmCodeCLI.UI.Projector.ApprovalCard.expanded?(state, item) or
        SwarmCodeCLI.UI.Projector.ApprovalCard.hidden_lines(state, width) > 0
    else
      _ -> false
    end
  end

  # pass75 interview: Enter on the note moves to the next question or sends
  # every answer, whatever is focused (an option, "other" or nothing).
  defp modal_focus_activate({:question, node}, _state, _table),
    do: result({:interview, {:confirm, node}})

  defp modal_focus_activate(_, %{focus: focus}, _) when focus in ["cancel", "close"],
    do: result(:close_top_layer)

  defp modal_focus_activate({:unsent_changes, kind}, %{focus: "confirm"} = state, table) do
    target =
      if kind == :plain,
        do: {:presenter_handoff_confirmed, :plain},
        else: {:quit_confirmed, :detach}

    activate({:local, target}, state, table)
  end

  defp modal_focus_activate({:confirm_intent, intent}, %{focus: "confirm"} = state, table),
    do: activate({:intent, intent}, state, table)

  defp modal_focus_activate({:approval, _}, state, table),
    do: approval_key(state.focus, state, table)

  defp modal_focus_activate({:library, _}, %{focus: focus} = state, _) do
    case SwarmCodeCLI.UI.Library.activation(state, focus) do
      nil -> :ignore
      action -> result(action)
    end
  end

  defp modal_focus_activate({:research_form, _}, %{focus: "start"}, _),
    do: result(:research_start)

  defp modal_focus_activate({:research_form, _}, %{focus: focus}, _)
       when focus in ["low", "medium", "high", "ultra"],
       do: result({:research_depth, String.to_atom(focus)})

  defp modal_focus_activate({:research_form, _}, _, _), do: :ignore

  defp modal_focus_activate({:feature_form, _, _}, %{focus: "submit"}, _),
    do: result(:feature_submit)

  defp modal_focus_activate({:feature_form, _, _}, %{focus: "field:" <> key} = state, _),
    do:
      if(SwarmCodeCLI.UI.FeatureForm.choice?(state, key),
        do: result({:feature_cycle, key, 1}),
        else: :ignore
      )

  defp modal_focus_activate({:feature_form, _, _}, _, _), do: :ignore

  # The go-to popup's rows come from the table, so Enter on one does exactly
  # what its letter does.
  defp modal_focus_activate({:jump, _}, state, table) do
    case Special.jump_action(state.focus) do
      nil -> :ignore
      action -> activate({:local, action}, state, table)
    end
  end

  defp modal_focus_activate({kind, _}, state, table) when kind in [:switcher, :action_menu] do
    entries = Switcher.visible(state, table)

    entry =
      Enum.find(entries, &(&1.id == state.focus)) ||
        if(state.focus == "query", do: List.first(entries))

    if entry, do: activate(entry.target, state, table), else: :ignore
  end

  # A picker row carries the command it sends; Enter on the query picks the
  # first row the query leaves, as in the switcher.
  defp modal_focus_activate({:model_picker, _, _} = layer, state, table) do
    rows = ModelPicker.rows(state, layer)

    row =
      Enum.find(rows, &(&1.id == state.focus)) || if(state.focus == "query", do: List.first(rows))

    if row, do: activate({:intent, row.intent}, state, table), else: :ignore
  end

  defp modal_focus_activate({kind, _}, state, table)
       when kind in [:runs_dashboard, :run_palette] do
    if Map.has_key?(state.read_model.runs, state.focus),
      do: activate({:local, {:navigate, {:run, state.focus}}}, state, table),
      else: :ignore
  end

  defp modal_focus_activate({:run_inspector, run_id, _}, state, table) do
    agent_id = state.focus
    find_target(state, table, &match?({:intent, {:stop_agent, ^run_id, ^agent_id, _}}, &1))
  end

  defp modal_focus_activate({:detail, _, _}, state, table) do
    direction =
      case state.focus do
        "next" -> :next
        "previous" -> :previous
        _ -> nil
      end

    if direction, do: activate({:local, {:detail_page, direction}}, state, table), else: :ignore
  end

  defp modal_focus_activate(_, _, _), do: :ignore

  @doc false
  def content_activate(state, table) do
    selected = Map.get(state.selection, state.focus)
    activity = state.read_model.activity[selected]

    cond do
      activity && activity.interaction ->
        activate(
          {:local, {:open_layer, {activity.interaction.kind, activity.interaction.id}}},
          state,
          table
        )

      activity ->
        activate({:local, {:navigate, {:run, activity.run_id}}}, state, table)

      Map.has_key?(state.read_model.runs, selected) ->
        activate({:local, {:navigate, {:run, selected}}}, state, table)

      # pass70 Q9: Enter on an edit opens its diff (select mode says "Enter
      # open"); before, it only folded the row open onto "edited x: 1
      # replacement(s)".
      diff = diff_target(state, selected) ->
        case find_target(state, table, &(&1 == diff)) do
          :ignore -> find_target(state, table, &match?({:local, {:expand, ^selected, _}}, &1))
          resolved -> resolved
        end

      # Runs in frames: Enter on a row that counts tool calls shows them.
      Turns.count_row?(state, selected) ->
        expand_calls(state, selected)

      # One whose own row is not drawn has only the answer's: nothing to open.
      Turns.hidden_call?(state, selected) ->
        :ignore

      # cli020 D17 (ux-live-12): Enter on a tool row opens its full output
      # whether or not the row cut it; with no output to open it folds the
      # row open where one is drawn (pass70 Q9), else does nothing.
      tool_row?(state, selected) and text_target(state, selected) != nil ->
        tool_open(state, selected)

      # pass71 F1/F2 (review R1/R2): a reply or an output the daemon sent
      # only in part opens whole; "(Enter opens)" used to fold it instead.
      detail = text_target(state, selected) ->
        case find_target(state, table, &(&1 == detail)) do
          :ignore -> find_target(state, table, &match?({:local, {:expand, ^selected, _}}, &1))
          resolved -> resolved
        end

      true ->
        find_target(state, table, &match?({:local, {:expand, ^selected, _}}, &1))
    end
  end

  @doc false
  def expand_calls(state, selected) do
    {:folded, key} = Turns.tool_group(state, selected)
    result({:expand, key, true})
  end

  @doc false
  # cli020 D17: a tool row of the transcript.
  def tool_row?(state, selected),
    do: match?(%{kind: :tool}, Map.get(state.read_model.transcript, selected))

  @doc false
  def tool_open(state, selected) do
    case text_target(state, selected) do
      {:local, action} -> result(action)
      nil -> :ignore
    end
  end

  @doc false
  def text_target(state, selected) do
    case Map.get(state.read_model.transcript, selected) do
      %{run_id: run, detail_ref: %{id: ref}} when is_binary(ref) ->
        {:local, {:open_detail, run, ref}}

      _ ->
        nil
    end
  end

  defp diff_target(state, selected) do
    case Map.get(state.read_model.transcript, selected) do
      %{run_id: run, tool: %{diff_ref: %{id: ref}}} when is_binary(ref) ->
        {:local, {:open_detail, run, ref}}

      _ ->
        nil
    end
  end

  @doc false
  def approval_key("approval_details", %{layers: [{:approval, id} | _]} = state, table) do
    case Map.get(state.read_model.interactions, id) do
      %{run_id: run, approval: %{arguments_detail_ref: %{id: ref}}} ->
        find_target(state, table, &(&1 == {:local, {:open_detail, run, ref}}))

      _ ->
        :ignore
    end
  end

  # Each approval key, and each control a surface draws for it, names a
  # decision. The intent is built from the pending interaction itself rather
  # than looked up among drawn targets, so the keys work wherever the card is
  # drawn; the reducer still authorizes it against the interaction's own
  # allowed decisions, and the daemon compares-and-sets.
  def approval_key(code, %{layers: [{:approval, id} | _]} = state, _table) do
    wanted =
      case code do
        value when value in ["y", "a", "approve"] -> :approve
        value when value in ["Y", "approve_run"] -> :approve_run
        value when value in ["A", "always_allow", "always_prefix"] -> :always
        value when value in ["d", "deny"] -> :deny
        value when value in ["D", "deny_stop"] -> :deny_stop
        _ -> nil
      end

    with true <- wanted != nil,
         %{kind: :approval, state: :pending} = item <- state.read_model.interactions[id],
         decision when not is_nil(decision) <- decision(item, wanted) do
      result(
        {:invoke,
         {:resolve_approval, item.run_id, item.node_id, item.id, item.expected_revision,
          decision}, elem(State.next_id(state, :request), 0)}
      )
    else
      _ -> :ignore
    end
  end

  def approval_key(_code, _state, _table), do: :ignore

  @doc """
  The decisions an approval offers, in key order.

  `allowed_decisions` when the source sends it (on the interaction or its
  approval), otherwise the older permissions: approve, deny and always allow.
  """
  @spec decisions(map()) :: [atom()]
  def decisions(item) do
    explicit =
      Map.get(item, :allowed_decisions) ||
        (is_map(item.approval) && Map.get(item.approval, :allowed_decisions))

    if is_list(explicit) and explicit != [],
      do: explicit,
      else: Enum.filter([:approve, :deny, :always_allow], &(&1 in item.allowed_actions))
  end

  defp decision(item, wanted) do
    offered = decisions(item)

    case wanted do
      :always ->
        Enum.find([:always_prefix, :always_allow], &(&1 in offered))

      wanted ->
        if wanted in offered, do: wanted
    end
  end

  # -------------------------------------------------------------- editors

  @doc """
  Which editor, if any, the current focus is typing into.

  `{:field_editor, key}` while a layer owns a text field, `{:editor, key}` for
  the composer's draft, `nil` when the keystroke is not typing at all.
  """
  @spec editor_context(map()) :: {:field_editor, term()} | {:editor, term()} | nil
  def editor_context(%{layers: [layer | _]} = state) do
    cond do
      # cli020 D15: a picker with a query takes text and Backspace into its
      # query whatever row has focus, Cancel and Confirm included.
      Switcher.field_key(layer) ->
        {:field_editor, Switcher.field_key(layer)}

      state.focus in ["cancel", "confirm"] ->
        nil

      # pass75 interview: the "other" editor of the note's current question.
      match?({:question, _}, layer) and state.focus == "other" ->
        {:question, node} = layer

        case Question.ask(state, node) do
          nil ->
            nil

          ask ->
            row = Question.current(ask, Question.interview(state, node))
            {:field_editor, {:question_other, row.id, row.expected_revision}}
        end

      match?({:research_form, _}, layer) and state.focus == "question" ->
        {:research_form, owner} = layer

        if state.library.command_id == nil,
          do: {:field_editor, {:research_question, owner}},
          else: nil

      match?({:feature_form, _, _}, layer) and String.starts_with?(state.focus, "field:") ->
        case state.feature_form do
          %{command_id: nil, owner: owner} ->
            {:field_editor,
             {:feature_field, owner, String.replace_prefix(state.focus, "field:", "")}}

          _ ->
            nil
        end

      true ->
        nil
    end
  end

  # cli74 U1-2: the settings layer's editors keep their own text; nothing
  # typed there reaches the draft or the overlay beneath it.
  def editor_context(%{settings: %Settings.Layer{}}), do: nil

  # The /sessions page keeps its own text too (`UI.Sessions`).
  def editor_context(%{sessions: %SwarmCodeCLI.UI.Sessions{}}), do: nil

  # orbit: Home's composer is the session's own draft; its list types into the
  # search field; its map types nowhere (its letters are bindings).
  def editor_context(%{home: %SwarmCodeCLI.UI.Home{focus: :composer}, source_epoch: epoch}),
    do: {:editor, {epoch, :home}}

  def editor_context(%{home: %SwarmCodeCLI.UI.Home{focus: :list}}),
    do: {:field_editor, SwarmCodeCLI.UI.Home.filter_key()}

  def editor_context(%{home: %SwarmCodeCLI.UI.Home{}}), do: nil

  # The agent overlay's composer takes the typing wherever its focus ring is.
  def editor_context(%{overlay: %{draft_key: key}}) when not is_nil(key), do: {:editor, key}

  def editor_context(%{focus: "composer"} = state) do
    case State.current_draft_key(state) do
      nil -> nil
      key -> {:editor, key}
    end
  end

  def editor_context(_), do: nil

  @doc false
  def edit(state, operation) do
    case editor_context(state) do
      {kind, key} -> result({kind, key, operation})
      _ -> :ignore
    end
  end

  @doc false
  def selected_run(state, selected) do
    cond do
      Map.has_key?(state.read_model.runs, selected) -> selected
      state.read_model.transcript[selected] -> state.read_model.transcript[selected].run_id
      state.read_model.activity[selected] -> state.read_model.activity[selected].run_id
      state.read_model.agents[selected] -> state.read_model.agents[selected].run_id
      match?({:run, _}, state.destination) -> elem(state.destination, 1)
      true -> nil
    end
  end

  @doc false
  def find_target(state, table, predicate) do
    table
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.find(fn {_, target} -> predicate.(target) end)
    |> case do
      nil -> :ignore
      {_, target} -> activate(target, state, table)
    end
  end

  # ------------------------------------------------------------ the turn

  @doc """
  The turn in view: the newest top-level run of the conversation on screen
  whose state is one of `states` and which may be stopped.

  A run launched by another run (a swarm the chat agent started) is not the
  turn; stopping it takes an explicit Stop.

  pass73 finisher (S's request K5): a run this session already asked to stop
  (`State.stops_asked`) is not the turn any more, even while the read model
  still draws it live. Ctrl-C and Esc then reach the next live turn, and once
  none is left Ctrl-C arms the quit instead of stopping the same run forever.
  """
  @spec live_turn(map(), [atom()]) :: map() | nil
  def live_turn(
        state,
        states \\ [:queued, :running, :streaming, :retrying]
      ) do
    asked = Map.get(state, :stops_asked, [])

    case State.current_draft_key(state) do
      {conversation, _} ->
        state.read_model.runs
        |> Map.values()
        |> Enum.filter(
          &(&1.conversation_id == conversation and is_nil(&1.parent_run_id) and
              &1.state in states and &1.id not in asked)
        )
        |> Enum.max_by(&{&1.started_at || 0, &1.created_sequence}, fn -> nil end)

      _ ->
        nil
    end
  end

  @doc "The current draft's text, or `\"\"` when no draft is in view."
  @spec draft_text(map()) :: binary()
  def draft_text(state) do
    case State.current_draft_key(state) do
      nil -> ""
      key -> Editor.text(Drafts.fetch(state.drafts, key).editor)
    end
  end

  @doc "The text of the field that takes the typing, cut at its cursor."
  @spec field_split(map()) :: {binary(), binary()}
  def field_split(state) do
    case editor_context(state) do
      {:field_editor, key} ->
        editor = SwarmCodeCLI.UI.FieldEditors.fetch(state.field_editors, key)
        String.split_at(Editor.text(editor), Editor.cursor(editor))

      _ ->
        {"", ""}
    end
  end

  @doc "The current draft as a send or queue intent, invoked with a fresh request id."
  def draft_dispatch(state, operation) when operation in [:send, :queue] do
    with key when not is_nil(key) <- State.current_draft_key(state),
         draft = Drafts.fetch(state.drafts, key),
         text = Editor.text(draft.editor),
         true <- String.trim(text) != "" do
      target = dispatch_target(state, draft, operation)
      refs = Enum.map(draft.attachments, & &1.reference)

      result(
        {:invoke, {:dispatch, operation, text, target, refs},
         elem(State.next_id(state, :request), 0)}
      )
    else
      _ -> :ignore
    end
  end

  @doc """
  Whom `draft` goes to when it is sent: its own target, else, for a message,
  the one `MainView.dispatch_target/1` answers. Commands and the queue are the
  conversation's.
  """
  @spec dispatch_target(map(), Draft.t(), :send | :queue) :: Intent.dispatch_target()
  def dispatch_target(state, %{target: :none} = draft, :send) do
    text = String.trim_leading(Editor.text(draft.editor))

    if MainView.many?(state) and not String.starts_with?(text, ["/", "!"]),
      do: MainView.dispatch_target(state),
      else: :main
  end

  def dispatch_target(_state, %{target: :none}, _operation), do: :main
  def dispatch_target(_state, %{target: target}, _operation), do: target

  defp destructive?({:run_control, :stop, _}), do: true
  defp destructive?({:stop_agent, _, _, _}), do: true
  defp destructive?(_), do: false

  @doc false
  def result(action) do
    case Action.validate(action) do
      {:ok, _} = ok -> ok
      _ -> :ignore
    end
  end
end
