defmodule SwarmCode.Settings.SecretPattern do
  @moduledoc """
  What counts as a secret in a name/value pair (pass 74, spec §3.2.5, D6).

  `desktop_secret_kv?/2` is the desktop's `MCP.Server.secrets/1` rule copied by
  value. `secret_kv?/2` is a strict superset of it: it also masks names that
  look like credentials to the shell scrub (`GH_PAT`, `DB_PASSWD`), values that
  start with a known token prefix (`sk_live_`, `ghp_`, `AKIA`) and URLs with a
  `user:password@` part. Masking only changes what the terminal shows, so the
  CLI may be stricter than the desktop.

  `mask_args/1` and `mask_url/1` write `mark/0` over the secrets of a command
  line and of an address, for a settings file that leaves this machine. They
  are narrower than `secret_kv?/2`, because every place they hide has to be
  pasted again on another machine. They hide

    * the value of a name that ends like a credential (`--api-key X`,
      `GITHUB_TOKEN=X`, `Authorization: X`, `"apiKey":"X"`, `-k X`), and of one
      that has such a word in it, unless the value is plainly something else
      (a number, a file, a short word);
    * a value that can only be a key by its shape;
    * the password or token before the `@` of an address, also of one without
      a scheme (`user:password@tcp(host:port)`), and what looks like a key in
      its path and query.

  A longer text (a command for a shell, JSON, a connection string) is read for
  the same names, and its value goes as far as its quotes or its separator.

  They leave a name that says it is about something else (`--token-file`,
  `--api-key-env`, `--max-tokens 4096`), a reference to a variable
  (`${API_KEY}`) and an unnamed hash of a commit or an image. An unnamed value
  without the shape of a key is not recognised.
  """

  @kv_key_source "(authorization|cookie|api[-_ ]?key|apikey|token|secret|password|credential)"
  @kv_value_source "^(sk-[A-Za-z0-9_\\-]{4,}|Bearer\\s+\\S{4,})$"
  @env_name_source "(API_?KEY|_KEY$|SECRET|TOKEN|PASSWORD|PASSWD|CREDENTIAL|_PAT$)"
  # The user may be empty (`redis://:password@host`).
  @userinfo_source "://[^/@\\s:]*:[^/@\\s]+@"

  @token_prefixes ~w(sk_live_ sk_test_ rk_live_ sk-ant- sk-proj- ghp_ gho_ ghu_ ghs_ github_pat_
                     glpat- xoxa- xoxb- xoxp- xoxr- xapp- AKIA ASIA AIza hf_ tvly-)

  # Prefixes that ordinary words have too (`hf_transfer`, `sk-learn`): these
  # need more than the prefix.
  @loose_prefixes ~w(sk- hf_ AKIA ASIA gsk_ ntn_ lin_api_ figd_ sbp_ pplx- xai- npm_)
  @sure_prefixes @token_prefixes -- @loose_prefixes

  @mark "<secret: set>"
  # The mark while a text is read: one byte that no argument can hold.
  @hole <<0>>

  # A name that ends with one of these says what its value is, and it is no secret.
  @about ~w(file files path dir directory folder env var variable name names id ids limit limits
            count counts budget size length len type kind format url uri endpoint host issuer
            audience scope scopes ttl timeout expiry expires seconds ms prefix suffix header mode
            provider algorithm alg jar store manager cache usage window)
  # What goes before `key` when it is no secret one.
  @open_keys ~w(public publishable primary foreign sort partition group)
  # Every name of a secret has one of these in it, or is `-k`.
  @named "(?i:token|secret|pass|authorization|basic.?auth|bearer|jwt|sig|key|pat|pwd|credential|cookie)"

  # What can stand between the name of a header and its key.
  @scheme "(?:(?i:bearer|basic|digest|token|api-?key)[ \\t]+(?!--|-[A-Za-z]\\s))?"

  @doc "The desktop's name rule (caseless)."
  @spec kv_key_regex() :: Regex.t()
  def kv_key_regex, do: Regex.compile!(@kv_key_source, "i")

  @doc "The desktop's value rule (caseless)."
  @spec kv_value_regex() :: Regex.t()
  def kv_value_regex, do: Regex.compile!(@kv_value_source, "i")

  @doc "The shell scrub's credential-name rule (caseless)."
  @spec env_name_regex() :: Regex.t()
  def env_name_regex, do: Regex.compile!(@env_name_source, "i")

  @doc "A URL with a `user:password@` part."
  @spec userinfo_regex() :: Regex.t()
  def userinfo_regex, do: Regex.compile!(@userinfo_source)

  @doc "Value prefixes of well-known API tokens."
  @spec token_prefixes() :: [String.t()]
  def token_prefixes, do: @token_prefixes

  @doc "The desktop rule alone (`MCP.Server.secrets/1`): used by log-redaction parity only."
  @spec desktop_secret_kv?(term(), term()) :: boolean()
  def desktop_secret_kv?(name, value) do
    name = to_text(name)
    value = to_text(value)
    value != "" and (Regex.match?(kv_key_regex(), name) or Regex.match?(kv_value_regex(), value))
  end

  @doc "True when a name/value pair must be masked (the desktop rule or the broader CLI rules)."
  @spec secret_kv?(term(), term()) :: boolean()
  def secret_kv?(name, value) do
    name_text = to_text(name)
    value_text = to_text(value)

    desktop_secret_kv?(name_text, value_text) or Regex.match?(env_name_regex(), name_text) or
      token_prefix?(value_text) or Regex.match?(userinfo_regex(), value_text)
  end

  @doc "True when an environment variable name names a secret (`API_KEY`, `*_PAT`…)."
  @spec secret_name?(term()) :: boolean()
  def secret_name?(name) do
    name = to_text(name)
    Regex.match?(env_name_regex(), name) or Regex.match?(kv_key_regex(), name)
  end

  @doc "The last 4 characters of a secret of at least 12 characters, else nil."
  @spec hint(term()) :: String.t() | nil
  def hint(secret) when is_binary(secret) do
    if String.length(secret) >= 12, do: String.slice(secret, -4, 4), else: nil
  end

  def hint(_secret), do: nil

  ## ---------------------------------------------------- arguments and addresses

  @doc "What stands in a settings file where a secret was."
  @spec mark() :: String.t()
  def mark, do: @mark

  @doc "The arguments of a command with `mark/0` for each secret, one for one."
  @spec mask_args([term()]) :: [term()]
  def mask_args(args) when is_list(args) do
    [nil | args]
    |> Enum.zip(args)
    |> Enum.map(fn
      {before, arg} when is_binary(arg) -> marked(arg, &argument(before, &1))
      {_before, other} -> other
    end)
  end

  @doc "An address with `mark/0` for its password, its token and its secret parts."
  @spec mask_url(term()) :: term()
  def mask_url(url) when is_binary(url), do: marked(url, &address/1)
  def mask_url(other), do: other

  @doc "Whether the argument after `flag` is its value and a secret."
  @spec secret_flag?(term()) :: boolean()
  def secret_flag?(flag), do: flag?(flag) and level(flag) != nil

  defp marked(text, mask),
    do: text |> String.replace(@mark, @hole) |> mask.() |> String.replace(@hole, @mark)

  # A flag's value is the next argument, unless that is a flag as well.
  defp argument(before, arg) do
    if flag?(before) and not next_flag?(arg), do: value(before, arg), else: value(nil, arg)
  end

  defp flag?(arg), do: is_binary(arg) and arg =~ ~r/\A--?[A-Za-z][A-Za-z0-9_.-]*\z/

  # A key can begin with a dash, so `-9fQab` after a flag is its value.
  defp next_flag?(arg), do: arg =~ ~r/\A(?:--[A-Za-z]|-[A-Za-z](?:[a-z-]*(?:=|\z)))/

  defp value(name, text) do
    level = level(name)

    cond do
      level != nil and not shown?(level, text) -> @hole
      not about?(name) and text =~ ~r/\A[A-Za-z0-9_-]{32,}\z/ and mixed?(text) -> @hole
      true -> text(text)
    end
  end

  # `NAME=value`, `--flag=value` or `Header: value` as a whole, else what is in the text.
  defp text(text) do
    text = text |> pairs() |> login()

    case Regex.run(~r/\A(-{0,2}[A-Za-z_][A-Za-z0-9_.-]*)(=|:(?!\/\/)[ \t]*)(.+)\z/s, text,
           capture: :all_but_first
         ) do
      [name, sign, rest] -> name <> sign <> value(name, rest)
      nil -> parts(text)
    end
  end

  # The secrets of a connection string, which is nothing but pairs: `Server=db;Password=x`,
  # also behind an address (`jdbc:sqlserver://db;`), or `host=db password=x`. Only the `;`,
  # or the blank, ends a value there: a password holds what would end a word of a command.
  defp pairs(text) do
    text
    |> pairs(
      ";",
      ~r/\G((?:[a-z][a-z0-9+.-]*:[^\s;=]*;)?[A-Za-z_][\w.-]*(?: [A-Za-z][\w.-]*){0,3})(\s*=\s*)((?:"[^"]*"|'[^']*'|\{[^}]*\})(?=;|\z)|[^;]*)(;[;\s]*|\z)/
    )
    |> pairs(" ", ~r/\G([A-Za-z_][\w.-]*)(=)('(?:[^'\\]++|\\.)*+'(?=\s|\z)|\S*)(\s+|\z)/)
  end

  defp pairs(text, stop, pair) do
    found = if String.contains?(text, stop), do: Regex.scan(pair, text), else: []

    if Enum.map_join(found, &hd/1) == text do
      Enum.map_join(found, fn [_all, name, sign, value, stop] ->
        name <> sign <> quoted(name, value) <> stop
      end)
    else
      text
    end
  end

  # An address without a scheme: `user:password@tcp(host:port)/x`, `user:password@host:port`.
  defp login(text) do
    if String.contains?(text, "@") do
      Regex.replace(
        ~r/(?<![\w.:@\/%+-])([\w.%+-]+:)(?!\/\/)((?:(?!:\/\/|["'](?:[\s,;:)}\]]|\z))\S){1,256})(?=@(?:[a-z0-9]*\(|\/|(?:\[[0-9A-Fa-f:.]+\]|[\w.-]+):\d{1,5}(?!\w)))/,
        text,
        fn _all, user, password ->
          user <> if(shown?(:sure, password), do: password, else: @hole)
        end
      )
    else
      text
    end
  end

  # Each pattern starts at the beginning of a word, so that a long text is read once.
  defp parts(text) do
    # A named value in quotes ends with them: it is read like an argument of its own.
    text =
      Regex.replace(
        ~r/(?<!\\)(\\*+["'])(?=[A-Za-z_-][\w .-]*+[:=])(.*?)(?<!\\)\1/s,
        text,
        fn all, quote, inner ->
          if inner =~ ~r/#{@named}/, do: quote <> text(inner) <> quote, else: all
        end
      )

    text =
      Regex.replace(
        ~r/(?<![A-Za-z0-9+.-])[A-Za-z][A-Za-z0-9+.-]*:\/\/[^\s"'<>]+/,
        text,
        &address/1
      )

    # Without quotes a value is one word, and the key behind it when that word is `Bearer`.
    # A comma, a bracket or a backslash ends it only before a blank, a quote or a name, and
    # behind a backslash stands a sign that the shell does not read. After the `:` of a JSON
    # text a bracket opens a list, which is no value.
    text =
      Regex.replace(
        ~r/(?<![A-Za-z0-9_.-])(?=-k[^A-Za-z0-9_.-]|[A-Za-z0-9_.-]*?#{@named})([A-Za-z0-9_.-]++)((?:\\*["'])?[ \t]*[:=][ \t]*)(\\+["'].*?\\+["']|"(?:[^"\\]++|\\.)*+"|'[^']*'|(?:(?<==)|(?![,{}\[\]]))#{@scheme}(?:\$\{[^}\s"']*\}|\\[&;|<>()]|[,{}\[\]\\](?![\s"']|\z|[\w.-]+[=:])|[^\s"'\\&;,|<>(){}\[\]])+)/s,
        text,
        fn _all, name, sign, value -> name <> sign <> quoted(name, value) end
      )

    text =
      Regex.replace(
        ~r/(?<![A-Za-z0-9_-])(?=-k\s|[A-Za-z0-9_-]*?#{@named})(--?[A-Za-z][A-Za-z0-9_-]*)([ \t]+)(?!--[A-Za-z]|-[A-Za-z][a-z-]*(?:[=\s"'&;|<>()]|\z))(\\+["'].*?\\+["']|"[^"]*"|'[^']*'|#{@scheme}[^\s"'&;|<>()]+)/s,
        text,
        fn _all, flag, blank, value -> flag <> blank <> quoted(flag, value) end
      )

    text =
      Regex.replace(~r/\b(bearer[ \t]+)([^\s"'\\&;,|<>()]{4,})/i, text, fn _all, word, value ->
        word <> if(shown?(:sure, value), do: value, else: @hole)
      end)

    Regex.replace(~r/(?<![A-Za-z0-9_.-])[A-Za-z][A-Za-z0-9_.-]{5,}/, text, fn word ->
      if token?(word), do: @hole, else: word
    end)
  end

  # A named value in a text, with its quotes kept.
  defp quoted(name, value) do
    [open, inner, close] =
      Regex.run(~r/\A(\\*["'])?(.*?)(\\*["'])?\z/s, value, capture: :all_but_first)
      |> then(&Enum.take(&1 ++ ["", ""], 3))

    level = level(name)
    if level == nil or shown?(level, inner), do: value, else: open <> @hole <> close
  end

  ## ------------------------------------------------------------------ names

  # How sure a name is about its value: `:sure` ends like a credential, `:key` is as
  # often a file or a number, `:near` only has such a word in it.
  defp level(nil), do: nil
  defp level("-k"), do: :key
  defp level(name), do: if(name =~ ~r/#{@named}/, do: named_level(name))

  defp named_level(name) do
    words = words(name)
    last = List.last(words)
    joined = Enum.join(words, "_")

    cond do
      words == [] or hd(words) == "no" or last in @about ->
        nil

      last == "key" and Enum.at(words, -2) in @open_keys ->
        nil

      joined =~
          ~r/(?:token|secret|password|passwd|passphrase|passcode|authorization|bearer|jwt|signature|api_?key|access_?key|auth_?key|secret_?key|basic_?auth|(?:^|_)(?:pass|pat|sig))\z/ ->
        :sure

      last == "key" and (tl(words) != [] or String.starts_with?(name, "-")) ->
        :key

      last in ~w(keys tokens pwd credential credentials cookie cookies) ->
        :key

      joined =~
          ~r/token(?!iz)|secret|passw|passphrase|credential|cookie|api_?key|(?:^|_)key(?:_|\z)/ ->
        :near

      true ->
        nil
    end
  end

  defp about?(nil), do: false
  defp about?(name), do: name |> words() |> List.last() |> Kernel.in(@about)

  # `--apiKey`, `API_KEY_2` and `-eAPI_KEY` in lower-case words, without a number at the end.
  defp words(name) do
    name
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    |> String.replace(~r/([A-Z])([A-Z][a-z])/, "\\1_\\2")
    |> String.downcase()
    |> String.replace(~r/[^a-z]*\z/, "")
    |> String.split(~r/[^a-z0-9]+/, trim: true)
  end

  ## ----------------------------------------------------------------- values

  # What is no secret whatever its name says.
  defp shown?(_level, value) when value in ["", @hole, "true", "false"], do: true

  defp shown?(level, value) do
    # A variable that the command, or its shell, fills in.
    value =~ ~r/\A(?:[A-Za-z]+[ \t]+)?\$(?:[A-Z_][A-Z0-9_]*|\{[^}]*\})\z/ or
      (level != :sure and plain?(value)) or
      (level == :near and value =~ ~r/\A[a-z]{1,12}(?:-[a-z]{1,12})*\z/)
  end

  defp plain?(value) do
    value =~ ~r/\A[0-9][0-9_.]*\z/ or
      value =~ ~r/\A(?:(?:~|\.{1,2})?[\/\\]|[A-Za-z]:\\|[A-Za-z][A-Za-z0-9+.-]*:\/\/)/ or
      value =~ ~r/\.(?:pem|key|crt|cer|p12|pfx|json|txt|env|ya?ml|toml|ini)\z/
  end

  # A key by its first letters, or a signed web token.
  defp token?(word) do
    loose = Enum.find(@loose_prefixes, &String.starts_with?(word, &1))
    sure = Enum.find(@sure_prefixes, &String.starts_with?(word, &1))

    cond do
      sure != nil -> byte_size(word) >= byte_size(sure) + 4
      loose != nil -> loose_key?(loose, String.replace_prefix(word, loose, ""))
      true -> word =~ ~r/\AeyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+\./
    end
  end

  defp loose_key?("sk-", rest),
    do: rest =~ ~r/[A-Za-z0-9]{12}/ or (byte_size(rest) >= 8 and rest =~ ~r/[A-Z0-9]/)

  defp loose_key?(_prefix, rest), do: byte_size(rest) >= 8 and rest =~ ~r/[0-9]/

  # A long run of small and capital letters and digits: no word, no hash.
  defp mixed?(text) do
    ~r/[A-Za-z0-9]{16,}/
    |> Regex.scan(text)
    |> Enum.any?(fn [run] -> run =~ ~r/[a-z]/ and run =~ ~r/[A-Z]/ and run =~ ~r/[0-9]/ end)
  end

  ## -------------------------------------------------------------- addresses

  defp address(url) do
    # A password may hold a `/`, which ends the host of every other address.
    case Regex.run(
           ~r/\A([A-Za-z][A-Za-z0-9+.-]*:\/\/[^\/?#@:\s\[]*:)(?!\d+(?:[\/?#]|\z))[^@\/?#]*[\/?#].*@(.*)\z/s,
           url,
           capture: :all_but_first
         ) do
      [user, host] -> split_address(user <> @hole <> "@" <> host)
      nil -> split_address(url)
    end
  end

  defp split_address(url) do
    case Regex.run(
           ~r/\A([A-Za-z][A-Za-z0-9+.-]*:\/\/)([^\/?#]*)([^?#]*)((?:\?[^#]*)?)((?:#.*)?)\z/s,
           url,
           capture: :all_but_first
         ) do
      [scheme, authority, path, query, fragment] ->
        scheme <> authority(scheme, authority) <> path(path) <> query(query) <> query(fragment)

      nil ->
        url
    end
  end

  defp authority(scheme, authority) do
    case Regex.run(~r/\A(.*)@([^@]*)\z/s, authority, capture: :all_but_first) do
      [info, host] -> userinfo(scheme, String.split(info, ":", parts: 2)) <> "@" <> host
      nil -> authority
    end
  end

  defp userinfo(_scheme, [user, password]) do
    user = if token?(user), do: @hole, else: user
    user <> ":" <> if(shown?(:sure, password), do: password, else: @hole)
  end

  # Alone before the `@` of a web address stands a token, elsewhere a user.
  defp userinfo(scheme, [user]) do
    web? = String.starts_with?(String.downcase(scheme), "http")
    name? = user =~ ~r/\A[a-z][a-z._-]{0,15}\z/

    if user != "" and (token?(user) or mixed?(user) or (web? and not name?)),
      do: @hole,
      else: user
  end

  defp path(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", fn part ->
      if token?(part) or mixed?(part) or
           part =~ ~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i,
         do: @hole,
         else: part
    end)
  end

  defp query(""), do: ""

  defp query(<<sign::binary-size(1), rest::binary>>) do
    sign <>
      (rest
       |> String.split("&")
       |> Enum.map_join("&", fn pair ->
         case String.split(pair, "=", parts: 2) do
           [name, value] when name != "" -> name <> "=" <> query_value("--" <> name, value)
           _other -> pair
         end
       end))
  end

  defp query_value(name, value) do
    if mixed?(value) and not about?(name), do: @hole, else: value(name, value)
  end

  defp token_prefix?(value) do
    trimmed = String.trim_leading(value)
    Enum.any?(@token_prefixes, &String.starts_with?(trimmed, &1))
  end

  defp to_text(value) when is_binary(value), do: value
  defp to_text(nil), do: ""
  defp to_text(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp to_text(_value), do: ""
end
