# DAP conformance

## StackTrace

The reference is the DAP schema, `debugAdapterProtocol.json` (the protocol
tests download it into the repository root; it is not checked in),
particularly `StackTraceArguments` and `StackTraceResponse`. The adapter
processes the request and result in [server_dap.rb](../lib/debug/server_dap.rb).

| Case | Actual before the fix | Expected |
| --- | --- | --- |
| Omitted `levels` | Returns at most 1,000 frames | Returns all remaining visible frames |
| `levels: 0` | Returns an empty page | Returns all remaining visible frames |
| Skipped frame before the page boundary | `startFrame` counts the skipped frame | `startFrame` indexes visible frames |
| `totalFrames` with skipped frames | Counts all captured frames | Counts all visible frames |
| Repeated or overlapping requests while stopped | Assigns new IDs to the same frames | Reuses IDs for the same thread and frame |

[`call_stack_with_skip_dap_test.rb`](../test/protocol/call_stack_with_skip_dap_test.rb)
uses the existing socket-based DAP harness to check unpaged results, positive
and zero page sizes, and an out-of-range offset against a stack with a skipped
frame. The 1,000-frame fallback was identified in source inspection. The raw
step-back test also checks ID reuse at the same stop and new IDs after the
replay position changes.

The adapter advertises `supportsDelayedStackTraceLoading`. The worker-thread
regression reconstructs each thread's full stack from an initial one-frame
page and a request for the rest, including stable frame IDs and `totalFrames`.

### Schema coverage

The protocol tests already load the downloaded schema when `json-schema` is
available. `assert_dap_response` validates the command-specific response
fragment. The base envelope, error responses, and event coverage still need
an audit. The paging assertions compare messages from the same stopped
debuggee, including the consistency of frame IDs across requests.

### Test runs

- Stack trace tests on Ruby 4.0.10 reproduced the paging and frame ID failures
  before the fix. All four tests passed after the fix.
- The protocol suite passed all 69 tests with the downloaded schema enabled
  through `json-schema` 6.2.1. The test support suite had three existing
  omissions and no failures.
- The console suite had one color test failure and one existing omission.
  The color test's dependency on the suite's `TERM` setting is tracked in
  [TODO.md](TODO.md) separately from the DAP change.

## Array variables

The schema's `VariablesArguments` defines the filter and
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
the same stop after those errors. Resuming execution or changing the replay
position invalidates frame IDs, local scope references, and references to
objects reached through the local scope. Evaluation results and their children remain
available for later inspection. New IDs increase monotonically so an expired
ID cannot resolve to another object or frame. The fixed global scope refers
to the current global namespace. Starting a new debuggee process creates a
new session with new reference tables. `threadId` continues to identify a
managed thread across stops.

