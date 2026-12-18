# The DAP server

## What for

To check the DAP server's request handling against the DAP specification (`debugAdapterProtocol.json`, *Overview: Lifetime of Object References*) when requests and stops race. The parties are a client, the reader thread (`UI_DAP#process_request`) and the session thread:

- The reader takes requests in order. It answers `pause` and `configurationDone` itself and queues the rest to `@q_msg`, which the session reads only at a prompt (`Session#wait_command`).
- The reader decides by the session's state (`in_subsession?`, `subsession_id`, `serving_thread_client`), which the session may change before the reader acts. Reading the state and acting on it are two separate steps in the model.
- A frame or variable reference is valid until the outermost stop ends (`DAPReferences#invalidate_stop`). A nested stop only starts new frame ids (`start_stop`).

The debuggee is abstract. While it runs it may stop (a breakpoint, a step, the SIGURG sent by `pause`), and an evaluation may stop again (a nested stop, as in `StopInEvaluationTest`). The thread control under it is `../thread-actors/`.

The client sends only requests that are valid by what it has seen: `continue`, `next`, `evaluate` (with a `frameId`) and `scopes`/`variables` (with a reference of the stop it last saw) after a `stopped` event, and `pause` while it believes the program runs. With `Pipeline` it may send a request before the earlier ones are answered, as DAP allows. Without it, it waits for the responses unless a new `stopped` event comes, for example a nested stop in an `evaluate` it is waiting for.

## Properties (from the DAP specification)

| Property | Spec |
|---|---|
| Each request read gets a response (`NoDroppedRequest`; a state where the client waits for ever is a deadlock) | Base protocol: each request has one response with its `request_seq` |
| A reference is answered only for the stop it was made at (`NoWrongReference`) | `ScopesArguments.frameId`: "must have been obtained in the current suspended state". `variablesReference`: valid "as long as execution remains suspended" |
| `continue` and `next` act on the stop the client sent them at (`NoStaleControl`) | Not stated by the spec. A request acting on a stop the client has not seen yet is a surprise |
| A `stopped` event names a stop that is current (`NoStaleStoppedEvent`) | `StoppedEvent`: execution has stopped |

## Files

- `DapServer.tla`: the model.
- `strict.cfg`: 2 breakpoint stops, 1 nested stop, 2 `continue`s, 1 `next`, 1 `evaluate`, 1 `scopes`, 1 `pause`, and a client that waits for responses.
- `pipeline.cfg`: `strict` with a client that pipelines its requests.
- `pipeline-noref.cfg`: `pipeline` without `NoWrongReference`.
- `pipeline-hang.cfg`: `pipeline` with only `TypeOK`, to look for deadlocks.
- `end-hang.cfg`: `strict` with one thread ending at the prompt (`take_quiet_events` returns `:left`).
- `conflate.cfg`: `strict` with `configurationDone` allowed after other requests.
- `dap_repro.rb`: the raw DAP client that reproduces D1–D3 on rdbg (`ruby dap_repro.rb wrongref|thread_end|after_continue`).
- `reach-*.cfg`: reachability checks. Each should be violated, which shows that the model reaches a nested stop and a `stop_resumed`.

## Results (TLC 2026-12-18)

Each configuration stops at its first violation. The configurations are split so that each check is seen on its own.

| cfg | Result | States | Finding |
|---|---|---|---|
| `strict` | `NoWrongReference` violated | 1,498 | D1 |
| `pipeline` | `NoWrongReference` violated | 3,941 | D1 |
| `pipeline-noref` | `NoStaleControl` violated | 5,164 | D4 |
| `pipeline-hang` | deadlock | 194,701 | D3 |
| `end-hang` | `NoDroppedRequest` violated | 272 | D2 |
| `conflate` | `NoStaleStoppedEvent` violated | 939 | D5 |
| `reach-NotNested`, `reach-NotStopResumed` | violated, as expected | 420, 2,008 | |

