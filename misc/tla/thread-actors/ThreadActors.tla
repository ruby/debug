---------------------------- MODULE ThreadActors ----------------------------
(***************************************************************************)
(* An actor-style design of the thread control of ruby/debug.             *)
(*                                                                         *)
(* The session actor owns every piece of control state.  A thread only     *)
(* keeps its own call stack: it tells the session where it waits by an     *)
(* event, and a wait ends only by a command from the session.  No thread   *)
(* reads the session's state to decide; the thread stopper (a TracePoint,  *)
(* one switch for the process) is only a hint: a thread it catches always  *)
(* reports a pause, and the session answers it.                            *)
(*                                                                         *)
(* A thread step reads or writes shared state (a queue, the stopper) once. *)
(* A session step handles one event or one user command atomically: the   *)
(* session's state is its own, and its sends only add to queues.          *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS Threads,    \* debuggee threads
          Main,       \* the thread that runs trap handlers
          NoThread,
          NBp,        \* breakpoint hits
          NLoad,      \* script loads (the session continues them at once)
          NEval,      \* eval commands
          NQuery,     \* query commands (no thread restarted)
          NInspect,   \* inspections (bt, info, outline): the threads run, but their stops are deferred
          NPause,     \* pause requests from a client (SIGURG to Main)
          NUtrap,     \* user trap handlers that may hit a breakpoint
          NSwitch,    \* thread switches
          NKill       \* Thread#kill of a thread other than Main, by program code or an eval

VARIABLES th,      \* [Threads -> [pc, stack, inH, killed]]
          s,       \* the session actor's state
          qevt,    \* events to the session: [tc, ev, k]
          qcmd,    \* each thread's commands: "continue", "query", "eval"
          stopper, \* the thread stopper enabled?
          sig,     \* SIGURG pending for Main
          bud      \* remaining budgets

vars == <<th, s, qevt, qcmd, stopper, sig, bud>>

-----------------------------------------------------------------------------
Last(q) == q[Len(q)]
Front(q) == SubSeq(q, 1, Len(q) - 1)
InSeq(x, q) == \E i \in 1..Len(q) : q[i] = x
Count(q, x) == Len(SelectSeq(q, LAMBDA y : y = x))

\* A frame on a thread's stack: a wait (k: why it stopped) or a trap handler.
Frame(kind, k, ret, inTP) == [kind |-> kind, k |-> k, ret |-> ret, inTP |-> inTP]
Stop(t, l) == [t |-> t, lvl |-> l]
Del(q, i) == SubSeq(q, 1, i - 1) \o SubSeq(q, i + 1, Len(q))

Init ==
  /\ th = [t \in Threads |-> [pc |-> "run", stack |-> <<>>, inH |-> FALSE, killed |-> FALSE]]
  /\ s = [mode |-> "pop",                        \* "pop": takes events; "cmd": at a prompt
          sw |-> [t \in Threads |-> <<>>],       \* the waits of each thread it knows of
          busy |-> [t \in Threads |-> <<>>],     \* commands sent and not replied: [k, d (stop depth), lvl (wait it was sent to)]
          stops |-> <<>>,                        \* the stops served, nested: [t, lvl]
          post |-> <<>>,                         \* postponed, in order: [t, d, k]; k "stop": a stop deferred until no
                                                 \* stop is served, "reply"/"end": a reply (or an end) kept until
                                                 \* the stop at depth d is on top again
          gone |-> {},                           \* the threads the session knows ended
          sel |-> NoThread]                      \* the selected thread (@tc)
  /\ qevt = <<>>
  /\ qcmd = [t \in Threads |-> <<>>]
  /\ stopper = FALSE
  /\ sig = 0
  /\ bud = [bp |-> NBp, load |-> NLoad, eval |-> NEval, query |-> NQuery, inspect |-> NInspect,
            pause |-> NPause, utrap |-> NUtrap, switch |-> NSwitch, kill |-> NKill]

-----------------------------------------------------------------------------
(* Threads *)

Pc(t) == th[t].pc
Top(t) == th[t].stack[Len(th[t].stack)]
UserPc(t) == Pc(t) \in {"run", "eval"}
HandlerPc(t) == Pc(t) \in {"h_trap", "h_user"}

\* Code run inside a TracePoint block fires no TracePoint; an eval runs with allow_reentry.
CtxInTP(t) == ~UserPc(t) /\ th[t].stack # <<>> /\ Top(t).inTP

TUnchanged == UNCHANGED <<s, qevt, qcmd, stopper, sig, bud>>

\* Push a wait and tell the session, in one step (the push is local).
StopAs(t, k, inTP, ret) ==
  /\ th' = [th EXCEPT ![t].stack = Append(@, Frame("wait", k, ret, inTP)), ![t].pc = "w_pop"]
  /\ qevt' = Append(qevt, [tc |-> t, ev |-> "stop", k |-> k])

BpHit(t) ==
  /\ UserPc(t) /\ bud.bp > 0
  /\ StopAs(t, "bp", TRUE, Pc(t))
  /\ bud' = [bud EXCEPT !.bp = @ - 1]
  /\ UNCHANGED <<s, qcmd, stopper, sig>>

Load(t) ==
  /\ UserPc(t) /\ bud.load > 0
  /\ StopAs(t, "load", TRUE, Pc(t))
  /\ bud' = [bud EXCEPT !.load = @ - 1]
  /\ UNCHANGED <<s, qcmd, stopper, sig>>

\* The thread stopper catches a thread in user code, not in an eval (a command it runs)
\* and not in a TracePoint block.
Line(t) ==
  /\ stopper
  /\ Pc(t) = "run" \/ (HandlerPc(t) /\ ~Top(t).inTP)
  /\ StopAs(t, "pause", TRUE, Pc(t))
  /\ UNCHANGED <<s, qcmd, stopper, sig, bud>>

\* Waiting on its queue.
WPop(t) ==
  /\ Pc(t) = "w_pop" /\ qcmd[t] # <<>>
  /\ LET c == Head(qcmd[t]) IN
       th' = [th EXCEPT ![t].pc = CASE c = "continue" -> "ret"
                                    [] c = "query"    -> "q_send"
                                    [] c = "eval"     -> "eval"]
  /\ qcmd' = [qcmd EXCEPT ![t] = Tail(@)]
  /\ UNCHANGED <<s, qevt, stopper, sig, bud>>

