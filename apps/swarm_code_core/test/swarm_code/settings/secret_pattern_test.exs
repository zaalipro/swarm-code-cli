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
      "password=f host=g"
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
