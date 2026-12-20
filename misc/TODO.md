# TODO

## Basic functionality

* Support Fibers and Ractors
* A command that waits for a thread whose stop is deferred (see
  `Session#pop_event`) waits 3 seconds before the stop is served, and on
  Ruby before 3.2 (no `Queue#pop(timeout:)`) for ever.
* The IRB console evaluates in the session thread, which takes no event
  meanwhile: a thread that the thread stopper caught just before the
  evaluation began stays paused until it ends, and an evaluation that waits
  for that thread hangs. Not reproduced.
* At a stop by SIGURG, `info` shows `%self = #<ThreadError: can't be called
  from trap context> rescued during inspection` for each variable. The stop
  runs in the trap handler; what takes a lock there is not checked yet.
* A pending method breakpoint on a class made with `Child = Class.new(Base)`
  never resolves when the method is inherited: no `method_added` and no
  class body end happen for `Child`. `Module#const_added` (Ruby 3.2+) would
  fire, but also for `class W < Base` before its body, so the breakpoint would
  bind to `Base#run` before W defines its own `run`; that needs re-binding on
  `method_added`. Not a regression (v1.11.2 is the same).
* A pending method breakpoint whose class ends in a signal handler is
  resolved by the session thread after the handler, so a call from the same
  handler right after the class body is not caught.
* On Ruby 2.7 a line breakpoint hit inside an evaluation (DAP `evaluate` or
  console `p`) does not stop: there is no `TracePoint.allow_reentry`.
* `b N` on a line that ends one multi-line block and starts another
  (`}.select { ... }`) also stops at the first block's return, once per
  iteration: every iseq on the line is hooked.
* Stepping over a line with a conditional breakpoint whose condition is
  false evaluates the condition at each pass: `n` over a loop of 200k
  iterations takes about 4.5 s (1.9 s on v1.11.2, where the step was lost).
* A one-shot line breakpoint hit by a debugger thread is marked deleted
  without releasing its hook. No realistic trigger found.
* A stale `debug.so` (built from an older checkout) is not detected, though
  `session.rb` needs the newer `ISeq#same_iseq?`. Only a development
  checkout can have one.
* Two threads that stop during one evaluation are not both served in
  order. v1.11.2 is the same.
* After a nested stop on the same thread ends, the frames shown at the
  outer stop can be the nested stop's. v1.11.2 is the same.
* A conditional breakpoint on a one-line block's line is also checked on
  the line itself, outside the block, where the block's variables do not
  exist, so the condition prints `[EVAL ERROR]` there.
* `try_pending_method_breakpoints` may deadlock with a constant being
  autoloaded by another thread. Found by reading; not reproduced.
* At a stop in a signal handler (Ctrl-C, `rdbg -A`), the first `p` prints
  `ThreadError ... rescued during inspection`: `pp` loads `io/console`
  on first use, and a file cannot be loaded in a trap handler. v1.11.2 is
  the same.
* An asynchronous exception that comes during an evaluation at a stop
  (`Timeout.timeout` ending while stopped in its block) ends the evaluation
  as its error and is lost: the block returns normally (v1.11.2 raised it in
  the program). It also seems to end the stop without `c`; to check.
  Raising it again when the session leaves would raise it at an unrelated
  place and time, so it is left as is: the timeout comes only because the
  debugger held the thread.
* Evaluating a string with a file name and line (`eval(src, binding,
  "t.rb", 3)`) is taken as a reload of that file, so the breakpoints there
  are lost. Telling the two apart (not re-binding to an eval's iseq) would
  fix it. Found in a review of v1.11.2..v1.13.1, reproduced.
* A method breakpoint does not stop after the method is defined again. It
  needs to watch the redefinition and bind again. Found in a review of
  v1.11.2..v1.13.1, reproduced.
* With `fork_mode both`, a fork in an evaluation at a stop leaves the child
  unable to leave the stop: the lock counts after fork do not follow the
  stopped state. Found in a review of v1.11.2..v1.13.1, reproduced.
* `add_line_breakpoint` can wait for ever: when `event!` fails, it should
  return at once. Found by reading in a review of v1.11.2..v1.13.1.

## UI

* Multi-line support for the Ruby expressions in the other commands
  (`b ... if:`, `trace object`, `info ivars`); a Ruby input and `p`, `pp`,
  `eval`, `display` and `outline` go on to the next lines already
* Completion for Ruby's code
* Interactive breakpoint setting
* Interactive record & play debugging
* irb integration
    * The irb console prepends `IrbPatch` to `IRB::Context` (since 9d1b479),
      so an IRB the program starts later gets it too; its `evaluate` now
      skips the thread control off the session thread. Extending only the
      console's own context (`irb.context.extend(IrbPatch)`) would leave the
      program's IRBs alone, if irb never makes that context again.
* With stdin and stdout not a tty (a pipe and a file), the console still
  writes Reline's prompt escape codes (`ESC[?25l`, `ESC[1G`, colored
  input echo). `--batch` avoids them, as it reads no input.
