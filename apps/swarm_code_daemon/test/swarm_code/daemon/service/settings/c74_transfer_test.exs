defmodule SwarmCode.Daemon.Service.Settings.C74TransferTest do
  @moduledoc """
  pass74 S1-12 (§3.3.7): export v1, import preview and apply, and doctor on
  fixture databases. The tasks' run functions are called in a task of the
  test (as the backend would start them).
  """
  use ExUnit.Case, async: false

  alias SwarmCode.Daemon.Service.Settings
  alias SwarmCode.Daemon.Service.Settings.{Doctor, Result, TaskSpec, Transfer, Values}
  alias SwarmCode.Domain.{Cache, MCP, Providers, Repo, Search}
  alias SwarmCode.Settings.{Entry, Registry}
  alias SwarmCode.Test.C74S1

  @moduletag timeout: 120_000

  setup do
    %{dir: dir} = C74S1.repo!("c74-s1-transfer")
    fixture = C74S1.appendix_a!(dir)

    {:ok, _} =
      SwarmCode.Domain.Settings.update(%{
        pricing: %{"deepseek-v4-pro" => %{"input" => 0.27, "output" => 1.1}},
        lsp_servers: %{"erlang" => "erlang_ls"},
        keybindings: %{"side" => "meta+shift+s"}
      })

    {:ok, _} =
      MCP.create(%{
        name: "github",
        transport: "stdio",
        command: "github-mcp-server",
        args: ["stdio"],
        env: %{"GITHUB_PERSONAL_ACCESS_TOKEN" => C74S1.canary(), "GITHUB_TOOLSETS" => "repos"},
        enabled: false
      })

    {:ok, _} = Search.upsert("tavily", %{enabled: true, api_key: "tvly-canary-0000000000"})
    Cache.clear()

    on_exit(fn -> Application.delete_env(:swarm_code_daemon, :research_root) end)
    Map.put(fixture, :dir, dir)
  end

  defp ctx(fixture, fields \\ []),
    do: C74S1.context(fixture, Keyword.merge([conversation: nil], fields))

  defp run(%TaskSpec{run: run}) do
    Task.async(fn -> run.(fn _ -> :ok end) end) |> Task.await(30_000)
  end

  defp export!(fixture, path, attributes \\ %{}) do
    command =
      C74S1.command("export",
        target: %{"path" => path},
        attributes: Map.merge(%{"terminal" => %{"panel" => "compact"}}, attributes)
      )

    assert {:task, %TaskSpec{kind: :file} = spec, %Result{status: :accepted}} =
             Settings.command(command, ctx(fixture))

    run(spec)
  end

  # Model values name their provider (ids differ between databases).
  defp global_values(ctx) do
    entries = for e <- Registry.all(), Entry.writable?(e), e.home == :global, do: e
    %{"values" => values} = Values.body(%{ctx | conversation: nil}, entries)
    names = Map.new(Providers.list(), &{&1.id, &1.name})

    Map.new(values, fn value ->
      shown =
        case value["value"] do
          %{"provider_id" => id} = model -> Map.put(model, "provider_id", names[id])
          other -> other
        end

      {value["key"], {shown, value["state"]}}
    end)
  end

  test "export writes v1 at 0600 with no secret; MCP values are masked unless asked", fixture do
    path = Path.join(fixture.dir, "settings.json")
    assert {:ok, %{"bytes" => bytes}} = export!(fixture, path)

    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    text = File.read!(path)
    assert byte_size(text) == bytes
    refute text =~ C74S1.canary()
    refute text =~ "sk-test-deepseek"
    refute text =~ "tvly-canary"
    assert File.ls!(fixture.dir) |> Enum.filter(&String.ends_with?(&1, ".tmp")) == []

    doc = Jason.decode!(text)
    assert %{"format" => "swarmcode-settings", "version" => 1} = doc
    assert doc["scopes"] == Transfer.scopes()
    assert doc["global"]["limits.max_concurrent_agents"] == 6

    assert doc["global"]["models.chat"] == %{
             "provider" => "DeepSeek",
             "model" => "deepseek-v4-pro"
           }

    assert [%{"name" => "github", "env" => env}] = doc["mcp_servers"]

    assert env == %{
             "GITHUB_PERSONAL_ACCESS_TOKEN" => "<secret: set>",
             "GITHUB_TOOLSETS" => "<secret: set>"
           }

    assert %{"name" => "DeepSeek", "api_key" => "<secret: set>"} =
             Enum.find(doc["providers"], &(&1["name"] == "DeepSeek"))

    assert %{"name" => "Ollama", "api_key" => nil} =
             Enum.find(doc["providers"], &(&1["name"] == "Ollama"))

    assert doc["pricing"] == %{"deepseek-v4-pro" => %{"input" => 0.27, "output" => 1.1}}
    assert doc["lsp"] == %{"erlang" => "erlang_ls"}
    assert doc["desktop_keys"] == %{"side" => "meta+shift+s"}
    assert doc["terminal"] == %{"panel" => "compact"}
    assert doc["project"]["approval_mode"] == "auto"

    plain = Path.join(fixture.dir, "plain.json")
    assert {:ok, _} = export!(fixture, plain, %{"mcp_plain_values" => true})
    [server] = Jason.decode!(File.read!(plain))["mcp_servers"]

    assert server["env"] == %{
             "GITHUB_PERSONAL_ACCESS_TOKEN" => "<secret: set>",
             "GITHUB_TOOLSETS" => "repos"
           }
  end

  test "export refuses a missing folder and an existing file unless allowed", fixture do
    missing = Path.join([fixture.dir, "nope", "s.json"])

    assert {:error, %{message: "the folder does not exist: " <> _}} =
             Settings.command(
               C74S1.command("export", target: %{"path" => missing}),
               ctx(fixture)
             )

    path = Path.join(fixture.dir, "s.json")
    File.write!(path, "{}")

    assert {:error, %{message: "that file exists; choose another name or allow replacing it"}} =
             Settings.command(C74S1.command("export", target: %{"path" => path}), ctx(fixture))

    assert {:ok, _} = export!(fixture, path, %{"overwrite" => true})
    assert %{"format" => "swarmcode-settings"} = Jason.decode!(File.read!(path))
  end

  # cli74 G1 (QA F-20): the preview read every terminal key as a change from
  # nothing; with the client's cli.json values a matching key is `same`.
  test "the import preview compares terminal keys with the client's cli.json", fixture do
    path = Path.join(fixture.dir, "terminal.json")
    assert {:ok, _} = export!(fixture, path)

    terminal_row = fn current ->
      preview =
        C74S1.command("import.preview",
          target: %{"path" => path},
          attributes: %{"terminal" => current}
        )

      assert {:task, spec, _} = Settings.command(preview, ctx(fixture))
      assert {:ok, %{"rows" => rows}} = run(spec)
      Enum.find(rows, &(&1["scope"] == "terminal" and &1["key_or_record"] == "panel"))
    end

    assert %{"status" => "same", "now" => "compact"} = terminal_row.(%{"panel" => "compact"})
    assert %{"status" => "change", "now" => "full"} = terminal_row.(%{"panel" => "full"})
    assert %{"status" => "change", "now" => nil} = terminal_row.(%{})
  end

  test "export then import on a fresh database gives the same values", fixture do
    path = Path.join(fixture.dir, "roundtrip.json")
    assert {:ok, _} = export!(fixture, path)
    before = global_values(ctx(fixture))

    # A fresh database: the second fixture Repo replaces the first.
    stop_supervised!(Repo)
    %{dir: fresh} = C74S1.repo!("c74-s1-fresh")
    project = C74S1.project!(fresh, "ailogic")
    fresh_ctx = C74S1.context(%{ailogic: project, conversation: nil})

    preview =
      C74S1.command("import.preview", target: %{"path" => path})

    assert {:task, spec, _} = Settings.command(preview, fresh_ctx)
    assert spec.holds_secrets?
    assert {:ok, %{"rows" => rows, "_document" => _} = result} = run(spec)
    assert rows != [] and length(rows) <= 2_000
    assert Enum.all?(rows, &(&1["status"] in ~w(change same invalid secret_skipped)))

    assert Enum.any?(rows, fn row ->
             row["status"] == "secret_skipped" and row["message"] == "paste the key after import"
           end)

    refute Enum.any?(rows, &(&1["status"] == "invalid" and &1["scope"] == "global")),
           inspect(Enum.filter(rows, &(&1["status"] == "invalid")))

    ids = for row <- rows, row["status"] == "change", do: row["id"]
    entry = %{state: "done", result: result}

    apply =
      C74S1.command("import.apply", attributes: %{"preview_id" => "p1", "rows" => ids})

    apply_ctx = %{fresh_ctx | task_results: %{{"import.preview", "p1"} => entry}}
    assert {:task, %TaskSpec{cancellable?: false} = spec, _} = Settings.command(apply, apply_ctx)
    assert {:ok, %{"rows" => results, "terminal" => terminal}} = run(spec)

    refute Enum.any?(results, &(&1["status"] in ["rejected", "conflict"])),
           inspect(Enum.filter(results, &(&1["status"] in ["rejected", "conflict"])))

    assert terminal == %{"panel" => "compact"}
    Cache.clear()
    assert global_values(fresh_ctx) == before

    assert Enum.map(Providers.list(), & &1.name) |> Enum.sort() == ["DeepSeek", "Ollama"]
    assert Enum.all?(Providers.list(), &(&1.api_key in [nil, ""]))
    assert [%{name: "github", env: env}] = MCP.list()
    assert env == %{}
    # Without its key the imported search provider waits, off, for a paste.
    assert %{enabled: false} = Search.get("tavily")

    assert Enum.any?(results, fn r ->
             r["message"] == "paste the key after import, then turn it on"
           end)

    # A preview that is gone.
    assert {:error, %{code: :not_found}} = Settings.command(apply, fresh_ctx)
  end

  test "a model value naming a provider of this database imports without the records", fixture do
    # Found in the sandbox (cli74 F28): `ncode config export` leaves the records out
    # by default, and every model row of its import preview read "invalid" (the known
    # providers were their ids, not their names).
    path = Path.join(fixture.dir, "no-records.json")
    assert {:ok, _} = export!(fixture, path, %{"scopes" => ~w(global terminal project)})
    refute File.read!(path) |> Jason.decode!() |> Map.has_key?("providers")

    preview = C74S1.command("import.preview", target: %{"path" => path})
    assert {:task, spec, _} = Settings.command(preview, ctx(fixture))
    assert {:ok, %{"rows" => rows}} = run(spec)

    models = Enum.filter(rows, &String.starts_with?(&1["key_or_record"] || "", "models."))
    assert models != []

    for row <- models, row["after"] != nil do
      assert row["status"] == "same", inspect(row)
    end
  end

  test "a file carrying a secret is refused with the words", fixture do
    path = Path.join(fixture.dir, "secret.json")

    File.write!(
      path,
      Jason.encode!(%{
        "format" => "swarmcode-settings",
        "version" => 1,
        "providers" => [%{"name" => "DeepSeek", "api_key" => "sk-live-000000000000"}]
      })
    )

    assert {:task, spec, _} =
             Settings.command(
               C74S1.command("import.preview", target: %{"path" => path}),
               ctx(fixture)
             )

    assert {:error,
            "the file contains a secret for providers.DeepSeek.api_key; secrets are pasted, not imported"} =
             run(spec)

    newer = Path.join(fixture.dir, "newer.json")
    File.write!(newer, Jason.encode!(%{"format" => "swarmcode-settings", "version" => 2}))
    assert {:error, "made by a newer ncode (version 2)"} = Transfer.read_document(newer)

    other = Path.join(fixture.dir, "other.json")
    File.write!(other, ~s({"hello": 1}))
    assert {:error, "not an ncode settings file"} = Transfer.read_document(other)
  end

  # ncode rename (lane A): export keeps writing "swarmcode-settings" so an older
  # swarmcode can import the file; import takes both names, and a newer version
  # of either is refused the same way.
  test "import accepts both format names", fixture do
    for format <- ["swarmcode-settings", "ncode-settings"] do
      path = Path.join(fixture.dir, "#{format}.json")
      File.write!(path, Jason.encode!(%{"format" => format, "version" => 1, "scopes" => []}))
      assert {:ok, %{"format" => ^format}} = Transfer.read_document(path)

      newer = Path.join(fixture.dir, "#{format}-v2.json")
      File.write!(newer, Jason.encode!(%{"format" => format, "version" => 2}))
      assert {:error, "made by a newer ncode (version 2)"} = Transfer.read_document(newer)
    end

    other = Path.join(fixture.dir, "other-format.json")
    File.write!(other, Jason.encode!(%{"format" => "ncode", "version" => 1}))
    assert {:error, "not an ncode settings file"} = Transfer.read_document(other)
    # Export still writes the old name: "exports with mode 0600…" pins it above.
  end

  ## ------------------------------------------- secrets outside env and headers

  defp mcp!(attrs) do
    {:ok, server} =
      MCP.create(Map.merge(%{transport: "stdio", command: "npx", enabled: false}, attrs))

    server
  end

  defp write!(fixture, name, fields) do
    path = Path.join(fixture.dir, name)
    base = %{"format" => "swarmcode-settings", "version" => 1}
    File.write!(path, Jason.encode!(Map.merge(base, fields)))
    path
  end

  defp preview!(ctx, path) do
    command = C74S1.command("import.preview", target: %{"path" => path})
    assert {:task, spec, _} = Settings.command(command, ctx)
    assert {:ok, result} = run(spec)
    result
  end

  # Preview the file, tick every change and answer the results by record.
  defp import!(ctx, path) do
    %{"rows" => rows} = result = preview!(ctx, path)
    ids = for row <- rows, row["status"] == "change", do: row["id"]
    command = C74S1.command("import.apply", attributes: %{"preview_id" => "p", "rows" => ids})
    entry = %{state: "done", result: result}
    ctx = %{ctx | task_results: %{{"import.preview", "p"} => entry}}
    assert {:task, spec, _} = Settings.command(command, ctx)
    assert {:ok, %{"rows" => results}} = run(spec)
    names = Map.new(rows, &{&1["id"], &1["key_or_record"]})
    Map.new(results, &{names[&1["id"]], &1})
  end

  defp stored(table), do: Repo.query!("SELECT * FROM #{table} ORDER BY id").rows

  defp server(name), do: Enum.find(MCP.list(), &(&1.name == name))

  @arguments [
    "-y",
    "pkg",
    "--api-key",
    "hunter2",
    "--token=swordfish",
    "-e",
    "DB_PASSWORD=opensesame",
    "postgres://me:letmein@db:5432/x",
    "--port",
    "3000"
  ]
  @secrets ~w(hunter2 swordfish opensesame letmein xyzzy plugh)

  test "the secrets of arguments and addresses stay out of the file", fixture do
    mcp!(%{name: "stdio-keys", args: @arguments})

    mcp!(%{
      name: "http-keys",
      transport: "http",
      command: nil,
      url: "https://h.example/mcp?token=xyzzy&v=1"
    })

    {:ok, _} = Providers.update(fixture.deepseek, %{base_url: "https://me:plugh@gw.example/v1"})
    {:ok, _} = Search.upsert("tavily", %{base_url: "https://gw.example/s?api_key=plugh"})

    path = Path.join(fixture.dir, "keys.json")
    assert {:ok, _} = export!(fixture, path, %{"mcp_plain_values" => true})
    text = File.read!(path)
    for secret <- @secrets, do: refute(text =~ secret, secret)

    document = Jason.decode!(text)
    servers = Map.new(document["mcp_servers"], &{&1["name"], &1})

    assert servers["stdio-keys"]["args"] == [
             "-y",
             "pkg",
             "--api-key",
             "<secret: set>",
             "--token=<secret: set>",
             "-e",
             "DB_PASSWORD=<secret: set>",
             "postgres://me:<secret: set>@db:5432/x",
             "--port",
             "3000"
           ]

    assert servers["http-keys"]["url"] == "https://h.example/mcp?token=<secret: set>&v=1"

    assert %{"base_url" => "https://me:<secret: set>@gw.example/v1"} =
             Enum.find(document["providers"], &(&1["name"] == "DeepSeek"))

    assert %{"base_url" => "https://gw.example/s?api_key=<secret: set>"} =
             Enum.find(document["search_providers"], &(&1["kind"] == "tavily"))
  end

  test "no part of a secret with a quote, a blank or a separator in it is in the file", fixture do
    arguments = [
      ~s({"Authorization":\n "Basic one-tail==",\n "x-api-key":\r\n "two-tail"}),
      ~S(exec pkg --token "ab\"tail" --port 123),
      ~S(exec pkg --token ab\ tail --port 123),
      ~S(exec pkg --opts "{\"password\":\"ab\\\"tail\"}" -v),
      ~S(Data Source=db;Password="ab""c;tail";Encrypt=true),
      ~S(env API_KEY="${API_KEY:-tail}" command),
      "root:#{String.duplicate("tail", 100)}@tcp(db:3306)/shop"
    ]

    mcp!(%{name: "tails", args: arguments})
    path = Path.join(fixture.dir, "tails.json")
    assert {:ok, _} = export!(fixture, path)
    text = File.read!(path)
    refute text =~ "tail\\"
    refute text =~ "tailtail"

    file = Enum.find(Jason.decode!(text)["mcp_servers"], &(&1["name"] == "tails"))
    assert Enum.uniq(file["args"]) == ["<secret: set>"]

    # The setup it came from fills every place again.
    before = stored("mcp_servers")
    assert %{} = import!(ctx(fixture), path)
    assert stored("mcp_servers") == before
    assert server("tails").args == arguments
  end

  test "importing the file it came from changes nothing that is saved", fixture do
    mcp!(%{name: "stdio-keys", args: @arguments})
    mcp!(%{name: "of-project", args: ["--key", "abc123"], project_id: fixture.ailogic.id})

    mcp!(%{
      name: "http-keys",
      transport: "http",
      command: nil,
      url: "https://h.example/mcp?token=xyzzy&v=1"
    })

    {:ok, _} = Providers.update(fixture.deepseek, %{base_url: "https://me:plugh@gw.example/v1"})
    {:ok, _} = Search.upsert("tavily", %{base_url: "https://gw.example/s?api_key=plugh"})
    path = Path.join(fixture.dir, "same.json")

    for attributes <- [%{}, %{"mcp_plain_values" => true}] do
      assert {:ok, _} = export!(fixture, path, Map.put(attributes, "overwrite", true))
      before = Enum.map(~w(mcp_servers providers search_providers settings), &stored/1)
      results = import!(ctx(fixture), path)
      refute Enum.any?(Map.values(results), &(&1["status"] == "rejected"))
      assert Enum.map(~w(mcp_servers providers search_providers settings), &stored/1) == before
    end

    # A change beside a hidden value is applied, and the value stays.
    document = path |> File.read!() |> Jason.decode!()

    edited =
      Enum.map(document["mcp_servers"], fn
        %{"name" => "stdio-keys"} = s -> Map.put(s, "command", "bunx")
        %{"name" => "http-keys"} = s -> Map.put(s, "disabled_tools", ["x"])
        s -> s
      end)

    path = write!(fixture, "edited.json", %{"mcp_servers" => edited})
    assert %{"mcp:stdio-keys" => %{"status" => "accepted"}} = import!(ctx(fixture), path)
    assert %{command: "bunx", args: @arguments} = server("stdio-keys")

    assert %{disabled_tools: ["x"], url: "https://h.example/mcp?token=xyzzy&v=1"} =
             server("http-keys")
  end

  test "a hidden argument finds its value by its flag when the saved ones moved", fixture do
    mcp!(%{
      name: "moved",
      args: ["--token", "tok-1", "pkg", "--api-key", "key-1", "serve", "ghp_abcdef12", "--port"]
    })

    args = [
      "pkg",
      "--api-key",
      "<secret: set>",
      "--verbose",
      "serve",
      "<secret: set>",
      "--port",
      "--token",
      "<secret: set>"
    ]

    path = write!(fixture, "moved.json", %{"mcp_servers" => [record("moved", args)]})

    assert %{"mcp:moved" => %{"status" => "accepted", "message" => nil}} =
             import!(ctx(fixture), path)

    assert server("moved").args ==
             ~w(pkg --api-key key-1 --verbose serve ghp_abcdef12 --port --token tok-1)
  end

  test "two hidden places of one name are filled in order only when none is missing", fixture do
    mcp!(%{name: "twice", args: ["--token", "one-1", "--token", "two-2"]})
    mark = "<secret: set>"
    both = record("twice", ["--token", mark, "--token", mark, "--port", "1"])
    path = write!(fixture, "both.json", %{"mcp_servers" => [both]})
    assert %{"mcp:twice" => %{"status" => "accepted"}} = import!(ctx(fixture), path)
    assert server("twice").args == ~w(--token one-1 --token two-2 --port 1)

    one = record("twice", ["--token", mark, "--port", "2"])
    path = write!(fixture, "one.json", %{"mcp_servers" => [one]})
    assert %{"mcp:twice" => %{"status" => "rejected"}} = import!(ctx(fixture), path)
    assert server("twice").args == ~w(--token one-1 --token two-2 --port 1)
  end

  test "a saved secret is never lost for a place the file hides", fixture do
    mcp!(%{name: "other", args: ["pkg", "--key", "abc123"], enabled: false})
    before = stored("mcp_servers")
    file = record("other", ["pkg", "--api-key", "<secret: set>"])
    path = write!(fixture, "other.json", %{"mcp_servers" => [file]})

    assert %{"mcp:other" => %{"status" => "rejected", "message" => message}} =
             import!(ctx(fixture), path)

    assert message =~ "nothing was changed"
    assert message =~ "--api-key"
    assert stored("mcp_servers") == before
  end

  test "a new server with a hidden place arrives turned off and says what to paste", fixture do
    args = ["pkg", "--api-key", "<secret: set>", "TOKEN=<secret: set>", "--port", "3000"]

    http =
      Map.merge(record("web", []), %{
        "transport" => "http",
        "command" => nil,
        "url" => "https://h.example/mcp?token=<secret: set>"
      })

    # They are on in the file.
    servers = Enum.map([record("fresh", args), http], &Map.put(&1, "enabled", true))
    path = write!(fixture, "new.json", %{"mcp_servers" => servers})
    rows = preview!(ctx(fixture), path)["rows"]

    assert Enum.sort(for r <- rows, r["status"] == "secret_skipped", do: r["key_or_record"]) ==
             ["mcp:fresh.args.--api-key", "mcp:fresh.args.TOKEN", "mcp:web.url"]

    for _again <- 1..2 do
      results = import!(ctx(fixture), path)

      assert %{
               "status" => "accepted",
               "message" => "paste --api-key, TOKEN after import, then turn it on"
             } = results["mcp:fresh"]

      assert %{"message" => "paste url after import, then turn it on"} = results["mcp:web"]
      assert %{enabled: false} = fresh = server("fresh")
      assert fresh.args == ["pkg", "TOKEN=", "--port", "3000"]
      assert %{enabled: false, url: "https://h.example/mcp?token="} = server("web")
    end

    refute inspect(stored("mcp_servers")) =~ "<secret"
  end

  test "importing a file again does not turn on what it left turned off", fixture do
    mark = "<secret: set>"
    # A server that is turned on by mistake ends at once.
    on =
      &Map.merge(
        record(&1, []),
        Map.merge(%{"command" => "/usr/bin/false", "enabled" => true}, &2)
      )

    servers = [
      on.("env", %{"env" => %{"API_KEY" => mark}}),
      on.("web", %{
        "transport" => "http",
        "command" => nil,
        "url" => "http://127.0.0.1:1/mcp",
        "headers" => %{"X-Api-Key" => mark}
      }),
      on.("tools", %{"scope" => "project"}),
      on.("both", %{"scope" => "project", "env" => %{"API_KEY" => mark}})
    ]

    path = write!(fixture, "again.json", %{"mcp_servers" => servers})

    for time <- 1..2 do
      results = import!(ctx(fixture), path)
      for name <- ~w(env web tools both), do: assert(server(name).enabled == false, name)

      assert results["mcp:env"]["message"] == "paste API_KEY after import, then turn it on"
      assert results["mcp:web"]["message"] == "paste X-Api-Key after import, then turn it on"

      assert results["mcp:tools"]["message"] ==
               if(time == 1,
                 do: "a project's server: added to this project, turned off",
                 else: "a project's server: it stays turned off"
               )

      assert results["mcp:both"]["message"] =~ "paste API_KEY after import, then turn it on"
    end
  end

  test "a provider's hidden address keeps the saved one or is left open", fixture do
    {:ok, _} = Providers.update(fixture.deepseek, %{base_url: "https://me:plugh@gw.example/v1"})

    provider = fn name, url ->
      %{"name" => name, "kind" => "openai_compatible", "base_url" => url, "models" => ["m"]}
    end

    path =
      write!(fixture, "providers.json", %{
        "providers" => [
          provider.("DeepSeek", "https://me:<secret: set>@gw.example/v1"),
          provider.("New", "https://me:<secret: set>@gw.example/v1")
        ],
        "search_providers" => [
          %{
            "kind" => "jina",
            "enabled" => true,
            "base_url" => "https://x.example?key=<secret: set>"
          }
        ]
      })

    results = import!(ctx(fixture), path)
    assert %{"status" => "accepted", "message" => nil} = results["provider:DeepSeek"]
    assert %{"message" => "paste base_url after import"} = results["provider:New"]
    assert %{"message" => "paste base_url after import, then turn it on"} = results["search:jina"]
    urls = Map.new(Providers.list(), &{&1.name, &1.base_url})
    assert urls["DeepSeek"] == "https://me:plugh@gw.example/v1"
    assert urls["New"] == "https://me:@gw.example/v1"
    assert %{enabled: false, base_url: "https://x.example?key="} = Search.get("jina")
  end

  test "a file written before arguments were hidden still imports, and its rows do not show them",
       fixture do
    path = write!(fixture, "old.json", %{"mcp_servers" => [record("old", @arguments)]})
    result = preview!(ctx(fixture), path)
    shown = Jason.encode!(result["rows"])
    for secret <- @secrets, do: refute(shown =~ secret, secret)

    assert %{"mcp:old" => %{"status" => "accepted", "message" => nil}} =
             import!(ctx(fixture), path)

    assert %{args: @arguments} = server("old")
    # The same again is nothing to import; another key is.
    assert import!(ctx(fixture), path) == %{}
    other = List.replace_at(@arguments, 3, "hunter3")
    path = write!(fixture, "old2.json", %{"mcp_servers" => [record("old", other)]})
    assert %{"mcp:old" => %{"status" => "accepted"}} = import!(ctx(fixture), path)
    assert server("old").args == other
  end

  ## ----------------------------------------------------------- project servers

  test "the export holds the global servers and those of this project only", fixture do
    other = C74S1.project!(fixture.dir, "elsewhere")
    mcp!(%{name: "mine", project_id: fixture.ailogic.id})
    mcp!(%{name: "theirs", project_id: other.id})
    path = Path.join(fixture.dir, "scopes.json")
    assert {:ok, _} = export!(fixture, path)
    servers = Jason.decode!(File.read!(path))["mcp_servers"]

    assert Enum.map(servers, &{&1["name"], &1["scope"]}) == [
             {"github", "global"},
             {"mine", "project"}
           ]

    assert [%{"name" => "github"}] =
             Transfer.document(["mcp"], %{}, false, ctx(ailogic: nil))["mcp_servers"]
  end

  test "a project's server is added to this project, turned off", fixture do
    file = Map.merge(record("tools", ["pkg"]), %{"scope" => "project", "enabled" => true})
    path = write!(fixture, "project.json", %{"mcp_servers" => [file]})

    assert %{"mcp:tools" => %{"status" => "accepted", "message" => message}} =
             import!(ctx(fixture), path)

    assert message == "a project's server: added to this project, turned off"
    assert %{enabled: false, project_id: project_id} = server("tools")
    assert project_id == fixture.ailogic.id

    # Without a project there is nowhere to add it, and it never becomes a global one.
    {:ok, _} = MCP.delete(server("tools"))

    assert [%{"status" => "invalid", "message" => "a project's server: import it" <> _}] =
             preview!(ctx(ailogic: nil), path)["rows"]
  end

  test "a name that another scope uses is refused, with the advice to rename it", fixture do
    other = C74S1.project!(fixture.dir, "elsewhere")
    mcp!(%{name: "theirs", project_id: other.id, args: ["keep"]})
    mcp!(%{name: "mine", project_id: fixture.ailogic.id, args: ["keep"]})
    before = stored("mcp_servers")

    file = [
      record("theirs", ["x"]),
      Map.put(record("theirs", ["y"]), "scope", "project"),
      record("mine", ["x"]),
      Map.put(record("github", ["x"]), "scope", "project")
    ]

    path = write!(fixture, "names.json", %{"mcp_servers" => file})
    rows = preview!(ctx(fixture), path)["rows"]

    assert Enum.map(rows, &{&1["status"], &1["now"], &1["message"]}) == [
             {"invalid", nil, "a server of another project has this name; rename one of the two"},
             {"invalid", nil, "a server of another project has this name; rename one of the two"},
             {"invalid", nil, "a server of this project has this name; rename one of the two"},
             {"invalid", nil, "a global server has this name; rename one of the two"}
           ]

    assert stored("mcp_servers") == before

    # The name was taken between the preview and the import.
    path = write!(fixture, "late.json", %{"mcp_servers" => [record("late", ["x"])]})
    result = preview!(ctx(fixture), path)
    mcp!(%{name: "late", project_id: other.id, args: ["keep"]})
    ids = for row <- result["rows"], do: row["id"]
    command = C74S1.command("import.apply", attributes: %{"preview_id" => "p", "rows" => ids})
    entry = %{state: "done", result: result}

    assert {:task, spec, _} =
             Settings.command(command, %{
               ctx(fixture)
               | task_results: %{{"import.preview", "p"} => entry}
             })

    assert {:ok, %{"rows" => [%{"status" => "rejected", "message" => message}]}} = run(spec)
    assert message =~ "rename one of the two"
    assert server("late").args == ["keep"]
  end

  ## ------------------------------------------------------------------- scalars

  test "one refused value does not hold back the others", fixture do
    path =
      write!(fixture, "scalars.json", %{
        # The provider's row is in the file, but it is not imported.
        "providers" => [%{"name" => "Gone", "base_url" => "https://gone.example"}],
        "global" => %{
          "limits.max_concurrent_agents" => 9,
          "models.chat" => %{"provider" => "Gone", "model" => "m"},
          "research.max_live" => 3
        }
      })

    ctx = ctx(fixture)
    %{"rows" => rows} = result = preview!(ctx, path)
    scalars = Enum.filter(rows, &(&1["scope"] == "global"))
    assert Enum.map(scalars, & &1["status"]) == ~w(change change change)
    ids = Enum.map(scalars, & &1["id"])
    # A second one is refused for another reason: it was changed since the preview.
    {:ok, _} = SwarmCode.Domain.Settings.update(%{research_max_live: 5})
    Cache.clear()
    entry = %{state: "done", result: result}
    command = C74S1.command("import.apply", attributes: %{"preview_id" => "p", "rows" => ids})
    ctx = %{ctx | task_results: %{{"import.preview", "p"} => entry}}
    assert {:task, spec, _} = Settings.command(command, ctx)
    assert {:ok, %{"rows" => results, "counts" => counts}} = run(spec)

    assert Enum.sort(Enum.map(results, & &1["id"])) == Enum.sort(ids)
    # What there is to read comes first.
    assert List.last(results)["message"] == nil
    names = Map.new(scalars, &{&1["id"], &1["key_or_record"]})
    by_key = Map.new(results, &{names[&1["id"]], &1})
    assert %{"status" => "accepted"} = by_key["limits.max_concurrent_agents"]
    assert %{"status" => "rejected", "message" => words} = by_key["models.chat"]
    assert is_binary(words)
    assert %{"status" => "conflict"} = by_key["research.max_live"]
    assert counts == %{"accepted" => 1, "rejected" => 1, "conflict" => 1}
    Cache.clear()
    assert SwarmCode.Domain.Settings.get().max_concurrent_agents == 9
    assert SwarmCode.Domain.Settings.get().research_max_live == 5
  end

  # A server's record as a file has it.
  defp record(name, args) do
    %{
      "name" => name,
      "transport" => "stdio",
      "command" => "npx",
      "args" => args,
      "env" => %{},
      "url" => nil,
      "headers" => %{},
      "enabled" => false,
      "scope" => "global",
      "disabled_tools" => []
    }
  end

  test "doctor lists its checks and reports a research root that cannot be made", fixture do
    blocker = Path.join(fixture.dir, "a-file")
    File.write!(blocker, "x")
    Application.put_env(:swarm_code_daemon, :research_root, Path.join(blocker, "research"))

    assert {:task, spec, _} = Settings.command(C74S1.command("doctor"), ctx(fixture))
    assert {:ok, %{"rows" => rows}} = run(spec)
    by_id = Map.new(rows, &{&1["id"], &1})

    assert %{"ok" => true} = by_id["database"]
    assert %{"ok" => false, "message" => message} = by_id["research_root"]
    assert message =~ "cannot be made"
    assert %{"ok" => true} = by_id["provider:DeepSeek"]
    assert %{"ok" => true} = by_id["provider:Ollama"]
    assert %{"ok" => true} = by_id["search"]
    assert %{"ok" => true} = by_id["project_file"]
    refute Jason.encode!(rows) =~ C74S1.canary()
    assert Doctor.cache_reads("doctor") == [{"provider.test", :all}]
  end
end
