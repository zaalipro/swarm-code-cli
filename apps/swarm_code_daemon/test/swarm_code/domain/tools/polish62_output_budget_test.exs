defmodule SwarmCode.Domain.Tools.Polish62OutputBudgetTest do
  @moduledoc """
  spec 67 T7 (G31): how much of a long command's output comes back, and how a
  model asks for more of it. The 20 000-character cap turned `mix test` with
  40 failures into failure #1 and failure #40.

  Tests call RunCommand.run/3 directly to test the run_command truncation layer
  without the Tools.run/4 pipeline's cut/1 (@max_output 100_000) interfering.
  """
  use ExUnit.Case, async: true

  alias SwarmCode.Domain.Fixtures
  alias SwarmCode.Domain.Tools.RunCommand

  setup do
    dir = Fixtures.tmp_dir()
    {:ok, ctx: %{project_root: dir}, p: fn _, _ -> :ok end}
  end

  # 600 000 bytes: past the 512 000-byte buffer whatever the budget is.
  # spec 70 C2: raised from 80 000 → 512 000 (buffer) and 40 000 → 160 000 (default).
  @long "for i in $(seq 1 12000); do printf '%s\\n' " <>
          "'0123456789012345678901234567890123456789012345678'; done"

  test "the default budget is 160 000 characters, head and tail", %{ctx: ctx, p: p} do
    command = "printf 'HEADMARK\\n'; " <> @long <> "; printf 'TAILMARK\\n'"

    assert {:ok, "exit code 0\n" <> out} =
             RunCommand.run(%{"command" => command}, ctx, p)

    assert out =~ "HEADMARK"
    assert out =~ "TAILMARK"
    assert String.length(out) <= 161_000
    assert String.length(out) > 120_000, "the budget used to be 40 000 and is now 160 000"
  end

  test "max_output_chars narrows and widens the budget", %{ctx: ctx, p: p} do
    small =
      RunCommand.run(%{"command" => @long, "max_output_chars" => 2_000}, ctx, p)

    assert {:ok, "exit code 0\n" <> out} = small
    assert String.length(out) <= 2_300

    big = RunCommand.run(%{"command" => @long, "max_output_chars" => 80_000}, ctx, p)

    assert {:ok, "exit code 0\n" <> out} = big
    assert String.length(out) > 60_000
    assert String.length(out) <= 81_000
  end

  # Counting every line was slower than a command that never stops printing: what it had printed
  # waited in the memory of the app (1 GB after 1.6 s), and a stop waited behind it.
  test "the lines left out are counted up to 16 MB, and said to be at least so many past it", %{
    ctx: ctx,
    p: p
  } do
    note = ~r/…\[(\d+) bytes omitted from the middle \((at least )?(\d+) lines\)\]/

    left_out = fn bytes ->
      command = "yes 0123456 | head -c #{bytes}"

      assert {:ok, "exit code 0\n" <> out} =
               RunCommand.run(%{"command" => command, "max_output_chars" => 8_000}, ctx, p)

      assert [_, omitted, at_least, lines] = Regex.run(note, out)
      # What is kept is cut at the ends of lines, of 8 bytes each.
      omitted = String.to_integer(omitted)
      assert omitted in (bytes - 8_000)..(bytes - 7_900)
      {at_least, String.to_integer(lines), div(omitted, 8)}
    end

    assert {"", lines, all} = left_out.(8_000_000)
    assert_in_delta lines, all, 1

    assert {"at least ", lines, all} = left_out.(40_000_000)
    assert lines > 2_000_000 and lines < all
  end

  test "the budget is clamped at both ends", %{ctx: ctx, p: p} do
    assert {:ok, "exit code 0\n" <> tiny} =
             RunCommand.run(%{"command" => @long, "max_output_chars" => 1}, ctx, p)

    assert String.length(tiny) > 1_900, "under 2 000 is clamped up"

    assert {:ok, "exit code 0\n" <> huge} =
             RunCommand.run(
               %{"command" => @long, "max_output_chars" => 10_000_000},
               ctx,
               p
             )

    assert String.length(huge) <= 601_000, "over 512 000 is clamped down to the buffer"
  end

  test "the marker says how many bytes and how many lines went", %{ctx: ctx, p: p} do
    assert {:ok, "exit code 0\n" <> out} =
             RunCommand.run(%{"command" => @long}, ctx, p)

    assert [bytes, lines] =
             Regex.run(~r/…\[(\d+) bytes omitted from the middle \((\d+) lines\)\]/, out,
               capture: :all_but_first
             )

    # 12 000 lines of 50 bytes, 160 000 of them kept.
    assert_in_delta String.to_integer(bytes), 600_000 - 160_000, 2_000
    assert_in_delta String.to_integer(lines), 12_000 - 3_200, 200
  end

  # The end is where a test run and a compiler say what failed. 200 000 bytes
  # fit the collector's head buffer alone, 260 000 only just spill into its
  # tail: either way nothing was dropped yet, so the budget is split evenly.
  for size <- [200_000, 260_000] do
    test "#{size} bytes come back as an even head and tail", %{ctx: ctx, p: p} do
      text = numbered(unquote(size))
      File.write!(Path.join(ctx.project_root, "log.txt"), text)

      assert {:ok, "exit code 0\n" <> out} =
               RunCommand.run(%{"command" => "cat log.txt"}, ctx, p)

      assert out == ends(text, 80_000, 80_000)

      # A tool call has a second cut around it; the end survives that one too.
      assert {:ok, cut} =
               SwarmCode.Domain.Tools.run("run_command", %{"command" => "cat log.txt"}, ctx, p)

      assert String.ends_with?(cut, "THE LAST LINE\n")
    end
  end

  test "an odd budget gives its spare byte to the head", %{ctx: ctx, p: p} do
    text = numbered(20_000)
    File.write!(Path.join(ctx.project_root, "log.txt"), text)

    assert {:ok, "exit code 0\n" <> out} =
             RunCommand.run(%{"command" => "cat log.txt", "max_output_chars" => 2_001}, ctx, p)

    assert out == ends(text, 1_001, 1_000)
  end

  # `size` bytes of numbered lines and a last one that says so.
  defp numbered(size) do
    last = "THE LAST LINE\n"
    lines = Enum.map_join(1..div(size, 10), &(String.pad_leading("#{&1}", 9, "0") <> "\n"))
    binary_part(lines, 0, size - byte_size(last)) <> last
  end

  defp ends(text, head, tail) do
    dropped = binary_part(text, head, byte_size(text) - head - tail)
    lines = length(:binary.matches(dropped, "\n"))

    binary_part(text, 0, head) <>
      "\n…[#{byte_size(dropped)} bytes omitted from the middle (#{lines} lines)]\n" <>
      binary_part(text, byte_size(text) - tail, tail)
  end

  test "short output is untouched and carries no marker", %{ctx: ctx, p: p} do
    assert {:ok, "exit code 0\nhi\n"} =
             RunCommand.run(%{"command" => "echo hi"}, ctx, p)

    assert {:ok, "exit code 0\nhi\n"} =
             RunCommand.run(
               %{"command" => "echo hi", "max_output_chars" => 2_000},
               ctx,
               p
             )
  end
end
