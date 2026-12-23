# Code survey: keys (read-only, at commit 46b009d5)

`ui/` = apps/swarm_code_cli/lib/swarm_code_cli/ui/, `svc/` = apps/swarm_code_daemon/lib/swarm_code/daemon/service/. Notes, not decisions: where this differs from the numbered files, those win.

## a) Exact bindings today and how contexts are decided
Table rows are `id | keys | contexts | action`; the label/help text sits beside each at the line in refs.
- :interrupt_turn | Esc | :composer | {:special,:escape} (label "Interrupt")
- :escape | Esc | composer_normal, composer_visual, main, inspector, picker, field, dialog | {:special,:escape}
- :interrupt | Ctrl-C | :global | {:special,:interrupt} -> {:interrupt,:ctrl_c}
- :composer_up / :composer_down | Up / Down | :composer | {:special,:composer_up|:composer_down}
- :send | Enter | composer, composer_normal, composer_visual | {:special,:send} -> run(:activate). With an empty draft it ends as :ignore: nothing happens.
- Left/Right: no composer row. They fall through to editor_fallthrough and move the caret, a no-op on an empty draft.
- :runs_dashboard | Ctrl-G | :global | toggles layer {:runs_dashboard, id}
- :next_need_chord | Ctrl-N | composer*, overlay | {:special,:next_need}
- :hint_mode | Ctrl-F, Ctrl-Space | composer*, main, inspector, overlay, dialog | {:hint,:open}
- :history_search | Ctrl-R | :composer | :history_search. :run_palette has Ctrl-R in main, inspector, picker, field, dialog.
- Alt-Left | Keymap.Layers.key/3, before the table: empty draft goes back (:back or {:navigate,{:conversation,id}}). With text it is :composer_word_left.
- :scroll_page_down / _up | PgDn / PgUp | main, inspector, composer* | scrolls "main"
- :complete | Tab | :composer | {:special,:focus_next}: complete, else queue while a turn is live
- :select_mode | Ctrl-T | composer*, main, inspector | :select_mode

Keymap.Context.of/1 reads State.surface/1 (hint, layer, settings, home, overlay, else shell). Shell: focus "composer" gives :composer (or the vim modes), "inspector" gives :inspector, anything else :main.
refs: ui/keymap/bindings.ex:144, ui/keymap/bindings.ex:183, ui/keymap/bindings.ex:428, ui/keymap/bindings.ex:461, ui/keymap/bindings.ex:508, ui/keymap/bindings.ex:541, ui/keymap/bindings.ex:805, ui/keymap/bindings.ex:915, ui/keymap/bindings.ex:1147, ui/keymap/bindings.ex:1306, ui/keymap/bindings.ex:1345, ui/keymap/layers.ex:20, ui/keymap/context.ex:49, ui/state.ex:310, ui/keymap.ex:457

## b) How to make a new context for several runs with an empty draft; what derives from the table and which tests check it
Touch, for a context `:runs`:
1. Bindings: add it to @contexts and @typing_contexts. In the @table builder add it to every `:composer` row that is not replaced (@home_passthrough is the precedent); `:global` reaches it by itself.
2. Context.composer/1: a clause before the last one, `if Frames.keys?(state), do: :runs, else: :composer`.
3. Keymap: plain_typing?/4 (line 96) and fallthrough/4 (line 384) both list the typing contexts.
4. Keymap.Layers.key/3 line 21 (Alt-Left) matches only :composer.
5. Status: @composer_contexts and hints/3. Docs @titles (Keyword.fetch! raises without it). KeysInput.context_words/1 (has a fallback).

Example:
%Binding{id: :runs_up, keys: [{:up, []}], action: {:frames, :up}, contexts: [:runs], group: :runs, label: "Up", help: "Choose the run above", hint: [runs: 4], repeat: true}
{:frames, verb} also needs an Action.validate/1 clause and a Reducer transition.

Smaller alternative, and the code's own habit: keep :composer and decide inside Special (composer_line/3 already picks caret or history from state). Only Left/Right need new rows; their special returns :ignore when inactive, which falls through to the caret move.

