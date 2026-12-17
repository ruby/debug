# Thread control

## What for

The session thread and the thread clients hand stops, pauses, evaluations and their results to each other through queues (`@q_evt`, each thread's `@q_cmd`) and shared state (`@subsession_stack`, `@tc`, `@stop_status`, the thread stopper, ...). Stops nest when a thread stops in an evaluation of another thread's stop. The model checks that no order of the threads' steps leads to:

- a command left in the queue of a thread that runs (it would be taken at a later, unrelated stop), or more `:continue` than the waits of a thread (`NoCmdToRunner`, `OneContinue`);
- the thread stopper enabled while no stop is served (`StopperOnlyInSub`);
- a thread blocked on its queue that does not say it is waiting (`ModeMatches`), or a raise in the debugger's own checks (`NoError`);
- a deadlock: every thread waits and nothing is queued (TLC's deadlock check; a run that ends with every thread running is allowed).

## Files

- `state-table.md`: the state variables, the transitions on each side and the properties, with the Ruby lines for each. The model is built from it; when the code changes, it shows which part of the model to change.
- `DebugThreads.tla`: the model. One step reads or writes shared state once. Each thread keeps a stack of frames (nested waits, trap handlers, the stopper's TracePoint block). The comment on each action names the Ruby lines it stands for.
- `*.cfg`: the configurations. Each bounds the number of threads and of each kind of operation (breakpoint hits, evaluations, queries, thread switches, loads, SIGURG pauses, user trap handlers), so that TLC can search every state. A result holds only within those bounds.

Switches in the model:

- `AvoidF1` / `AvoidF2`: forbid the thread switch that leads to F1 / F2, so that the search can go past them.
- `Fix2`: the fix for F2, as in the code since it was fixed; FALSE gives the code of 1.12.0.

## Results (model at 69d7b46, v1.12.0; TLC 2026-12-16)

| cfg | What | Result |
|---|---|---|
| `small` | 2 threads, 2 breakpoint hits, 1 evaluation, 1 query, 1 switch | F1 (`NoCmdToRunner`, 26 steps) |
| `small-noF1` | `small` without F1 | F2 (`NoCmdToRunner`, 53 steps) |
| `small-noF1-fix2` | `small-noF1` with `Fix2` | no error, 1,619,287 states |
| `small-noF12` | `small` without F1 and F2 | no error, 1,586,051 states |
| `load` | `small-noF12` and 1 load | no error, 5,908,941 states |
| `sig` | `small-noF12`, 1 SIGURG pause and 1 user trap handler | F3 (deadlock, 68 steps), after 14,379,925 states |

- F1: switching to a thread that the stopper has just caught, before it checks `stopping_threads?`, then an evaluation: the thread leaves its pause and runs, and the `:eval` waits in its queue. Reproduced on rdbg 1.12.0 with a `sleep` put into the window. Gone with the rewrite in `../thread-actors/`.
- F2: switching to the outer thread of a nested stop, then `c`: that thread leaves its own stop while the session still counts it as stopped. Reproduced on rdbg 1.12.0. Fixed: leaving a nested stop sends nothing to a selected thread still in the stack (`Fix2`; `ThreadSwitchToEnclosingStopTest` in test/console/thread_test.rb).
- F3: a SIGURG that reaches main between `evaluation_finished` and `event! :result`, while a stop nested in that evaluation is served: the trap stop is deferred, and the session and main wait for each other. Reproduced on rdbg 1.12.0 with a `sleep` put into the window. Gone with the rewrite in `../thread-actors/`.

## Corrections to the model

Kept so that they are not made again:

- A user trap handler interrupting main while main waits at a breakpoint, and hitting a breakpoint, once gave a counterexample (waiting → waiting, then a raise). On rdbg the handler runs but its breakpoint does not fire: main waits inside the breakpoint's TracePoint block, and a handler that interrupts it runs in that context. The model now gives a handler the TracePoint context it interrupts (`CtxInTP`). Hypothesis H1 in `state-table.md` is retracted for this reason.
- `OneContinue` once allowed one `:continue` per thread. A thread waiting at two nested levels rightly gets two; it now allows one per level.
- `debugger` / `binding.break` were once modeled as stopping outside a TracePoint, which gave a false deadlock. They set a oneshot line breakpoint (session.rb:2976-2990), so they stop inside one.

## Not checked yet

- `sig` with F3 avoided: whether a stop outside a TracePoint (a SIGURG trap) can leave an outer wait behind, as the false deadlock above did.
- 3 threads, nesting depth 3.
- Fixes for F1 and F3.
- `Fix2 = TRUE` in the configurations other than `small-noF1-fix2`.
