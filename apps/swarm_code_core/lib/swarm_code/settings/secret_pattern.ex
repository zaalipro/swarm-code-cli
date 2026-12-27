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
      `GITHUB_TOKEN=X`, `Authorization: X`, `-k X`), and of one that has such a
      word in it, unless the value is plainly something else (a number, a file,
      a short word);
    * a value that can only be a key by its shape;
    * the password or token before the `@` of an address, and what looks like a
      key in its path and query.

  A longer text (a command for a shell, JSON, a connection string) is not taken
  apart: when it holds one of these it is hidden whole, or whole behind the
  `NAME=` it begins with. Where a secret ends in such a text depends on quotes,
  escapes and separators of several languages, and a wrong guess leaves half of
  it in the file.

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
  @loose_prefixes ~w(sk- fc- hf_ AKIA ASIA gsk_ ntn_ lin_api_ figd_ sbp_ pplx- xai- npm_)
  @sure_prefixes @token_prefixes -- @loose_prefixes

  @mark "<secret: set>"
  # The mark while a text is read: one byte that no argument can hold.
  @hole <<0>>

  # A longer argument is a whole program. It is hidden unread.
  @longest 16_384

  # A name that ends with one of these says what its value is, and it is no secret.
  @about ~w(file files path dir directory folder env var variable name names id ids limit limits
            count counts budget size length len type kind format url uri endpoint host issuer
            audience scope scopes ttl timeout expiry expires seconds ms prefix suffix header mode
            provider algorithm alg jar store manager cache usage window)
  # What goes before `key` when it is no secret one.
  @open_keys ~w(public publishable primary foreign sort partition group)
  # Every name of a secret has one of these in it, or is `-k`.
  @named "(?i:token|secret|pass|authorization|basic.?auth|bearer|jwt|sig|key|pat|pwd|credential|cookie)"

  # The names in a longer text, each with what stands between it and its value. A flag has a
  # blank or a comma there, any name a `:` or a `=`, and a JSON list of pairs a "value".
  @name_and_sign ~r/(?<![\w.-])(?!(?<=\/)[\w.-]*+:)((?:(?i:api|access|secret|private) )?-{0,2}[A-Za-z_][\w.-]*+)(?:\\*["'])?\s*(?::|=(?!=\d+\.\d)|,\s*\\*["']value\\*["']\s*:)\s*/
  @flag_and_blank ~r/(?<![\w.-])(--?[A-Za-z][\w.-]*+)(?:\\*["'][\s,]|\\?\s)(?:\s|\\(?=\s))*/

  # What a shell takes when the variable is not set: `${API_KEY:-text}`.
  @fallback ~r/\$\{([A-Za-z_]\w*):?[-+=](?=[^}])/

  # A value that ends where it seems to, in every language a text can be in. What does not look
  # like this is taken for a secret.
  @clear_value ~r/\A(?<quote>\\*["'])?+(?<value>(?:(?i:bearer|basic|token|api-?key)[ \t]+)?\$(?:\{\{[^{}"'\\]*\}\}|\{[^{}"'\\]*\}|\([^()"'\\]*\)|\w+)|\[\s*\]|\x00|[\w.\/~@:+%-]*)(?(quote)\k<quote>(?!\k<quote>)|(?:(?<=[^=:\s])|(?=\s*\z)))(?:\\*["'])?(?:[)}\]]+(?:\\*["'])?)?(?:[\s;]|\z|&&|\|\||(?<=[^=:\s])[&#][\w.%-]+=|(?<=[^=:\s]),(?:\s|\\*["'{\[]|[A-Za-z_][\w.-]*[=:]))/s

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
    [[nil, nil | args], [nil | args], args]
    |> Enum.zip()
    |> Enum.map(fn
      {flag, before, arg} when is_binary(arg) -> marked(arg, &argument(flag, before, &1))
      {_flag, _before, other} -> other
    end)
  end

  @doc "An address with `mark/0` for its password, its token and its secret parts."
  @spec mask_url(term()) :: term()
  def mask_url(url) when is_binary(url), do: marked(url, &link/1)
  def mask_url(other), do: other

  @doc "Whether the argument after `flag` is its value and a secret."
  @spec secret_flag?(term()) :: boolean()
  def secret_flag?(flag), do: flag?(flag) and level(flag) != nil

  defp marked(text, mask) do
    text = String.replace(text, @mark, @hole)
    masked = if byte_size(text) > @longest, do: @hole, else: mask.(text)
    String.replace(masked, @hole, @mark)
  end

  # A flag's value is the next argument, unless that is a flag as well.
  defp argument(flag, before, arg) do
    cond do
      next_flag?(arg) -> value(nil, arg)
      flag?(before) -> value(before, arg)
      pair?(flag, before) and not image?(flag, arg) -> value(before, arg)
      true -> value(nil, arg)
    end
  end

  # `--headers NAME VALUE` and `--env NAME VALUE`: a flag with two arguments.
  defp pair?(flag, name) do
    flag in ~w(-H --header --headers -e --env) and is_binary(name) and
      name =~ ~r/\A[A-Za-z_][A-Za-z0-9_-]*\z/
  end

  # What follows `docker run -e NAME` is the image.
  defp image?(flag, arg) do
    flag in ~w(-e --env) and
      arg =~
        ~r/\A(?:[a-z][a-z-]*|[a-z0-9][\w.-]*(?::\d+)?(?:\/[\w.-]+)+(?::[\w.-]+)?(?:@sha256:\w+)?|[a-z][a-z0-9-]*:[a-z0-9][\w.-]*)\z/
  end

  defp flag?(arg), do: is_binary(arg) and arg =~ ~r/\A--?[A-Za-z][A-Za-z0-9_.-]*\z/

  # A key can begin with a dash, so `-9fQab` after a flag is its value.
  defp next_flag?(arg), do: arg =~ ~r/\A(?:--[A-Za-z]|-[A-Za-z](?:[a-z-]*(?:=|\z)))/

  defp value(name, text), do: name |> read(text, 0) |> IO.iodata_to_binary()

  # A whole value: a secret, an address, `NAME=value`, `--flag=value` or `Header: value`, also
  # with several names in a row, or a longer text.
  defp read(name, text, depth) do
    level = level(name)

    cond do
      level != nil and not shown?(level, text) and not command?(level, text) -> @hole
      text =~ ~r/\A[A-Za-z0-9_-]{32,}\z/ and mixed?(text) and not about?(name) -> @hole
      text =~ ~r/\A[A-Za-z][A-Za-z0-9+.-]*:\/\/\S*\z/ -> link(text)
      start = depth < 8 && named_start(text) -> named(start, text, depth)
      holds_secret?(text) -> @hole
      true -> text
    end
  end

  # `TOKEN=$(gh auth token) npx pkg`: a variable for the command behind it.
  defp command?(level, text), do: text =~ ~r/\A"?\$\S.*\s[a-z]/s and clear?(level, text)

  # The name a text begins with. `user:password@host` begins with none.
  defp named_start(text) do
    Regex.run(~r/\A(-{0,2}[A-Za-z_][A-Za-z0-9_.-]*)=(?!=\d+\.\d)(?=.)/s, text) ||
      (not login?(text) &&
         Regex.run(~r/\A(-{0,2}[A-Za-z_][A-Za-z0-9_.-]*):(?!\/\/)[ \t]*(?=.)/s, text))
  end

  defp named([start, name], text, depth) do
    size = byte_size(start)
    [start | read(name, binary_part(text, size, byte_size(text) - size), depth + 1)]
  end

  # An address keeps what is no secret, unless there is one where no address has it.
  defp link(text) do
    masked = address(text)

    behind =
      String.replace(
        masked,
        ~r/\A[A-Za-z][\w+.-]*:\/\/(?:[^@\/?#;\s]*@)?[\w.:\[\]-]+(?=[\/?#]|\z)/,
        ""
      )

    if holds_secret?(behind), do: @hole, else: masked
  end

  ## ----------------------------------------------------------- longer texts

  defp holds_secret?(text) do
    named_secret?(text) or login?(text) or address_secret?(text) or
      text =~
        ~r/\bbearer[ \t]+(?!-|\$(?:[A-Z_]|\{[\w.]+\}|\{\w+:\w|\{\{|\((?!\s*(?:echo|printf)\b)[^()"'\\]*\)))\S{4}/i or
      ~r/(?<![A-Za-z0-9_.-])[A-Za-z][A-Za-z0-9_.-]{5,}/
      |> Regex.scan(text)
      |> Enum.any?(fn [word] -> token?(word) end)
  end

  defp named_secret?(text) do
    after_name(@name_and_sign, text, fn level, rest -> not clear?(level, rest) end) or
      after_name(@flag_and_blank, text, fn level, rest ->
        not no_value?(rest) and not clear?(level, rest)
      end) or after_name(@fallback, text, fn _level, _rest -> true end)
  end

  defp after_name(pattern, text, secret?) do
    pattern
    |> Regex.scan(text, return: :index)
    |> Enum.any?(fn [{start, size}, {name_at, name_size}] ->
      level = level(binary_part(text, name_at, name_size))
      at = start + size
      level != nil and secret?.(level, binary_part(text, at, byte_size(text) - at))
    end)
  end

  # A flag without a value: the end, another flag, or the next command.
  defp no_value?(rest),
    do: rest =~ ~r/\A(?:\z|--[A-Za-z]|-[A-Za-z][a-z-]*(?:[=\s"'\\]|\z)|[&|;<>)])/

  defp clear?(_level, ""), do: true

  defp clear?(level, rest) do
    case Regex.named_captures(@clear_value, rest) do
      %{"value" => value} -> shown?(level, value)
      nil -> false
    end
  end

  # `user:password@tcp(host:port)/x`, `user:password@host:port` or `user:password@/x`.
  defp login?(text) do
    String.contains?(text, "@") and
      (password_before?(~r/\A(.*)@[a-z0-9]*\(/s, text) or
         ~r/\S+/
         |> Regex.scan(text)
         |> Enum.any?(fn [word] ->
           password_before?(
             ~r/\A(.*)@(?:\/|(?:\[[0-9A-Fa-f:.]+\]|[\w.-]+):\d{1,5}(?!\w))/s,
             word
           )
         end))
  end

  defp password_before?(host, text) do
    with [_all, before] <- Regex.run(host, text),
         [_all, password] <-
           Regex.run(~r/(?<![\w.:@\/%+-])[\w.%+-]+:(?!\/\/)(.+)\z/s, before) do
      not shown?(:sure, password)
    else
      _none -> false
    end
  end

  defp address_secret?(text) do
    String.contains?(text, "://") and
      (~r/(?<![A-Za-z0-9+.-])[A-Za-z][A-Za-z0-9+.-]*:\/\/[^\s"'<>]+/
       |> Regex.scan(text)
       |> Enum.any?(fn [url] -> address(url) != url end) or spaced_password?(text))
  end

  # A password with a blank or a quote in it, where an address seems to end.
  defp spaced_password?(text) do
    with [_all, before] <- Regex.run(~r/\A(.*)@/s, text),
         [_all, password] <-
           Regex.run(
             ~r/:\/\/[^\/\s:@"']*:(?!(?:\d+|\$\{?\w+\}?)(?:[\/?#\s"']|\z))(.+)\z/s,
             before
           ) do
      not shown?(:sure, password)
    else
      _none -> false
    end
  end

  ## ------------------------------------------------------------------ names

  # How sure a name is about its value: `:sure` ends like a credential, `:key` is as
  # often a file or a number, `:pwd` a folder, `:near` only has such a word in it.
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

      # The keys of a table and of a keyboard.
      last in ~w(column columns field fields separator delimiter) or
          joined =~ ~r/\Akey_(?:map|mapping|binding)s?\z/ ->
        nil

      joined =~
          ~r/(?:token|secret|password|passwd|passphrase|passcode|authorization|bearer|jwt|signature|api_?key|access_?key|auth_?key|secret_?key|basic_?auth|(?:^|_)(?:pass|pat|sig))\z/ ->
        :sure

      last == "key" and (tl(words) != [] or String.starts_with?(name, "-")) ->
        :key

      last == "pwd" ->
        :pwd

      last in ~w(keys tokens credential credentials cookie cookies) ->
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
  defp shown?(_level, value) when value in ["", @hole, "true", "false", "null"], do: true

  defp shown?(level, value) do
    reference?(value) or value =~ ~r/\A\[\s*\]\z/ or
      (level != :sure and plain?(value) and not (level == :pwd and value =~ ~r/\A[\d_.]+\z/)) or
      (level == :near and value =~ ~r/\A(?:[a-z]{1,12}(?:-[a-z]{1,12})*|\d{1,5}\/[\w.\/-]*)\z/)
  end

  # A variable or a command that the shell fills in. A text that it falls back to
  # (`${NAME:-text}`) can be the secret itself.
  defp reference?(value) do
    value =~
      ~r/\A(?:(?i:bearer|basic|token|api-?key)[ \t]+)?\$(?:[A-Z_][A-Z0-9_]*|\{[\w.]+\}|\{(?:env|input|config|secrets?|command):\w[\w. -]*\}|\{\{[\w. ]+\}\}|\((?!\s*(?:echo|printf)\b)[^()"'\\]*\))\z/
  end

  defp plain?(value) do
    value =~ ~r/\A[0-9][0-9_.]*\z/ or
      (value =~ ~r/\A(?:(?:~|\.{1,2})?[\/\\]|[A-Za-z]:\\|[A-Za-z][A-Za-z0-9+.-]*:\/\/)/ and
         not mixed?(value)) or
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

  defp loose_key?("fc-", rest), do: rest =~ ~r/\A[0-9a-f]{32}\z/
  defp loose_key?(_prefix, rest), do: byte_size(rest) >= 8 and rest =~ ~r/[0-9]/

  # A long run of small and capital letters and digits: no word, no hash.
  defp mixed?(text) do
    ~r/[A-Za-z0-9]{16,}/
    |> Regex.scan(text)
    |> Enum.any?(fn [run] -> run =~ ~r/[a-z]/ and run =~ ~r/[A-Z]/ and run =~ ~r/[0-9]/ end)
  end

  ## -------------------------------------------------------------- addresses

  # Each address in the query of another is read as one, so there is an end to it.
  defp address(url) do
    if length(String.split(url, "://", parts: 6)) > 5, do: @hole, else: one_address(url)
  end

  defp one_address(url) do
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

  defp userinfo(scheme, [user, password]) do
    user(scheme, user, password) <>
      ":" <> if(shown?(:sure, password), do: password, else: @hole)
  end

  defp userinfo(scheme, [user]), do: user(scheme, user, "")

  # Without a password, a token stands before the `@` of a web address, elsewhere a user.
  defp user(scheme, user, password) do
    web? = scheme =~ ~r/\A(?:[a-z]+\+)?https?:/i
    name? = user =~ ~r/\A[a-z][a-z._-]{0,15}\z/

    if token?(user) or mixed?(user) or user =~ ~r/\A(?=.*\d)[A-Za-z0-9_-]{24,}\z/ or
         (web? and user != "" and password == "" and not reference?(user) and not name?),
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

  # `code` is the key of an Azure function.
  defp query_value(name, value) do
    if (mixed?(value) and not about?(name)) or
         (name == "--code" and value =~ ~r/\A[\w%=-]{40,}\z/),
       do: @hole,
       else: value(name, value)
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
