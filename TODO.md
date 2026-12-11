# TODO

## Basic functionality

* Support Fibers and Ractors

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

## Tests

* Fixed the DAP step-back test race seen in PR #1204 on macOS with Ruby
  2.7.8. The test waits for the line breakpoint after the temporary recorder
  stop and checks each step-back response and stop event.

* Isolate the console color tests from scenarios that set `ENV['TERM']` to
  `dumb`. The combined console run can leave coloring disabled for
  `ColorTest#test_colored_inspect_color_objects_if_use_colorize`.
* Investigate if it recurs: Ruby 4.0.10 once reported a Bus Error while
  requiring `server_dap.rb` in `DAPOverwrittenClassMethod`. The same test
  passed in the subsequent full schema-enabled protocol run and in isolation.
  The crash happened during the handshake, before the first breakpoint reply.
