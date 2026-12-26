defmodule SwarmCode.Domain.Engine.ContextTest do
  use ExUnit.Case, async: true

  alias SwarmCode.Domain.Engine.Context

  test "estimate_tokens/1" do
    assert Context.estimate_tokens([%{role: "user", content: String.duplicate("a", 400)}]) == 104
  end

  test "trim/2 drops the oldest messages but keeps two" do
    messages =
      for i <- 1..6, do: %{role: "user", content: String.duplicate("#{i}", 400)}

    trimmed = Context.trim(messages, 150)
    assert length(trimmed) == 2
    assert List.last(trimmed) == List.last(messages)
  end

  test "trim/2 keeps short histories" do
    messages = [%{role: "user", content: "a"}, %{role: "assistant", content: "b"}]
    assert Context.trim(messages, 150) == messages
  end

  test "trim/2 compresses old tool output before dropping messages" do
    big = String.duplicate("x", 4_000)

    messages =
      [%{role: "user", content: "start"}] ++
        for i <- 1..20 do
          %{role: "tool", tool_call_id: "t#{i}", name: "read_file", content: big}
        end

    trimmed = Context.trim(messages, 9_000)

    # Nothing was dropped: compression alone got the history under budget.
    assert length(trimmed) == length(messages)
    assert Context.estimate_tokens(trimmed) <= 9_000

    assert Enum.at(trimmed, 1)[:content] ==
             "[tool output omitted (4000 chars) — re-read the file if needed]"

    # The last 8 messages are never compressed.
    assert trimmed |> Enum.take(-8) |> Enum.all?(&(&1[:content] == big))
  end

  test "trim/2 still drops messages when compression is not enough" do
    big = String.duplicate("x", 4_000)
    messages = for i <- 1..6, do: %{role: "user", content: big <> "#{i}"}

    trimmed = Context.trim(messages, 150)
    assert length(trimmed) == 2
    assert List.last(trimmed) == List.last(messages)
  end

  # -------------------------------------- sakana task 12: exchanges and images

  defp assistant(id, size) do
    %{
      role: "assistant",
      content: String.duplicate("a", size),
      tool_calls: [%{id: id, name: "read_file", args: %{"path" => "lib/a.ex"}}]
    }
  end

  defp result(id, size) do
    %{
      role: "tool",
      tool_call_id: id,
      name: "read_file",
      content: String.duplicate("r", size),
      is_error: false
    }
  end

  defp exchanges(n, size) do
    Enum.flat_map(1..n, fn i ->
      [
        %{role: "user", content: String.duplicate("u", size)},
        assistant("call-#{i}", size),
        result("call-#{i}", size)
      ]
    end)
  end

  test "trimming drops whole tool exchanges, never a lone result" do
    trimmed = Context.trim(exchanges(6, 2_000), 3_000)

    assert Context.estimate_tokens(trimmed) <= 3_000
    refute hd(trimmed)[:role] == "tool"
    assert List.last(trimmed)[:role] == "tool"

    # Every retained result still has the assistant call that produced it.
    ids = for m <- trimmed, m[:role] == "assistant", c <- m[:tool_calls], do: c.id
    results = for m <- trimmed, m[:role] == "tool", do: m[:tool_call_id]
    assert Enum.all?(results, &(&1 in ids))
  end

  test "an assistant message with several calls keeps all of its results" do
    history =
      [%{role: "user", content: String.duplicate("u", 8_000)}] ++
        [
          %{
            role: "assistant",
            content: "",
            tool_calls: [
              %{id: "a", name: "read_file", args: %{}},
              %{id: "b", name: "read_file", args: %{}}
            ]
          },
          result("a", 100),
          result("b", 100),
          %{role: "assistant", content: "done"}
        ]

    trimmed = Context.trim(history, 200)
    refute Enum.any?(trimmed, &(&1[:content] =~ "uuu"))
    ids = for m <- trimmed, m[:role] == "tool", do: m[:tool_call_id]
    assert ids == ["a", "b"] or ids == []
  end

  test "a leading orphan tool result is dropped" do
    history = [
      result("gone", 10),
      %{role: "user", content: "hi"},
      %{role: "assistant", content: "there"}
    ]

    assert Context.trim(history, 120_000) == tl(history)
  end

  test "both provider formatters accept the trimmed history" do
    trimmed = Context.trim(exchanges(6, 2_000), 3_000)

    anthropic = SwarmCode.Domain.LLM.Anthropic.format_messages(trimmed)

    refute match?(
             %{"role" => "user", "content" => [%{"type" => "tool_result"} | _]},
             hd(anthropic)
           )

    openai = SwarmCode.Domain.LLM.OpenAI.format_messages("sys", trimmed)
    tools = Enum.filter(openai, &(&1["role"] == "tool"))
    calls = for m <- openai, m["tool_calls"], c <- m["tool_calls"], do: c["id"]
    assert Enum.all?(tools, &(&1["tool_call_id"] in calls))
  end

  # Spec 51 §6.5: an image costs the tokens the provider charges for it, not
  # `base64_bytes / 4`. An image whose `:tokens` was never stamped is charged
  # the 4 784 ceiling — still bounded, still enough to evict on its own.
  test "images count towards the estimate at the provider's rate, not by their bytes" do
    data = String.duplicate("Z", 40_000)
    plain = %{role: "user", content: "look"}
    with_image = Map.put(plain, :images, [%{mime: "image/png", data: data, name: "a.png"}])

    assert Context.estimate_tokens([with_image]) - Context.estimate_tokens([plain]) == 4_784

    small = Map.put(plain, :images, [%{mime: "image/png", data: data, name: "a.png", tokens: 42}])
    assert Context.estimate_tokens([small]) - Context.estimate_tokens([plain]) == 42

    history = [
      with_image,
      %{role: "user", content: "and this"},
      %{role: "assistant", content: "ok"}
    ]

    trimmed = Context.trim(history, 1_000)
    assert length(trimmed) == 2
    refute Enum.any?(trimmed, &Map.has_key?(&1, :images))
  end

  # ---------------------------------------------------------------- spec 30 §2

  test "a turn with no continuation state estimates exactly as before" do
    plain = %{role: "assistant", content: "hello", tool_calls: []}

    assert Context.estimate_tokens([plain]) ==
             Context.estimate_tokens([Map.put(plain, :provider_blocks, [])])
  end

  test "continuation blocks are counted instead of the content they contain" do
    blocks = [
      %{"type" => "thinking", "thinking" => String.duplicate("t", 400), "signature" => "s"},
      %{"type" => "text", "text" => "hello"}
    ]

    message = %{
      role: "assistant",
      content: "hello",
      tool_calls: [%{id: "c1", name: "read_file", args: %{"path" => "a.ex"}}],
      provider_blocks: blocks
    }

    # The blocks already carry the text and the tool input: counting both would
    # charge this turn twice and evict history that still fits.
    assert Context.estimate_tokens([message]) ==
             div(byte_size(Jason.encode!(blocks)), 4) + 4
  end

  test "an image beside continuation blocks still counts" do
    data = String.duplicate("Z", 4_000)
    blocks = [%{"type" => "text", "text" => "hi"}]

    message = %{
      role: "assistant",
      content: "hi",
      provider_blocks: blocks,
      images: [%{mime: "image/png", data: data, name: "a.png", tokens: 300}]
    }

    assert Context.estimate_tokens([message]) ==
             div(byte_size(Jason.encode!(blocks)), 4) + 300 + 4
  end

  # ------------------------------------------------------------- spec 51 §6.5

  describe "pass45 (spec 51 §6.5)" do
    defp png(width, height) do
      <<0x89, "PNG\r\n", 0x1A, 0x0A, 13::32, "IHDR", width::32, height::32>> <>
        String.duplicate("Z", 64)
    end

    defp screenshot_message(text) do
      binary = png(1_512, 982)

      %{
        role: "user",
        content: text,
        images: [
          %{
            mime: "image/png",
            data: Base.encode64(binary),
            name: "shot.png",
            tokens: SwarmCode.Domain.Attachments.image_tokens(binary, "image/png")
          }
        ]
      }
    end

    # Reader A #10: the finder measured 10 seeded messages at 745 tokens and one
    # 1.5 MB PNG at 500 781 — against a 120 000 budget, which is why turn 1 sent
    # 2 of 12 messages.
    test "one screenshot no longer evicts ten messages" do
      texts = for i <- 1..10, do: %{role: "user", content: "message #{i}"}
      history = texts ++ [screenshot_message("look at this")]

      assert Context.estimate_tokens(history) <= 15_000

      trimmed = Context.trim(history)
      assert length(trimmed) == 11
      assert List.last(trimmed)[:images] != []
    end

    test "24 screenshots and 10 messages still fit the budget" do
      texts = for i <- 1..10, do: %{role: "user", content: "message #{i}"}
      shots = for i <- 1..24, do: screenshot_message("shot #{i}")
      history = texts ++ shots

      assert Context.estimate_tokens(history) < Context.budget()

      trimmed = Context.trim(history)
      assert Enum.all?(texts, &(&1 in trimmed))
    end

    test "budget/0 is the trim budget" do
      # pass 74 K1: 75 % of the 1 000 000-token default window.
      assert Context.budget() == 750_000

      assert Context.trim([%{role: "user", content: "hi"}]) ==
               Context.trim([%{role: "user", content: "hi"}], Context.budget())
    end
  end

  # ------------------------------------------------------------- spec 51 §6.7

  describe "pass45 (spec 51 §6.7)" do
    defp max_size_turn(count, chars) do
      calls = for i <- 1..count, do: %{id: "t#{i}", name: "web_fetch", args: %{}}

      [
        %{role: "user", content: "fetch six pages"},
        Context.count(%{role: "assistant", content: "on it", tool_calls: calls})
      ] ++
        for i <- 1..count do
          Context.count(%{
            role: "tool",
            tool_call_id: "t#{i}",
            name: "web_fetch",
            content: String.duplicate("x", chars)
          })
        end
    end

    # pass 74 K1: at the 120 000 budget these were written for — under the
    # 750 000 default the six results fit as they are.
    test "six max-size tool results in one turn degrade instead of failing" do
      messages = max_size_turn(6, 100_000)
      assert Context.estimate_tokens(messages) > 120_000

      compressed = Context.compress(messages, 120_000)

      assert Context.estimate_tokens(compressed) <= 120_000
      assert length(compressed) == length(messages)
      assert Enum.map(compressed, & &1[:role]) == Enum.map(messages, & &1[:role])

      # The assistant message that carries the calls is untouched: both
      # providers reject a tool result whose call is gone.
      assert Enum.at(compressed, 1)[:content] == "on it"
      assert Enum.at(compressed, 1)[:tool_calls] == Enum.at(messages, 1)[:tool_calls]

      cut = Enum.filter(compressed, &String.contains?(to_string(&1[:content]), "tool output cut"))
      assert cut != []
      assert Enum.all?(cut, &(&1[:role] == "tool"))
      assert hd(cut)[:content] =~ "(100000 chars)"
    end

    test "a second compress/2 is a no-op" do
      once = Context.compress(max_size_turn(6, 100_000), 120_000)
      assert once != max_size_turn(6, 100_000)
      assert Context.compress(once, 120_000) == once
    end
  end

  # ------------------------------------------- the task an agent was given

  describe "the marked task" do
    defp task(content, extra \\ %{}),
      do: Context.pin([Map.merge(%{role: "user", content: content}, extra)])

    # Exchanges whose weight is in the call's arguments, which nothing compresses.
    defp writes(range, bytes) do
      Enum.flat_map(range, fn n ->
        args = %{"path" => "f#{n}", "content" => String.duplicate("x", bytes)}

        [
          %{
            role: "assistant",
            content: "",
            tool_calls: [%{id: "w#{n}", name: "write_file", args: args}]
          },
          %{role: "tool", tool_call_id: "w#{n}", name: "write_file", content: "written"}
        ]
        |> Enum.map(&Context.count/1)
      end)
    end

    test "is the last user message of what an agent starts with" do
      history = [
        %{role: "user", content: "before"},
        %{role: "assistant", content: "yes"},
        %{role: "user", content: "the task"}
      ]

      assert [%{content: "before"} = before, _, %{pinned: 8} = task] = Context.pin(history)
      refute Map.has_key?(before, :pinned)
      assert Context.unpin([before, task]) == [before, %{role: "user", content: "the task"}]

      assert Context.pin([%{role: "assistant", content: "a"}]) == [
               %{role: "assistant", content: "a"}
             ]
    end

    test "stays in front of a history trimmed to what the provider takes" do
      messages = task("write twenty files") ++ writes(1..20, 40_000)
      error = "prompt is too long: 210000 tokens > 200000 maximum"
      budget = Context.overflow_budget(Context.estimate_tokens(messages), 750_000, error)

      {trimmed, rewritten?} = Context.fit(messages, budget)

      assert hd(trimmed) == hd(messages)
      refute rewritten?
      assert length(trimmed) < length(messages)
      assert Context.estimate_tokens(trimmed) <= budget
      # What is left behind it is the newest work, whole.
      assert tl(trimmed) == Enum.take(messages, -length(tl(trimmed)))
      assert Enum.at(trimmed, 1).role == "assistant"

      sent = Context.unpin(trimmed)

      assert [%{"role" => "user"} | _] =
               anthropic = SwarmCode.Domain.LLM.Anthropic.format_messages(sent)

      assert [_system, %{"role" => "user"} | _] =
               openai = SwarmCode.Domain.LLM.OpenAI.format_messages("s", sent)

      # Neither formatter would send the mark, even if it was still there.
      assert SwarmCode.Domain.LLM.Anthropic.format_messages(trimmed) == anthropic
      assert SwarmCode.Domain.LLM.OpenAI.format_messages("s", trimmed) == openai
    end

    test "keeps its place, and what came before it goes first" do
      earlier = for n <- 1..6, do: %{role: "user", content: String.duplicate("#{n}", 4_000)}
      [task] = task("the task")
      work = writes(1..2, 400)

      assert [kept, ^task | ^work] = Context.trim(earlier ++ [task | work], 2_000)
      assert kept == List.last(earlier)
      assert [^task | ^work] = Context.trim(earlier ++ [task | work], 700)
    end

    test "is whole while older messages can go, and while there is no work to spare" do
      earlier = for n <- 1..4, do: %{role: "user", content: String.duplicate("#{n}", 4_000)}
      [task] = task(String.duplicate("t", 32_000))

      # 9,000 of 10,000 tokens are left: over the low-water mark, inside the budget.
      assert List.last(Context.trim(earlier ++ [task], 10_000)) == task
    end

    test "is cut to its share once, and the prefix is stable from then on" do
      budget = 10_000
      [task] = task("BEGIN " <> String.duplicate("ქართული ", 1_600) <> " END")
      assert Context.estimate_tokens([task]) > 0.8 * budget

      {first, rewritten?} = Context.fit([task | writes(1..4, 4_000)], budget)
      cut = hd(first)
      assert rewritten?
      assert Context.estimate_tokens([cut]) <= 0.4 * budget
      assert cut.tokens == Context.count(Map.delete(cut, :tokens)).tokens
      assert String.valid?(cut.content)
      assert String.starts_with?(cut.content, "BEGIN ქართული")
      assert String.ends_with?(cut.content, "ქართული  END")
      assert cut.content =~ "part of this message was left out to fit the context"

      # Step by step: a trim is followed by steps that only add, and none cuts the task again.
      {_last, trims} =
        Enum.reduce(5..40, {first, []}, fn n, {before, trims} ->
          {next, rewritten?} = Context.fit(before ++ writes(n..n, 2_000), budget)
          refute rewritten?
          assert hd(next) == cut
          {next, [List.starts_with?(next, before) | trims]}
        end)

      assert false in trims
      refute Enum.zip(trims, tl(trims)) |> Enum.any?(&(&1 == {false, false}))
    end

    test "gives more than its share when the newest exchange needs the room" do
      budget = 6_000
      [task] = task("BEGIN " <> String.duplicate("t", 8_790) <> " END")
      assert Context.estimate_tokens([task]) < 0.4 * budget
      work = writes(1..1, 17_100)

      assert {[cut | ^work] = fitted, true} = Context.fit([task | work], budget)
      assert Context.estimate_tokens(fitted) <= budget
      assert String.starts_with?(cut.content, "BEGIN ttt")
      assert String.ends_with?(cut.content, "ttt END")
      assert cut.content =~ "part of this message was left out to fit the context"
      assert Context.fit(fitted, budget) == {fitted, false}

      # No exchange is so large that nothing of the task is left.
      assert [%{content: "BEGIN" <> _}, _call, _result] =
               Context.trim([task | writes(1..1, 60_000)], budget)
    end

    test "is not cut for an earlier answer, which goes when both do not fit" do
      answer = Context.count(%{role: "assistant", content: String.duplicate("a", 35_000)})
      [question] = task(String.duplicate("q", 8_000))
      assert Context.fit([answer, question], 10_000) == {[question], false}

      [paste] = task(String.duplicate("p", 300_000))
      assert {[cut], true} = Context.fit([answer, paste], 10_000)
      assert cut == Context.fit_task(paste, 10_000)

      # One that fits beside the task's share is still there to refer to.
      short = Context.count(%{role: "assistant", content: String.duplicate("a", 20_000)})
      assert {[^short, ^cut], true} = Context.fit([short, paste], 10_000)
    end

    test "loses its images before its words, the last image first" do
      images = for n <- 1..4, do: %{mime: "image/png", data: "", name: "#{n}.png", tokens: 1_500}
      [task] = task("what is wrong here?", %{images: images})

      fitted = Context.fit_task(task, 10_000)
      assert Enum.map(fitted.images, & &1.name) == ["1.png", "2.png"]

      assert fitted.content ==
               "what is wrong here?\n[image 3.png omitted to fit the context]" <>
                 "\n[image 4.png omitted to fit the context]"

      # Without an image left it is a plain text message again.
      bare = Context.fit_task(task, 2_000)
      refute Map.has_key?(bare, :images)
      assert bare.content =~ "what is wrong here?\n[image 1.png omitted"

      long = Context.fit_task(%{task | content: String.duplicate("w", 40_000)}, 10_000)
      refute Map.has_key?(long, :images)
      assert Context.estimate_tokens([long]) <= 4_000
    end

    test "loses a report in front of it before the user's own words" do
      [task] = task("my question")
      report = String.duplicate("report ", 4_000)
      with_report = %{task | content: report <> "\n\n" <> task.content}

      fitted = Context.fit_task(with_report, 10_000)
      assert String.starts_with?(fitted.content, "report report")
      assert fitted.content =~ "left out to fit the context"
      assert String.ends_with?(fitted.content, "my question")
      assert Context.estimate_tokens([fitted]) <= 4_000

      # A second, smaller share takes from the report again.
      again = Context.fit_task(fitted, 5_000)
      assert String.ends_with?(again.content, "my question")
      assert length(String.split(again.content, "left out to fit")) == 2
      assert Context.fit_task(again, 5_000) == again
    end
  end

  test "compressing goes down far enough not to run again on the next step" do
    start = Context.count(%{role: "user", content: "start"})
    old = for n <- 1..30, do: Context.count(result("t#{n}", 4_000))
    {messages, true} = Context.fit([start | old], 25_000)
    assert Context.estimate_tokens(messages) <= 17_500

    # Seven more results of about 1,000 tokens fit before the budget is reached again.
    Enum.reduce(31..37, messages, fn n, before ->
      grown = before ++ [Context.count(result("t#{n}", 4_000))]
      assert Context.fit(grown, 25_000) == {grown, false}, "result #{n} was trimmed again"
      grown
    end)
  end
end
