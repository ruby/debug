# Thread control as actors

## What for

A redesign of the thread control after the model in `../thread-control/` found F1–F4: each came from the session thread and a thread client reading and writing the same state (`@stop_status`, `handled`, `@evaluations`, `stopping_threads?`, ...) and deciding by values the other side could change meanwhile.

In this design the session thread is the only owner of the control state. A thread tells it of each wait by an event (`:suspend`, `:pause`, `:load`, ...), and a wait ends only by a command from it. A thread decides by its own state alone:

- The thread stopper (a `:line` TracePoint) pauses a thread unless the thread runs a command of the session (`ThreadClient#executing?`). The thread always reports the pause and waits; the session answers a pause it does not need (the threads run again) with `:continue`. The stopper's enable flag is the one shared value left, and only a hint.
- The session knows of each thread the waits not ended (`@waits`: `:stop` or `:pause`, innermost last) and the commands not served (`@sent`: kind, the stop depth it was sent at, the wait it went to). From these it decides whether a thread can take a command (`stopped_thread_client?`), which threads to resume, and whether a stop is served now, nested, or deferred.
- An evaluation (`p`, `display`, ...) runs the other threads, and a stop of theirs meanwhile is served in it, as the evaluation may wait for them. An inspection (`bt`, `info`, `outline`, `trace object`) runs them too, as an `inspect` may wait for them (#877), but their stops are deferred until the stop at the prompt ends, as in rdbg 1.12.0.
- At a prompt the session takes the events that need none (pauses, loads, stops it defers, replies it keeps), so that a thread paused meanwhile can be switched to.

The model checks, for every order of the steps within the bounds:

- a thread outside any wait has no command queued (`NoCmdToRunner`), and no thread gets more `:continue` than it has waits (`ContinueBound`);
- the session never counts more waits of a thread than it has (`ViewSound`);
- at a prompt the selected thread can take a command, and the stop on top is its thread's innermost wait (`PromptOK`);
- the stopper is on only while a stop is served (`StopperOnlyInStop`);
- no deadlock (a run ends with every thread running and nothing queued).

## Files

- `ThreadActors.tla`: the model. A thread step reads or writes shared state (a queue, the stopper) once; a session step handles one event or one command atomically, as the session's state is its own and its sends only add to queues. The threads, trap handlers (a SIGURG pause and a user handler on the main thread) and TracePoint contexts are as in `../thread-control/DebugThreads.tla`.
- `*.cfg`: the bounds. `small`, `load` and `sig` have the bounds of the configurations of the same name in `../thread-control/` (`sig` here has a load too); `big` has 3 threads. `inspect` and `inspect-big` add one inspection to `small` and `big`.
- The `Not*` operators at the end are reachability checks: each should be violated, which shows that the model reaches nested stops, deferred stops, kept replies, a prompt at a paused thread, a nested stop in an evaluation, a SIGURG stop, a pause in a trap handler, a command sent to a thread whose reply is kept, and a stop deferred during an inspection.

## Results (TLC 2026-12-17)

| cfg | What | Result |
|---|---|---|
| `small` | 2 threads, 2 breakpoint hits, 1 evaluation, 1 query, 1 switch | no error, 1,455 states |
| `load` | `small` and 1 load | no error, 4,252 states |
| `sig` | `load`, 1 SIGURG pause and 1 user trap handler | no error, 148,822 states |
| `big` | 3 threads, 3 breakpoint hits, 2 evaluations, 1 query, 1 load, 1 SIGURG, 1 user trap handler, 2 switches | no error, 18,803,124 states, depth 56 |
| `inspect` | `small` and 1 inspection | no error, 3,553 states |
| `inspect-big` | `big` and 1 inspection | no error, 53,579,451 states, depth 60 |

The same bounds in `../thread-control/` give 1.6 to 14 million states, or stop at F1–F3.

## Holes the model found in the design, fixed

- A thread running a command (a query sent to a paused thread) stops in a SIGURG trap; deferring that stop deadlocks, as the session waits for the command's reply. A thread with a command sent is served at once.
- A reply kept while a stop is nested above its own was counted as done: an evaluation sent meanwhile resumed that thread as a pause, and serving the reply later selected a running thread. A kept reply stays in `@sent`, marked replied, until it is served.

## Not in the model

- Steps. A step ends a wait as `:continue` does; the stop it leads to is a new stop.
- The IRB console: it evaluates in the session thread, which takes no event meanwhile. It resumes the pauses it knows of first; a thread that the stopper caught just before is left paused until the evaluation ends.
- A thread that ends.