* `RUBY_DEBUG_NO_COLOR` (and a non-tty console dropping colors) is global, so
  it also affects a remote client's output in the same process.
* An expression is evaluated in the encoding it was typed in (UTF-8 from a
  UTF-8 terminal, and always from a remote client), not in the frame's source
  encoding, so a local variable of a Shift_JIS source cannot be read:
  `p 変数` gives NameError, `p eval("変数".encode("Shift_JIS"))` gives its
  value. A completion candidate of such a name, sent back, fails the same
  way. Transcoding the expression to the frame's `__ENCODING__` (when it can)
  would fix it. The local console also writes such names as Shift_JIS bytes
  to a UTF-8 terminal (`info locals`). v1.13.1 is the same.
* A history line that ends with `\` (`p ?\\`, `b C:\dir\`) is joined
  with the next line when the history is read: since 1.13.0 a multi-line
  entry is saved as lines ending with `\`, as irb does. Also with a history
  file v1.11.2 wrote; the file itself is not changed. Found by reading in a
  review of v1.11.2..v1.13.1.
* A breakpoint pending on a file or a method that a completion loads (by an
  autoload of the constant being completed) stays pending: the stopped
  thread completes as the debugger's own evaluation, where nothing waits
  for the session (no load event), and at a usual stop no TracePoint runs
  (no method added) for a method breakpoint of the console; a DAP function
  breakpoint still resolves. The line breakpoint case was the same before;
  the console's method breakpoint resolved there, as the session thread
  completed. `b Lazy#foo` loads Lazy itself, so it is mostly a method of
  another class in that file.

## Debug command

* Watch points
    * Lightweight watchpoints for instance variables with Ruby 3.3 features (TP:ivar_set)
* Alias
* The breakpoint command splits on `if:`, `do:`, `pre:` and `log:` even
  inside a string of its expression (`log: {format("%s", "if: x")}`).
  Parsing the expression properly would fix it.
