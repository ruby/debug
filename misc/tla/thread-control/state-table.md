# State table of the thread control (before the model)

Target commit: 69d7b46 (v1.12.0): the core of the thread control in `lib/debug/session.rb` and `lib/debug/thread_client.rb`.
Out of scope (and left out of the model): the UI and the contents of DAP/CDP messages, record/replay, postmortem, fork and the multi-process control of ProcessGroup, and Ractors.

Each item cites the lines of code it rests on. Section 6 lists hypotheses made by reading the code, not by running it.

## 1. Actors

| Symbol | What | Where it runs |
|---|---|---|
| S | the session thread (`@session_server`, `session_server_main`) | its own thread |
| T_i | the ThreadClient of each debuggee thread | that thread |
| SIG | trap handlers (the SIGURG handler that `setup_interrupt` installs, and traps the user installs) | interrupts the T of the main thread |
| STOPPER | `@thread_stopper` (a `:line` TracePoint) | runs on each T_i |
| R | the reader thread of the UI (a management thread). A DAP pause raises SIG by `Process.kill(SIGURG)` | its own thread |

Ruby has a GVL, but a thread switch can happen between almost any two Ruby statements. In the model, one step reads or writes shared state once.

## 2. State variables

### ThreadClient (one per thread)

| Variable | Values | Written by | Read by | Code |
|---|---|---|---|---|
| `@mode` | `:running` / `:waiting` | T only | T (`on_trap`, STOPPER), for display | thread_client.rb:146-172 |
| `@stop_status` | nil or `StopStatus(kind ∈ {:suspend,:pause}, handled, evaluation)` | T makes and replaces the struct; S sets `handled` | S (`pause_unhandled?`, `stop_evaluation`), T (matching a `:resume`) | :174-197, :348, :359 |
| saved `@stop_status` | saved in `outer_status` for each nested stop and restored by ensure (**T's call stack is the stack of its stops**) | T | — | :256-263, :308, :371 |
| `@q_cmd` | Queue | S pushes | T pops | :233-236, :946 |
| `@step_tp` | TracePoint or nil | T | — | :388-433 |

### Session (one)

| Variable | Values | Written by | Read by | Code |
|---|---|---|---|---|
| `@q_evt` | Queue (inactive once closed) | every T pushes, `deactivate` closes | S pops | session.rb:119, 165, 270 |
| `@tc` | the selected ThreadClient, or nil | S | S, T (through `stopped_thread_client?`) | :410, 1807, 1956 |
| `@subsession_stack` | the tcs of the stops being served (nested) | S | S, STOPPER (`in_subsession?`), T (`serving_thread_client`) | :131, 1928, 1936 |
| `@subsession_id` | integer, +1 at each stop entered | S | T (`step_tp` records it, `stop_stepping?` compares) | :137, 189, 1917 |
| `@deferred_suspends` | deferred `:suspend` events | S | S | :132, 294, 363 |
| `@deferred_results` | deferred `:result` events | S | S | :133, 291, 370 |
| `@evaluations` | `Evaluation(tc, id, depth, finished)` | S replaces the array; **the evaluating thread T writes `finished`** | S, T (`current_evaluation`, also called in a signal handler) | :318-342, thread_client.rb:1132, server_dap.rb:1472 |
| `@nested_stop_left` | bool | S | S | :136, 511-516, 1919, 1941, 1946 |
| `@preset_command` / `@outer_preset_commands` | preset commands per nesting level | mostly S; **`add_preset_commands` writes from the calling thread** | S | :518-533, 572-593, 1933 |
| STOPPER enabled | bool | S (`stop_all_threads` / `restart_all_threads`); **`irb_integration.rb:8,13` switches it from the thread that runs irb** | T (`stopping_threads?`) | :1894-1913 |
| lock of `@process_group` | kept by ProcessGroup | S | — | :1925, 1942 |
| `@th_clients` | `{Thread => ThreadClient}` | S adds; **the ending thread itself deletes** (`@tp_thread_end`) | S | :237-239, 1836-1863 |

Bold marks a write by a thread other than the variable's main owner. These need care when choosing the size of a model step.

## 3. The states of T (one level)

The state of T is a stack of nested stop levels. Each level is one of:

| Abstract state | `@mode` | `@stop_status.kind` | Meaning |
|---|---|---|---|
| RUN | running | (outer value) | running normally; stepping if `@step_tp` is set |
| W_SUSP | waiting | :suspend | has sent `:suspend` and waits on `@q_cmd` |
| W_PAUSE | waiting | :pause | stopped by STOPPER and waits on `@q_cmd` (sends no event) |
| W_REPLY | waiting | nil | has sent `:load` / `:trace` / `:init` and waits for the reply |
| CMD | running | (value of the level) | runs a command it took (`:eval` runs user code, where the next level's stop can happen) |

### Transitions of T

| # | Trigger | Precondition | Action | Code |
|---|---|---|---|---|
| T1 | `suspend` by a breakpoint, a step or a trap | not management | save → `stop_status=(suspend,false,current_evaluation)` → waiting → `q_evt << :suspend` → wait | thread_client.rb:303-372 |
| T2 | STOPPER calls `on_pause` | `in_subsession?`, running and `tc != @tc` | `stop_status=(pause,false)` → waiting. If STOPPER is disabled, back to running and leave; if enabled, wait | :358-367, session.rb:1874-1892 |
| T3 | `wait_reply` (load / trace / init) | not management | save → `stop_status=nil` → waiting → send the event → wait | :252-264 |
| T4 | pop from `@q_cmd` | waiting | ensure sets running. `:continue` and nil (closed) leave the level. `:resume s` leaves only if `s.equal?(@stop_status)`, else it is dropped and T waits again. Anything else is CMD | :943-962 |
| T5 | CMD ends | — | `event! :result` → back to waiting. `:eval` calls `evaluation_finished` (`finished=true`) before sending | :1132-1133 |
| T6 | CMD is a step | — | set `@step_tp`, leave the level, RUN | :964-1071 |
| T7 | trap (SIGURG) | nothing if `waiting?`; T1 (`:trap`) if running | | :291-297 |

`set_mode` checks only running ← waiting; the check of waiting → waiting is commented out (:155-157).

## 4. Transitions of S (`process_event`)

Order of taking events (`pop_event`, :290-295): (1) a `@deferred_results` entry whose tc is at the top of the stack → (2) outside a subsession, the head of `@deferred_suspends` → (3) `@q_evt.pop`.

| # | Event | Condition | Action | Code |
|---|---|---|---|---|
| S1 | defer `:suspend` | in a subsession, tc is neither the top of the stack nor `@tc`, and not `stopped_in_evaluation?(tc)` | push to `@deferred_suspends` | :359-365 |
| S2 | take `:suspend` | not S1 | `stop_handled` → `@tc=tc` → enter (`subsession_id+=1`, `nested_stop_left=false`; at the first level, enable STOPPER and lock pg) → push → from the second level, save the preset → tell the UI → wait for commands (eval the displays if any) | :367, 410, 428-468, 1915-1929 |
| S3 | defer `:result` | tc is in the stack but not at the top, and is not `@tc` | push to `@deferred_results` | :368-371 |
| S4 | take `:result` | not S3 | `@tc=tc` → in most cases enable STOPPER again → `notify_stop_resumed` → wait for commands | :469-502 |
| S5 | `:load` / `:trace` | — | `@tc` unchanged → `tc << :continue` | :410, 416-426 |
| S6 | `:init` | — | `@tc=tc` → enter → wait for commands | :413-415 |
| S7 | `:thread_begin` | — | make a ThreadClient → reply | :381-388 |

### Transitions S makes on commands

| # | Command | Action | Code |
|---|---|---|---|
| C1 | continue / step / finish etc. | `leave_subsession`: restore the outer preset → pop (served_tc) → if the stack is empty, unlock pg, else `nested_stop_left=true` → `restart_all_threads` (disable STOPPER, `:resume` each unhandled pause except `@tc` and management) → `served_tc << :continue` if `served_tc != @tc` → `@tc.stop_handled` → `@tc << type` → `@tc=nil` | :1931-1960 |
| C2 | eval (console p / pp / expressions, DAP evaluate, display) | add `Evaluation(@tc, id, stack depth)` → `restart_all_threads` → `@tc << req`. **S leaves the command wait and goes back to `pop_event`; the subsession level stays in the stack** | :314-326 |
| C3 | queries that restart the other threads (bt, info, outline, trace object) | `restart_all_threads` → `@tc << req` | :309-312 |
| C4 | queries that do not (frame, list, some of break, most of DAP) | `@tc << req` | :305-307 |
| C5 | thread switch | `@tc=tc` if `stopped_thread_client?(tc)` | :1802-1813, 1868-1872 |

S's call stack does not nest. Only `@subsession_stack` and the stacks on the T side hold the nesting; S goes back to `pop_event` each time.

## 5. Properties to check (candidates for the model)

Safety:
- P1 A command that ends a wait (one level of T): `:continue`, a matching `:resume`, a step: reaches it at most once. An extra `:continue` would end a later, unrelated stop.
- P2 Each element of `@subsession_stack` matches a level of that thread (W_SUSP / W_REPLY(init) / CMD above it). The depths of the stack and of the T side agree.
- P3 When `@tc != nil`, `@tc` is at a level that can take a command (`stopped_thread_client?` is true).
- P4 If STOPPER is enabled, `in_subsession?` is true; only when S is at rest (waiting for commands).
- P5 An unhandled pause is resumed exactly once by `restart_all_threads` (the job of `handled`).
- P6 `@mode` changes as in the table (whether waiting → waiting is allowed: section 6).

Liveness / deadlock:
- P7 Never: S blocked on `@q_evt.pop`, every T blocked on `@q_cmd.pop`, and every queue empty (the kind of deadlock the comment at session.rb:1876-1881 describes).
- P8 A deferred event is served eventually.
- P9 If the user keeps continuing, every T eventually goes back to RUN.

## 6. Not confirmed (hypotheses made by reading the code)

- **(Retracted, 2026-12-17)** Step 2 of H1 below did not happen on rdbg. While main waits inside the TracePoint of a breakpoint, a breakpoint does not fire in a trap handler that interrupts it either. See "Corrections to the model" in `README.md`. The text below is kept as written before the retraction.
- **H1 After waiting → waiting, `@mode` no longer matches.** If a user's trap handler interrupts the main thread while it waits on `@q_cmd.pop` (waiting) and hits a breakpoint, `suspend` makes the transition waiting → waiting (probably what the TODO at :155 is about). Leaving the inner level, ensure sets running (:951), so the outer level stays blocked on `@q_cmd.pop` with `@mode == :running`. A SIGURG then makes `on_trap` see running and enter `suspend :trap`, which sends `:suspend` while the outer level is still being served. To check with the model and a small repro.
- **H2 Variables written by a thread that does not own them (bold in section 2).** T writes `Evaluation#finished`, and S reads it by `reject(&:finished)`. `irb_integration` switches STOPPER. The ending thread deletes from `@th_clients`. Whether each read and write can be one step is decided when writing the model.
- **H3 `restart_all_threads` against STOPPER.** If T makes the T2 check "is STOPPER enabled" and starts waiting between S disabling STOPPER and S running `resume_pause`, the resume might not reach it, depending on `handled`. The model checker counts every order of the T2 check (:363) and S's `resume_pause`.

## 7. Scope of the model (the plan)

- 2 or 3 threads (one of them main, which takes SIG). Nesting depth 2.
- The behavior of T is abstract: "hits a breakpoint", "a step ends", "passes a `:line` (STOPPER)" and "loads" are nondeterministic choices while RUN.
- Commands are told apart only by the kinds C1-C5, with no arguments. Inside an eval, "ends doing nothing" or "hits a breakpoint" is chosen nondeterministically.
- SIG can interrupt the main thread at any level (for H1).
- Tools: TLA+ (PlusCal) and TLC; queues are Sequences. (The model ended up in plain TLA+, not PlusCal.)
