defmodule SwarmCodeCLI.UI.Pass89aChainFactsScreenTest do
  @moduledoc """
  pass 89a (E36): a run summary may carry `chained` (an automatic compaction
  a send's turn was chained onto) and `continues_run_id` (that turn). Only
  `ncode -p` reads them: the full-screen view draws the same scene (transcript,
  runs, panel, status), and the keyboard's "live turn" and the composer's Enter
  are the same, with or without them.
  """
  use ExUnit.Case, async: true

  import SwarmCodeCLI.Cli020EHelpers, only: [fixture: 2]

  alias SwarmCodeCLI.UI.{Composer, Keymap, Projector}
  alias SwarmCodeCLI.UI.DataSource.DTO

  @other "77777777-7777-4777-8777-777777777777"

  # Every run summary the state holds, with the two facts set.
  defp with_chain_facts(state) do
    facts = &%DTO.RunSummary{&1 | chained: true, continues_run_id: @other}
    runs = Map.new(state.read_model.runs, fn {id, run} -> {id, facts.(run)} end)

    snapshots =
      Map.new(state.read_model.snapshots, fn
        {kind, %{runs: [_ | _] = list} = snapshot} ->
          {kind, %{snapshot | runs: Enum.map(list, facts)}}

        other ->
          other
      end)

    %{state | read_model: %{state.read_model | runs: runs, snapshots: snapshots}}
  end

  for kind <- [:chat, :swarm, :consensus, :research], columns <- [100, 160] do
    test "the #{kind} scene at #{columns} columns is drawn the same" do
      state = fixture(unquote(kind), {unquote(columns), 40})
      assert map_size(state.read_model.runs) > 0
      chained = with_chain_facts(state)
      refute chained == state

      assert Projector.project(chained) == Projector.project(state)
      assert run_id(Keymap.live_turn(chained)) == run_id(Keymap.live_turn(state))
      assert Composer.enter_action(chained) == Composer.enter_action(state)
    end
  end

  defp run_id(nil), do: nil
  defp run_id(%DTO.RunSummary{id: id}), do: id
end
