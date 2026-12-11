# DAP implementation inventory

This inventory covers debug.gem commit 0e5ed5c, with client checks on Ruby
4.0.10. The checked-in
[protocol schema](debugAdapterProtocol.json) enumerates 45 request types,
46 response types, 17 events, and 42 adapter capability fields.
[The conformance report](dap-conformance.md) records earlier changes and
their regressions.

The inventory uses the [DAP reader and session handlers](lib/debug/server_dap.rb),
[server handshake](lib/debug/server.rb), [thread implementation](lib/debug/thread_client.rb),
[DAP extensions](lib/debug/dap_custom), and [protocol tests](test/protocol).
The **Client checks** section records behavior observed through
[misc/dap-client.rb](misc/dap-client.rb). Other observations come from
source or existing regression tests. An existing test listed below may
cover only one operating mode. VS Code impact is an assessment of the
protocol change. This audit did not run the VS Code UI.

Effort for follow-ups is relative. Small means a DAP change with focused
tests. Medium means behavior or client compatibility work across handlers.
Large means debugger state, ownership, or VM work.

## Client-to-adapter requests

### Requests with dedicated handling

| Request | Purpose and implementation | Existing verification | Open work and VS Code impact |
| --- | --- | --- | --- |
| `initialize` | Negotiates capabilities and client settings. The socket reader returns 11 capability fields, honors line and column bases, and recognizes VS Code for completion offsets. | Boot-config and coordinate tests. Client checks inspect the returned fields and URI behavior. | URI paths and client variable types are covered below. Medium. VS Code typically supplies native paths and one-based input. |
| `attach` | Configures the existing debuggee, path mapping, optional nonstop execution, and rdbg extensions. | The test handshake and boot-config test attach. Client checks attach and disconnect. | Lifecycle and reconnect behavior need broader coverage. Medium. VS Code attach is directly affected by lifecycle changes. |
| `launch` | Configures an already-started rdbg debuggee and resumes at configuration completion. The VS Code extension starts the process before the request. | Client check verifies execution and argument-free disconnect. The default protocol test handshake uses attach. | Launch disconnect keeps the debuggee alive by default. Medium. Coordinate any lifecycle change with VS Code Stop. |
| `configurationDone` | Completes setup, resumes a nonstop session, or emits a pause for a session that is stopped. | Boot-config, reconnect, and client checks cover common setup. | Initial stopped notification hardcodes thread ID 1. Add worker-stop and reconnect coverage. Small to medium, with focus implications for VS Code. |
| `setBreakpoints` | Replaces line breakpoints for a mapped path. Uses conditions and negotiated line base. The result currently describes verification only. | Breakpoint, delete, and coordinate tests. The client obtained `verified: true` for a nonexistent file. | Report pending status and the resolved line accurately, and investigate source-reference-only breakpoints and optional/legacy arguments. Medium to large. VS Code breakpoint icons and relocation depend on the result. |
| `setFunctionBreakpoints` | Sets breakpoints by function name in DAP. The current handler only acknowledges it. | Boot setup sends an empty list. A client check sends a nonempty list and calls the method without stopping. | Withdraw the capability and fix the acknowledgement first (small), then design registration and IDs (large). VS Code currently sends the setup request when the capability is advertised. |
| `setExceptionBreakpoints` | Sets catch filters, conditional filter options, and a documented subset of exception options. Supports a single non-negated class-name segment and `always`. | Catch tests exercise filters, replacement, and a real exception-class stop. Client checks verify rejections without flattening paths or treating `unhandled` as `always`. | Review overlap with CUI catch breakpoints and cases involving shared exception class names. Medium. Keep existing VS Code filters and conditions working. |
| `continue` | Resumes all threads and replies with `allThreadsContinued`. Checks the thread ID and stopped subsession. | Raw and high-level control tests, including an invalid ID and a worker ID. Client check observes all-thread resume. | Single-thread mode is unadvertised. Keep all-stop semantics for VS Code. |
| `next` | Steps over on the requested thread and normally resumes other threads. | Raw next tests and a worker-ID regression. | Ignored granularity and single-thread options do not need support unless advertised. Separately track paused-thread availability while it is inside native code. |
| `stepIn` | Steps into on the requested thread using rdbg stepping. | Raw step tests and invalid-thread regression. | Step into a particular call needs target discovery. Large if added. VS Code basic stepping uses the current path. |
| `stepOut` | Finishes the selected thread's current frame. | Raw finish tests and invalid-thread regression. | Same stepping option limits as `next`. |
| `stepBack` | Moves the requested thread's recorder backward and acknowledges before the replay stop. | Raw and high-level step-back tests. | Recorder-dependent support. Review jointly with `reverseContinue` because one capability advertises both. Medium or large. Existing VS Code Step Back must remain available. |
| `reverseContinue` | Runs backwards until a stop in DAP. The handler returns `cancelled` with an explanation. | Client check confirms rejection while `supportsStepBack` is advertised. | Capability mismatch. Large for actual reverse continuation. Removing the flag would also remove VS Code Step Back. |
| `pause` | Validates a managed thread ID and interrupts the process. The signal handler identifies the thread at the actual stop. | Reconnect and invalid/valid worker-ID tests confirm the process-wide pause. | Thread-directed interruption would require more debugger/VM design. Large. VS Code all-stop pause remains usable. |
| `threads` | Lists live managed debuggee threads, with IDs and display names. | Thread listing and multi-thread routing tests. | Thread events and native-blocked threads need separate review. Medium. VS Code can currently repoll this request. |
| `stackTrace` | Fetches a thread's visible frame page, total, IDs, source, and negotiated coordinates. | Raw stack tests, skip/paging, coordinates, and worker inspection. Client check observes a native path despite URI negotiation. | Check delayed-loading capability and native-blocked threads. Medium. Advertising delayed loading changes how VS Code asks for frames. |
| `scopes` | Resolves local and global scopes for a frame ID. | Variables and worker inspection tests. Client check fetches both scopes. | Frame reference lifetime and stale frame IDs remain open. Medium. Affects Variables refresh across stops. |
| `variables` | Expands a reference or scope, with named/indexed counts and paging. | Array and named paging, count, invalid-ID, and worker tests. Client check expands without paging support and reads a previous-stop reference. | Invalidate handles at resume, and decide how to negotiate optional type information. Medium to large. Watch and Variables caching depend on it. |
| `evaluate` | Evaluates in a frame or top-level binding. Uses restricted hover lookup and supports rdbg debug-console commands. | Eval/hover raw and high-level tests and worker evaluation. Client check observes a raised Ruby exception in a success response. | Decide how evaluation errors should be rendered and returned. Clipboard and generic unknown contexts also need a decision. Medium. Debug Console and Watch error rendering are compatibility-sensitive. |
| `source` | Returns text for a positive source reference registered by stack traces. | Client check confirms rejection of an unknown reference. Positive-reference retrieval was inspected in source. | Add a positive virtual-source test and check reference lifetime. Small to medium. Virtual source tabs depend on it. |
| `completions` | Uses the selected binding and UTF-16 coordinates, with VS Code-specific start-offset handling. | Raw eval, completion edits, zero-based coordinates, and worker completion tests. Client check confirms no-frame rejection. | Add global completion without `frameId`. Small to medium. Keep the VS Code insertion convention covered. |
| `terminate` | Exits the Ruby debuggee from the request handler. | Terminate test and normal protocol teardown. | Check graceful termination semantics and `exited`/`terminated` ordering before changing it. Medium. VS Code Stop uses this capability. |
| `disconnect` | Acknowledges and releases the session, optionally terminating the debuggee. Accepts omitted arguments and rejects malformed termination flags. | Explicit true/false, reconnect, malformed arguments, and attach lifecycle tests. Client checks observed normal completion under both attach and launch. | Follow the launch/attach ownership default and review breakpoint cleanup vs CUI ownership. Medium to large. VS Code Stop and detach behavior may change. |

