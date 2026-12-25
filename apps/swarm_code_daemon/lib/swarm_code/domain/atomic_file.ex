defmodule SwarmCode.Domain.AtomicFile do
  @moduledoc """
  The one way SwarmCode replaces the content of a file it owns (spec 31 §2.1).

  Two properties, and one deliberate non-property.

  **Atomic.** The bytes go to a temporary file in the *same directory*, are
  flushed, closed, given the old file's mode and then `rename`d over the target.
  A reader — the model reading back what it wrote, the editor, git — sees either
  the old file or the new one, never a half-written one, and a crash between the
  two leaves the old file intact. `File.write/2` truncates first, so a large
  write that fails halfway used to leave a broken file behind.

  **Confined.** The target is validated against a root the *caller* supplies,
  both lexically and after resolving every symlink, so a link inside the tree
  cannot be used to write outside it.

  The non-property: this **follows** an in-root symlink instead of replacing it.
  `SwarmCode.Domain.Tools.Path.resolve/2` already refuses a link that escapes the root,
  and a link that stays inside it is a legitimate thing to have in a repository —
  `README.md -> docs/README.md` is somebody's actual layout. Replacing the link
  with a regular file would be a silent, unasked-for change to the user's tree,
  so the write goes to the file the link points at, exactly as `File.write/2`
  would have done.

  **Whose file.** A file that is already there keeps its mode. A new one is
  0600, because most callers write ncode's own data. A caller that writes into
  the user's project passes `new_mode: :user`: the file is then like any other
  new file there (0666, and 0777 for the folders made on the way, minus the
  user's umask).

  There is no lock. `replace/4` is atomic per call, and `update/4` has the same
  read-modify-write window it had before — a serializer belongs at the level that
  knows what a conflict *means*, not under every write. `SwarmCode.Domain.Memory`, where
  two agents really do append at the same time, keeps its `O_APPEND` writes for
  that reason (spec 13 §11 A-14).
  """

  alias SwarmCode.Domain.Tools.Path, as: SafePath

  @type reason :: :outside_root | :symlink_cycle | :symlink | :not_regular | File.posix()

  @type staged :: %{
          target: String.t(),
          temp_path: String.t(),
          mode: non_neg_integer(),
          identity: {integer(), integer()}
        }

  # The temp is unreadable to anyone else while it is being written: content on
  # its way into a mode-0600 file must not be world-readable in the meantime.
  @temp_mode 0o600

  # The umask of whoever started a program that itself runs under `umask 077`
  # (the terminal app sets it, `Tools.RunCommand` hands it to commands).
  @user_umask "SWARM_USER_UMASK"

  @doc """
  The real, confined file this write lands on.

  Symlinks are resolved (so the answer may be a different path than asked for),
  and the answer is always inside `root`.
  """
  @spec target(String.t(), String.t()) :: {:ok, String.t()} | {:error, reason()}
  def target(root, path) do
    root = Path.expand(root)
    expanded = Path.expand(to_string(path || ""), root)

    with true <- SafePath.inside?(root, expanded),
         {:ok, real_root} <- SafePath.real_path(root),
         {:ok, real} <- SafePath.real_path(expanded),
         true <- SafePath.inside?(real_root, real) do
      {:ok, real}
    else
      false -> {:error, :outside_root}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Replaces the whole content of `path`, atomically.

  `new_mode: :user` is for a file of the user's project: when the file is not
  there yet, it and the folders made for it get the user's normal permissions.
  Without it a new file is 0600.
  """
  @spec replace(String.t(), String.t(), iodata(), keyword()) :: :ok | {:error, reason()}
  def replace(root, path, data, opts \\ []) do
    with {:ok, target} <- target(root, path), do: write(target, data, opts)
  end

  @doc """
  Makes the missing folders of `dir`, a folder of the user's project, with the
  user's normal permissions. Folders that are there are left as they are.
  """
  @spec mkdir_p(String.t()) :: :ok | {:error, File.posix()}
  def mkdir_p(dir), do: make_dir(dir, :user)

  @doc """
  Stages `data` in an exclusive private temp file beside the resolved confined
  target without renaming it into place (pass 78 SAFE-5).

  Writes, syncs, closes, applies the target's mode (or `:mode` masked with
  `0o7777`; `:new_mode` is as in `replace/4`), and records the staged file's
  `{major_device, inode}` identity. On any error the temporary file is removed
  before returning.
  """
  @spec stage(String.t(), String.t(), iodata(), keyword()) :: {:ok, staged()} | {:error, reason()}
  def stage(root, path, data, opts \\ []) do
    mkdir_p? = Keyword.get(opts, :mkdir_p, true)

    with {:ok, target} <- target(root, path) do
      desired_mode =
        case Keyword.fetch(opts, :mode) do
          {:ok, m} when is_integer(m) -> Bitwise.band(m, 0o7777)
          :error -> mode(target, opts)
        end

      stage_target(target, data, desired_mode, mkdir_p?)
    end
  end

  @doc """
  pass 78 fix R15: stages the confined file `path` resolves to as its own rollback copy — a
  second name (a hard link) for the same inode, beside it. Publishing it puts the very file
  back: its other names, its mode and its attributes, where a byte copy put back only the bytes
  and left a file that had been hard-linked detached from its other names. `identity` is the
  linked inode. `{:error, reason}` where hard links are not supported; the caller then copies.
  """
  @spec stage_link(String.t(), String.t()) :: {:ok, staged()} | {:error, reason()}
  def stage_link(root, path) do
    with {:ok, target} <- target(root, path), do: link_temp(target, 0)
  end

  defp link_temp(target, attempt) do
    temp = temp_name(Path.dirname(target), Path.basename(target))

    case File.ln(target, temp) do
      :ok ->
        case File.lstat(temp) do
          {:ok, %File.Stat{type: :regular, mode: mode, major_device: dev, inode: ino}} ->
            {:ok,
             %{
               target: target,
               temp_path: temp,
               mode: Bitwise.band(mode, 0o7777),
               identity: {dev, ino}
             }}

          {:ok, %File.Stat{}} ->
            File.rm(temp)
            {:error, :not_regular}

          {:error, reason} ->
            File.rm(temp)
            {:error, reason}
        end

      {:error, :eexist} when attempt < 5 ->
        link_temp(target, attempt + 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Publishes a staged temp file over its target via same-directory rename."
  @spec publish(staged(), keyword()) :: :ok | {:error, reason()}
  def publish(%{temp_path: temp_path, target: target}, opts \\ []) do
    rename = Keyword.get(opts, :rename, &File.rename/2)
    rename.(temp_path, target)
  end

  @doc "Removes staged temp file(s) owned by this invocation; already-moved files are a no-op."
  @spec cleanup_staged(staged() | [staged()] | nil) :: :ok
  def cleanup_staged(nil), do: :ok

  def cleanup_staged(%{temp_path: temp_path}) do
    File.rm(temp_path)
    :ok
  end

  def cleanup_staged(list) when is_list(list) do
    Enum.each(list, &cleanup_staged/1)
    :ok
  end

  @doc """
  Reads `path`, hands the content to `fun` and replaces it with what comes back.

  `missing: :empty` treats an absent file as `""` instead of failing;
  `:new_mode` is as in `replace/4`.
  """
  @spec update(
          String.t(),
          String.t(),
          (binary() -> {:ok, iodata()} | {:error, String.t()}),
          keyword()
        ) :: :ok | {:error, reason() | String.t()}
  def update(root, path, fun, opts \\ []) when is_function(fun, 1) do
    with {:ok, target} <- target(root, path),
         {:ok, current} <- current(target, Keyword.get(opts, :missing, :error)),
         {:ok, replacement} <- fun.(current) do
      write(target, replacement, opts)
    end
  end

  @doc "The content of a confined file; `{:error, :enoent}` when it is not there."
  @spec read(String.t(), String.t()) :: {:ok, binary()} | {:error, reason()}
  def read(root, path) do
    with {:ok, target} <- target(root, path), do: File.read(target)
  end

  @doc "Removes a confined regular file without following a final symlink. Already gone is success."
  @spec remove(String.t(), String.t()) :: :ok | {:error, reason()}
  def remove(root, path) do
    # pass 78 SAFE-3: resolve and confine the parent, then inspect and unlink
    # the final entry directly so a delete-on-restore checkpoint never follows
    # a current symlink to delete its target.
    with {:ok, entry} <- removable_entry(root, path) do
      case SafePath.final_entry_type(entry) do
        {:ok, :missing} ->
          :ok

        {:ok, :regular} ->
          case File.rm(entry) do
            :ok -> :ok
            {:error, :enoent} -> :ok
            {:error, reason} -> {:error, reason}
          end

        {:ok, _other} ->
          {:error, :not_regular}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp removable_entry(root, path) do
    root = Path.expand(root)
    expanded = Path.expand(to_string(path || ""), root)

    with true <- SafePath.inside?(root, expanded),
         true <- expanded != root || :root,
         {:ok, real_root} <- SafePath.real_path(root),
         {:ok, real_parent} <- SafePath.real_path(Path.dirname(expanded)),
         true <- SafePath.inside?(real_root, real_parent) do
      {:ok, Path.join(real_parent, Path.basename(expanded))}
    else
      :root -> {:error, :not_regular}
      false -> {:error, :outside_root}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "A reason as a sentence, for a tool result or a flash."
  @spec format_error(reason() | String.t()) :: String.t()
  def format_error(:outside_root), do: "path is outside the allowed root"
  def format_error(:symlink_cycle), do: "the path links to itself"
  def format_error(:symlink), do: "path is a symbolic link"
  def format_error(:not_regular), do: "not a regular file"
  def format_error(reason) when is_binary(reason), do: reason

  def format_error(reason) when is_atom(reason),
    do: reason |> :file.format_error() |> to_string()

  def format_error(reason), do: inspect(reason)

  ## ------------------------------------------------------------------ private

  defp current(target, missing) do
    case File.read(target) do
      {:ok, content} -> {:ok, content}
      {:error, :enoent} when missing == :empty -> {:ok, ""}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write(target, data, opts) do
    with {:ok, staged} <- stage_target(target, data, mode(target, opts), true) do
      try do
        publish(staged)
      after
        # Only ever this invocation's own temp: another one's is not ours to
        # judge stale.
        cleanup_staged(staged)
      end
    end
  end

  defp stage_target(target, data, desired_mode, mkdir_p?) do
    dir = Path.dirname(target)

    with :ok <- if(mkdir_p?, do: make_dir(dir, desired_mode), else: :ok),
         {:ok, temp} <- open_temp(dir, Path.basename(target), desired_mode) do
      # pass 78 fix R13: the temp is this call's from the moment it is opened until it is handed
      # over — it goes on a returned error and on anything raised or thrown as well.
      try do
        populate_staged(temp, data)
      catch
        kind, reason ->
          File.close(temp.io)
          File.rm(temp.path)
          :erlang.raise(kind, reason, __STACKTRACE__)
      else
        {:ok, identity} ->
          {:ok,
           %{
             target: target,
             temp_path: temp.path,
             mode: temp.mode,
             identity: identity
           }}

        {:error, reason} ->
          File.rm(temp.path)
          {:error, reason}
      end
    end
  end

  defp populate_staged(temp, data) do
    with :ok <- fill(temp, data),
         :ok <- File.chmod(temp.path, temp.mode),
         {:ok, %File.Stat{major_device: dev, inode: ino}} <- File.lstat(temp.path) do
      {:ok, {dev, ino}}
    end
  end

  defp temp_name(dir, basename),
    do: Path.join(dir, ".#{basename}.swarm-code-#{System.unique_integer([:positive])}.tmp")

  # `mode` is what the file gets once it has its content.
  defp open_temp(dir, basename, desired_mode, attempt \\ 0) do
    path = temp_name(dir, basename)

    case File.open(path, [:write, :binary, :exclusive]) do
      {:ok, io} ->
        with {:ok, mode} <- final_mode(desired_mode, path),
             :ok <- File.chmod(path, @temp_mode) do
          {:ok, %{path: path, io: io, mode: mode}}
        else
          {:error, reason} ->
            File.close(io)
            File.rm(path)
            {:error, reason}
        end

      {:error, :eexist} when attempt < 5 ->
        open_temp(dir, basename, desired_mode, attempt + 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # pass 78 fix R13: `:file.write/2`, not `IO.binwrite/2`, which raises on a write error (a full
  # disk): the error is a reason the caller can report, and the temp is removed on that path.
  defp fill(temp, data) do
    write_result =
      with :ok <- :file.write(temp.io, data),
           :ok <- :file.sync(temp.io) do
        :ok
      end

    close_result = File.close(temp.io)

    case {write_result, close_result} do
      {:ok, :ok} -> :ok
      {{:error, reason}, _} -> {:error, reason}
      {:ok, {:error, reason}} -> {:error, reason}
    end
  end

  # A file that is already there keeps its permissions; a new one is ncode's
  # own (0600) or, with `new_mode: :user`, an ordinary file of the user's.
  defp mode(target, opts) do
    case File.stat(target) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o7777)
      _other -> if opts[:new_mode] == :user, do: :user, else: @temp_mode
    end
  end

  # The umask belongs to the whole process and can only be read by changing it.
  # Where nobody says what the user's is, this process has it, and the
  # just-opened `path` shows what it leaves of 0666.
  defp final_mode(:user, path) do
    case user_umask() do
      nil ->
        with {:ok, %File.Stat{mode: mode}} <- File.lstat(path),
             do: {:ok, Bitwise.band(mode, 0o7777)}

      umask ->
        {:ok, without(0o666, umask)}
    end
  end

  defp final_mode(mode, _path), do: {:ok, mode}

  defp make_dir(dir, :user) do
    if umask = user_umask() do
      dir
      |> Stream.iterate(&Path.dirname/1)
      |> Enum.take_while(&(not File.dir?(&1)))
      |> Enum.reverse()
      |> Enum.each(&mkdir(&1, without(0o777, umask)))
    end

    # Makes them all where the umask is this process's own, and says what is
    # wrong where one could not be made.
    File.mkdir_p(dir)
  end

  defp make_dir(dir, _mode), do: File.mkdir_p(dir)

  # Only a folder this call made gets the mode. The bits above 0777 are the
  # system's (a folder inherits its parent's group bit on Linux).
  defp mkdir(folder, mode) do
    with :ok <- File.mkdir(folder),
         {:ok, %File.Stat{mode: made}} <- File.lstat(folder) do
      File.chmod(folder, Bitwise.bor(Bitwise.band(made, 0o7000), mode))
    end
  end

  defp without(mode, umask), do: Bitwise.band(mode, Bitwise.bnot(umask))

  defp user_umask do
    value = System.get_env(@user_umask, "")
    if value =~ ~r/\A0?[0-7]{3}\z/, do: String.to_integer(value, 8)
  end
end