No configuration has run with all checks passing yet: every one stops at D1–D5. A model of a fixed design is still to be written.

## Findings

Each finding is reproduced by a raw DAP client (`rdbg -O --sock-path`, Ruby 4.0.10, on the code before the fixes), or marked as found only by the model.

- **D1: a reference made at one stop is answered at a nested stop (spec violation, reproduced).** At a stop at line 6 (`outer = 10`), the client sends `evaluate m(5)` and `scopes` for frame 1 together, as a client does when it evaluates a watch and shows the variables. The evaluation stops at a breakpoint in `m`. The queued `scopes` is then read at that nested stop, and frame 1 (thread, depth 0) now names `m`'s frame:
  ```
  #=> scopes/variables of frame 1: %self=main, x=5, y=nil   (expected: outer=10, or an error)
  ```
  The reverse also holds in the model: references made at a nested stop stay valid after it ends, as only the outermost stop's end invalidates them.
- **D2: the request read when the selected thread ends is dropped (spec violation, reproduced).** `Session#wait_command` returns without a response when `take_quiet_events` returns `:left`. With `ThreadEndAtItsStopTest`'s program, an `evaluate :not_run` sent after the worker is killed gets no response: no response within 5 s, and still none after the program stopped again at line 6. This is right for the console (the command typed is not run), but a DAP request must still be answered.
- **D3: a request that reaches the session after its stop ended waits for the next stop (spec violation, reproduced).** `evaluate`, `scopes`, `variables`, `stackTrace`, `source`, `completions` and `exceptionInfo` are queued to `@q_msg` whether the program is stopped or running. A watch `evaluate` sent right after `continue` (before its response) gets no response within 5 s while the program loops. When the program stops again, it is answered there, with `Invalid or unavailable frameId`. If the program does not stop again, it is never answered.
- **D4: a `continue` sent at a stop can continue a nested stop that the client has not seen (model only).** The client sends `evaluate` and then `continue` at stop S1, for example F5 pressed while a watch evaluation runs. The evaluation stops at S2 before the reader reads the `continue`. The reader tags the `continue` with `subsession_id` = S2, so S2 is continued, and a breakpoint in the evaluated code is passed by. If the reader reads it before S2, the tag check fails it with `notStopped`. `next` carries no tag, so a `next` read at S2 steps S2.
- **D5: `configurationDone` after other requests can send a `stopped` event for a stop that has ended (model only).** The reader reads `serving_thread_client` and then sends the event. A `next` queued before it can end the stop between the two. The spec makes `configurationDone` the last configuration request, so a conforming client sends it before any step. Low priority.

## Fixed

The fixes follow the design checked in `../dap-fixed/`:

- D2: "Answer a DAP request read when the selected thread ended". The request read is answered `notStopped`.
- D1: "End DAP references at every stop entered or left, nested ones too". References end at every stop entered or left, nested ones too.
- D3, D4, D5: "Answer each DAP request for a stop, also when the stop ends first". The reader queues a request for a stop with the stops locked, and fails it while the program runs. The last stop's end fails the requests still queued. `continue` and `next` carry the stop announced last. `configurationDone`'s `stopped` event is sent with the stops locked.

D4 is fixed only as far as DAP allows: a `continue` can still act on a stop whose `stopped` event had been sent, but not yet read by the client, when the client sent it (see `../dap-fixed/README.md`). `test/protocol/request_race_dap_test.rb` covers D1–D3. D4 and D5 depend on timing and have no test.

## Not in the model

- `disconnect`, `terminate`, `setBreakpoints` (with the breakpoint lock), and `,` debugger commands sent through `evaluate`.
- A `next` at a nested stop is modelled as a `continue`. The step's own stop is not modelled.
- Thread ids. `stackTrace` and `threads` are not modelled. A `stackTrace` queued while the program runs is answered at the next stop with that stop's frames.
