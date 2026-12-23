# Stage 5: a message goes to the run you are looking at

`ui/` = `apps/swarm_code_cli/lib/swarm_code_cli/ui/`.

**Changed 2026-12-23**, after the owner used it. A running workflow and an ended swarm, workflow or
goal no longer say `takes no messages`: the message asks the assistant about that run
(`{:about, run_id}`, hint `Ask about <name>. The assistant answers.`), and the input line keeps the
run's name. The chosen Assistant always gets its own message, also beside a live workflow author or
goal: the exception below and `steered_run/1` are gone, the request names its target instead
(`dispatch`'s `assistant` and `reply`). A research still sends to the assistant.

## 6.1 The target

`ui/main_view.ex`:

```elixir
@spec target(State.t()) :: %{
        to: :assistant | {:lead, run_id, agent_id},
        key: entry_key | nil,  # the entry the message lands in
        name: binary(),
        hint: binary()
      }
```

The lead of a run is `Reducer.Hint.agents(state, run_id) |> List.first()`.

| `current(state)` | To | Name | Input line hint |
| --- | --- | --- | --- |
| Assistant, or one entry | `:assistant` | `Assistant` | today's text |
| Swarm that works, needs you or is paused | its lead | its name | `Message the lead. It reads this when all its agents are done.` No agent yet: `Message the lead` |
| Goal that is live | its lead | its name | `Message the goal's agent` |
| Workflow being written (its author run is live, no workflow run yet) | the author run's lead | its name | `Message the workflow author` |
| Workflow otherwise, research, anything ended | `:assistant` | `Assistant` | `<name> takes no messages. This goes to the assistant.` |

Why workflows: a running workflow has no lead that reads messages.

**One exception.** The service gives every plain message to the newest live run it stores as a chat
(`steer_or_queue`). A workflow's author run and a `/goal` turn are such runs too. New
`MainView.steered_run(state)`: of this conversation's live runs, those of kind `:chat` or `:consensus`,
and those of kind `:goal` without an agent of role `:lead` (a swarm that works for a goal has one); the
newest by `{started_at, created_sequence}`. When the target would be `:assistant` but that run belongs
to another entry, keep `to: :assistant`, but use that entry's key and name and the hint
`The workflow author reads this.` or `The goal's agent reads this.`

**The input line** starts with the name in its kind role, bold, two blanks, then the hint or the draft
(`Projector.Composer`, `draft_blocks/2`: `placeholder_text/1` and the first row). Only with many
entries. Continued rows are indented by the same width.

- `name_w = cells(name) + 2`, and the editor's width is today's minus `name_w` for the wrapping, for
  the visible slice **and** for the cursor. Check it with wide characters.
- When that would leave fewer than 24 cells, draw no name and keep today's layout.

## 6.2 Enter

One function decides, `Keymap.composer_send(state)`:

- the target is `{:lead, run_id, agent_id}` and the draft is plain →
  `{:invoke, {:steer, run_id, agent_id, text, []}, request_id}`. `text` is the draft exactly as the
  editor holds it, untrimmed: the service compares the two;
- else the send of today.

Call it from both places that send: `run(:activate, focus "composer")` in `ui/keymap/special.ex`
(`nil ->` branch, before the search for the `:send` target), and `send_under_card/1` in `ui/keymap.ex`
(an approval card is open and the user typed under it).

Plain means: no `!`, no `/` command, no open slash or path list, no workflow keyword. All of those
keep today's path and go to the conversation. Tab and Alt-Enter (queue) and Ctrl-S also stay with the
conversation; while a lead is the target the footer does not offer them.

Limits, each with a notice, and the draft stays:

- the workspace watch is not `:ready` and the target is a lead: `Still loading. Press Enter again.` Do
  not defer the send: the deferred one goes to the assistant;
- the target is a lead but no agent of its run is loaded yet: `<name> is still starting. Press Enter
  again.` `composer_send/1` never builds a steer with a nil agent, which would be dropped without a word;
- attachments or staged images: `Images go to the assistant only. Choose Assistant to send them.`;
- more than 65,000 bytes: `This message is too long for a running swarm.`

`ui/composer.ex` is the one answer to "what does Enter do now" for the footer, the slash list and the
pending marks: `message_action/1` answers `:steer` when the target is a lead. The rest of
`enter_action/1` stays.

## 6.3 Gaps to close

`ui/reducer/commands.ex`:

- `find_node/3` knows a node only from transcript items. When none matches and
  `read_model.agents[id].run_id == run_id`, return
  `{:ok, %{node_id: id, run_id: run_id, conversation_id: run.conversation_id, state: agent.state}}`
  (pass the run in). Not the agent itself: it has no `node_id` and no `conversation_id`, and the
  `:steer` clause would crash.
- The `:steer` clause without an overlay allows `:running :streaming :retrying`. Allow
  `[:queued, :running, :streaming, :retrying, :waiting_question, :waiting_approval, :paused]`, as the
  service does.

`ui/reducer.ex`:

- `still_sending/4` gets a clause for `{:steer, _, _, _, _}` with `[]` effects and the same notice, or a
  second Enter does nothing without a word. Both clauses ask whether
  `Map.get(state.mutations, {:draft, key})` is `{:pending, _, _}`, whatever it holds. Leave `sending?/2`
  as it is: it knows only plain sends, and Ctrl-C reads it.
- Record the steer in `state.steers` as the overlay's clause does (506), but only when
  `state.overlay == nil`: the overlay already records its own.

`Turns`: `steer_rows/2` prints the entry's name, `→ Swarm 2`, when the node is the run's lead, and
`steered_rows/2` prints nothing then: a lead reads the message later, not in the running turn.

## 6.4 After a send

- When a message, a steer or a `!cmd` goes out (`effects != []`) and `target.key` is not the opened
  entry: `main_view: {:entry, target.key}`, `runs_side?: false`. A `!cmd` always uses `:assistant`.
  With no Assistant entry yet, `of/1` answers `:runs` until its run appears.
- An entry with a transcript follows its end (`Scroll.new()`). An opened swarm has no follow mode: set
  `runs_offset` with the rules of 4.3 so that the **last user row** is visible.
- Slash commands do not move the view here; rule 2 of 3.3 does when they start a run.
- Refused by the service: the draft stays and the service's sentence shows, as today.
- A run that ends between typing and Enter: the service refuses; the notice says
  `Swarm 2 has ended. Send again to reach the assistant.` The target is already the assistant then.

Footer with a draft: `Enter send to Swarm 2`.

## 6.5 Tests

- target per entry kind and state; one entry never steers;
- typing on a selected swarm and Enter sends `run.steer` with the lead's id, keeps nothing in the
  draft, opens the swarm and shows the row;
- the same with an approval card open, and with a paused swarm;
- a lead without any transcript item can be steered;
- not ready: the notice, the draft stays, and nothing is sent later;
- a workflow being written: selected, its author gets the message; with the Assistant selected, the
  input line names the workflow author;
- a live goal with the Assistant selected: the input line names the goal, and Enter opens the goal;
- a swarm without a loaded agent: the notice, the draft stays;
- `!ls`, `/review` and an image never steer; `!ls` typed in an opened swarm opens the Assistant;
- a message from an ended swarm opens the Assistant;
- a second Enter while a steer is pending shows the notice, for a steer and for a plain send;
- cursor column and wrapping of a long draft with the name shown, in both width policies, at 80 and 72
  columns;
- a refused steer keeps the draft.