Reply(t) ==
  /\ qevt' = Append(qevt, [tc |-> t, ev |-> "reply", k |-> "none"])
  /\ th' = [th EXCEPT ![t].pc = "w_pop"]

QSend(t) == Pc(t) = "q_send" /\ Reply(t) /\ UNCHANGED <<s, qcmd, stopper, sig, bud>>
EvDone(t) == Pc(t) = "eval" /\ th' = [th EXCEPT ![t].pc = "ev_send"] /\ TUnchanged
EvSend(t) == Pc(t) = "ev_send" /\ Reply(t) /\ UNCHANGED <<s, qcmd, stopper, sig, bud>>

\* Leave the top frame (a wait that took :continue, or a handler).
Ret(t) ==
  /\ Pc(t) = "ret"
  /\ LET f == Top(t) IN
       th' = [th EXCEPT ![t].stack = Front(@), ![t].pc = f.ret,
                        ![t].inH = IF f.kind = "handler" THEN FALSE ELSE @]
  /\ TUnchanged

\* A trap handler interrupts Main at any step and runs in the context it interrupted.
SigTrap(t) ==
  /\ t = Main /\ ~th[t].inH /\ sig > 0
  /\ th' = [th EXCEPT ![t].stack = Append(@, Frame("handler", "sig", Pc(t), CtxInTP(t))),
                      ![t].pc = "h_trap", ![t].inH = TRUE]
  /\ sig' = sig - 1
  /\ UNCHANGED <<s, qevt, qcmd, stopper, bud>>
SigUser(t) ==
  /\ t = Main /\ ~th[t].inH /\ bud.utrap > 0
  /\ th' = [th EXCEPT ![t].stack = Append(@, Frame("handler", "user", Pc(t), CtxInTP(t))),
                      ![t].pc = "h_user", ![t].inH = TRUE]
  /\ bud' = [bud EXCEPT !.utrap = @ - 1]
  /\ UNCHANGED <<s, qevt, qcmd, stopper, sig>>