Derived from the table: docs/keybindings.md (Keymap.Docs.render/0, `mix swarm_code.keymap --write`), the help sheet (Dialog, Bindings.for_context), status hints (Bindings.hinted/1; the composer has its own composer_hints/1), overrides (Overrides compiles ids and contexts; settings key `terminal.keys`). Esc, Enter and arrow rows are fixed automatically.

Tests: bindings_test, keymap_docs_test, help_sheet_test, e7_help_sheet_test, keymap/c74_overrides_test, settings/c74_keymap_test, status_hints_test.
refs: ui/keymap/bindings.ex:76, ui/keymap/bindings.ex:92, ui/keymap/bindings.ex:1998, ui/keymap/context.ex:96, ui/keymap.ex:96, ui/keymap.ex:383, ui/keymap/special.ex:672, ui/keymap/docs.ex:12, ui/keymap/overrides.ex:51, ui/projector/status.ex:1011, ui/projector/dialog.ex:915, ui/settings/sections/keys_input.ex:387, apps/swarm_code_cli/test/swarm_code_cli/ui/bindings_test.exs:82

## c) What Esc does at each step today, and what must change
Today, in order:
1. Hint, settings, Home and the agent overlay have their own Esc.
2. A card that opened by itself: close it. Special.run(:escape): dashboard filter clears, @path list closes, slash argument list closes, top layer closes, select mode returns to the composer.
3. Composer: {:interrupt,:escape} in the reducer. A running `!cmd` gets shell.stop. Else stop_on_escape/1: Keymap.live_turn/2, the newest top-level run of the conversation in queued/running/streaming/retrying, of ANY kind (a swarm too), is stopped with no confirmation. If a send is still unseen, the stop waits for its run.
4. Nothing stopped: Rewind.escape/1 arms. A second bare Esc within 600 ms, with empty draft, no layer and no live turn, asks for the rewind list.

Change: in Special.run(:escape), before the final `true ->`, return the go-back action when frames are active. Keymap.Vim.escape/1 needs the same (vim NORMAL also sends {:interrupt,:escape}). The go-back transition must set last_escape_at: nil, else two quick Escs up two levels could open rewind. Composer.esc_action/1 and Status.esc_words/1 must return a back answer, or the footer keeps saying "Esc stop the swarm".

All runs with nothing above, recommendation: never stop. Call Rewind.escape/1 only; with a live turn show "Ctrl-C stops the turn".

Consequences: Esc stops a turn with one run and stops nothing once a second run appears. Esc Esc rewind works only when nothing is live, as today; /rewind always works. Ctrl-C stops the newest top-level live run of any kind, not the selected frame.
refs: ui/keymap/special.ex:88, ui/keymap.ex:528, ui/keymap.ex:1203, ui/keymap/vim.ex:74, ui/reducer.ex:648, ui/reducer.ex:680, ui/reducer.ex:2691, ui/reducer.ex:3238, ui/reducer/rewind.ex:46, ui/composer.ex:94, ui/projector/status.ex:1086

## d) How a send chooses its target today; steering a swarm's lead; what the user sees after a steer
Main composer: intent {:dispatch, :send, text, :main, refs}. The service steers its newest registered kind-"chat" run (steer_or_queue/4), else starts a turn. Disposition: started, steered or queued. The wire needs conversation scope, so a {:run, id} destination cannot dispatch; Enter there says "This run view sends nothing; Alt-Left goes back to the chat."

Overlay: Reducer.Overlay.steer/1 -> {:steer, run_id, node_id, text, []} -> op "run.steer", params run_id, node_id, text (at most 65,000 bytes), attachment_refs. Draft key {conversation, {:agent, node_id}}.

Swarm lead: the same intent with the lead's agent id. Reducer.Hint.agents(state, run_id) lists the lead first. The service accepts node_id null (RunServer uses root_node_id) for any registered run, so a swarm id without node_id works on the wire. The client does not: Intent.validate/1 needs a node id, so send the lead's id.

