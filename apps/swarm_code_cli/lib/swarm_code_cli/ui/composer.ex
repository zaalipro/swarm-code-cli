defmodule SwarmCodeCLI.UI.Composer do
  @moduledoc """
  pass73: what the composer's keys do now, derived from the state alone.

  `enter_action/1` is the one answer the footer hint (T6), the transcript's
  pending marks (T3/T8) and the keymap agree on:

    * `:none`: Enter does nothing to the composer (no draft text, a layer or
      select mode owns Enter).
    * `:complete`: the slash palette is open on a command that takes an
      argument; Enter writes `/<name> ` and the caret waits (T4).
    * `:run_command`: Enter runs a command: an exact slash command, the
      palette's highlighted command that takes no argument (T4), or a
      message that names "workflow" and goes as `/create-workflow` (T5).
    * `:steer`: a plain message goes to this conversation's live chat turn
      (T3), paused or not started yet included (the daemon hands it to the
      turn's root agent, which reads it when it goes on), to the lead of the
      run on screen (`MainView.target/1`), or the agent overlay's composer
      steers its agent.
    * `:queue`: `/compact` waits for the running chat turn to end.
    * `:send`: a plain message starts a turn.
    * `:show_all`: the approval card is on top and the draft is blank: Enter
      shows every line of the command the card cut (pass73 finisher, V1's
      request K1).
    * `:fold`: the same, once the card shows them all: Enter folds it back
      (pass73 G1, QA Q1-05).
    * `:open_call`: the same, on a card that shows a part of a long call: Enter
      opens the whole.

  pass73 finisher: under an approval card (G2: opened by itself or
  focused), a draft with text is still the composer's (`Keymap.typing_under_card?/1`), so
  Enter does with it what it does without the card.

  The daemon has the last word: it may still queue a message the client
  expected to steer, and the transcript shows what actually happened.
  """

  alias SwarmCodeCLI.UI.{Drafts, Editor, Keymap, MainView, SlashPalette, State, WorkflowKeyword}
  alias SwarmCodeCLI.UI.Reducer.Remote

  @type enter_action ::
          :send
          | :steer
          | :queue
          | :run_command
          | :complete
          | :show_all
          | :fold
          | :open_call
          | :shell
          | :none
  @type esc_action ::
          {:stop, map()}
          | :stop_command
          | :close_layer
          | :close_overlay
          | :dismiss_completion
          | :back
          | :none

  # The chat turn takes a steer while it is live. pass73 finisher (S's
  # request K2): a paused or not yet started turn is steered too, as the
  # daemon does (`Engine.steer/4` reaches every registered chat run; the root
  # agent reads the message when the turn goes on).
  @steerable [:running, :streaming, :waiting_question, :waiting_approval, :retrying]
  @waiting [:queued, :paused]

  # A command that changes the conversation itself waits for its chat turn
  # (T3; pass73 S queues `/compact` then), where every other command,
  # run-launching ones included, starts at once beside the live runs.
  @after_turn ~w(compact)

  @doc "What Enter does with the composer now (see the moduledoc)."
  @spec enter_action(map()) :: enter_action()
  def enter_action(state) do
    text = draft_text(state)

    cond do
      String.trim(text) == "" -> blank_action(state)
      Map.get(state, :overlay) != nil -> :steer
      Keymap.typing_under_card?(state) -> composer_action(state, text)
      Map.get(state, :layers, []) != [] -> :none
      Map.get(state, :focus) != "composer" -> :none
      true -> composer_action(state, text)
    end
  end

  # pass73 G1 (QA Q1-05): once the card shows every line, Enter folds it.
  defp blank_action(%{layers: [{:approval, id} | _]} = state) when is_binary(id) do
    cond do
      Keymap.whole_call(state, id) != nil -> :open_call
      not Keymap.show_all?(state, id) -> :none
      Map.get(state.selection, "approval_all") == id -> :fold
      true -> :show_all
    end
  end

  defp blank_action(_state), do: :none

  @doc """
  What Esc does now: `{:stop, run}` stops the turn in view (the run summary,
  so a surface can name it), `:close_layer`/`:close_overlay` closes what is
  on top, `:dismiss_completion` closes the `@path` list, `:back` leaves an
  opened run or the side list (with many entries, `UI.MainView`, Esc stops
  no run), `:none` nothing. `:stop_command` is a `!` command that runs: it is
  stopped before any turn, and before Esc goes back.
  """
  @spec esc_action(map()) :: esc_action()
  def esc_action(state) do
    cond do
      Map.get(state, :layers, []) != [] ->
        :close_layer

      Map.get(state, :overlay) != nil ->
        :close_overlay

      SwarmCodeCLI.UI.Reducer.PathCompletion.open?(state) ->
        :dismiss_completion

      # cli021 B3: and the slash command's argument list.
      SlashPalette.args_open?(state) ->
        :dismiss_completion

      Map.get(state, :focus) in ["main", "inspector"] ->
        :none

      shell_running?(state) ->
        :stop_command

      MainView.many?(state) ->
        if MainView.of(state) == :runs, do: :none, else: :back

      true ->
        case Keymap.live_turn(state) do
          %{allowed_actions: actions} = run -> if :stop in actions, do: {:stop, run}, else: :none
          nil -> :none
        end
    end
  end

  @doc """
  This conversation's chat turn that is live now, or nil: the newest
  top-level `:chat` run of the conversation in view whose state is live.
  A swarm or a workflow running beside it is not the turn.
  """
  @spec chat_turn(map()) :: map() | nil
  def chat_turn(state) do
    case State.current_draft_key(state) do
      {conversation, _} ->
        state.read_model.runs
        |> Map.values()
        |> Enum.filter(
          &(&1.conversation_id == conversation and is_nil(&1.parent_run_id) and
              &1.kind == :chat and &1.state in (@steerable ++ @waiting))
        )
        |> Enum.max_by(&{&1.started_at || 0, &1.created_sequence}, fn -> nil end)

      _ ->
        nil
    end
  end

  @doc "The live turn a message for the assistant joins, or nil."
  @spec message_turn(map()) :: map() | nil
  def message_turn(state),
    do: if(MainView.many?(state), do: MainView.assistant_turn(state), else: chat_turn(state))

  @doc "Whether a slash command waits for the running chat turn (T3)."
  @spec after_turn_command?(binary()) :: boolean()
  def after_turn_command?(text) when is_binary(text) do
    case command_name(text) do
      nil -> false
      name -> name in @after_turn
    end
  end

  def after_turn_command?(_text), do: false

  @doc "The command name of a slash command's text (`\"/compact x\"` → `\"compact\"`), or nil."
  @spec command_name(binary()) :: binary() | nil
  def command_name(text) when is_binary(text) do
    case Regex.run(~r/^\/([A-Za-z0-9_.-]+)(?:\s|\z)/, String.trim_leading(text)) do
      [_, name] -> String.downcase(name)
      _ -> nil
    end
  end

  def command_name(_text), do: nil

  @doc """
  cli020 D7 (decision 4c): whether the draft is a shell command, `!` as its
  very first character (no leading space). E draws the `$` chip from it.
  """
  @spec shell?(map()) :: boolean()
  def shell?(state), do: String.starts_with?(draft_text(state), "!")

  @doc """
  Runs in frames: who gets what Enter sends, as the input line and the footer
  name it: `MainView.target/1` for a message, also before one is typed. All else
  goes to the conversation, whichever run gets the messages.
  """
  @spec addressee(map()) :: MainView.target()
  def addressee(state) do
    if String.trim(draft_text(state)) == "" or message?(state),
      do: MainView.target(state),
      else: MainView.assistant(state)
  end

  @doc """
  Whether the draft is a message: no `!` command, no `/` command and nothing
  that goes as `/create-workflow`.
  """
  @spec message?(map()) :: boolean()
  def message?(state) do
    text = draft_text(state)
    trimmed = String.trim_leading(text)

    trimmed != "" and not shell?(state) and not String.starts_with?(trimmed, "/") and
      not routes?(state)
  end

  @doc """
  Whether the draft goes as `/create-workflow` because it names a workflow
  (`WorkflowKeyword`). Not while the message is about a workflow: that one
  names it as a matter of course.
  """
  @spec routes?(map()) :: boolean()
  def routes?(state) do
    WorkflowKeyword.routes?(draft_text(state)) and
      not match?(%{to: {:about, _}, role: :run_workflow}, MainView.target(state))
  end

  @doc "The shell command of a `!` draft without its `!` (trimmed), or nil."
  @spec shell_command(map()) :: binary() | nil
  def shell_command(state) do
    case draft_text(state) do
      "!" <> rest -> String.trim(rest)
      _ -> nil
    end
  end

  @doc """
  cli020 D7: whether a shell command of the conversation in view is running:
  its `shell.run` is unanswered, or the conversation's list of shell commands
  (`DTO.ShellItem`, C15) says that it runs.
  """
  @spec shell_running?(map()) :: boolean()
  def shell_running?(state) do
    conversation = Remote.conversation(state)

    Enum.any?(state.requests, fn {_, request} ->
      match?({:shell_run, ^conversation, _}, request.kind)
    end) or
      Enum.any?(state.read_model.shells, fn {_, shell} ->
        shell.state == :running and shell.conversation_id == conversation
      end)
  end

  defp composer_action(state, text) do
    trimmed = String.trim_leading(text)

    cond do
      shell_command(state) not in [nil, ""] -> :shell
      String.starts_with?(trimmed, "/") -> slash_action(state, text)
      routes?(state) -> :run_command
      true -> message_action(state)
    end
  end

  defp slash_action(state, text) do
    case SlashPalette.enter_completion(state) do
      {:complete, _name} ->
        :complete

      # cli021 B3: Enter on the argument list completes the row and runs.
      {:run_argument, _text} ->
        :run_command

      # pass73 finisher: `/com` Enter runs `/compact`, which the daemon queues
      # behind a live chat turn, so the hint says "queue" then too.
      {:run, name} ->
        if name in @after_turn and chat_turn(state) != nil, do: :queue, else: :run_command

      nil ->
        if after_turn_command?(text) and chat_turn(state) != nil,
          do: :queue,
          else: :run_command
    end
  end

  defp message_action(state) do
    joins? =
      case addressee(state).to do
        {:lead, _, _} -> true
        {:about, _} -> false
        :assistant -> message_turn(state) != nil
      end

    if joins?, do: :steer, else: :send
  end

  defp draft_text(state) do
    case State.current_draft_key(state) do
      nil ->
        ""

      key ->
        case Map.get(state, :drafts) do
          %Drafts{} = drafts -> Editor.text(Drafts.fetch(drafts, key).editor)
          _ -> ""
        end
    end
  end
end
