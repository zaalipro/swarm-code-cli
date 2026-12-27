defmodule SwarmCode.Domain.Tools.PdfTest do
  use ExUnit.Case, async: true

  alias SwarmCode.Domain.Fixtures
  alias SwarmCode.Domain.Tools
  alias SwarmCode.Domain.Tools.{Pdf, ReadFile}

  # Every reader this system has: PDFKit on a Mac, `pdftotext` where it is installed.
  @readers [Pdf.reader(), System.find_executable("pdftotext") |> then(&(&1 && {:pdftotext, &1}))]
           |> Enum.reject(&(&1 in [nil, :none]))
           |> Enum.uniq()

  @no_reader if @readers == [],
               do: "no program that reads PDFs (macOS, or pdftotext) here",
               else: false

  setup do
    dir = Fixtures.tmp_dir()
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir, ctx: %{project_root: dir}, p: fn _, _ -> :ok end}
  end

  # A small PDF with one page for every list of lines. `trailer` goes into the trailer.
  defp pdf(pages, trailer \\ "") do
    kids = Enum.map_join(0..(length(pages) - 1), " ", &"#{4 + 2 * &1} 0 R")

    page_objects =
      pages
      |> Enum.with_index()
      |> Enum.flat_map(fn {lines, i} ->
        shown = Enum.map_join(lines, " ", &"(#{&1}) '")
        content = if lines == [], do: "", else: "BT /F 12 Tf 20 150 Td 14 TL #{shown} ET"

        [
          "<</Type/Page/Parent 2 0 R/MediaBox[0 0 300 200]/Resources<</Font<</F 3 0 R>>>>" <>
            "/Contents #{5 + 2 * i} 0 R>>",
          "<</Length #{byte_size(content)}>>stream\n#{content}\nendstream"
        ]
      end)

    objects =
      [
        "<</Type/Catalog/Pages 2 0 R>>",
        "<</Type/Pages/Kids[#{kids}]/Count #{length(pages)}>>",
        "<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>"
      ] ++ page_objects

    {body, offsets} =
      objects
      |> Enum.with_index(1)
      |> Enum.reduce({"%PDF-1.4\n", []}, fn {object, n}, {body, offsets} ->
        {body <> "#{n} 0 obj\n#{object}\nendobj\n", [byte_size(body) | offsets]}
      end)

    entries =
      offsets
      |> Enum.reverse()
      |> Enum.map_join(&(String.pad_leading("#{&1}", 10, "0") <> " 00000 n \n"))

    size = length(objects) + 1

    body <>
      "xref\n0 #{size}\n0000000000 65535 f \n#{entries}" <>
      "trailer\n<</Size #{size}/Root 1 0 R#{trailer}>>\nstartxref\n#{byte_size(body)}\n%%EOF\n"
  end

  defp read(ctx, args, reader),
    do: ReadFile.run(args, ctx, fn _, _ -> :ok end, pdf: [reader: reader])

  describe "a PDF in the project" do
    @describetag skip: @no_reader

    test "comes back as its text, with a line before each page", %{dir: dir, ctx: ctx, p: p} do
      File.write!(
        Path.join(dir, "spec.pdf"),
        pdf([["The first page", "has two lines"], ["caf\\351 \\223quoted\\224"]])
      )

      expected =
        "spec.pdf (PDF, 2 pages, 5 lines)\n--- page 1 ---\nThe first page\nhas two lines\n" <>
          "--- page 2 ---\ncafé “quoted”"

      for reader <- @readers do
        assert {reader, read(ctx, %{"path" => "spec.pdf"}, reader)} == {reader, {:ok, expected}}
      end

      # as the model calls it
      assert Tools.run("read_file", %{"path" => "spec.pdf"}, ctx, p) == {:ok, expected}
    end

    test "is paged with offset and limit like a text file", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "a.pdf"), pdf([["one", "two"], ["three"]]))

      for reader <- @readers do
        assert read(ctx, %{"path" => "a.pdf", "offset" => 3, "limit" => 2}, reader) ==
                 {:ok,
                  "a.pdf (PDF, 2 pages, 5 lines)\ntwo\n--- page 2 ---" <>
                    "\n…[showing lines 3-4 of 5; call again with offset=5]"}
      end
    end

    test "with many pages is read whole, page by page", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "long.pdf"), pdf(for n <- 1..2_000, do: ["This is sheet #{n}"]))

      for reader <- @readers do
        assert {:ok, out} = read(ctx, %{"path" => "long.pdf", "offset" => 3_999}, reader)

        assert out ==
                 "long.pdf (PDF, 2000 pages, 4000 lines)\n--- page 2000 ---\nThis is sheet 2000"
      end
    end

    test "is known by what is in it, not by its name", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "download"), pdf([["No suffix"]]))
      File.write!(Path.join(dir, "notes.pdf"), "only text\n")
      File.write!(Path.join(dir, "blob.pdf"), <<0, 1, 2, 3>>)
      File.write!(Path.join(dir, "about.md"), "%PDF- is how a PDF starts\n")

      for reader <- @readers do
        assert {:ok, "download (PDF, 1 page, 2 lines)\n--- page 1 ---\nNo suffix"} =
                 read(ctx, %{"path" => "download"}, reader)

        assert {:ok, "notes.pdf (1 lines)\nonly text"} =
                 read(ctx, %{"path" => "notes.pdf"}, reader)

        assert {:ok, "about.md (1 lines)\n%PDF- is" <> _} =
                 read(ctx, %{"path" => "about.md"}, reader)

        assert {:error, "blob.pdf is a binary file" <> _} =
                 read(ctx, %{"path" => "blob.pdf"}, reader)
      end
    end

    test "says so when it has no text, and marks single pages without any", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "scan.pdf"), pdf([[], []]))
      File.write!(Path.join(dir, "figure.pdf"), pdf([["one"], [], ["three"]]))

      for reader <- @readers do
        assert {:error, message} = read(ctx, %{"path" => "scan.pdf"}, reader)
        assert message =~ "scan.pdf is a PDF without text (2 pages), perhaps a scan."
        assert message =~ "images"

        assert {:ok, "figure.pdf (PDF, 3 pages, 5 lines)\n" <> text} =
                 read(ctx, %{"path" => "figure.pdf"}, reader)

        assert text == "--- page 1 ---\none\n--- page 2 (no text) ---\n--- page 3 ---\nthree"
      end
    end

    test "that is locked or damaged is refused with the reason", %{dir: dir, ctx: ctx} do
      # The owner and user entries belong to no password, so the empty one does not open it.
      entry = String.duplicate("41", 32)

      lock =
        "/ID[<00><00>]/Encrypt<</Filter/Standard/V 1/R 2/Length 40/P -4/O<#{entry}>/U<#{entry}>>>"

      File.write!(Path.join(dir, "locked.pdf"), pdf([["secret"]], lock))
      File.write!(Path.join(dir, "damaged.pdf"), "%PDF-1.4\n" <> String.duplicate("garbage", 50))

      for reader <- @readers do
        assert {:error, "locked.pdf is a PDF that cannot be opened: " <> why} =
                 read(ctx, %{"path" => "locked.pdf"}, reader)

        assert why =~ "password"

        assert {:error, "damaged.pdf is a PDF that cannot be opened: " <> why} =
                 read(ctx, %{"path" => "damaged.pdf"}, reader)

        assert why =~ "damaged"
      end
    end

    test "can have any name: it is an argument and never part of a script", %{dir: dir, ctx: ctx} do
      name = "-e it's \"$(touch pwned)\" `touch pwned`; é.pdf"
      File.write!(Path.join(dir, name), pdf([["Any name"]]))

      for reader <- @readers do
        assert {:ok, out} = read(ctx, %{"path" => name}, reader)
        assert out =~ "Any name"
      end

      assert File.ls!(dir) |> length() == 1
    end

    test "is the file that was looked at, whatever its name stands for later", %{
      dir: dir,
      ctx: ctx
    } do
      outside = Fixtures.tmp_dir()
      on_exit(fn -> File.rm_rf(outside) end)
      File.write!(Path.join(outside, "other.pdf"), pdf([["Outside"]]))
      path = Path.join(dir, "a.pdf")

      for reader <- @readers do
        File.rm(path)
        File.write!(path, pdf([["Inside"]]))

        swap = fn
          10, _detail ->
            File.rm!(path)
            File.ln_s!(Path.join(outside, "other.pdf"), path)

          _percent, _detail ->
            :ok
        end

        assert ReadFile.run(%{"path" => "a.pdf"}, ctx, swap, pdf: [reader: reader]) ==
                 {:ok, "a.pdf (PDF, 1 page, 2 lines)\n--- page 1 ---\nInside"}

        assert File.read_link(path) == {:ok, Path.join(outside, "other.pdf")}
      end
    end

    test "may be larger than a text file may be", %{dir: dir, ctx: ctx} do
      # What stands after the end of a PDF is not looked at, so this one is large and simple.
      picture = "/Picture(" <> String.duplicate("x", 6_000_000) <> ")"
      File.write!(Path.join(dir, "large.pdf"), pdf([["Large"]], picture))
      File.write!(Path.join(dir, "large.txt"), String.duplicate("x", 6_000_000))

      for reader <- @readers do
        assert {:ok, "large.pdf (PDF, 1 page, 2 lines)\n" <> _} =
                 read(ctx, %{"path" => "large.pdf"}, reader)
      end

      assert {:error, "file too large: large.txt (6000000 bytes)"} =
               read(ctx, %{"path" => "large.txt"}, hd(@readers))
    end
  end

  describe "the program that reads it" do
    # A stand-in for `pdftotext`: it gets the same arguments.
    defp stand_in(dir, body) do
      path = Path.join(dir, "reader.sh")
      File.write!(path, "#!/bin/sh\n" <> body)
      File.chmod!(path, 0o755)
      {:pdftotext, path}
    end

    setup %{dir: dir} do
      File.write!(Path.join(dir, "a.pdf"), pdf([["text"]]))
      :ok
    end

    test "is named when there is none", %{ctx: ctx} do
      assert {:error, message} = read(ctx, %{"path" => "a.pdf"}, :none)
      assert message =~ "a.pdf is a PDF"
      assert message =~ "install pdftotext"
      assert message =~ "poppler-utils"
    end

    test "is ended when it takes too long", %{dir: dir, ctx: ctx} do
      pid_file = Path.join(dir, "pid")
      reader = stand_in(dir, "echo $$ > '#{pid_file}'\nexec sleep 60\n")
      opts = [pdf: [reader: reader, timeout: 1_000]]

      assert {:error, message} =
               ReadFile.run(%{"path" => "a.pdf"}, ctx, fn _, _ -> :ok end, opts)

      assert message =~ "a.pdf is a PDF"
      assert message =~ "timed out after 1 s"

      # On a busy machine it may have been ended before it could write its number.
      with {:ok, pid} <- File.read(pid_file),
           do: assert({_out, 1} = System.cmd("ps", ["-p", String.trim(pid)]))
    end

    # The stand-in writes down which file it was given, and what may be done with that.
    @given ~S"""
    printf '%s\n' "$4" "$(ls -ld "$(dirname "$4")" | cut -c1-10)" "$$" >"$0.given"
    """

    defp given(dir) do
      case File.read(Path.join(dir, "reader.sh.given")) do
        {:ok, text} -> String.split(text, "\n", trim: true)
        {:error, :enoent} -> []
      end
    end

    defp wait_until(check, deadline \\ nil) do
      deadline = deadline || System.monotonic_time(:millisecond) + 10_000

      cond do
        check.() ->
          :ok

        System.monotonic_time(:millisecond) > deadline ->
          flunk("still not so after 10 s")

        true ->
          Process.sleep(20)
          wait_until(check, deadline)
      end
    end

    test "gets a copy that nobody else can read, and that is gone after it", %{
      dir: dir,
      ctx: ctx
    } do
      for {body, timeout, expected} <- [
            {"cat \"$4\"", 30_000, :ok},
            {"exit 99", 30_000, :error},
            {"exec sleep 60", 2_000, :error}
          ] do
        reader = stand_in(dir, @given <> body <> "\n")
        opts = [pdf: [reader: reader, timeout: timeout]]

        assert {^expected, _answer} =
                 ReadFile.run(%{"path" => "a.pdf"}, ctx, fn _, _ -> :ok end, opts)

        assert [copy, "drwx------", _pid] = given(dir)
        refute String.starts_with?(copy, dir)
        refute File.exists?(Path.dirname(copy))
      end
    end

    test "leaves no copy behind when the call is stopped", %{dir: dir, ctx: ctx} do
      reader = stand_in(dir, @given <> "exec sleep 60\n")

      {pid, ref} = spawn_monitor(fn -> read(ctx, %{"path" => "a.pdf"}, reader) end)
      on_exit(fn -> Process.exit(pid, :kill) end)
      wait_until(fn -> length(given(dir)) == 3 end)
      [copy, _mode, os_pid] = given(dir)
      assert File.exists?(copy)

      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      wait_until(fn -> not File.exists?(Path.dirname(copy)) end)
      wait_until(fn -> match?({_out, 1}, System.cmd("ps", ["-p", os_pid])) end)
    end

    test "may write 5 MB of text, and the answer says when there was more", %{dir: dir, ctx: ctx} do
      reader = stand_in(dir, "yes 'the same line again and again'\n")

      assert {:ok, out} = read(ctx, %{"path" => "a.pdf", "limit" => 2}, reader)

      assert out =~
               ~r/\Aa\.pdf \(PDF, only the first 5 MB of its text, \d+ lines\)\n--- page 1 ---\nthe same line/
    end

    test "is told apart from a PDF that cannot be opened", %{dir: dir, ctx: ctx} do
      assert {:error, message} =
               read(ctx, %{"path" => "a.pdf"}, stand_in(dir, "echo oops >&2\nexit 99\n"))

      assert message == "the text of a.pdf, a PDF, could not be read (pdftotext: exit code 99)"
    end
  end
end
