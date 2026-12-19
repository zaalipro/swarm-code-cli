defmodule SwarmCodeCLI.Release.Managed do
  @moduledoc """
  Single-operation desktop client of an existing serve. Input is length-prefixed,
  not a shell argument. A turn reads no prompt before the session is bound.
  """
  alias SwarmCode.Protocol.JsonLimits
  alias SwarmCodeCLI.Release.{Headless, PersistedSession, ServeClient, ServeControl}

  def main(action) do
    :ok = :io.setopts(:standard_io, [:binary, encoding: :latin1])
    PersistedSession.route_logs()
    SwarmCodeCLI.Release.Signals.install(self())
    operation = Task.async(fn -> run(action) end)
    ref = operation.ref

    result =
      receive do
        {^ref, result} ->
          Process.demonitor(ref, [:flush])
          result

        {:shutdown_signal, signal} ->
          Task.shutdown(operation, :brutal_kill)
          SwarmCodeCLI.Release.Signals.exit_code(signal)
      end

    code =
      case result do
        {:ok, data} ->
          emit(data)
          0

        {:error, word} ->
          emit(%{"error" => word})
          1

        n when is_integer(n) ->
          n
      end

    SwarmCodeCLI.Release.flush_logs()
    System.halt(code)
  end

  defp emit(data), do: IO.binwrite(["ncode-v1:", Jason.encode!(data), "\n"])

  defp run("status") do
    case ServeControl.probe() do
      {:running, probe} = live ->
        status(fn -> live end, ServeControl.persistence(probe.pid))

      :stopped ->
        if ServeControl.installable?(),
          do: status(fn -> :stopped end, "session"),
          else: {:error, "busy"}

      _ ->
        {:error, "busy"}
    end
  end

  defp run(action) when action in ["apply", "turn"] do
    with {:running, probe} <- ServeControl.probe(),
         :ok <- emit(%{"ready" => probe.source_epoch}),
         {:ok, frame} <- read_frame(:stdio, 524_288),
         {:ok, %{} = data} <- JsonLimits.decode(frame, max_bytes: 524_288) do
      dispatch(action, probe, data)
    else
      _ -> {:error, "unavailable"}
    end
  end

  # Installation is local evidence, never accepted from the SSH input frame.
  defp dispatch("apply", _probe, %{"installation" => _}), do: {:error, "invalid"}

  defp dispatch("apply", probe, %{"epoch" => _, "update" => "if_idle"} = params)
       when map_size(params) == 2 do
    case ServeControl.installation() do
      nil -> {:error, "stale"}
      id -> call(probe, Map.put(params, "installation", id))
    end
  end

  defp dispatch("apply", probe, params), do: call(probe, params)

  defp dispatch("turn", probe, %{"root" => root, "conversation" => cid, "profile" => ref})
       when is_binary(root) and is_binary(cid) and is_map(ref) do
    Headless.managed(
      probe,
      root,
      cid,
      ref,
      fn id ->
        emit(%{"opened" => id})

        case read_frame(:stdio, 262_144) do
          {:ok, text} ->
            SwarmCodeCLI.Release.configure_io()

            if String.valid?(text) and not String.contains?(text, <<0>>) and
                 String.trim(text) != "" and
                 not String.starts_with?(String.trim_leading(text), ["/", "!"]),
               do: text

          :error ->
            nil
        end
      end,
      route_logs: false
    )
  end

  defp dispatch(_, _, _), do: {:error, "invalid"}

  def status(probe_fun, persistence) do
    case probe_fun.() do
      {:running, probe} ->
        epoch = probe.source_epoch

        with {:ok, %{"epoch" => ^epoch, "protocol" => 1} = info} <-
               call(probe, %{"epoch" => epoch}) do
          status = %{
            "state" => "running",
            "epoch" => epoch,
            "protocol" => 1,
            "existing" => Map.get(info, "existing", []),
            "persistence" => persistence
          }

          # An older serve can have the same version and protocol. Only its
          # authenticated reply (never the installed client's version) opts in.
          status =
            case info["version"] || Map.get(probe, :version) do
              version when is_binary(version) and version != "" ->
                Map.put(status, "version", version)

              _ ->
                status
            end

          case info do
            %{"update" => state, "installation" => id, "version" => version}
            when state in ["idle", "busy"] and is_binary(id) and is_binary(version) and
                   version != "" ->
              if id == ServeControl.installation(),
                do: {:ok, Map.put(status, "update", state)},
                else: {:error, "incompatible"}

            %{"update" => _} ->
              {:error, "incompatible"}

            _ ->
              {:ok, status}
          end
        else
          _ -> {:error, "incompatible"}
        end

      :stopped ->
        {:ok, %{"state" => "stopped", "protocol" => 1}}

      _ ->
        {:error, "busy"}
    end
  end

  defp call(probe, params) do
    case ServeClient.connect(probe.socket, probe.nonce) do
      {:ok, client, hello} ->
        try do
          if hello.source_epoch == probe.source_epoch and params["epoch"] == probe.source_epoch,
            do: ServeClient.profile(client, params),
            else: {:error, "stale"}
        after
          ServeClient.close(client)
        end

      _ ->
        {:error, "unavailable"}
    end
  end

  def read_frame(io, limit) do
    with <<header::binary-size(8)>> <- IO.binread(io, 8),
         true <- header =~ ~r/\A[0-9]{8}\z/,
         size when size >= 1 and size <= limit <- String.to_integer(header),
         <<data::binary-size(size)>> <- IO.binread(io, size) do
      {:ok, data}
    else
      _ -> :error
    end
  end
end
