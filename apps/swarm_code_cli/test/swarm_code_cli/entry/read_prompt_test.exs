defmodule SwarmCodeCLI.Release.ReadPromptTest do
  @moduledoc """
  cli020 B1 (bugs-2, onboarding-7): `-p -` reads a UTF-8 prompt from stdin,
  says what is wrong with one it cannot take, and a `-p PROMPT` with piped
  stdin sends the stdin after the prompt.
  """
  use ExUnit.Case, async: true

  alias SwarmCodeCLI.Release

  defp device(content), do: content |> StringIO.open() |> elem(1)
  defp options(prompt), do: %{mode: :prompt, prompt: prompt, format: :text}

  test "a non-ASCII prompt on stdin is accepted" do
    assert {:ok, %{prompt: "héllo ✓"}} = Release.read_prompt(options("-"), device("héllo ✓"), %{})
  end

  test "an empty stdin, invalid UTF-8 and an oversized prompt each say what is wrong" do
    assert {:error, "the prompt on stdin is empty."} =
             Release.read_prompt(options("-"), device(""), %{})

    assert {:error, "the prompt on stdin is empty."} =
             Release.read_prompt(options("-"), device("  \n"), %{})

    assert {:error, "the prompt on stdin is not UTF-8."} =
             Release.read_prompt(options("-"), device(<<"ab", 0xFF, 0xFE>>), %{})

    big = String.duplicate("é", 140_000)

    assert {:error, "the prompt on stdin is over 256 KiB."} =
             Release.read_prompt(options("-"), device(big), %{})
  end

  test "a prompt with piped stdin appends the stdin block" do
    env = %{"SWARM_STDIN_PIPED" => "1"}

    assert {:ok, %{prompt: prompt}} =
             Release.read_prompt(options("review this"), device("diff --git a b\n+ü\n"), env)

    assert prompt == "review this\n\n<stdin>\ndiff --git a b\n+ü\n\n</stdin>"
  end

  test "piped stdin is read only when the launcher saw a pipe, and an empty one changes nothing" do
    assert {:ok, %{prompt: "hi"}} = Release.read_prompt(options("hi"), device("ignored"), %{})

    assert {:ok, %{prompt: "hi"}} =
             Release.read_prompt(options("hi"), device(""), %{"SWARM_STDIN_PIPED" => "1"})
  end

  test "the prompt and its piped stdin are bounded together" do
    env = %{"SWARM_STDIN_PIPED" => "1"}

    assert {:error, "the prompt and its piped stdin are over 256 KiB."} =
             Release.read_prompt(options("look"), device(String.duplicate("a", 262_140)), env)

    assert {:error, "the prompt on stdin is not UTF-8."} =
             Release.read_prompt(options("look"), device(<<0xFF>>), env)
  end

  describe "a pipe that stays open" do
    @waiting "ncode: waiting for standard input to end; use </dev/null if there is none.\n"

    # A pipe the test holds: it answers a read once `{:push, text}` or `:eof` came.
    defp held_pipe, do: spawn_link(fn -> held_loop("", false, nil) end)

    defp held_loop(buffer, eof?, reader) do
      case held_answer(reader, buffer, eof?) do
        {:reply, {from, ref, _count}, reply, rest} ->
          send(from, {:io_reply, ref, reply})
          held_loop(rest, eof?, nil)

        :wait ->
          receive do
            {:push, text} ->
              held_loop(buffer <> text, eof?, reader)

            :eof ->
              held_loop(buffer, true, reader)

            {:io_request, from, ref, {:get_chars, :unicode, _prompt, count}} ->
              held_loop(buffer, eof?, {from, ref, count})
          end
      end
    end

    defp held_answer(nil, _buffer, _eof?), do: :wait

    defp held_answer({_from, _ref, count} = reader, buffer, eof?) do
      cond do
        String.length(buffer) >= count ->
          {text, rest} = String.split_at(buffer, count)
          {:reply, reader, text, rest}

        eof? and buffer == "" ->
          {:reply, reader, :eof, ""}

        eof? ->
          {:reply, reader, buffer, ""}

        true ->
          :wait
      end
    end

    # What was printed goes to the test as it is written.
    defp error_device do
      test = self()
      spawn_link(fn -> error_loop(test) end)
    end

    defp error_loop(test) do
      receive do
        {:io_request, from, ref, {:put_chars, _encoding, chars}} ->
          send(test, {:said, IO.chardata_to_string(chars)})
          send(from, {:io_reply, ref, :ok})
          error_loop(test)
      end
    end

    defp reading(prompt, pipe, wait_ms) do
      env = %{"SWARM_STDIN_PIPED" => "1"}
      opts = [wait_ms: wait_ms, error: error_device()]
      Task.async(fn -> Release.read_prompt(options(prompt), pipe, env, opts) end)
    end

    test "is said once, and what comes later is still read whole" do
      pipe = held_pipe()
      task = reading("review", pipe, 20)

      assert_receive {:said, @waiting}, 2_000
      refute_receive {:said, _}, 100

      send(pipe, {:push, "é late"})
      send(pipe, {:push, " diff\n"})
      send(pipe, :eof)

      assert {:ok, %{prompt: prompt}} = Task.await(task)
      assert prompt == "review\n\n<stdin>\né late diff\n\n</stdin>"
      refute_received {:said, _}
    end

    test "and that ends without a byte sends the prompt alone" do
      pipe = held_pipe()
      task = reading("review", pipe, 20)
      assert_receive {:said, @waiting}, 2_000
      send(pipe, :eof)
      assert {:ok, %{prompt: "review"}} = Task.await(task)
    end

    test "says nothing once something came, however long the rest takes" do
      pipe = held_pipe()
      send(pipe, {:push, "a"})
      task = reading("review", pipe, 50)
      refute_receive {:said, _}, 200
      send(pipe, {:push, "b"})
      send(pipe, :eof)
      assert {:ok, %{prompt: "review\n\n<stdin>\nab\n</stdin>"}} = Task.await(task)
    end

    test "says nothing when the prompt itself is read from it" do
      pipe = held_pipe()
      task = reading("-", pipe, 20)
      refute_receive {:said, _}, 150
      send(pipe, {:push, "the prompt"})
      send(pipe, :eof)
      assert {:ok, %{prompt: "the prompt"}} = Task.await(task)
    end
  end
end
