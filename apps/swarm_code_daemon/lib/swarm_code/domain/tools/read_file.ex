defmodule SwarmCode.Domain.Tools.ReadFile do
  @moduledoc "Read a text file from the project."
  @behaviour SwarmCode.Domain.Tools.Tool

  alias SwarmCode.Domain.Tools.{Path, Pdf}

  @chunk 65_536
  @sniff 8_192
  @max_size 5_000_000
  # A PDF is mostly fonts and pictures, and only its text is read into memory.
  @max_pdf_size 50_000_000
  # Hard cap on what goes back to the model, whatever the line count is.
  @max_chars 40_000

  @impl true
  def name, do: "read_file"

  @impl true
  # Spec 54 §5 (54c H9): the 40 000-character cap applies whatever `limit` says,
  # and the old text never mentioned it.
  def description,
    do:
      "Read a text file from the project and return its plain content, without line numbers. " <>
        "Files over 5 MB are refused and a directory is an error — use list_dir for those. An " <>
        "image (PNG, JPEG, GIF, WebP, up to 5 MB) comes back as an image you can look at, and a " <>
        "PDF (up to 50 MB) as its text, with a line like \"--- page 2 ---\" before each page; any " <>
        "other binary file is refused rather than returned as bytes. The " <>
        "result is capped at 40 000 characters whatever the line count is, so page through a " <>
        "long file with offset and limit rather than re-reading it whole."

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Path relative to the project root"},
        "offset" => %{"type" => "integer", "description" => "1-based first line (default 1)"},
        "limit" => %{"type" => "integer", "description" => "Max lines (default 2000, max 5000)"}
      },
      "required" => ["path"]
    }
  end

  @impl true
  def permission(_args), do: :read

  @impl true
  def title(args), do: "read " <> SwarmCode.Domain.Tools.arg_text(args["path"] || "")

  @impl true
  def run(args, ctx, progress), do: run(args, ctx, progress, [])

  @doc false
  # `opts` is a test seam: `read:` stands in for `:file.read/2`, `pdf:` goes to `Pdf.text/4`.
  def run(args, ctx, progress, opts) do
    with {:ok, abs} <- Path.resolve_read(ctx, args["path"]) do
      rel = Path.relative(ctx.project_root, abs)

      case File.stat(abs) do
        {:error, :enoent} ->
          {:error, "file not found: " <> rel}

        {:error, reason} ->
          {:error, "cannot read #{rel}: #{reason}"}

        {:ok, %{type: :directory}} ->
          {:error, "#{rel} is a directory"}

        {:ok, %{type: type}} when type != :regular ->
          {:error, "#{rel} is not a regular file (#{type})"}

        {:ok, %{size: size}} when size > @max_pdf_size ->
          too_large(rel, size)

        {:ok, %{size: size}} ->
          open_and_read(abs, rel, size, args, progress, opts)
      end
    end
  end

  defp too_large(rel, size), do: {:error, "file too large: #{rel} (#{size} bytes)"}

  # spec 67 B8: a PNG used to come back as its raw bytes, which are not valid
  # UTF-8, and the next provider request died on `Jason.EncodeError` — the turn
  # ended with a crash instead of "that is a binary file". `Grep.binary?/1` has
  # sniffed for a NUL byte since spec 13; nothing called it from here.
  # pass 77 D3-1: the same head also tells an image (magic bytes) from other binaries, and a PDF,
  # which may look like text for longer than the head is.
  defp open_and_read(abs, rel, size, args, progress, opts) do
    read = opts[:read] || (&:file.read/2)

    case :file.open(abs, [:read, :binary, :raw]) do
      {:error, reason} ->
        {:error, "cannot read #{rel}: #{reason}"}

      {:ok, fd} ->
        head_result =
          try do
            case read.(fd, @sniff) do
              {:ok, data} ->
                kind_of(data, size)

              :eof ->
                {:text, <<>>}

              {:error, reason} ->
                {:error, reason}
            end
          catch
            kind, reason ->
              :file.close(fd)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        case head_result do
          :pdf ->
            try do
              read_pdf(fd, size, rel, args, progress, opts[:pdf] || [])
            after
              :file.close(fd)
            end

          :too_large ->
            :file.close(fd)
            too_large(rel, size)

          {:image, mime} ->
            :file.close(fd)
            read_image(abs, rel, size, mime)

          :binary ->
            :file.close(fd)

            {:error,
             "#{rel} is a binary file (#{size} bytes) — use run_command with a decoder " <>
               "(file, strings, xxd, base64) rather than reading it"}

          {:error, reason} ->
            :file.close(fd)
            {:error, "cannot read #{rel}: #{reason}"}

          {:text, head} ->
            try do
              next = fn -> read.(fd, @chunk) end
              stream_content(head, next, rel, "", size, args, progress)
            after
              :file.close(fd)
            end
        end
    end
  end

  defp kind_of(head, size) do
    image = SwarmCode.Domain.Attachments.sniff(head)

    cond do
      Pdf.pdf?(head) -> :pdf
      size > @max_size -> :too_large
      match?({:ok, _mime}, image) -> {:image, elem(image, 1)}
      SwarmCode.Domain.Tools.Grep.binary?(head) -> :binary
      true -> {:text, head}
    end
  end

  # The pages' text is paged like the text of any file.
  defp read_pdf(fd, size, rel, args, progress, opts) do
    progress.(10, "reading the PDF")

    with {:ok, text, about} <- Pdf.text(fd, size, rel, opts) do
      about = "PDF, #{about}, "
      stream_content(text, fn -> :eof end, rel, about, byte_size(text), args, progress)
    end
  end

  # pass 77 D3-1 (D-FEAT-10): an image is attached to the result through the same
  # process-dictionary hand-off an MCP image uses (`Engine.Operation.run_tool/4`
  # collects it). The base64 lives only on the agent's in-memory history.
  defp read_image(abs, rel, size, mime) do
    # RD-10: the stat above is only a first look. The bytes are read from one
    # handle with a hard `max_bytes + 1` limit, so a file that grew (or was
    # replaced) after the stat is refused before anything is base64-encoded.
    # The mime type and size are taken from the bytes actually read.
    with {:ok, raw} <- read_bounded(abs, SwarmCode.Domain.Attachments.max_bytes()),
         {:ok, mime} <- SwarmCode.Domain.Attachments.sniff(raw),
         data = Base.encode64(raw),
         true <- readable_image?(mime, raw, data) do
      SwarmCode.Domain.MCP.put_images([
        %{mime: mime, data: data, tokens: SwarmCode.Domain.Attachments.image_tokens(raw, mime)}
      ])

      {:ok,
       "#{rel} is an image (#{mime}, #{byte_size(raw)} bytes); it is attached to this result so you can look at it."}
    else
      _ ->
        {:error,
         "#{rel} is an image the model cannot take (#{mime}, #{size} bytes; too large, too many pixels or a damaged file)"}
    end
  end

  @doc false
  # At most `max` bytes of `abs` (one extra byte is read to tell "exactly max"
  # from "more"); `{:error, :too_large}` when there is more, and never more than
  # `max + 1` bytes in memory.
  @spec read_bounded(String.t(), non_neg_integer()) :: {:ok, binary()} | {:error, term()}
  def read_bounded(abs, max) do
    opened =
      File.open(abs, [:read, :binary], fn fd ->
        case IO.binread(fd, max + 1) do
          data when is_binary(data) and byte_size(data) <= max -> {:ok, data}
          data when is_binary(data) -> {:error, :too_large}
          :eof -> {:error, :empty}
          {:error, reason} -> {:error, reason}
        end
      end)

    case opened do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  # A truncated or corrupt PNG/GIF/JPEG (header unreadable) would be a 400 on every
  # later request, so only WebP — whose size is not parsed — passes without one.
  defp readable_image?(mime, raw, data) do
    SwarmCode.Domain.Attachments.provider_image?(mime, data) and
      (mime == "image/webp" or SwarmCode.Domain.Attachments.dimensions(raw, mime) != nil)
  end

  # `next` gives what follows `head`, as `:file.read/2` does. `about` is what the first line says
  # besides the number of lines.
  defp stream_content(head, next, rel, about, size, args, progress) do
    offset = max(args["offset"] || 1, 1)
    limit = (args["limit"] || 2000) |> max(1) |> min(5000)
    last_wanted = offset + limit - 1

    state = %{
      offset: offset,
      last_wanted: last_wanted,
      read: 0,
      line_num: 1,
      nl_count: 0,
      last_byte: nil,
      collecting?: true,
      carry: [],
      carry_bytes: 0,
      taken: [],
      taken_count: 0,
      taken_chars: 0,
      cut_first: nil
    }

    result =
      if byte_size(head) == 0 do
        {:ok, state}
      else
        head |> feed_chunk(state, size, progress) |> then(&stream_loop(next, &1, size, progress))
      end

    case result do
      {:error, :too_large} ->
        {:error, "file too large: #{rel} (exceeds #{@max_size} bytes)"}

      # What was read so far is not the file: neither its text nor its line count is given.
      {:error, {:read, reason}} ->
        {:error, "cannot read #{rel}: #{reason}"}

      {:ok, state} ->
        state = finalize_stream(state)
        total = total_lines(state)
        progress.(100, "#{total} lines")
        {:ok, "#{rel} (#{about}#{total} lines)\n" <> format_window(state, total)}
    end
  end

  defp stream_loop(next, state, size, progress) do
    case next.() do
      :eof ->
        {:ok, state}

      {:error, reason} ->
        {:error, {:read, reason}}

      {:ok, chunk} when state.read + byte_size(chunk) > @max_size ->
        {:error, :too_large}

      {:ok, chunk} ->
        stream_loop(next, feed_chunk(chunk, state, size, progress), size, progress)
    end
  end

  defp feed_chunk(chunk, state, size, progress) do
    read = state.read + byte_size(chunk)
    pct = min(99, div(read * 100, max(size, 1)))
    progress.(pct, "#{pct}%")
    last_byte = if byte_size(chunk) > 0, do: :binary.last(chunk), else: state.last_byte
    process_chunk(chunk, %{state | read: read, last_byte: last_byte})
  end

  # When we are not collecting (either done with `[offset, offset + limit)` or
  # hit `@max_chars`), scan only newlines with `:binary.matches/2`.
  defp process_chunk(chunk, %{collecting?: false} = state) do
    nls = count_newlines(chunk)
    %{state | nl_count: state.nl_count + nls, line_num: state.line_num + nls}
  end

  # Fast-skip chunks that fall entirely before `offset`.
  defp process_chunk(chunk, %{line_num: line_num, offset: offset} = state)
       when line_num < offset do
    matches = :binary.matches(chunk, "\n")
    need = offset - line_num

    if length(matches) < need do
      nls = length(matches)
      %{state | nl_count: state.nl_count + nls, line_num: line_num + nls}
    else
      {pos, 1} = Enum.at(matches, need - 1)
      start = pos + 1
      rest = binary_part(chunk, start, byte_size(chunk) - start)

      state = %{state | nl_count: state.nl_count + need, line_num: offset}
      process_collecting(rest, state)
    end
  end

  defp process_chunk(chunk, state), do: process_collecting(chunk, state)

  defp process_collecting(<<>>, state), do: state

  defp process_collecting(_bin, %{collecting?: false} = state), do: state

  defp process_collecting(bin, state) do
    case :binary.match(bin, "\n") do
      :nomatch ->
        append_carry(bin, state)

      {pos, 1} ->
        piece = binary_part(bin, 0, pos)
        rest = binary_part(bin, pos + 1, byte_size(bin) - pos - 1)
        state = append_carry(piece, state)
        state = finish_line(state)
        state = %{state | nl_count: state.nl_count + 1, line_num: state.line_num + 1}

        if state.collecting? do
          process_collecting(rest, state)
        else
          nls = count_newlines(rest)
          %{state | nl_count: state.nl_count + nls, line_num: state.line_num + nls}
        end
    end
  end

  defp append_carry(<<>>, state), do: state

  defp append_carry(piece, state) do
    %{state | carry: [piece | state.carry], carry_bytes: state.carry_bytes + byte_size(piece)}
  end

  defp finish_line(state) do
    line = state.carry |> Enum.reverse() |> IO.iodata_to_binary()
    state = %{state | carry: [], carry_bytes: 0}
    chars = String.length(line)
    sep = if state.taken_count == 0, do: 0, else: 1
    new_chars = state.taken_chars + chars + sep

    cond do
      new_chars <= @max_chars ->
        collecting? = state.line_num < state.last_wanted

        %{
          state
          | taken: [line | state.taken],
            taken_count: state.taken_count + 1,
            taken_chars: new_chars,
            collecting?: collecting?
        }

      state.taken_count == 0 ->
        # One line longer than the whole cap: keep its head and its full length.
        %{state | cut_first: {String.slice(line, 0, @max_chars), chars}, collecting?: false}

      true ->
        %{state | collecting?: false}
    end
  end

  defp finalize_stream(%{collecting?: true, line_num: line_num, offset: offset} = state)
       when line_num >= offset and (state.last_byte == nil or state.last_byte != ?\n) do
    finish_line(state)
  end

  defp finalize_stream(state), do: %{state | carry: [], carry_bytes: 0}

  defp total_lines(%{read: 0}), do: 1
  defp total_lines(%{nl_count: n, last_byte: ?\n}), do: n
  defp total_lines(%{nl_count: n}), do: n + 1

  defp count_newlines(chunk), do: length(:binary.matches(chunk, "\n"))

  # spec 74 BUGS-44: the resume offset is built from the lines actually returned
  # after applying `@max_chars`.
  defp format_window(%{cut_first: {head, chars}, offset: offset}, total) do
    head <>
      suffix(
        offset,
        offset,
        total,
        " (line #{offset} cut at #{@max_chars} of #{chars} characters)"
      )
  end

  defp format_window(%{taken: []}, _total), do: ""

  defp format_window(%{taken: taken, taken_count: count, offset: offset}, total) do
    last = offset + count - 1
    (taken |> Enum.reverse() |> Enum.join("\n")) <> suffix(offset, last, total, "")
  end

  defp suffix(_first, last, total, "") when last >= total, do: ""

  defp suffix(first, last, total, note) when last >= total,
    do: "\n…[showing lines #{first}-#{last} of #{total}#{note}]"

  defp suffix(first, last, total, note),
    do:
      "\n…[showing lines #{first}-#{last} of #{total}#{note}; call again with offset=#{last + 1}]"
end
