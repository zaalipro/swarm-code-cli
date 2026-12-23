defmodule SwarmCodeCLI.UI.ConversationsTest do
  @moduledoc """
  Pass 70 E3: the session is no longer locked to one conversation. /resume
  and the palette list the project's conversations by title, a pick switches
  the service and then the view, /new starts one, and /approval and /trust
  set the project's mode through the service. The model picker groups by
  provider.
  """
  use ExUnit.Case, async: true

  alias SwarmCodeCLI.UI.{
    Capabilities,
    Drafts,
    Editor,
    Init,
    Input,
    Keymap,
    ModelPicker,
    Reducer,
    Size,
    Switcher
  }

  alias SwarmCodeCLI.UI.DataSource.{AdmissionError, DTO, Delivery, Delta}

  @a "11111111-1111-4111-8111-111111111111"
  @b "22222222-2222-4222-8222-222222222222"
  @key {@a, :main}

  defp watch_ready(state, slot, body) do
    watch = Map.fetch!(state.watches, slot)

    delivery = %Delivery{
      kind: :watch_ready,
      watch_ref: watch.watch_ref,
      request_id: nil,
      scope: watch.scope,
      generation: watch.generation,
      revision: 0,
      sequence: nil,
      body: body
    }

    {state, _} = Reducer.update(state, {:data, delivery})
    state
  end

  defp workspace(id, extra) do
    struct!(
      %DTO.WorkspaceSnapshot{
        conversation_id: id,
        allowed_actions: [:send, :queue],
        transcript: %DTO.TranscriptWindow{},
        runs_page: %DTO.PageInfo{},
        interactions_page: %DTO.PageInfo{}
      },
      extra
    )
  end

  defp ready(extra \\ []) do
    size = %Size{columns: 150, rows: 40}

    {state, _} =
      Reducer.init(%Init{
        size: size,
        capabilities: %Capabilities{size: size},
        source_epoch: "e",
        destination: {:conversation, @a},
        focus: "composer"
      })

    state
    |> watch_ready(:shell, %DTO.ShellSnapshot{
      counts: %DTO.Counts{},
      connection: %DTO.Connection{source_epoch: "e"}
    })
    |> watch_ready(:workspace, workspace(@a, extra))
  end

  defp type(state, text) do
    {state, _} = Reducer.update(state, {:editor, @key, {:insert, text}})
    state
  end

  defp send_draft(state, text) do
    state = type(state, text)
    intent = {:dispatch, :send, text, :main, []}
    {:ok, action} = Keymap.activate({:intent, intent}, state, %{"send" => {:intent, intent}})
    Reducer.update(state, action)
  end

  # A page answers the request that asked for it, by id.
  defp respond(state, request, body) do
    body =
      if Map.has_key?(body, :request_id), do: %{body | request_id: request.request_id}, else: body

    delivery = %Delivery{
      kind: :response,
      request_id: request.request_id,
      watch_ref: nil,
      scope: request.scope,
      generation: request.generation,
      revision: nil,
      sequence: nil,
      body: body
    }

    Reducer.update(state, {:data, delivery})
  end

  defp list do
    %DTO.ConversationList{
      project: "ailogic",
      current_id: @a,
      items: [
        %DTO.ConversationSummary{
          id: @a,
          title: "Authentication review",
          run_count: 3,
          live: true,
          current: true
        },
        %DTO.ConversationSummary{id: @b, title: "", run_count: 1}
      ]
    }
  end

  test "/resume opens the palette on the conversations and asks the service for them" do
    {state, effects} = send_draft(ready(), "/resume")
    assert [{:switcher, _} = layer | _] = state.layers
    key = Switcher.field_key(layer)
    assert Editor.text(SwarmCodeCLI.UI.FieldEditors.fetch(state.field_editors, key)) == "#"
    assert Editor.text(Drafts.fetch(state.drafts, @key).editor) == ""

    assert [request] = for({:query, request} <- effects, do: request)
    assert {:conversation_list, nil, 50, _} = request.kind
    assert request.origin == {:conversation, :list}

    {state, []} = respond(state, request, list())
    labels = Enum.map(Switcher.visible(state), & &1.label)

    # cli020 E20: "open" (else the age) is the row's right edge, not its label.
    assert "Authentication review · 3 runs · live" in labels

    assert %{right: "open"} =
             Enum.find(Switcher.visible(state), &(&1.label =~ "Authentication review"))

    assert "Untitled conversation · 1 run" in labels
    refute Enum.any?(labels, &String.contains?(&1, @a))
  end

  test "the palette keeps the service's order, the open one last before New conversation" do
    {state, effects} = send_draft(ready(), "/resume")
    [request] = for {:query, request} <- effects, do: request

    newest_first = %DTO.ConversationList{
      project: "ailogic",
      current_id: @a,
      items: [
        %DTO.ConversationSummary{id: @b, title: "Zebra migration", run_count: 1},
        %DTO.ConversationSummary{id: @a, title: "Alpha review", run_count: 2, current: true}
      ]
    }

    {state, []} = respond(state, request, newest_first)

    titles =
      for %{kind: :conversation} = entry <- Switcher.visible(state),
          do: entry.title || entry.label

    assert ["Zebra migration", "Alpha review", "New conversation"] = titles
  end

  test "a picked conversation switches the service, then the view follows" do
    {state, effects} = Reducer.update(ready(), {:open_layer, Switcher.open(ready(), "main")})
    [list_request] = for {:query, request} <- effects, do: request
    {state, _} = respond(state, list_request, list())

    entry = Enum.find(Switcher.visible(state), &(&1.target == {:local, {:open_conversation, @b}}))
    assert entry.title == "Untitled conversation"

    {state, effects} = Reducer.update(state, {:open_conversation, @b})
    assert state.layers == []
    assert [request] = for({:command, request} <- effects, do: request)
    assert request.kind == {:conversation_open, @b}
    assert state.destination == {:conversation, @a}

    {state, effects} =
      respond(state, request, %DTO.Outcome{request_id: request.request_id, status: :accepted})

    assert state.destination == {:conversation, @b}
    assert state.focus == "composer"
    assert Enum.any?(effects, &match?({:watch, %{scope: %{kind: :conversation, id: @b}}}, &1))
  end

  test "picking the conversation already open only closes the palette" do
    state = ready()
    {state, _} = Reducer.update(state, {:open_layer, Switcher.open(state, "main")})
    {state, effects} = Reducer.update(state, {:open_conversation, @a})
    assert state.layers == []
    assert for({:command, request} <- effects, do: request) == []
  end

  test "/new starts a conversation and opens it; a refusal says so" do
    {state, effects} = send_draft(ready(), "/new")
    assert [request] = for({:command, request} <- effects, do: request)
    assert request.kind == {:conversation_new}

    {refused, _} =
      respond(state, request, %DTO.Outcome{
        request_id: request.request_id,
        status: :deadline_exceeded
      })

    assert refused.notice == {:command_feedback, "A new conversation could not be started."}

    {state, _} =
      respond(state, request, %DTO.Outcome{
        request_id: request.request_id,
        status: :accepted,
        identifiers: [@b]
      })

    assert state.destination == {:conversation, @b}
  end

  # /fork, /delete and /resume <words> are the service's: it moves to the other
  # conversation and answers its id. The view stayed on the old one, whose
  # messages the service then refused.
  describe "a command that moves the service to another conversation" do
    defp moved(request, ids) do
      %DTO.Outcome{
        request_id: request.request_id,
        status: :accepted,
        identifiers: ids,
        feedback: %DTO.Feedback{kind: :navigate, feature: :conversations}
      }
    end

    for command <- ["/fork", "/resume second"] do
      test "#{command} moves the view with it" do
        {state, effects} = send_draft(ready(), unquote(command))
        assert [request] = for({:command, request} <- effects, do: request)
        assert {:dispatch, :send, unquote(command), _, _} = request.kind

        {state, effects} = respond(state, request, moved(request, [@b]))

        assert state.destination == {:conversation, @b}
        assert state.focus == "composer"
        assert Editor.text(Drafts.fetch(state.drafts, @key).editor) == ""
        assert Enum.any?(effects, &match?({:watch, %{scope: %{kind: :conversation, id: @b}}}, &1))
      end
    end

    test "a confirmed /delete moves the view with it" do
      {state, _} = send_draft(ready(), "/delete")
      {state, effects} = send_draft(state, "/delete")
      assert [request] = for({:command, request} <- effects, do: request)

      {state, _} = respond(state, request, moved(request, [@b]))
      assert state.destination == {:conversation, @b}
    end

    test "also when another draft is in front by the time the answer comes" do
      {state, effects} = send_draft(ready(), "/fork")
      [request] = for {:command, request} <- effects, do: request
      {state, _} = Reducer.update(state, :open_home)
      assert state.home

      {state, _} = respond(state, request, moved(request, [@b]))
      assert state.destination == {:conversation, @b}
      assert state.home == nil
    end

    test "why it is not the expected one is said once the view is there" do
      {state, _} = send_draft(ready(), "/delete")
      {state, effects} = send_draft(state, "/delete")
      [request] = for {:command, request} <- effects, do: request
      outcome = moved(request, [@b])
      words = "Deleted. The conversation it would open is open in another ncode session."
      feedback = %DTO.Feedback{kind: :notice, title: "Conversation", text: words}
      outcome = %{outcome | feedback: feedback}

      {state, _} = respond(state, request, outcome)
      assert state.destination == {:conversation, @b}
      assert state.notice == {:command_feedback, words}
    end

    test "/rename answers with the same title and moves nothing" do
      {state, effects} = send_draft(ready(), "/rename Second look")
      [request] = for {:command, request} <- effects, do: request
      feedback = %DTO.Feedback{kind: :notice, title: "Conversation", text: "Renamed."}

      {state, effects} =
        respond(state, request, %{moved(request, [@a]) | feedback: feedback})

      assert state.destination == {:conversation, @a}
      assert for({:watch, watch} <- effects, do: watch) == []
      assert state.notice == {:command_feedback, "Renamed."}
    end

    # A queued /delete answers no request: its toast names where the service went.
    test "a queued /delete moves the view by its toast, and no other toast does" do
      toast = %DTO.Toast{
        id: "33333333-3333-4333-8333-333333333333",
        level: :info,
        title: "Conversation",
        text: "Deleted by a queued /delete; this session moved to another conversation.",
        conversation_id: @b,
        at: 1,
        revision: 1
      }

      finished = %{toast | title: "Finished", run_id: "r"}
      assert toasted(ready(), finished).destination == {:conversation, @a}
      assert toasted(ready(), %{toast | conversation_id: nil}).destination == {:conversation, @a}

      state = toasted(ready(), toast)
      assert state.destination == {:conversation, @b}
      assert [%{text: "Deleted by" <> _}] = state.read_model.toasts
    end

    defp toasted(state, toast) do
      watch = state.watches.shell

      delivery = %Delivery{
        kind: :delta,
        watch_ref: watch.watch_ref,
        request_id: nil,
        scope: watch.scope,
        generation: watch.generation,
        revision: 1,
        sequence: watch.sequence + 1,
        body: %Delta{
          kind: :toast,
          entity_id: toast.id,
          body: toast,
          revision: 1,
          sequence: watch.sequence + 1
        }
      }

      {state, _} = Reducer.update(state, {:data, delivery})
      state
    end

    test "without a conversation named it opens the list" do
      {state, effects} = send_draft(ready(), "/fork")
      [request] = for {:command, request} <- effects, do: request

      {state, _} = respond(state, request, moved(request, []))
      assert state.destination == {:conversation, @a}
      assert [{:switcher, _} = layer | _] = state.layers
      key = Switcher.field_key(layer)
      assert Editor.text(SwarmCodeCLI.UI.FieldEditors.fetch(state.field_editors, key)) == "#"
    end
  end

  # pass 89a (Gate B B08): attached, ncode serve refuses a conversation
  # another session holds with its own sentence; the notice shows it, and the
  # generic words stay the fallback for a refusal without words.
  test "a refused open or new shows the service's words, else the generic ones" do
    busy = "  That conversation is open in another ncode session. "
    shown = "That conversation is open in another ncode session."

    {state, effects} = Reducer.update(ready(), {:open_conversation, @b})
    [open] = for({:command, request} <- effects, do: request)

    # A refusal without words (no reason) keeps the generic sentence.
    for {reason, words} <- [
          {%DTO.Refusal{code: "conversation_busy", text: busy}, shown},
          {nil, "That conversation could not be opened."}
        ] do
      {refused, _} =
        respond(state, open, %DTO.Outcome{
          request_id: open.request_id,
          status: :rejected,
          error: AdmissionError.new(:not_allowed),
          reason: reason
        })

      assert refused.notice == {:command_feedback, words}
      assert refused.destination == {:conversation, @a}
    end

    {state, effects} = send_draft(ready(), "/new")
    [new] = for({:command, request} <- effects, do: request)

    for {reason, words} <- [
          {%DTO.Refusal{code: "conversation_busy", text: busy}, shown},
          {nil, "A new conversation could not be started."}
        ] do
      {refused, _} =
        respond(state, new, %DTO.Outcome{
          request_id: new.request_id,
          status: :rejected,
          error: AdmissionError.new(:not_allowed),
          reason: reason
        })

      assert refused.notice == {:command_feedback, words}
    end
  end

  test "/approval sets the project's mode; bare, it opens a picker of the three" do
    {state, effects} = send_draft(ready(), "/approval full")
    assert [request] = for({:command, request} <- effects, do: request)
    assert request.kind == {:project_update, :full_access, nil}
    assert Editor.text(Drafts.fetch(state.drafts, @key).editor) == ""

    # pass73 T7: the three modes, the current one checked; a pick sets it.
    {state, _effects} = send_draft(ready(approval_mode: :auto), "/approval")
    assert [{:switcher, _} | _] = state.layers
    rows = Switcher.visible(state)

    assert Enum.map(rows, &{&1.title, &1.current?}) == [
             {"read-only", false},
             {"auto", true},
             {"full access", false}
           ]

    # The cursor starts on the current mode (live check: it started above
    # the rows, so Down then Enter chose read-only): Enter keeps the mode,
    # Down is the next one.
    full = Enum.find(rows, &(&1.title == "full access"))
    assert state.focus == Enum.find(rows, & &1.current?).id
    table = Map.new(rows, &{&1.id, &1.target})
    {:ok, down} = Keymap.resolve(Input.key(:down), state, table)
    assert elem(Reducer.update(state, down), 0).focus == full.id

    {state, effects} = Reducer.update(state, elem(full.target, 1))
    assert [%{kind: {:project_update, :full_access, nil}}] = for({:command, r} <- effects, do: r)
    assert state.layers == []

    {state, []} = send_draft(ready(), "/approval sometimes")
    assert {:command_feedback, "Approval is read-only, auto or full" <> _} = state.notice
    assert Editor.text(Drafts.fetch(state.drafts, @key).editor) == "/approval sometimes"
  end

  test "/trust trusts the project" do
    {_state, effects} = send_draft(ready(), "/trust")
    assert [request] = for({:command, request} <- effects, do: request)
    assert request.kind == {:project_update, nil, true}
    assert request.origin == {:project, :update}
  end

  test "Enter on the /resume query opens the newest other conversation" do
    {state, effects} = send_draft(ready(), "/resume")
    [request] = for {:query, request} <- effects, do: request
    {state, _} = respond(state, request, list())
    table = Map.new(Switcher.visible(state), &{&1.id, &1.target})

    assert {:ok, {:open_conversation, @b}} = Keymap.resolve(Input.key(:enter), state, table)
  end

  describe "the model picker" do
    defp options do
      [
        %DTO.ModelOption{provider_id: "p1", provider: "Alpha", model: "a-large"},
        %DTO.ModelOption{provider_id: "p1", provider: "Alpha", model: "shared"},
        %DTO.ModelOption{provider_id: "p2", provider: "Beta", model: "shared"},
        %DTO.ModelOption{provider_id: "p2", provider: "Beta", model: "b-mini"}
      ]
    end

    test "groups rows by provider and checks the model on its own provider" do
      state = ready(models: options(), chat_model: "shared", chat_provider: "Beta")
      layer = ModelPicker.open(state, :chat)
      {state, _} = Reducer.update(state, {:open_layer, layer})
      rows = ModelPicker.rows(state, layer)

      # The model in use's provider is listed first (pass70 Q5).
      assert Enum.map(rows, &{&1.provider, &1.model, &1.first_in_group?, &1.current?}) == [
               {"Beta", "shared", true, true},
               {"Beta", "b-mini", false, false},
               {"Alpha", "a-large", true, false},
               {"Alpha", "shared", false, false}
             ]
    end

    test "without a provider name the model alone decides" do
      state = ready(models: options(), chat_model: "shared")
      layer = ModelPicker.open(state, :chat)
      {state, _} = Reducer.update(state, {:open_layer, layer})
      assert Enum.count(ModelPicker.rows(state, layer), & &1.current?) == 2
    end
  end
end
