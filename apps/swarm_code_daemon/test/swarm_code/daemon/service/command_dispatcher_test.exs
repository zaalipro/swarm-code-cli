defmodule SwarmCode.Daemon.Service.CommandDispatcherTest do
  use ExUnit.Case, async: false
  alias SwarmCode.Daemon.Service.CommandDispatcher, as: Dispatcher
  alias SwarmCode.Daemon.Service.SessionConfiguration

  alias SwarmCode.Domain.{
    Cache,
    Conversations,
    Engine,
    Projects,
    Providers,
    Repo,
    Research,
    Settings,
    Workflows
  }

  alias SwarmCode.Test.LoopbackHTTP, as: HTTP

  # What /review sends; the desktop app has the same words and pins them too.
  @changes "Review the current uncommitted changes: call git_status and git_diff. If the working tree is clean, review what this branch adds to the repository's default branch instead: find that branch with `git symbolic-ref --short refs/remotes/origin/HEAD`, or, when that names none, in the list of `git branch -a` (often main or master), then read `git log --oneline <default>..HEAD` and `git diff <default>...HEAD`. If that is empty too, say that there is nothing to review. Report problems with file:line references ordered by severity, and suggest concrete fixes. Do not modify files and do not switch branches."
  @target "It is a branch, a commit, a range of commits or a pull request; find out which first, and quote it in a command. For a pull request (#12 or its URL) read `gh pr view` and `gh pr diff` with its number or URL. For a branch read what it adds to the repository's default branch, `git log --oneline <default>..<branch>` and `git diff <default>...<branch>`; find that branch with `git symbolic-ref --short refs/remotes/origin/HEAD`, or, when that names none, in the list of `git branch -a` (often main or master). For a commit read `git show <commit>`. For a range read `git log --oneline <range>` and `git diff <range>`. If it is none of these, say so and review nothing else. Report problems with file:line references ordered by severity, and suggest concrete fixes. Do not modify files and do not switch branches."

  setup_all do
    path =
      Path.join(System.tmp_dir!(), "dispatcher-" <> Base.encode16(:crypto.strong_rand_bytes(12)))

    File.mkdir_p!(Path.join(path, "project"))

    prior =
      for key <- [:domain_config_dir, :research_root, :llm_providers],
          into: %{},
          do: {key, Application.get_env(:swarm_code_daemon, key)}

    Application.put_env(:swarm_code_daemon, :domain_config_dir, Path.join(path, "config"))
    Application.put_env(:swarm_code_daemon, :research_root, Path.join(path, "research"))

    Application.put_env(:swarm_code_daemon, :llm_providers, %{
      "openai_compatible" => SwarmCode.Domain.LLM.OpenAI
    })

    on_exit(fn ->
      Cache.clear()

      Enum.each(prior, fn {key, value} ->
        if value == nil,
          do: Application.delete_env(:swarm_code_daemon, key),
          else: Application.put_env(:swarm_code_daemon, key, value)
      end)

      File.rm_rf!(path)
    end)

    start_supervised!(
      {Repo,
       database: Path.join(path, "domain.db"),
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

    Cache.clear()
    {:ok, project} = Projects.create(%{name: "Dispatcher", root_path: Path.join(path, "project")})
    %{project: project, path: path}
  end

  setup c do
    Cache.clear()
    {:ok, conversation} = Conversations.create(c.project.id)
    %{conversation: conversation}
  end

  # pass 77 C-FEAT-12: the backend answers /add-dir itself; the dispatcher only
  # refuses it as the terminal's.
  test "/add-dir reaches the dispatcher as a client-only command", %{conversation: c} do
    assert {:error, :client_only} = Dispatcher.dispatch(c.id, "/add-dir ../shared")
    assert {:error, :missing_argument} = Dispatcher.dispatch(c.id, "/add-dir")
  end

  test "invalid requests and unknown commands do not mutate", %{conversation: c} do
    assert {:error, :invalid_request} = Dispatcher.dispatch(1, "/stop")
    assert {:error, :invalid_request} = Dispatcher.dispatch(c.id, <<255>>)
    assert {:error, :invalid_request} = Dispatcher.dispatch(c.id, "/stop", [{:custom, []} | :bad])
    assert {:error, :conversation_not_found} = Dispatcher.dispatch(Ecto.UUID.generate(), "/stop")
    assert {:error, :unknown_command} = Dispatcher.dispatch(c.id, "/missing")
    assert Conversations.list_messages(c.id) == []
  end

  test "navigation selection and goal reports are explicit bounded values", %{conversation: c} do
    assert {:ok, %{type: :navigate, destination: :workflows}} =
             Dispatcher.dispatch(c.id, "/workflows")

    assert {:ok, %{type: :select, subject: :rewind, options: []}} =
             Dispatcher.dispatch(c.id, "/rewind")

    assert {:ok, %{type: :select, subject: :research}} =
             Dispatcher.dispatch(c.id, "/deep_research")

    assert {:ok, %{type: :select, subject: :goal, goal: nil}} = Dispatcher.dispatch(c.id, "/goal")
    {:ok, goal} = Conversations.add_goal(c, "ship", "chat")
    assert {:ok, %{goal: %{id: id, text: "ship"}}} = Dispatcher.dispatch(c.id, "/goal")
    assert id == goal.id
  end

  test "cli022 F2: /effort default and /worker_effort default clear the stored effort", %{
    conversation: c
  } do
    assert {:ok, %{value: "high"}} = Dispatcher.dispatch(c.id, "/effort high")
    assert {:ok, %{value: "max"}} = Dispatcher.dispatch(c.id, "/worker_effort max")
    assert %{effort: "high", swarm_effort: "max"} = Conversations.get!(c.id)

    assert {:ok, %{type: :updated, fields: %{effort: nil}, value: nil}} =
             Dispatcher.dispatch(c.id, "/effort default")

    assert %{effort: nil, swarm_effort: "max"} = Conversations.get!(c.id)

    assert {:ok, %{type: :updated, fields: %{swarm_effort: nil}}} =
             Dispatcher.dispatch(c.id, "/swarm_effort default")

    assert %{effort: nil, swarm_effort: nil} = Conversations.get!(c.id)
    # already cleared: still accepted
    assert {:ok, %{type: :updated}} = Dispatcher.dispatch(c.id, "/effort default")
  end

  test "mode flags are normalized on every pick and effort is persisted", %{conversation: c} do
    assert {:ok, %{mode: :plan}} = Dispatcher.dispatch(c.id, "/plan")
    assert {:ok, %{value: "high"}} = Dispatcher.dispatch(c.id, "/effort high")
    assert {:ok, %{value: "max"}} = Dispatcher.dispatch(c.id, "/swarm_effort max")
    assert Conversations.get!(c.id).effort == "high"
    assert {:error, :invalid_effort} = Dispatcher.dispatch(c.id, "/effort high", efforts: [:low])
    assert {:ok, %{mode: :ultra}} = Dispatcher.dispatch(c.id, "/ultra on")
    assert %{mode: "build", ultra: true, consensus: false} = Conversations.get!(c.id)
    assert {:ok, %{mode: :build}} = Dispatcher.dispatch(c.id, "/ultra")
    assert {:ok, %{mode: :consensus}} = Dispatcher.dispatch(c.id, "/consensus")
    assert %{consensus: true, ultra: false} = Conversations.get!(c.id)
    assert {:ok, %{mode: :plan}} = Dispatcher.dispatch(c.id, "/plan")
    assert %{consensus: false, mode: "plan"} = Conversations.get!(c.id)
    {:ok, _} = Conversations.update(Conversations.get!(c.id), %{authoring_workflow: true})

    assert {:ok, %{fields: %{authoring_workflow: false}}} =
             Dispatcher.dispatch(c.id, "/create-workflow off")
  end

  test "model switches resolve exact, bare and ambiguous ids and refuse unknown ones", %{
    conversation: c
  } do
    make = fn name, models ->
      {:ok, provider} =
        Providers.create(%{
          name: name,
          kind: "openai_compatible",
          base_url: "http://127.0.0.1:1/v1",
          api_key: "",
          models: models,
          default_model: hd(models)
        })

      on_exit(fn -> Providers.delete(provider) end)
      provider
    end

    alpha = make.("alpha-" <> c.id, ["shared-model", "alpha-only"])
    beta = make.("beta-" <> c.id, ["shared-model", "beta-only"])

    # An exact "<provider_id>|<model>" pair wins outright.
    assert {:ok, %{type: :updated, command: "model", field: :chat_model, value: "beta-only"}} =
             Dispatcher.dispatch(c.id, "/model " <> beta.id <> "|beta-only")

    assert %{chat_provider_id: beta_id, chat_model: "beta-only"} = Conversations.get!(c.id)
    assert beta_id == beta.id

    # A pair naming a model that provider does not list is not an exact match.
    assert {:error, :unknown_model} =
             Dispatcher.dispatch(c.id, "/model " <> beta.id <> "|alpha-only")

    # A bare id only one provider lists goes to that provider.
    assert {:ok, %{field: :swarm_model, value: "alpha-only"}} =
             Dispatcher.dispatch(c.id, "/swarm_model alpha-only")

    assert %{swarm_provider_id: alpha_id, swarm_model: "alpha-only"} = Conversations.get!(c.id)
    assert alpha_id == alpha.id

    # A bare id both list prefers the provider the conversation already uses
    # for that role: beta for chat, alpha for swarm.
    assert {:ok, %{value: "shared-model"}} = Dispatcher.dispatch(c.id, "/model shared-model")
    assert %{chat_provider_id: ^beta_id, chat_model: "shared-model"} = Conversations.get!(c.id)

    assert {:ok, %{value: "shared-model"}} =
             Dispatcher.dispatch(c.id, "/swarm_model shared-model")

    assert %{swarm_provider_id: ^alpha_id, swarm_model: "shared-model"} =
             Conversations.get!(c.id)

    # Nobody lists it: nothing changes.
    assert {:error, :unknown_model} = Dispatcher.dispatch(c.id, "/model nobody-has-this")
    assert {:error, :missing_argument} = Dispatcher.dispatch(c.id, "/model")
    assert %{chat_model: "shared-model", swarm_model: "shared-model"} = Conversations.get!(c.id)
  end

  test "engine errors remain failures; a custom mode change persists, a goal without a run does not",
       %{
         conversation: c
       } do
    # Desktop pass 78 PROD-01: a keyless provider on a loopback URL is a fallback
    # (`Providers.fallback/0`), and other tests of this module leave such rows in its shared
    # database. This test needs no provider at all.
    Enum.each(Providers.list(), &Providers.delete/1)

    for command <- [
          "/swarm task",
          "/review",
          "/consensus task",
          "/create-workflow task",
          "/workflow build a release flow"
        ] do
      assert {:error, :not_configured} = Dispatcher.dispatch(c.id, command, workflows: [])
    end

    assert {:error, :not_configured} = Dispatcher.dispatch(c.id, "/swarm /goal ship it")
    assert Conversations.newest_goal(c.id) == nil
    custom = [%{name: "ship", body: "Do $ARGUMENTS", mode: "plan", swarm: false}]
    assert {:error, :not_configured} = Dispatcher.dispatch(c.id, "/ship now", custom: custom)
    assert Conversations.get!(c.id).mode == "plan"
    assert {:error, :not_configured} = Dispatcher.dispatch(c.id, "/compact")
    assert {:error, :nothing_to_stop} = Dispatcher.dispatch(c.id, "/stop")
    assert {:error, :not_resumable} = Dispatcher.dispatch(c.id, "/resume-run")
  end

  test "research attachment requires an existing finished report", %{conversation: c} do
    assert {:error, :not_found} = Dispatcher.dispatch(c.id, "/deep_research 999999")
    {:ok, row} = Research.create(%{"question" => "fixture research"})
    assert {:error, :not_attachable} = Dispatcher.dispatch(c.id, "/deep_research #{row.id}")
    {:ok, row} = Research.update(row, %{status: "done"})
    File.write!(Research.result_path(row), "report")

    assert {:ok, %{type: :attached, research_id: id, attachment_target: :next_message}} =
             Dispatcher.dispatch(c.id, "/deep_research #{row.id}")

    assert id == row.id
    assert Conversations.list_messages(c.id) == []
  end

  test "project image attachment is staged through the typed slash dispatcher", %{conversation: c} do
    image = Path.join(c.project.root_path, "fixture.png")
    File.write!(image, <<137, "PNG", 13, 10, 26, 10>>)

    assert {:ok, %{type: :attachment_staged, attachment: %{"id" => id}}} =
             Dispatcher.dispatch(c.id, "/attach fixture.png")

    assert {:ok, _path, "image/png"} = SwarmCode.Domain.Attachments.path(id)
  end

  test "workflow controls are scoped and saved sources really appear", %{conversation: c} do
    source = "meta = %{name: \"fixture-flow\", description: \"Fixture\"}\n\"done\""

    {:ok, run} =
      Conversations.create_run(%{
        conversation_id: c.id,
        kind: "workflow",
        status: "running",
        started_at: DateTime.utc_now()
      })

    {:ok, wf} =
      %SwarmCode.Domain.Workflows.Run{}
      |> SwarmCode.Domain.Workflows.Run.changeset(%{
        run_id: run.id,
        conversation_id: c.id,
        definition_name: "fixture-flow",
        display_name: "fixture-flow-test",
        source: source,
        scope: "project",
        budget: 4,
        max_live: 1
      })
      |> Repo.insert()

    assert {:ok, %{control: :pause}} = Dispatcher.dispatch(c.id, "/workflow pause #{wf.run_id}")
    assert Conversations.get_run(run.id).status == "paused"
    {:ok, other} = Conversations.create(c.project_id)
    assert {:error, :not_found} = Dispatcher.dispatch(other.id, "/workflow stop #{wf.run_id}")

    assert {:ok, %{type: :saved, workflow: "copied-flow"}} =
             Dispatcher.dispatch(c.id, "/workflow save #{wf.run_id} as copied-flow")

    assert Workflows.get(c.project, "copied-flow") != nil
    assert {:ok, %{control: :stop}} = Dispatcher.dispatch(c.id, "/workflow stop #{wf.run_id}")
    assert Conversations.get_run(run.id).status == "stopped"
  end

  test "actual loopback provider completes a custom chat run with expanded prompt", %{
    conversation: c
  } do
    server =
      HTTP.start(fn socket, _request, _index ->
        HTTP.stream(socket, [
          HTTP.sse(%{
            "choices" => [
              %{"delta" => %{"content" => "Fixture complete."}, "finish_reason" => "stop"}
            ]
          })
        ])
      end)

    on_exit(fn -> HTTP.stop(server) end)

    {:ok, provider} =
      Providers.create(%{
        name: "fixture-" <> c.id,
        kind: "openai_compatible",
        base_url: server.url <> "/v1",
        api_key: "",
        models: ["fixture"],
        default_model: "fixture"
      })

    {:ok, _} = Conversations.update(c, %{chat_provider_id: provider.id, chat_model: "fixture"})
    custom = [%{name: "ship", body: "Complete $ARGUMENTS", mode: "build", swarm: false}]

    assert {:ok, %{type: :started, command: "ship", run_id: id}} =
             Dispatcher.dispatch(c.id, "/ship now", custom: custom)

    assert Conversations.get_run(id).conversation_id == c.id
    assert_receive {:http_request, _, request}, 10_000
    assert request.body =~ "Complete now"
    assert eventually(fn -> Conversations.get_run(id).status in ["done", "failed"] end)
    assert Conversations.get_run(id).status == "done"
    assert Enum.any?(Conversations.list_messages(c.id), &(&1.content == "Fixture complete."))

    for {text, prompt} <- [
          {"/review", @changes},
          {"/review #12", "Review this: #12\n\n" <> @target},
          {~s|/review the "old parser"; $(touch x)|,
           ~s|Review this: the "old parser"; $(touch x)\n\n| <> @target}
        ] do
      assert {:ok, %{type: :started, command: "review", run_id: review_id}} =
               Dispatcher.dispatch(c.id, text)

      assert eventually(fn -> Conversations.get_run(review_id).status in ["done", "failed"] end)
      assert Conversations.get_run(review_id).status == "done"

      assert %{content: ^prompt} =
               c.id
               |> Conversations.list_messages()
               |> Enum.find(&(&1.role == "user" and &1.run_id == review_id))
    end

    Engine.stop_all(c.id)
  end

  test "workflow aliases launch a real persisted workflow with quoted arguments", %{
    conversation: c
  } do
    source =
      "meta = %{name: \"fixture-launch\", description: \"Fixture\", args: %{target: %{type: :string, required: true}}}\n\"finished\""

    {:ok, definition} = Workflows.parse(source, "project")
    # cli020 A1: the synced Workflows (desktop 4c7c577a) runs a project-scope
    # workflow only in a trusted project.
    {:ok, _project} = Projects.trust(Projects.get!(c.project_id))

    assert {:error, :invalid_workflow_arguments} =
             Dispatcher.dispatch(c.id, "/fixture-launch", workflows: [definition])

    assert Conversations.list_messages(c.id) == []

    assert {:ok, %{type: :started, run_id: id}} =
             Dispatcher.dispatch(c.id, "/fixture-launch target=\"lib web\"",
               workflows: [definition]
             )

    assert Workflows.get_run(id).args["target"] == "lib web"
    assert Conversations.get_run(id).conversation_id == c.id
    assert eventually(fn -> Conversations.get_run(id).status in ["done", "failed"] end)
    assert Conversations.get_run(id).status == "done"
  end

  # pass 77 C-FEAT-7: /btw <question>
  describe "/btw" do
    test "is refused in words while no run has finished", %{conversation: c} do
      assert {:error, {:nothing_to_reply, words}} = Dispatcher.dispatch(c.id, "/btw why?")
      assert words =~ "no finished run"
      assert {:error, :missing_argument} = Dispatcher.dispatch(c.id, "/btw")
    end

    test "threads a follow-up under the last finished run, and a second one under the same",
         %{conversation: c} do
      loopback_chat(c)

      assert {:ok, %{type: :started, run_id: root}} = Dispatcher.dispatch(c.id, "/review")
      assert eventually(fn -> Conversations.get_run(root).status == "done" end)

      assert {:ok, %{type: :started, command: "btw", run_id: first}} =
               Dispatcher.dispatch(c.id, "/btw why?")

      assert eventually(fn -> Conversations.get_run(first).status == "done" end)

      assert {:ok, %{type: :started, run_id: second}} =
               Dispatcher.dispatch(c.id, "/btw and then?")

      assert eventually(fn -> Conversations.get_run(second).status == "done" end)

      replies =
        for m <- Conversations.list_messages(c.id),
            m.role == "user",
            m.reply_to_run_id != nil,
            do: {m.content, m.run_id, m.reply_to_run_id}

      assert {"why?", first, root} in replies
      assert {"and then?", second, root} in replies
      Engine.stop_all(c.id)
    end

    test "a workflow root puts its summary in front of the question", %{conversation: c} do
      loopback_chat(c)
      {:ok, _project} = Projects.trust(Projects.get!(c.project_id))

      {:ok, definition} =
        Workflows.parse(
          "meta = %{name: \"btw-fixture\", description: \"Fixture\", args: %{}}\n\"all done here\"",
          "project"
        )

      assert {:ok, %{type: :started, run_id: wf_id}} =
               Dispatcher.dispatch(c.id, "/btw-fixture", workflows: [definition])

      assert eventually(fn -> Conversations.get_run(wf_id).status == "done" end)

      assert {:ok, %{type: :started, run_id: id}} =
               Dispatcher.dispatch(c.id, "/btw what changed?")

      assert_receive {:http_request, _, request}, 10_000
      assert request.body =~ "[workflow "
      assert request.body =~ "what changed?"
      assert eventually(fn -> Conversations.get_run(id).status == "done" end)

      assert Enum.any?(
               Conversations.list_messages(c.id),
               &(&1.role == "user" and &1.reply_to_run_id == wf_id and
                   &1.content == "what changed?")
             )

      Engine.stop_all(c.id)
    end
  end

  describe "effort review 80" do
    test "A1 key format matches domain and /effort accepts a provider's custom effort key", %{
      conversation: c
    } do
      assert Regex.source(SwarmCode.Commands.effort_key_format()) ==
               Regex.source(SwarmCode.Domain.LLM.Efforts.key_format())

      {:ok, provider} =
        Providers.create(%{
          name: "deepseek-" <> c.id,
          kind: "openai_compatible",
          base_url: "http://127.0.0.1:1/v1",
          api_key: "",
          models: ["m"],
          default_model: "m",
          effort_levels: SwarmCode.Domain.LLM.Efforts.preset("deepseek").levels
        })

      on_exit(fn ->
        Providers.delete(provider)
        Cache.clear()
      end)

      {:ok, conv} =
        Conversations.update(c, %{chat_provider_id: provider.id, chat_model: "m"})

      assert Dispatcher.efforts(conv, :chat) == ["off", "high", "max"]

      assert {:ok, %{type: :updated, value: "off"}} = Dispatcher.dispatch(conv.id, "/effort off")
      assert Conversations.get!(conv.id).effort == "off"
      assert {:error, :invalid_effort} = Dispatcher.dispatch(conv.id, "/effort medium")
    end

    test "A3 /effort validates against the --model override and bare /effort says what is sent",
         %{
           conversation: c
         } do
      prior_effort = Settings.get().default_effort

      on_exit(fn ->
        SessionConfiguration.clear_override()
        SessionConfiguration.clear_env_effort()
        Settings.update(%{default_effort: prior_effort})
        Cache.clear()
      end)

      {:ok, p1} =
        Providers.create(%{
          name: "p1-" <> c.id,
          kind: "openai_compatible",
          base_url: "http://127.0.0.1:1/v1",
          api_key: "",
          models: ["m"],
          default_model: "m",
          effort_levels: SwarmCode.Domain.LLM.Efforts.preset("deepseek").levels
        })

      {:ok, p2} =
        Providers.create(%{
          name: "p2-" <> c.id,
          kind: "openai_compatible",
          base_url: "http://127.0.0.1:1/v1",
          api_key: "",
          models: ["m2"],
          default_model: "m2"
        })

      on_exit(fn ->
        Providers.delete(p1)
        Providers.delete(p2)
        Cache.clear()
      end)

      {:ok, conv} =
        Conversations.update(c, %{chat_provider_id: p1.id, chat_model: "m"})

      # C4: --model override to P2 classic.
      Application.put_env(:swarm_code_daemon, :session_model_override, %{
        provider_id: p2.id,
        model: "m2"
      })

      assert {:ok, %{value: "low"}} = Dispatcher.dispatch(conv.id, "/effort low")
      assert {:error, :invalid_effort} = Dispatcher.dispatch(conv.id, "/effort off")
      assert {:ok, %{type: :report, text: report}} = Dispatcher.dispatch(conv.id, "/effort")

      assert report ==
               "Effort: low (chat model). Levels: low, medium, high, max. /effort <level> sets it."

      # C2/C11: without override, conversation on P2 with unoffered xhigh.
      SessionConfiguration.clear_override()

      {:ok, conv} =
        Conversations.update(Conversations.get!(conv.id), %{
          chat_provider_id: p2.id,
          chat_model: "m2",
          effort: "xhigh"
        })

      assert {:ok, %{type: :report, text: text}} = Dispatcher.dispatch(conv.id, "/effort")

      assert text ==
               "Effort: medium (chat model). xhigh is not offered here. Levels: low, medium, high, max. /effort <level> sets it."

      {:ok, _} = Conversations.update(conv, %{effort: nil})
      {:ok, _} = Settings.update(%{default_effort: "high"})
      Cache.clear()

      assert {:ok, %{type: :report, text: default_text}} = Dispatcher.dispatch(conv.id, "/effort")
      assert String.starts_with?(default_text, "Effort: default · high (chat model). Levels:")
    end

    test "A4 /model and /worker_model move a stored effort the new model lacks", %{
      conversation: c
    } do
      {:ok, classic} =
        Providers.create(%{
          name: "zz-a4-classic-" <> c.id,
          kind: "openai_compatible",
          base_url: "http://127.0.0.1:1/v1",
          api_key: "",
          models: ["c-model"],
          default_model: "c-model"
        })

      {:ok, on} =
        Providers.create(%{
          name: "zz-a4-on-" <> c.id,
          kind: "openai_compatible",
          base_url: "http://127.0.0.1:1/v1",
          api_key: "",
          models: ["on-model"],
          default_model: "on-model",
          effort_levels: SwarmCode.Domain.LLM.Efforts.preset("minimax").levels
        })

      on_exit(fn ->
        Providers.delete(classic)
        Providers.delete(on)
        Cache.clear()
      end)

      {:ok, conv} =
        Conversations.update(c, %{
          chat_provider_id: classic.id,
          chat_model: "c-model",
          effort: "high",
          swarm_effort: "low"
        })

      assert {:ok, %{type: :updated, value: "on-model"}} =
               Dispatcher.dispatch(conv.id, "/model #{on.id}|on-model")

      updated = Conversations.get!(conv.id)
      assert updated.effort == "on"
      assert updated.swarm_effort == "low"

      assert {:ok, %{type: :updated, value: "c-model"}} =
               Dispatcher.dispatch(conv.id, "/model #{classic.id}|c-model")

      assert Conversations.get!(conv.id).effort == "medium"

      {:ok, _} = Conversations.update(Conversations.get!(conv.id), %{effort: "high"})

      assert {:ok, %{type: :updated, value: "c-model"}} =
               Dispatcher.dispatch(conv.id, "/model #{classic.id}|c-model")

      assert Conversations.get!(conv.id).effort == "high"

      {:ok, _} = Conversations.update(Conversations.get!(conv.id), %{effort: nil})

      assert {:ok, %{type: :updated, value: "on-model"}} =
               Dispatcher.dispatch(conv.id, "/model #{on.id}|on-model")

      assert Conversations.get!(conv.id).effort == nil

      assert {:ok, %{type: :updated, value: "on-model"}} =
               Dispatcher.dispatch(conv.id, "/worker_model #{on.id}|on-model")

      assert Conversations.get!(conv.id).swarm_effort == "on"
    end
  end

  defp loopback_chat(conversation) do
    server =
      HTTP.start(fn socket, _request, _index ->
        HTTP.stream(socket, [
          HTTP.sse(%{
            "choices" => [%{"delta" => %{"content" => "Answered."}, "finish_reason" => "stop"}]
          })
        ])
      end)

    on_exit(fn -> HTTP.stop(server) end)

    {:ok, provider} =
      Providers.create(%{
        name: "btw-" <> conversation.id,
        kind: "openai_compatible",
        base_url: server.url <> "/v1",
        api_key: "",
        models: ["fixture"],
        default_model: "fixture"
      })

    {:ok, _} =
      Conversations.update(conversation, %{chat_provider_id: provider.id, chat_model: "fixture"})

    :ok
  end

  defp eventually(fun, attempts \\ 200)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.(),
      do: true,
      else:
        (
          Process.sleep(25)
          eventually(fun, attempts - 1)
        )
  end
end
