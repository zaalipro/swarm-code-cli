defmodule SwarmCodeCLI.Cli020.RunsFramesTonesTest do
  # Runs in frames, stage 2: a run kind's tones (`Theme.tone/3`) and their
  # twins in the eight palettes, dark and light.
  # Not async: put_accent/1 writes a process-wide :persistent_term.
  use ExUnit.Case, async: false

  alias SwarmCodeCLI.UI.{Capabilities, Size, Theme}

  @palettes ~w(carbon aurora dusk ember fjord graphite obsidian paper)a
  @kinds ~w(run_assistant run_goal run_swarm run_workflow run_research_frame
            run_consensus_judge run_ultra)a
  @blended ~w(tint quiet dark dim half)a
  @dark %{
    tint: [0x291A12, 0x211D29, 0x142422, 0x172029, 0x281C22, 0x222618, 0x1F1929],
    quiet: [0x412313, 0x312A41, 0x173732, 0x1D2E41, 0x3E2632, 0x323B1F, 0x2D2041],
    dark: [0x4A2613, 0x372F4A, 0x183F39, 0x1F344A, 0x472A39, 0x394322, 0x32234A],
    dim: [0x753615, 0x544575, 0x1E6157, 0x2A4E75, 0x703E57, 0x57692E, 0x4B3175],
    half: [0xA54817, 0x745DA5, 0x248779, 0x366CA5, 0x9D5379, 0x79933C, 0x6740A5]
  }

  setup do
    Theme.put_accent(nil)
    on_exit(fn -> Theme.put_accent(nil) end)
  end

  defp caps(mode), do: %Capabilities{size: %Size{columns: 80, rows: 24}, color_mode: mode}

  defp value(kind, tone, mode) do
    case Theme.tone(kind, tone, caps(mode)) do
      nil -> nil
      color -> color.value
    end
  end

  defp hex({:rgb, r, g, b}), do: r * 65_536 + g * 256 + b
  defp hex(kind, tone), do: kind |> value(tone, :truecolor) |> hex()

  defp entry(fg, palette, theme, mode) do
    %{foreground: fg, background: nil, modifiers: []}
    |> Theme.palette_entry(palette, theme, mode)
    |> Map.fetch!(:foreground)
  end

  test "the Carbon dark values" do
    for {tone, values} <- @dark do
      assert Enum.map(@kinds, &hex(&1, tone)) == values, "#{tone}"
    end
  end

  test "full is the kind's own colour, ink one value for every kind" do
    for kind <- @kinds -- [:run_research_frame], mode <- ~w(truecolor ansi256 ansi16)a do
      assert Theme.tone(kind, :full, caps(mode)) == Theme.style(kind, caps(mode)).foreground
    end

    assert hex(:run_research_frame, :full) == 0xF27BB8
    assert value(:run_research_frame, :full, :ansi256) == {:indexed, 211}
    assert value(:run_research_frame, :full, :ansi16) == {:ansi, :bright_magenta}

    for kind <- @kinds do
      assert hex(kind, :ink) == 0x121212
      assert value(kind, :ink, :ansi256) == {:indexed, 233}
      assert value(kind, :ink, :ansi16) == {:ansi, :black}
    end
  end

  test "256 and 16 colours, and nothing in monochrome" do
    half = [130, 97, 30, 61, 132, 101, 61]
    assert Enum.map(@kinds, &value(&1, :half, :ansi256)) == Enum.map(half, &{:indexed, &1})

    for kind <- @kinds do
      for {tone, index} <- [tint: 235, quiet: 236, dark: 238, dim: 240],
          do: assert(value(kind, tone, :ansi256) == {:indexed, index})

      assert value(kind, :tint, :ansi16) == nil
      assert value(kind, :quiet, :ansi16) == {:ansi, :black}

      for tone <- ~w(dark dim half)a,
          do: assert(value(kind, tone, :ansi16) == {:ansi, :bright_black})

      for tone <- @blended ++ [:full, :ink],
          do: assert(Theme.tone(kind, tone, caps(:monochrome)) == nil)
    end
  end

  for palette <- @palettes, theme <- [:dark, :light] do
    test "#{palette} #{theme}: the tones follow the palette and stay readable" do
      v = &Theme.palette_value(unquote(palette), unquote(theme), &1)
      light? = unquote(theme) == :light

      for kind <- @kinds do
        if light? do
          for tone <- @blended, do: refute(v.(hex(kind, tone)) == hex(kind, tone))
        end

        full = v.(hex(kind, :full))
        tint = v.(hex(kind, :tint))
        ink = v.(hex(kind, :ink))
        text = Theme.contrast(v.(0xF3F2F0), tint)
        muted = Theme.contrast(v.(0x8C8B88), tint)
        where = "#{kind}: text #{text}, muted #{muted}"

        assert text >= if(light?, do: 12, else: 11), where
        assert muted >= if(light?, do: 4.0, else: 4.5), where
        unless light?, do: assert(Theme.contrast(full, tint) >= 4.0, "#{kind}")
        assert Theme.contrast(ink, full) >= if(light?, do: 2.8, else: 4.1), "#{kind} ink"
      end
    end
  end

  test "a palette blends its own accent over its own page" do
    # dusk: accent F2604E over the page 16131F, half way 0.62.
    assert Theme.palette_value(:dusk, :dark, 0xA54817) == 0x9E433C
    # Carbon light: FF6A1A over F4F3F1 by the light amount of a tint.
    assert Theme.palette_value(:carbon, :light, 0x291A12) == 0xF5EBE4
  end

  test "a working piece in 256 colours takes the palette's accent" do
    for {palette, theme} <- [dusk: :dark, aurora: :dark, fjord: :light] do
      for {kind, full} <- [run_assistant: 0xFF6A1A, run_workflow: 0x4DA3FF] do
        blend = Theme.palette_value(palette, theme, hex(kind, :half))
        refute blend == hex(kind, :half)
        assert Theme.palette_value(palette, theme, full) != full

        assert entry(value(kind, :half, :ansi256), palette, theme, :ansi256) ==
                 {:indexed, Theme.accent_twins(blend).ansi256}
      end
    end

    # The other kinds keep their index in a dark palette.
    assert entry({:indexed, 30}, :dusk, :dark, :ansi256) == {:indexed, 30}
  end

  test "the research frame's pink has light twins" do
    assert entry({:rgb, 0xF2, 0x7B, 0xB8}, :carbon, :light, :truecolor) ==
             {:rgb, 0xBE, 0x18, 0x5D}

    assert entry({:indexed, 211}, :carbon, :light, :ansi256) == {:indexed, 162}
  end

  test "a custom accent: its tones, their twins, and the accent itself" do
    chip = fn ->
      style = Theme.style(:chip_accent, caps(:truecolor))
      Theme.light(style.background.value, :page, :truecolor)
    end

    Theme.put_accent({0x2D, 0xA0, 0xE0})
    assert hex(:run_assistant, :full) == 0x2DA0E0
    # 0x111111 + 0.62 of the way to the accent
    assert hex(:run_assistant, :half) == 0x226A91

    assert value(:run_assistant, :half, :ansi256) ==
             {:indexed, Theme.accent_twins(0x226A91).ansi256}

    assert value(:run_assistant, :half, :ansi16) == {:ansi, :bright_black}
    # other kinds are untouched
    assert hex(:run_swarm, :half) == 0x248779

    for palette <- @palettes, tone <- @blended do
      dark = hex(:run_assistant, tone)
      refute Theme.palette_value(palette, :light, dark) == dark, "#{palette} #{tone}"
    end

    assert Theme.palette_value(:dusk, :dark, 0x2DA0E0) == 0x2DA0E0
    # The accent's chip tint is the same colour as its quiet tone and keeps
    # the light twin it had before the tones (15 % over white).
    assert chip.() == {:rgb, 0xE0, 0xF1, 0xFA}
  end

  test "a custom accent keeps its own indices in 256 colours, whatever the palette" do
    for palette <- @palettes -- [:carbon], theme <- [:dark, :light] do
      swapped = &entry(&1, palette, theme, :ansi256)
      where = "#{palette} #{theme}"

      # B45309 and 5F5FAF have the twins 130 and 61, the `:half` indices of
      # Carbon's orange and blue.
      for {accent, index} <- [{{0xB4, 0x53, 0x09}, 130}, {{0x5F, 0x5F, 0xAF}, 61}] do
        Theme.put_accent(accent)
        focus = Theme.style(:focus, caps(:ansi256)).foreground
        assert focus.value == {:indexed, index}
        assert swapped.(focus.value) == {:indexed, index}, where
      end

      # Here it is the accent's own `:half` that has the index.
      for {accent, index} <- [{{0xF9, 0x73, 0x16}, 130}, {{0x8F, 0x8F, 0xFF}, 61}] do
        Theme.put_accent(accent)
        half = value(:run_assistant, :half, :ansi256)
        assert half == {:indexed, index}
        assert swapped.(half) == half, where
      end

      # An accent that has nothing to do with 61 leaves it to the workflow.
      Theme.put_accent(nil)
      blue = swapped.({:indexed, 61})
      Theme.put_accent({0xF9, 0x73, 0x16})
      assert swapped.({:indexed, 61}) == blue, where
    end
  end

  test "the chip tint of an accent that is a kind's colour stays the accent's" do
    for {accent, light} <- [
          {{0xFF, 0x6A, 0x1A}, {:rgb, 0xFF, 0xE9, 0xDD}},
          {{0x4D, 0xA3, 0xFF}, {:rgb, 0xE4, 0xF1, 0xFF}}
        ] do
      Theme.put_accent(accent)
      chip = Theme.style(:chip_accent, caps(:truecolor)).background.value
      assert Theme.light(chip, :page, :truecolor) == light
      assert entry(chip, :dusk, :dark, :truecolor) == chip
    end
  end

  test "an accent that equals one of its own tones, or another kind's, stays itself" do
    for accent <- [{0x12, 0x12, 0x11}, {0x24, 0x87, 0x79}] do
      Theme.put_accent(accent)
      own = hex(:run_assistant, :full)
      assert Theme.palette_value(:dusk, :dark, own) == own
      assert is_integer(Theme.palette_value(:dusk, :light, own))
    end
  end
end