\* on_trap: a thread blocked on its queue is stopped already.
HTrap(t) ==
  /\ Pc(t) = "h_trap"
  /\ IF Top(t).ret = "w_pop"
       THEN th' = [th EXCEPT ![t].pc = "ret"] /\ UNCHANGED qevt
       ELSE StopAs(t, "trap", Top(t).inTP, "ret")
  /\ UNCHANGED <<s, qcmd, stopper, sig, bud>>
\* The user's handler hits a breakpoint unless it runs in a TracePoint block.
HUser(t) ==
  /\ Pc(t) = "h_user"
  /\ IF Top(t).inTP
       THEN th' = [th EXCEPT ![t].pc = "ret"] /\ UNCHANGED qevt
       ELSE StopAs(t, "bp", TRUE, "ret")
  /\ UNCHANGED <<s, qcmd, stopper, sig, bud>>

\* Program code or an eval kills a thread; it ends at some later step, wherever it is (also blocked on
\* its queue), and its thread_end TracePoint tells the session.
Kill(t) ==
  /\ UserPc(t) /\ bud.kill > 0
  /\ \E u \in Threads \ {Main} : ~th[u].killed /\ Pc(u) # "dead" /\ th' = [th EXCEPT ![u].killed = TRUE]
  /\ bud' = [bud EXCEPT !.kill = @ - 1]
  /\ UNCHANGED <<s, qevt, qcmd, stopper, sig>>
End(t) ==
  /\ th[t].killed /\ Pc(t) # "dead"
  /\ th' = [th EXCEPT ![t].pc = "dead", ![t].stack = <<>>]
  /\ qevt' = Append(qevt, [tc |-> t, ev |-> "end", k |-> "none"])
  /\ UNCHANGED <<s, qcmd, stopper, sig, bud>>

TNext(t) ==
  \/ Kill(t) \/ End(t)
  \/ BpHit(t) \/ Load(t) \/ Line(t)
  \/ WPop(t) \/ QSend(t) \/ EvDone(t) \/ EvSend(t) \/ Ret(t)
  \/ SigTrap(t) \/ SigUser(t) \/ HTrap(t) \/ HUser(t)

\* A client asks for a pause: SIGURG to the process.
RPause ==
  /\ bud.pause > 0
  /\ sig' = sig + 1
  /\ bud' = [bud EXCEPT !.pause = @ - 1]
  /\ UNCHANGED <<th, s, qevt, qcmd, stopper>>

-----------------------------------------------------------------------------
(* The session actor *)

\* "evalw": an evaluation, or an inspection, that waited while a stop was deferred.
EvalBusy(busy) == \E u \in Threads : \E i \in 1..Len(busy[u]) : busy[u][i].k \in {"eval", "evalw"}
\* The other threads run: no stop is served, or an evaluation runs with them.
WorldRuns == s.stops = <<>> \/ \E u \in Threads : \E i \in 1..Len(s.busy[u]) : s.busy[u][i].k \in {"eval", "evalw", "inspect"}

InStops(t, stops) == \E i \in 1..Len(stops) : stops[i].t = t

\* No command is pending at the thread's innermost wait (a stop nested in its own command can take more).
Idle(sw, busy, t) == sw[t] # <<>> /\ IF busy[t] = <<>> THEN TRUE ELSE Last(busy[t]).lvl < Len(sw[t])

\* A thread can take commands: no command runs at its innermost wait (one may have replied and wait to be
\* served), and that wait is a pause or the stop served for it.
Controllable(t) ==
  /\ s.sw[t] # <<>>
  /\ IF s.busy[t] = <<>> THEN TRUE ELSE Last(s.busy[t]).lvl < Len(s.sw[t]) \/ Last(s.busy[t]).k = "replied"
  /\ \/ Last(s.sw[t]) = "pause"
     \/ \E i \in 1..Len(s.stops) : s.stops[i].t = t /\ s.stops[i].lvl = Len(s.sw[t])

\* Threads to resume: paused, with no command running at that pause.
Paused(sw, busy) == {u \in Threads : Idle(sw, busy, u) /\ Last(sw[u]) = "pause"}

\* Send :continue to each thread of us, ending its innermost wait.
ContinueSw(sw, us) == [u \in Threads |-> IF u \in us THEN Front(sw[u]) ELSE sw[u]]
ContinueQ(q, us) == [u \in Threads |-> IF u \in us THEN Append(q[u], "continue") ELSE q[u]]

