defmodule SwarmCodeCLI.UI.Theme do
  @moduledoc """
  Carbon dark as renderer-neutral color values, text prefixes and layout cues.

  A role's text prefix (`FOCUS >`, `[INFO]`, `! WAITING`, the run-kind
  letters) is the colour's stand-in, so it is attached only in `:monochrome`,
  the mode `NO_COLOR` selects; in colour the colour says it and a prefix would
  say it twice (ux M6). Structural `cues` hold in every mode.
  `:reason_required` requires the projector to supply the disabled reason as
  SafeText beside the fixed [DISABLED] prefix. Status words and action availability
  remain projector data; status/1 never invents Retry or Resume permission.
  No colored underline or renderer escape sequences are represented here.

  The canvas is the terminal's own background (ux M11): `:canvas` carries no
  colour, and only surfaces that the design draws as cards fill their cells.
  """
  alias SwarmCodeCLI.UI.{Capabilities, SafeText, Scene}
  alias SwarmCodeCLI.UI.Scene.{Color, Style}
  @modes [:truecolor, :ansi256, :ansi16, :monochrome]
  @carbon_accent 0xFF6A1A
  @carbon_accent_tint 0x3E291D
  # xterm's default 16 colours, for the accent's 16-colour twin.
  @ansi16 [
    black: {0, 0, 0},
    red: {205, 0, 0},
    green: {0, 205, 0},
    yellow: {205, 205, 0},
    blue: {0, 0, 238},
    magenta: {205, 0, 205},
    cyan: {0, 205, 205},
    white: {229, 229, 229},
    bright_black: {127, 127, 127},
    bright_red: {255, 0, 0},
    bright_green: {0, 255, 0},
    bright_yellow: {255, 255, 0},
    bright_blue: {92, 92, 255},
    bright_magenta: {255, 0, 255},
    bright_cyan: {0, 255, 255},
    bright_white: {255, 255, 255}
  ]

  @type run_kind ::
          :assistant | :goal | :swarm | :workflow | :research | :consensus_judge | :ultra

  def roles, do: Style.roles()

  @spec style(Scene.style_role(), Capabilities.t()) :: Style.t()
  def style(role, %Capabilities{color_mode: mode}) when mode in @modes do
    style = role |> base_style(mode) |> Map.put(:role, role)
    if mode == :monochrome, do: style, else: %{style | prefix: nil}
  end

  defp base_style(:border, mode),
    do: %Style{foreground: color(mode, 0x2A2A2A, 236, :bright_black)} |> cue(:border, mode)

  defp base_style(:text_primary, mode),
    do: %Style{foreground: color(mode, 0xF3F2F0, 255, :bright_white)} |> cue(:text_primary, mode)

  defp base_style(:text_muted, mode),
    do: %Style{foreground: color(mode, 0x8C8B88, 245, :white)} |> cue(:text_muted, mode)

  # cli020 E23 (tui-code-13): faint reads at 4.77:1 on the surface and
  # 4.52:1 on the card (WCAG, sRGB), ghost at 3.21:1 and 3.04:1; in 16
  # colours faint is the terminal's white, never its bright black (the page
  # colour of Solarized-style palettes). High contrast makes both muted, bold.
  defp base_style(:text_faint, mode) do
    if high_contrast?(),
      do: %{base_style(:text_muted, mode) | modifiers: [:bold]} |> cue(:text_faint, mode),
      else: %Style{foreground: color(mode, 0x868583, 245, :white)} |> cue(:text_faint, mode)
  end

  # One step below faint: placeholders such as "no tools yet" that must read as
  # absence rather than as content.
  defp base_style(:text_ghost, mode) do
    if high_contrast?(),
      do: %{base_style(:text_muted, mode) | modifiers: [:bold]} |> cue(:text_ghost, mode),
      else:
        %Style{foreground: color(mode, 0x6A6967, 242, :bright_black)} |> cue(:text_ghost, mode)
  end

  defp base_style(:focus, mode),
    do: %Style{foreground: color(mode, 0xFF6A1A, 208, :bright_yellow)} |> cue(:focus, mode)

  defp base_style(:disabled, mode),
    do: %Style{foreground: color(mode, 0x5E5D5A, 240, :bright_black)} |> cue(:disabled, mode)

  defp base_style(:stale, mode),
    do: %Style{foreground: color(mode, 0xF5B400, 220, :bright_yellow)} |> cue(:stale, mode)

  defp base_style(:accent, mode),
    do: %Style{foreground: color(mode, 0xFF6A1A, 208, :bright_yellow)} |> cue(:accent, mode)

  defp base_style(:assistant, mode),
    do: %Style{foreground: color(mode, 0xFF6A1A, 208, :bright_yellow)} |> cue(:assistant, mode)

  defp base_style(:success, mode),
    do: %Style{foreground: color(mode, 0x3DDC5A, 41, :bright_green)} |> cue(:success, mode)

  defp base_style(:warning, mode),
    do: %Style{foreground: color(mode, 0xF5B400, 220, :bright_yellow)} |> cue(:warning, mode)

  defp base_style(:error, mode),
    do: %Style{foreground: color(mode, 0xFF4D4F, 203, :bright_red)} |> cue(:error, mode)

  defp base_style(:info, mode),
    do: %Style{foreground: color(mode, 0x4DA3FF, 75, :bright_blue)} |> cue(:info, mode)

  defp base_style(:workflow, mode),
    do: %Style{foreground: color(mode, 0x4DA3FF, 75, :bright_blue)} |> cue(:workflow, mode)

  defp base_style(:run_assistant, mode),
    do:
      %Style{foreground: color(mode, 0xFF6A1A, 208, :bright_yellow)} |> cue(:run_assistant, mode)

  defp base_style(:run_goal, mode),
    do: %Style{foreground: color(mode, 0xB08CFF, 141, :bright_magenta)} |> cue(:run_goal, mode)

  defp base_style(:run_swarm, mode),
    do: %Style{foreground: color(mode, 0x2FD0B8, 44, :bright_cyan)} |> cue(:run_swarm, mode)

  defp base_style(:run_workflow, mode),
    do: %Style{foreground: color(mode, 0x4DA3FF, 75, :bright_blue)} |> cue(:run_workflow, mode)

  defp base_style(:run_research, mode),
    do: %Style{foreground: color(mode, 0xFF9F45, 215, :yellow)} |> cue(:run_research, mode)

  defp base_style(:run_consensus_judge, mode),
    do:
      %Style{foreground: color(mode, 0xB8E356, 149, :bright_green)}
      |> cue(:run_consensus_judge, mode)

  defp base_style(:run_ultra, mode),
    do: %Style{foreground: color(mode, 0x9B5CFF, 135, :bright_magenta)} |> cue(:run_ultra, mode)

  defp base_style(:agent_lane_1, mode),
    do: %Style{foreground: color(mode, 0x2DD4BF, 44, :cyan)} |> cue(:agent_lane_1, mode)

  defp base_style(:agent_lane_2, mode),
    do: %Style{foreground: color(mode, 0xA78BFA, 141, :magenta)} |> cue(:agent_lane_2, mode)

  defp base_style(:agent_lane_3, mode),
    do: %Style{foreground: color(mode, 0xF59E0B, 214, :yellow)} |> cue(:agent_lane_3, mode)

  defp base_style(:agent_lane_4, mode),
    do: %Style{foreground: color(mode, 0xF472B6, 212, :magenta)} |> cue(:agent_lane_4, mode)

  defp base_style(:agent_lane_5, mode),
    do: %Style{foreground: color(mode, 0x38BDF8, 81, :cyan)} |> cue(:agent_lane_5, mode)

  defp base_style(:canvas, mode), do: %Style{} |> cue(:canvas, mode)

  defp base_style(:surface, mode),
    do: %Style{background: color(mode, 0x191919, 234, :black)} |> cue(:surface, mode)

  defp base_style(:card, mode),
    do: %Style{background: color(mode, 0x1E1E1E, 235, :bright_black)} |> cue(:card, mode)

  defp base_style(:ticks_track, mode),
    do: %Style{foreground: color(mode, 0x3C3C3B, 238, :bright_black)} |> cue(:ticks_track, mode)

  defp base_style(:border_soft, mode),
    do: %Style{foreground: color(mode, 0x2A2A2A, 236, :bright_black)} |> cue(:border_soft, mode)

  defp base_style(:popover, mode),
    do: %Style{background: color(mode, 0x1C1C1C, 234, :black)} |> cue(:popover, mode)

  defp base_style(:hover, mode),
    do: %Style{background: color(mode, 0x262626, 236, :bright_black)} |> cue(:hover, mode)

  defp base_style(:on_accent, mode),
    do:
      %Style{
        foreground: color(mode, 0x111111, 233, :black),
        background: color(mode, 0xFF6A1A, 208, :bright_yellow)
      }
      |> cue(:on_accent, mode)

  defp base_style(:on_warn, mode),
    do:
      %Style{
        foreground: color(mode, 0x111111, 233, :black),
        background: color(mode, 0xF5B400, 220, :bright_yellow)
      }
      |> cue(:on_warn, mode)

  defp base_style(:ultra_a, mode),
    do: %Style{foreground: color(mode, 0xFF5DB1, 205, :bright_magenta)} |> cue(:ultra_a, mode)

  defp base_style(:ultra_b, mode),
    do: %Style{foreground: color(mode, 0x9B5CFF, 135, :bright_magenta)} |> cue(:ultra_b, mode)

  defp base_style(:chip_accent, mode),
    do:
      %Style{
        foreground: color(mode, 0xFF6A1A, 208, :bright_yellow),
        background: color(mode, 0x3E291D, 236, :black)
      }
      |> cue(:chip_accent, mode)

  defp base_style(:chip_ok, mode),
    do:
      %Style{
        foreground: color(mode, 0x3DDC5A, 41, :bright_green),
        background: color(mode, 0x223926, 236, :black)
      }
      |> cue(:chip_ok, mode)

  defp base_style(:chip_warn, mode),
    do:
      %Style{
        foreground: color(mode, 0xF5B400, 220, :bright_yellow),
        background: color(mode, 0x3C331A, 236, :black)
      }
      |> cue(:chip_warn, mode)

  defp base_style(:chip_err, mode),
    do:
      %Style{
        foreground: color(mode, 0xFF4D4F, 203, :bright_red),
        background: color(mode, 0x3E2525, 236, :black)
      }
      |> cue(:chip_err, mode)

  defp base_style(:chip_info, mode),
    do:
      %Style{
        foreground: color(mode, 0x4DA3FF, 75, :bright_blue),
        background: color(mode, 0x25313E, 236, :black)
      }
      |> cue(:chip_info, mode)

  defp base_style(:ext_ts, mode),
    do: %Style{foreground: color(mode, 0x4DA3FF, 75, :bright_blue)} |> cue(:ext_ts, mode)

  defp base_style(:ext_ex, mode),
    do: %Style{foreground: color(mode, 0xA78BFA, 141, :magenta)} |> cue(:ext_ex, mode)

  defp base_style(:ext_js, mode),
    do: %Style{foreground: color(mode, 0xF5B400, 220, :bright_yellow)} |> cue(:ext_js, mode)

  defp base_style(:ext_md, mode),
    do: %Style{foreground: color(mode, 0x3DDC5A, 41, :bright_green)} |> cue(:ext_md, mode)

  defp base_style(:ext_css, mode),
    do: %Style{foreground: color(mode, 0xF472B6, 212, :magenta)} |> cue(:ext_css, mode)

  defp base_style(:ext_json, mode),
    do: %Style{foreground: color(mode, 0xFF9D5C, 215, :yellow)} |> cue(:ext_json, mode)

  defp base_style(:ext_html, mode),
    do: %Style{foreground: color(mode, 0xFF7A59, 209, :bright_red)} |> cue(:ext_html, mode)

  defp base_style(:ext_py, mode),
    do: %Style{foreground: color(mode, 0x38BDF8, 81, :cyan)} |> cue(:ext_py, mode)

  defp base_style(:ext_rs, mode),
    do: %Style{foreground: color(mode, 0xF97316, 208, :bright_yellow)} |> cue(:ext_rs, mode)

  defp base_style(:ext_go, mode),
    do: %Style{foreground: color(mode, 0x22D3EE, 44, :bright_cyan)} |> cue(:ext_go, mode)

  defp base_style(:selection, mode) when mode in [:ansi16, :monochrome],
    do: %Style{modifiers: [:reversed]} |> cue(:selection, mode)

  defp base_style(:selection, mode),
    do:
      %Style{
        foreground: color(mode, 0xF3F2F0, 255, :bright_white),
        background: color(mode, 0x262626, 236, :black)
      }
      |> cue(:selection, mode)

  defp base_style(:plain, mode), do: base_style(:text_primary, mode)

  defp base_style(:title, mode),
    do: base_style(:text_primary, mode) |> Map.put(:modifiers, [:bold])

  defp base_style(:heading, mode),
    do: base_style(:text_primary, mode) |> Map.put(:modifiers, [:bold])

  defp base_style(:body, mode), do: base_style(:text_primary, mode)
  defp base_style(:label, mode), do: base_style(:text_muted, mode)
  defp base_style(:value, mode), do: base_style(:text_primary, mode)
  # Code reads on its own surface: inline code is a chip on the hover fill and
  # a fenced block a card, in the desktop's `.prose-chat code` colours.
  defp base_style(:code, mode),
    do: %Style{
      foreground: color(mode, 0xF3F2F0, 255, :bright_white),
      background: color(mode, 0x262626, 236, :black)
    }

  defp base_style(:link, mode), do: base_style(:info, mode)

  defp base_style(:key, mode),
    do:
      %Style{foreground: color(mode, 0x4DA3FF, 75, :bright_blue)} |> Map.put(:modifiers, [:bold])

  defp base_style(:status, mode), do: base_style(:text_primary, mode)
  defp base_style(:selected, mode), do: base_style(:selection, mode)

  defp base_style(:emphasis, mode),
    do: base_style(:text_primary, mode) |> Map.put(:modifiers, [:bold])

  # ---------------------------------------------------------------- light

  # pass71 V4 (R6): Carbon light, from the desktop's
  # `html[data-theme="carbon"][data-mode="light"]` tokens, keyed by the dark
  # value each one replaces. A colour with no entry (the accent) is the same
  # in both modes.
  @light_rgb %{
    # text, muted, faint, ghost (cli020 E23: faint 4.70/4.94:1 and ghost
    # 3.37/3.54:1 on the light surface and card), disabled
    0xF3F2F0 => 0x1A1A1A,
    0x8C8B88 => 0x6B6A67,
    0x868583 => 0x72706C,
    0x6A6967 => 0x8A8883,
    0x5E5D5A => 0x96948F,
    # border, bar track, elevated, card, popover, hover
    0x2A2A2A => 0xE2E0DC,
    0x3C3C3B => 0xE2E0DC,
    0x191919 => 0xFAF9F7,
    0x1E1E1E => 0xFFFFFF,
    0x1C1C1C => 0xFFFFFF,
    0x262626 => 0xECEBE8,
    # on-accent text, ink on a run kind's chip (`tone/3`), ok, warn, err, info
    0x111111 => 0xFFFFFF,
    0x121212 => 0xFFFFFF,
    0x3DDC5A => 0x16A34A,
    0xF5B400 => 0xB98300,
    0xFF4D4F => 0xDC2626,
    0x4DA3FF => 0x2563EB,
    # lanes
    0x2DD4BF => 0x0F766E,
    0xA78BFA => 0x7C3AED,
    0xF59E0B => 0x92400E,
    0xF472B6 => 0xBE185D,
    0x38BDF8 => 0x0369A1,
    # run kinds and the rest of the dark accents, darkened to read on white
    0xB08CFF => 0x7C3AED,
    0x2FD0B8 => 0x0F766E,
    0xFF9F45 => 0xC2410C,
    0xF27BB8 => 0xBE185D,
    0xB8E356 => 0x4D7C0F,
    0x9B5CFF => 0x7C3AED,
    0xFF5DB1 => 0xBE185D,
    0xFF9D5C => 0xC2410C,
    0xFF7A59 => 0xC2410C,
    0xF97316 => 0xC2410C,
    0x22D3EE => 0x0E7490,
    # chip surfaces: the soft tints on a white card
    0x3E291D => 0xFFE9DD,
    0x223926 => 0xE3F4E8,
    0x3C331A => 0xF7EDD5,
    0x3E2525 => 0xFBE3E3,
    0x25313E => 0xE1EAFB
  }
  @light_page 0xF4F3F1
  @light_text 0x1A1A1A

  # The xterm-256 indices the dark theme uses, and their light twins.
  @light_index %{
    255 => 234,
    245 => 242,
    240 => 246,
    242 => 244,
    236 => 254,
    238 => 253,
    234 => 255,
    235 => 231,
    233 => 231,
    41 => 28,
    220 => 136,
    203 => 160,
    75 => 26,
    44 => 30,
    141 => 92,
    214 => 94,
    212 => 162,
    81 => 25,
    149 => 64,
    135 => 92,
    205 => 162,
    215 => 166,
    209 => 166,
    211 => 162
  }
  @light_index_page 255
  @light_index_text 234

  # ---------------------------------------------------------------- tones

  # A run kind's colour and its `:half` index in 256 colours. Research has its
  # own colour in the frames: its role's orange is too close to the
  # assistant's and to the yellow of an agent that changed no files.
  @research_frame 0xF27BB8
  @tone_kinds %{
    run_assistant: {@carbon_accent, 130},
    run_goal: {0xB08CFF, 97},
    run_swarm: {0x2FD0B8, 30},
    run_workflow: {0x4DA3FF, 61},
    run_research_frame: {@research_frame, 132},
    run_consensus_judge: {0xB8E356, 101},
    run_ultra: {0x9B5CFF, 61}
  }

  # tone => {amount over the dark page, over a light page, 256 colours, 16
  # colours}; `:half` has its index per kind.
  @tones %{
    tint: {0.10, 0.06, 235, nil},
    quiet: {0.20, 0.20, 236, :black},
    dark: {0.24, 0.24, 238, :bright_black},
    dim: {0.42, 0.42, 240, :bright_black},
    half: {0.62, 0.62, nil, :bright_black}
  }

  # Every blended dark value and what it was made from: painting exchanges
  # colours by their dark value, so a tone is found here and blended again
  # over the palette's own page (`toned/3`).
  @tone_of (
             blend = fn rgb, amount ->
               for shift <- [16, 8, 0], reduce: 0 do
                 acc ->
                   channel = rgb |> Bitwise.bsr(shift) |> Bitwise.band(0xFF)
                   acc * 256 + round(0x11 + (channel - 0x11) * amount)
               end
             end

             for {_role, {rgb, _index}} <- @tone_kinds,
                 {tone, {amount, _light, _indexed, _ansi}} <- @tones,
                 into: %{},
                 do: {blend.(rgb, amount), {rgb, tone}}
           )

  @type tone :: :tint | :quiet | :dark | :dim | :half | :full | :ink

  @doc """
  A run kind's colour blended over the page, for the run frames: `:tint` fills
  the selected frame, `:quiet` and `:full` are chip backgrounds, `:ink` the
  text on a `:full` one, `:dim` a frame's edge, `:dark` and `:half` the bar's
  pieces. `kind_role` is a run kind's role or `:run_research_frame`, which is
  no theme role: as a colour, a frame's kind is always
  `tone(kind_role, :full, caps)`. Nil where the terminal has no such colour.
  """
  @spec tone(atom(), tone(), Capabilities.t()) :: Color.t() | nil
  def tone(_kind_role, _tone, %Capabilities{color_mode: :monochrome}), do: nil

  def tone(:run_research_frame, :full, %Capabilities{color_mode: mode}),
    do: plain_color(mode, @research_frame, 211, :bright_magenta)

  def tone(kind_role, :full, caps), do: style(kind_role, caps).foreground

  def tone(_kind_role, :ink, %Capabilities{color_mode: mode}),
    do: plain_color(mode, 0x121212, 233, :black)

  def tone(kind_role, tone, %Capabilities{color_mode: mode}) do
    {rgb, half} = Map.fetch!(@tone_kinds, kind_role)
    {amount, _light, index, ansi} = Map.fetch!(@tones, tone)
    custom = if kind_role == :run_assistant, do: accent()
    blend = tint(custom || rgb, 0x111111, amount)

    cond do
      mode == :ansi16 and is_nil(ansi) -> nil
      index -> plain_color(mode, blend, index, ansi)
      custom -> plain_color(mode, blend, accent_twins(blend).ansi256, ansi)
      true -> plain_color(mode, blend, half, ansi)
    end
  end

  # The value of the dark tone `hex` in `palette` and `mode`, or nil when it is
  # no tone. A custom accent's tones are known only at run time; its `:quiet`
  # is also its chip tint, whose twin `light_accent_tint/2` decides, also when
  # the accent is a kind's own colour.
  defp toned(palette, mode, hex) do
    accent = accent()

    if accent && hex in [accent, tint(accent, 0x111111, 0.2)],
      do: nil,
      else: hex |> tone_source(accent) |> toned_value(palette, mode)
  end

  defp tone_source(hex, accent) do
    case Map.fetch(@tone_of, hex) do
      {:ok, source} ->
        source

      :error when is_integer(accent) ->
        Enum.find_value(@tones, fn {tone, {amount, _light, _index, _ansi}} ->
          if hex == tint(accent, 0x111111, amount), do: {accent, tone}
        end)

      :error ->
        nil
    end
  end

  defp toned_value(nil, _palette, _mode), do: nil

  defp toned_value({kind, tone}, palette, mode) do
    {dark, light, _index, _ansi} = Map.fetch!(@tones, tone)
    amount = if mode == :light, do: light, else: dark
    tint(palette_value(palette, mode, kind), page(palette, mode), amount)
  end

  # ---------------------------------------------------------------- palettes

  # cli020 E27 (competitors-21): the desktop's themes, token by token from
  # `~/dev/swarm-code/assets/css/themes.css` (`--bg-elev`, `--bg-card`,
  # `--bg-hover`, `--popover-bg`, `--border`, `--bar-track`, `--text`,
  # `--text-muted`, `--text-faint`, `--accent`, `--on-accent`, `--ok`,
  # `--warn`, `--err`, `--info`; `page` is `--bg`), keyed by the Carbon dark
  # value each replaces. Aurora's translucent surfaces are composited over its
  # `--bg`; graphite's striped bar track is its stripe colour; a theme whose
  # faint is `var(--text-muted)` has muted faint and ghost. Faint is raised
  # toward `--text` to 4.5:1 and ghost (the desktop has none: its faint) to
  # 3:1 on the surface and the card, as E23 did for Carbon (notes/E.md lists
  # each). Generated by `palettes.py` (lane E scratch) from the CSS.
  @palette_names ~w(carbon aurora dusk ember fjord graphite obsidian paper)a

  @palettes %{
    aurora: %{
      dark: %{
        0x191919 => 0x14192D,
        0x1E1E1E => 0x1B2033,
        0x262626 => 0x22273A,
        0x1C1C1C => 0x141B3A,
        0x2A2A2A => 0x2C3143,
        0x3C3C3B => 0x22273A,
        0xF3F2F0 => 0xE8ECFF,
        0x8C8B88 => 0x9AA6D6,
        0x868583 => 0x9AA6D6,
        0x6A6967 => 0x9AA6D6,
        0x5E5D5A => 0x9AA6D6,
        0xFF6A1A => 0x2DD4BF,
        0x111111 => 0x04231F,
        0x3DDC5A => 0x34D399,
        0xF5B400 => 0xFBBF24,
        0xFF4D4F => 0xFB7185,
        0x4DA3FF => 0x60A5FA,
        page: 0x0A0F24
      },
      light: %{
        0x191919 => 0xF7F9FF,
        0x1E1E1E => 0xFAFBFF,
        0x262626 => 0xFDFEFF,
        0x1C1C1C => 0xFFFFFF,
        0x2A2A2A => 0xD9DDFD,
        0x3C3C3B => 0xDDE1FD,
        0xF3F2F0 => 0x111633,
        0x8C8B88 => 0x5B6390,
        0x868583 => 0x5B6390,
        0x6A6967 => 0x5B6390,
        0x5E5D5A => 0x5B6390,
        0xFF6A1A => 0x0D9488,
        0x111111 => 0xFFFFFF,
        0x3DDC5A => 0x059669,
        0xF5B400 => 0xD97706,
        0xFF4D4F => 0xE11D48,
        0x4DA3FF => 0x2563EB,
        page: 0xEEF2FF
      }
    },
    dusk: %{
      dark: %{
        0x191919 => 0x1B1727,
        0x1E1E1E => 0x221C31,
        0x262626 => 0x2D2540,
        0x1C1C1C => 0x1E1929,
        0x2A2A2A => 0x322A47,
        0x3C3C3B => 0x322A47,
        0xF3F2F0 => 0xF1ECFA,
        0x8C8B88 => 0xA094B8,
        0x868583 => 0x8C829E,
        0x6A6967 => 0x6F6585,
        0x5E5D5A => 0x6A5F80,
        0xFF6A1A => 0xF2604E,
        0x111111 => 0x1D0F0D,
        0x3DDC5A => 0x4ADE80,
        0xF5B400 => 0xFBBF24,
        0xFF4D4F => 0xD92653,
        0x4DA3FF => 0x7AA7FF,
        page: 0x16131F
      },
      light: %{
        0x191919 => 0xF8F6FC,
        0x1E1E1E => 0xFFFFFF,
        0x262626 => 0xE9E4F3,
        0x1C1C1C => 0xFFFFFF,
        0x2A2A2A => 0xDCD5EA,
        0x3C3C3B => 0xDCD5EA,
        0xF3F2F0 => 0x221B33,
        0x8C8B88 => 0x6D6485,
        0x868583 => 0x756D89,
        0x6A6967 => 0x948BA8,
        0x5E5D5A => 0x9B92B0,
        0xFF6A1A => 0xE0523F,
        0x111111 => 0xFFFFFF,
        0x3DDC5A => 0x2F8F4E,
        0xF5B400 => 0xB7791F,
        0xFF4D4F => 0xB91C4C,
        0x4DA3FF => 0x3B5FD9,
        page: 0xF3F0F8
      }
    },
    ember: %{
      dark: %{
        0x191919 => 0x1C1815,
        0x1E1E1E => 0x221D19,
        0x262626 => 0x2C2520,
        0x1C1C1C => 0x1F1A16,
        0x2A2A2A => 0x332A24,
        0x3C3C3B => 0x332A24,
        0xF3F2F0 => 0xF4EDE4,
        0x8C8B88 => 0xA3978A,
        0x868583 => 0x8D847A,
        0x6A6967 => 0x70675D,
        0x5E5D5A => 0x6B6157,
        0xFF6A1A => 0xC9662F,
        0x111111 => 0x1A110B,
        0x3DDC5A => 0x7FB069,
        0xF5B400 => 0xE5A83B,
        0xFF4D4F => 0xE5533D,
        0x4DA3FF => 0x5B9BD5,
        page: 0x171412
      },
      light: %{
        0x191919 => 0xFBF8F3,
        0x1E1E1E => 0xFFFFFF,
        0x262626 => 0xEFE7DD,
        0x1C1C1C => 0xFFFFFF,
        0x2A2A2A => 0xE3D9CC,
        0x3C3C3B => 0xE3D9CC,
        0xF3F2F0 => 0x2A211B,
        0x8C8B88 => 0x7A6C60,
        0x868583 => 0x7B6F65,
        0x6A6967 => 0x9B8E82,
        0x5E5D5A => 0xA3968A,
        0xFF6A1A => 0xD23A1C,
        0x111111 => 0xFFFFFF,
        0x3DDC5A => 0x4F8A3A,
        0xF5B400 => 0xB7791F,
        0xFF4D4F => 0xC8402C,
        0x4DA3FF => 0x2F6FB0,
        page: 0xF6F1EA
      }
    },
    fjord: %{
      dark: %{
        0x191919 => 0x141C25,
        0x1E1E1E => 0x1A2430,
        0x262626 => 0x22303E,
        0x1C1C1C => 0x17202B,
        0x2A2A2A => 0x263442,
        0x3C3C3B => 0x263442,
        0xF3F2F0 => 0xE9F1F8,
        0x8C8B88 => 0x93A6B8,
        0x868583 => 0x7B8C9C,
        0x6A6967 => 0x5F7385,
        0x5E5D5A => 0x5F7385,
        0xFF6A1A => 0x0E9AA8,
        0x111111 => 0x06272B,
        0x3DDC5A => 0x3CCF91,
        0xF5B400 => 0xF0B429,
        0xFF4D4F => 0xF0605D,
        0x4DA3FF => 0x6FB5FF,
        page: 0x0F151C
      },
      light: %{
        0x191919 => 0xF6F9FB,
        0x1E1E1E => 0xFFFFFF,
        0x262626 => 0xE2EAF1,
        0x1C1C1C => 0xFFFFFF,
        0x2A2A2A => 0xD3DEE8,
        0x3C3C3B => 0xD3DEE8,
        0xF3F2F0 => 0x16222E,
        0x8C8B88 => 0x5D7285,
        0x868583 => 0x637382,
        0x6A6967 => 0x8092A2,
        0x5E5D5A => 0x8EA1B2,
        0xFF6A1A => 0x0A9AA6,
        0x111111 => 0xFFFFFF,
        0x3DDC5A => 0x1F8A5B,
        0xF5B400 => 0xB7791F,
        0xFF4D4F => 0xC93C3C,
        0x4DA3FF => 0x2A6FC0,
        page: 0xEEF3F7
      }
    },
    graphite: %{
      dark: %{
        0x191919 => 0x151412,
        0x1E1E1E => 0x201E1A,
        0x262626 => 0x26231E,
        0x1C1C1C => 0x242019,
        0x2A2A2A => 0x2F2B25,
        0x3C3C3B => 0x2F2B25,
        0xF3F2F0 => 0xECE7DC,
        0x8C8B88 => 0xA39B8B,
        0x868583 => 0xA39B8B,
        0x6A6967 => 0xA39B8B,
        0x5E5D5A => 0xA39B8B,
        0xFF6A1A => 0xF5C26B,
        0x111111 => 0x1A1917,
        0x3DDC5A => 0x9BC77D,
        0xF5B400 => 0xF08A4B,
        0xFF4D4F => 0xE06C5B,
        0x4DA3FF => 0x86B7C9,
        page: 0x1A1917
      },
      light: %{
        0x191919 => 0xFAF7F1,
        0x1E1E1E => 0xFFFDF9,
        0x262626 => 0xEFE8DB,
        0x1C1C1C => 0xFFFDF9,
        0x2A2A2A => 0xE2D9C8,
        0x3C3C3B => 0xE2D9C8,
        0xF3F2F0 => 0x221F1B,
        0x8C8B88 => 0x6E6557,
        0x868583 => 0x6E6557,
        0x6A6967 => 0x6E6557,
        0x5E5D5A => 0x6E6557,
        0xFF6A1A => 0xC98A1C,
        0x111111 => 0xFFFDF9,
        0x3DDC5A => 0x6A9E4A,
        0xF5B400 => 0xD9743A,
        0xFF4D4F => 0xC4513F,
        0x4DA3FF => 0x4F8DA3,
        page: 0xF4EFE6
      }
    },
    obsidian: %{
      dark: %{
        0x191919 => 0x0E1117,
        0x1E1E1E => 0x121722,
        0x262626 => 0x171D2A,
        0x1C1C1C => 0x151B28,
        0x2A2A2A => 0x1F2635,
        0x3C3C3B => 0x1C2333,
        0xF3F2F0 => 0xE6E8EE,
        0x8C8B88 => 0x8B93A7,
        0x868583 => 0x8B93A7,
        0x6A6967 => 0x8B93A7,
        0x5E5D5A => 0x8B93A7,
        0xFF6A1A => 0x6366F1,
        0x111111 => 0xFFFFFF,
        0x3DDC5A => 0x22C55E,
        0xF5B400 => 0xF59E0B,
        0xFF4D4F => 0xEF4444,
        0x4DA3FF => 0x38BDF8,
        page: 0x0B0D12
      },
      light: %{
        0x191919 => 0xFFFFFF,
        0x1E1E1E => 0xFFFFFF,
        0x262626 => 0xEEF0F4,
        0x1C1C1C => 0xFFFFFF,
        0x2A2A2A => 0xE3E6EC,
        0x3C3C3B => 0xE6E9F0,
        0xF3F2F0 => 0x14171F,
        0x8C8B88 => 0x667085,
        0x868583 => 0x667085,
        0x6A6967 => 0x667085,
        0x5E5D5A => 0x667085,
        0xFF6A1A => 0x6366F1,
        0x111111 => 0xFFFFFF,
        0x3DDC5A => 0x16A34A,
        0xF5B400 => 0xD97706,
        0xFF4D4F => 0xDC2626,
        0x4DA3FF => 0x0284C7,
        page: 0xF6F7F9
      }
    },
    paper: %{
      dark: %{
        0x191919 => 0x201B15,
        0x1E1E1E => 0x27211A,
        0x262626 => 0x322A21,
        0x1C1C1C => 0x231D17,
        0x2A2A2A => 0x3A3128,
        0x3C3C3B => 0x3A3128,
        0xF3F2F0 => 0xF1E9DC,
        0x8C8B88 => 0xA89B8B,
        0x868583 => 0x91877C,
        0x6A6967 => 0x746A5F,
        0x5E5D5A => 0x6F655A,
        0xFF6A1A => 0xD9664A,
        0x111111 => 0x1C100B,
        0x3DDC5A => 0x8FBF76,
        0xF5B400 => 0xE0B04A,
        0xFF4D4F => 0xE5604D,
        0x4DA3FF => 0x7FA7D8,
        page: 0x1B1712
      },
      light: %{
        0x191919 => 0xFCFAF6,
        0x1E1E1E => 0xFFFDF9,
        0x262626 => 0xEFE9DF,
        0x1C1C1C => 0xFFFDF9,
        0x2A2A2A => 0xE4DCCF,
        0x3C3C3B => 0xE4DCCF,
        0xF3F2F0 => 0x1F1A15,
        0x8C8B88 => 0x6F655A,
        0x868583 => 0x7B7168,
        0x6A6967 => 0x9A8F84,
        0x5E5D5A => 0xA0958A,
        0xFF6A1A => 0xD6634A,
        0x111111 => 0xFFFFFF,
        0x3DDC5A => 0x4C8A3F,
        0xF5B400 => 0xB7791F,
        0xFF4D4F => 0xB5382C,
        0x4DA3FF => 0x3A6EA5,
        page: 0xF7F3EC
      }
    }
  }

  # The Carbon values of the accent and the four status colours in 256
  # colours; a palette's twin there is the nearest index of its own value.
  # The grey ramp keeps Carbon's indices (several Carbon tokens share one).
  @palette_indexed %{
    208 => 0xFF6A1A,
    41 => 0x3DDC5A,
    220 => 0xF5B400,
    203 => 0xFF4D4F,
    75 => 0x4DA3FF
  }

  # The `:half` tones of the two kinds whose colour a palette exchanges.
  @tone_indexed %{130 => {@carbon_accent, 0.62}, 61 => {0x4DA3FF, 0.62}}

  @doc "The palette names, Carbon first."
  @spec palettes() :: [atom()]
  def palettes, do: @palette_names

  @doc """
  cli020 E27: the value of Carbon dark colour `hex` in `palette` and `mode`
  (Carbon light through `light/3`); a colour the palette does not name stays.
  """
  @spec palette_value(atom(), :dark | :light, non_neg_integer()) :: non_neg_integer()
  def palette_value(:carbon, :dark, hex), do: hex

  def palette_value(:carbon, :light, hex) do
    {:rgb, r, g, b} = light(rgb(hex), :text, :truecolor)
    r * 65_536 + g * 256 + b
  end

  def palette_value(palette, mode, hex) do
    case @palettes |> Map.fetch!(palette) |> Map.fetch!(mode) |> Map.fetch(hex) do
      {:ok, value} -> value
      :error -> toned(palette, mode, hex) || untoned_value(mode, hex)
    end
  end

  defp untoned_value(:light, hex), do: palette_value(:carbon, :light, hex)
  defp untoned_value(:dark, hex), do: hex

  defp page(:carbon, mode), do: page_color(mode)

  defp page(palette, mode),
    do: @palettes |> Map.fetch!(palette) |> Map.fetch!(mode) |> Map.fetch!(:page)

  @doc """
  cli020 E27: a painted palette entry in `palette` (`theme` the mode). Carbon
  is `light_entry/2` in light and itself in dark; in light the terminal's own
  page and text become the palette's. 16 colours and monochrome are the
  terminal's own colours, unchanged.
  """
  def palette_entry(entry, :carbon, :dark, _mode), do: entry
  def palette_entry(entry, :carbon, :light, mode), do: light_entry(entry, mode)

  def palette_entry(%{foreground: fg, background: bg} = entry, palette, theme, mode)
      when mode in [:truecolor, :ansi256] do
    %{
      entry
      | foreground: swap(fg, palette, theme, mode, :text),
        background: swap(bg, palette, theme, mode, :page)
    }
  end

  def palette_entry(entry, _palette, _theme, _mode), do: entry

  defp swap(nil, _palette, :dark, _mode, _slot), do: nil

  defp swap(nil, palette, :light, mode, slot) do
    hex =
      case slot do
        :page -> page(palette, :light)
        :text -> palette_value(palette, :light, 0xF3F2F0)
      end

    if mode == :truecolor, do: rgb(hex), else: {:indexed, nearest_index(hex)}
  end

  defp swap({:rgb, r, g, b}, palette, theme, :truecolor, _slot),
    do: rgb(palette_value(palette, theme, r * 65_536 + g * 256 + b))

  defp swap({:indexed, index} = value, palette, theme, :ansi256, slot) do
    case Map.fetch(@palette_indexed, index) do
      {:ok, carbon} -> {:indexed, nearest_index(palette_value(palette, theme, carbon))}
      :error -> swap_tone(value, indexed_tone(index), palette, theme, slot)
    end
  end

  defp swap(value, _palette, _theme, _mode, _slot), do: value

  # The tone behind an index, nil when it is a custom accent's: with one,
  # Carbon's orange is not drawn, and the accent or its own `:half` can have
  # the blue's index.
  defp indexed_tone(index) do
    case {Map.get(@tone_indexed, index), accent()} do
      {nil, _accent} ->
        nil

      {tone, nil} ->
        tone

      {{@carbon_accent, _amount}, _accent} ->
        nil

      {{_kind, amount} = tone, accent} ->
        own = [accent, tint(accent, 0x111111, amount)]
        if index in Enum.map(own, &nearest_index/1), do: nil, else: tone
    end
  end

  defp swap_tone(_value, {kind, amount}, palette, theme, _slot) do
    blend = tint(palette_value(palette, theme, kind), page(palette, theme), amount)
    {:indexed, nearest_index(blend)}
  end

  defp swap_tone(value, nil, _palette, :light, slot), do: light(value, slot, :ansi256)
  defp swap_tone(value, nil, _palette, :dark, _slot), do: value

  defp nearest_index(hex), do: accent_twins(hex).ansi256

  @doc """
  pass71 V4: a painted palette entry in Carbon light. The terminal's own
  background and foreground become the light page and its text, so the light
  theme reads the same on a dark terminal. ANSI-16 and monochrome entries are
  unchanged: their colours are the terminal's own.
  """
  def light_entry(%{foreground: fg, background: bg} = entry, mode)
      when mode in [:truecolor, :ansi256] do
    %{entry | foreground: light(fg, :text, mode), background: light(bg, :page, mode)}
  end

  def light_entry(entry, _mode), do: entry

  @doc "The Carbon light twin of one dark palette value."
  def light(nil, :page, :truecolor), do: rgb(@light_page)
  def light(nil, :text, :truecolor), do: rgb(@light_text)
  def light(nil, :page, :ansi256), do: {:indexed, @light_index_page}
  def light(nil, :text, :ansi256), do: {:indexed, @light_index_text}

  def light({:rgb, r, g, b} = value, _slot, _mode) do
    hex = r * 65_536 + g * 256 + b

    case Map.fetch(@light_rgb, hex) do
      {:ok, twin} ->
        rgb(twin)

      :error ->
        case toned(:carbon, :light, hex) do
          nil -> light_accent_tint(hex, value)
          twin -> rgb(twin)
        end
    end
  end

  def light({:indexed, index} = value, _slot, _mode) do
    case Map.fetch(@light_index, index) do
      {:ok, twin} -> {:indexed, twin}
      :error -> value
    end
  end

  def light(value, _slot, _mode), do: value

  # pass74: the chip tint of a custom accent reads on a white card as the
  # Carbon tint does.
  defp light_accent_tint(hex, value) do
    case accent() do
      nil ->
        value

      accent ->
        if hex == tint(accent, 0x111111, 0.2), do: rgb(tint(accent, 0xFFFFFF, 0.15)), else: value
    end
  end

  defp rgb(hex), do: {:rgb, div(hex, 65_536), rem(div(hex, 256), 256), rem(hex, 256)}

  @doc """
  pass71 V4 (R6): which theme to paint. `SWARM_THEME` (`light` or `dark`)
  wins; otherwise the desktop's settings `mode`; otherwise dark. Pure: the
  caller reads the environment and the settings.
  """
  @spec mode(binary() | nil, term()) :: :dark | :light
  def mode(env, settings_mode), do: mode(env, nil, settings_mode)

  @doc """
  pass73 T2: the start precedence with the `/theme` choice persisted in
  cli.json: `SWARM_THEME` > cli.json `theme` > the desktop settings' `mode`
  > dark. Pure; unknown values fall through to the next source.
  """
  @spec mode(binary() | nil, term(), term()) :: :dark | :light
  def mode(env, preference, settings_mode) do
    normalize_mode(env) || normalize_mode(preference) || normalize_mode(settings_mode) || :dark
  end

  @doc """
  pass73 T2: the theme `SWARM_THEME` forces at every launch, or nil. A live
  `/theme` switch still applies; its confirmation says this one wins at the
  next launch (`switch_words/2`).
  """
  @spec env_mode(binary() | nil) :: :dark | :light | nil
  def env_mode(env), do: normalize_mode(env)

  @doc """
  pass73 T2: the one-line confirmation of a `/theme` switch to `mode`, naming
  the `SWARM_THEME` override when it will win at the next launch.
  """
  @spec switch_words(:dark | :light, binary() | nil) :: binary()
  def switch_words(mode, env) when mode in [:dark, :light] do
    base = "Theme: #{mode} · /theme switches back"

    case normalize_mode(env) do
      nil -> base
      ^mode -> base
      forced -> base <> " · SWARM_THEME=#{forced} still wins at the next launch"
    end
  end

  defp normalize_mode(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "light" -> :light
      "dark" -> :dark
      _ -> nil
    end
  end

  defp normalize_mode(value) when value in [:light, :dark], do: value
  defp normalize_mode(_), do: nil

  # pass74 (§3.8.4, `terminal.accent`): the accent roles — every colour that
  # is Carbon's #FF6A1A, and the chip tint made from it — follow the accent the
  # launch chose. Nil keeps Carbon exactly.
  defp color(mode, @carbon_accent, index, ansi) do
    case accent() do
      nil -> plain_color(mode, @carbon_accent, index, ansi)
      rgb -> accent_color(mode, rgb)
    end
  end

  defp color(mode, @carbon_accent_tint, index, ansi) do
    case accent() do
      nil -> plain_color(mode, @carbon_accent_tint, index, ansi)
      rgb -> plain_color(mode, tint(rgb, 0x111111, 0.2), index, ansi)
    end
  end

  defp color(mode, rgb, index, ansi), do: plain_color(mode, rgb, index, ansi)

  defp accent_color(mode, rgb) do
    twins = accent_twins(rgb)
    plain_color(mode, rgb, twins.ansi256, twins.ansi16)
  end

  defp plain_color(:truecolor, rgb, _index, _ansi),
    do: %Color{
      role: :default,
      value: {:rgb, div(rgb, 65_536), rem(div(rgb, 256), 256), rem(rgb, 256)}
    }

  defp plain_color(:ansi256, _rgb, index, _ansi),
    do: %Color{role: :default, value: {:indexed, index}}

  defp plain_color(:ansi16, _rgb, _index, ansi), do: %Color{role: :default, value: {:ansi, ansi}}
  defp plain_color(:monochrome, _rgb, _index, _ansi), do: nil

  # ---------------------------------------------------------------- contrast

  @contrast_key {__MODULE__, :high_contrast}

  @doc """
  cli020 E23: `terminal.colors` `high_contrast` for the launch (faint and
  ghost drawn as muted, bold). Written by the launcher like the accent.
  """
  @spec put_high_contrast(boolean()) :: :ok
  def put_high_contrast(true), do: :persistent_term.put(@contrast_key, true)

  def put_high_contrast(false) do
    _ = :persistent_term.erase(@contrast_key)
    :ok
  end

  @spec high_contrast?() :: boolean()
  def high_contrast?, do: :persistent_term.get(@contrast_key, false)

  # ---------------------------------------------------------------- accent

  @accent_key {__MODULE__, :accent}

  @doc """
  pass74 (§3.8.4): the launch's accent colour, `{r, g, b}` or nil for
  Carbon's own. Written once by the launcher before the port owner starts
  (a `:persistent_term`, process-wide for the launch).
  """
  @spec put_accent({0..255, 0..255, 0..255} | nil) :: :ok
  def put_accent(nil) do
    _ = :persistent_term.erase(@accent_key)
    :ok
  end

  def put_accent({r, g, b})
      when r in 0..255 and g in 0..255 and b in 0..255 do
    :persistent_term.put(@accent_key, r * 65_536 + g * 256 + b)
  end

  @doc "The accent in use as a 24-bit integer, or nil for Carbon's #FF6A1A."
  @spec accent() :: non_neg_integer() | nil
  def accent, do: :persistent_term.get(@accent_key, nil)

  @doc """
  The 256- and 16-colour twins of an accent colour (nearest by distance in
  RGB; the 256 twin is chosen from the colour cube and the grey ramp, whose
  values do not depend on the terminal's own palette).
  """
  @spec accent_twins(non_neg_integer() | {0..255, 0..255, 0..255}) :: %{
          rgb: non_neg_integer(),
          ansi256: 16..255,
          ansi16: atom()
        }
  def accent_twins({r, g, b}), do: accent_twins(r * 65_536 + g * 256 + b)

  def accent_twins(rgb) when is_integer(rgb) do
    triple = split(rgb)

    %{
      rgb: rgb,
      ansi256: Enum.min_by(16..255, &distance(triple, xterm256(&1))),
      ansi16: @ansi16 |> Enum.min_by(fn {_name, value} -> distance(triple, value) end) |> elem(0)
    }
  end

  @doc """
  The WCAG 2 contrast ratio of two 24-bit colours (1.0–21.0). The settings
  page shows it for an accent on the page colour of the current mode.
  """
  @spec contrast(non_neg_integer(), non_neg_integer()) :: float()
  def contrast(a, b) do
    {hi, lo} =
      Enum.min_max_by([luminance(a), luminance(b)], & &1) |> then(fn {l, h} -> {h, l} end)

    Float.round((hi + 0.05) / (lo + 0.05), 2)
  end

  @doc "The page colour contrast is measured against, per mode."
  @spec page_color(:dark | :light) :: non_neg_integer()
  def page_color(:light), do: @light_page
  def page_color(_dark), do: 0x111111

  defp luminance(rgb) do
    {r, g, b} = split(rgb)

    [r, g, b]
    |> Enum.map(fn channel ->
      c = channel / 255
      if c <= 0.03928, do: c / 12.92, else: :math.pow((c + 0.055) / 1.055, 2.4)
    end)
    |> then(fn [r, g, b] -> 0.2126 * r + 0.7152 * g + 0.0722 * b end)
  end

  defp tint(rgb, base, amount) do
    {r1, g1, b1} = split(rgb)
    {r2, g2, b2} = split(base)
    mix = fn a, b -> round(b + (a - b) * amount) end
    mix.(r1, r2) * 65_536 + mix.(g1, g2) * 256 + mix.(b1, b2)
  end

  defp split(rgb), do: {div(rgb, 65_536), rem(div(rgb, 256), 256), rem(rgb, 256)}

  defp distance({r1, g1, b1}, {r2, g2, b2}),
    do: (r1 - r2) * (r1 - r2) + (g1 - g2) * (g1 - g2) + (b1 - b2) * (b1 - b2)

  @cube [0, 95, 135, 175, 215, 255]

  defp xterm256(index) when index in 16..231 do
    n = index - 16
    {Enum.at(@cube, div(n, 36)), Enum.at(@cube, rem(div(n, 6), 6)), Enum.at(@cube, rem(n, 6))}
  end

  defp xterm256(index) when index in 232..255 do
    level = 8 + (index - 232) * 10
    {level, level, level}
  end

  defp cue(style, :focus, mode),
    do: %{
      style
      | prefix: SafeText.chrome(:focus_marker),
        modifiers: if(mode == :monochrome, do: [:reversed, :bold], else: [:bold])
    }

  defp cue(style, :selection, _mode), do: %{style | prefix: SafeText.chrome(:selection_marker)}

  defp cue(style, :disabled, _mode),
    do: %{style | prefix: SafeText.chrome(:disabled_marker), cues: [:reason_required]}

  defp cue(style, :stale, _mode),
    do: %{style | prefix: SafeText.chrome(:stale_marker), cues: [:border]}

  defp cue(style, :surface, _mode), do: %{style | cues: [:separator]}

  defp cue(style, role, _mode) when role in [:card, :border, :border_soft],
    do: %{style | cues: [:border]}

  defp cue(style, role, _mode) when role in [:text_muted, :text_faint, :text_ghost],
    do: %{style | cues: [:explicit_label]}

  defp cue(style, :accent, _mode), do: %{style | prefix: SafeText.chrome(:accent_marker)}
  defp cue(style, :assistant, _mode), do: %{style | prefix: SafeText.chrome(:run_assistant)}
  defp cue(style, :success, _mode), do: %{style | prefix: SafeText.chrome(:success_marker)}
  defp cue(style, :warning, _mode), do: %{style | prefix: SafeText.chrome(:warning_marker)}
  defp cue(style, :error, _mode), do: %{style | prefix: SafeText.chrome(:error_marker)}
  defp cue(style, :info, _mode), do: %{style | prefix: SafeText.chrome(:info_marker)}
  defp cue(style, :workflow, _mode), do: %{style | prefix: SafeText.chrome(:run_workflow)}
  defp cue(style, :run_assistant, _mode), do: %{style | prefix: SafeText.chrome(:run_assistant)}
  defp cue(style, :run_goal, _mode), do: %{style | prefix: SafeText.chrome(:run_goal)}
  defp cue(style, :run_swarm, _mode), do: %{style | prefix: SafeText.chrome(:run_swarm)}
  defp cue(style, :run_workflow, _mode), do: %{style | prefix: SafeText.chrome(:run_workflow)}
  defp cue(style, :run_research, _mode), do: %{style | prefix: SafeText.chrome(:run_research)}

  defp cue(style, :run_consensus_judge, _mode),
    do: %{style | prefix: SafeText.chrome(:run_consensus_judge)}

  defp cue(style, :run_ultra, _mode), do: %{style | prefix: SafeText.chrome(:run_ultra)}
  defp cue(style, :agent_lane_1, _mode), do: %{style | prefix: SafeText.chrome(:agent_lane_1)}
  defp cue(style, :agent_lane_2, _mode), do: %{style | prefix: SafeText.chrome(:agent_lane_2)}
  defp cue(style, :agent_lane_3, _mode), do: %{style | prefix: SafeText.chrome(:agent_lane_3)}
  defp cue(style, :agent_lane_4, _mode), do: %{style | prefix: SafeText.chrome(:agent_lane_4)}
  defp cue(style, :agent_lane_5, _mode), do: %{style | prefix: SafeText.chrome(:agent_lane_5)}
  defp cue(style, _role, _mode), do: style

  def run_kind(:assistant), do: {SafeText.chrome(:run_assistant), :run_assistant}
  def run_kind(:goal), do: {SafeText.chrome(:run_goal), :run_goal}
  def run_kind(:swarm), do: {SafeText.chrome(:run_swarm), :run_swarm}
  def run_kind(:workflow), do: {SafeText.chrome(:run_workflow), :run_workflow}
  def run_kind(:research), do: {SafeText.chrome(:run_research), :run_research}

  def run_kind(:consensus_judge),
    do: {SafeText.chrome(:run_consensus_judge), :run_consensus_judge}

  def run_kind(:ultra), do: {SafeText.chrome(:run_ultra), :run_ultra}

  @doc """
  The catalogue glyph token that marks a run kind.

  `run_kind/1` keeps the single-letter identity ("S", "G", "W") that rides along
  as a style prefix cue and is what a colourless terminal falls back to; this is
  the design's kind mark, drawn as row text. Every token below is registered in
  `UI.Projector.Support` ASCII glyph table, so a caller resolves it through
  `Support.glyph/2` and gets the ASCII twin when the terminal cannot draw it.
  `:ultra` has no mark of its own in the catalogue and borrows the effort dial:
  ultra is the maximum-effort kind.
  """
  @spec run_mark(run_kind()) :: SafeText.chrome()
  def run_mark(:assistant), do: :assistant_mark
  def run_mark(:goal), do: :glyph_selected
  def run_mark(:swarm), do: :kind_swarm_mark
  def run_mark(:workflow), do: :glyph_workflows
  def run_mark(:research), do: :search_mark
  def run_mark(:consensus_judge), do: :kind_consensus_mark
  def run_mark(:ultra), do: :effort_mark

  def agent_lane(1), do: {SafeText.chrome(:agent_lane_1), :agent_lane_1}
  def agent_lane(2), do: {SafeText.chrome(:agent_lane_2), :agent_lane_2}
  def agent_lane(3), do: {SafeText.chrome(:agent_lane_3), :agent_lane_3}
  def agent_lane(4), do: {SafeText.chrome(:agent_lane_4), :agent_lane_4}
  def agent_lane(5), do: {SafeText.chrome(:agent_lane_5), :agent_lane_5}

  @spec file_type(String.t()) :: Style.role()
  def file_type("ts"), do: :ext_ts
  def file_type("tsx"), do: :ext_ts
  def file_type("ex"), do: :ext_ex
  def file_type("exs"), do: :ext_ex
  def file_type("js"), do: :ext_js
  def file_type("jsx"), do: :ext_js
  def file_type("md"), do: :ext_md
  def file_type("mdx"), do: :ext_md
  def file_type("css"), do: :ext_css
  def file_type("scss"), do: :ext_css
  def file_type("json"), do: :ext_json
  def file_type("html"), do: :ext_html
  def file_type("heex"), do: :ext_html
  def file_type("py"), do: :ext_py
  def file_type("rs"), do: :ext_rs
  def file_type("go"), do: :ext_go
  def file_type(_), do: :text_muted

  def status(:connecting), do: {SafeText.chrome(:status_connecting), :info}
  def status(:empty), do: {SafeText.chrome(:status_empty), :text_muted}
  def status(:loading), do: {SafeText.chrome(:status_loading), :info}
  def status(:running), do: {SafeText.chrome(:status_running), :accent}
  def status(:streaming), do: {SafeText.chrome(:status_streaming), :accent}
  def status(:queued), do: {SafeText.chrome(:status_queued), :warning}
  def status(:waiting_question), do: {SafeText.chrome(:status_waiting_question), :warning}
  def status(:waiting_approval), do: {SafeText.chrome(:status_waiting_approval), :warning}
  def status(:paused), do: {SafeText.chrome(:status_paused), :warning}
  def status(:retrying), do: {SafeText.chrome(:status_retrying), :warning}
  def status(:done), do: {SafeText.chrome(:status_done), :success}
  def status(:failed), do: {SafeText.chrome(:status_failed), :error}
  def status(:stopped), do: {SafeText.chrome(:status_stopped), :text_muted}
  def status(:interrupted), do: {SafeText.chrome(:status_interrupted), :warning}
  def status(:stale), do: {SafeText.chrome(:status_stale), :stale}
  def status(:resyncing), do: {SafeText.chrome(:status_resyncing), :info}
  def status(:disconnected), do: {SafeText.chrome(:status_disconnected), :error}
  def status(:superseded), do: {SafeText.chrome(:status_superseded), :text_muted}
  def status(:mutation_pending), do: {SafeText.chrome(:status_mutation_pending), :info}
end
