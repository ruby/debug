# Thread control as actors

## What for

A redesign of the thread control after the model in `../thread-control/` found F1–F4: each came from the session thread and a thread client reading and writing the same state (`@stop_status`, `handled`, `@evaluations`, `stopping_threads?`, ...) and deciding by values the other side could change meanwhile.

In this design the session thread is the only owner of the control state. A thread tells it of each wait by an event (`:suspend`, `:pause`, `:load`, ...), and a wait ends only by a command from it. A thread decides by its own state alone:

- The thread stopper (a `:line` TracePoint) pauses a thread unless the thread runs a command of the session (`ThreadClient#executing?`). The thread always reports the pause and waits; the session answers a pause it does not need (the threads run again) with `:continue`. The stopper's enable flag is the one shared value left, and only a hint.
- The session knows of each thread the waits not ended (`@waits`: `:stop` or `:pause`, innermost last) and the commands not served (`@sent`: kind, the stop depth it was sent at, the wait it went to). From these it decides whether a thread can take a command (`stopped_thread_client?`), which threads to resume, and whether a stop is served now, nested, or deferred.
- What the session postpones is in one list (`@postponed`, `s.post` in the model), in order: a stop deferred until no stop is served, and a reply kept until the stop it was sent at is on top again (the reply is kept in its `SentCommand`). The threads the session knows ended are the ones it forgot (`@th_clients`; `s.gone` in the model), not a flag on each stop.
- An evaluation (`p`, `display`, ...) runs the other threads, and a stop of theirs meanwhile is served in it, as the evaluation may wait for them. An inspection (`bt`, `info`, `outline`, `trace object`) runs them too, as an `inspect` may wait for them (#877), but their stops are deferred until the stop at the prompt ends, as in rdbg 1.12.0. A command that runs the threads and does not end while a stop is deferred may wait for that stop's thread (a lock it holds, as in `InspectionWaitingForADeferredStopTest`): after a while (3 seconds on rdbg, any time in the model) it is marked, and the deferred stops are served in it as in an evaluation.
- At a prompt the session takes the events that need none (pauses, loads, stops it defers, replies it keeps, thread ends), so that a thread paused meanwhile can be switched to.
- A thread that ends tells the session by `:thread_end`. The session forgets its waits, answers each command it did not reply to, and ends its stops once no command sent there goes on.

The model checks, for every order of the steps within the bounds:

- a thread outside any wait has no command queued (`NoCmdToRunner`), and no thread gets more `:continue` than it has waits (`ContinueBound`);
- the session never counts more waits of a thread than it has (`ViewSound`);
- at a prompt the selected thread can take a command, and the stop on top is its thread's innermost wait unless that thread ended (`PromptOK`);
- the stopper is on only while a stop is served (`StopperOnlyInStop`);
- no deadlock (a run ends with every thread running or ended, and nothing queued).

The first three hold for the threads that have not ended: a command sent to a thread before the session knows of its end is lost, and its end answers it.

## Files

- `ThreadActors.tla`: the model. A thread step reads or writes shared state (a queue, the stopper) once; a session step handles one event or one command atomically, as the session's state is its own and its sends only add to queues. The threads, trap handlers (a SIGURG pause and a user handler on the main thread) and TracePoint contexts are as in `../thread-control/DebugThreads.tla`. A `Thread#kill` (by program code or an evaluation, of a thread other than main) marks the thread; it ends at any later step, also while blocked on its queue.
- `*.cfg`: the bounds. `small`, `load` and `sig` have the bounds of the configurations of the same name in `../thread-control/` (`sig` here has a load too); `big` has 3 threads. `kill`, `kill-sig` and `kill-big` add one `Thread#kill` to `small`, `sig` and `big`; `inspect` and `inspect-big` add one inspection to `small` and `big`, and `inspect-kill-sig` to `kill-sig`.
- The `Not*` operators at the end are reachability checks: each should be violated, which shows that the model reaches nested stops, deferred stops, kept replies, a prompt at a paused thread, a nested stop in an evaluation, a SIGURG stop, a pause in a trap handler, a command sent to a thread whose reply is kept, a stop deferred during an inspection, a command marked as waited, and a deferred stop served in it.

## Results (TLC 2026-12-18)

| cfg | What | Result |
|---|---|---|
| `small` | 2 threads, 2 breakpoint hits, 1 evaluation, 1 query, 1 switch | no error, 1,561 states |
| `load` | `small` and 1 load | no error, 4,596 states |
| `sig` | `load`, 1 SIGURG pause and 1 user trap handler | no error, 179,054 states |
| `big` | 3 threads, 3 breakpoint hits, 2 evaluations, 1 query, 1 load, 1 SIGURG, 1 user trap handler, 2 switches | no error, 34,794,107 states, depth 56 (15 minutes, 6 workers) |
| `kill` | `small` and 1 kill | no error, 5,061 states |
| `kill-sig` | `sig` and 1 kill | no error, 559,558 states |
| `inspect` | `small` and 1 inspection | no error, 4,057 states |
| `inspect-kill-sig` | `kill-sig` and 1 inspection | no error, 1,632,934 states |
| `inspect-big` | `big` and 1 inspection | no error, 121,160,834 states, depth 60 (58 minutes) |
| `kill-big` | `big` and 1 kill | no error, 199,754,379 states, depth 57 (1 hour 46 minutes) |

Before a waiting command could be marked (2026-12-17) the counts were 1,455 (`small`), 4,252, 148,822, 18,803,124 (`big`), 4,722, 465,438, 3,553, 1,196,193, 53,579,451 and 109,081,952.

The same bounds in `../thread-control/` give 1.6 to 14 million states, or stop at F1–F3.

## Holes the model found in the design, fixed

- A thread running a command (a query sent to a paused thread) stops in a SIGURG trap; deferring that stop deadlocks, as the session waits for the command's reply. A thread with a command sent is served at once.
- A reply kept while a stop is nested above its own was counted as done: an evaluation sent meanwhile resumed that thread as a pause, and serving the reply later selected a running thread. A kept reply stays in `@sent`, marked replied, until it is served.

With kills (`kill`), each found in a few steps:

- The selected thread ends while its stop's prompt waits (a kill by program code before the stop takes effect later): the prompt's commands go to an ended thread. Its stop ends if it is on top; else the stop's thread is selected again. The command typed is not run.
- An ended thread's stop is left when the stop above it ends, while an evaluation sent at it still runs: its reply comes at a depth that no longer exists, and the evaluating thread is never resumed. Such a stop ends only once no command sent there goes on.
- An ended thread's answer kept for a stop that ended too is never served; on rdbg it would be served at a later, unrelated stop of that depth. It is dropped.
- A reply kept from a thread that then ended selects that thread when it is served. It is served as the thread's end.

## Not in the model

- Steps. A step ends a wait as `:continue` does; the stop it leads to is a new stop.
- The IRB console: it evaluates in the session thread, which takes no event meanwhile. It resumes the pauses it knows of first; a thread that the stopper caught just before is left paused until the evaluation ends.
- Line events inside the debugger. A thread stops in a trap handler outside any TracePoint, so the stopper sees the lines of the debugger's own code while the thread waits there. The model takes a command and marks the thread as running it in one step; on rdbg a line between the two let the stopper pause a thread that ran a command, and the session waited for its reply for ever. A random stress driver found it (2 hangs in 60 runs); `@executing` is now set before the thread runs again.

## Tested on rdbg

- `ThreadEndInCommandTest` (`p Thread.current.kill` at a thread switched to): hangs on master (c74ba50), passes with this design. `ThreadEndAtItsStopTest` covers a thread killed at its own stop and one ending while the prompt waits.
- A random driver (`rdbg -O` and `-A`, three looping threads with conditional breakpoints, random commands including nested stops, `Thread#kill` and SIGURG, and random sleeps put into the hand-offs) found the hangs that led to `ThreadEndAtItsStopTest`. It is not in the repository.