SUnchanged == UNCHANGED <<th, stopper, sig, bud>>

\* A stop is served at once when no stop is served, when an evaluation runs (it may wait for this
\* thread), when the thread has a stop served already (it waits here, not there), or when the thread
\* runs a command (the session waits for its reply).
ServeNow(t) == s.stops = <<>> \/ EvalBusy(s.busy) \/ InStops(t, s.stops) \/ s.busy[t] # <<>>

\* The session waits for a reply of the ended thread at this stop.
EndNow(t) == \E i \in 1..Len(s.busy[t]) : s.busy[t][i].k # "replied" /\ s.busy[t][i].d = Len(s.stops)

\* An event handled without a prompt; the session takes these also at a prompt, before each command.
Quiet(e) ==
  \/ e.ev = "stop" /\ (e.k \in {"load", "pause"} \/ ~ServeNow(e.tc))
  \/ e.ev = "reply" /\ Last(s.busy[e.tc]).d # Len(s.stops)
  \/ e.ev = "end" /\ ~EndNow(e.tc)

HasStop(post) == \E i \in 1..Len(post) : post[i].k = "stop"
FirstStop(post) == CHOOSE i \in 1..Len(post) : post[i].k = "stop" /\ \A j \in 1..(i - 1) : post[j].k # "stop"

\* A command sent at stop depth d runs, or its reply waits to be served there.
Outstanding(busy, post, d) ==
  \/ \E u \in Threads : \E i \in 1..Len(busy[u]) : busy[u][i].k # "replied" /\ busy[u][i].d = d
  \/ \E i \in 1..Len(post) : post[i].k = "reply" /\ post[i].d = d

RECURSIVE Strip(_, _)
\* The stops on top whose thread ended end too (leave_subsession), unless a command sent there goes on.
Strip(stops, sa) ==
  IF stops # <<>> /\ Last(stops).t \in sa.gone /\ ~Outstanding(sa.busy, sa.post, Len(stops))
    THEN Strip(Front(stops), sa) ELSE stops

\* After the stop on top was taken from s0.stops, with q0 the queues: leave it.
Leave(sa, q0) ==
  LET stops1 == Strip(sa.stops, sa)
      \* The answers of an ended thread kept for a stop that ended too are dropped.
      s0 == [sa EXCEPT !.post = SelectSeq(@, LAMBDA pd : pd.k = "stop" \/ pd.d <= Len(stops1)),
                       !.busy = [u \in Threads |-> SelectSeq(@[u], LAMBDA b : ~(b.k = "replied" /\ b.d > Len(stops1)))]]
  IN
  IF stops1 = <<>>
    THEN \* the threads run again; a deferred stop is served next
         LET us == Paused(s0.sw, s0.busy)
             sw2 == ContinueSw(s0.sw, us)
         IN /\ qcmd' = ContinueQ(q0, us)
            /\ IF ~HasStop(s0.post)
                 THEN /\ s' = [s0 EXCEPT !.sw = sw2, !.stops = <<>>, !.sel = NoThread, !.mode = "pop"]
                      /\ stopper' = FALSE
                 ELSE LET i == FirstStop(s0.post)
                          u == s0.post[i].t
                      IN
                      /\ s' = [s0 EXCEPT !.sw = sw2, !.stops = <<Stop(u, Len(sw2[u]))>>,
                                         !.post = Del(@, i), !.sel = u, !.mode = "cmd"]
                      /\ stopper' = TRUE
    ELSE \* back in the enclosing stop: its evaluation may have replied meanwhile
         LET idx == {i \in 1..Len(s0.post) : s0.post[i].k # "stop" /\ s0.post[i].d = Len(stops1)}
         IN /\ qcmd' = q0
            /\ IF idx # {}
                 THEN LET i == CHOOSE i \in idx : TRUE
                          pd == s0.post[i]
                          u == pd.t
                          \* a command sent later at the same wait may be on top of it
                          js == {j \in 1..Len(s0.busy[u]) : s0.busy[u][j].k = "replied" /\ s0.busy[u][j].d = Len(stops1)}
                          busy1 == IF js = {} THEN s0.busy
                                   ELSE LET j == CHOOSE j \in js : TRUE IN
                                        [s0.busy EXCEPT ![u] = SubSeq(@, 1, j - 1) \o SubSeq(@, j + 1, Len(@))]
                      IN
                      /\ s' = [s0 EXCEPT !.stops = stops1, !.busy = busy1,
                                         \* a thread that ended leaves the stop's thread selected
                                         !.sel = IF pd.k = "end" THEN Last(stops1).t ELSE u,
                                         !.post = Del(@, i),
                                         !.mode = "cmd"]
                      /\ stopper' = IF EvalBusy(busy1) THEN stopper ELSE TRUE
                 ELSE /\ s' = [s0 EXCEPT !.stops = stops1, !.mode = "pop"]
                      /\ UNCHANGED stopper

