defmodule SwarmCodeCLI.UI.Settings.C74ProviderTest do
  @moduledoc """
  cli74 U1-17 (§3.10.1, D11): a message while the conversation's chat
  provider cannot answer is not sent — the draft stays, the status says why
  and where; commands still go; F2 then opens Providers; the header chip
  shows while it holds; the service's own refusal reads the same; an older
  service that sends the provider's name alone is never second-guessed.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.UI.Pass73Helpers

  alias SwarmCodeCLI.UI.{Input, Keymap, Projector, Reducer, SafeText, State}
  alias SwarmCodeCLI.UI.DataSource.{Delivery, DTO}
  alias SwarmCodeCLI.UI.Settings.{ChatProvider, Layer}

  @words "No model provider can answer: openrouter has no key · F2 opens Settings › Providers"

  defp with_provider(state, provider) do
    workspace = Map.fetch!(state.read_model.snapshots, :workspace)

    snapshots =
      Map.put(state.read_model.snapshots, :workspace, %{workspace | chat_provider: provider})

    %{state | read_model: %{state.read_model | snapshots: snapshots}}
  end

  defp keyless, do: with_provider(ready(), %{name: "openrouter", usable: false})

  defp enter(state) do
    {:ok, action} = Keymap.draft_send(state)
    Reducer.update(state, action)
  end

  defp status_text(state) do
    {scene, _} = Projector.project(state)

    scene.regions
    |> Enum.flat_map(& &1.blocks)
    |> Enum.map_join("\n", fn block ->
      block |> Map.get(:spans, []) |> Enum.map_join("", &SafeText.value(&1.text))
    end)
  end

  test "Enter with a keyless provider keeps the draft and says why and where" do
    state = type(keyless(), "hello there")
    {state, effects} = enter(state)

    assert requests(effects) == []
    assert text(state) == "hello there"
    assert state.notice == {:command_feedback, @words}
    assert status_text(state) =~ "No model provider can answer: openrouter has no key"
  end

  # The words of the first Enter stayed in the state once they had faded, so the same words were
  # no news to the next Enter, which then did nothing and said nothing.
  test "a second Enter, once the words have faded, says them again" do
    {state, _} = %{keyless() | now: 1_000_000} |> type("hello there") |> enter()
    assert status_text(state) =~ "No model provider can answer"

    later = %{state | now: 1_000_000 + State.notice_ms()}
    refute status_text(later) =~ "No model provider can answer"

    {again, effects} = enter(later)
    assert requests(effects) == []
    assert status_text(again) =~ "No model provider can answer"

    # And they fade again.
    refute status_text(%{again | now: later.now + State.notice_ms()}) =~ "No model provider"
  end

  test "S1's shape: chat_provider_usable false beside the provider's name" do
    workspace = Map.fetch!(ready().read_model.snapshots, :workspace)

    workspace =
      workspace |> Map.put(:chat_provider, "DeepSeek") |> Map.put(:chat_provider_usable, false)

    state = ready()

    state = %{
      state
      | read_model: %{
          state.read_model
          | snapshots: %{state.read_model.snapshots | workspace: workspace}
        }
    }

    assert ChatProvider.missing(state) == {:missing, "DeepSeek"}

    {state, effects} = state |> type("hi") |> enter()
    assert requests(effects) == []

    assert state.notice ==
             {:command_feedback,
              "No model provider can answer: DeepSeek has no key · F2 opens Settings › Providers"}

    usable = %{
      state
      | read_model: %{
          state.read_model
          | snapshots: %{
              state.read_model.snapshots
              | workspace: %{workspace | chat_provider_usable: nil}
            }
        }
    }

    assert ChatProvider.missing(usable) == nil
  end

  test "with no provider at all the words say none is set up" do
    state = ready() |> with_provider(%{name: nil, usable: false}) |> type("hi")
    {state, _effects} = enter(state)

    assert state.notice ==
             {:command_feedback,
              "No model provider is set up yet · F2 opens Settings › Providers"}
  end

  test "a command still goes: /model and friends fix the provider" do
    state = type(keyless(), "/compact")
    {_state, effects} = enter(state)
    assert [%{kind: {:dispatch, :send, "/compact", _, _}}] = requests(effects)
  end

  test "F2 then opens Settings at Providers; an explicit /settings argument still wins" do
    {state, _} = keyless() |> type("hello") |> enter()
    opened = press!(state, Input.key({:function, 2}))
    assert Layer.section(opened.settings) == :providers
    assert text(opened) == "hello"

    layout = Reducer.update(keyless(), {:settings_open, {:section, :layout}}) |> elem(0)
    assert Layer.section(layout.settings) == :layout
  end

  test "the header chip shows while the provider cannot answer, and goes when it can" do
    assert status_text(keyless()) =~ "no model provider · Providers"

    usable = with_provider(ready(), %{name: "openrouter", usable: true})
    refute status_text(usable) =~ "no model provider"
  end

  test "an older service that names the provider alone is never refused by the client" do
    state = ready() |> with_provider("openrouter") |> type("hello")
    assert ChatProvider.missing(state) == nil
    {_state, effects} = enter(state)
    assert [%{kind: {:dispatch, :send, "hello", _, _}}] = requests(effects)

    opened = press!(ready(), Input.key({:function, 2}))
    assert Layer.section(opened.settings) == :overview
  end

  test "the service's own refusal (by its words, whatever its code) reads the same words" do
    state = ready() |> type("hello")
    {state, effects} = enter(state)
    [request] = requests(effects)

    refusal = %DTO.Refusal{
      code: "not_allowed",
      text: "No model provider can answer: DeepSeek has no key. Add one in /settings providers."
    }

    {state, _} =
      Reducer.update(
        state,
        {:data,
         %Delivery{
           kind: :response,
           request_id: request.request_id,
           watch_ref: nil,
           scope: request.scope,
           generation: request.generation,
           revision: nil,
           sequence: nil,
           body: %DTO.Outcome{
             request_id: request.request_id,
             status: :rejected,
             identifiers: [],
             reason: refusal,
             error: SwarmCodeCLI.UI.DataSource.AdmissionError.new(:not_allowed)
           }
         }}
      )

    assert Map.get(state.mutation_reasons, request.origin) ==
             "No model provider can answer: DeepSeek has no key · F2 opens Settings › Providers"

    assert text(state) == "hello"
  end

  describe "startup_conversation: ask" do
    test "the resume picker opens once the shell is ready, as /resume opens it" do
      state = booting(init: [resume_picker?: true])
      assert state.pending_resume_picker and state.layers == []
      state = shell_ready(state)
      assert [{:switcher, _} | _] = state.layers
      refute state.pending_resume_picker
    end

    test "ncode settings wins over the picker" do
      state = booting(init: [resume_picker?: true, settings_open: ""]) |> shell_ready()
      assert state.settings != nil
      refute state.pending_resume_picker
      refute Enum.any?(state.layers, &match?({:switcher, _}, &1))
    end
  end
end
