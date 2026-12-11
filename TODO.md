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

## Tests

* Fixed the DAP step-back test race seen in PR #1204 on macOS with Ruby
  2.7.8. The test waits for the line breakpoint after the temporary recorder
  stop and checks each step-back response and stop event.

* Isolate the console color tests from scenarios that set `ENV['TERM']` to
  `dumb`. The combined console run can leave coloring disabled for
  `ColorTest#test_colored_inspect_color_objects_if_use_colorize`.