\* Take one event.
SRecv ==
  /\ qevt # <<>>
  /\ s.mode = "pop" \/ Quiet(Head(qevt))
  /\ qevt' = Tail(qevt)
  /\ LET e == Head(qevt)
         t == e.tc
         sw1 == [s.sw EXCEPT ![t] = Append(@, e.k)]
     IN
     CASE e.ev = "stop" /\ (e.k = "load" \/ (e.k = "pause" /\ WorldRuns)) ->
            \* a load is continued at once; so is a pause that comes when the threads run
            /\ s' = [s EXCEPT !.sw = ContinueSw(sw1, {t})]
            /\ qcmd' = ContinueQ(qcmd, {t})
            /\ UNCHANGED <<stopper, th, sig, bud>>
       [] e.ev = "stop" /\ e.k = "pause" ->
            /\ s' = [s EXCEPT !.sw = sw1]
            /\ UNCHANGED <<qcmd, stopper, th, sig, bud>>
       [] e.ev = "stop" ->
            IF ServeNow(t)
              THEN /\ s' = [s EXCEPT !.sw = sw1, !.stops = Append(@, Stop(t, Len(sw1[t]))),
                                     !.sel = t, !.mode = "cmd"]
                   /\ stopper' = IF EvalBusy(s.busy) THEN stopper ELSE TRUE
                   /\ UNCHANGED <<qcmd, th, sig, bud>>
              ELSE /\ s' = [s EXCEPT !.sw = sw1, !.post = Append(@, [t |-> t, d |-> 0, k |-> "stop"])]
                   /\ UNCHANGED <<qcmd, stopper, th, sig, bud>>
       [] e.ev = "reply" ->
            \* the reply comes from the innermost wait: the last command sent to the thread
            LET b == Last(s.busy[t])
                busy1 == [s.busy EXCEPT ![t] = Front(@)]
            IN IF b.d = Len(s.stops)
                 THEN /\ s' = [s EXCEPT !.busy = busy1, !.sel = t, !.mode = "cmd"]
                      /\ stopper' = IF EvalBusy(busy1) THEN stopper ELSE TRUE
                      /\ UNCHANGED <<qcmd, th, sig, bud>>
                 ELSE \* kept until served: the thread waits for the stop that sent it, not as a pause
                      /\ s' = [s EXCEPT !.busy[t] = Append(Front(@), [b EXCEPT !.k = "replied"]),
                                        !.post = Append(@, [t |-> t, d |-> b.d, k |-> "reply"])]
                      /\ UNCHANGED <<qcmd, stopper, th, sig, bud>>
       [] e.ev = "end" ->
            \* forget the thread; its end answers each command it did not reply to
            LET late == SelectSeq(s.busy[t], LAMBDA b : b.k # "replied" /\ b.d # Len(s.stops))
                \* its stops deferred end; its replies kept are answers of an ended thread too: it cannot be selected
                post1 == SelectSeq(s.post, LAMBDA pd : ~(pd.t = t /\ pd.k = "stop"))
                s1 == [s EXCEPT !.sw[t] = <<>>, !.busy[t] = <<>>, !.gone = @ \cup {t},
                                !.post = [i \in 1..Len(post1) |-> IF post1[i].t = t THEN [post1[i] EXCEPT !.k = "end"] ELSE post1[i]]
                                         \o [i \in 1..Len(late) |-> [t |-> t, d |-> late[i].d, k |-> "end"]]]
            IN IF ~EndNow(t) /\ ~(s.mode = "cmd" /\ s.sel = t)
                 THEN s' = s1 /\ UNCHANGED <<qcmd, stopper, th, sig, bud>>
               \* the session waits for its reply, or it is selected at a prompt
               ELSE IF Last(s1.stops).t \in s1.gone
                 THEN \* the stop of that thread ends too
                      Leave([s1 EXCEPT !.stops = Front(@)], qcmd) /\ UNCHANGED <<th, sig, bud>>
               ELSE /\ s' = [s1 EXCEPT !.sel = Last(s1.stops).t, !.mode = "cmd"]
                    /\ stopper' = IF EvalBusy(s1.busy) THEN stopper ELSE TRUE
                    /\ UNCHANGED <<qcmd, th, sig, bud>>

\* continue: end the stop on top.
SContinue ==
  /\ s.mode = "cmd"
  /\ LET r == Last(s.stops)
         us == IF r.t \in s.gone THEN {} ELSE {r.t}
     IN Leave([s EXCEPT !.sw = ContinueSw(@, us), !.stops = Front(@)], ContinueQ(qcmd, us))
  /\ UNCHANGED <<th, qevt, sig, bud>>

\* eval: the other threads run while it does.
SEval ==
  /\ s.mode = "cmd" /\ bud.eval > 0 /\ Controllable(s.sel)
  /\ LET us == Paused(s.sw, s.busy) \ {s.sel} IN
     /\ s' = [s EXCEPT !.sw = ContinueSw(@, us), !.busy[s.sel] = Append(@, [k |-> "eval", d |-> Len(s.stops), lvl |-> Len(s.sw[s.sel])]),
                       !.mode = "pop"]
     /\ qcmd' = [ContinueQ(qcmd, us) EXCEPT ![s.sel] = Append(@, "eval")]
  /\ stopper' = FALSE
  /\ bud' = [bud EXCEPT !.eval = @ - 1]
  /\ UNCHANGED <<th, qevt, sig>>

