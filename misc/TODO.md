# TODO

Known problems and plans. An item says how it was found (reproduced, or
only by reading) and whether an older release (v1.11.2, v1.13.1) is the
same. The items were checked again on master after 1.13.1 (Ruby 4.0.10,
against v1.13.1 and v1.11.2 built the same way).

## Plans

* Support Fibers and Ractors.
* Multi-line input for the Ruby expressions of the other commands (`b ...
  if:`, `trace object`, `info ivars`). A Ruby input and `p`, `pp`, `eval`,
  `display` and `outline` take several lines already.
* Interactive breakpoint setting.
* Interactive record & play debugging.
* Watch points: lightweight ones for instance variables with Ruby 3.3
  (`TracePoint` `:ivar_set`).
* Command aliases.
* A debug port for monitoring.
* DAP: the lifecycle, evaluation and capability decisions left are in
  [the Phase 1 conformance notes](dap-conformance.md#phase-1-follow-up-decisions).

## Stops in a signal handler

A pause (DAP pause, `rdbg -A` pause, Ctrl-C in the local console) stops the
program's thread in the signal handler, so that a thread in `sleep` or IO
stops too. What the session also needs is marked with
`ThreadClient.defer_trap` (#1255); a pause in it stops at its end, out of
the trap context.

* At a stop in the handler, nothing can take a Mutex or load a file
  (`can't be called from trap context`); it needs the VM to let the debugger
  leave the trap context.
  * An expression that takes a Mutex fails: `p Mutex.new.synchronize{1}`
    gives `eval error: can't be called from trap context`, in the local and
    the remote console. v1.13.1 and v1.11.2 are the same.
  * A completion there gives no candidates for a constant not autoloaded
    yet. It answers at once, and the program autoloads the constant later
    as usual. Before #1253 the session thread completed, and gave them, in
    the local console too (v1.13.1).
  * `info` at a stop by SIGURG was seen to show `%self = #<ThreadError:
    can't be called from trap context> rescued during inspection` for each
    variable. Not reproduced in a simple case (`rdbg -A` pause in a frame
    with locals, on master, v1.13.1 and v1.11.2, also Ruby 3.1.6): the
    condition is not known.
* A pause while the program writes to `$stdout` in the local console keeps
  the write lock, which the console needs: with the pty not read for a while
  (so the program's write blocks), SIGINT makes the program die with
  `fatal: No live threads left. Deadlock?` (10 of 10 runs; v1.13.1 and
  v1.11.2 the same). The debugger cannot mark the program's code; writing
  the console through another IO object might keep the locks apart.
* A pending method breakpoint is not caught for a method defined in a
  signal handler (a class body or a `def` there): the session thread
  resolves it after the handler, so a call from the same handler right after
  the definition does not stop (5 of 5 runs). v1.13.1 is the same; v1.11.2
  caught it (changed in 7ad3166, "Do not take the breakpoint lock in a
  signal handler").

## Threads, evaluations and waits

* A command that waits for a thread whose stop is deferred (see
  `Session#pop_event`) waits 3 seconds before that stop is served; on Ruby
  before 3.2 (no `Queue#pop(timeout:)`) for ever (no answer in 25 s, and
  `c` does not work, Ruby 3.1.6). v1.13.1 is the same; v1.11.2 answered at
  once.
* The IRB console runs IRB's own commands (`ls`, `show_source`) in the
  session thread, which takes no event meanwhile (Ruby expressions are
  evaluated in the stopped thread): a thread that the thread stopper caught
  just before the command began stays paused until it ends, and a command
  that waits for that thread hangs. Reproduced with a sleep put between
  `take_quiet_events` and `restart_all_threads` (`irb_integration.rb`):
  `ls $q.pop` ends in `fatal: No live threads left` (3 of 3), none without
  it.
* A `p` result can come after the next prompt, with several threads. An
  evaluation runs with the other threads restarted; a stop of another thread
  meanwhile is served at once, as a stop in the evaluation (`serve_now?`),
  and the result is kept until that stop ends (`reply_now?`): it is shown
  after the next command typed there. Seen in 10 of 10 runs of a client
  sending random `p`, `thread N`, `n`, `c` and Ctrl-C to 3 threads stopping
  at `binding.b` (1 to 5 late results a run), and in v1.13.1. A fix: keep
  such a stop until the evaluation ends, unless the evaluation waits long
  (as `pop_event` does), and say which command a late result is of.
* Two threads that stop during one evaluation are not both served in order:
  the second stop is shown before the answer to a command at the first, and
  both commands are answered by the same thread (5 of 5 runs). v1.13.1 and
  v1.11.2 are the same.
* After a nested stop on the same thread ends, the frames shown at the outer
  stop were seen to be the nested stop's (v1.11.2 the same). Not reproduced
  on master with `p foo` (a breakpoint in it), `c`, then `bt`, `info` and
  `list`, nor with `up` and `n` in the nested stop: the condition is not
  known.
* An asynchronous exception that comes during an evaluation at a stop
  (`Timeout.timeout` ending while stopped in its block) ends the evaluation
  as its error (`eval error: execution expired`) and is lost: the block
  returns normally, and the stop ends without `c`; a `DEBUGGER Exception`
  report with the thread's backtrace is printed too. v1.13.1 is the same;
  v1.11.2 raised `Timeout::Error` in the program. Raising it again when the
  session leaves would raise it at an unrelated place and time, so it is
  left as is: the timeout comes only because the debugger held the thread.
* A console completion waits for ever for the stopped thread's answer
  (`Session#ruby_completion_candidates` waits while that thread lives; its
  0.5 s timeout only polls), in two cases, each reproduced 5 of 5 runs with
  TAB in the local console. Ctrl-C does not end it, and `c` is not taken.
  v1.13.1, where the session thread completed, died instead with `fatal: No
  live threads left. Deadlock?`. A limit on that wait would give the console
  back, but the stopped thread would stay in the completion until the other
  thread goes on (after `c`).
  * The completed constant is being autoloaded by another thread, which the
    thread stopper holds: the stopped thread waits for that autoload.
  * A file the completion loads starts a thread and joins it: the new
    thread's start waits for the session, which waits for the answer.
* `try_pending_method_breakpoints` deadlocks with a constant being
  autoloaded by another thread: with `b Foo#bar` pending and another thread
  autoloading `Foo`, a method defined meanwhile makes the defining thread
  wait in `const_get` with the breakpoint lock, which the autoloading
  thread's load event needs (5 of 5 runs with a thread that keeps running;
  without one, Ruby's deadlock check raises `fatal`, which is swallowed, and
  the program goes on). v1.13.1 and v1.11.2 are the same.
* `add_line_breakpoint` can wait for ever: `event!` drops the
  `ClosedQueueError` of a session that went away, and the thread then waits
  for an answer. Reproduced with a sleep put between `Kernel#debugger`'s
  `active?` check and the request, and `SESSION.deactivate` meanwhile. When
  `event!` fails, it should return at once.
* `binding.b` in another thread during an evaluation does nothing (the
  `in_subsession?` branch of `Kernel#debugger`), so a stop in an evaluation
  cannot be made with it.

## Breakpoints

* A breakpoint on a line with a one-line block stops on the line and again
  each time the block runs, so `next` from `big = Array.new(10_000) { |i| i
  }` stops 10,000 times on that line. `TracePoint#enable(target:,
  target_line:)` also hooks the iseqs nested in its target on the line
  (`iseq_add_local_tracepoint_i` in Ruby's `iseq.c`). v1.13.1 and v1.11.2
  are the same, except on a method's first line, which v1.11.2 hooks as
  `:call`. #1245 (closed) hooked the outermost iseq only and went on at once
  when the hook fired in a frame labeled `block in ...`, about 1.3 us a
  pass; a logpoint there then no longer prints each pass. A way for the
  TracePoint to leave the nested iseqs out would avoid that check. Related
  (v1.13.1 and v1.11.2 the same):
  * `b N` on a line that ends one multi-line block and starts another
    (`}.select { ... }`) also stops at the first block's return, once per
    iteration.
  * A conditional breakpoint on a one-line block's line is also checked on
    the line itself, outside the block, where the block's variables do not
    exist, so the condition prints `[EVAL ERROR]` there.
* Stepping over a line with a conditional breakpoint whose condition is
  false evaluates the condition at each pass: `n` over a call that loops
  200k times takes about 2.4 s, 0.8 s without the breakpoint (Ruby 4.0.10;
  v1.13.1 2.4 s, v1.11.2 2.3 s).
* A pending method breakpoint on a class made with `Child =
  Class.new(Base)` never resolves when the method is inherited: no
  `method_added` and no class body end happen for `Child`.
  `Module#const_added` (Ruby 3.2+) would fire, but also for `class W < Base`
  before its body, so the breakpoint would bind to `Base#run` before W
  defines its own `run`; that needs re-binding on `method_added`. v1.13.1
  and v1.11.2 are the same.
* A method breakpoint does not stop after the method is defined again. It
  needs to watch the redefinition and bind again. v1.13.1 and v1.11.2 are
  the same.
* Evaluating a string with a file name and line (`eval(src, binding, "t.rb",
  3)`) is taken as a reload of that file: the breakpoints there move to the
  eval's iseq (`info b` then shows `BP - Line  :2`, with no path) and no
  longer stop in the file. Telling the two apart (not re-binding to an
  eval's iseq) would fix it. v1.13.1 and v1.11.2 are the same.
* A breakpoint pending on a file or a method that a completion loads (by an
  autoload of the constant being completed) stays pending: the stopped
  thread completes as the debugger's own work, where nothing waits for the
  session (no load event), and at a usual stop no TracePoint runs (no method
  added) for a method breakpoint of the console; a DAP function breakpoint
  still resolves. The line breakpoint case was the same before #1253; the
  console's method breakpoint resolved in v1.13.1, as the session thread
  completed. `b Lazy#foo` loads Lazy itself, so it is mostly a method of
  another class in that file.
* A breakpoint whose place is never found (a line past the end of a file not
  loaded yet, a method never defined) shows only as `(pending)` in `info
  breakpoints`. (A file that does not exist is not pending: `--break` and
  `b` drop it with "No such file or directory".) Listing them when the
  program ends was tried and dropped before 1.12.0: with many breakpoints
  the list is noise, and a parent process cannot know whether a forked child
  found the place.
* On Ruby 2.7 a line breakpoint hit inside an evaluation (DAP `evaluate` or
  console `p`) does not stop: there is no `TracePoint.allow_reentry`
  (`thread_client.rb` only yields then). By reading.
* A one-shot line breakpoint hit by a debugger thread is marked deleted
  without releasing its hook (`delete_on_hit` marks it, `skip_events?`
  returns, and only `Session#delete_bp` disables the hook). No realistic
  trigger found.

## Commands and options

* The breakpoint command splits on `log:` even inside a string of the log
  message: `b 2 log: {"a if: b"}` gets the message `if: b"} log: {"a`. Since
  1.13.0 a string in the `if:`, `do:` and `pre:` expressions is kept. A
  keyword argument named `log:` followed by a space in a condition is read
  as the `log:` option: `b 3 if: ready? 1, log: true` gets the condition
  `ready? 1,` (a SyntaxError at each hit), and with `do:` or `pre:` the
  command is refused ("log: can not be used with do: or pre:"). `log:true`
  without a space works. Parsing the expression properly would fix both.
  Since 1.12.0, which added `log:`.
* `-e` splits its commands on `;;`, so a breakpoint command with `do: a ;;
  b` cannot be given with `-e`. `--break` takes it as is.
* `RUBY_DEBUG_COMMANDS='p 1;; p 2'` with `-e 'p 3'` runs `p 2p 3`: the two
  are joined without a separator (`config.rb`, where the `-e` commands are
  added). v1.13.1 and v1.11.2 are the same.
* A `c` in `-x` or an rc file does not run the program: these commands run
  at startup, before the program starts, and `c` only ends that stop. The
  commands after it run at the next stop (the first line, unless `-n`,
  `--break` or `--catch` is given).
* `--stop-at-load` is ignored with `--break` and `--catch`: the check of
  `CONFIG[:breakpoints]` comes before `stop_at_load` (`session.rb`).
* A `--break` with an unknown keyword (`t.rb:3 foo: 1`) gives "No such file
  or directory" for `t.rb:3 foo:`: the keyword is read as part of the path.
  The command is shown before the message, so it says which `--break` it is.
* `rdbg -c -- bundle exec rake test` fails with `NoMethodError` for
  `DEBUGGER__.start` in `start.rb` when `RUBYOPT` already has
  `-rbundler/setup` (run from a `bundle exec` shell) and the Gemfile gives
  debug with `path:`: Bundler evaluates the gemspec, which requires
  `lib/debug/version`, so `DEBUGGER__` is defined although `session.rb`
  skipped loading under `bundle exec`. Not with the released gem, nor
  without that `RUBYOPT`.
* A stale `debug.so` (built from an older checkout) is not detected:
  `prelude.rb` alone checks `SO_VERSION`. The first failure is a second
  breakpoint on a line (`NoMethodError` for `same_iseq?` in
  `Session#add_line_breakpoint_hook`). Only a development checkout can have
  one.
* With `--disable-gems`, the debugger prints `DEBUGGER: can not load newer
  irb for coloring. Write 'gem "debug" in your Gemfile.`: a hint about a gem
  that cannot be loaded, which the console should not give.

## Console

* An expression is evaluated in the encoding it was typed in (UTF-8 from a
  UTF-8 terminal, and always from a remote client), not in the frame's
  source encoding, so a local variable of a Shift_JIS source cannot be read:
  `p 変数` gives NameError, `p eval("変数".encode("Shift_JIS"))` gives its
  value. irb's completor gives the candidate `変数` in UTF-8, which fails
  the same way when sent back (repl_type_completor gives none). Transcoding
  the expression to the frame's `__ENCODING__` (when it can) would fix it.
  The local console also writes the Shift_JIS bytes to a UTF-8 terminal
  (`info locals`, `list`); a remote client gets them transcoded. v1.13.1 and
  v1.11.2 are the same.
* With stdin and stdout not a tty (a pipe and a file), the console still
  writes Reline's prompt escape codes (`ESC[?25l`, `ESC[1G`, `ESC[K`, colored
  input echo). `--batch` avoids them, as it reads no input.
* A local console that drops colors (not a tty, `local.rb` sets `no_color`)
  drops them for a remote client of the same process too, since v1.12.0
  (bcbd631); `RUBY_DEBUG_NO_COLOR` is global in the same way. A remote
  client of a program whose stdout is a file gets no colored values
  (`IRB::ColorPrinter` looks at the program's tty), while names are colored.
* The irb console prepends `IrbPatch` to `IRB::Context` (since 9d1b479), so
  an IRB the program starts later gets it too; its `evaluate` skips the
  thread control off the session thread. Extending only the console's own
  context (`irb.context.extend(IrbPatch)`) would leave the program's IRBs
  alone, if irb never makes that context again.

## DAP

* Connecting and disconnecting a client has narrow races:
  * A client that connects as soon as the socket exists often receives the
    stop's console listing (`out [1, 5] in prog.rb ...`) before the reply to
    its greeting (29 of 30 runs; 0 of 30 when it waits 50 ms): `@sock` is set
    before the greeting, and the session thread writes to it without a
    lock. v1.13.1 and v1.11.2 are the same.
  * Found by reading: a send before `dap_setup` makes `@send_lock`, an
    `@after_disconnect` left over, and `configurationDone` with no selected
    thread (no `stopped`).
* Every DAP session (also one whose greeting is rejected, `pathFormat:
  "uri"`) leaves the DAP methods installed on the server (`extend(UI_DAP)`
  in `server.rb` is permanent), so the next `rdbg -A` gets DAP framing.
  v1.13.1 and v1.11.2 are the same.
* A client that drops its socket without `disconnect` loses its
  breakpoints, so the program runs on instead of waiting at the next hit as
  v1.11.2 did (325e3a9, "Remove a DAP client's breakpoints however it
  disconnects"). Kept on purpose; reconsider if users complain.
* A pause just before the client disconnects is lost: the next client finds
  the program running. The stop takes `continue` from the closed client's
  queue (`readline: nil`). With a logpoint logging meanwhile, 10 of 10 runs
  without any injection (v1.13.1 6 of 10); without one, 4 of 40.
* An `evaluate` that ends its thread (`Thread.current.kill` on a worker)
  gets no response, and no `continued` comes. v1.13.1 and v1.11.2 are the
  same.
* A command string queued while the program runs (`continue` with nonstop,
  `,p ...`, `,c`) runs by itself at the next stop; after `,c` the program
  goes on without a `continued`. Dropping such commands at a stop, and
  sending `continued` for `,c` too, would fix it. v1.13.1 and v1.11.2 are
  the same.
* `,q!` in the Debug Console writes a raw console protocol `quit` on the DAP
  socket, and the program does not end. `UI_DAP` should define `quit` (end
  or refuse). v1.13.1 and v1.11.2 are the same.
* An `rdbgTraceInspector` request while the program runs is answered only
  at the next stop (`enqueue`, not `enqueue_at_stop`); `notStopped` could be
  returned at once. v1.13.1 and v1.11.2 are the same.
* A `stackTrace` request for a thread that is not stopped where the session
  can serve it gets `success: false` with `"Failed"`: another thread during
  a nested stop, and also a thread in `sleep` at a usual stop. v1.13.1 and
  v1.11.2 are the same.
* `next` with the `threadId` of a thread not stopped yet (a worker still in
  `sleep` right after a pause) steps the current thread instead, so no
  `stopped` comes for the worker (8 of 8 runs; after a 0.8 s wait, 8 of 8
  stop). v1.13.1 is the same; v1.11.2 ignores `threadId`. A `notStopped`
  answer would fix it.
* `method_added` sends a DAP event from a program thread while holding the
  line-breakpoint lock; a client that stops reading blocks `setBreakpoints`.
  By reading.
* With `-O` and no client, logpoint output piles up in `@unsent_messages`
  (20,011 after 20,000 hits), and the next console client gets all of it at
  its greeting.
* Pending line breakpoints that move to the same line on load (a blank line
  2 and line 3): the second gets `changed` with `verified: false` and no
  message. v1.13.1 is the same.
* `loadedSources` gives only the program's paths, which a client on another
  host cannot open; the `loadedSource` event sends the remote path while the
  response maps it with `localfsMap`. By reading.
* Malformed `stackTrace` arguments (`startFrame: "a"`) drop the connection.
  The `setExceptionBreakpoints` result messages are `bp.inspect` or `"nil"`.
  v1.13.1 is the same.
* An exception whose class's `name` raises ends the program under the `any`
  filter (and the console's `catch`): `CatchBreakpoint#hit?` calls
  `cls.name`. Calling `Module#name` with `bind_call` would fix it. With a
  usual `name`, a `message`, `inspect` or `to_s` that raises does not.
  v1.13.1 and v1.11.2 are the same.

## Fork

* With `fork_mode both`, a fork in an evaluation at a stop (`p pid = fork`)
  leaves both the parent and the child unable to leave the stop: `c` gives
  `[REPL ERROR] @lock_level underflow: 0` in each. v1.13.1 and v1.11.2 are
  the same.
* `rdbg -O --nonstop` on a UNIX socket, a program that forks before a client
  connects: the child opens its own server on the same socket path, the
  client connects to the child, and the parent waits at its `binding.b` for
  a connection for ever (3 of 3 runs, also v1.13.1 and v1.11.1). Forking
  after the client connects works (5 of 5 runs).
* A forked child's exit sends `terminated` on the DAP connection it shares
  with the parent, while the parent runs on. v1.13.1 and v1.11.2 are the
  same.

## Tests

* Flaky, to investigate if it recurs:
  * Ruby 4.0.10 once reported a Bus Error while requiring `server_dap.rb`
    in `DAPOverwrittenClassMethod`, during the handshake, before the first
    breakpoint reply. The same test passed in the following full
    schema-enabled protocol run, alone, and in 10 more local runs.
  * `Fork_Kernel_fork_0#test_child_case` failed once on Ruby 2.7 in TCP mode
    (https://github.com/ruby/debug/actions/runs/49580528278/job/152670443723).
    Reading the pty raised `Errno::EIO` with 3 commands left, and the
    parent's reader thread died with `Terminate` (`server.rb:95` in that
    run). The rerun passed. It was the only failure in the last 60 runs of
    the Ruby workflow; 40 local runs of `config_fork_test.rb` on Ruby
    4.0.10 all passed; Ruby 2.7 was not at hand.
  * `ObjectInstanceVariableWatchingTest::ConditionTest#test_condition_is_evaluated_in_the_watched_object`
    failed once on macOS Ruby 3.2 in remote mode
    (https://github.com/ruby/debug/actions/runs/50607330972/job/156155585920).
    It stopped at the right place, but the message lacked the old value:
    `Stop by #1  BP - Watch  #<Student:...> @age = 26` (expected: `@age = 25
    -> 26`). 10 local runs on Linux Ruby 3.2.4 passed; macOS was not at
    hand.
  * Ruby 2.7: `DAPLogpointTest#test_method_breakpoint_log_from_the_debug_console`
    fails about 1 in 3 runs, on master as well. It also failed once on Ruby
    3.1; 10 local runs on Ruby 3.1.6 passed.
* `ColorTest` sets `TERM` when it is loaded; it fails
  (`test_colored_inspect_color_objects_if_use_colorize`) when `TERM=dumb` is
  set after that and before it runs, as a console scenario does. Not in the
  default order, where it runs first. Setting `TERM` in its `setup` would
  isolate it.
* Console tests leave `RUBY_DEBUG_TEST_UI`, `RUBY_DEBUG_NO_COLOR`,
  `RUBY_DEBUG_NO_RELINE`, `RUBY_DEBUG_HISTORY_FILE`, `TERM` and `RUBYOPT`
  set (`ConsoleTestCase#prepare_test_environment` sets them in `ENV`), so a
  test that spawns rdbg itself sees `INTERNAL_INFO` lines and the rest
  depending on the test order. `BatchOptionTest` clears `RUBY_DEBUG_TEST_UI`
  for this.
* An exception other than an assertion failure in a DAP scenario (a
  `NameError` in the test, for example) is not shown:
  `ProtocolTestCase#execute_dap_scenario` kills the program in its `ensure`
  and fails with "Expected the debuggee program to finish" instead.
* `-t` selects a test class only as `DEBUGGER__::Name` or `/Name/`: `-t
  ThreadsTest` matches nothing, and test-unit prints nothing and exits 0.
