defmodule SwarmCode.Daemon.Service.Effort80NoticeTest do
  @moduledoc """
  Effort review C7 (A6): while a run of this conversation is live, `/effort` and
  `/worker_effort` say when the change applies. When nothing runs, no notice is
  attached.
  """
  use ExUnit.Case, async: false
  alias SwarmCode.Daemon.Service.PersistedBackend, as: Backend
  alias SwarmCode.Daemon.Service.SessionConfiguration
  alias SwarmCode.Domain.{Cache, Conversations, Projects, Repo}
  alias SwarmCode.Protocol.{Scope, ServiceRequest}

  setup_all do
    path = Path.join(System.tmp_dir!(), "effort80-notice-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    prior = Application.get_env(:swarm_code_daemon, :domain_config_dir)
    Application.put_env(:swarm_code_daemon, :domain_config_dir, Path.join(path, "config"))

    on_exit(fn ->
      Cache.clear()

      if prior,
        do: Application.put_env(:swarm_code_daemon, :domain_config_dir, prior),
        else: Application.delete_env(:swarm_code_daemon, :domain_config_dir)

      File.rm_rf!(path)
    end)

    start_supervised!(
      {Repo,
       database: Path.join(path, "fixture.db"),
       domain_fixture: true,
       pool_size: 1,
       journal_mode: :wal,
       log: false}
    )

    Ecto.Migrator.run(
      Repo,
      Application.app_dir(:swarm_code_daemon, "priv/domain_repo/migrations"),
      :up,
      all: true,
      log: false
    )

    %{path: path}
  end

  setup c do
    Cache.clear()
    SessionConfiguration.clear_override()
    SessionConfiguration.clear_env_effort()

    on_exit(fn ->
      SessionConfiguration.clear_override()
      SessionConfiguration.clear_env_effort()
    end)

    root = Path.join(c.path, "project-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, project} = Projects.create(%{name: "EffortNotice", root_path: root})
    {:ok, current} = Conversations.create(project.id)
    {:ok, other} = Conversations.create(project.id)

    backend =
      start_supervised!(
        {Backend,
         mode: :persisted,
         repo: Repo,
         project_root: root,
         project_id: project.id,
         conversation_id: current.id,
         source_epoch: Ecto.UUID.generate()}
      )

    %{
      backend: backend,
      current: current,
      other: other,
      scope: %Scope{kind: :conversation, id: current.id, generation: 1}
    }
  end

  test "without a live run /effort and /worker_effort carry no feedback", c do
    assert {:ok, %{"value" => %{"status" => "accepted", "feedback" => nil}}} =
             request(c, "idle-effort", send_request("/effort high"))

    assert {:ok, %{"value" => %{"status" => "accepted", "feedback" => nil}}} =
             request(c, "idle-worker", send_request("/worker_effort low"))

    # A live run in another conversation does not trigger the notice here.
    {_other_run, other_pid} = live_run(c.other.id)

    assert {:ok, %{"value" => %{"status" => "accepted", "feedback" => nil}}} =
             request(c, "other-live-effort", send_request("/effort low"))

    finish(other_pid)
  end

  test "while a run of this conversation is live /effort and /worker_effort say when they apply",
       c do
    {_run_id, pid} = live_run(c.current.id)

    assert {:ok,
            %{
              "value" => %{
                "status" => "accepted",
                "feedback" => %{
                  "kind" => "notice",
                  "title" => "Effort",
                  "text" => "Applies from the next turn."
                }
              }
            }} = request(c, "live-effort", send_request("/effort medium"))

    assert {:ok,
            %{
              "value" => %{
                "status" => "accepted",
                "feedback" => %{
                  "kind" => "notice",
                  "title" => "Worker effort",
                  "text" => "Applies from the next run."
                }
              }
            }} = request(c, "live-worker", send_request("/worker_effort low"))

    assert {:ok,
            %{
              "value" => %{
                "status" => "accepted",
                "feedback" => %{
                  "kind" => "notice",
                  "title" => "Worker effort",
                  "text" => "Applies from the next run."
                }
              }
            }} = request(c, "live-swarm-alias", send_request("/swarm_effort high"))

    assert {:ok,
            %{
              "value" => %{
                "status" => "accepted",
                "feedback" => %{
                  "kind" => "notice",
                  "title" => "Effort",
                  "text" => "Applies from the next turn."
                }
              }
            }} = request(c, "live-effort-default", send_request("/effort default"))

    finish(pid)

    assert {:ok, %{"value" => %{"status" => "accepted", "feedback" => nil}}} =
             request(c, "after-finish", send_request("/effort low"))
  end

  defp live_run(conversation_id, kind \\ "chat") do
    test = self()
    run_id = Ecto.UUID.generate()

    pid =
      spawn_link(fn ->
        {:ok, _} =
          Registry.register(SwarmCode.Domain.Registry, {:run, run_id}, {conversation_id, kind})

        send(test, {:registered, self()})

        receive do
          :finish ->
            Registry.unregister(SwarmCode.Domain.Registry, {:run, run_id})
            :ok
        end
      end)

    assert_receive {:registered, ^pid}
    on_exit(fn -> finish(pid) end)
    {run_id, pid}
  end

  defp finish(pid) do
    ref = Process.monitor(pid)
    send(pid, :finish)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  defp send_request(text),
    do: %ServiceRequest{
      operation: :dispatch_send,
      timeout_ms: 5000,
      params: %{
        "action" => "send",
        "text" => text,
        "target" => %{"kind" => "main", "id" => nil},
        "attachment_refs" => []
      }
    }

  defp request(c, id, request),
    do:
      GenServer.call(
        c.backend,
        {:service_request, "#{id}-#{System.unique_integer([:positive])}", c.scope, request},
        10_000
      )
end
