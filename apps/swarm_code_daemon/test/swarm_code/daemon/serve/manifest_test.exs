defmodule SwarmCode.Daemon.Serve.ManifestTest do
  use ExUnit.Case, async: true
  import Bitwise
  alias SwarmCode.Daemon.Platform.ProcessIdentity
  alias SwarmCode.Daemon.Serve.Manifest

  @good %{
    version: "1.0.0",
    body_version: 1,
    source_epoch: "7d01acff-1111-4111-8111-111111111111",
    nonce: String.duplicate("A", 43),
    pid: 4242,
    started_at: "2026-12-11T10:00:00Z"
  }

  setup do
    # Random, not VM-local: `System.unique_integer/1` restarts small in every
    # VM, so a folder a killed run left behind (`on_exit` does not run then)
    # collides on the next run and `mkdir!` raises :eexist — and `rm_rf!`
    # could delete another VM's folder of the same name.
    {:ok, _} = Application.ensure_all_started(:crypto)
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join("/tmp", "p89m-#{:os.getpid()}-#{suffix}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, path: Path.join(dir, "daemon.json")}
  end

  test "path/1 is daemon.json beside the socket; the body version is the handshake's" do
    assert Manifest.path("/run/x/daemon.sock") == "/run/x/daemon.json"
    assert Manifest.body_version() == SwarmCode.Protocol.ServiceHandshake.hello()["body_version"]
  end

  test "write then read round-trips, mode 0600", %{path: path} do
    assert :ok = Manifest.write(path, @good)
    assert band(File.stat!(path).mode, 0o7777) == 0o600
    assert {:ok, @good} = Manifest.read(path)

    assert path |> File.read!() |> Jason.decode!() |> Map.keys() |> Enum.sort() ==
             ~w(body_version nonce pid source_epoch started_at version)
  end

  test "an identity exception or exit is a read refusal", %{path: path} do
    assert :ok = Manifest.write(path, @good)

    for identity <- [fn -> raise "missing id" end, fn -> exit(:unavailable) end] do
      refused? = Manifest.read(path, identity: identity) == {:error, :identity_unavailable}
      assert refused?
    end
  end

  test "an absent file is :absent; remove is idempotent and refuses a link", %{
    dir: dir,
    path: path
  } do
    assert {:error, :absent} = Manifest.read(path)
    assert :ok = Manifest.write(path, @good)
    assert :ok = Manifest.remove(path)
    refute File.exists?(path)
    assert :ok = Manifest.remove(path)

    other = Path.join(dir, "other.json")
    File.write!(other, "{}")
    File.ln_s!(other, path)
    assert {:error, :unsafe} = Manifest.remove(path)
    assert File.exists?(other)
  end

  test "a readable file, an open folder, a link or a big file is :unsafe", c do
    :ok = Manifest.write(c.path, @good)
    File.chmod!(c.path, 0o644)
    assert {:error, :unsafe} = Manifest.read(c.path)
    File.chmod!(c.path, 0o600)
    File.chmod!(c.dir, 0o755)
    assert {:error, :unsafe} = Manifest.read(c.path)
    File.chmod!(c.dir, 0o700)

    link = Path.join(c.dir, "link.json")
    File.ln_s!(c.path, link)
    assert {:error, :unsafe} = Manifest.read(link)

    big = Path.join(c.dir, "big.json")
    File.write!(big, String.duplicate(" ", 5_000))
    File.chmod!(big, 0o600)
    assert {:error, :unsafe} = Manifest.read(big)
  end

  test "a file or folder of another uid is :unsafe", %{path: path} do
    :ok = Manifest.write(path, @good)
    {:ok, %{uid: uid}} = ProcessIdentity.current()
    assert {:ok, @good} = Manifest.read(path, uid: uid)
    assert {:error, :unsafe} = Manifest.read(path, uid: uid + 1)
    assert {:error, :unsafe} = Manifest.write(path, @good, uid: uid + 1)
  end

  test "a file replaced between the check and the open is :unsafe", c do
    :ok = Manifest.write(c.path, @good)
    {:ok, %{uid: uid}} = ProcessIdentity.current()
    other = Path.join(c.dir, "other.json")
    :ok = Manifest.write(other, @good)
    {:ok, before} = File.lstat(other)
    # `before` describes another inode than the file that is opened.
    assert {:error, :unsafe} = Manifest.read_checked(c.path, before, uid)
    {:ok, same} = File.lstat(c.path)
    assert {:ok, @good} = Manifest.read_checked(c.path, same, uid)
  end

  test "started_at must be UTC ISO 8601 ending in Z", %{path: path} do
    for bad <- ["2026-12-11T10:00:00+01:00", "2026-12-11 10:00:00", "yesterday"] do
      assert {:error, :invalid} = Manifest.write(path, Map.put(@good, :started_at, bad))
    end

    assert :ok = Manifest.write(path, Map.put(@good, :started_at, "2026-12-11T10:00:00.123Z"))
  end

  test "missing, extra or malformed fields are :invalid", %{path: path} do
    for broken <- [
          Map.delete(@good, :pid),
          Map.put(@good, :nonce, "short"),
          Map.put(@good, :source_epoch, "not-a-uuid"),
          Map.put(@good, :pid, 0),
          Map.put(@good, :body_version, "1")
        ] do
      assert {:error, :invalid} = Manifest.write(path, broken)
    end

    refute File.exists?(path)
    json = @good |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end) |> Map.put("extra", 1)
    File.write!(path, Jason.encode!(json))
    File.chmod!(path, 0o600)
    assert {:error, :invalid} = Manifest.read(path)
    File.write!(path, "{not json")
    assert {:error, :invalid} = Manifest.read(path)
    File.write!(path, "")
    assert {:error, :invalid} = Manifest.read(path)
  end

  # Phase gate A, G25: the key set belongs to the body version.
  test "another body version is said as such whatever its keys; this one keeps the exact set", %{
    path: path
  } do
    good = @good |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    put = fn json -> File.write!(path, Jason.encode!(json)) && File.chmod!(path, 0o600) end

    put.(good |> Map.put("body_version", 2) |> Map.put("host", "box"))

    assert {:error, {:other_version, %{body_version: 2, version: "1.0.0", pid: 4242}}} =
             Manifest.read(path)

    # Only the three fields are read, by type; a field it lacks is nil.
    put.(%{"body_version" => 3, "nonce" => 7})

    assert {:error, {:other_version, %{body_version: 3, version: nil, pid: nil}}} =
             Manifest.read(path)

    for bad <- [
          %{"body_version" => "2", "version" => "1.0.0", "pid" => 4242},
          %{"body_version" => 2, "version" => 5, "pid" => 4242},
          %{"body_version" => 2, "version" => "1.0.0", "pid" => 0}
        ] do
      put.(bad)
      assert {:error, :invalid} = Manifest.read(path)
    end

    # This build's body version with a seventh key is not a manifest.
    put.(Map.put(good, "host", "box"))
    assert Manifest.body_version() == 1
    assert {:error, :invalid} = Manifest.read(path)
  end

  test "a repeated key, a nested value or many entries are :invalid, not silently kept", %{
    path: path
  } do
    # A plain Jason decode to a map would keep only the last `nonce`/`pid`
    # and so pass as a six-field document; the bounded decoder must refuse.
    # (An encoded map cannot hold a duplicate, so the duplicated documents
    # are built by string surgery on the encoded base.)
    good = @good |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    base = Jason.encode!(good)
    File.write!(path, String.replace(base, "\"pid\":4242", "\"pid\":4242,\"pid\":9999"))
    File.chmod!(path, 0o600)
    assert {:error, :invalid} = Manifest.read(path)

    File.write!(
      path,
      String.replace(
        base,
        "\"nonce\":\"#{String.duplicate("A", 43)}\"",
        "\"nonce\":\"#{String.duplicate("A", 43)}\",\"nonce\":\"#{String.duplicate("B", 43)}\""
      )
    )

    File.chmod!(path, 0o600)
    assert {:error, :invalid} = Manifest.read(path)

    # Too many entries for a flat six-field manifest.
    File.write!(
      path,
      String.replace(
        base,
        "\"version\":\"1.0.0\"",
        "\"version\":\"1.0.0\",\"padding\":#{Jason.encode!(List.duplicate(1, 200))}"
      )
    )

    File.chmod!(path, 0o600)
    assert {:error, :invalid} = Manifest.read(path)

    # A nested value where a flat field belongs.
    File.write!(path, String.replace(base, "\"version\":\"1.0.0\"", "\"version\":{\"a\":1}"))
    File.chmod!(path, 0o600)
    assert {:error, :invalid} = Manifest.read(path)
  end

  # GA2 (GA-22): the bounded decode's own ceilings, called directly so
  # schema validation cannot refuse the same bytes first. Removing
  # `max_depth: 1` admits the nested document; removing `max_entries: 32`
  # admits the wide flat one.
  test "the bounded decode pins its depth and entry ceilings" do
    nested = Jason.encode!(%{"a" => %{"b" => 1}})
    assert {:error, :invalid} = Manifest.decode_bounded(nested)

    wide =
      Jason.encode!(Map.new(1..40, fn n -> {"k#{n}", n} end))

    assert byte_size(wide) < 4_096
    assert {:error, :invalid} = Manifest.decode_bounded(wide)

    good = @good |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    assert {:ok, decoded} = Manifest.decode_bounded(Jason.encode!(good))
    assert decoded == good
  end

  test "an out-of-range pid cannot be written, and the prior manifest survives", %{path: path} do
    assert :ok = Manifest.write(path, @good)
    before = File.read!(path)

    for bad_pid <- [0, -1, 2_147_483_648, Integer.pow(10, 2_000)] do
      assert {:error, :invalid} = Manifest.write(path, Map.put(@good, :pid, bad_pid))
      # A refused write must never replace the valid manifest on disk.
      assert File.read!(path) == before
      assert {:ok, @good} = Manifest.read(path)
    end

    # The top of the OS pid range is still a manifest we can read back.
    assert :ok = Manifest.write(path, Map.put(@good, :pid, 2_147_483_647))
    assert {:ok, %{pid: 2_147_483_647}} = Manifest.read(path)
  end
end
