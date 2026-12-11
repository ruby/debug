# DAP conformance

## StackTrace

The reference is the repository's [DAP schema](debugAdapterProtocol.json),
particularly `StackTraceArguments` and `StackTraceResponse`. The adapter
processes the request and result in [server_dap.rb](lib/debug/server_dap.rb).

| Case | Actual before the fix | Expected |
| --- | --- | --- |
| Omitted `levels` | Returns at most 1,000 frames | Returns all remaining visible frames |
| `levels: 0` | Returns an empty page | Returns all remaining visible frames |
| Skipped frame before the page boundary | `startFrame` counts the skipped frame | `startFrame` indexes visible frames |
| `totalFrames` with skipped frames | Counts all captured frames | Counts all visible frames |
| Repeated or overlapping requests while stopped | Assigns new IDs to the same frames | Reuses IDs for the same thread and frame |

[`call_stack_with_skip_dap_test.rb`](test/protocol/call_stack_with_skip_dap_test.rb)
uses the existing socket-based DAP harness to check unpaged results, positive
and zero page sizes, and an out-of-range offset against a stack with a skipped
frame. The 1,000-frame fallback was identified in source inspection. The raw
step-back test also checks ID reuse at the same stop and new IDs after the
replay position changes.

`supportsDelayedStackTraceLoading` is pending verification with multiple
threads and a client that uses the capability. The full request, response,
event, and capability inventory remains open.

### Schema coverage

The protocol tests already load the checked-in schema when `json-schema` is
available. `assert_dap_response` validates the command-specific response
fragment. The base envelope, error responses, and event coverage still need
an audit. The paging assertions compare messages from the same stopped
debuggee, including the consistency of frame IDs across requests.

### Test runs

- Stack trace tests on Ruby 4.0.10 reproduced the paging and frame ID failures
  before the fix. All four tests passed after the fix.
- The protocol suite passed all 69 tests with the checked-in schema enabled
  through `json-schema` 6.2.1. The test support suite had three existing
  omissions and no failures.
- The console suite had one color test failure and one existing omission.
  The color test's dependency on the suite's `TERM` setting is tracked in
  [TODO.md](TODO.md) separately from the DAP change.