Client gap: without an overlay, Commands.resolve_context/3 finds the node only among transcript items (find_node/3) and allows only running/streaming/retrying. It needs an agents fallback and the two waiting states, as the overlay clause has.

After a steer:
- Accepted: the draft clears; the message appears in that run's items with target_kind :steer, marked "→ to the running turn".
- state.steers, filled only by the overlay's activate, adds "steered to <name>".
- Deliveries records only :dispatch, so there is no "sending…" row.
- Refused: the draft stays and the service's words show, e.g. "That run has finished; send the message in the chat to start a new turn."
refs: ui/keymap.ex:1234, ui/reducer/overlay.ex:301, ui/reducer.ex:487, ui/reducer.ex:1463, ui/reducer/commands.ex:307, ui/reducer/commands.ex:336, ui/reducer/commands.ex:471, ui/reducer/deliveries.ex:28, ui/reducer/hint.ex:26, ui/intent.ex:147, apps/swarm_code_core/lib/swarm_code/protocol/service_request.ex:407, apps/swarm_code_core/lib/swarm_code/protocol/service_request.ex:421, svc/persisted_backend.ex:3037, svc/persisted_backend.ex:5260, apps/swarm_code_daemon/lib/swarm_code/domain/engine.ex:934, apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:2037, ui/projector/workspace/turns.ex:728

## e) How tool rows are drawn, and where minimal/medium/verbose is applied
All rows come from Projector.Workspace.Turns.rows/4 -> item_rows/4 -> lead_rows/4 -> tool_rows/4. ScrollMetrics.height/3 calls Turns.height/3, which is length(rows(...)), and viewport/4 paints the same rows/4. A level applied inside rows/4 therefore keeps heights right. MarkdownRows.key/3 covers only prose, so it needs no change. Density is not a transcript level: it only clips text.

Apply the level in:
- lead_rows(%{kind: :tool}) (line 1104)
- drawn_work?/2 (line 1863), which decides the blank row before the answer and must agree
- worker_detail_rows/5 (line 1616), for expanded lanes
- medium: group consecutive tool items in context_for_items/3 and draw the count on the group's FIRST item, so its height never changes

Rows today:
- tool: mark, verb (6 cells), target; right: summary, exit, duration. The body is a preview only when expanded.
- edit: the same with `+3 −1`, plus the first hunk (diff_lines, 12) unless show_diffs is off
- failed call: red mark and target; exit code != 0 counts as failed
- error item: error_rows/3; not drawn if it repeats the run's failure
- denied: no clause of its own; the engine returns "denied by user" as an error (which item status results was not traced)
- waiting approval: `!` mark in warning; the card itself is in the composer slot
- thinking: only the words it said; "thought · 3s" when selected or expanded

Keep at minimal: words, writes/edits, failed and denied calls, waiting_* rows, running calls, error items, shell rows, lanes, approval notices, footers. Recognise a write by `added`/`removed`/`diff_ref`, or by tool name.
refs: ui/projector/workspace/turns.ex:385, ui/projector/workspace/turns.ex:401, ui/projector/workspace/turns.ex:465, ui/projector/workspace/turns.ex:1104, ui/projector/workspace/turns.ex:1126, ui/projector/workspace/turns.ex:1155, ui/projector/workspace/turns.ex:1616, ui/projector/workspace/turns.ex:1863, ui/projector/workspace/turns.ex:2019, ui/projector/workspace/turns.ex:2120, ui/projector/workspace/turns.ex:2243, ui/scroll_metrics.ex:37, ui/projector/markdown_rows.ex:28, svc/persisted_backend.ex:5638, apps/swarm_code_daemon/lib/swarm_code/domain/engine/operation.ex:387