### Requests with no dedicated handler

Every row below hit the generic `Unsupported request` response in the client
check. For this classification, the probe sent an empty argument object to
each command. This checked the fallback and connection survival. There are
no command-specific positive regression tests. Capabilities for these
features are absent, so a capability-respecting VS Code client should leave
the corresponding UI or operation unavailable.

| Request | Protocol purpose and disposition |
| --- | --- |
| `breakpointLocations` | Lists possible breakpoint positions. Candidate feature using Ruby traceable lines. Medium. |
| `cancel` | Cancels work or a progress operation on a best-effort basis. Defer until there is a cancellable operation. Medium. |
| `dataBreakpointInfo` | Discovers a data-breakpoint ID and available access types. Defer to data breakpoint design. Large. |
| `disassemble` | Reads decoded instructions. Out of the current scope. Large. |
| `exceptionInfo` | Describes the exception that caused a stop. Candidate feature using the actual stopped exception. Medium. |
| `goto` | Moves execution to a previously returned target. Out of the current scope. Large. |
| `gotoTargets` | Lists reachable goto targets. Out of the current scope. Large. |
| `loadedSources` | Lists currently loaded sources. Candidate feature using existing source/ISeq tracking. Medium. |
| `locations` | Resolves a location reference to a source position. Defer until responses provide location references. Medium. |
| `modules` | Lists loaded modules. Out of the current scope. Large. |
| `readMemory` | Reads memory by reference. Out of the current scope. Large. |
| `restart` | Restarts the debugging session. Defer until debuggee ownership and launch/attach behavior are defined. Large. |
| `restartFrame` | Restarts a stack frame. Out of the current scope. Large. |
| `setDataBreakpoints` | Replaces the configured data breakpoints. Defer to data breakpoint design. Large. |
| `setExpression` | Assigns an expression in a frame and returns the assigned value. Candidate feature. Medium. |
| `setInstructionBreakpoints` | Replaces instruction breakpoints. Out of the current scope. Large. |
| `setVariable` | Updates a child variable identified by container and name. Defer to variable identity and mutation design. Large. |
| `stepInTargets` | Lists call targets for Step Into. Defer until there are identifiable call sites. Large. |
| `terminateThreads` | Terminates selected threads. Out of the current scope. Large. |
| `writeMemory` | Writes memory by reference. Out of the current scope. Large. |

