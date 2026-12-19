# The console protocol of a remote client

## What for

To check the console protocol between `rdbg -A` and the debuggee's server, with the completion requests added to it, when the messages and the stops race. The parties are the client, the server's reader thread (`UI_ServerBase#process`) and the session thread (`UI_ServerBase#readline` at a prompt):

- The server sends `input` at each prompt. The client answers with `command`; while it edits, it may send `complete <id>` (Tab) and wait for `completion <id>`, keeping the other lines that come meanwhile; it may give up waiting after its timeout. Between prompts it may send `pause` (Ctrl-C).
- The reader queues `command` and `complete` to `@q_msg` if a prompt waits; else it raises on a command (`not in subsession`) and answers `complete` with no candidate.
- The session takes `@q_msg` only at a prompt: it answers a completion request and waits on, or takes the command. A command that does not resume (`p`) gives the prompt again.
- The selected thread may end while its prompt waits. The session sees it only when it takes the next command (`take_quiet_events` returns `:left` after readline): it drops that command and leaves the stop.

The debuggee is abstract: while it runs it may stop (a breakpoint, or the SIGURG of a pause). Ghost fields name the stop that a message was made at.

## Properties

| Property | Meaning |
|---|---|
| `NoRaise` | The reader never gets a command while no prompt waits |
| `NoWrongPrompt` | A command runs at the prompt it was typed at |
| `NoStaleCandidates` | The candidates that the client takes were made at the stop of the prompt it edits |
| `NoSilentDrop` | A command is not dropped without telling the client |
| deadlock | The client never waits for ever (for an answer, or for a prompt) |

## Files

- `ConsoleProtocol.tla`: the model. `Timeout` lets the client give up waiting for a completion; `Tell` makes the session tell the client about a dropped command (FALSE is v1.12.0).
- `base.cfg`: 2 breakpoint stops, 2 Tabs, 1 `p`, 1 Ctrl-C.
- `base-notimeout.cfg`: `base` with a client that never gives up waiting.
- `end.cfg`, `end-notimeout.cfg`: `base` and its no-timeout form, with 1 stop whose thread ends while its prompt waits.
- `end-drop.cfg`, `end-drop-tell.cfg`: `end` without Tabs, checking `NoSilentDrop` with `Tell` FALSE and TRUE.
- `reach-*.cfg`: reachability checks, each expected to be violated: two Tabs, an answer made by the session, a stop by a pause, a `p`, and a stop whose thread ended left and followed by another stop.

## Results (TLC 2026-12-19)

| cfg | Result |
|---|---|
| `base` | no error, 1,371 states |
| `base-notimeout` | no error, 464 states |
| `end` | no error, 3,591 states |
| `end-notimeout` | no error, 1,250 states |
| `end-drop` | `NoSilentDrop` violated: the command typed at a stop whose thread ended is dropped silently (v1.12.0) |
| `end-drop-tell` | no error, 350 states |
| `reach-*` | each violated, as expected: the searches reach those states |

So within these bounds the protocol goes strictly in turn: a stop ends only by taking a command, so a command never meets another prompt, and a completion request never meets another stop. No sequence number on `input`/`command` is needed for it. The `id` of `complete`/`completion` is needed only because the client may give up waiting.

## Corrections to the model

Kept so that they are not made again:

- The first version let a stop end by itself, with no command, when its thread ended. TLC then found a command reaching the reader with no prompt (`NoRaise`) and candidates made at a later stop (`NoStaleCandidates`). The code does not do that: the session sees the thread's end only after it reads a command.

## Not in the model

- Forked processes sharing one connection. Each stop holds the process group's lock (`enter_subsession` to `leave_subsession`) and the reader reads only under it, so one process's prompt and its messages do not interleave with another's; this is read from the code, not modelled.
- A stop nested in an evaluation, `-e` commands, and the command kept across a disconnect (`@after_disconnect`).
- The order of the session's own output and of a thread's reply: see "A `p` result can come after the next prompt" in `../../TODO.md`.