## f) Exact steps to add the cli.json setting "tool_calls"
1. Registry entry in terminal.ex @layout, after terminal.show_diffs (line 200):
cli("terminal.tool_calls", :layout, "Tool calls", group: "transcript", description: "...", storage: {:cli, "tool_calls"}, type: :enum, choices: choices([{"minimal","minimal"},{"medium","medium"},{"verbose","verbose"}]), default: "verbose", applies: :at_once, synonyms: ["tool calls","tool rows","logs"], since: :c74, parity: "CLI /logs")
Home layer and layers [:cli, :default] come from cli/4. The row appears on the Layout page by itself (Rows.registry(:layout)); add its "/logs does the same" line in sections/layout.ex.
2. Init.Preferences: @keys, a fixed string->atom map (as @notify), type, defaults/0, legacy/1, valid_value?/2.
3. State field tool_calls: :verbose.
4. TerminalPrefs.apply_prefs/2: put(:tool_calls, level(Map.get(prefs, "tool_calls"))). This follows wheel_lines, so launch, boot read and Settings writes all apply live. The Init field, preferences_loaded and Commit.consume/3 that show_diffs has are not needed.
5. docs/settings.md: from apps/swarm_code_cli, `mix swarm_code.settings --write`.
6. Pinned: c74_registry_test 181->182 (line 56 and the title), scalar keys 141->142 (71), cli entries 27->28 (72 and the title), and the ordered layout list (28). Add the key to c74_keys_layout_startup_test:31 and e26_terminal_settings_test. A3 loops over Registry.all() and searches each synonym: no number to change. AGENTS.md:353, 588 and 1007 repeat the counts.
refs: apps/swarm_code_core/lib/swarm_code/settings/registry/terminal.ex:191, apps/swarm_code_core/lib/swarm_code/settings/registry/terminal.ex:365, apps/swarm_code_core/lib/swarm_code/settings/registry/build.ex:50, ui/settings/sections/layout.ex:18, ui/init/preferences.ex:36, ui/init/preferences.ex:130, ui/init/preferences.ex:176, ui/reducer/terminal_prefs.ex:36, ui/state.ex:189, ui/reducer/settings/commit.ex:553, apps/swarm_code_core/test/swarm_code/settings/c74_registry_test.exs:28, apps/swarm_code_core/test/swarm_code/settings/c74_registry_test.exs:55, apps/swarm_code_cli/test/swarm_code_cli/c74_acceptance_test.exs:86, docs/settings.md:148

## g) Exact steps to add /logs, and how /diff and /mouse work end to end
No core edit is needed. /mouse, /theme, /panel, /queue, /settings and /home are not in SwarmCode.Commands at all; they live only in SlashPalette's @local list. /diff is in core because the desktop has it. So: no repin, no provenance change. Plain and -p would get unknown_command, as for /mouse. If core is wanted anyway: @builtins, @client, a parse clause, then `mix swarm_code.provenance.repin apps/swarm_code_core/lib/swarm_code/commands.ex`; core command tests were not checked.

How /mouse runs: Enter -> Keymap.send_target -> local_command/1 ("/mouse" with or without argument -> :mouse) -> {:slash_local, :mouse} -> Reducer.slash_local/2 -> Display.parse/2 gives {:ok, field, value} or {:error, words} -> draft cleared -> transition {:mouse, value} -> Display.set/3 -> notice, {:terminal_preferences, _}, {:save_preferences, _}. track_legacy/2 then copies the save into state.prefs.

Dropdown: at `/mouse ` SlashPalette.arg_entries/1 lists SlashArgs.all(state, "mouse"). Enter -> {:run_argument, text}; Tab -> {:complete_argument, text}.