### Adapter-to-client requests

| Request | Purpose and implementation |
| --- | --- |
| `runInTerminal` | Requests a terminal and a child process from the client. rdbg does not send it. VS Code starts the process through its extension. |
| `startDebugging` | Requests a child debugging session from the client. rdbg does not send it. There is no request-specific coverage for either reverse request. |

The optional `rdbgTraceInspector` extension is outside the standard schema.
It provides trace and recording commands through its extension handler; see
[test/protocol/rdbgTraceInspctor_test.rb](test/protocol/rdbgTraceInspctor_test.rb).

## Responses

Each of the 45 requests has a correspondingly named schema definition ending
in `Response`. Its implementation and test coverage are identified by the
request row above. For the 20 unhandled client requests and rejected
`reverseContinue`, the adapter sends failed responses only. The two
adapter-to-client requests are unsent and have no reverse-response path in
the current adapter. `ErrorResponse` accounts for the 46th definition.

| Area | Inventory and conformance gaps |
| --- | --- |
| Envelope | `send_response` supplies `type`, `seq`, `request_seq`, `command`, and `success`. The client uses `request_seq` to correlate responses. The emitter increments `seq` before taking the write lock. Concurrent delivery order needs a separate test. |
| Success acknowledgements | `AttachResponse`, `LaunchResponse`, `ConfigurationDoneResponse`, `DisconnectResponse`, `TerminateResponse`, `NextResponse`, `StepInResponse`, `StepOutResponse`, `StepBackResponse`, and `PauseResponse` can have no body. `ContinueResponse` includes `allThreadsContinued`. |
| Successful payloads | `InitializeResponse`, `SetBreakpointsResponse`, `SetExceptionBreakpointsResponse`, `ThreadsResponse`, `StackTraceResponse`, `ScopesResponse`, `VariablesResponse`, `EvaluateResponse`, `CompletionsResponse`, and `SourceResponse` carry their command-specific payloads. `SetFunctionBreakpointsResponse` is a confirmed exception and fails schema validation because it lacks the required body. |
| Failed responses | Most failures carry a short message and omit the body. The base `Response` describes an optional error body. The more specific `ErrorResponse` schema requires the body, so strict validation against that definition disagrees with the base description for the observed responses. Decide which contract to enforce before requiring that fragment in CI. |
| Test boundaries | The high-level helper validates the successful command fragment `allOf/1` when `json-schema` is installed. The raw tests compare expected fields, and failure tests often use the raw helper. These paths leave the full envelope, generic errors, event schemas, and unsolicited or out-of-order messages without systematic checks. |

