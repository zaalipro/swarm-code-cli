defmodule SwarmCode.Daemon.Serve.Profile do
  @moduledoc """
  Temporary profiles for attached text turns. Validation runs in the connection's
  supervised request worker. Sessions serializes compare-and-swap and binding;
  a launch copies the immutable snapshot, never a live lookup into this table.
  """
  import Ecto.Query, only: [from: 2]
  alias SwarmCode.Domain.{Conversations, LLM, Providers, Repo}
  alias SwarmCode.Domain.LLM.Efforts
  alias SwarmCode.Domain.Providers.Provider
  alias SwarmCode.Domain.Tools.{Path, RunCommand}

  def request(server, %{"epoch" => epoch} = params, connection \\ nil) do
    result =
      case params do
        %{"update" => "if_idle", "installation" => id} when map_size(params) == 3 ->
          GenServer.call(server, {:update_if_idle, epoch, id, connection})

        %{"update" => _} ->
          {:error, "invalid"}

        %{"id" => id} ->
          with {:ok, previous} <- GenServer.call(server, {:profile_read, epoch, id}) do
            profile(server, params, previous)
          end

        _ when map_size(params) == 1 ->
          with {:ok, info} <- SwarmCode.Daemon.Serve.Sessions.profile_status(server, epoch) do
            {:ok,
             Map.merge(info, %{
               "epoch" => epoch,
               "protocol" => 1,
               "existing" => existing_providers()
             })}
          end
      end

    reply(result)
  rescue
    _ -> reply({:error, "invalid"})
  catch
    _, _ -> reply({:error, "unavailable"})
  end

  defp profile(_server, %{"root" => root} = params, previous) when map_size(params) == 3 do
    case previous do
      %{root: ^root, ref: ref, receipt: receipt, conversation: cid} ->
        {:ok, %{"profile" => ref, "names" => receipt["names"], "conversation" => cid}}

      nil ->
        {:error, "expired"}

      _ ->
        {:error, "stale"}
    end
  end

  defp profile(_server, %{"root" => root} = params, previous) when map_size(params) == 4 do
    with %{ref: ref, root: ^root, receipt: receipt, snapshot: snapshot} <- previous,
         true <- ref == Map.delete(params, "root") and folder?(root),
         :ok <- verify([snapshot.().chat, snapshot.().worker]) do
      {:ok, receipt}
    else
      {:error, _} = failure -> failure
      _ -> {:error, "stale"}
    end
  end

  defp profile(server, params, previous), do: apply_change(server, params, previous)

  # The desktop matches kind + exact endpoint. Never disclose keys, names, or URLs in status.
  defp existing_providers do
    rows =
      Repo.all(from(p in Provider, order_by: p.id, limit: 65, select: {p.id, p.kind, p.base_url}))

    if length(rows) > 64 do
      []
    else
      for {id, kind, url} <- rows, is_binary(url) and byte_size(url) <= 2048 do
        digest = :crypto.hash(:sha256, [kind, 0, url]) |> Base.encode16(case: :lower)
        %{"id" => id, "endpoint" => digest}
      end
    end
  end

  defp reply(result) do
    value =
      case result do
        {:ok, value} -> value
        {:error, code} -> %{"error" => code}
      end

    {:ok, %{"op" => "result", "response_kind" => "profile.v1", "value" => value}}
  end

  defp apply_change(server, p, old) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(p, [:deterministic]))

    cond do
      old && old.digest == digest ->
        {:ok, old.receipt}

      p["revision"] != revision(old) or (not is_nil(old) and old.root != p["root"]) ->
        {:error, "stale"}

      old && old.change == p["change"] ->
        {:error, "stale"}

      not folder?(p["root"]) ->
        {:error, "folder"}

      not resume_target?(p["resume"], p["root"]) ->
        {:error, "stale"}

      true ->
        previous = if old, do: old.snapshot.(), else: %{env: %{}, providers: %{}}

        with {:ok, env} <- variables(p, previous.env),
             {:ok, providers} <- providers(p, previous.providers),
             {:ok, chat} <- slot(p["chat"], providers),
             {:ok, worker} <- slot(p["worker"], providers),
             :ok <- verify([chat, worker]) do
          ref = %{"epoch" => p["epoch"], "id" => p["id"], "revision" => p["revision"] + 1}

          receipt = %{
            "profile" => ref,
            "change" => p["change"],
            "root" => p["root"],
            "names" => Enum.sort(Map.keys(env)),
            "chat" => p["chat"],
            "worker" => p["worker"]
          }

          snapshot = fn -> %{chat: chat, worker: worker, env: env, providers: providers} end

          next = %{
            digest: digest,
            change: p["change"],
            receipt: Map.merge(receipt, Map.take(p, ["resume"])),
            ref: ref,
            root: p["root"],
            snapshot: snapshot,
            conversation: p["resume"],
            valid: :atomics.new(1, [])
          }

          GenServer.call(server, {:profile_publish, next})
        end
    end
  end

  defp resume_target?(nil, _), do: true

  defp resume_target?(id, root) do
    match?(
      %{id: ^id, project: %{root_path: ^root}, research_id: nil, scheduled_task_id: nil},
      Conversations.get(id)
    )
  end

  defp variables(p, old) do
    with {:ok, additions} <- RunCommand.project_env(p["variables"]),
         true <-
           Enum.all?(p["remove"], &(Map.has_key?(old, &1) and not Map.has_key?(additions, &1))),
         env = Map.merge(Map.drop(old, p["remove"]), additions),
         true <- map_size(env) <= 64,
         {:ok, ^env} <-
           RunCommand.project_env(Enum.map_join(env, "\n", fn {k, v} -> k <> "=" <> v end)) do
      {:ok, env}
    else
      _ -> {:error, "variables"}
    end
  end

  defp providers(p, previous) do
    required = Enum.uniq([p["chat"]["provider"], p["worker"]["provider"]]) |> Enum.sort()
    secrets = Map.new(p["secrets"], &{&1["slot"], &1["value"]})

    if Enum.sort(Enum.map(p["providers"], & &1["id"])) == required and
         Enum.all?(Map.keys(secrets), &(&1 in required)) do
      Enum.reduce_while(p["providers"], {:ok, %{}}, fn row, {:ok, all} ->
        id = row["id"]

        case provider(row, secrets[id], previous[id]) do
          {:ok, resolved} -> {:cont, {:ok, Map.put(all, id, resolved)}}
          error -> {:halt, error}
        end
      end)
    else
      {:error, "provider"}
    end
  end

  defp provider(%{"source" => "existing"} = row, nil, _) do
    with %Provider{} = provider <- Providers.get(row["id"]),
         true <- provider.kind == row["kind"] and provider.base_url == row["base_url"],
         true <- endpoint?(provider.base_url, provider.api_key, true) do
      {:ok, provider}
    else
      _ -> {:error, "provider"}
    end
  end

  defp provider(%{"source" => source} = row, key, previous) when source in ["share", "local"] do
    attrs = Map.take(row, ~w(name kind base_url)) |> Map.put("model_effort_levels", row["levels"])

    key =
      cond do
        key != nil ->
          key

        not is_nil(previous) and previous.kind == row["kind"] and
          previous.base_url == row["base_url"] and previous.id != row["id"] ->
          previous.api_key

        true ->
          ""
      end

    with true <- endpoint?(row["base_url"], key, source == "local"),
         true <- source == "local" or String.trim(key) != "",
         false <- String.contains?(key, ["\n", "\r"]),
         {:ok, provider} <-
           Ecto.Changeset.apply_action(Provider.changeset(%Provider{}, attrs), :insert) do
      {:ok, %{provider | id: Ecto.UUID.generate(), api_key: key}}
    else
      false -> {:error, "endpoint"}
      _ -> {:error, "provider"}
    end
  end

  defp provider(_, _, _), do: {:error, "provider"}

  defp endpoint?(url, key, local?) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when is_binary(host) and host != "" ->
        loopback =
          String.downcase(host) in ["localhost", "::1", "0.0.0.0"] or
            String.starts_with?(host, "127.")

        (scheme == "https" or (scheme == "http" and local? and key in [nil, ""])) and
          (local? or not loopback)

      _ ->
        false
    end
  end

  defp slot(s, providers) do
    provider = Map.fetch!(providers, s["provider"])
    model = s["model"]

    if s["effort"] in Efforts.keys(provider, model) do
      {:ok, %{provider: provider, model: model, effort: s["effort"]}}
    else
      {:error, "effort"}
    end
  end

  defp verify(slots) do
    slots
    |> Enum.group_by(& &1.provider.id)
    |> Enum.reduce_while(:ok, fn {_, [s | _] = group}, :ok ->
      case LLM.list_models(s.provider) do
        {:ok, models} ->
          if Enum.all?(group, &(&1.model in models)),
            do: {:cont, :ok},
            else: {:halt, {:error, "model_missing"}}

        {:error, "Not found (404)" <> _} ->
          {:halt, {:error, "unverified"}}

        _ ->
          {:halt, {:error, "provider"}}
      end
    end)
  end

  defp revision(nil), do: 0
  defp revision(profile), do: profile.ref["revision"]

  defp folder?(root) do
    File.dir?(root) and Path.real_path(root) == {:ok, root} and
      match?({:ok, %{access: a}} when a in [:read, :read_write], File.stat(root))
  end

  def publish(profiles, next, protected?) do
    id = next.ref["id"]
    old = profiles[id]

    cond do
      old && old.digest == next.digest ->
        {:ok, old.receipt, profiles}

      revision(old) + 1 != revision(next) ->
        {:error, "stale"}

      true ->
        with {:ok, profiles} <- make_room(profiles, old, protected?) do
          if old, do: :atomics.put(old.valid, 1, 1)
          next = if old, do: %{next | conversation: old.conversation}, else: next
          next = Map.put(next, :touched, System.unique_integer([:monotonic]))
          {:ok, next.receipt, Map.put(profiles, id, next)}
        end
    end
  end

  # A live/opening session must keep its ref. Project variables have no other copy.
  defp make_room(profiles, nil, protected?) when map_size(profiles) >= 64 do
    profiles
    |> Enum.reject(fn {_, p} -> p.receipt["names"] != [] or protected?.(p) end)
    |> Enum.min_by(fn {_, p} -> {not is_nil(p.conversation), p.touched} end, fn -> nil end)
    |> case do
      nil ->
        {:error, "busy"}

      {id, p} ->
        :atomics.put(p.valid, 1, 1)
        {:ok, Map.delete(profiles, id)}
    end
  end

  defp make_room(profiles, _, _), do: {:ok, profiles}

  def lookup(profiles, %{"profile" => %{"id" => id} = ref} = params) do
    with %{ref: ^ref, root: root, conversation: cid} = p <- profiles[id],
         true <- root == params["project_root"] and (cid || "new") == params["conversation"] do
      {:ok, p}
    else
      _ -> :error
    end
  end

  def lookup(_, _), do: {:ok, nil}

  def bind(profiles, %{"profile" => %{"id" => id}}, cid) do
    Map.update!(
      profiles,
      id,
      &%{&1 | conversation: cid, touched: System.unique_integer([:monotonic])}
    )
  end

  def bind(profiles, _, _), do: profiles
end