For /logs add:
- keymap.ex local_command/1: command?(trimmed, "/logs") -> :logs
- action.ex: :logs in the {:slash_local, _} type and list; validate({:tool_calls, v}) for the three atoms and :next
- reducer.ex: transition {:tool_calls, v}; :logs in the [:diff, :theme, :mouse] guard (line 3705)
- display.ex: parse(:logs, text) (bare -> :next) and set(state, :tool_calls, v) with {:save_preferences, %{tool_calls: v}}
- slash_palette.ex: a @local row after "diff", args "[minimal|medium|verbose]", and @own_words
- slash_args.ex: all(state, "logs") with three pick/3 rows
- switcher.ex display_entries/1: a "Tool calls: verbose" row
refs: apps/swarm_code_core/lib/swarm_code/commands.ex:13, apps/swarm_code_core/lib/swarm_code/commands.ex:71, ui/slash_palette.ex:23, ui/slash_palette.ex:98, ui/slash_palette.ex:247, ui/slash_args.ex:87, ui/keymap.ex:143, ui/keymap.ex:215, ui/action.ex:89, ui/action.ex:267, ui/action.ex:381, ui/reducer.ex:196, ui/reducer.ex:3705, ui/reducer/display.ex:80, ui/reducer/display.ex:99, ui/reducer/settings.ex:673, ui/switcher.ex:707, provenance/extracted-files.json:126

# TRAPS
- Held or fast arrows are not arrows: with wheel reports off (the default), one terminal read of two or more identical Up/Down sequences becomes one Scroll event, which scrolls "main" and never reaches the binding table. So a held arrow in All runs scrolls instead of choosing a run, and a one-arrow wheel notch chooses a run. The {:scroll, dir, count} route needs a frames rule. native/terminal_port/src/input.rs:758, ui/keymap.ex:263
- Ctrl-C and Esc act on Keymap.live_turn/2: the newest top-level live run of any kind, not the assistant turn and not the selected frame. With the assistant selected, Ctrl-C can stop a newer /swarm run. The spec must say which run Ctrl-C stops. ui/keymap.ex:1203, ui/reducer.ex:680
- Do not open a run with {:navigate, {:run, id}}: the workspace watch becomes run-scoped, dispatch.send requires conversation scope, and Enter says the view sends nothing. Keep destination {:conversation, id} and hold the opened run in a new State field. apps/swarm_code_core/lib/swarm_code/protocol/service_request.ex:407, ui/reducer.ex:1463
- The service lists "steer" in allowed_actions for every live run whatever its kind, so it does not prove a run can be steered. RunServer steers only a target that is in state.agents; a workflow's root is set beside its Runner, and whether it is ever in state.agents was not checked. svc/persisted_backend.ex:7965, apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:2037, apps/swarm_code_daemon/lib/swarm_code/domain/engine/run_server.ex:1141
- Commands.resolve_context for :steer without an overlay needs a transcript item with that node_id and a run in running/streaming/retrying. A lead with no item yet, or a swarm waiting on an approval, is refused with :invalid_origin. ui/reducer/commands.ex:336
- run.steer takes at most 65,000 bytes of text, dispatch 262,144. run.steer sends only its own attachment_refs; images staged in the service (state.attachment_ids) are added only by dispatch, so they would stay staged for the next assistant message. apps/swarm_code_core/lib/swarm_code/protocol/service_request.ex:421, svc/persisted_backend.ex:3040
- Only plain text may be steered from the main composer. `!cmd`, slash commands, the open slash list and workflow-keyword messages must keep today's path in Special.run(:activate) and Keymap.send_target. ui/keymap/special.ex:296, ui/keymap.ex:131
- Tab (while a turn is live) and Alt-Enter queue to the conversation whatever frame is selected, so the composer's target name is wrong for those keys. ui/keymap/special.ex:168, ui/keymap/special.ex:342
- A steered message draws both steer_rows ("steered to <name>", from state.steers) and steered_rows ("→ to the running turn"). For a swarm lead the second sentence is misleading. ui/projector/workspace/turns.ex:630, ui/projector/workspace/turns.ex:734
- drawn_work?/2 returns true for every tool item and takes no state. If hidden tool rows still count as drawn, an answer gets a stray blank row above it; pass the level in. ui/projector/workspace/turns.ex:1863
- Hidden rows change select mode: Pages.drawn/4 steps only over items with a height above 0, plus the current one. Enter/o on a tool output is then unreachable at minimal, and a selected tool row that becomes hidden stays selected and invisible. ui/reducer/pages.ex:214
- Up on an empty draft is prompt history today, and in All runs it becomes run selection. Ctrl-R (history search) is then the only key for earlier prompts there. ui/keymap/special.ex:672
- Vim NORMAL is a different context and binds no arrows in the composer, so run selection does nothing there unless frames are checked before the vim modes in Context.composer/1. ui/keymap/context.ex:94
- Ctrl-G is :global and also a Home passthrough row; it toggles the Runs dashboard layer. Change it only inside an opened run, in Special.run(:runs_dashboard), or it breaks in pickers, dialogs and Home. ui/keymap/bindings.ex:145, ui/keymap/special.ex:62, ui/keymap/home_bindings.ex:142
- Alt-Left on an empty composer is answered before the table and pops state.history. A frames level kept outside history is skipped by it, so Alt-Left and Esc would go to different places. ui/keymap/layers.ex:20
- An approval card opens as a layer by itself and takes the arrows (dialog_next/dialog_previous) and Esc, so frame keys stop until it is answered or set aside. ui/keymap/bindings.ex:1023, ui/keymap.ex:520
- Overlay.close/1 restores the chat's scroll, draft and focus from when the first agent was opened. That matches Esc going from an agent back to the swarm only if the frames field is not touched while the overlay is up. ui/reducer/overlay.ex:177
- In the overlay only `[` and `]` step agents; Left/Right move the caret. New Left/Right rows for :overlay must return :ignore while its composer has text. ui/keymap/bindings.ex:315, ui/keymap/special.ex:474
- Binding rows are policed: unique id, label at most 14 characters, help on one line, group in Bindings.groups(), and every context needs at least one row whose hint compares above 0. apps/swarm_code_cli/test/swarm_code_cli/ui/bindings_test.exs:187
- TerminalPrefs.sync runs before Settings.track_legacy inside Reducer.update/2, so Display.set must write state.tool_calls itself and not wait for the pref to come back. ui/reducer.ex:165
- {:save_preferences, map} is checked by Init.Preferences.valid?/1; without the new key in @keys and valid_value?/2, Effect.validate! runs on every update and would raise. ui/effect.ex:133, ui/init/preferences.ex:171
- A default other than verbose changes every transcript test and golden that draws tool rows. Ship the setting with default "verbose" and flip it in its own step. apps/swarm_code_cli/test/swarm_code_cli/ui/projector/workspace_turns_test.exs:229, apps/swarm_code_cli/test/swarm_code_cli/ui/projector/golden_scenes_test.exs
- `ncode serve logs` already exists as a shell command; /logs in the composer is unrelated, so the help words must not read like log files. apps/swarm_code_cli/lib/swarm_code_cli/release/serve.ex:110

