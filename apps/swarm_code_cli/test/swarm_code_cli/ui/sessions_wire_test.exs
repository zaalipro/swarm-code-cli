defmodule SwarmCodeCLI.UI.SessionsWireTest do
  @moduledoc """
  The client half of `conversations.page`, `conversations.preview` and
  `conversations.act`: bounded request kinds, bodies with exactly the contract's
  keys, answers decoded into their DTOs, and the fake's answers.
  """
  use ExUnit.Case, async: true

  alias SwarmCode.Protocol.{Message, Scope, ServiceRequest}
  alias SwarmCodeCLI.UI.DataSource.{DTO, Request}
  alias SwarmCodeCLI.UI.DataSource.Daemon.Codec
  alias SwarmCodeCLI.UI.DataSource.Fake.{Script, Sessions}

  @a "00000000-0000-4000-8000-00000000000a"
  @b "00000000-0000-4000-8000-00000000000b"
  @c "00000000-0000-4000-8000-00000000000c"
  @d "00000000-0000-4000-8000-00000000000d"
  @wire "11111111-1111-4111-8111-111111111111"
  @nonce String.duplicate("A", 43)
  @global %Scope{kind: :global, id: nil, generation: 3}
  @now Script.clock_ms()
  @fixture Path.expand("../../fixtures/fake/three_run_script.json", __DIR__)

  defp request(kind, id \\ "sessions-1") do
    {origin, response} =
      case elem(kind, 0) do
        :conversations_page -> {:page, :conversations_page}
        :conversations_preview -> {:preview, :conversation_preview}
        :conversations_act -> {:act, :outcome}
      end

    %Request{
      request_id: id,
      kind: kind,
      scope: @global,
      generation: 3,
      origin: {:sessions, origin},
      deadline: @now + 100_000,
      expected_response: response
    }
  end

  defp script(rows \\ %{}, others \\ %{}) do
    {:ok, script} = Script.decode(File.read!(@fixture))

    conversations =
      Enum.reduce(rows, script.session.conversations, fn {id, attrs}, all ->
        base = %{id: id, title: "Session", created_at: @now, updated_at: @now}
        Map.put(all, id, all |> Map.get(id, base) |> Map.merge(attrs))
      end)

    %{script | session: %{script.session | conversations: conversations, others: others}}
  end

  defp page(script, tab, opts \\ []) do
    kind =
      {:conversations_page, tab, opts[:query], opts[:cursor], opts[:size] || 50, 262_144}

    assert {:ok, body} = Sessions.page(script, request(kind))
    body
  end

  defp act(script, action, ids, title \\ nil) do
    assert {:ok, script, outcome, _counts} =
             Script.command(
               script,
               request({:conversations_act, action, ids, title}, "act-#{action}")
             )

    {script, outcome}
  end

  test "the kinds the page sends are valid, and nothing outside their bounds" do
    for kind <- [
          {:conversations_page, :project, nil, nil, 50, 262_144},
          {:conversations_page, :all, "login", "1|2|" <> @a, 200, 262_144},
          {:conversations_preview, @a, 65_536},
          {:conversations_act, :rename, [@a], "Fix login"},
          {:conversations_act, :archive, [@a, @b], nil}
        ],
        do: assert({:ok, _} = Request.validate(request(kind)))

    for kind <- [
          {:conversations_page, :other, nil, nil, 50, 1},
          {:conversations_page, :project, "", nil, 50, 1},
          {:conversations_page, :project, nil, nil, 201, 1},
          {:conversations_page, :project, nil, nil, 50, 0},
          {:conversations_preview, "nope", 1},
          {:conversations_act, :rename, [@a], nil},
          {:conversations_act, :rename, [@a], "two\nlines"},
          {:conversations_act, :rename, [@a, @b], "x"},
          {:conversations_act, :archive, [@a], "x"},
          {:conversations_act, :archive, [], nil},
          {:conversations_act, :archive, [@a, @a], nil},
          {:conversations_act, :stop, [@a], nil}
        ],
        do: assert({:error, :invalid_request} = Request.validate(request(kind)))

    wrong = %{request({:conversations_preview, @a, 1}) | origin: {:sessions, :page}}
    assert {:error, :invalid_request} = Request.validate(wrong)
  end

  test "each kind goes on the wire with the keys the core admits" do
    for {kind, op, decoded, params} <- [
          {{:conversations_page, :archived, "login", nil, 50, 262_144}, "conversations.page",
           :conversations_page,
           %{
             "tab" => "archived",
             "query" => "login",
             "cursor" => nil,
             "page_size" => 50,
             "byte_limit" => 262_144
           }},
          {{:conversations_preview, @a, 65_536}, "conversations.preview", :conversations_preview,
           %{"conversation_id" => @a, "byte_limit" => 65_536}},
          {{:conversations_act, :rename, [@a], "Fix login"}, "conversations.act",
           :conversations_act, %{"action" => "rename", "ids" => [@a], "title" => "Fix login"}}
        ] do
      assert {:ok, %Message{body: body}} = Codec.request(request(kind), @wire, @nonce, @now)
      assert body == params |> Map.put("op", op) |> Map.put("timeout_ms", 100_000)

      assert {:ok, %ServiceRequest{operation: ^decoded, params: ^params}} =
               ServiceRequest.decode(body, @global)
    end
  end

  test "an act's answer decodes, refusals and all; an older answer has none" do
    wire = %{
      "kind" => "conversations",
      "done" => 3,
      "refused" => [%{"id" => @a, "reason" => "running"}]
    }

    assert {:ok, %DTO.CommandResult{done: 3, refused: [%DTO.ActRefusal{reason: :running}]}} =
             DTO.CommandResult.decode(wire)

    assert {:ok, %DTO.CommandResult{done: nil, refused: []}} =
             DTO.CommandResult.decode(%{"kind" => "history"})

    assert {:error, :invalid_dto} =
             DTO.CommandResult.decode(put_in(wire, ["refused"], [%{"id" => @a, "reason" => "x"}]))
  end

  test "the fake's tabs, their counts and their order" do
    script =
      script(
        %{
          @a => %{pinned_at: @now, updated_at: 1},
          @b => %{updated_at: 2, archived_at: @now},
          @c => %{title: "Newest", updated_at: 3}
        },
        %{
          @wire => %{
            id: @wire,
            title: "Elsewhere",
            created_at: 1,
            updated_at: 4,
            project_id: @nonce,
            project: "shop",
            root_path: "/Users/dev/shop"
          }
        }
      )

    here = page(script, :project)
    assert Enum.map(here.items, & &1.id) == [@a, @c]
    assert {here.project_count, here.archived_count, here.all_count} == {2, 1, 3}
    assert [%{pinned: true, current: true}, %{pinned: false, current: false}] = here.items

    assert [%{id: @b, archived_at: @now}] = page(script, :archived).items
    assert Enum.map(page(script, :all).items, & &1.title) |> List.last() == "Newest"
    assert [%{title: "Newest"}] = page(script, :project, query: "NEW").items
  end

  test "a cursor survives the row it names" do
    rows = %{@a => 4, @c => 3, @b => 2, @d => 1}
    script = script(Map.new(rows, fn {id, at} -> {id, %{updated_at: at}} end))
    first = page(script, :project, size: 2)
    assert Enum.map(first.items, & &1.id) == [@a, @c]

    {script, _} = act(script, :archive, [@c])

    assert %{items: [%{id: @b}, %{id: @d}], next_cursor: nil} =
             page(script, :project, size: 2, cursor: first.next_cursor)
  end

  test "acts answer for each session on its own" do
    # @a is the open session, @b has running work.
    script = script(%{@c => %{queued: 1}, @d => %{held: true}})

    {_, outcome} = act(script, :delete, [@a, @b, @c, @d, @wire])
    assert outcome.status == :accepted
    assert outcome.result.done == 0

    assert Enum.map(outcome.result.refused, &{&1.id, &1.reason}) ==
             [{@a, :open}, {@b, :running}, {@c, :queued}, {@d, :held}, {@wire, :gone}]

    {renamed, outcome} = act(script, :rename, [@b], "Fix login")
    assert outcome.result == %DTO.CommandResult{kind: :conversations, done: 1}
    assert renamed.session.conversations[@b].title == "Fix login"

    {forked, outcome} = act(script, :fork, [@b])
    assert [fork] = outcome.identifiers
    assert forked.session.conversations[fork].title =~ "Fork: "
    assert forked.session.current == script.session.current
  end

  test "a preview names its session, and a gone one is an error body" do
    script = script()

    assert {:ok, %DTO.ConversationPreview{state: :ready, id: @a, items: [_ | _]}} =
             Sessions.preview(script, request({:conversations_preview, @a, 65_536}))

    assert {:ok, %DTO.ConversationPreview{state: :error, id: nil}} =
             Sessions.preview(script, request({:conversations_preview, @wire, 65_536}))
  end
end
