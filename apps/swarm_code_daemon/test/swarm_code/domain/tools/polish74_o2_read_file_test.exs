defmodule SwarmCode.Domain.Tools.Polish74O2ReadFileTest do
  @moduledoc """
  Spec 74 BUGS-44: read_file's resume offset was computed before the
  40 000-character cap cut the body, so up to about 1 200 lines were never
  read by a model that followed the hint.
  """
  use ExUnit.Case, async: true

  alias SwarmCode.Domain.Fixtures
  alias SwarmCode.Domain.Tools
  alias SwarmCode.Domain.Tools.ReadFile

  setup do
    dir = Fixtures.tmp_dir()
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir, ctx: %{project_root: dir}, p: fn _, _ -> :ok end}
  end

  # A 49-character line: "line NNNN " padded with dots.
  defp line(n), do: String.pad_trailing("line #{n} ", 49, ".")

  defp read(ctx, p, offset) do
    {:ok, out} = Tools.run("read_file", %{"path" => "big.txt", "offset" => offset}, ctx, p)
    out
  end

  test "the hint's offset follows the last line returned", %{dir: dir, ctx: ctx, p: p} do
    File.write!(Path.join(dir, "big.txt"), Enum.map_join(1..3_000, "\n", &line/1) <> "\n")

    out = read(ctx, p, 1)
    [_header | body] = String.split(out, "\n")
    {shown, [suffix]} = Enum.split(body, -1)

    last = length(shown)
    assert List.last(shown) == line(last)
    assert suffix == "…[showing lines 1-#{last} of 3000; call again with offset=#{last + 1}]"
    assert String.length(Enum.join(shown, "\n")) <= 40_000
    assert last < 2_000
  end

  test "chaining read_file by its suffix covers every line exactly once", %{
    dir: dir,
    ctx: ctx,
    p: p
  } do
    File.write!(Path.join(dir, "big.txt"), Enum.map_join(1..3_000, "\n", &line/1) <> "\n")

    seen = chain(ctx, p, 1, [])
    assert seen == Enum.map(1..3_000, &line/1)
  end

  defp chain(ctx, p, offset, acc) do
    out = read(ctx, p, offset)
    [_header | body] = String.split(out, "\n")

    case Regex.run(~r/call again with offset=(\d+)\]$/, out) do
      [_, next] ->
        chain(ctx, p, String.to_integer(next), acc ++ Enum.drop(body, -1))

      nil ->
        acc ++ body
    end
  end

  test "a single line over the cap is cut and the next read starts after it", %{
    dir: dir,
    ctx: ctx,
    p: p
  } do
    File.write!(Path.join(dir, "big.txt"), String.duplicate("x", 50_000) <> "\nafter\n")

    out = read(ctx, p, 1)

    assert out =~
             "…[showing lines 1-1 of 2 (line 1 cut at 40000 of 50000 characters); call again with offset=2]"

    assert read(ctx, p, 2) == "big.txt (2 lines)\nafter"
  end

  # A disk that is taken away, or a network folder that is gone, in the middle of a file.
  test "a read that fails after the first part is an error, not a shorter file", %{
    dir: dir,
    ctx: ctx
  } do
    text = Enum.map_join(1..3_000, "\n", &line/1) <> "\n"
    File.write!(Path.join(dir, "big.txt"), text)
    test = self()
    progress = fn pct, detail -> send(test, {:progress, pct, detail}) end

    read_until = fn parts, last ->
      reads = :counters.new(1, [])

      fn fd, bytes ->
        :counters.add(reads, 1, 1)
        send(test, {:fd, fd})
        if :counters.get(reads, 1) > parts, do: last, else: :file.read(fd, bytes)
      end
    end

    for parts <- [1, 2], args <- [%{}, %{"offset" => 2, "limit" => 3}] do
      args = Map.put(args, "path", "big.txt")
      failing = read_until.(parts, {:error, :eio})

      assert ReadFile.run(args, ctx, progress, read: failing) ==
               {:error, "cannot read big.txt: eio"}

      assert_received {:progress, _pct, _detail}
      refute_received {:progress, 100, _detail}
      assert_received {:fd, fd}
      assert {:error, _closed} = :file.read(fd, 1)
      flush()
    end

    # The same parts and then the end of the file: what is there, as before.
    ended = read_until.(1, :eof)

    assert {:ok, out} =
             ReadFile.run(%{"path" => "big.txt", "limit" => 1}, ctx, progress, read: ended)

    assert out =~ ~r/\Abig\.txt \(\d+ lines\)\nline 1 /
    assert_received {:progress, 100, _detail}
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end
end