# TESTS
- apps/swarm_code_cli/test/swarm_code_cli/ui/bindings_test.exs - every row resolves to what it declares from a per-context fixture (base/1, state_for/2, contexts_of/2), the exact list of declining {id, context} pairs (new Left/Right rows that return :ignore must be added), labels, help and hints
- apps/swarm_code_cli/test/swarm_code_cli/ui/keymap_docs_test.exs - docs/keybindings.md equals Keymap.Docs.render() and lists every context and binding
- apps/swarm_code_cli/test/swarm_code_cli/ui/keymap_test.exs - Esc never yields :back, steps out one level, and gives {:interrupt, :escape} in the composer (lines 77-107)
- apps/swarm_code_cli/test/swarm_code_cli/ui/composer_first_test.exs - Esc stops a turn, the Ctrl-C ladder, PgUp/PgDn, Tab queues, Up on an empty draft walks prompt history (lines 157-600)
- apps/swarm_code_cli/test/swarm_code_cli/ui/cli020/d10_rewind_test.exs - rewind; refers to last_escape_at or rewind_turns (contents not read)
- apps/swarm_code_cli/test/swarm_code_cli/ui/pass73_composer_test.exs - Composer.enter_action/1 and esc_action/1 answers
- apps/swarm_code_cli/test/swarm_code_cli/ui/pass73_hints_test.exs and status_hints_test.exs - footer words such as "Esc stop the swarm" and "Enter steer"
- apps/swarm_code_cli/test/swarm_code_cli/ui/pass72_overlay_keys_test.exs - overlay keys and its steer (named by grep, contents not read)
- apps/swarm_code_cli/test/swarm_code_cli/ui/canonical_command_context_test.exs and pass73_delivery_test.exs - steer contexts and deliveries (named by grep, contents not read)
- apps/swarm_code_cli/test/swarm_code_cli/ui/help_sheet_test.exs and apps/swarm_code_cli/test/swarm_code_cli/cli020/e7_help_sheet_test.exs - the help sheet from Bindings.for_context
- apps/swarm_code_cli/test/swarm_code_cli/ui/keymap/c74_overrides_test.exs and ui/settings/c74_keymap_test.exs - user key overrides, contexts and docs titles
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/workspace_turns_test.exs - tool rows, lanes, thinking, expanded output, "scroll metrics count exactly the rows the transcript paints" (line 585), select mode skipping empty items (line 353)
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/pass73_transcript_test.exs - diffs shown and hidden, one line per tool row, "→ to the running turn", queued and sending rows
- apps/swarm_code_cli/test/swarm_code_cli/ui/projector/golden_scenes_test.exs - scene goldens; change if the default is not verbose
- apps/swarm_code_core/test/swarm_code/settings/c74_registry_test.exs - 181 entries, 141 scalar keys, 27 cli entries, ordered keys of the layout section (lines 28, 55, 71, 72)
- apps/swarm_code_cli/test/swarm_code_cli/c74_settings_docs_test.exs - docs/settings.md equals the generated text
- apps/swarm_code_cli/test/swarm_code_cli/c74_acceptance_test.exs - A3: each registry entry is on its page once and is found by key, label and each synonym (no pinned number)
- apps/swarm_code_cli/test/swarm_code_cli/ui/settings/c74_keys_layout_startup_test.exs - the listed Layout & transcript rows (line 31)
- apps/swarm_code_cli/test/swarm_code_cli/cli020/e26_terminal_settings_test.exs, ui/cli020/d13_prefs_test.exs, ui/pass73_preferences_test.exs - Preferences defaults, round trip, bad values, TerminalPrefs
- apps/swarm_code_cli/test/swarm_code_cli/ui/pass73_keys_test.exs - /diff, /theme and /mouse behaviour (line 100); the model for /logs
- apps/swarm_code_cli/test/swarm_code_cli/ui/cli021/b3_arg_dropdown_test.exs - argument dropdown contents (line 77); add /logs
- apps/swarm_code_cli/test/swarm_code_cli/ui/slash_palette_test.exs - the `/` list starts with new, resume, approval (line 51); put logs after diff

