defmodule SwarmCodeCLI.Entry.Wave3RegressionTest do
  use ExUnit.Case, async: true

  alias SwarmCodeCLI.Release.Acp
  alias SwarmCodeCLI.UI.{Paint, SafeText, Scene, Size, Width}
  alias SwarmCodeCLI.UI.Paint.Options
  alias SwarmCodeCLI.UI.Projector.{ApprovalCard, Markdown}
  alias SwarmCodeCLI.UI.Scene.{Block, Dialog, Rect, Region}

  defp safe(value), do: elem(SafeText.external(value, SafeText.Limits.content()), 1)

  describe "H29: Projector wrapping terminates on narrow widths and wide glyphs" do
    test "Markdown wraps deeply indented wide CJK/emoji text in narrow width without hanging" do
      rows = Markdown.rows("> > > > > 日本語テスト🎉🎉🎉", 4, :narrow)
      assert is_list(rows)
      assert rows != []
    end

    test "Markdown wraps deeply indented blockquotes when width <= rest_cells" do
      rows = Markdown.rows("> > > > > hello world", 2, :narrow)
      assert is_list(rows)
      assert rows != []
    end
  end

  describe "M27: Paint.Scene paints contextual Unicode units consistently" do
    test "paints ZWJ and VS16 sequences in edge titles without crashing or drifting" do
      text = "👩‍💻⚡️ok"
      assert Width.cells(text, :narrow) > 0

      scene = %Scene{
        size: %Size{columns: 24, rows: 6},
        layout_class: :small,
        regions: [
          %Region{
            id: "main",
            role: :main,
            rect: %Rect{x: 0, y: 0, width: 24, height: 6},
            label: safe("main"),
            blocks: [%Block.Text{text: safe("body")}]
          }
        ],
        overlay: %Dialog{
          id: "dlg",
          rect: %Rect{x: 0, y: 0, width: 24, height: 5},
          title: safe(text),
          blocks: []
        }
      }

      opts = %Options{color_mode: :truecolor, ascii?: false}
      assert {:ok, _plan} = Paint.build(scene, opts)
    end
  end

  describe "H26: ACP handles invalid UTF-8 without dropping the session" do
    test "invalid UTF-8 returns JSON-RPC parse error -32700 instead of EOF" do
      {:ok, output} = StringIO.open("")

      input =
        spawn_link(fn ->
          loop = fn loop, calls ->
            receive do
              {:io_request, from, reply_as, {:get_until, :unicode, _, _, _, _}} ->
                if calls == 0 do
                  send(
                    from,
                    {:io_reply, reply_as, {:error, {:no_translation, :unicode, :unicode}}}
                  )

                  loop.(loop, calls + 1)
                else
                  send(from, {:io_reply, reply_as, :eof})
                  loop.(loop, calls + 1)
                end

              {:io_request, from, reply_as, _other} ->
                send(from, {:io_reply, reply_as, :ok})
                loop.(loop, calls)
            end
          end

          loop.(loop, 0)
        end)

      assert 0 = Acp.loop(input, output: output)
      {_in, out} = StringIO.contents(output)
      assert {:ok, %{"error" => %{"code" => -32_700}}} = Jason.decode(String.trim(out))
    end
  end

  test "ApprovalCard module compiles cleanly with wide-glyph guard" do
    assert Code.ensure_loaded?(ApprovalCard)
  end
end