## Events

| Event | Purpose and current behavior | Verification or follow-up |
| --- | --- | --- |
| `initialized` | Adapter is ready for configuration. Emitted after the initialize response. | Boot-config test and schema-validated client check. |
| `stopped` | Notifies a breakpoint, exception, step, or pause and includes a thread ID and all-stop flag. No `hitBreakpointIds`. | Raw and high-level tests and schema-validated client check. IDs depend on breakpoint ownership. Review the hardcoded initial pause ID. |
| `continued` | Notifies a resume outside an explicit resume request. No emitter. | Ordinary `continue` need not also emit an event. Check CUI or preset-command resumes if a DAP client is attached. |
| `exited` | Reports debuggee exit code. No emitter. | Pair with lifecycle work. VS Code may otherwise learn only that the session ended. |
| `terminated` | Ends the session. Attempted when the reader unwinds and the socket is still open. | Reconnect/terminate tests cover process behavior. Test delivery and order on normal exit and transport loss. |
| `thread` | Reports a thread starting or exiting. No DAP emitter, although the debugger tracks threads. | Client scenario created and joined a Ruby thread. The socket emitted no thread event during the sampled operations. |
| `output` | Delivers debugger console text. Debuggee stdout/stderr are handled separately by the launch environment. | Raw tests and schema-validated client check. Separate stdout was observed in the same run. |
| `breakpoint` | Reports a changed, removed, or new breakpoint. No DAP emitter. | Needed for a pending or relocated breakpoint to update in VS Code. Depends on stable IDs. |
| `module` | Reports module list changes. No emitter. | Defer with the modules feature. |
| `loadedSource` | Reports an added or changed loaded path. The adapter emits `new` or `changed` from its load hook. | Client observed a schema-valid event after `require_relative`. Dynamic source and removal coverage are open. |
| `process` | Reports debuggee start or attachment and optional process metadata. No emitter. | Evaluate in lifecycle design if a client needs the metadata. |
| `capabilities` | Updates adapter capabilities during a session. No emitter. | Current capabilities are sent once at initialization. Relevant if capabilities become session-state-dependent. |
| `progressStart`, `progressUpdate`, `progressEnd` | Report long operation progress. No emitter for any of the three. | Defer until an operation uses progress. |
| `invalidated` | Asks the client to discard cached data. No emitter. | Consider with frame/reference lifetime and mutation. |
| `memory` | Notifies memory changes. No emitter. | Defer with memory operations. |

## Adapter capabilities

### Advertised by the current adapter