# PLAN
- 1. Add one pure predicate for the frames state | ui/frames.ex (new), ui/state.ex
  No module SwarmCodeCLI.UI.Frames exists today. State gains one field, e.g. frames: %{open: nil | run_id, selected: id, agent: id, side?: false}. Keep destination at {:conversation, id}. Frames.keys?(state) is true when State.surface(state) == :shell, focus == "composer", Keymap.draft_text(state) == "" and the conversation has more than one entry. Everything else asks this function, so one run or a typed draft keeps today's behaviour.
- 2. Keys, inside the existing :composer context | ui/keymap/special.ex, ui/keymap/bindings.ex, ui/action.ex, ui/reducer.ex
  Smallest change: composer_line/3, run(:activate) for focus "composer", run(:escape) and run(:runs_dashboard) return {:ok, {:frames, verb}} when Frames.keys?(state). Verbs: :up, :down, :enter, :back, :left, :right, :side. Add two rows, :frames_left and :frames_right, keys Left and Right, contexts [:composer], whose special returns :ignore when inactive. For the overlay add Left/Right rows giving {:overlay, {:step, :previous}} and {:overlay, {:step, :next}} on an empty draft. Validate {:frames, verb} in Action and add one Reducer transition; opening an agent is {:overlay_open, run_id, node_id}. Use a separate context (answer b) only if the help sheet must have its own chapter.
