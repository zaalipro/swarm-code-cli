defmodule SwarmCodeCLI.UI.RunMode do
  @moduledoc """
  The run modes of the assistant, in the order the key goes through them:
  Build → Plan → Ultra → Consensus → Build. The mode says how the assistant
  does the next message; how much it may do unasked is Shift-Tab's. Each step
  is the slash command a user would type, so the service stays the decider.

  Workflow is where `/create-workflow` leaves a conversation; the key leads
  out of it, never into it.
  """

  @type mode :: :build | :plan | :ultra | :workflow | :consensus | nil

  @doc "The command that takes `mode` one step on, and the mode it leads to."
  @spec next(mode()) :: {command :: binary(), mode()}
  def next(:plan), do: {"/ultra on", :ultra}
  def next(:ultra), do: {"/consensus", :consensus}
  def next(mode) when mode in [:consensus, :workflow], do: {"/ultra off", :build}
  def next(_build), do: {"/plan", :plan}

  @doc "A mode's name."
  @spec name(mode()) :: binary()
  def name(:plan), do: "Plan"
  def name(:ultra), do: "Ultra"
  def name(:consensus), do: "Consensus"
  def name(:workflow), do: "Workflow"
  def name(_build), do: "Build"

  @doc "What the assistant does in a mode, in a few words."
  @spec words(mode()) :: binary()
  def words(:plan), do: "read-only tools, a plan first"
  def words(:ultra), do: "big tasks run as workflows"
  def words(:consensus), do: "a second model judges the plan first"
  def words(:workflow), do: "writes a workflow"
  def words(_build), do: "does the work itself"
end
