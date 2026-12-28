# Codex in the panel — proposed December 15, 2026

Status: proposed, not built. Backlog: This fork's priority, Codex in the
panel (see [backlog.md](../backlog.md)). The panel's own behavior is
[the agent panel](agent-panel.md); what a session is given is
[what every session is given](agent-context.md); the licensing question this
does not answer is [the agent's engine](agent-engine.md).

## What

A second agent behind the same panel: the person's own Codex CLI, run as
the panel's agent in place of their Claude Code, chosen in Settings and the
one this fork runs by default. Claude Code stays and keeps working; nothing
about the panel the person sees changes but the agent answering in it.

The archived design notes already named this shape — "the panel is
agent-agnostic: Claude Code first, a small adapter for others such as
Codex" — and [concept.md](../concept.md)'s twelfth principle asks for it:
the agent's tools are `daw` and plain files, so nothing ties the app to one
company's agent. This is that adapter, and it is what makes the principle
true rather than intended.

## Why

Two reasons, one the person's and one the app's. The person's: they want
the window driven by the Codex they already pay for and are signed in to.
The app's: a panel that has only ever driven one agent has a seam only in
principle, and every panel feature built from here — the word grid's own
dispatch most of all ([word-grid.md](word-grid.md)) — is written against
whatever that seam turns out to be. Building the second backend now is what
keeps the seam honest while there is little behind it.

## Design

### The seam

The panel talks to a backend, not to a program: start a turn, read what
comes back, stop a turn. Claude Code and Codex are two implementations of
it. The panel's own code — the thread list, the composer, `@` mentions,
attachments, the activity lines, Keep and Revert — is unchanged and knows
which backend it has only to say so in Settings.

`AAW_AGENT` keeps its meaning for the Claude Code backend: a stand-in
program speaking its protocol, for a scripted run or a test
([agent-panel.md](agent-panel.md)). `AAW_CODEX` is the same escape for the
Codex backend, naming a program run in `codex`'s place. Both name a
*program*; `AAW_AGENT_KIND`, `claude` or `codex`, names the *backend* and
wins over the Settings choice, which a test driving the Claude Code path
needs now that Codex is the default.

The choice is read when a conversation opens, and a conversation keeps the
agent it started with: changing it in Settings applies to the next
conversation, never under a running turn.

### One process a turn

Claude Code holds one process for a whole conversation and takes each
message on its input. Codex does not: `codex exec` is one turn, and a
conversation is continued by resuming its thread. So the Codex backend
starts a process per turn —

```
codex exec --json --cd PROJECT [--add-dir WORKSPACE] -s workspace-write \
  --skip-git-repo-check PROMPT
codex exec --json --cd PROJECT [--add-dir WORKSPACE] -s workspace-write \
  --skip-git-repo-check resume THREAD PROMPT
```

Two things about those lines were got wrong when this file was first
written and are right here, both checked against the CLI itself:
`resume` is a subcommand and takes none of `--cd`, `--add-dir` or `-s`, so
every option goes before it, not after; and `--skip-git-repo-check` is
needed on both, because `codex exec` refuses to run outside a git
repository and a project folder usually is not one.

— and keeps the `thread_id` that the first turn's `thread.started` event
gives it, in `.daw/threads.json` beside the conversation it belongs to, as
the panel already keeps a Claude Code session's ID there. A conversation the
person returns to days later resumes by that ID, which is Codex's own and
survives the app.

Stopping a turn kills its process; the thread is Codex's and stays
resumable, so Stop costs the turn and not the conversation.

### What the events mean

`codex exec --json` prints one JSON object a line, and only four shapes
matter to the panel:

| Codex event | What the panel does with it |
|---|---|
| `thread.started` with `thread_id` | Keeps the ID for the next turn |
| `item.completed` with an `agent_message` item | The agent's words: `phase: final_answer` is the reply, `phase: commentary` is a line while it works |
| `item.started` / `item.completed` with a `command_execution` item | The activity line, and its outcome: `command`, `aggregated_output`, `exit_code`, `status` |
| `turn.completed` | The turn ended; Keep and Revert become live |

Two differences from Claude Code are real and are not papered over:

- **Words arrive whole, not as they are typed.** Codex's event stream has
  no token deltas, so a reply appears when the agent finishes saying it
  rather than growing in the panel. The panel's partial-message path is
  simply unused under this backend.
- **The agent's own description of what it is doing** is a `commentary`
  message when Codex sends one, and otherwise the command itself, shortened.
  Claude Code is asked, in the panel's prompt, to describe each command as a
  musician would; Codex is asked the same way, and where it says nothing the
  panel shows the command rather than inventing a description for it.

### What a turn is given

Codex has no `--append-system-prompt`. The panel's instructions — where it
is, that `daw` is the app's own, what each message carries, that the person
reads a panel and not a terminal ([agent-panel.md](agent-panel.md)) — are
therefore the first thing in the first message of a thread, before the
`<app-context>` block, and are not repeated on later turns of the same
thread. The project's own `AGENTS.md` and its `SONG.md` need no help: Codex
reads `AGENTS.md` from the working directory as it is, which is why
[agent-context.md](agent-context.md) writes one
([skills](skills.md) says where a skill for Codex lives).

### What is allowed without asking

Claude Code is run in its auto mode and asks the panel about anything that
mode would stop at, which the panel answers from the project's own path
([agent-panel.md](agent-panel.md)): a `daw` command on this project runs,
anything reaching outside becomes a card the person answers.

Codex's `exec` has no such question to ask. The same policy is set instead
by the sandbox it runs in: `-s workspace-write` with the project as the
working directory and the workspace added, so the agent writes where the
Claude Code backend would have approved by itself, and a command reaching
outside is refused by the sandbox rather than shown to the person. **Under
Codex, approval cards do not appear.** This is a real difference in what
the panel offers, not a detail: the person gives up the card and gets a
refusal they did not have to answer.

**A refusal is quieter than it should be.** This file first said a refused
command comes back as a `command_execution` that failed, which the panel
could draw a line from. It does not: a `touch` outside the workspace under
`-s workspace-write`, run against the real CLI, put **no `command_execution`
item in the stream at all** — only the agent's commentary and then its
final answer saying the command failed with "Operation not permitted". So
the only sign a command was refused is what the agent says about it, in
words, and the panel has nothing to mark. A command that ran and failed on
its own — a `daw` error — is a different case and does arrive as a failed
`command_execution`, which the panel does draw.

## Done when

- Settings offers Claude Code or Codex, the choice holds across launches,
  and a project opened under Codex answers in the panel exactly as it did
  under Claude Code: words, activity lines, Keep and Revert.
- A conversation of several turns under Codex keeps its thread: the second
  turn knows what the first did, and a conversation reopened after the app
  has quit still does.
- A `daw` command the agent runs on the open project lands as an edit the
  window shows and ⌘Z takes back, with its origin recorded as the agent's,
  the same as under Claude Code.
- Stop ends the running turn and leaves the conversation resumable.
- A command reaching outside the project is refused by the sandbox, and the
  agent's own words say so in the panel; no card is shown.
- With `AAW_CODEX` naming a stand-in program, the whole path is driven in a
  test without reaching the real Codex, as `AAW_AGENT` already does for
  Claude Code.

## Open questions

1. **Whether the person wants both backends or only Codex.** This file
   keeps Claude Code and makes Codex the default for this fork, which is
   reversible and keeps the seam exercised; removing Claude Code entirely
   would be simpler and is the person's call, not made here.
2. **What the activity line should say when Codex sends no commentary.**
   Showing the command is honest and ugly; asking Codex for an "-ing"
   description every turn costs tokens on every command. Which reads better
   is unresolved until it is watched for a while.
3. **Whether a refusal needs more than the agent's words**, now that the
   event stream is known not to carry one at all (above). The panel cannot
   draw a refusal line from what Codex sends today, so making one would
   mean reading the agent's own words for it, which is guessing, or asking
   Codex upstream for an event. Whether it matters enough to do either is
   unresolved until the silence is lived with.
4. **Which model Codex runs.** The backend passes no `--model`, so Codex's
   own configured default answers. Whether the panel should choose, as it
   does not choose Claude Code's, is open.