- 3. Arrow bursts and the wheel | ui/keymap.ex
  route({:scroll, direction, count}, ...) at line 263: decide in the spec whether a burst in All runs scrolls the main area (keep as is) or moves the selection. Up and Down held down arrive this way.
- 4. Esc goes back and never stops while several runs are shown | ui/keymap/special.ex, ui/keymap/vim.ex, ui/composer.ex, ui/projector/status.ex, ui/reducer.ex
  {:frames, :back}: side list -> composer, opened run -> All runs, each setting last_escape_at: nil. At All runs call Rewind.escape/1 only; with a live turn set notice {:command_feedback, "Ctrl-C stops the turn."}. The spec must also say whether Esc still stops a running `!cmd` there and what Esc does with a non-empty draft. Composer.esc_action/1 gains :back and Status.esc_words/1 gives "back". Update the help text of :interrupt_turn. State which run Ctrl-C stops.
- 5. Send to the selected or opened run | ui/keymap/special.ex, ui/reducer/commands.ex, ui/reducer.ex, ui/composer.ex
  Frames.target(state) returns :assistant, {:lead, run_id, node_id, name} or {:agent, run_id, node_id, name}; lead = Reducer.Hint.agents(state, run_id) |> List.first(), only for a live swarm. In the `nil ->` branch of run(:activate, composer), when the target is not :assistant and the text is plain, invoke {:steer, run_id, node_id, text, []}. In Commands, find_node/3 falls back to state.read_model.agents[id] when its run_id matches (return node_id and conversation_id), and the second :steer clause also accepts :waiting_approval and :waiting_question. Record state.steers as the overlay's activate does (reducer.ex:506) so the row says "steered to <name>". Ended runs use today's dispatch. The composer's hint reads Frames.target/1.
- 6. Setting terminal.tool_calls | apps/swarm_code_core/lib/swarm_code/settings/registry/terminal.ex, ui/init/preferences.ex, ui/reducer/terminal_prefs.ex, ui/state.ex, ui/settings/sections/layout.ex, docs/settings.md
  The entry and steps of answer f, default "verbose" for now. Read it through TerminalPrefs like wheel_lines; no Init field and no Commit.consume clause.
- 7. /logs [minimal|medium|verbose] | ui/keymap.ex, ui/action.ex, ui/reducer.ex, ui/reducer/display.ex, ui/slash_palette.ex, ui/slash_args.ex, ui/switcher.ex
  The list in answer g. Bare /logs goes to the next level. Do not touch the core commands.ex, so no provenance repin.
- 8. Apply the level in the transcript | ui/projector/workspace/turns.ex
  Add tool_shown?(item, state): true at :verbose; otherwise true only for a failed, denied, waiting or running call, or a written file. Use it in lead_rows(%{kind: :tool}), worker_detail_rows/5 and drawn_work? (pass state). At :medium, context_for_items/3 adds tool_groups: %{first_tool_id => [items]} (a group ends at an item that draws words) and lead_rows draws one count row on that first id. The mockup's wording is phrases() in proto4.js. No change to MarkdownRows or ScrollMetrics.
- 9. Regenerate docs and update pinned tests | docs/keybindings.md, docs/settings.md, AGENTS.md, apps/swarm_code_core/test/swarm_code/settings/c74_registry_test.exs, apps/swarm_code_cli/test/swarm_code_cli/ui/bindings_test.exs
  From apps/swarm_code_cli: `mise exec -- mix swarm_code.keymap --write` and `mise exec -- mix swarm_code.settings --write`. Counts 182 / 142 / 28; add terminal.tool_calls after terminal.show_diffs in the ordered list; add the new declining pairs in bindings_test. New tests: one run keeps every key of today; several runs choose, open and go back; Esc sends no stop; steering a lead with no transcript item; heights equal painted rows at each level.