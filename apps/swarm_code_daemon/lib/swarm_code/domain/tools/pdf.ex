defmodule SwarmCode.Domain.Tools.Pdf do
  @moduledoc """
  The text of a PDF, taken out by a program the system has: PDFKit on macOS, through
  `osascript`, and `pdftotext` (poppler) anywhere else.
  """

  alias SwarmCode.Domain.OSProcess
  alias SwarmCode.Domain.Tools.RunCommand

  @osascript "/usr/bin/osascript"
  @timeout 30_000
  @max_bytes 5_000_000

  # Writes what `pdftotext` writes: the text of each page and a form feed. The path is its
  # argument. A locked document has pages, but no text in them.
  @script """
  ObjC.import('Quartz')
  ObjC.import('stdlib')
  function run(argv) {
    const pdf = $.PDFDocument.alloc.initWithURL($.NSURL.fileURLWithPath(argv[0]))
    if (pdf.isNil()) $.exit(4)
    if (pdf.isLocked) $.exit(3)
    const out = $.NSFileHandle.fileHandleWithStandardOutput
    for (let i = 0; i < pdf.pageCount; i++) {
      const text = (ObjC.unwrap(pdf.pageAtIndex(i).string) || '').replace(/\\f/g, ' ') + '\\f'
      out.writeData($(text).dataUsingEncodingAllowLossyConversion($.NSUTF8StringEncoding, true))
    }
  }
  """

  @type reader :: {:pdfkit | :pdftotext, String.t()} | :none

  @doc "True when a file that starts with `head` is a PDF, or was one."
  @spec pdf?(binary()) :: boolean()
  def pdf?(<<"%PDF-", version, ".", _rest::binary>>) when version in ?0..?9, do: true
  def pdf?(_head), do: false

  @doc "The program that reads PDFs on this system."
  @spec reader() :: reader()
  def reader do
    if :os.type() == {:unix, :darwin} and File.exists?(@osascript) do
      {:pdfkit, @osascript}
    else
      case System.find_executable("pdftotext") do
        nil -> :none
        path -> {:pdftotext, path}
      end
    end
  end

  @doc """
  The text of the PDF that `fd` is open on (`[:read, :binary, :raw]`), of its first `size` bytes,
  with a line before each page that names it. `about` says how much that is: the number of pages,
  or that the text was cut at 5 MB. An error is a sentence that names the file as `rel`.

  `opts`: `reader:` (what `reader/0` gives) and `timeout:` (30 s).
  """
  @spec text(:file.fd(), non_neg_integer(), String.t(), keyword()) ::
          {:ok, text :: String.t(), about :: String.t()} | {:error, String.t()}
  def text(fd, size, rel, opts \\ []) do
    timeout = opts[:timeout] || @timeout

    case opts[:reader] || reader() do
      :none ->
        {:error,
         "#{rel} is a PDF, and nothing on this system can read its text: install pdftotext " <>
           "(package poppler-utils, on Arch Linux poppler)"}

      {kind, program} ->
        copied =
          with_copy(fd, size, fn copy ->
            kind |> args(program, copy) |> run(timeout) |> answer(kind, rel, timeout)
          end)

        with {:error, {:copy, reason}} <- copied do
          {:error, "the text of #{rel}, a PDF, could not be read (copying it failed: #{reason})"}
        end
    end
  end

  # The program opens a file by its name, and by then the name in the project can stand for
  # another file, also for one outside of it. So it gets a copy of the file that was looked at,
  # in a folder of its own that only this user can enter. The folder goes when `fun` is done, and
  # when the process that waits for it is stopped.
  defp with_copy(fd, size, fun) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join(System.tmp_dir!(), "swarm_code_pdf_" <> id)
    copy = Path.join(dir, "copy.pdf")
    sweeper = sweep_after(self(), dir)

    try do
      with :ok <- File.mkdir(dir),
           :ok <- File.chmod(dir, 0o700),
           {:ok, _start} <- :file.position(fd, 0),
           {:ok, _bytes} <- :file.copy(fd, {copy, [:raw, :binary]}, size) do
        fun.(copy)
      else
        {:error, reason} -> {:error, {:copy, reason}}
      end
    after
      File.rm_rf(dir)
      send(sweeper, :swept)
    end
  end

  # A stopped process runs no `after`.
  defp sweep_after(owner, dir) do
    spawn(fn ->
      ref = Process.monitor(owner)

      receive do
        :swept -> :ok
        {:DOWN, ^ref, :process, ^owner, _reason} -> File.rm_rf(dir)
      end
    end)
  end

  defp args(:pdfkit, program, path), do: [program, "-l", "JavaScript", "-e", @script, path]
  defp args(:pdftotext, program, path), do: [program, "-q", "-enc", "UTF-8", path, "-"]

  # What the program says beside the text (PDFKit complains about many a good file) goes nowhere:
  # not into the text, and not to the terminal ncode runs in.
  @quiet ~s(exec "$@" </dev/null 2>/dev/null)

  defp run(command, timeout) do
    OSProcess.run("/bin/sh", ["-c", @quiet, "sh" | command],
      env: RunCommand.clean_env(),
      timeout: timeout,
      max_bytes: @max_bytes
    )
  end

  defp answer({:ok, _killed, out, true}, _kind, _rel, _timeout),
    do: {:ok, marked(pages(out)), "only the first 5 MB of its text"}

  defp answer({:ok, 0, out, false}, _kind, rel, _timeout) do
    pages = pages(out)
    count = if length(pages) == 1, do: "1 page", else: "#{length(pages)} pages"

    if Enum.all?(pages, &blank?/1) do
      {:error,
       "#{rel} is a PDF without text (#{count}), perhaps a scan. Its pages can be looked at as " <>
         "images: make them with run_command (pdftoppm -png, or on macOS sips -s format png " <>
         "for the first page) and read those"}
    else
      {:ok, marked(pages), count}
    end
  end

  defp answer({:ok, 3, _out, false}, :pdfkit, rel, _timeout),
    do: {:error, "#{rel} is a PDF that cannot be opened: it needs a password"}

  defp answer({:ok, 4, _out, false}, :pdfkit, rel, _timeout),
    do: {:error, "#{rel} is a PDF that cannot be opened: it may be damaged"}

  defp answer({:ok, 1, _out, false}, :pdftotext, rel, _timeout),
    do: {:error, "#{rel} is a PDF that cannot be opened: it may be damaged or need a password"}

  defp answer({:error, :timeout}, _kind, rel, timeout),
    do: {:error, "#{rel} is a PDF, and reading its text timed out after #{div(timeout, 1_000)} s"}

  defp answer(failed, kind, rel, _timeout) do
    program = if kind == :pdfkit, do: "osascript", else: "pdftotext"

    why =
      case failed do
        {:ok, code, _out, _cut?} -> "exit code #{code}"
        {:error, reason} -> inspect(reason)
      end

    {:error, "the text of #{rel}, a PDF, could not be read (#{program}: #{why})"}
  end

  # Each page ends with a form feed; a cut text ends within one.
  defp pages(out) do
    pages = out |> String.replace_invalid() |> String.split("\f")
    if List.last(pages) == "", do: Enum.drop(pages, -1), else: pages
  end

  defp marked(pages) do
    pages
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn {text, n} ->
      if blank?(text),
        do: "--- page #{n} (no text) ---",
        else: "--- page #{n} ---\n" <> String.trim_trailing(text)
    end)
  end

  defp blank?(text), do: String.trim(text) == ""
end
