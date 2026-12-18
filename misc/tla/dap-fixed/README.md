# The DAP server, fixed

## What for

A design of the DAP server without the holes D1–D5 that `../dap/` found in the current one. It has the same client, debuggee and checks, and these changes:

- The reader decides nothing by the session's state. It answers `pause` and passes every other request to the session. The session takes requests while the program runs, failing those that need a stop, and at a prompt. It holds them only while an evaluation runs at the stop on top. (D3)
- Only the session sends `stopped` events. For `configurationDone` the reader responds and passes the event on, which the session sends if it is at a prompt. (D5)
- References are invalidated whenever a stop is entered or left, nested stops included. When a stop resumes after a nested one, it sends a new `stopped` event and the client asks again. (D1)
- `continue` and `next` carry the stop whose `stopped` event was sent last when the reader took them, and fail at any other stop. (D4)
- A request read when the selected thread ends is answered as failed. (D2)

## What it cannot do

DAP requests name no stop, so the server cannot know which `stopped` events the client had read when it sent a request. `NoStaleControl` (a `continue` acts on the stop the client saw) is still violated in `pipeline-stale`. The client sends `continue` at S1, S1 ends (its thread ends), S2 is entered and its `stopped` event sent, and then the reader takes the `continue`. What the design keeps is `NoUnannouncedControl`: a `continue` or `next` acts only on a stop whose `stopped` event was sent before the reader took it.

The model announces a stop and sends its event in one step. On rdbg the session records the stop after it writes the event. A reader in between tags the stop before. That stop is then not the one on top, so the request fails (`notStopped`) rather than acting on a stop not yet announced.

## Files

- `DapFixed.tla`: the model.
- `strict.cfg`, `pipeline.cfg`: as in `../dap/`, with one thread end at a prompt.
- `pipeline-conflate.cfg`: `pipeline` with `configurationDone` allowed after other requests.
- `pipeline-stale.cfg`: `pipeline` checked with `NoStaleControl`, which cannot hold (see above).
- `reach-*.cfg`: each should be violated. Together they show that the model reaches a nested stop, a stop resumed after it, a thread end at a prompt, and a `scopes` request of the enclosing stop waiting at a nested stop.

## Results (TLC 2026-12-18)

| cfg | Result | States |
|---|---|---|
| `strict` | no error | 98,090, depth 40 |
| `pipeline` | no error | 1,468,625, depth 40 |
| `pipeline-conflate` | no error | 4,993,173, depth 41 (43 s) |
| `pipeline-stale` | `NoStaleControl` violated, as expected | 2,559 |
| `reach-NotNested`, `reach-NotStopResumed`, `reach-NotThreadEnd`, `reach-NotHeldAtNested` | violated, as expected | 3,149, 10,456, 99, 7,242 |

Each passing configuration checks `TypeOK`, `NoUnannouncedControl`, `NoWrongReference`, `ClientSeenReal` (the client never believes a stop that was not entered), and deadlock freedom. Deadlock freedom means every request is answered, or the user is at a prompt.
