defmodule SwarmCodeCLI.UI.Projector do
  @moduledoc "Pure renderer-neutral projection. Source permissions remain behind opaque action IDs."
  alias SwarmCodeCLI.UI.{ActionTarget, Layout, MainView, SafeText, Scene, State}
  alias SwarmCodeCLI.UI.Scene.Region
  alias SwarmCodeCLI.UI.Projector.{Composer, Density, Dialog, Shell, Support, Workspace}

  @spec project(State.t()) :: {Scene.t(), %{binary() => ActionTarget.t()}}
  def project(state) do
    {scene, table, _markdown_rows} = project_reporting(state)
    {scene, table}
  end

  @doc """
  cli020 E31: `project/1` plus the Markdown rows computed this frame
  (`Projector.MarkdownRows`), for the runtime to cache in
  `state.markdown_cache` (D21). The action table stays id → target only.
  """
  @spec project_reporting(State.t()) ::
          {Scene.t(), %{binary() => ActionTarget.t()}, %{tuple() => list()}}
  def project_reporting(state) do
    {scene, table, computed, _streaming} = project_reporting_with_streaming(state)
    {scene, table, computed}
  end

  @doc """
  `project_reporting/1` plus streaming-slot Markdown entries (`%{slot => {key, rows}}`)
  so the runtime keeps active streaming renders out of the 4 MiB finished LRU cache.
  """
  @spec project_reporting_with_streaming(State.t()) ::
          {Scene.t(), %{binary() => ActionTarget.t()}, %{tuple() => list()}, map()}
  def project_reporting_with_streaming(state) do
    # cli020 M2: C15's shell commands become E15's `:shell` rows.
    state = state |> SwarmCodeCLI.UI.Projector.ShellItems.merge() |> MainView.with_entries()

    {{scene, table}, computed, streaming} =
      SwarmCodeCLI.UI.Projector.MarkdownRows.collect_with_streaming(fn ->
        project_frame(state)
      end)

    {scene, table, computed, streaming}
  end

  defp project_frame(state) do
    layout = Layout.for_state(state)

    scene = %Scene{
      size: state.size,
      revision: state.revision,
      ambiguous_width: state.capabilities.ambiguous_width,
      layout_class: layout.class
    }

    if layout.class == :too_small do
      tiny(state, scene, layout)
    else
      # pass72 P8: the agent overlay covers the whole screen, so the shell
      # under it is not projected at all.
      # orbit D7: too_small, Settings, Home, Overlay, Shell (Settings covers
      # Home, so F2 from Home and a first run without a provider work).
      {regions, cursor} =
        case SwarmCodeCLI.UI.Projector.Settings.project(state, layout) do
          nil ->
            case SwarmCodeCLI.UI.Projector.Home.project(state, layout) do
              nil ->
                case SwarmCodeCLI.UI.Projector.Overlay.project(state, layout) do
                  nil -> Shell.project(state, layout)
                  covered -> covered
                end

              home ->
                home
            end

          settings ->
            settings
        end

      {scene, background} =
        Support.finalize(%{scene | regions: regions, cursor: cursor}, state.revision)

      # The actions the keys reach without a drawn control (see
      # `Workspace.keyboard_actions/2`) join the background table under their
      # own path, so their ids never collide with a drawn block's.
      {_hidden, keyboard} =
        Support.finalize(
          %{keyboard: Workspace.keyboard_actions(state, layout.class)},
          state.revision
        )

      background = Map.merge(keyboard, background)

      # An approval opened as the top layer is drawn in the composer slot, so
      # the conversation stays in view; only a layout with no composer falls
      # back to the modal card.
      overlay =
        if Map.has_key?(layout.rects, :composer) and Composer.opened_approval(state),
          do: nil,
          else: Dialog.project(state, layout.class, background)

      # While a modal owns focus its background actions are not activatable.
      if overlay do
        {overlay, table} = Support.finalize(overlay, state.revision)
        regions = Enum.map(scene.regions, &clear_actions/1)
        {%{scene | regions: regions, overlay: overlay, cursor: nil}, table}
      else
        {scene, background}
      end
    end
  end

  defp tiny(state, scene, layout) do
    dirty =
      case state.layers do
        [{:unsent_changes, _} | _] -> true
        _ -> false
      end

    lines =
      if dirty,
        do: ["UNSENT CHANGES", "Esc CANCEL", "X CONFIRM EXIT"],
        else:
          [
            "SIZE #{state.size.columns}x#{state.size.rows} NEED 50x14",
            "? HELP",
            "q DETACH"
          ] ++
            if(Map.get(state, :attached?, false),
              # pass 89a (Gate B B09): attached, there is no plain presenter
              # to rerun into.
              do: [],
              else: ["P EXIT; RERUN --plain"]
            )

    blocks =
      lines
      |> Enum.take(state.size.rows)
      |> Enum.map(fn line ->
        %Scene.Block.Text{text: Density.clip(line, state, state.size.columns)}
      end)

    region = %Region{
      id: "main",
      role: :main,
      rect: layout.rects.main,
      label: SafeText.chrome(:empty),
      blocks: blocks
    }

    {%{scene | regions: [region]}, %{}}
  end

  defp clear_actions(%{__struct__: module} = value) do
    values =
      value
      |> Map.from_struct()
      |> Enum.map(fn {key, v} ->
        {key, if(key == :action_id, do: nil, else: clear_actions(v))}
      end)

    struct(module, values)
  end

  defp clear_actions(value) when is_list(value), do: Enum.map(value, &clear_actions/1)
  defp clear_actions(value), do: value
end
