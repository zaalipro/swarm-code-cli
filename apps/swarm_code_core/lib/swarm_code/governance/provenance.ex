defmodule SwarmCode.Governance.Provenance do
  @moduledoc false

  @baseline "dbb8804b3d7293178e571fa7afdf6bd47d06a51c"
  @adaptation_pins [
    @baseline,
    "fb1b4ff82354ac8ff2e82d4f6516121fd55ff212",
    "ccb19732c7225a6bc88556f8f743bab7bda41a5b",
    "6dd8d82ef29f9a6608b942259e1801846bb87ed9",
    "4c7c577aa909274b009dc1bf0f216e5179acddc9",
    "7b8f379f5ed5976a191c08708af824d10b919633",
    "a93d6d8ee74358749e157e91dea46ad8c0d66722",
    "04baeb1c87cf8c9682ecafb8290e831c664f9f05",
    "2552de92c4136a7dd88bb707902d2814bc26e263",
    "68bc97cd37ff3f2c5fed18f8c5e36ad46d24a9ab",
    "86f0d083c99d7fcb70e831bf7f93770c67ec492b",
    "3c53871d2447441c86c3803a9df965d7c0dc2e09",
    "344acc2dbc75acc59592c83ea22fcc922b34b8a5",
    "591f7072209bb41b10f718560c3df80aa662a05a",
    "1be615c94b26b011b80fb1702c39799226eaf4c8",
    "f294ff0a189c054fd747d25609e0ff956bd5f865",
    "b2982d0fcc8bff219cb7c8856fdda42c384139af",
    "c057a51427667fda9efee92e4ee44fed24000549",
    "324516872380a26670acd4ef3caef38e13dc44b3",
    "32305e194c4b0d23fb541a03f60912ecab260822",
    "3759a698d247195624c3f101c647aad43b207969",
    "befc3d9352e5ac9a7d6698828f1bf33962d2e10e",
    "c365d48411c69fb9cfa9015f59017024932da20d",
    "488189e437687733826ee9cd0bcbd27a7d1331ca",
    "dd14ba55cdb45c1a3ce69cbefcefd72cee78ca53",
    "d243360c760c136c705010209603d3590ee249e6",
    "8f97fff2e21023be95251d8df7b05d680474dac0",
    "176afd235d9f6ff30ad1d3949e157052bfd1b814",
    "3ec50609440d061e998368104965be221748357b",
    "205966299f0a94b325f315cc71fbd72134889909",
    "cd7606fe10e11c5f34ed948c4734997cd288ee6f",
    "e88799d737c83effdfb8fa6e469c0281a5c8623e"
  ]
  @authorization_flags ~w(public_source_copying_allowed copyright_terms_recorded license_terms_recorded notice_terms_recorded)
  @classifications ~w(source test spec)
  @entry_keys ~w(classification destination sha256 upstream_commit upstream_path)
  @adaptation_keys Enum.sort(["upstream_sha256" | @entry_keys])
  @sha256_regex ~r/\A[0-9a-f]{64}\z/

  @spec verify(Path.t()) :: :ok | {:error, [String.t()]}
  def verify(root) when is_binary(root) do
    with {:ok, policy} <- read_json(Path.join(root, "governance/source-policy.json")),
         {:ok, ledger} <- read_json(Path.join(root, "provenance/extracted-files.json")) do
      errors =
        policy_errors(policy) ++
          authorization_file_errors(root, policy) ++ ledger_errors(root, policy, ledger)

      if errors == [], do: :ok, else: {:error, errors}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def verify(_root), do: {:error, ["provenance root must be a path"]}

  @doc """
  Computes the lowercase hex sha256 of the provenance destination `path`.

  Returns `{:ok, digest}` or `{:error, reason}` (`:missing`, `:read_failed`,
  `:read_too_large`, `:read_timeout`). The path must already be resolved
  inside the manifest root (see `verify/1` for confinement).
  """
  @spec digest_file(Path.t()) :: {:ok, String.t()} | {:error, atom()}
  def digest_file(path) when is_binary(path) do
    with {:ok, expected} <- File.lstat(path),
         true <- expected.type == :regular,
         {:ok, digest} <- bounded_worker(path, expected, :digest, 64 * 1_024 * 1_024) do
      {:ok, digest}
    else
      false -> {:error, :missing}
      {:error, reason} -> {:error, reason}
      _other -> {:error, :read_failed}
    end
  end

  def digest_file(_path), do: {:error, :missing}

  defp policy_errors(policy) when is_map(policy) do
    []
    |> add(policy["version"] != 1, "source policy version must be 1")
    |> add(policy["audit_baseline"] != @baseline, "audit baseline is not pinned")
    |> add(
      policy["authorization_status"] not in ~w(pending authorized clean_room),
      "invalid authorization status"
    )
    |> add(
      policy["authorization_status"] == "authorized" and
        not Enum.all?(@authorization_flags, &(policy[&1] === true)),
      "authorized extraction requires copying, copyright, license, and NOTICE records"
    )
  end

  defp policy_errors(_policy), do: ["source policy has an invalid shape"]

  defp authorization_file_errors(root, %{"authorization_status" => "authorized"}) do
    for file <- ~w(LICENSE NOTICE SOURCE_AUTHORIZATION.md),
        not File.regular?(Path.join(root, file)),
        do: "authorized extraction requires root #{file}"
  end

  defp authorization_file_errors(_root, _policy), do: []

  defp ledger_errors(root, policy, %{"version" => version, "entries" => entries})
       when version in [1, 2] and is_list(entries) do
    pending =
      if authorization_status(policy) == "pending" and entries != [],
        do: ["source extraction is blocked while authorization is pending"],
        else: []

    duplicates =
      if version == 2 do
        destinations = for %{"destination" => destination} <- entries, do: destination

        if length(destinations) == length(Enum.uniq(destinations)),
          do: [],
          else: ["duplicate provenance destination"]
      else
        []
      end

    pending ++ duplicates ++ Enum.flat_map(entries, &entry_errors(root, &1, version))
  end

  defp ledger_errors(_root, _policy, _ledger),
    do: ["extracted-files ledger has an invalid shape"]

  defp entry_errors(root, entry, version) when is_map(entry) do
    if valid_entry_shape?(entry, version) do
      validated_entry_errors(root, entry, version)
    else
      ["provenance entry has an invalid shape"]
    end
  end

  defp entry_errors(_root, _entry, _version), do: ["provenance entry has an invalid shape"]

  defp validated_entry_errors(root, entry, version) do
    destination = entry["destination"]
    {actual, destination_errors} = destination_digest(root, destination)
    valid_sha256? = canonical_sha256?(entry["sha256"])

    destination_errors
    |> add(
      not confined_relative_path?(entry["upstream_path"]),
      "invalid provenance upstream path"
    )
    |> add(
      not pinned_commit?(entry["upstream_commit"], version),
      "entry is not pinned to the audit baseline"
    )
    |> add(
      version == 2 and not canonical_sha256?(entry["upstream_sha256"]),
      "invalid provenance upstream sha256"
    )
    |> add(entry["classification"] not in @classifications, "invalid provenance classification")
    |> add(not valid_sha256?, "invalid provenance sha256")
    |> add(
      actual != nil and valid_sha256? and actual != entry["sha256"],
      "sha256 mismatch for #{destination}"
    )
  end

  defp valid_entry_shape?(entry, version) do
    keys = if version == 2, do: @adaptation_keys, else: @entry_keys
    Enum.sort(Map.keys(entry)) == keys and Enum.all?(keys, &is_binary(entry[&1]))
  end

  defp pinned_commit?(commit, 1), do: commit == @baseline
  defp pinned_commit?(commit, 2), do: commit in @adaptation_pins

  defp destination_digest(root, destination) do
    case destination_path(root, destination) do
      {:ok, path} ->
        case sha256_file(path) do
          {:ok, digest} -> {digest, []}
          {:error, _reason} -> {nil, ["provenance destination is missing or not regular"]}
        end

      {:error, :unconfined} ->
        {nil, ["unconfined provenance destination"]}

      {:error, :not_regular} ->
        {nil, ["provenance destination is missing or not regular"]}
    end
  end

  defp destination_path(root, destination) do
    with {:ok, segments} <- confined_relative_segments(destination),
         expanded_root = Path.expand(root),
         path = Path.absname(destination, expanded_root),
         true <- descendant?(path, expanded_root),
         {:ok, regular_path} <- lstat_regular_path(expanded_root, segments) do
      {:ok, regular_path}
    else
      false -> {:error, :unconfined}
      {:error, reason} -> {:error, reason}
    end
  end

  defp confined_relative_path?(path),
    do: match?({:ok, _segments}, confined_relative_segments(path))

  defp confined_relative_segments(path) when is_binary(path) and path != "" do
    segments = Path.split(path)

    if Path.type(path) == :relative and segments not in [[], ["."]] and
         ".." not in segments and not tilde_path?(segments) do
      {:ok, segments}
    else
      {:error, :unconfined}
    end
  end

  defp confined_relative_segments(_path), do: {:error, :unconfined}

  defp tilde_path?([first | _segments]), do: String.starts_with?(first, "~")
  defp tilde_path?([]), do: false

  defp descendant?(path, root) do
    prefix = if root == Path.rootname(root), do: root, else: root <> "/"
    path != root and String.starts_with?(path, prefix)
  end

  defp lstat_regular_path(root, segments) do
    last_index = length(segments) - 1

    segments
    |> Enum.with_index()
    |> Enum.reduce_while(root, fn {segment, index}, parent ->
      path = Path.join(parent, segment)

      case File.lstat(path) do
        {:ok, %{type: :regular}} when index == last_index -> {:halt, {:ok, path}}
        {:ok, %{type: :directory}} when index < last_index -> {:cont, path}
        _other -> {:halt, {:error, :not_regular}}
      end
    end)
    |> case do
      {:ok, path} -> {:ok, path}
      {:error, :not_regular} -> {:error, :not_regular}
      _path -> {:error, :not_regular}
    end
  end

  defp canonical_sha256?(digest), do: Regex.match?(@sha256_regex, digest)

  defp authorization_status(policy) when is_map(policy), do: policy["authorization_status"]
  defp authorization_status(_policy), do: nil

  defp sha256_file(path) do
    with {:ok, expected} <- File.lstat(path),
         {:ok, digest} <- bounded_worker(path, expected, :digest, 64 * 1_024 * 1_024) do
      {:ok, digest}
    else
      _other -> {:error, :read_failed}
    end
  end

  defp read_json(path) do
    with {:ok, expected} <- File.lstat(path),
         {:ok, bytes} <- bounded_worker(path, expected, :read, 1_048_576),
         {:ok, value} <- Jason.decode(bytes) do
      {:ok, value}
    else
      _other -> {:error, "cannot read valid JSON from #{path}"}
    end
  end

  defp bounded_worker(path, expected, operation, maximum) do
    parent = self()
    ref = make_ref()

    {worker, monitor} =
      spawn_monitor(fn ->
        result = bounded_file_operation(path, expected, operation, maximum)
        send(parent, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:error, :read_failed}
    after
      1_000 ->
        Process.exit(worker, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
        after
          1_000 -> :ok
        end

        {:error, :read_timeout}
    end
  end

  defp bounded_file_operation(path, expected, :read, maximum) do
    with {:ok, io} <- File.open(path, [:read, :binary, :raw]),
         {:ok, actual} <- :file.read_file_info(io),
         true <- same_object?(actual, expected) do
      try do
        case IO.binread(io, maximum + 1) do
          bytes when is_binary(bytes) and byte_size(bytes) <= maximum -> {:ok, bytes}
          :eof -> {:ok, <<>>}
          _other -> {:error, :read_failed}
        end
      after
        _ = File.close(io)
      end
    else
      _other -> {:error, :read_failed}
    end
  rescue
    _error -> {:error, :read_failed}
  catch
    _kind, _reason -> {:error, :read_failed}
  end

  defp bounded_file_operation(path, expected, :digest, maximum) do
    with {:ok, io} <- File.open(path, [:read, :binary, :raw]),
         {:ok, actual} <- :file.read_file_info(io),
         true <- same_object?(actual, expected) do
      try do
        hash_digest(io, :crypto.hash_init(:sha256), 0, maximum)
      after
        _ = File.close(io)
      end
    else
      _other -> {:error, :read_failed}
    end
  rescue
    _error -> {:error, :read_failed}
  catch
    _kind, _reason -> {:error, :read_failed}
  end

  defp hash_digest(io, context, total, maximum) do
    case IO.binread(io, 64 * 1_024) do
      :eof ->
        {:ok, context |> :crypto.hash_final() |> Base.encode16(case: :lower)}

      bytes when is_binary(bytes) ->
        next = total + byte_size(bytes)

        if next > maximum,
          do: {:error, :read_too_large},
          else: hash_digest(io, :crypto.hash_update(context, bytes), next, maximum)

      _other ->
        {:error, :read_failed}
    end
  end

  defp same_object?(left, right) do
    object_identity(left) == object_identity(right)
  rescue
    _error -> false
  end

  defp object_identity(%File.Stat{} = stat),
    do: {stat.type, stat.major_device, stat.minor_device, stat.inode, stat.uid}

  defp object_identity(
         {:file_info, _size, type, _access, _atime, _mtime, _ctime, _mode, _links, major, minor,
          inode, uid, _gid}
       ),
       do: {type, major, minor, inode, uid}

  defp object_identity(_other), do: :invalid_object

  defp add(errors, true, message), do: errors ++ [message]
  defp add(errors, false, _message), do: errors
end
