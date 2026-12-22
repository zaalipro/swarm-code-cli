defmodule SwarmCode.Settings.Registry.Terminal do
  @moduledoc false
  # §2.14–§2.17 This terminal: the cli.json preferences (scope :cli) and the
  # terminal's facts. Created by S1 for the tag `c74-S1-core`; U3 owns it after
  # (pass74 U3-1: groups for the pages' headings; the accent's validator).
  import SwarmCode.Settings.Registry.Build

  @next_launch "Applies at the next launch."

  @appearance [
    cli("terminal.theme", :appearance, "Theme",
      group: "theme",
      description:
        "Follow the desktop app's mode, or pick one. Applies at once; SWARM_THEME wins at the next launch.",
      storage: {:cli, "theme"},
      type: :enum,
      choices:
        choices([
          {"follow", "Follow the desktop app"},
          {"dark", "Dark"},
          {"light", "Light"}
        ]),
      default: "follow",
      layers: [:env, :cli, :global, :default],
      env: ["SWARM_THEME"],
      follows: "desktop.mode",
      applies: :at_once,
      synonyms: ["theme", "dark mode", "light mode", "colour theme"],
      parity: "CLI /theme"
    ),
    # cli020 E27: the desktop's themes, each dark and light (`terminal.theme`
    # keeps the mode).
    cli("terminal.palette", :appearance, "Palette",
      group: "colour and glyphs",
      description: "The ncode app's themes, in the terminal; dark or light follows Theme.",
      storage: {:cli, "palette"},
      type: :enum,
      choices:
        choices([
          {"carbon", "Carbon"},
          {"aurora", "Aurora"},
          {"dusk", "Dusk"},
          {"ember", "Ember"},
          {"fjord", "Fjord"},
          {"graphite", "Graphite"},
          {"obsidian", "Obsidian"},
          {"paper", "Paper"}
        ]),
      default: "carbon",
      applies: :at_once,
      synonyms: ["palette", "colour theme", "themes", "aurora", "dusk", "ember", "fjord", "paper"],
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.colors", :appearance, "Colours",
      group: "colour and glyphs",
      description:
        "#{@next_launch} NO_COLOR (set and not empty) wins; auto probes COLORTERM and TERM; high contrast probes too and draws faint text as muted.",
      storage: {:cli, "colors"},
      type: :enum,
      choices:
        choices([
          {"auto", "auto"},
          {"truecolor", "truecolor"},
          {"256", "256"},
          {"16", "16"},
          {"none", "none"},
          # cli020 E23: the probed colours with faint and ghost text as muted, bold.
          {"high_contrast", "high contrast"}
        ]),
      default: "auto",
      layers: [:env, :cli, :default],
      env: ["NO_COLOR"],
      applies: :next_launch,
      synonyms: ["colours", "colors", "no color"],
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.glyphs", :appearance, "Glyphs",
      group: "colour and glyphs",
      description: "#{@next_launch} SWARM_ASCII=1 wins (ascii).",
      storage: {:cli, "glyphs"},
      type: :enum,
      choices:
        choices([
          {"auto", "auto"},
          {"rich", "rich"},
          {"measured", "measured"},
          {"ascii", "ascii"}
        ]),
      default: "auto",
      layers: [:env, :cli, :default],
      env: ["SWARM_ASCII"],
      applies: :next_launch,
      synonyms: ["ascii"],
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.ambiguous_width", :appearance, "Ambiguous-width characters",
      group: "colour and glyphs",
      description: @next_launch,
      storage: {:cli, "ambiguous_width"},
      type: :enum,
      choices: choices([{"narrow", "narrow"}, {"wide", "wide"}]),
      default: "narrow",
      applies: :next_launch,
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.reduced_motion", :appearance, "Reduced motion",
      group: "colour and glyphs",
      description: "#{@next_launch} Over SSH the default is on.",
      storage: {:cli, "reduced_motion"},
      type: :toggle,
      default: false,
      applies: :next_launch,
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.accent", :appearance, "Accent colour",
      group: "colour and glyphs",
      description:
        "The focus bar, caret, hint badges and the assistant's colour. #{@next_launch} Below 4.5:1 contrast warns, never blocks.",
      storage: {:cli, "accent"},
      type: :color,
      validate: [:hex_color],
      example: "#2DD4BF",
      nullable: true,
      null_label: "Carbon (#FF6A1A)",
      applies: :next_launch,
      synonyms: ["accent"],
      since: :c74,
      parity: "NEW"
    ),
    link(
      "terminal.desktop_theme_link",
      :appearance,
      "The desktop app's theme",
      :desktop,
      "desktop.theme"
    )
  ]

  @layout [
    cli("terminal.panel", :layout, "Side panel",
      group: "layout",
      description:
        "Applies at once; Ctrl-B cycles it. Auto shows it once two agents work or something needs you.",
      storage: {:cli, "panel"},
      type: :enum,
      choices:
        choices([
          {"auto", "auto"},
          {"full", "full"},
          {"compact", "compact"},
          {"hidden", "hidden"}
        ]),
      default: "auto",
      applies: :at_once,
      synonyms: ["panel", "side panel"],
      parity: "CLI /panel"
    ),
    cli("terminal.composer_rows", :layout, "Composer height",
      group: "layout",
      description: "Rows at launch; Ctrl-↑/↓ still adjust it.",
      storage: {:cli, "composer_rows"},
      type: :integer,
      unit: :rows,
      min: 1,
      max: 8,
      default: 3,
      applies: :at_once,
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.inspector_width", :layout, "Inspector width",
      group: "layout",
      storage: {:cli, "inspector_width"},
      type: :enum,
      choices:
        choices([
          {"compact", "compact", "38"},
          {"default", "default", "46"},
          {"wide", "wide", "56"}
        ]),
      default: "default",
      applies: :at_once,
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.show_diffs", :layout, "Show diffs",
      group: "transcript",
      description: "Off draws every tool row on one line.",
      storage: {:cli, "show_diffs"},
      type: :toggle,
      default: true,
      applies: :at_once,
      synonyms: ["diffs", "diff"],
      parity: "CLI /diff"
    ),
    cli("terminal.tool_calls", :layout, "Tool calls",
      group: "transcript",
      description: "How much of the agents' tool calls the conversation shows.",
      storage: {:cli, "tool_calls"},
      type: :enum,
      choices: choices([{"minimal", "minimal"}, {"medium", "medium"}, {"verbose", "verbose"}]),
      default: "verbose",
      applies: :at_once,
      synonyms: ["tool calls", "tool rows", "logs", "quiet"],
      since: :c74,
      parity: "CLI /logs"
    ),
    cli("terminal.agent_summaries", :layout, "AI status lines",
      group: "transcript",
      description:
        "One short AI-written line beside each live agent in the panel; off draws the plain rule sentence.",
      storage: {:cli, "agent_summaries"},
      type: :toggle,
      default: true,
      applies: :at_once,
      synonyms: ["summaries", "status lines", "ai status", "agent status"],
      parity: "CLI /panel summaries"
    ),
    cli("terminal.notice_seconds", :layout, "Notices stay for",
      group: "transcript",
      storage: {:cli, "notice_seconds"},
      type: :duration,
      unit: :s,
      min: 2,
      max: 30,
      default: 6,
      applies: :at_once,
      since: :c74,
      parity: "NEW"
    ),
    # cli020 E26 (D3): how a turn that needs you, or ends, reaches you.
    cli("terminal.notify", :layout, "Notify",
      group: "notices",
      description:
        "When a run needs you or a turn ends while you look away: auto picks what the terminal supports.",
      storage: {:cli, "notify"},
      type: :enum,
      choices:
        choices([
          {"auto", "auto"},
          {"bell", "the terminal bell"},
          {"osc9", "a terminal notification (OSC 9)"},
          {"os", "a macOS notification"},
          {"off", "off"}
        ]),
      default: "auto",
      applies: :at_once,
      synonyms: ["notifications", "bell", "notify"],
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.title", :layout, "Window title",
      group: "notices",
      description: "The terminal's title names the conversation and what it waits for.",
      storage: {:cli, "title"},
      type: :toggle,
      default: true,
      applies: :at_once,
      synonyms: ["title", "tab title"],
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.paste_collapse_lines", :layout, "Collapse pastes over",
      group: "transcript",
      description:
        "A paste longer than this is one [Pasted text #N · L lines] chip; 0 never collapses.",
      storage: {:cli, "paste_collapse_lines"},
      type: :integer,
      unit: :lines,
      min: 0,
      max: 200,
      big_step: 10,
      default: 8,
      applies: :at_once,
      synonyms: ["paste"],
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.exit_transcript", :layout, "Turns printed on exit",
      group: "transcript",
      description:
        "The last turns left in the terminal's scrollback when ncode quits; 0 prints none.",
      storage: {:cli, "exit_transcript"},
      type: :integer,
      min: 0,
      max: 20,
      default: 3,
      applies: :next_launch,
      synonyms: ["scrollback", "exit"],
      since: :c74,
      parity: "NEW"
    ),
    # cli020 E28 (competitors-20): the status line's items and their order.
    cli("terminal.status_items", :layout, "Status line",
      group: "status line",
      description:
        "The facts the bottom line shows, in this order. Branch needs a Git project; vitals (the busiest model's tok/s and RAM) show while the side panel does not.",
      storage: {:cli, "status_items"},
      type: :checklist,
      choices:
        choices([
          {"mode", "mode"},
          {"approval", "approval"},
          {"model", "model"},
          {"effort", "effort"},
          {"branch", "branch"},
          {"ctx", "context"},
          {"cost", "cost"},
          {"waiting", "waiting"},
          {"vitals", "vitals"}
        ]),
      default: ~w(mode approval model effort ctx cost waiting vitals),
      applies: :at_once,
      synonyms: [
        "status bar",
        "status line",
        "branch",
        "git branch",
        "tokens per second",
        "tok/s",
        "ram",
        "memory"
      ],
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.diff_lines", :layout, "Diff lines shown",
      group: "transcript",
      description: "Lines of each diff hunk drawn before … N more lines · Enter opens.",
      storage: {:cli, "diff_lines"},
      type: :integer,
      unit: :lines,
      min: 4,
      max: 200,
      big_step: 10,
      default: 12,
      applies: :at_once,
      since: :c74,
      parity: "NEW"
    )
  ]

  @keys [
    cli("terminal.keymap", :keys, "Keymap",
      group: "keyboard and wheel",
      description:
        "Vim adds NORMAL/VISUAL modes to the composer. SWARM_KEYMAP wins at the next launch.",
      storage: {:cli, "keymap"},
      type: :enum,
      choices: choices([{"standard", "standard"}, {"vim", "vim"}]),
      default: "standard",
      layers: [:env, :cli, :default],
      env: ["SWARM_KEYMAP"],
      applies: :at_once,
      synonyms: ["vim", "vim mode", "keymap"],
      parity: "CLI"
    ),
    cli("terminal.mouse", :keys, "Wheel scrolling",
      group: "keyboard and wheel",
      # cli020 E26 (D5): off by default; the wheel still scrolls (alternate scroll).
      description:
        "Off: the wheel scrolls and the terminal's own selection works. On: wheel reports, Shift-drag selects. SWARM_MOUSE wins at the next launch.",
      storage: {:cli, "mouse"},
      type: :toggle,
      default: false,
      layers: [:env, :cli, :default],
      env: ["SWARM_MOUSE"],
      applies: :at_once,
      synonyms: ["mouse", "wheel"],
      parity: "CLI /mouse"
    ),
    cli("terminal.wheel_lines", :keys, "Lines per notch",
      group: "keyboard and wheel",
      description: "Lines per wheel notch.",
      storage: {:cli, "wheel_lines"},
      type: :integer,
      unit: :lines,
      min: 1,
      max: 10,
      default: 3,
      applies: :at_once,
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.editor", :keys, "Editor for Ctrl-X",
      group: "typing and hints",
      description: "A command line; unset uses $VISUAL, then $EDITOR, then vi.",
      storage: {:cli, "editor"},
      type: :text,
      nullable: true,
      null_label: "$VISUAL, then $EDITOR, then vi",
      layers: [:cli, :env, :default],
      env: ["VISUAL", "EDITOR"],
      validate: [:required, :one_line, {:max_length, 1024}],
      example: "hx",
      applies: :at_once,
      synonyms: ["editor"],
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.hint_letters", :keys, "Hint letters",
      group: "typing and hints",
      description: "Ctrl-F badges, in order.",
      storage: {:cli, "hint_letters"},
      type: :text,
      unit: :letters,
      default: "sfghjklwertuiop",
      example: "sfghjklw",
      validate: [:hint_letters],
      applies: :at_once,
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.keys", :keys, "Key bindings",
      group: "key bindings",
      description:
        "Overrides only; an empty list unbinds. Every printed hint follows. ncode config reset terminal.keys recovers the defaults.",
      storage: {:cli, "keys"},
      type: :keys,
      default: %{},
      applies: :at_once,
      synonyms: ["key bindings", "keybindings", "bindings", "shortcuts"],
      since: :c74,
      parity: "NEW"
    ),
    fact("terminal.terminal_facts", :keys, "This terminal reports", :terminal_facts,
      group: "key bindings",
      description: "Bracketed paste, focus, wheel; enhanced keys never.",
      parity: "T§5.15"
    )
  ]

  @startup [
    cli("terminal.startup_conversation", :startup, "On launch",
      group: "launch",
      description:
        "#{@next_launch} --new/--continue/--resume and SWARM_CONVERSATION win for their launch.",
      storage: {:cli, "startup_conversation"},
      type: :enum,
      choices:
        choices([
          {"dashboard", "Open Home: recent work, live runs, resume"},
          {"latest", "Continue the latest conversation"},
          {"new", "Start a new conversation"},
          {"ask", "Ask (the resume picker, as --resume)"}
        ]),
      default: "dashboard",
      layers: [:flag, :env, :cli, :default],
      flag: "--new/--continue/--resume",
      env: ["SWARM_CONVERSATION"],
      applies: :next_launch,
      since: :c74,
      parity: "NEW"
    ),
    cli("terminal.companion", :startup, "Visual companion",
      group: "launch",
      description:
        "The loopback web mirror (palette \"Open visual companion\"). SWARM_COMPANION=0 wins.",
      storage: {:cli, "companion"},
      type: :toggle,
      default: true,
      layers: [:env, :cli, :default],
      env: ["SWARM_COMPANION"],
      applies: :next_launch,
      synonyms: ["companion"],
      since: :c74,
      parity: "NEW"
    ),
    fact("terminal.project_root", :startup, "Project folder", :project_root_launch,
      group: "this launch",
      description: "The DIR argument, else the current directory.",
      parity: "A§6.3"
    ),
    fact("terminal.launch_flags", :startup, "This launch", :launch_flags,
      group: "this launch",
      description: "The flags it was started with.",
      parity: "A§6.3"
    )
  ]

  def entries, do: @appearance ++ @layout ++ @keys ++ @startup
end
