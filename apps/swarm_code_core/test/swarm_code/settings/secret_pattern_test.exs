defmodule SwarmCode.Settings.SecretPatternTest do
  @moduledoc """
  What an exported settings file hides in the arguments and the address of a
  server, and what it leaves as it is: a file that hides too much cannot be
  imported anywhere else.
  """
  use ExUnit.Case, async: true

  alias SwarmCode.Settings.SecretPattern

  @mark "<secret: set>"
  # Mixed letters and digits, as a random key has them.
  @random "Zk3fQ9xLm2Rt7VbN4cWp8YsD"

  defp args(list), do: SecretPattern.mask_args(list)
  defp arg(text), do: [text] |> SecretPattern.mask_args() |> hd()
  defp url(text), do: SecretPattern.mask_url(text)

  describe "mask_args/1 hides" do
    test "the value after a flag that names a secret" do
      for flag <- ~w(--api-key --apiKey --api_key --token --auth-token --access-token --password
                     --client-secret --secret-key --tavily-key --key -k --pat --passphrase
                     --db-pass --token-prod --bearer -token) do
        assert args(["pkg", flag, "hunter2", "--port", "3000"]) ==
                 ["pkg", flag, @mark, "--port", "3000"],
               flag
      end

      # A key can begin with a dash; the next flag is not one.
      assert args(["--token", "-9fQabcDEF", "x"]) == ["--token", @mark, "x"]
      assert args(["--use-token", "--verbose"]) == ["--use-token", "--verbose"]
      assert args(["--use-token", "-verbose"]) == ["--use-token", "-verbose"]
      assert args(["--token", "-v"]) == ["--token", "-v"]
    end

    test "the value in one argument with its name" do
      assert arg("--api-key=hunter2") == "--api-key=" <> @mark
      assert arg("GITHUB_TOKEN=abc") == "GITHUB_TOKEN=" <> @mark
      assert arg("-eGITHUB_TOKEN=abc") == "-eGITHUB_TOKEN=" <> @mark
      assert arg("--env=GITHUB_TOKEN=abc") == "--env=GITHUB_TOKEN=" <> @mark
      assert arg("AWS_SECRET_ACCESS_KEY=a/b+c==") == "AWS_SECRET_ACCESS_KEY=" <> @mark
      assert arg("PASSWORD=a b;c&d") == "PASSWORD=" <> @mark
      assert arg("Authorization: Bearer abc.def") == "Authorization: " <> @mark
      assert arg("X-Api-Key:abc") == "X-Api-Key:" <> @mark

      assert args(["-e", "SLACK_TOKEN=abc", "-e", "LOG=debug"]) ==
               ["-e", "SLACK_TOKEN=" <> @mark, "-e", "LOG=debug"]
    end

    test "a value inside a longer text" do
      assert arg(~s({"apiKey":"abc def","port":3000})) ==
               ~s({"apiKey":"#{@mark}","port":3000})

      assert arg(~S({\"apiKey\":\"abc\",\"port\":3000})) ==
               ~s({\\"apiKey\\":\\"#{@mark}\\",\\"port\\":3000})

      assert arg("Server=db;User Id=sa;Password=abc;Encrypt=true") ==
               "Server=db;User Id=sa;Password=#{@mark};Encrypt=true"

      assert arg("host=db password=abc dbname=x") == "host=db password=#{@mark} dbname=x"

      assert arg("export API_KEY='a b' && npx pkg --token abc --port 3000") ==
               "export API_KEY='#{@mark}' && npx pkg --token #{@mark} --port 3000"

      assert arg("curl -H 'X: Bearer abcdef12'") == "curl -H 'X: Bearer #{@mark}'"
    end

    test "the whole value of a header inside a longer text" do
      for {before, behind} <- [
            {"curl -H 'Authorization: ", "'"},
            {"npx mcp-remote https://h.example/sse --header 'Authorization: ", "' --debug"},
            {~s(npx mcp-remote https://h.example/sse --header "Authorization: ), ~s(" --debug)},
            {~s(npx pkg --header="Authorization: ), ~s(")},
            {~S(sh -c "npx pkg -H \"Authorization: ), ~S(\" -v")},
            {~s({"command":"npx pkg","header":"Proxy-Authorization: ), ~s("})},
            {"--header 'Authorization: ", "'"},
            {"'Authorization: ", "'"}
          ],
          value <- ["Bearer #{@random}", "Basic aHVudGVyMg==", "Api-Key hunter2", "hunter2"] do
        assert arg(before <> value <> behind) == before <> @mark <> behind
      end

      assert args(["-H", "'Authorization: Basic aHVudGVyMg=='"]) ==
               ["-H", "'Authorization: #{@mark}'"]

      assert arg("curl -H 'Cookie: a=b; id=hunter2' https://h.example") ==
               "curl -H 'Cookie: #{@mark}' https://h.example"

      # Without quotes the word after the name belongs to the key.
      assert arg("--header Authorization: Bearer hunter2 --port 3000") ==
               "--header Authorization: #{@mark} --port 3000"

      assert arg("npx pkg --auth-token Bearer hunter2 -v") == "npx pkg --auth-token #{@mark} -v"

      assert arg("--header Authorization: basic aHVudGVyMg==") ==
               "--header Authorization: #{@mark}"
    end

    test "a value of a longer text up to where it ends" do
      assert arg(~s(docker run -e "DB_PASSWORD=ab cd&ef" img)) ==
               ~s(docker run -e "DB_PASSWORD=#{@mark}" img)

      assert arg("docker run --env=GITHUB_TOKEN=abc img") ==
               "docker run --env=GITHUB_TOKEN=#{@mark} img"

      assert arg(~S(export DB_PASSWORD=a,b{c}[d]\&e && npx pkg)) ==
               "export DB_PASSWORD=#{@mark} && npx pkg"

      assert arg("env DB_PASSWORD={x,y npx pkg") == "env DB_PASSWORD=#{@mark} npx pkg"

      assert arg(~S(sh -c "npx pkg --token \"ab cd\" -v")) ==
               ~s(sh -c "npx pkg --token \\"#{@mark}\\" -v")

      # A flag before the flag is not its value.
      assert arg("npx pkg --use-token --verbose --api-key hunter2 -k -v") ==
               "npx pkg --use-token --verbose --api-key #{@mark} -k -v"

      assert arg("bash -lc 'npx pkg --token hunter2'") == "bash -lc 'npx pkg --token #{@mark}'"

      assert arg("npx pkg --opts token=abc,region=eu, and more") ==
               "npx pkg --opts token=#{@mark},region=eu, and more"
    end

    test "the whole password of a connection string" do
      for password <- [
            "Xy7,Rk9wQ2pL",
            "p&hunter2",
            "a(b)c",
            "a{b}[c]",
            "a|b<c>d",
            ~S(a\b"c),
            "a'b"
          ] do
        for {before, behind} <- [
              {"Server=db,1433;User Id=sa;Password=", ";Encrypt=true"},
              {"Data Source=db;Initial Catalog=my shop;User Id=sa;Pwd=", ";"},
              {"--connection-string=Server=db;User Id=sa;Password=", ""},
              {"jdbc:sqlserver://db:1433;databaseName=x;user=sa;password=", ";encrypt=true"},
              {"jdbc:sqlserver://db:1433;password=", ""},
              {"host=db password=", " dbname=x"}
            ] do
          assert arg(before <> password <> behind) == before <> @mark <> behind
        end
      end

      assert arg(~s(Server=db;Password="a;b=c&d";Encrypt=true)) ==
               ~s(Server=db;Password="#{@mark}";Encrypt=true)

      assert arg("Driver={ODBC Driver 17};Server=db;Uid=sa;Pwd={a;b=c}") ==
               "Driver={ODBC Driver 17};Server=db;Uid=sa;Pwd=#{@mark}"

      assert arg("host=db password='a b=c' dbname=x") == "host=db password='#{@mark}' dbname=x"

      assert arg(~s(npx mssql-mcp --conn "Data Source=db;Password=a&b;Encrypt=true" -v)) ==
               ~s(npx mssql-mcp --conn "Data Source=db;Password=#{@mark};Encrypt=true" -v)

      assert arg(~s({"conn":"Server=db;Password=a&b;Encrypt=true"})) ==
               ~s({"conn":"Server=db;Password=#{@mark};Encrypt=true"})

      # A command is no list of pairs, and what follows a secret name is hidden as before.
      assert arg("A=1;npx pkg --token abc --x=2") == "A=1;npx pkg --token #{@mark} --x=2"
      assert arg("PASSWORD=ab;c=d") == "PASSWORD=" <> @mark
    end

    test "a bare argument that can only be a key" do
      for key <- [
            "sk-ant-api03-abcdef",
            "sk-canary-7Q2X-S1-DO-NOT-SHOW",
            "ghp_abcdef",
            "github_pat_11AB",
            "xoxb-123-456",
            "tvly-abcdef",
            "AKIAIOSFODNN7EXAMPLE",
            "hf_" <> @random,
            "gsk_" <> @random,
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abc-DEF",
            @random <> @random
          ] do
        assert args(["serve", key, "--port"]) == ["serve", @mark, "--port"], key
      end
    end

    test "the secret parts of an address in an argument" do
      assert arg("postgresql://me:hunter2@db:5432/x?sslmode=require") ==
               "postgresql://me:#{@mark}@db:5432/x?sslmode=require"

      assert arg("--url=https://h.example/mcp?api_key=abc&v=1") ==
               "--url=https://h.example/mcp?api_key=#{@mark}&v=1"

      assert args(["mcp-remote", "https://h.example/sse?token=abc", "--header"]) ==
               ["mcp-remote", "https://h.example/sse?token=#{@mark}", "--header"]
    end
  end

  test "mask_args/1 hides the password of an address without a scheme" do
    for rest <- [
          "tcp(127.0.0.1:3306)/shop",
          "unix(/tmp/mysql.sock)/shop?parseTime=true",
          "/shop",
          "db.example:3306/shop",
          "proxy.example:8080",
          "[::1]:3306/shop"
        ],
        password <- ["hunter2", "a/b", "a@b:c", "a'b,c"] do
      masked = "root:#{@mark}@#{rest}"
      assert args(["--dsn", "root:#{password}@#{rest}"]) == ["--dsn", masked]
      assert arg("--dsn=root:#{password}@#{rest}") == "--dsn=" <> masked
      assert arg("mcp --dsn 'root:#{password}@#{rest}' -v") == "mcp --dsn '#{masked}' -v"
    end
  end

  test "mask_args/1 leaves an ordinary argument as it is" do
    ordinary = [
      ["-y", "@modelcontextprotocol/server-github@1.2.3"],
      ["-y", "hf_transfer", "sk-learn-mcp", "--from", "mcp-server-git"],
      ["run", "-i", "--rm", "-p", "3000:3000", "-e", "GITHUB_TOKEN", "ghcr.io/x/y:v1"],
      ["-e", "GOOGLE_APPLICATION_CREDENTIALS=/run/creds.json", "-u", "1000:1000"],
      ["--port", "3000", "--host=0.0.0.0", "--verbose", "--timeout=30"],
      ["--max-tokens", "4096", "--token-limit", "5000", "--tokens=100", "--tokenizer", "cl100k"],
      ["--token-file", "/run/secrets/token", "--api-key-env", "OPENAI_API_KEY"],
      ["--key", "/etc/ssl/me.pem", "--ssl-key", "./key.pem", "--private-key=~/.ssh/id_ed25519"],
      ["-k", "https://localhost:8443/x"],
      ["--no-api-key", "server", "--use-token=true"],
      ["--sort-key", "created_at", "--public-key=abc", "--auth", "bearer"],
      ["--ref", "3f786850e387550fdab836ed7e6dc881de23001b"],
      ["3f786850e387550fdab836ed7e6dc881de23001b"],
      ["ghcr.io/x/y@sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"],
      ["/Users/me/Projects/Some-Long-Folder-Name-2024/src/server.js", "C:\\tools\\mcp.exe"],
      ["--header", "Authorization: Bearer ${API_TOKEN}", "--api-key", "$API_KEY"],
      ["--sheet-id", "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms"],
      ["https://user.example.com:8443/a/b?page=2&sort=name#top", "git@github.com:x/y.git"],
      ["https://raw.example.com/o/r/3f786850e387550fdab836ed7e6dc881de23001b/x.json"],
      ["ssh://git@github.com/x/y", "postgres://app@db/x"],
      ["npm:typescript@5.1.2", "npm:chalk@5/x", "ghcr.io/x/y:v1@sha256:9f86d081884c7d659a2f"],
      ["me@h.example:22", "root:${DB_PASSWORD}@tcp(db:3306)/x", "http://h.example/a:b@c:80/"],
      ["npx mcp-remote https://h.example/sse --header 'Authorization: Bearer ${API_TOKEN}'"],
      ["export TOKEN=${API_TOKEN} && npx pkg", "npx pkg --mount type=bind,source=/x,target=/y"],
      ["Server=db,1433;Password=${DB_PASSWORD};Trusted_Connection=True;", "host=db port=5432"],
      [~s({"use_token":true,"tokens":[],"keys":[{"id":1}],"credentials":{"type":"file"}})],
      [~s({"ports":[1,2]}), ~s(sh -c "npx pkg --url=https://h.example/x")],
      ["Content-Type: application/json", "monkey=banana", "bypass=on", ""]
    ]

    for list <- ordinary, do: assert(args(list) == list)
    assert args([]) == []
  end

  describe "mask_url/1" do
    test "hides a user's password, a token before the @ and a named query value" do
      assert url("https://me:pw@h.example/v1") == "https://me:#{@mark}@h.example/v1"
      assert url("https://me:p/w@h.example/v1") == "https://me:#{@mark}@h.example/v1"
      assert url("redis://:pw@cache:6379") == "redis://:#{@mark}@cache:6379"
      assert url("https://abc123def@h.example/x") == "https://#{@mark}@h.example/x"

      assert url("https://h.example/mcp?key=abc&v=2&access_token=x#token=y") ==
               "https://h.example/mcp?key=#{@mark}&v=2&access_token=#{@mark}#token=#{@mark}"

      assert url("https://h.example/mcp?q=#{@random}") == "https://h.example/mcp?q=#{@mark}"
    end

    test "hides a part of the path that can only be a key" do
      assert url("https://h.example/api/mcp/s/#{@random}/mcp") ==
               "https://h.example/api/mcp/s/#{@mark}/mcp"

      assert url("https://h.example/u/550e8400-e29b-41d4-a716-446655440000/sse") ==
               "https://h.example/u/#{@mark}/sse"

      assert url("https://api.example.org/bot123456:ABC-DEF1234ghIkl-zyx57W2v1u123ew11/x") ==
               "https://api.example.org/#{@mark}/x"
    end

    test "leaves an ordinary address, no address and an unset one" do
      for text <- [
            "https://api.deepseek.com/v1",
            "http://localhost:11434/v1?timeout=30",
            "http://[::1]:8080/mcp",
            "https://h.example/a:b@c",
            "https://h.example:8080/a@b",
            "localhost:3000",
            "",
            nil
          ],
          do: assert(url(text) == text)
    end
  end

  test "a hidden place stays one hidden place when the text is read again" do
    list = [
      "--api-key",
      "a",
      "TOKEN=b",
      "https://u:p@h.example/x?key=c",
      "Authorization: d",
      ~s({"apiKey":"e"}),
      "password=f host=g",
      "curl -H 'Authorization: Basic h' -H \"Cookie: i=j; k=l\"",
      "Server=db;Password=m&n;Encrypt=true",
      "host=db password=o&p dbname=x",
      "root:q@tcp(db:3306)/x"
    ]

    once = args(list)
    refute once == list
    assert args(once) == once
    masked = url("https://u:p@h.example/x?key=c")
    assert url(masked) == masked
    assert SecretPattern.mark() == @mark
  end

  test "a long argument is read in one go" do
    for text <- [
          String.duplicate("a", 200_000),
          String.duplicate("a-", 100_000),
          String.duplicate("a=b ", 50_000),
          String.duplicate("a=b;", 50_000),
          String.duplicate("'a:b' ", 30_000),
          String.duplicate("a:b@", 50_000),
          String.duplicate("--", 100_000),
          String.duplicate(~S(\"), 100_000),
          String.duplicate("https://", 20_000),
          ~s({"token":") <> String.duplicate("x", 200_000) <> ~s("})
        ] do
      {microseconds, [masked]} = :timer.tc(fn -> args([text]) end)
      assert microseconds < 2_000_000, String.slice(text, 0, 10)
      if text =~ "token", do: assert(masked == ~s({"token":"#{@mark}"}))
    end
  end

  test "secret_flag?/1 says whether a flag's next argument is a secret" do
    for flag <- ~w(--api-key -k --token), do: assert(SecretPattern.secret_flag?(flag))

    for other <- ["--port", "api-key", "--api-key=x", "--max-token-count", "-v", nil],
        do: refute(SecretPattern.secret_flag?(other))
  end
end
