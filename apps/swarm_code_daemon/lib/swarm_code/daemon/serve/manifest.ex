defmodule SwarmCode.Daemon.Serve.Manifest do
  @moduledoc """
  pass 89a: `<runtime>/daemon.json`, what a client of `ncode serve` reads to
  find and greet it. Its fields are:

  - `version`: the app version;
  - `body_version`: the protocol body version (`ServiceHandshake.hello/0`'s);
  - `source_epoch` and `nonce`: the lobby's, new on every start;
  - `pid`: the OS pid;
  - `started_at`: ISO 8601, UTC, ending in `Z`.

  It is written with a same-directory atomic replace, mode 0600, in the 0700
  runtime folder. It is read only from a 0600 regular file of this process's
  uid in such a folder, at most 4 KiB, with exactly these keys; the checks are
  made again on the opened handle, so a file swapped after the first check is
  refused. It is removed on a clean stop. The nonce is a secret: it never goes
  to a log.

  The key set belongs to the body version (phase gate A, G25): a manifest
  gains or loses a field only with a new `body_version`. `read/2` looks at
  `body_version` first (in the same bounded, flat decode), so a manifest of
  another body version is `{:error, {:other_version, %{body_version:,
  version:, pid:}}}` whatever its other keys, with `version` and `pid` only
  when they hold a value of the right type (else nil); a `body_version` that
  is not an integer, or a `version` or `pid` of the wrong type, is
  `:invalid`. Such a manifest is never a validated one: it names the serve
  for a version message, never for attaching or for stopping a process. A
  later body version's fields must stay flat (the decode admits no nesting).
  """
  import Bitwise
  alias SwarmCode.Daemon.Files.AtomicReplace
  alias SwarmCode.Daemon.Platform.ProcessIdentity
  alias SwarmCode.Protocol.{Envelope, JsonLimits}

  @max_bytes 4_096
  # The OS pid range the platform helpers accept (`Platform.MacOS`); anything
  # larger (or negative) could not be read back by a bounded decoder.
  @maximum_pid 2_147_483_647
  @body_version SwarmCode.Protocol.ServiceHandshake.hello()["body_version"]
  @keys ~w(body_version nonce pid source_epoch started_at version)
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  @type t :: %{
          version: String.t(),
          body_version: pos_integer(),
          source_epoch: String.t(),
          nonce: String.t(),
          pid: pos_integer(),
          started_at: String.t()
        }

  @typedoc "What a manifest of another body version says (G25)."
  @type other :: %{
          body_version: integer(),
          version: String.t() | nil,
          pid: pos_integer() | nil
        }

  @doc "The protocol body version this build speaks."
  @spec body_version() :: pos_integer()
  def body_version, do: @body_version

  @doc "The manifest beside `socket_path`."
  @spec path(Path.t()) :: Path.t()
  def path(socket_path), do: Path.join(Path.dirname(socket_path), "daemon.json")

  @doc """
  Writes `manifest` at `path` (0600, atomic) inside a private folder.
  `opts`: `uid:` (tests), `replace:` (default true; false publishes only
  where nothing is: `{:error, {:pre_publication, :eexist}}` otherwise, and
  what is there stays as it was).
  """
  @spec write(Path.t(), t(), keyword()) :: :ok | {:error, term()}
  def write(path, manifest, opts \\ []) do
    with {:ok, manifest} <- validate(manifest),
         {:ok, uid} <- own_uid(opts),
         :ok <- private_dir(Path.dirname(path), uid) do
      AtomicReplace.write(path, Jason.encode!(to_json(manifest)),
        mode: 0o600,
        replace: Keyword.get(opts, :replace, true)
      )
    end
  end

  @doc "Reads and validates the manifest at `path`. Test options: `uid:` or `identity:`."
  @spec read(Path.t(), keyword()) ::
          {:ok, t()}
          | {:error,
             :absent | :unsafe | :identity_unavailable | :invalid | {:other_version, other()}}
  def read(path, opts \\ []) do
    case read_file(path, opts) do
      {:ok, manifest, _stat} -> {:ok, manifest}
      error -> error
    end
  end

  @doc """
  `read/2`, with the `File.Stat` of the very file it read (pass 89a updates
  lane round 12): what `remove_same/3` removes only while it is still there.
  """
  @spec read_file(Path.t(), keyword()) ::
          {:ok, t(), File.Stat.t()}
          | {:error,
             :absent | :unsafe | :identity_unavailable | :invalid | {:other_version, other()}}
  def read_file(path, opts \\ []) do
    with {:ok, {manifest, stat}} <- with_file(path, opts, &{&1, &2}) do
      {:ok, manifest, stat}
    end
  end

  @doc "Runs the callback while the validated descriptor still pins the manifest inode."
  def with_file(path, opts, fun) do
    with {:ok, uid} <- own_uid(opts),
         :ok <- private_dir(Path.dirname(path), uid),
         {:ok, before} <- lstat(path),
         :ok <- private_file(before, uid) do
      with_checked(path, before, uid, fun)
    end
  end

  @doc false
  # Opens `path` and checks the opened handle against `before` (the `lstat`
  # made before the open): same inode and device, still private and small.
  # Public only so the replacement case can be tested without a race.
  @spec read_checked(Path.t(), File.Stat.t(), non_neg_integer()) ::
          {:ok, t()} | {:error, :absent | :unsafe | :invalid | {:other_version, other()}}
  def read_checked(path, %File.Stat{} = before, uid),
    do: with_checked(path, before, uid, fn manifest, _stat -> manifest end)

  defp with_checked(path, before, uid, fun) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, io} ->
        try do
          with {:ok, manifest} <- read_open(io, before, uid) do
            {:ok, fun.(manifest, before)}
          end
        after
          :file.close(io)
        end

      {:error, :enoent} ->
        {:error, :absent}

      {:error, _reason} ->
        {:error, :unsafe}
    end
  end

  @doc "Removes the manifest at `path` when it is a regular file; `:ok` when it is absent."
  @spec remove(Path.t()) :: :ok | {:error, term()}
  def remove(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} ->
        case File.rm(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:ok, _other} ->
        {:error, :unsafe}

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Removes the entry at `path` (the manifest, or the socket beside it) only
  while it is still the one `stat` describes (its inode and device, as
  `read_file/2` or an `lstat` saw it), so an entry that replaced it after
  that look is never removed (pass 89a updates lane round 12). The entry is
  first renamed aside, to a new name in the same folder, which is atomic;
  what was moved is then compared, and anything else is put back where it
  was and answered `{:error, :replaced}`. It is put back only where nothing
  is (round 13): a hard link, or for a symbolic link a new one with the
  same target (link(2) follows a symbolic link on macOS); never a rename,
  which replaces a file or an empty folder that came meanwhile. A folder
  cannot be linked, and anything that is at `path` again stays: the
  replacement then stays under the name it was moved to, never removed,
  and that name is answered (`{:error, {:replaced, aside}}`). `:ok` when it
  is gone already; `{:error, {:aside, aside, reason}}` when the moved entry
  could not be removed or looked at (it stays under that name); another
  `{:error, reason}` when nothing could be moved. `opts`: `seam:` (tests
  only, called with `:put_back` and `:remove` right before each; its answer
  is ignored).
  """
  @spec remove_same(Path.t(), File.Stat.t(), keyword()) ::
          :ok
          | {:error, :replaced | {:replaced, Path.t()} | {:aside, Path.t(), term()} | term()}
  def remove_same(path, %File.Stat{} = stat, opts \\ []) do
    seam = Keyword.get(opts, :seam, fn _step -> :ok end)

    aside =
      Path.join(
        Path.dirname(path),
        ".#{Path.basename(path)}.#{Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)}.removing"
      )

    {move, release} = move_entry(path, aside, stat, opts[:socket_probe])

    result =
      case move do
        :ok ->
          finish_move(path, aside, stat, seam, opts[:retry_owner])

        {:error, :enoent} ->
          if File.lstat(path) == {:error, :enoent}, do: :ok, else: {:error, :replaced}

        error ->
          error
      end

    case {result, release} do
      {_, :ok} ->
        result

      {{:error, reason}, {:error, {:aside, pin, _}}} when is_tuple(reason) ->
        require Logger
        Logger.error("ncode serve: a socket pin was also left at #{pin}")
        result

      {_, error} ->
        error
    end
  end

  defp finish_move(path, aside, stat, seam, owner) do
    case File.lstat(aside) do
      {:ok, moved} ->
        case same_entry?(stat, moved) and still_owned?(aside, owner) do
          true ->
            _ = seam.(:remove)
            remove_aside(aside)

          false ->
            _ = seam.(:put_back)
            put_back(aside, path, moved)

          {:error, reason} ->
            {:error, {:aside, aside, reason}}
        end

      {:error, reason} ->
        {:error, {:aside, aside, reason}}
    end
  end

  # A shutdown retry no longer holds the original descriptor: the inode can have been reused.
  defp still_owned?(_aside, nil), do: true

  defp still_owned?(aside, {uid, nonce}) do
    case read(aside, uid: uid) do
      {:ok, manifest} -> manifest.nonce == nonce
      {:error, :unsafe} -> {:error, :unsafe}
      {:error, _} -> false
    end
  end

  defp move_entry(path, aside, _stat, nil), do: {:file.rename(path, aside), :ok}

  # Unix can reuse the inode between a refused dial and the rename. Never unlink
  # on the strength of an unpinned dial, even if the volume refuses hard links.
  defp move_entry(path, aside, stat, probe) do
    hold = aside <> ".pin"

    case File.ln(path, hold) do
      :ok ->
        move =
          try do
            with {:ok, held} <- File.lstat(hold),
                 true <- same_entry?(stat, held) and band(held.mode, 0o170000) == 0o140000,
                 true <- probe.(path) do
              :file.rename(path, aside)
            else
              _ -> {:error, :replaced}
            end
          catch
            kind, reason ->
              remove_aside(hold)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        {move, remove_aside(hold)}

      error ->
        {error, :ok}
    end
  end

  defp same_entry?(stat, moved),
    do:
      stat.inode == moved.inode and stat.major_device == moved.major_device and
        stat.minor_device == moved.minor_device and stat.type == moved.type

  defp remove_aside(aside) do
    case File.rm(aside) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, {:aside, aside, reason}}
    end
  end

  # Round 13: neither a link nor a new symbolic link ever replaces what is
  # at `path` (both fail with :eexist), and nothing is renamed back. A
  # symbolic link is made again from its target (link(2) would follow it),
  # a folder cannot be linked; what cannot be put back stays aside, named.
  defp put_back(aside, path, %File.Stat{type: :symlink}) do
    with {:ok, target} <- File.read_link(aside),
         :ok <- File.ln_s(target, path) do
      _ = File.rm(aside)
      {:error, :replaced}
    else
      _ -> {:error, {:replaced, aside}}
    end
  end

  defp put_back(aside, _path, %File.Stat{type: :directory}), do: {:error, {:replaced, aside}}

  defp put_back(aside, path, _moved) do
    case File.ln(aside, path) do
      :ok ->
        _ = File.rm(aside)
        {:error, :replaced}

      {:error, _eexist_or_cannot_link} ->
        {:error, {:replaced, aside}}
    end
  end

  defp read_open(io, before, uid) do
    case :file.read_file_info(io, time: :posix) do
      {:ok, info} ->
        opened = File.Stat.from_record(info)

        with :ok <- same_file(before, opened),
             :ok <- private_file(opened, uid),
             {:ok, bytes} <- bounded_read(io),
             {:ok, json} <- decode(bytes) do
          from_json(json)
        end

      {:error, _reason} ->
        {:error, :unsafe}
    end
  end

  defp same_file(before, opened) do
    if before.inode == opened.inode and before.major_device == opened.major_device and
         before.minor_device == opened.minor_device,
       do: :ok,
       else: {:error, :unsafe}
  end

  # G25: another body version is said as such before its key set is looked
  # at; this build's keeps the exact six-key check.
  defp from_json(%{"body_version" => body_version} = json)
       when body_version != @body_version,
       do: other_version(json)

  defp from_json(json) when is_map(json) do
    if json |> Map.keys() |> Enum.sort() == @keys do
      validate(%{
        version: json["version"],
        body_version: json["body_version"],
        source_epoch: json["source_epoch"],
        nonce: json["nonce"],
        pid: json["pid"],
        started_at: json["started_at"]
      })
    else
      {:error, :invalid}
    end
  end

  defp from_json(_json), do: {:error, :invalid}

  defp other_version(json) do
    body_version = json["body_version"]
    version = json["version"]
    pid = json["pid"]

    if is_integer(body_version) and (version == nil or text?(version)) and
         (pid == nil or (is_integer(pid) and pid in 1..@maximum_pid)),
       do: {:error, {:other_version, %{body_version: body_version, version: version, pid: pid}}},
       else: {:error, :invalid}
  end

  defp validate(
         %{
           version: version,
           body_version: body_version,
           source_epoch: epoch,
           nonce: nonce,
           pid: pid,
           started_at: started_at
         } = manifest
       )
       when map_size(manifest) == 6 do
    if text?(version) and is_integer(body_version) and body_version in 1..1_000 and
         is_binary(epoch) and epoch =~ @uuid and Envelope.nonce?(nonce) and is_integer(pid) and
         pid in 1..@maximum_pid and
         utc?(started_at),
       do: {:ok, manifest},
       else: {:error, :invalid}
  end

  defp validate(_manifest), do: {:error, :invalid}

  defp to_json(manifest),
    do: Map.new(manifest, fn {key, value} -> {Atom.to_string(key), value} end)

  defp text?(value),
    do: is_binary(value) and byte_size(value) in 1..64 and String.printable?(value)

  defp utc?(value) do
    text?(value) and String.ends_with?(value, "Z") and
      match?({:ok, _datetime, 0}, DateTime.from_iso8601(value))
  end

  defp private_dir(dir, uid) do
    case File.lstat(dir) do
      {:ok, %{type: :directory, mode: mode, uid: ^uid}} ->
        if band(mode, 0o7777) == 0o700, do: :ok, else: {:error, :unsafe}

      {:error, :enoent} ->
        {:error, :absent}

      _ ->
        {:error, :unsafe}
    end
  end

  defp lstat(path) do
    case File.lstat(path) do
      {:ok, stat} -> {:ok, stat}
      {:error, :enoent} -> {:error, :absent}
      _ -> {:error, :unsafe}
    end
  end

  defp private_file(%{type: :regular, mode: mode, uid: owner, size: size}, uid)
       when size <= @max_bytes and owner == uid do
    if band(mode, 0o7777) == 0o600, do: :ok, else: {:error, :unsafe}
  end

  defp private_file(_stat, _uid), do: {:error, :unsafe}

  defp bounded_read(io) do
    case :file.read(io, @max_bytes + 1) do
      {:ok, bytes} when byte_size(bytes) <= @max_bytes -> {:ok, bytes}
      _ -> {:error, :invalid}
    end
  end

  # GA2 (GA-22): the bounded decode under the manifest's own ceilings, so a
  # test can pin max_depth and max_entries without schema validation
  # refusing the same bytes first.
  @doc false
  def decode_bounded(bytes) do
    case JsonLimits.decode(bytes, max_bytes: @max_bytes, max_depth: 1, max_entries: 32) do
      {:ok, json} -> {:ok, json}
      _ -> {:error, :invalid}
    end
  end

  # Bounded decode, not a plain Jason decode to a map: Jason would drop a
  # repeated key before the exact-key check (so a document with conflicting
  # `nonce`/`pid` values could pass as the six-field manifest), and there
  # would be no entry or nesting ceiling before decoding. `JsonLimits`
  # rejects duplicate keys and enforces both ceilings; the limits fit this
  # flat six-field object (a valid document counts 12 lexical entries: one
  # opener, six colons, five commas) with margin, and the byte ceiling is
  # the file's own 4 KiB.
  defp decode(bytes), do: decode_bounded(bytes)

  # This process's uid (`ProcessIdentity`, the same source the foundation
  # gate trusts). Not the home folder's owner: a `HOME` of another user must
  # not make that user's files trusted.
  defp own_uid(opts) do
    case Keyword.fetch(opts, :uid) do
      {:ok, uid} when is_integer(uid) and uid >= 0 ->
        {:ok, uid}

      # T1-F7: a value that is no uid names no owner to check against.
      {:ok, _not_a_uid} ->
        {:error, :unsafe}

      :error ->
        identity = Keyword.get(opts, :identity, &ProcessIdentity.current/0)

        try do
          identity.()
        rescue
          _ -> {:error, :identity_unavailable}
        catch
          :exit, _ -> {:error, :identity_unavailable}
        else
          {:ok, %{uid: uid}} -> {:ok, uid}
          _ -> {:error, :unsafe}
        end
    end
  end
end