See [DAP's lifetime of object references](https://microsoft.github.io/debug-adapter-protocol/overview#lifetime-of-objects-references).

## Evaluate arguments

Omitting `frameId` previously returned an error. The request now evaluates
with Ruby's top-level binding, as required by the global-scope default in
`EvaluateArguments`. Omitting `context` uses normal evaluation, as does
the `variables` context. An invalid frame ID or a missing or non-string
expression returns a failed response.
The regression test compares top-level evaluation with evaluation of a method
local and checks the existing hover behavior. Cross-thread evaluation is
covered in [the thread routing tests](../test/protocol/threads_test.rb).

## Unsupported requests

An unknown DAP command raised in the socket reader, emitted `terminated`,
and closed the client connection. It now returns a failed response on the
same connection. The regression checks that the debuggee remains stopped at
the original breakpoint until the client explicitly continues it.

### Not supported for now

These are left out on purpose; each can be revisited if a client needs it.

- `setVariable` and `setExpression`: `evaluate` with an assignment does the
  same, such as `x = 1`, `obj.name = 'a'` or `h[:k] = 1`, and answers with
  the new value. Only editing a value in a client's Variables or Watch view
  is missing. `setVariable` would need a way to write each kind of entry
  (local, instance variable, element), and entries that the debugger adds
  for display cannot be written.
- `singleThread` on `continue` and the stepping requests
  (`supportsSingleThreadExecutionRequests`): every thread resumes together.
  Resuming one thread while the others stay stopped easily deadlocks: the
  running thread waits forever for a `Mutex` or a `Queue` that a stopped
  thread holds.
- Data breakpoints (`supportsDataBreakpoints`): the console's `watch @ivar`
  is the nearest feature, but it covers only instance variables and checks
  the value on every line, which is too slow to offer as a data breakpoint.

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
specified by `threadId`. When that thread is not waiting at a stop (it ended,
or it is blocked, for example in `sleep`), they step the current stopped
thread, as v1.11.2 did, since rdbg sends no `thread` events. Forward steps use the existing all-stop stepping
mechanism. Step back acknowledges a successful request before the replay
stop. The regression steps a worker from a breakpoint in the main thread
and checks the reported stop thread.

## Continue and pause

`continue` accepts any ID and resumes all threads, as v1.11.2 did. `pause`
accepts any ID and uses the process-wide interrupt. rdbg sends no `thread`
events, so the client's ID may name a thread that has ended. A continue request made while running receives
`notStopped`. A queued continue is tied to the current debugger
subsession, so it cannot resume a later subsession.

## Disconnect arguments

`disconnect` accepts a request with no `arguments` object. The regression
checks that the adapter acknowledges it and that an attached debuggee
resumes and finishes. Default termination after `launch` is tracked
separately because it changes the debuggee lifecycle.

A malformed argument object or a non-boolean `terminateDebuggee` or
`suspendDebuggee` returns an error before changing breakpoints or execution.
A second regression continues to an existing breakpoint after these errors on
the same connection.

`suspendDebuggee: true` (advertised by `supportSuspendDebuggee`) leaves a
stopped debuggee stopped, and pauses a running one, until a client attaches;
its `configurationDone` reports the stop with a `stopped` event, unless it
attaches with `nonstop`. `terminateDebuggee: true` wins over it. The
breakpoints of the client that disconnected are removed as on any disconnect.

## Coordinate bases

`initialize` defaults line and column coordinates to one-based and accepts
false for either `linesStartAt1` or `columnsStartAt1` independently.
The DAP layer converts breakpoint lines to Ruby line numbers, returns
stack frame coordinates in the client's bases, and uses those bases for
completion input and replacement offsets. The VS Code completion start
offset remains zero-based.

The regressions verify the actual breakpoint location by evaluating a local
at the stop, and compare the returned coordinates and completion edits.
With `supportsVariableType` omitted or false, the adapter omits `type` from
variable and evaluation replies. Clients can still expand objects without
variable paging, and explicit paging uses the same behavior as before.

## Path format negotiation

`initialize` defaults to the native `path` format. Requests for `uri` or
another unsupported format now receive an error before the adapter
announces `initialized`. The transport closes after the failed handshake,
and the debuggee remains available for a new connection using native paths.

## Breakpoints and source requests

The requests and breakpoint options added after Phase 1.

- Function breakpoints take a method name, `Foo#bar` for an instance method
  or `Foo.bar` (also `Foo::bar`) for a singleton method. The class must be a
  constant path and is resolved from the top level with `Object.const_get`,
  because the request names no frame. A method that is not defined yet is
  reported as unverified and becomes active when it is defined, also in a
  file loaded later. Breakpoints on one method, from the console or a client,
  share a stop. A pending breakpoint that becomes active sends a `breakpoint`
  event (`changed`, verified, with the method's source and line) from the
  debuggee thread that defines the method, under the lock that
  `setFunctionBreakpoints` holds, so the event follows the response that gave
  the breakpoint its id.
- Line and function breakpoints take a `hitCondition`: `N` stops at the Nth
  hit, `OP N` with `==`, `!=`, `>`, `>=`, `<` or `<=` compares the hit count,
  and `% N` stops at every Nth hit. A hit is counted when the `condition`
  holds. A hit condition that cannot be parsed is reported as unverified, and
  the breakpoint is not set. Each breakpoint keeps its own count; the count
  starts over when a reloaded file replaces a line breakpoint.
- `loadedSources` lists the files loaded while debugging and the `.rb` files
  in `$LOADED_FEATURES`, which names files required before the debugger
  started. It leaves out the debugger's own files and the names of features
  built into Ruby, such as `thread.rb`. A path is given as the stack trace
  gives it, mapped with `localfs` or `localfsMap`.
- `exceptionInfo` answers for a thread stopped at an exception breakpoint
  (`breakMode` `always`) or in postmortem mode (`unhandled`). `exceptionId`
  is the class name, and `description` the message. `details` carries the
  backtrace and the `cause` chain as nested `innerException`; `typeName` is
  the last segment of the class name, and `fullTypeName` the whole name. A
  thread stopped elsewhere gets an error response.
- A line breakpoint with a non-empty `logMessage` is a logpoint: it does not
  stop, also not a `next` or a `step`, and sends an `output` event in the
  `console` category with the breakpoint's `source` and `line`. Each `{expr}`,
  which may hold balanced braces, is replaced with the value's `to_s`, as
  `"#{expr}"` would (`{x.inspect}` for the inspected form). An expression that
  raises is replaced with `#<Class: message>`, with only the first line of
  the message, and the debuggee goes on.
  A logpoint logs only when its `condition` and `hitCondition` hold. The
  debuggee thread evaluates and sends the message before it goes on, so a
  program that ends right after cannot drop it. A logpoint hit in a signal
  handler logs nothing, because the handler cannot take the lock that sending
  takes. Function breakpoints take no `logMessage` in DAP; a method breakpoint
  set from the debug console with `,break Class#method log: <message>` logs
  with the method's source and the line where it is defined.
- `breakpointLocations` lists the lines from `line` to `endLine` where a line
  breakpoint set on the line stops on that line; one set on another line moves
  to the nearest line after it. The lines are found as a breakpoint finds
  them: in the file's loaded code, or, before the file is loaded, in the file
  compiled from disk (compiling it does not load it). Columns are not given. A
  file that cannot be found or compiled has no locations.
- Malformed exception breakpoint options fail before the adapter clears
  existing catch breakpoints. The regression resumes after the rejected
  request and reaches the previously registered exception breakpoint.

## Phase 1 follow-up decisions

Decisions still open.

- Keep `supportsStepBack` advertised to preserve the existing Step Back UI.
  The recorder walks saved line frames and tracks an index into the log. A
  reverse continue needs a rule for finding eligible stops in the history,
  including conditional breakpoints and exceptions. The request remains an
  explicit error until that rule is implemented.
- Keep returning inspected Ruby exceptions from evaluation until Debug
  Console and Watch rendering have been checked with an error response.
  Clipboard evaluation remains unadvertised and returns an error. Decide the
  clipboard output format and truncation policy before advertising it.
- Keep the observed disconnect default of allowing both launch and attach
  debuggees to finish. Launch configures an already started process. Follow up
  on how process ownership and VS Code Stop should determine the default.
  `suspendDebuggee` keeps the debuggee stopped for the next client (see
  [Disconnect arguments](#disconnect-arguments)).
- DAP line and exception replacement and connection cleanup remove only
  breakpoints owned by that DAP connection. Line breakpoint replacement on
  reload retains its owner. A console line breakpoint and a DAP line
  breakpoint can share an executable location. Each condition is evaluated
  once per hit, and a single stop reports the IDs of the matching DAP
  registrations in `hitBreakpointIds`. Exception registrations are owned
  the same way, so a console `catch` and a DAP exception filter on one class
  coexist and share a stop.
- The schema's `ErrorResponse` requires a body even though its
  description makes structured error details optional. Reconcile the schema
  and client expectations before changing the existing error envelope.
