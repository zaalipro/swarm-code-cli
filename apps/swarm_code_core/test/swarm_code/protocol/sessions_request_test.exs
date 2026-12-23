defmodule SwarmCode.Protocol.SessionsRequestTest do
  @moduledoc "The /sessions page's three operations: exact keys, bounds, scopes."
  use ExUnit.Case, async: true

  alias SwarmCode.Protocol.{Scope, ServiceRequest}

  @a "11111111-1111-4111-8111-111111111111"
  @b "22222222-2222-4222-8222-222222222222"
  @global %Scope{kind: :global, id: nil, generation: 3}

  defp page(overrides \\ %{}),
    do:
      Map.merge(
        %{
          "op" => "conversations.page",
          "timeout_ms" => 5000,
          "tab" => "project",
          "query" => nil,
          "cursor" => nil,
          "page_size" => 50,
          "byte_limit" => 262_144
        },
        overrides
      )

  defp act(overrides),
    do:
      Map.merge(
        %{
          "op" => "conversations.act",
          "timeout_ms" => 5000,
          "action" => "archive",
          "ids" => [@a],
          "title" => nil
        },
        overrides
      )

  defp ok?(body, scope \\ @global), do: match?({:ok, _}, ServiceRequest.decode(body, scope))

  test "each operation round-trips" do
    preview = %{
      "op" => "conversations.preview",
      "timeout_ms" => 5000,
      "conversation_id" => @a,
      "byte_limit" => 65_536
    }

    for body <- [page(), page(%{"tab" => "all", "query" => "rate"}), preview, act(%{})] do
      assert {:ok, request} = ServiceRequest.decode(body, @global)
      assert {:ok, ^body} = ServiceRequest.encode(request, @global)
    end
  end

  test "a page's tab, search, cursor and size are bounded" do
    for tab <- ~w(project archived all), do: assert(ok?(page(%{"tab" => tab})))
    refute ok?(page(%{"tab" => "pinned"}))
    refute ok?(page(%{"tab" => nil}))
    refute ok?(page(%{"query" => ""}))
    refute ok?(page(%{"query" => String.duplicate("a", 201)}))
    assert ok?(page(%{"cursor" => "0|1734955200000000|" <> @a}))
    refute ok?(page(%{"cursor" => String.duplicate("a", 257)}))
    assert ok?(page(%{"page_size" => 200}))
    refute ok?(page(%{"page_size" => 201}))
    refute ok?(Map.put(page(), "filter", "x"))
    refute ok?(Map.delete(page(), "query"))
  end

  test "an act takes 1 to 100 different ids; rename and fork take one" do
    ids = for n <- 1..101, do: "11111111-1111-4111-8111-" <> String.pad_leading("#{n}", 12, "0")

    for action <- ~w(pin unpin archive unarchive export delete) do
      assert ok?(act(%{"action" => action, "ids" => Enum.take(ids, 100)})), action
      refute ok?(act(%{"action" => action, "ids" => ids})), action
      refute ok?(act(%{"action" => action, "ids" => []})), action
    end

    refute ok?(act(%{"ids" => [@a, @a]}))
    refute ok?(act(%{"ids" => ["nope"]}))
    refute ok?(act(%{"action" => "stop"}))
    assert ok?(act(%{"action" => "fork"}))
    refute ok?(act(%{"action" => "fork", "ids" => [@a, @b]}))
    refute ok?(act(%{"action" => "rename", "ids" => [@a, @b], "title" => "x"}))
  end

  test "a title is one line of 1 to 120 characters and only rename has one" do
    rename = &act(%{"action" => "rename", "title" => &1})
    assert ok?(rename.("Fix login"))
    assert ok?(rename.(String.duplicate("界", 120)))
    refute ok?(rename.(String.duplicate("a", 121)))
    refute ok?(rename.("   "))
    refute ok?(rename.("two\nlines"))
    refute ok?(rename.(nil))
    refute ok?(act(%{"title" => "x"}))
    # 120 characters can still be too many bytes: joined emoji.
    refute ok?(rename.(String.duplicate("👩‍👩‍👧‍👦", 100)))
  end

  test "a run's scope is not theirs" do
    run = %Scope{kind: :run, id: @b, generation: 3}
    refute ok?(page(), run)
    refute ok?(act(%{}), run)
  end
end
