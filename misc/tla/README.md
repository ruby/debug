# TLA+ models of ruby/debug

Each directory holds a model of one part of the debugger: a README with what it is for and what has been checked, the model (`.tla`), and the configurations TLC checks it with (`.cfg`).

- `thread-control/`: how the session thread and the thread clients hand stops, pauses, evaluations and their results to each other.
- `thread-actors/`: the thread control redesigned with the session thread as the only owner of its state.
- `dap/`: the DAP server: the client, the reader thread and the session, checked against the DAP specification.
- `dap-fixed/`: a design of the DAP server without the holes `dap/` found.
- `console/`: the console protocol of a remote client (`rdbg -A`), with its completion requests.

## Running

TLC, the model checker, is not in git: take `tla2tools.jar` from the latest release at https://github.com/tlaplus/tlaplus/releases and put it in `tools/`. It needs Java 11 or later.

```
./run-tlc.sh thread-control small
```

runs TLC on `thread-control/small.cfg` and writes `out/thread-control-small.log`. Its last line is `EXIT <code>`: 0 = no error, 11 = deadlock, 12 = invariant violated; a violation comes with the shortest trace that leads to it. TLC can take gigabytes of memory and a long time on the larger configurations.
