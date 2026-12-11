# DAP conformance

## Phase 0 inventory

The [DAP implementation inventory](dap-inventory.md) maps all 45 standard
requests to their handlers and response definitions, accounts for all 17
events and 42 adapter capability fields, and records the observed behavior
of selected requests through the development client.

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
threads and a client that uses the capability.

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

## Array variables

[`VariablesArguments`](debugAdapterProtocol.json) defines the filter and
paging behavior. Array child counts include `#class`, instance variables,
and actual indexed elements, including elements whose value is `nil`.

| Case | Actual before the fix | Expected |
| --- | --- | --- |
| Omitted `filter` | Returns named children only | Returns named and indexed children |
| Omitted or zero `count` with a nonzero `start` | Omitted count can extend the page past the end, and zero count returns an empty page | Returns the remaining children |
| Indexed page past the end | Returns synthetic entries with `nil` values | Returns only existing children |
| Named page | Ignores `start` and `count` | Pages through named children |
| Array `namedVariables` | Omits `#class`, and an empty Array may have no reference | Includes `#class` and exposes it for empty Arrays |
| Indexed filter for an object with no indexed children | May call `size` and `[]` | Returns an empty list |

The Array regression runs through the protocol test harness. A separate Unix
socket session through `misc/dap-client.rb` omitted `supportsVariablePaging`
in `initialize` and retrieved unfiltered and paged Arrays. It also checked a
two-element page at the end of a 100,000-element Array and empty indexed
results for a Hash, a String, and an object with an overriding `[]`.

The full protocol and test support run completed with 85 tests, no failures
or errors, and three existing omissions. The raw hover fixtures were updated
to reflect bounded pages and references for empty Arrays.

## Named child counts

Hash, Struct, Class, Module, and Range included `#class` in the returned
children without reporting it in `namedVariables`. A truncated String added
`#dump` without counting it. The counts now include these entries.
`nil` and `false` also expose the `#class` child their metadata advertises.
The regression test compares the names and counts returned for each shape.

## Named variable paging

Named children in object expansions and local and global scopes now use
`start` and `count`, with zero count returning the remaining children.
An indexed filter returns an empty list for these named-only containers.
Local scope metadata counts the same entries as the expansion, including
`%self` when present. The regression test compares whole lists with pages
from a Hash and both scopes.

## Invalid variable references

The existing error path rejects zero and unknown `variablesReference` values.
The regression test checks that a valid request can still retrieve locals in
the same stop after those errors. Reference expiry across stops remains open.

## Evaluate arguments

Omitting `frameId` previously returned an error. The request now evaluates
with Ruby's top-level binding, as required by the global-scope default in
`EvaluateArguments`. Omitting `context` uses normal evaluation, as does
the `variables` context. An invalid frame ID or a missing or non-string
expression returns a failed response.
The regression test compares top-level evaluation with evaluation of a method
local and checks the existing hover behavior. Clipboard support and routing to
frames owned by another thread remain open.

## Unsupported requests

An unknown DAP command raised in the socket reader, emitted `terminated`,
and closed the client connection. It now returns a failed response on the
same connection. The regression checks that the debuggee remains stopped at
the original breakpoint until the client explicitly continues it.

## Completion input

`CompletionsArguments` defaults an omitted `line` to the first line.
The previous implementation selected the last line and dropped trailing
empty lines. Empty text and a cursor on a trailing empty line now return an
empty target list. Invalid input or an unavailable frame returns an error,
and the same connection can still request completions.

Completion items now carry the UTF-16 span of the typed prefix. Applying a
suggestion replaces that prefix and preserves a method receiver and the text
after the cursor. The regression applies the returned edits to ASCII,
multiline, and non-BMP input.

Omitting `frameId` selects Ruby's top-level binding. The regression confirms
that a global constant is suggested and that method-local candidates depend
on an explicit frame.

For clients identifying themselves as VS Code, the adapter sends the
completion start offset in the zero-based form used by the Debug Console.
The same completion request is tested for both coordinate conventions.
Method completion candidates omit `detail` when there is no description
because the schema permits a string for this optional field.

## Thread routing for inspection

Queries now go to the waiting thread that owns the requested thread ID,
frame, or variable. Reading another thread's stack, scopes, variables, or
completions preserves the active thread. Evaluation selects the requested
thread before releasing the others for normal debugger evaluation.
The regression stops in the main thread and inspects the worker through DAP.

## Thread routing for stepping

`next`, `stepIn`, `stepOut`, and `stepBack` use the waiting thread
specified by `threadId`. An unavailable thread receives an error before
execution changes. Forward steps use the existing all-stop stepping
mechanism. Step back acknowledges a successful request before the replay
stop. The regression steps a worker from a breakpoint in the main thread
and checks the reported stop thread.

## Continue and pause

`continue` and `pause` reject IDs that are absent from the managed thread
list. With a valid ID, continue resumes all threads and pause still uses the
process-wide interrupt. A continue request made while running receives
`notStopped`. A queued continue is tied to the current debugger
subsession, so it cannot resume a later subsession.

## Disconnect arguments

`disconnect` accepts a request with no `arguments` object. The regression
checks that the adapter acknowledges it and that an attached debuggee
resumes and finishes. Default termination after `launch` is tracked
separately because it changes the debuggee lifecycle.

A malformed argument object or a non-boolean `terminateDebuggee` returns
an error before changing breakpoints or execution. A second regression
continues to an existing breakpoint after these errors on the same
connection.

## Coordinate bases

`initialize` defaults line and column coordinates to one-based and accepts
false for either `linesStartAt1` or `columnsStartAt1` independently.
The DAP layer converts breakpoint lines to Ruby line numbers, returns
stack frame coordinates in the client's bases, and uses those bases for
completion input and replacement offsets. The VS Code completion start
offset remains zero-based.

The regressions verify the actual breakpoint location by evaluating a local
at the stop, and compare the returned coordinates and completion edits.
The remaining client capabilities are pending.

## Path format negotiation

`initialize` defaults to the native `path` format. Requests for `uri` or
another unsupported format now receive an error before the adapter
announces `initialized`. The transport closes after the failed handshake,
and the debuggee remains available for a new connection using native paths.
