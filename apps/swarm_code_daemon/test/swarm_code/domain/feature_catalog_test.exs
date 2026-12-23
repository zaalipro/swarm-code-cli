defmodule SwarmCode.Domain.FeatureCatalogTest do
  use ExUnit.Case, async: false

  alias SwarmCode.Domain.{
    Cache,
    Conversations,
    FeatureCatalog,
    Projects,
    Providers,
    Repo,
    Research,
    Settings
  }

  alias SwarmCode.Protocol.Scope

  setup_all do
    path = Path.join(System.tmp_dir!(), "swarm-features-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    prior = Application.get_env(:swarm_code_daemon, :domain_config_dir)
    Application.put_env(:swarm_code_daemon, :domain_config_dir, Path.join(path, "config"))

    start_supervised!(
      {Repo,
       database: Path.join(path, "fixture.db"), domain_fixture: true, pool_size: 1, log: false}
    )

    Ecto.Migrator.run(
      Repo,
      Application.app_dir(:swarm_code_daemon, "priv/domain_repo/migrations"),
      :up,
      all: true,
      log: false
    )

    on_exit(fn ->
      if prior,
        do: Application.put_env(:swarm_code_daemon, :domain_config_dir, prior),
        else: Application.delete_env(:swarm_code_daemon, :domain_config_dir)

      File.rm_rf!(path)
    end)

    %{path: path}
  end

  setup %{path: path} do
    root = Path.join(path, "project-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, project} = Projects.create(%{name: "Feature test", root_path: root})
    {:ok, conversation} = Conversations.create(project.id)

    %{
      project: project,
      conversation: conversation,
      scope: %Scope{kind: :conversation, id: conversation.id, generation: 0}
    }
  end

  test "a project's usage counts its archived sessions", c do
    {:ok, run} =
      Repo.insert(%SwarmCode.Domain.Conversations.Run{
        conversation_id: c.conversation.id,
        kind: "chat",
        status: "done",
        started_at: DateTime.utc_now(),
        tokens_in: 7
      })

    {:ok, _} = Conversations.set_archived(c.conversation.id, true)
    scope = %Scope{kind: :project, id: c.project.id, generation: 0}
    assert {:ok, %{items: [%{id: id}]}} = FeatureCatalog.query(:usage, scope)
    assert id == run.id
  end

  test "invalid scopes, IDs and limits do not reach database APIs" do
    assert {:error, :invalid_options} =
             FeatureCatalog.query(:schedules, %Scope{kind: :global, id: nil, generation: 0},
               limit: 0
             )

    assert {:error, :invalid_id} =
             FeatureCatalog.query(:schedules, %Scope{kind: :project, id: "bad", generation: 0})

    assert {:error, :invalid_id} = FeatureCatalog.schedule_detail("not-a-uuid")

    assert {:error, :invalid_options} =
             FeatureCatalog.save_schedule(%{"last_run_at" => "2020-01-01"})

    assert {:error, :invalid_options} =
             FeatureCatalog.update_settings(%{"tavily_api_key" => "secret"})
  end

  test "settings mutations use persisted validations and hide credentials" do
    {:ok, _} = Settings.update(%{tavily_api_key: "SECRET-CATALOG-FIXTURE"})
    assert {:ok, _} = FeatureCatalog.update_settings(%{"max_concurrent_agents" => 7})
    assert Settings.get().max_concurrent_agents == 7
    assert {:error, _} = FeatureCatalog.update_settings(%{"max_concurrent_agents" => -2})

    assert {:ok, page} =
             FeatureCatalog.query(:settings, %Scope{kind: :global, id: nil, generation: 0})

    assert is_binary(hd(page.items).detail)
    refute inspect(page) =~ "SECRET-CATALOG-FIXTURE"
    assert {:ok, settings} = FeatureCatalog.settings()
    refute Map.has_key?(settings, :tavily_api_key)
  end

  test "schedule CRUD is persisted, scoped and paginated", c do
    attrs = %{
      "name" => "Catalog task",
      "prompt" => "Review changes",
      "project_id" => c.project.id,
      "timezone" => "Etc/UTC",
      "schedule_kind" => "daily",
      "time_of_day" => "09:00"
    }

    assert {:ok, task} = FeatureCatalog.save_schedule(attrs)

    assert {:ok, changed} =
             FeatureCatalog.save_schedule(
               Map.merge(attrs, %{"id" => task.id, "name" => "Updated"})
             )

    assert changed.id == task.id
    assert changed.name == "Updated"
    assert {:ok, page} = FeatureCatalog.query(:schedules, c.scope, limit: 1)
    assert [%{id: id, title: "Updated", detail: detail}] = page.items
    assert id == task.id
    assert is_binary(detail)
    assert page.next_cursor == nil
    assert {:ok, _} = FeatureCatalog.toggle_schedule(task.id)
    assert {:ok, %{enabled: false}} = FeatureCatalog.schedule_detail(task.id)
    assert {:ok, _} = FeatureCatalog.delete_schedule(task.id)
    assert {:error, :not_found} = FeatureCatalog.schedule_detail(task.id)
  end

  test "workflow catalog resolves project definitions and filters details", c do
    dir = Path.join([c.project.root_path, ".swarm_code", "workflows"])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "catalog-test.exs"),
      "meta = %{name: \"catalog-test\", description: \"Fixture definition\"}\n:ok\n"
    )

    assert {:ok, page} = FeatureCatalog.query(:workflows, c.scope, id: "catalog-test")
    assert [%{id: "catalog-test", title: "catalog-test", detail: detail}] = page.items
    assert detail =~ "Fixture definition"

    assert {:error, :not_found} =
             FeatureCatalog.query(:workflows, c.scope, id: "unknown-definition")
  end

  # cli020 C9 (ux-live-7): a definition's detail is its description and its
  # arguments, never the program source or the raw `meta` JSON.
  test "a workflow's detail is its description and arguments", c do
    dir = Path.join([c.project.root_path, ".swarm_code", "workflows"])
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "c9-args.exs"), """
    meta = %{
      name: "c9-args",
      description: "Review a path",
      args: %{path: %{type: :string, required: true}, depth: %{type: :integer, default: 2}}
    }

    :ok
    """)

    assert {:ok, %{items: [%{detail: detail}]}} =
             FeatureCatalog.query(:workflows, c.scope, id: "c9-args")

    refute detail =~ "defmodule"
    refute detail =~ "meta"
    refute detail =~ "**"

    assert %{"description" => "Review a path", "args" => args} = Jason.decode!(detail)

    assert Enum.sort_by(args, & &1["name"]) == [
             %{"name" => "depth", "required?" => false, "default" => 2},
             %{"name" => "path", "required?" => true, "default" => nil}
           ]
  end

  # cli020 C12 (ux-live-17): a file named like the query beats a deep
  # subsequence match.
  test "@ ranks basename prefix, basename substring, segment prefix, then fuzzy" do
    paths = [
      "priv/repo/migrations/20260101_create_items.exs",
      "lib/admin/semi_final.ex",
      "lib/my_mix_task.ex",
      "lib/m/i.ex",
      "mix.exs",
      "lib/mix/tasks/mix_helper.ex"
    ]

    titles = Enum.map(FeatureCatalog.file_matches(paths, "mi", 10), & &1.title)

    assert titles == [
             "mix.exs",
             "lib/mix/tasks/mix_helper.ex",
             "lib/my_mix_task.ex",
             "lib/admin/semi_final.ex",
             "priv/repo/migrations/20260101_create_items.exs",
             "lib/m/i.ex"
           ]

    assert ["mix.exs"] = Enum.map(FeatureCatalog.file_matches(paths, "MI", 1), & &1.title)
  end

  test "Git and checkpoint reads derive project from scope", c do
    System.cmd("git", ["init", "--quiet", c.project.root_path])
    File.write!(Path.join(c.project.root_path, "new.txt"), "hello")
    project = %Scope{kind: :project, id: c.project.id, generation: 0}
    assert {:ok, page} = FeatureCatalog.query(:changes, project)
    assert Enum.any?(page.items, &(&1.title == "new.txt"))
    # pass70 C8: a conversation's Changes are what its runs changed, not the
    # working tree.
    assert {:ok, %{items: []}} = FeatureCatalog.query(:changes, c.scope)
    assert {:ok, %{items: []}} = FeatureCatalog.query(:checkpoints, c.scope)
  end

  test "pages exclude another project and advance without duplicates", c do
    root = Path.join(c.path, "other-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, other} = Projects.create(%{name: "Other", root_path: root})

    for {name, project} <- [
          {"Visible A", c.project},
          {"Visible B", c.project},
          {"Private task", other}
        ] do
      assert {:ok, _} =
               FeatureCatalog.save_schedule(%{
                 name: name,
                 prompt: "review",
                 project_id: project.id,
                 timezone: "Etc/UTC"
               })
    end

    assert {:ok, first} = FeatureCatalog.query(:schedules, c.scope, limit: 1)
    assert is_binary(first.next_cursor)

    assert {:ok, second} =
             FeatureCatalog.query(:schedules, c.scope, limit: 1, cursor: first.next_cursor)

    assert first.items != second.items
    assert second.next_cursor == nil
    refute inspect(first) <> inspect(second) =~ "Private task"
    assert {:error, :not_found} = FeatureCatalog.query(:schedules, c.scope, id: "not-a-row")
  end

  test "checkpoint detail excludes file contents and restore uses ownership", c do
    target = Path.join(c.project.root_path, "checkpoint.txt")
    File.write!(target, "PRIVATE-CHECKPOINT-CONTENT")

    assert :ok =
             SwarmCode.Domain.Checkpoints.snapshot(%{conversation_id: c.conversation.id}, target)

    File.write!(target, "changed")
    assert {:ok, %{items: [item]}} = FeatureCatalog.query(:checkpoints, c.scope)
    refute item.detail =~ "PRIVATE-CHECKPOINT-CONTENT"
    assert {:ok, %{path: ^target}} = FeatureCatalog.restore_checkpoint(c.conversation.id, item.id)
    assert File.read!(target) == "PRIVATE-CHECKPOINT-CONTENT"
  end

  test "workflow launch executes the real supervisor and persists completion", c do
    # The synced Workflows (desktop 4c7c577) runs a project-scope workflow
    # only in a trusted project.
    {:ok, _project} = Projects.trust(c.project)
    dir = Path.join([c.project.root_path, ".swarm_code", "workflows"])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "catalog-run.exs"),
      "meta = %{name: \"catalog-run\", description: \"No-model workflow\"}\ncomplete(\"catalog-finished\")\n"
    )

    assert {:ok, wf} =
             FeatureCatalog.start_workflow(%{
               conversation_id: c.conversation.id,
               name: "catalog-run"
             })

    assert eventually(fn -> Conversations.get_run(wf.run_id).status == "done" end)
    assert SwarmCode.Domain.Workflows.get_run(wf.run_id).result =~ "catalog-finished"
    assert {:ok, %{items: [_]}} = FeatureCatalog.query(:workflows, c.scope, id: wf.run_id)
  end

  # pass 77 X-2: a workflow row offers only what its status allows.
  test "workflow_actions/1 follows the status table" do
    assert FeatureCatalog.workflow_actions("running") == [:pause, :stop]

    for status <- ["paused", "waiting_user", "interrupted"],
        do: assert(FeatureCatalog.workflow_actions(status) == [:resume, :stop])

    assert FeatureCatalog.workflow_actions("stopped") == [:resume]

    for status <- ["failed", "done", "queued", nil],
        do: assert(FeatureCatalog.workflow_actions(status) == [])
  end

  test "a workflow's row offers the actions of the run's status, none for a failed run", c do
    {:ok, _project} = Projects.trust(c.project)
    dir = Path.join([c.project.root_path, ".swarm_code", "workflows"])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "actions-run.exs"),
      "meta = %{name: \"actions-run\", description: \"No-model workflow\"}\ncomplete(\"finished\")\n"
    )

    assert {:ok, wf} =
             FeatureCatalog.start_workflow(%{
               conversation_id: c.conversation.id,
               name: "actions-run"
             })

    assert eventually(fn -> Conversations.get_run(wf.run_id).status == "done" end)

    for {status, actions} <- [
          {"done", []},
          {"failed", []},
          {"running", [:pause, :stop]},
          {"paused", [:resume, :stop]},
          {"waiting_user", [:resume, :stop]},
          {"interrupted", [:resume, :stop]},
          {"stopped", [:resume]}
        ] do
      {:ok, _} = Conversations.update_run(Conversations.get_run(wf.run_id), %{status: status})
      assert {:ok, %{items: items}} = FeatureCatalog.query(:workflows, c.scope, id: wf.run_id)
      assert %{status: ^status, actions: ^actions} = Enum.find(items, &(&1.id == wf.run_id))
    end
  end

  test "research and schedule scopes cannot widen to unrelated global data", c do
    assert {:ok, task} =
             FeatureCatalog.save_schedule(%{
               name: "Scoped task",
               prompt: "review",
               project_id: c.project.id,
               timezone: "Etc/UTC"
             })

    assert {:error, :invalid_scope} =
             FeatureCatalog.query(:settings, %Scope{kind: :schedule, id: task.id, generation: 0})
  end

  test "research detail exposes bounded result, report and source metadata", c do
    assert {:ok, row} =
             Research.create(%{
               "question" => "Catalog research",
               "level" => "low",
               "project_id" => c.project.id
             })

    File.write!(Research.result_path(row), String.duplicate("result ", 6_000))
    File.write!(Research.report_path(row), "<html><body>designed report</body></html>")

    assert {:ok, _} =
             Research.update(row, %{
               sources: [%{"title" => "Source", "url" => "https://example.test"}]
             })

    assert {:ok, %{items: [item]}} =
             FeatureCatalog.query(:research, c.scope, id: to_string(row.id))

    assert item.detail =~ "designed report"
    assert item.detail =~ "Source"
    assert byte_size(item.detail) <= 16_000
  end

  test "memory library exposes global and project files with edit forms", c do
    assert {:ok, page} = FeatureCatalog.query(:memory, c.scope)
    assert Enum.map(page.items, & &1.id) == ["global", c.project.id]
    assert Enum.all?(page.items, &match?(%{form: %{}}, &1))
    assert Enum.find(page.items, &(&1.id == c.project.id)).status == "empty"

    assert :ok = SwarmCode.Domain.Memory.write(:project, c.project.root_path, "project fact")
    assert {:ok, %{items: items}} = FeatureCatalog.query(:memory, c.scope, id: c.project.id)
    assert hd(items).detail =~ "project fact"
  end

  test "A5 scheduled task edit form offers the task model's levels and keeps a missing stored effort",
       c do
    {:ok, p} =
      Providers.create(%{
        name: "catalog-zz-deepseek-#{System.unique_integer([:positive])}",
        kind: "openai_compatible",
        base_url: "http://127.0.0.1:9/v1",
        models: ["m"],
        default_model: "m",
        effort_levels: SwarmCode.Domain.LLM.Efforts.preset("deepseek").levels
      })

    on_exit(fn ->
      Providers.delete(p)
      Cache.clear()
    end)

    attrs = %{
      "name" => "DeepSeek task",
      "prompt" => "Review changes",
      "project_id" => c.project.id,
      "timezone" => "Etc/UTC",
      "schedule_kind" => "daily",
      "time_of_day" => "09:00",
      "provider_id" => p.id,
      "model" => "m",
      "effort" => "off"
    }

    assert {:ok, task} = FeatureCatalog.save_schedule(attrs)

    assert {:ok, %{items: [item]}} =
             FeatureCatalog.query(:schedules, %Scope{
               kind: :schedule,
               id: task.id,
               generation: 0
             })

    field = Enum.find(item.form["fields"], &(&1["key"] == "effort"))
    assert field["choices"] == ["off", "high", "max"]
    assert field["value"] == "off"
    assert field["hint"] == "Reasoning effort"

    assert {:ok, _updated} =
             FeatureCatalog.save_schedule(
               Map.merge(attrs, %{"id" => task.id, "effort" => "xhigh"})
             )

    assert {:ok, %{items: [item2]}} =
             FeatureCatalog.query(:schedules, %Scope{
               kind: :schedule,
               id: task.id,
               generation: 0
             })

    field2 = Enum.find(item2.form["fields"], &(&1["key"] == "effort"))
    assert field2["choices"] == ["off", "high", "max", "xhigh"]
    assert field2["value"] == "xhigh"

    assert field2["hint"] ==
             "Reasoning effort · xhigh is not offered by this model, runs use high"
  end

  test "A5 scheduled task edit form treats a valid 17th effort key as offered while keeping it in choices",
       c do
    levels =
      for n <- 1..17 do
        key = "level-#{n}"

        %{
          "key" => key,
          "label" => "Level #{n}",
          "hint" => "",
          "body" => %{"reasoning_effort" => key},
          "drop" => []
        }
      end

    {:ok, p} =
      Providers.create(%{
        name: "catalog-zz-17-#{System.unique_integer([:positive])}",
        kind: "openai_compatible",
        base_url: "http://127.0.0.1:9/v1",
        models: ["m17"],
        default_model: "m17",
        effort_levels: levels
      })

    on_exit(fn ->
      Providers.delete(p)
      Cache.clear()
    end)

    attrs = %{
      "name" => "Seventeen task",
      "prompt" => "Review changes",
      "project_id" => c.project.id,
      "timezone" => "Etc/UTC",
      "schedule_kind" => "daily",
      "time_of_day" => "09:00",
      "provider_id" => p.id,
      "model" => "m17",
      "effort" => "level-17"
    }

    assert {:ok, task} = FeatureCatalog.save_schedule(attrs)

    assert {:ok, %{items: [item]}} =
             FeatureCatalog.query(:schedules, %Scope{
               kind: :schedule,
               id: task.id,
               generation: 0
             })

    field = Enum.find(item.form["fields"], &(&1["key"] == "effort"))
    assert field["hint"] == "Reasoning effort"
    assert List.last(field["choices"]) == "level-17"
    assert field["value"] == "level-17"
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      Process.sleep(20)
      eventually(check, attempts - 1)
    end
  end
end
