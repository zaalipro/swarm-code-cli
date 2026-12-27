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

    test "a longer text whole when it holds a secret" do
      for text <- [
            ~s({"apiKey":"abc def","port":3000}),
            ~S({\"apiKey\":\"abc\",\"port\":3000}),
            ~s({"command":"npx pkg","header":"Proxy-Authorization: hunter2"}),
            ~s({"env":[{"name":"API_KEY","value":"hunter2"}]}),
            "export API_KEY='a b' && npx pkg --port 3000",
            "npx pkg --token abc --port 3000",
            "npx pkg --use-token --verbose --api-key hunter2 -k -v",
            "npx pkg --opts token=abc,region=eu, and more",
            "npx pkg --opts password=${A},apikey=hunter2",
            "bash -lc 'npx pkg --token hunter2'",
            ~S(sh -c "npx pkg --token \"ab cd\" -v"),
            ~s(docker run -e "DB_PASSWORD=ab cd&ef" img),
            "docker run --env=GITHUB_TOKEN=abc img",
            "curl -H 'X: Bearer abcdef12'",
            "curl -H 'Cookie: a=b; id=hunter2' https://h.example",
            "npx mcp-remote https://h.example/sse --header 'Authorization: Basic aHVudGVyMg=='",
            "mcp https://me:hunter2@h.example/x -v",
            "mcp 'https://me:hunter 2@h.example/x' -v",
            "npx pkg ghp_abcdef",
            ~s({"args":["--token","hunter2"]}),
            ~s({"API Key":"hunter2"}),
            "docker run -e 'DB_PASSWORD=;hunter2' img",
            "'root:hunter2@tcp(127.0.0.1:3306)/shop'"
          ],
          do: assert(arg(text) == @mark, text)

      # The name before it stays.
      assert arg("--env=OPTS=--token abc -v") == "--env=OPTS=" <> @mark
      assert arg("--dsn=Server=db;Password=abc") == "--dsn=Server=" <> @mark
      assert arg("PASSWORD=ab;c=d") == "PASSWORD=" <> @mark
      assert arg("X: Bearer ${A:-hunter2}") == "X: " <> @mark
    end

    test "a secret with a quote, a blank, a separator or a line break in it" do
      for value <- [
            ~S("ab\"tail"),
            ~S(ab\ tail),
            ~S(ab\"c\'tail),
            ~S(ab\&c\;tail),
            ~S('ab'\''c tail'),
            ~S('ab'"'"'c tail'),
            ~S("ab"'c tail'),
            ~S(ab"c tail"),
            ~S("ab"tail),
            ~S("ab""c;tail"),
            ~S('ab''c;tail'),
            "{a}};tail}",
            "\"a;b=c&tail\"",
            "a,b{c}[d]tail",
            "a|b<c>tail",
            "\n  \"tail\"",
            "\r\n\"tail\"",
            "${KEY:-tail}",
            "${KEY-tail}",
            "${KEY:=a tail}",
            ~S(";tail"),
            ~S(' tail'),
            ~S(\;tail),
            ~S(\ tail),
            "#tail=x",
            ~S(,\"tail),
            ~S(''\'';tail'),
            ~S("""; tail"),
            "{}};tail}",
            "Bearer tail",
            "Basic dGVzdA==tail"
          ],
          text <- [
            "exec pkg --token V --port 123",
            "env API_KEY=V npx pkg",
            "sh -c 'env API_KEY=V npx pkg'",
            "curl -H Authorization: V https://h.example",
            "Server=db;Uid=sa;Pwd=V;Encrypt=true",
            "Driver={ODBC Driver 17};Server=db;Password=V",
            "host=db password=V dbname=x",
            "jdbc:sqlserver://db:1433;user=sa;password=V;encrypt=true",
            ~s({"password":V,"port":1}),
            ~s({"conn":"Server=db;Password=V;Encrypt=true"}),
            ~S({\"password\" : V}),
            "API_KEY=V",
            "--api-key=V"
          ] do
        masked = arg(String.replace(text, "V", value))
        refute masked =~ "tail", String.replace(text, "V", value)
        assert masked =~ @mark
        assert arg(masked) == masked
      end
    end

    test "the text that a variable falls back to" do
      for sign <- [":-", "-", ":=", "=", ":+", "+"] do
        assert args(["--token", "${X#{sign}tail}"]) == ["--token", @mark]
        assert arg("npx pkg --x ${API_KEY#{sign}tail} -v") == @mark
        assert arg("${API_KEY#{sign}tail}") == @mark
      end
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

  test "mask_args/1 hides an address without a scheme whole when it has a password" do
    for rest <- [
          "tcp(127.0.0.1:3306)/shop",
          "unix(/tmp/mysql.sock)/shop?parseTime=true",
          "/shop",
          "db.example:3306/shop",
          "proxy.example:8080",
          "[::1]:3306/shop"
        ],
        password <- ["hunter2", "a/b", "a@b:c", "a'b,c", String.duplicate("x", 5_000)] do
      login = "root:#{password}@#{rest}"
      assert args(["--dsn", login]) == ["--dsn", @mark]
      assert arg("--dsn=" <> login) == "--dsn=" <> @mark
      assert arg("mcp --dsn '#{login}' -v") == @mark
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
      [~s({"use_token":true,"tokens":[],"token_file":"/run/token","max_tokens":100})],
      ["--key-column", "user_id", "--key-field=user_id", "--token-column", "Tok_1"],
      ["--key-map", "Ctrl+A=SelectAll", "--key-bindings", "j=Down", "--key-separator", "::"],
      ["npx pkg --key-column user_id --key-map Ctrl+A=SelectAll", "npx pkg --use-token -v"],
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

  test "an argument of any length takes no time" do
    for part <-
          ["a", "a-", "a=", "a:", "a=b ", "a=b;", "'a:b' ", "a:b@", "--", ~S(\"), "https://"] ++
            ["key:/", "key=1 ", "--key 1 ", "--token ", "monkey=", "token=${A} ", "x@y "],
        size <- [16_384, 200_000] do
      text = part |> String.duplicate(div(size, byte_size(part)))
      {microseconds, [masked]} = :timer.tc(fn -> args([text]) end)
      assert microseconds < 2_000_000, part
      if size > 16_384, do: assert(masked == @mark)
    end

    # What is that long is a program, and is hidden unread.
    assert args(["-c", String.duplicate("x ", 9_000)]) == ["-c", @mark]
  end

  test "secret_flag?/1 says whether a flag's next argument is a secret" do
    for flag <- ~w(--api-key -k --token), do: assert(SecretPattern.secret_flag?(flag))

    for other <- ["--port", "api-key", "--api-key=x", "--max-token-count", "-v", nil],
        do: refute(SecretPattern.secret_flag?(other))
  end
end
