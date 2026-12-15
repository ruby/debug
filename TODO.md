# TODO

## Basic functionality

* Support Fibers and Ractors
* A stop that another thread reaches while one is being served waits in
  `@deferred_suspends` and is served later even if its thread is gone by
  then. A thread killed meanwhile gets a prompt whose commands nobody reads,
  and a child forked right after a stop ends can inherit a stop of a thread
  it does not have. Both look rare; not reproduced.

## UI

* Multi-line support
* Completion for Ruby's code
* Interactive breakpoint setting
* Interactive record & play debugging
* irb integration

## Debug command

* Watch points
    * Lightweight watchpoints for instance variables with Ruby 3.3 features (TP:ivar_set)
* Alias

## Debug port

* Debug port for monitoring
* Track remaining DAP lifecycle, evaluation, and capability decisions in
  [the Phase 1 conformance notes](dap-conformance.md#phase-1-follow-up-decisions).
* A command that asks for confirmation (`,del` without a breakpoint number,
  for example) hangs a DAP session: `UI_ServerBase#ask` writes the console
  protocol line `ask <pid> ...` to the DAP socket and waits for an answer
  that a DAP client cannot send. When the client then disconnects, `ask`
  returns `nil`, and reporting the resulting `NoMethodError` kills the
  session thread because `UI_DAP#puts` does not accept an Array.
  Same on v1.11.2.
* DAP line breakpoints stay registered when the client disconnects
  abnormally (a malformed frame, for example), because
  `clear_dap_breakpoints` runs only on a normal end or `ECONNRESET`. The
  next client cannot remove them with an empty `setBreakpoints`.

## Tests

* Isolate the console color tests from scenarios that set `ENV['TERM']` to
  `dumb`. The combined console run can leave coloring disabled for
  `ColorTest#test_colored_inspect_color_objects_if_use_colorize`.
* Investigate if it recurs: Ruby 4.0.10 once reported a Bus Error while
  requiring `server_dap.rb` in `DAPOverwrittenClassMethod`. The same test
  passed in the subsequent full schema-enabled protocol run and in isolation.
  The crash happened during the handshake, before the first breakpoint reply.
* Selecting protocol tests with `-n` or `-t`
  (`ruby -Ilib -Itest test/protocol/threads_test.rb -t SomeTest`) prints
  nothing and exits 0, while running the whole file works.
