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
    # T1-F5/F9: a setuid bit beside 0600 is not 0600.
    File.chmod!(c.path, 0o4600)
    assert band(File.stat!(c.path).mode, 0o7777) == 0o4600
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

  test "the checked manifest stays pinned across unlink and replacement", c do
    :ok = Manifest.write(c.path, @good)

    assert {:ok, {:error, :replaced}} =
             Manifest.with_file(c.path, [], fn @good, looked ->
               File.rm!(c.path)
               File.write!(c.path, "replacement")
               assert File.lstat!(c.path).inode != looked.inode
               Manifest.remove_same(c.path, looked)
             end)

    assert File.read!(c.path) == "replacement"
    assert File.ls!(c.dir) == ["daemon.json"]
  end

  # T1-F7 (OOS13): a `uid:` that is not a non-negative integer is a refusal,
  # never a raise, and nothing is written.
  test "a uid option that is not a non-negative integer is :unsafe", %{path: path} do
    :ok = Manifest.write(path, @good)

    for uid <- [-1, "501", nil, 1.5] do
      assert {:error, :unsafe} = Manifest.read(path, uid: uid)
      assert {:error, :unsafe} = Manifest.read_file(path, uid: uid)
      assert {:error, :unsafe} = Manifest.write(path, Map.put(@good, :pid, 4343), uid: uid)
    end

    assert {:ok, @good} = Manifest.read(path)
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

  # residuals r2 (T1-F5/F9): the checks made on the opened handle, reached
  # directly, since `read/2` refuses another uid at the folder and a changed
  # mode at the first look, before any open. The very file looked at is
  # refused for another owner; a mode changed between the look and the open
  # (readable by others, setuid beside 0600) and a file grown past 4 KiB
  # since the look are refused on the handle. The control reads it back.
  test "the opened handle is checked again for its owner, mode and size", c do
    :ok = Manifest.write(c.path, @good)
    {:ok, %{uid: uid}} = ProcessIdentity.current()
    {:ok, looked} = File.lstat(c.path)
    assert {:error, :unsafe} = Manifest.read_checked(c.path, looked, uid + 1)

    for mode <- [0o644, 0o640, 0o4600] do
      File.chmod!(c.path, 0o600)
      {:ok, looked} = File.lstat(c.path)
      File.chmod!(c.path, mode)
      assert band(File.stat!(c.path).mode, 0o7777) == mode

      assert {:error, :unsafe} = Manifest.read_checked(c.path, looked, uid),
             Integer.to_string(mode, 8)
    end

    File.chmod!(c.path, 0o600)
    {:ok, looked} = File.lstat(c.path)
    assert {:ok, @good} = Manifest.read_checked(c.path, looked, uid)

    File.write!(c.path, String.duplicate(" ", 5_000), [:append])
    assert File.lstat!(c.path).inode == looked.inode
    assert {:error, :unsafe} = Manifest.read_checked(c.path, looked, uid)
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

  # pass 89a updates lane round 13: `remove_same/3` puts back what replaced
  # the entry it was to remove only where nothing is (a hard link, or a new
  # symbolic link with the same target: link(2) may follow a symbolic link),
  # never by renaming it over the path. What it cannot put back so (a
  # folder, or anything once something is at the path again) stays under the
  # hidden name it was moved to, which the answer names.
  describe "remove_same/3 and a replacement" do
    setup %{dir: dir, path: path} do
      # The entry the caller looked at stays alive under another name, so no
      # replacement can reuse its inode number.
      kept = Path.join(dir, "kept")
      File.write!(kept, "looked at")
      target = Path.join(dir, "target")
      File.write!(target, "a symbolic link's target")
      %{looked: File.lstat!(kept), target: target, dir: dir, path: path}
    end

    defp asides(dir),
      do: dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".removing"))

    defp replace_with(:file, path, _c), do: File.write!(path, "a replacement")

    defp replace_with(:folder, path, _c) do
      File.mkdir!(path)
      File.write!(Path.join(path, "inside"), "kept")
    end

    defp replace_with(:dangling, path, c), do: File.ln_s!(Path.join(c.dir, "nowhere"), path)
    defp replace_with(:symlink, path, c), do: File.ln_s!(c.target, path)

    test "a file or a symbolic link goes back as it was; a folder stays aside, named", c do
      for kind <- [:file, :dangling, :symlink] do
        replace_with(kind, c.path, c)
        before = File.lstat!(c.path)
        link = if before.type == :symlink, do: File.read_link!(c.path)

        assert {:error, :replaced} = Manifest.remove_same(c.path, c.looked), "#{kind}"
        back = File.lstat!(c.path)
        assert back.type == before.type, "#{kind} came back as #{back.type}"
        if link, do: assert(File.read_link!(c.path) == link, "#{kind}")

        if kind == :file,
          do: assert(back.inode == before.inode and File.read!(c.path) == "a replacement")

        assert asides(c.dir) == [], "#{kind}"
        assert File.read!(c.target) == "a symbolic link's target"
        File.rm!(c.path)
      end

      # a folder cannot be linked: it is never renamed back, and stays aside
      replace_with(:folder, c.path, c)
      assert {:error, {:replaced, aside}} = Manifest.remove_same(c.path, c.looked)
      assert Path.dirname(aside) == c.dir
      assert [Path.basename(aside)] == asides(c.dir)
      assert Path.basename(aside) =~ ~r/\A\.daemon\.json\.[A-Za-z0-9_-]+\.removing\z/
      assert File.read!(Path.join(aside, "inside")) == "kept"
      assert {:error, :enoent} = File.lstat(c.path)
    end

    test "something at the path again is never replaced: the replacement stays aside, named", c do
      for kind <- [:file, :folder, :dangling, :symlink] do
        replace_with(kind, c.path, c)
        moved = File.lstat!(c.path)

        third = fn
          :put_back ->
            File.write!(c.path, "a third entry")
            send(self(), {:third, File.lstat!(c.path).inode})

          _step ->
            :ok
        end

        assert {:error, {:replaced, aside}} =
                 Manifest.remove_same(c.path, c.looked, seam: third),
               "#{kind}"

        assert_received {:third, inode}
        now = File.lstat!(c.path)
        assert {now.type, now.inode} == {:regular, inode}, "#{kind}"
        assert File.read!(c.path) == "a third entry"
        assert [Path.basename(aside)] == asides(c.dir), "#{kind}"
        assert File.lstat!(aside).inode == moved.inode, "#{kind}"
        assert File.read!(c.target) == "a symbolic link's target"
        File.rm_rf!(aside)
        File.rm!(c.path)
      end
    end

    test "the very entry that cannot be removed once moved stays aside, named", c do
      # a folder at the path is the entry looked at: moved, then not removable
      File.mkdir!(c.path)
      File.write!(Path.join(c.path, "inside"), "kept")
      looked = File.lstat!(c.path)

      assert {:error, {:aside, aside, reason}} = Manifest.remove_same(c.path, looked)
      assert reason in [:eperm, :eisdir, :eexist, :enotempty]
      assert [Path.basename(aside)] == asides(c.dir)
      assert File.read!(Path.join(aside, "inside")) == "kept"
      assert {:error, :enoent} = File.lstat(c.path)

      # the control: the very entry that can be removed is gone, nothing aside
      File.write!(c.path, "{}")
      assert :ok = Manifest.remove_same(c.path, File.lstat!(c.path))
      assert {:error, :enoent} = File.lstat(c.path)
      assert asides(c.dir) == [Path.basename(aside)]
    end
  end
end
