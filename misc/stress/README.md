# Stress test of the thread control

A random driver for the windows that the model in `../tla/thread-actors/` does not see: its steps are coarser than rdbg's lines, and it leaves out steps, displays and the inspection of real objects.

## What it does

`stress.rb` runs `target.rb` under `rdbg -O` and drives it with `rdbg -A` through a PTY, by random commands from a seed.

- The debuggee has three looping workers (one holds a Mutex that `Locky#inspect`, a local of the main thread, needs), a thread that starts short-lived threads, and a main loop that restarts killed workers. Four breakpoints: in the workers, the main loop and the short-lived threads (each with a random condition), and in `hit`.
- The commands, weighted: `c`, `s`, `n`, `fin`; `thread 0` to `thread 6`; `info`, `info threads`, `bt`, `ls`, `up`, `down`; evaluations that stop in other threads, nested; a `Thread#kill` of a random thread of the debuggee; `display`; SIGURG at a prompt and during `c`, `p` and `info`.
- The checks:
  - `hang`: no prompt within 20 s after a command.
  - `bad_probe`: `p :alive_N` gave a prompt but neither its answer nor a stop or a thread end.
  - `end_fail`: after deleting the breakpoints and continuing, a SIGURG gave no prompt that evaluates.
  - `server_problem`: the debuggee's output has an internal error of the debugger.

A log has the commands and the output after each, and for `hang` and `end_fail` the state the debuggee wrote: each thread's backtrace and the session's control state (`@waits`, `@sent`, the stops, ...).

## Running

```sh
ruby misc/stress/prep-lib.rb . $WORK/lib            # a copy of lib/ and exe/ with the hooks below; needs lib/debug/debug.so
misc/stress/run.sh $WORK/lib 1 40 80 4 $WORK/run1 0.03
tail -1 $WORK/run1/summary.txt                       # DONE <n> ok of 40
```

`run.sh <lib> <first seed> <last seed> <steps> <parallel> <work dir> [RDBG_FUZZ]` runs a seed per process, each under `systemd-run` (2 GB) and `timeout` (20 minutes). A seed's commands are the same on each run, but the timing is not: rerun a failing seed a few times, and read its log.

`prep-lib.rb` adds to the copy:

- `RDBG_FUZZ=<seconds>`: a random sleep at the hand-offs (an event sent, a command taken, a pause, an event received), to widen the windows.
- `RDBG_DUMP`: the state dump that `stress.rb` asks for.
- `PP.pp` with a width in place of `pretty_inspect`, where the copy still has it: `pretty_inspect` requires io/console, which raises in a trap handler, so with colors off every `p` at a SIGURG stop failed.

The hooks match lines of `lib/debug/session.rb` and `lib/debug/thread_client.rb`; `prep-lib.rb` stops when one does not match once.

## Results (2026-12-17, 80 steps per seed)

| lib | runs | ok | hang |
|---|---|---|---|
| this design, before the `@executing` fix | 60 (40 with `RDBG_FUZZ=0.03`) | 58 | 2 |
| this design | 100 (60 with `RDBG_FUZZ=0.03`) | 96, and the other 4 on a rerun | 0 |
| master (c74ba50), with the end check before its fix | 20 | 5 | 7 |

The 4 that failed first were a fault of the end check (it waited for a prompt after `c` with no breakpoints), fixed since. The two hangs were one window: a thread stopped in a trap handler waits outside any TracePoint, so the stopper saw the line between taking a command and marking the thread as running it, and paused the thread there. `@executing` is now set before the thread runs again.