SQuery ==
  /\ s.mode = "cmd" /\ bud.query > 0 /\ Controllable(s.sel)
  /\ s' = [s EXCEPT !.busy[s.sel] = Append(@, [k |-> "query", d |-> Len(s.stops), lvl |-> Len(s.sw[s.sel])]), !.mode = "pop"]
  /\ qcmd' = [qcmd EXCEPT ![s.sel] = Append(@, "query")]
  /\ bud' = [bud EXCEPT !.query = @ - 1]
  /\ UNCHANGED <<th, qevt, stopper, sig>>

SSwitch ==
  /\ s.mode = "cmd" /\ bud.switch > 0
  /\ \E t \in Threads \ {s.sel} : Controllable(t) /\ s' = [s EXCEPT !.sel = t]
  /\ bud' = [bud EXCEPT !.switch = @ - 1]
  /\ UNCHANGED <<th, qevt, qcmd, stopper, sig>>

\* An inspection runs the other threads too (an inspect may wait for them), but is no evaluation:
\* a stop of another thread meanwhile is deferred.  The thread runs it as a query.
SInspect ==
  /\ s.mode = "cmd" /\ bud.inspect > 0 /\ Controllable(s.sel)
  /\ LET us == Paused(s.sw, s.busy) \ {s.sel} IN
     /\ s' = [s EXCEPT !.sw = ContinueSw(@, us), !.busy[s.sel] = Append(@, [k |-> "inspect", d |-> Len(s.stops), lvl |-> Len(s.sw[s.sel])]),
                       !.mode = "pop"]
     /\ qcmd' = [ContinueQ(qcmd, us) EXCEPT ![s.sel] = Append(@, "query")]
  /\ stopper' = FALSE
  /\ bud' = [bud EXCEPT !.inspect = @ - 1]
  /\ UNCHANGED <<th, qevt, sig>>

\* An evaluation or an inspection that waits while a stop is deferred may wait for that thread (a lock it
\* holds).  After a while (any time here) it is marked; an inspection is taken as an evaluation then.
SCommandWaits ==
  /\ s.mode = "pop" /\ HasStop(s.post)
  /\ \E u \in Threads : \E i \in 1..Len(s.busy[u]) :
       /\ s.busy[u][i].k \in {"eval", "inspect"}
       /\ s' = [s EXCEPT !.busy[u][i].k = "evalw"]
  /\ UNCHANGED <<th, qevt, qcmd, stopper, sig, bud>>