| Field | Meaning and observed match |
| --- | --- |
| `supportsConfigurationDoneRequest` | `configurationDone` is handled and tested. |
| `supportsFunctionBreakpoints` | Mismatch. The stub returns success without setting breakpoints or returning the required body. |
| `supportsConditionalBreakpoints` | Line-breakpoint conditions are applied. The function breakpoint handler is a stub. |
| `supportTerminateDebuggee` | `disconnect` honors explicit true/false, verified by tests. The launch default remains a lifecycle issue. |
| `supportsTerminateRequest` | `terminate` exits the target. Review shutdown semantics with lifecycle work. |
| `exceptionBreakpointFilters` | Advertises `any` and `RuntimeError` with conditional support. The handler recognizes both. |
| `supportsExceptionFilterOptions` | Conditional named filters are implemented and tested. |
| `supportsExceptionOptions` | The adapter documents its subset and rejects unsupported paths or modes. It does not approximate unhandled breaks as always. |
| `supportsStepBack` | Partial match. `stepBack` works with a recorder, while `reverseContinue` fails. |
| `supportsEvaluateForHovers` | A restricted hover evaluation path is implemented and exercised by the hover tests. |
| `supportsCompletionsRequest` | The completion handler supports frame-scoped input. The schema also allows global requests, which the client check confirmed fail. |

### Omitted by the current adapter

| Field | Meaning and disposition |
| --- | --- |
| `supportsDelayedStackTraceLoading` | Advertises partial stack requests. Pagination is implemented. Verify client behavior and blocked threads before advertising. |
| `supportsLoadedSourcesRequest` | Advertises the source listing request. `loadedSource` events are already emitted independently. Medium. |
| `supportsExceptionInfoRequest` | Advertises details about the stopped exception. Candidate feature. Medium. |
| `supportsBreakpointLocationsRequest` | Advertises valid breakpoint positions. Candidate feature. Medium. |
| `supportsHitConditionalBreakpoints`, `supportsLogPoints` | Advertise hit thresholds and log-only breakpoints. Existing Ruby breakpoint machinery is a starting point. Medium, with breakpoint semantics to define. |
| `supportsClipboardContext` | Advertises clipboard-specific evaluation. Currently the context is unavailable. Small to medium. |
| `supportsSetExpression` | Advertises assignment in a frame. Candidate feature. Medium. |
| `supportsSetVariable` | Advertises assignment to a named child. Depends on variable identity and lifetime. Large. |
| `supportSuspendDebuggee` | Allows a disconnect to leave the debuggee suspended. Defer to lifecycle design. Medium to large. |
| `supportsDataBreakpoints`, `supportsDataBreakpointBytes` | Advertise data breakpoints and byte-range addressing. Defer to watchpoint design. Large. |
| `breakpointModes` | Advertises selectable modes attached to breakpoint kinds. Defer to breakpoint design. |
| `completionTriggerCharacters` | Overrides default client trigger characters. No custom triggers are advertised. |
| `supportsValueFormattingOptions` | Advertises per-request formatting such as hexadecimal output. Format arguments are not processed. Medium if added. |
| `supportsSingleThreadExecutionRequests` | Advertises resume/step of one thread while others remain paused. Current model is all-stop. Large. |
| `supportsSteppingGranularity`, `supportsStepInTargetsRequest` | Advertise a choice of stepping units and call targets. Current steps use Ruby's available trace events. Defer. |
| `supportsRestartRequest`, `supportsRestartFrame` | Advertise session restart and frame restart. Both require more execution lifecycle or VM support. Large. |
| `supportsGotoTargetsRequest`, `supportsTerminateThreadsRequest` | Advertise goto targets or terminating selected threads. Out of the current scope. |
| `supportsModulesRequest`, `additionalModuleColumns` | Advertise module listing and UI columns. Out of the current scope. |
| `supportedChecksumAlgorithms` | Lists supported source checksum algorithms. No source checksum negotiation. |
| `supportsReadMemoryRequest`, `supportsWriteMemoryRequest`, `supportsDisassembleRequest`, `supportsInstructionBreakpoints` | Advertise memory, instruction inspection, or instruction breakpoints. Out of the current scope. |
| `supportsCancelRequest` | Advertises request/progress cancellation. Defer with progress or long operations. |
| `supportsANSIStyling` | Advertises ANSI styling in DAP payloads. The adapter sets no-color on connect. |

No omitted capability requires implementation merely because it exists in
the schema. Advertising it can enable VS Code UI and new request sequences,
so verify behavior first.

## Client initialization options