* For the same reason, a keyword argument named `log:` followed by a space
  in a condition is read as the `log:` option: `b 3 if: ready? 1, log: true`
  gets the condition `ready? 1,` (a SyntaxError at each hit), and with
  `do:` or `pre:` the command is refused ("log: can not be used with do:
  or pre:"). `log:true` without a space works. Kept as is for 1.12.0.
* `-e` splits its commands on `;;`, so a breakpoint command with
  `do: a ;; b` cannot be given with `-e`. `--break` takes it as is.
* A `c` in `-x` or an rc file does not run the program: these commands
  run at startup, before the program starts, and `c` only ends that
  stop. The commands after it run at the next stop (the first line,
  unless `-n`, `--break` or `--catch` is given).
* A breakpoint whose place is never found (a line past the end of a file
  not loaded yet, a method never defined) shows only as `(pending)` in
  `info breakpoints`. (A file that does not exist is not pending: `--break`
  and `b` drop it with "No such file or directory".) Listing them when the
  program ends was tried and dropped before 1.12.0: with many breakpoints
  the list is noise, and a parent process cannot know whether a forked
  child found the place.
* `--stop-at-load` is ignored with `--break` and `--catch`.
* A malformed `--break` (no line, an unknown keyword) gives a message that
  does not say which option is wrong.
* `rdbg -c -- bundle exec rake test` fails with `NoMethodError` for
  `DEBUGGER__.start` in `start.rb` when the Gemfile gives debug with
  `path:`: Bundler evaluates the gemspec, which requires
  `lib/debug/version`, so `DEBUGGER__` is defined although `session.rb`
  skipped loading under `bundle exec`. Not with the released gem.
* `RUBY_DEBUG_COMMANDS='p 1;; p 2'` with `-e 'p 3'` runs `p 2p 3`: the two
  are joined without a separator (`config.rb`). v1.11.2 is the same.
* A breakpoint on a line with a one-line block stops on the line and again
  each time the block runs, so `next` from `big = Array.new(10_000) { |i| i }`
  stops 10,000 times on that line. `TracePoint#enable(target:, target_line:)`
  also hooks the iseqs nested in its target on the line
  (`iseq_add_local_tracepoint_i` in Ruby's `iseq.c`). v1.11.2 is the same,
  except on a method's first line, which it hooks as `:call`. #1245 (closed)
  hooked the outermost iseq only and went on at once when the hook fired in a
  frame labeled `block in ...`, about 1.3 us a pass; a logpoint there then no
  longer prints each pass. A way for the TracePoint to leave the nested
  iseqs out would avoid that check.

## Debug port

* Debug port for monitoring
* Track remaining DAP lifecycle, evaluation, and capability decisions in
  [the Phase 1 conformance notes](dap-conformance.md#phase-1-follow-up-decisions).
* The first DAP client sometimes (about 3 in 30 runs) receives a console
  protocol line before the greeting reply: the session thread writes to the
  socket while the greeting is checked, without a lock. v1.11.2 is the
  same.
* A `disconnect` request sent while an evaluation runs is lost. v1.11.2 is
  the same.
* During a nested stop (a stop served while an evaluation runs), a
  `stackTrace` request for another thread gets `success: false` with
  `"Failed"`. v1.11.2 is the same.
* Every DAP session (also one whose greeting is rejected, `pathFormat:
  "uri"`) leaves the DAP methods installed on the server (`extend(UI_DAP)`
  in `server.rb` is permanent), so the next `rdbg -A` gets DAP framing.
  v1.11.2 is the same.
* A `p` result can come after the next prompt, with several threads. An
  evaluation runs with the other threads restarted; a stop of another
  thread meanwhile is served at once, as a stop in the evaluation
  (`serve_now?`), and the result is kept until that stop ends
  (`reply_now?`): it is shown after the next command typed there. Seen
  9 times in 2 runs of a client sending random `p`, `thread N`, `n`, `c`
  and Ctrl-C to 3 threads stopping at `binding.b`, none in 4 runs with
  1 thread; v1.11.1 too. A fix: keep such a stop until the evaluation
  ends, unless the evaluation waits long (as `pop_event` does), and say
  which command a late result is of.
* `rdbg -O --nonstop` on a UNIX socket, a program that forks before a
  client connects: the child opens its own server on the same socket
  path, the client connects to the child, and the parent waits at its
  `binding.b` for a connection for ever (3 of 3 runs, also v1.11.1).
  Forking after the client connects works (5 of 5 runs).
* A forked child's exit sends `terminated` on the DAP connection it shares
  with the parent, while the parent runs on. v1.11.2 is the same.
* Malformed `stackTrace` arguments (`startFrame: "a"`) drop the
  connection. The `setExceptionBreakpoints` result messages are
  `bp.inspect` or `"nil"`.
* An exception whose `message` is missing or raises, under the DAP `any`
  filter, with a class whose `name`, `inspect` and `to_s` all raise, ends
  the program with "exception reentered". v1.11.2 is the same.
* DAP `evaluate` results (`@evaluation_variables`) are kept for the life of
  the process and across reconnects: a new client can expand an old
  client's reference, and the objects are never freed.
* `loadedSources` gives only debuggee paths, which a client on another host
  cannot open; the `loadedSource` event sends the remote path while the
  response maps it with `localfsMap`.
* Pending line breakpoints that move to the same line on load (a blank
  line 2 and line 3): the second gets `changed` with `verified: false` and
  no message.
* `method_added` sends a DAP event from a debuggee thread while holding the
  line-breakpoint lock; a client that stops reading blocks `setBreakpoints`.
* With `-O` and no client, logpoint output piles up in `@unsent_messages`.
* `next` on a worker thread that spends its time in `sleep` was seen to
  give no `stopped` event (7 of 8 runs); cause not found.
* A DAP client that drops its socket without `disconnect` loses its
  breakpoints, so the debuggee runs on instead of waiting at the next hit
  as v1.11.2 did (commit "Remove a DAP client's breakpoints however it
  disconnects"). Kept on purpose; reconsider if users complain.
* A command string queued while the program runs (`continue` with
  nonstop, `,c`) runs by itself at the next stop. Dropping such commands at
  a stop, and sending `continued` for `,c` too, would fix it. Found in a
  review of v1.11.2..v1.13.1, reproduced.
* An `evaluate` that ends its thread gets no response, and no `continued`
  comes (v1.11 is worse). Found in a review of v1.11.2..v1.13.1,
  reproduced.
* `,q!` in the Debug Console writes a raw console protocol `quit` on the
  DAP socket. `UI_DAP` should define `quit` (end or refuse). Found in a
  review of v1.11.2..v1.13.1, reproduced.
* An `rdbgTraceInspector` request while the program runs is answered only
  at the next stop; `notStopped` could be returned at once. Found in a
  review of v1.11.2..v1.13.1, reproduced.
* Three narrow races around connecting and disconnecting a DAP client: a
  send before `dap_setup` (see the greeting item above), an
  `@after_disconnect` left over, and `configurationDone` with no selected
  thread. Found by reading in a review of v1.11.2..v1.13.1.
* A pause stops the program's thread in the signal handler, so that a
  thread in `sleep` or IO stops too. What the session also needs is marked
  with `ThreadClient.defer_trap` (#1255), and a pause in it stops at its
  end; two things are left:
  * At a stop in the handler, an expression that takes a Mutex fails with
    `can't be called from trap context` (reproduced in the local console
    with SIGINT). It needs the VM to let the debugger run out of the trap
    context; a deferred stop is out of it already. A completion there, which
    runs on the stopped thread too, gives no candidates for a constant not
    autoloaded yet (before #1253 the session thread completed for DAP, and
    gave them); it answers at once, and the program autoloads the constant
    later as usual.
  * A pause while the program's own code writes to `$stdout` in the local
    console keeps its write lock, which the console's prompt needs. Not
    reproduced; the debugger cannot mark the program's code.
* A DAP pause just before the client disconnects can be lost while a
  logpoint logs: the next client finds the program running (16 of 16 runs
  with an injected close in a review of #1255, not rerun; also before it).
  The debug log shows the
  session taking `continue` from the closed client's queue
  (`readline: nil`). Without a logpoint the program stays stopped.

## Tests

* Isolate the console color tests from scenarios that set `ENV['TERM']` to
  `dumb`. The combined console run can leave coloring disabled for
  `ColorTest#test_colored_inspect_color_objects_if_use_colorize`.
* Investigate if it recurs: Ruby 4.0.10 once reported a Bus Error while
  requiring `server_dap.rb` in `DAPOverwrittenClassMethod`. The same test
  passed in the subsequent full schema-enabled protocol run and in isolation.
  The crash happened during the handshake, before the first breakpoint reply.
* Investigate if it recurs: `Fork_Kernel_fork_0#test_child_case` failed once
  on Ruby 2.7 in TCP mode
  (https://github.com/ruby/debug/actions/runs/49580528278/job/152670443723).
  Reading the pty raised `Errno::EIO` with 3 commands left, and the parent's
  reader thread died with `Terminate` (`server.rb:95` in that run). The rerun passed. It
  was the only failure in the last 60 runs of the Ruby workflow, and 30 local
  runs of `config_fork_test.rb` on Ruby 4.0.10 all passed; Ruby 2.7 was not
  at hand.
* An exception other than an assertion failure in a DAP scenario (a
  `NameError` in the test, for example) is not shown:
  `ProtocolTestCase#execute_dap_scenario` kills the debuggee in its `ensure`
  and fails with "Expected the debuggee program to finish" instead.
* The first stop of a DAP scenario (the pause at attach) can come after
  the responses the reader thread gives itself (`setBreakpoints`,
  `setExceptionBreakpoints`), and `find_response` drops the messages it
  passes. A `req_continue` after them can take that first `stopped` event
  for the stop it waits for. `request_race_dap_test.rb` waits for the first
  stop before anything else; the other scenarios do not.
* Selecting protocol tests with `-n` or `-t`
  (`ruby -Ilib -Itest test/protocol/threads_test.rb -t SomeTest`) prints
  nothing and exits 0, while running the whole file works.
* Ruby 2.7: `DAPLogpointTest#test_method_breakpoint_log_from_the_debug_console`
  fails about 1 in 3 runs, on master as well. It also failed once on
  Ruby 3.1.
* Console tests leave `RUBY_DEBUG_TEST_UI`, `RUBY_DEBUG_NO_COLOR` and
  `RUBY_DEBUG_NO_RELINE` set (`ConsoleTestCase#prepare_test_environment`
  sets them in `ENV`), so a test that spawns rdbg itself sees
  `INTERNAL_INFO` lines depending on the test order. `BatchOptionTest` clears
  `RUBY_DEBUG_TEST_UI` for this.
* Investigate if it recurs:
  `ObjectInstanceVariableWatchingTest::ConditionTest#test_condition_is_evaluated_in_the_watched_object`
  failed once on macOS Ruby 3.2 in remote mode
  (https://github.com/ruby/debug/actions/runs/50607330972/job/156155585920,
  a branch that changes only the client's encoding and the cookie check).
  It stopped at the right place, but the message lacked the old value:
  `Stop by #1  BP - Watch  #<Student:...> @age = 26` (expected:
  `@age = 25 -> 26`). Not run locally yet.