\* A deferred stop is served in a command that waited.
SServeDeferred ==
  /\ s.mode = "pop" /\ s.stops # <<>> /\ HasStop(s.post)
  /\ \E u \in Threads : \E i \in 1..Len(s.busy[u]) : s.busy[u][i].k = "evalw"
  /\ LET i == FirstStop(s.post)
         u == s.post[i].t
     IN s' = [s EXCEPT !.stops = Append(@, Stop(u, Len(s.sw[u]))), !.post = Del(@, i), !.sel = u, !.mode = "cmd"]
  /\ UNCHANGED <<th, qevt, qcmd, stopper, sig, bud>>

SNext == SRecv \/ SContinue \/ SEval \/ SQuery \/ SInspect \/ SCommandWaits \/ SServeDeferred \/ SSwitch

-----------------------------------------------------------------------------
GoodEnd ==
  /\ s.mode = "pop" /\ s.stops = <<>> /\ s.post = <<>>
  /\ qevt = <<>> /\ sig = 0
  /\ \A t \in Threads : th[t].pc = "dead" \/ (th[t].pc = "run" /\ th[t].stack = <<>> /\ qcmd[t] = <<>>)

Done == GoodEnd /\ UNCHANGED vars

Next == (\E t \in Threads : TNext(t)) \/ SNext \/ RPause \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties *)

WaitDepth(t) == Len(SelectSeq(th[t].stack, LAMBDA f : f.kind = "wait"))

\* A thread outside any wait has no command queued.
\* (A command to a thread that ended before the session knew is lost; its end answers it.)
Alive(t) == th[t].pc # "dead"
NoCmdToRunner == \A t \in Threads : Alive(t) /\ WaitDepth(t) = 0 => qcmd[t] = <<>>

\* No more :continue is queued than the thread has waits.
ContinueBound == \A t \in Threads : Alive(t) => Count(qcmd[t], "continue") <= WaitDepth(t)

\* The session never counts more waits than a thread has.
ViewSound == \A t \in Threads : Alive(t) => Len(s.sw[t]) <= WaitDepth(t)

\* At a prompt, the selected thread can take commands, and the stop on top is its thread's innermost wait.
PromptOK ==
  s.mode = "cmd" =>
    /\ s.sel # NoThread /\ Controllable(s.sel)
    /\ s.stops # <<>>
    \* (the stop's thread may have ended meanwhile; continuing ends the stop)
    /\ Last(s.stops).t \notin s.gone => Last(s.stops).lvl = Len(s.sw[Last(s.stops).t])

\* The stopper is on only while a stop is served.
StopperOnlyInStop == stopper => s.stops # <<>>

\* Reachability checks (each should be violated): the model is not vacuous.
NotNested == Len(s.stops) < 2
NotDeferred == ~HasStop(s.post)
NotCommandWaits == ~ENABLED SCommandWaits
NotServeDeferred == ~ENABLED SServeDeferred
NotDeferredInInspect == ~(HasStop(s.post) /\ \E u \in Threads : \E i \in 1..Len(s.busy[u]) : s.busy[u][i].k = "inspect")
NotPend == ~(\E i \in 1..Len(s.post) : s.post[i].k # "stop")
NotSelPaused == ~(s.mode = "cmd" /\ s.sel # NoThread /\ s.sw[s.sel] # <<>> /\ Last(s.sw[s.sel]) = "pause")
NotSendWhileReplied == ~(\E t \in Threads : \E i \in 1..Len(s.busy[t]) : s.busy[t][i].k = "replied" /\ Last(s.busy[t]).k # "replied")
NotEvalAtPauseNested == ~(s.mode = "cmd" /\ \E t \in Threads : s.busy[t] # <<>> /\ Last(s.sw[t]) = "pause" /\ Last(s.busy[t]).lvl = Len(s.sw[t]))
NotEvalNested == ~(s.mode = "cmd" /\ EvalBusy(s.busy))
NotTrapStop == ~(\E t \in Threads : InSeq("trap", s.sw[t]))
NotPauseInHandler == ~(\E t \in Threads : \E i \in 1..Len(th[t].stack) : th[t].stack[i].kind = "handler" /\ i < Len(th[t].stack) /\ th[t].stack[i+1].k = "pause")
=============================================================================