| Fields | Handling |
| --- | --- |
| `adapterID` | Required by the schema. The handshake does not enforce an adapter ID. |
| `clientID`, `clientName`, `locale` | `clientID` selects the VS Code completion offset workaround. The name and locale are unused. |
| `linesStartAt1`, `columnsStartAt1` | Honor both independently for breakpoint, stack, and completion coordinates in the reviewed checkout. Defaults are one-based. |
| `pathFormat` | Ignored. Sending `uri` succeeds, and stack frames still return a native file path. Reject unsupported formats or convert paths consistently before advertising support. |
| `supportsVariableType`, `supportsVariablePaging` | Client check with both false retrieved all children without a filter and still received type fields. Paging remains available if requested. Check whether type information should be omitted and preserve paging-free expansion. |
| `supportsRunInTerminalRequest`, `supportsStartDebuggingRequest`, `supportsArgsCanBeInterpretedByShell` | Unused because neither reverse request is emitted. |
| `supportsProgressReporting`, `supportsInvalidatedEvent`, `supportsMemoryEvent` | Unused because the corresponding events are not emitted. |
| `supportsMemoryReferences`, `supportsANSIStyling` | No memory references or negotiated ANSI styling are emitted. |

## Client checks

Ran the Ruby standard-library JSON Lines client against local UNIX sockets
opened with the checkout's `ruby exe/rdbg --open`. Input included `initialize`
→ `attach` or `launch` → `configurationDone` and waited for `stopped`.
The fixture required a helper, called a known Ruby method that created and
joined a thread, and reached a line breakpoint with a local Array.
Structured replies were correlated by `request_seq`, and the debuggees
were allowed to finish after `disconnect`.

The high-priority findings were:

| Probe | Actual |
| --- | --- |
| Register a breakpoint on the known method before configuration completes | `success: true` with no body. Execution passes through the method and stops at the later line breakpoint. |
| Request a line breakpoint in a nonexistent file | A pending breakpoint is reported as `verified: true`. |
| Send the 20 unhandled client requests in sequence | All returned `success: false` with `Unsupported request`. A subsequent `stackTrace` and `variables` succeeded. |
| Call `reverseContinue` | Returns `success: false` and `cancelled` despite the step-back capability declaration. |
| Initialize with URI paths, and variable type/paging flags false | Initialization succeeds. Stack frame source is still a native path. Array expansion returns indexed and named children and still includes `type`. |
| Request completions without a frame and source with an unknown reference | Both return errors. The completion request has a documented global-scope default. |
| Send exception options for unhandled, multiple segments, missing path, and negation | Returns four `verified: false` entries with explanations. |
| Evaluate a Ruby expression that raises | Returns `success: true` with an inspected `RuntimeError`. |
| Reuse an Array reference after continuing to a second breakpoint | The old handle still expands successfully. DAP defines such references for the current suspended state. |
| Omit `terminateDebuggee` after `attach` or `launch` | Each debuggee prints its final output and exits normally. This matches the attach default. The launch request defines a termination default. |

Validated full definitions from the checked-in schema using
`json-schema` 6.2.1. The samples covered 17 distinct response/event
definitions, including `initialized`, `output`, `stopped`, and
`loadedSource`. Two definitions reported errors: the body-less
`SetFunctionBreakpointsResponse` and the body-less `ErrorResponse`.
The other sampled definitions validated. These results cover the variants
sent in the probe.

## Proposed follow-ups

1. Correct the function-breakpoint declaration and response. Verify the VS Code
   configuration sequence with the flag absent, then handle implementation of
   function breakpoints separately.
2. Decide how to handle URI paths, global completion, and the error response
   schema discrepancy. Add full-envelope and event assertions where their
   contracts are unambiguous.
3. Design lifetime and ownership for frame/variable IDs and breakpoints
   together with the requested lifecycle changes. Use actual stop/resume and
   launch/attach scenarios before changing defaults.
4. Keep the existing step-back behavior while deciding what the advertised
   capability should mean for reverse continuation.
