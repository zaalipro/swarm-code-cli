defmodule SwarmCode.Domain.Tools.ReadFile do
  @moduledoc "Read a text file from the project."
  @behaviour SwarmCode.Domain.Tools.Tool

  alias SwarmCode.Domain.Tools.Path

  @chunk 65_536
  @sniff 8_192
  @max_size 5_000_000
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
        "image (PNG, JPEG, GIF, WebP, up to 5 MB) comes back as an image you can look at; any " <>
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
  def run(args, ctx, progress) do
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

        {:ok, %{size: size}} when size > @max_size ->
          {:error, "file too large: #{rel} (#{size} bytes)"}

        {:ok, %{size: size}} ->
          case sniff_head(abs) do
            {:image, mime} ->
              read_image(abs, rel, size, mime)

            :binary ->
              {:error,
               "#{rel} is a binary file (#{size} bytes) — use run_command with a decoder " <>
                 "(file, strings, xxd, base64) rather than reading it"}

            :text ->
              read_content(abs, rel, size, args, progress)
          end
      end
    end
  end

  # spec 67 B8: a PNG used to come back as its raw bytes, which are not valid
  # UTF-8, and the next provider request died on `Jason.EncodeError` — the turn
  # ended with a crash instead of "that is a binary file". `Grep.binary?/1` has
  # sniffed for a NUL byte since spec 13; nothing called it from here.
  # pass 77 D3-1: the same head also tells an image (magic bytes) from other binaries.
  defp sniff_head(abs) do
    case File.open(abs, [:read, :binary]) do
      {:ok, fd} ->
        try do
          case IO.binread(fd, @sniff) do
            data when is_binary(data) ->
              case SwarmCode.Domain.Attachments.sniff(data) do
                {:ok, mime} -> {:image, mime}
                _ -> if SwarmCode.Domain.Tools.Grep.binary?(data), do: :binary, else: :text
              end

            _eof_or_error ->
              :text
          end
        after
          File.close(fd)
        end

      _error ->
        :text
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

  defp read_content(abs, rel, size, args, progress) do
    case File.open(abs, [:read, :binary]) do
      {:error, reason} ->
        {:error, "cannot read #{rel}: #{reason}"}

      {:ok, fd} ->
        result =
          try do
            read_loop(fd, size, 0, [], progress)
          after
            File.close(fd)
          end

        case result do
          {:ok, content} -> {:ok, format(content, rel, args, progress)}
          {:error, :too_large} -> {:error, "file too large: #{rel} (exceeds #{@max_size} bytes)"}
        end
    end
  end

  defp read_loop(fd, size, read, acc, progress) do
    case IO.binread(fd, @chunk) do
      :eof ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {:error, _reason} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      data ->
        read = read + byte_size(data)

        if read > @max_size do
          {:error, :too_large}
        else
          pct = min(99, div(read * 100, max(size, 1)))
          progress.(pct, "#{pct}%")
          read_loop(fd, size, read, [data | acc], progress)
        end
    end
  end

  defp format(content, rel, args, progress) do
    lines = String.split(content, "\n")

    lines =
      if String.ends_with?(content, "\n") and lines != [] do
        Enum.drop(lines, -1)
      else
        lines
      end

    total = length(lines)
    offset = max(args["offset"] || 1, 1)
    limit = args["limit"] || 2000
    limit = limit |> max(1) |> min(5000)
    slice = Enum.slice(lines, offset - 1, limit)
    progress.(100, "#{total} lines")

    "#{rel} (#{total} lines)\n" <> page(slice, offset, total)
  end

  # spec 74 BUGS-44: the resume offset was computed from the `limit` slice
  # *before* the character cap cut the body, so a 3 000-line file came back
  # ending at line 800 with "call again with offset=2001" — a model following
  # the hint never read lines 801–2000. Whole lines are taken while the body
  # stays within `@max_chars`, and the one suffix is built from the lines
  # actually returned.
  defp page([], _offset, _total), do: ""

  defp page([first | _] = slice, offset, total) do
    case take_lines(slice) do
      [] ->
        # One line longer than the whole cap: its head, and the next line.
        chars = String.length(first)

        String.slice(first, 0, @max_chars) <>
          suffix(
            offset,
            offset,
            total,
            " (line #{offset} cut at #{@max_chars} of #{chars} characters)"
          )

      taken ->
        last = offset + length(taken) - 1
        Enum.join(taken, "\n") <> suffix(offset, last, total, "")
    end
  end

  defp take_lines(slice) do
    slice
    |> Enum.reduce_while({[], 0}, fn line, {acc, chars} ->
      chars = chars + String.length(line) + if(acc == [], do: 0, else: 1)
      if chars <= @max_chars, do: {:cont, {[line | acc], chars}}, else: {:halt, {acc, chars}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp suffix(_first, last, total, "") when last >= total, do: ""

  defp suffix(first, last, total, note) when last >= total,
    do: "\n…[showing lines #{first}-#{last} of #{total}#{note}]"

  defp suffix(first, last, total, note),
    do:
      "\n…[showing lines #{first}-#{last} of #{total}#{note}; call again with offset=#{last + 1}]"
end
