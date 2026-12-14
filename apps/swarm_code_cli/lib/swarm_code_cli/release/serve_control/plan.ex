defmodule SwarmCodeCLI.Release.ServeControl.Plan do
  @moduledoc """
  pass 89a: what `ncode serve install` writes, as plain text. Nothing here
  touches the system. Both systemd and cron give `%` (and spaces and quotes)
  a meaning, so a path that holds one is refused rather than escaped.
  """
  @marker "# ncode serve"
  @path ~r{\A/[A-Za-z0-9_./+-]+\z}

  @spec marker() :: String.t()
  def marker, do: @marker

  @spec valid_path?(term()) :: boolean()
  def valid_path?(path), do: is_binary(path) and byte_size(path) <= 1_024 and path =~ @path

  @unit_header "# Written by ncode serve install; ncode replaces it."

  @spec unit_header() :: String.t()
  def unit_header, do: @unit_header

  @doc "Whether `text` is a unit `unit_text/2` wrote (its first line)."
  @spec own_unit?(term()) :: boolean()
  def own_unit?(text), do: is_binary(text) and String.starts_with?(text, @unit_header <> "\n")

  # The restart policy (pass 89a installer lane, C18, the restart-loop
  # sweep, T13-F3). Exit 3 is also a lease another ncode holds for a while,
  # so it is restarted; exit 2 (usage) never is. Every other failure is
  # bounded by the start limit instead: more than @start_limit_burst starts
  # within @start_limit_interval_s seconds stop the restarts. At RestartSec=5
  # a refusal that ends at once is tried about 10 times in about a minute; a
  # start that fails after its 30 s recovery deadline about 10 times in
  # about 6 minutes, inside the 600 s window, so both stop. The numbers are
  # the owner's to tune, and none of this is run on Linux here.
  @start_limit_interval_s 600
  @start_limit_burst 10

  @doc """
  The systemd user unit. `exec` is the absolute path of the installed ncode
  (T13-F4: systemd's `%h` is the home of the user manager, not the HOME
  install ran with, so it is never written). `stop_seconds` comes from
  `Serve.close_deadline_ms/0` (the close's own deadline) plus slack, so
  `TimeoutStopSec` covers the normal close of a serve that has started.
  While the serve opens its storage (backup, migrations) it holds its own
  close deadline, but systemd's stop timer is not held with it: a stop asked
  for then can end in SIGKILL when the opening outlasts `TimeoutStopSec`.
  129 and 143 are serve's own exit codes after SIGHUP and SIGTERM, a clean
  stop, not a failure to restart. A failure restarts after 5 s, except exit
  2 (usage); `StartLimitIntervalSec` and `StartLimitBurst` (in `[Unit]`,
  where systemd reads them) stop a failure that repeats.
  """
  @spec unit_text(String.t(), pos_integer()) :: String.t()
  def unit_text(exec, stop_seconds) do
    """
    #{@unit_header}
    [Unit]
    Description=ncode serve (keeps ncode's runs going for the clients that attach)
    StartLimitIntervalSec=#{@start_limit_interval_s}
    StartLimitBurst=#{@start_limit_burst}

    [Service]
    Type=simple
    ExecStart=#{exec} serve --foreground
    Restart=on-failure
    RestartSec=5
    RestartPreventExitStatus=2
    KillMode=mixed
    KillSignal=SIGTERM
    TimeoutStopSec=#{stop_seconds}
    SuccessExitStatus=129 143

    [Install]
    WantedBy=default.target
    """
  end

  @spec cron_line(String.t(), String.t()) :: String.t()
  def cron_line(bin, out), do: "@reboot #{bin} serve --foreground >>#{out} 2>&1 #{@marker}"

  @own_line ~r{\A@reboot (/[A-Za-z0-9_./+-]+) serve --foreground >>(/[A-Za-z0-9_./+-]+) 2>&1 # ncode serve\z}

  @doc """
  Exactly a line `cron_line/2` writes, both paths `valid_path?/1` (each at
  most 1,024 bytes); any other line is the user's.
  """
  @spec own_line?(term()) :: boolean()
  def own_line?(line) when is_binary(line) and byte_size(line) <= 2_200 do
    case Regex.run(@own_line, line, capture: :all_but_first) do
      [bin, out] -> valid_path?(bin) and valid_path?(out)
      nil -> false
    end
  end

  def own_line?(_line), do: false

  @doc """
  Our `line` and a newline first, so cron runs it with its default
  environment before any `NAME=value` line of the user's, then the user's
  crontab byte for byte without our lines (`remove_cron/1`), with a newline
  added at its end when that text is non-empty and does not end with one.
  """
  @spec merge_cron(String.t(), String.t()) :: String.t()
  def merge_cron(current, line) do
    kept = remove_cron(current)
    ending = if kept == "" or String.ends_with?(kept, "\n"), do: "", else: "\n"
    line <> "\n" <> kept <> ending
  end

  @doc "The user's crontab, byte for byte, without our lines."
  @spec remove_cron(String.t()) :: String.t()
  def remove_cron(current) do
    current
    |> String.split(~r/(?<=\n)/)
    |> Enum.reject(&own_line?(String.trim_trailing(&1, "\n")))
    |> Enum.join()
  end

  # Debian cron's crontab(5): the command field is at most 998 characters.
  @max_command_bytes 998
  # `Command.run/3`'s default `limit`: a longer table could not be read back.
  @max_table_bytes 65_536

  @doc """
  Whether `table`, the crontab `merge_cron/2` built around `line`, may be
  installed. `line` is one of ours (`own_line?/1`). Its command (everything
  after `@reboot `) is at most 998 bytes, Debian cron's limit for the command
  field. `table` is at most 65,536 bytes, `Command.run/3`'s default `limit`,
  so the next `crontab -l` can read it back. Nothing is ever cut.
  """
  @spec installable_cron?(term(), term()) :: boolean()
  def installable_cron?(line, table) do
    own_line?(line) and is_binary(table) and
      byte_size(line) - byte_size("@reboot ") <= @max_command_bytes and
      byte_size(table) <= @max_table_bytes
  end

  @no_crontab ~r/\Ano crontab for [^\s]+\n?\z/

  @doc """
  `crontab -l`'s answer. Status 0 is the table as it is. Status 1 whose whole
  output is the one line `no crontab for <user>` (cronie, Debian cron) is an
  empty crontab. Anything else is `{:error, :unreadable}`, and the crontab is
  left alone.
  """
  @spec crontab_listing(term()) :: {:ok, String.t()} | {:error, :unreadable}
  def crontab_listing({output, 0}) when is_binary(output), do: {:ok, output}

  def crontab_listing({output, 1}) when is_binary(output) do
    if output =~ @no_crontab, do: {:ok, ""}, else: {:error, :unreadable}
  end

  def crontab_listing(_result), do: {:error, :unreadable}
end
