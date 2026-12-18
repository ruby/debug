# The DAP server, fixed

## What for

A design of the DAP server without the holes D1–D5 that `../dap/` found in the current one. It has the same client, debuggee and checks, and these changes:

- The reader queues a request for a stop with the stops locked (`Session#synchronize_stops`, held by the session as it enters a stop or leaves one). While the program runs, the reader fails the request at once (`notStopped`). The session leaves the last stop with the lock held and fails the requests still queued (`UI_DAP#stops_left`). No request waits while the program runs (`NoQueueWhileRunning`); the session holds them only while an evaluation runs at the stop on top. (D3)
- The reader sends `configurationDone`'s `stopped` event with the stops locked, so the stop it names is on top. (D5)
- References are invalidated whenever a stop is entered or left, nested stops included. When a stop resumes after a nested one, it sends a new `stopped` event and the client asks again. (D1)
- `continue` and `next` carry the stop whose `stopped` event was sent last when the reader took them, and fail at any other stop. (D4)
- A request read when the selected thread ends is answered as failed. (D2)

## What it cannot do

DAP requests name no stop, so the server cannot know which `stopped` events the client had read when it sent a request. `NoStaleControl` (a `continue` acts on the stop the client saw) is still violated in `pipeline-stale`. The client sends `continue` at S1, S1 ends (its thread ends), S2 is entered and its `stopped` event sent, and then the reader takes the `continue`. What the design keeps is `NoUnannouncedControl`: a `continue` or `next` acts only on a stop whose `stopped` event was sent before the reader took it.

The session records a stop as announced (`UI_DAP#send_stopped`) in a step after it writes the event (`Record`). A reader in between tags the stop before. That stop is then not the one on top, so the request fails (`notStopped`) rather than acting on a stop not yet announced.

## Files

- `DapFixed.tla`: the model.
- `strict.cfg`, `pipeline.cfg`: as in `../dap/`, with one thread end at a prompt.
- `pipeline-conflate.cfg`: `pipeline` with `configurationDone` allowed after other requests.
- `pipeline-stale.cfg`: `pipeline` checked with `NoStaleControl`, which cannot hold (see above).
- `reach-*.cfg`: each should be violated. Together they show that the model reaches a nested stop, a stop resumed after it, a thread end at a prompt, and a `scopes` request of the enclosing stop waiting at a nested stop.

## Results (TLC 2026-12-18)

| cfg | Result | States |
|---|---|---|
| `strict` | no error | 135,936, depth 45 |
| `pipeline` | no error | 1,988,218, depth 46 |
| `pipeline-conflate` | no error | 6,860,182, depth 46 (59 s) |
| `pipeline-stale` | `NoStaleControl` violated, as expected | 9,283 |
| `reach-NotNested`, `reach-NotStopResumed`, `reach-NotThreadEnd`, `reach-NotHeldAtNested` | violated, as expected | 1,767, 9,114, 909, 3,723 |

Each passing configuration checks `TypeOK`, `NoQueueWhileRunning`, `NoUnannouncedControl`, `NoWrongReference`, `ClientSeenReal` (the client never believes a stop that was not entered), and deadlock freedom. Deadlock freedom means every request is answered, or the user is at a prompt.

The checks catch a broken design: with the requests left queued when the last stop ends (`QAfter` returning the queue), `strict` violates `NoQueueWhileRunning`.

An earlier version of this model ("Add a TLA+ model of a fixed DAP server") had the session take requests while the program runs. The implementation locks the stops instead, so the model was rewritten in that form. Writing it showed that `configurationDone`'s event needs the lock at a stop's entry too: else a nested stop entered meanwhile makes the event name a stop no longer on top.
