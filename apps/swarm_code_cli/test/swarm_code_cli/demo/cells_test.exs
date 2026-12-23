defmodule SwarmCodeCLI.Demo.CellsTest do
  use ExUnit.Case, async: false

  # pass72 P: the side-panel scenes add 58 files, each rendered and parsed;
  # an export takes longer than the default minute on a loaded machine.
  @moduletag timeout: 240_000

  alias SwarmCodeCLI.Demo.Cells

  @repo Path.expand("../../../../..", __DIR__)
  @child Path.join(@repo, "apps/swarm_code_cli")

  test "fixed preview export creates a fresh passive gallery with every supported fixture" do
    started = Application.started_applications() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    assert ExUnit.CaptureIO.capture_io(fn -> send(self(), {:export, Cells.run()}) end) == ""
    assert_receive {:export, {:ok, %{directory: directory, files: files}}}
    assert Application.started_applications() |> Enum.map(&elem(&1, 0)) |> Enum.sort() == started
    on_exit(fn -> File.rm_rf!(directory) end)

    assert Path.dirname(directory) == Path.join(@repo, "_build/cell-previews")
    assert files == Enum.sort(files)
    assert length(files) == Cells.file_count()
    # pass71 V6: six rich conversation previews and three light ones.
    # pass72: 10 panel scenes x 4 sizes, their ASCII twins at 160x45, compact + hint.
    # pass75: 12 panel scenes (the two owner19 scenes).
    # cli020 E15: the eight 0.2.0 feature scenes at 120x36.
    # orbit U12: Home's five scenes (120x36 x3, 80x24, 160x44).
    # The /sessions page's four.
    assert length(files) == 23 + 8 * 4 + 2 + 6 + 3 + 12 * 4 + 12 + 8 + 8 + 5 + 4
    assert "cli020-shell-item-120x36-truecolor-rich.svg" in files
    assert "home-main-120x36-truecolor-rich.svg" in files
    assert "home-compact-80x24-truecolor-rich.svg" in files
    assert "home-wide-160x44-truecolor-rich.svg" in files
    assert "index.html" in files
    assert Enum.sort(File.ls!(directory)) == files

    for kind <- [:chat, :swarm, :consensus, :research],
        {columns, rows} <- [{80, 24}, {120, 40}, {160, 50}] do
      filename = "#{kind}-#{columns}x#{rows}-truecolor.svg"
      assert filename in files
      assert_svg(Path.join(directory, filename), columns, rows)
    end

    for kind <- [:question, :confirmation], {columns, rows} <- [{80, 24}, {50, 16}] do
      filename = "#{kind}-#{columns}x#{rows}-monochrome-ascii.svg"
      assert filename in files
      svg = assert_svg(Path.join(directory, filename), columns, rows)
      assert svg =~ "data-focus=\"dialog\""
    end

    svg = assert_svg(Path.join(directory, "too-small-49x13-monochrome-ascii.svg"), 49, 13)
    refute svg =~ "data-action="

    # pass72: the side panel at both tiers: the rich one draws the D2 tree and
    # in-chat bar, the measured one their one-cell twins under both policies.
    rich = assert_svg(Path.join(directory, "swarm-170x42-truecolor-rich.svg"), 170, 42)
    measured = assert_svg(Path.join(directory, "swarm-170x42-truecolor.svg"), 170, 42)
    assert rich =~ ">├<" and rich =~ ">▌<"
    refute measured =~ ">├<" or measured =~ ">▌<"
    assert measured =~ ">⊢<" and measured =~ ">▐<"

    # pass72: every panel scene at the four golden sizes, and compact and hint.
    for scene <- SwarmCodeCLI.Demo.Panel.scenes(),
        {columns, rows} <- [{160, 45}, {120, 36}, {90, 30}, {80, 24}] do
      name = String.replace(Atom.to_string(scene), "_", "-")

      assert_svg(
        Path.join(directory, "#{name}-full-#{columns}x#{rows}-truecolor-rich.svg"),
        columns,
        rows
      )
    end

    for scene <- SwarmCodeCLI.Demo.Panel.scenes() do
      name = String.replace(Atom.to_string(scene), "_", "-")
      assert "#{name}-full-160x45-monochrome-ascii.svg" in files
    end

    assert "panel-heavy-compact-hint-160x45-truecolor-rich.svg" in files

    for name <-
          ~w(consensus-170x42-truecolor-rich.svg approval-170x42-truecolor-rich.svg swarm-150x30-truecolor-rich.svg) do
      assert name in files
    end

    # pass71 V6: the light previews sit on the Carbon light page.
    light = assert_svg(Path.join(directory, "light-trouble-160x45-truecolor-rich.svg"), 160, 45)
    assert light =~ ~s(fill="#f4f3f1")
    assert "conversation-first-reply-160x45-truecolor-rich.svg" in files

    # One <text> per cell, so look for the waiting card's amber "!" rather than a phrase.
    approval = File.read!(Path.join(directory, "approval-170x42-truecolor-rich.svg"))
    assert approval =~ ~r/fill="#f5b400"[^>]*>!<\/text>/

    # pass70 D8: every conversation scene at the four golden sizes.
    for scene <- SwarmCodeCLI.Demo.Conversation.scenes(),
        {columns, rows} <- [{160, 45}, {120, 36}, {90, 30}, {80, 24}] do
      name = "conversation-#{String.replace(Atom.to_string(scene), "_", "-")}"
      filename = "#{name}-#{columns}x#{rows}-truecolor.svg"
      assert filename in files
      assert_svg(Path.join(directory, filename), columns, rows)
    end

    for name <-
          ~w(conversation-palette-120x36-truecolor.svg conversation-model-picker-120x36-truecolor.svg) do
      assert name in files
    end

    html = File.read!(Path.join(directory, "index.html"))
    assert html =~ "FAKE DEMO"
    assert html =~ "Synthetic cell previews"
    refute html =~ ~r/<script|<iframe|https?:|javascript:|onload=/i

    sources =
      Regex.scan(~r/<img[^>]*src="([^"]+)"/, html, capture: :all_but_first) |> List.flatten()

    assert Enum.sort(sources) == files -- ["index.html"]

    assert {:ok, %{directory: second}} = Cells.run()
    on_exit(fn -> File.rm_rf!(second) end)
    refute second == directory
  end

  test "ancestor checks reject symlinks and non-directories without writing to them" do
    temp = Path.join(@repo, "_build/cell-safety-test-#{System.unique_integer([:positive])}")
    File.mkdir!(temp)
    on_exit(fn -> File.rm_rf!(temp) end)
    target = Path.join(temp, "target")
    File.mkdir!(target)
    link = Path.join(temp, "link")
    File.ln_s!(target, link)
    regular = Path.join(temp, "regular")
    File.write!(regular, "untouched")

    assert :ok = Cells.Directory.check_ancestors(Path.join(target, "missing/child"))

    assert {:error, :unsafe_output_path} =
             Cells.Directory.check_ancestors(Path.join(link, "child"))

    assert {:error, :unsafe_output_path} = Cells.Directory.check_ancestors(link)

    assert {:error, :unsafe_output_path} =
             Cells.Directory.check_ancestors(Path.join(regular, "child"))

    assert File.ls!(target) == []
    assert File.read!(regular) == "untouched"
  end

  test "real child-project command exports files and rejects arguments and umbrella invocation" do
    {output, 0} = System.cmd("mix", ["swarm_code.demo.cells"], cd: @child, stderr_to_stdout: true)
    count = Cells.file_count()
    [_, directory] = Regex.run(~r/Cell previews: (.+) \(#{count} files\)/, output)
    on_exit(fn -> File.rm_rf!(directory) end)
    assert length(File.ls!(directory)) == count
    assert_svg(Path.join(directory, "chat-80x24-truecolor.svg"), 80, 24)

    {unknown, status} =
      System.cmd("mix", ["swarm_code.demo.cells", "--output", "/tmp/ignored"],
        cd: @child,
        stderr_to_stdout: true
      )

    assert status != 0
    assert unknown =~ "does not accept arguments"

    {umbrella, status} =
      System.cmd("mix", ["swarm_code.demo.cells"], cd: @repo, stderr_to_stdout: true)

    assert status != 0
    assert umbrella =~ "Run this task from apps/swarm_code_cli"
  end

  defp assert_svg(path, columns, rows) do
    svg = File.read!(path)
    assert svg =~ "<svg"
    assert svg =~ "viewBox=\"0 0 #{columns * 10} #{rows * 20}\""
    assert svg =~ "</svg>"
    refute svg =~ ~r/<script|<image|<foreignObject|javascript:|onload=/i

    assert {"", 0} =
             System.cmd(
               "python3",
               [
                 "-c",
                 "import sys, xml.etree.ElementTree as ET; assert ET.parse(sys.argv[1]).getroot().tag == '{http://www.w3.org/2000/svg}svg'",
                 path
               ],
               stderr_to_stdout: true
             )

    svg
  end
end
