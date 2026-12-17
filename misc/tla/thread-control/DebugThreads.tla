---------------------------- MODULE DebugThreads ----------------------------
(***************************************************************************)
(* Thread control of ruby/debug at 69d7b46 (v1.12.0).                     *)
(* See state-table.md for the mapping of each action to the Ruby code.    *)
(*                                                                         *)
(* One step reads or writes shared state once.  Each thread keeps a stack *)
(* of frames; a frame is one nested wait (a stop, a pause, a reply), a    *)
(* trap handler, or the thread stopper's TracePoint block.                *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS Threads,    \* debuggee threads
          Main,       \* the thread that runs trap handlers
          NoThread,
          MaxStatus,  \* bound on StopStatus objects (a bound, not a code limit)
          NBp,        \* breakpoint hits or `debugger` calls
          NLoad,      \* script loads (wait_reply)
          NEval,      \* eval commands from the user
          NQuery,     \* commands answered with :result (with or without restart)
          NPause,     \* pause requests from the client (SIGURG)
          NUtrap,     \* user trap handlers that hit a breakpoint
          NSwitch,    \* thread switches
          AvoidF1,    \* switch only to a thread already blocked on its queue (hides finding F1)
          AvoidF2,    \* no switch to a thread under the top of the stop stack (hides finding F2)
          Fix2        \* plan 1 for F2: leaving a nested stop sends nothing to a selected thread still in the stack

VARIABLES th,      \* [Threads -> [pc, stack, mode, status, inH]]
          s,       \* the session thread's own state
          qevt,    \* @q_evt
          qcmd,    \* each thread's @q_cmd
          stObj,   \* StopStatus objects by id: [kind, handled, ev]
          nStatus,
          evals,   \* @evaluations: <<[tc, id, depth, fin]>>
          nEval,
          stopper, \* @thread_stopper enabled?
          sig,     \* SIGURG pending for Main
          bud,     \* remaining budgets
          err      \* first raise reached, or "none"

vars == <<th, s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>

-----------------------------------------------------------------------------
Last(q) == q[Len(q)]
Front(q) == SubSeq(q, 1, Len(q) - 1)
InSeq(x, q) == \E i \in 1..Len(q) : q[i] = x
Max(S) == CHOOSE x \in S : \A y \in S : x >= y
Min(S) == CHOOSE x \in S : \A y \in S : x <= y
RemoveAt(q, i) == SubSeq(q, 1, i - 1) \o SubSeq(q, i + 1, Len(q))

NoCmd == [k |-> "none", sid |-> 0]
Cmd(k) == [k |-> k, sid |-> 0]
Evt(t, e) == [tc |-> t, ev |-> e]
Frame(kind, outer, ret, inTP) ==
  [kind |-> kind, outer |-> outer, ret |-> ret, inTP |-> inTP, ev |-> 0, cmd |-> NoCmd]

Running(es) == SelectSeq(es, LAMBDA e : ~e.fin)
NoEval == [tc |-> NoThread, id |-> 0, depth |-> 0, fin |-> TRUE]

\* Session#current_evaluation
CurEval == LET r == Running(evals) IN IF r = <<>> THEN 0 ELSE Last(r).id

LastEvalOf(t) ==
  LET r == SelectSeq(Running(evals), LAMBDA e : e.tc = t)
  IN IF r = <<>> THEN NoEval ELSE Last(r)

\* Session#evaluating?
Evaluating(t) ==
  LET e == LastEvalOf(t)
  IN e.id # 0 /\ ~InSeq(t, SubSeq(s.stack, e.depth + 1, Len(s.stack)))

St(t) == th[t].status
PauseUnhandled(t) ==
  St(t) # 0 /\ stObj[St(t)].kind = "pause" /\ ~stObj[St(t)].handled

\* Session#stopped_thread_client?
StoppedTC(t) == ~Evaluating(t) /\ (t = s.tc \/ InSeq(t, s.stack) \/ PauseUnhandled(t))

\* Session#stopped_in_evaluation?
StoppedInEval(t) ==
  /\ St(t) # 0
  /\ stObj[St(t)].ev # 0
  /\ \E i \in 1..Len(evals) : evals[i].id = stObj[St(t)].ev /\ ~evals[i].fin

SetHandled(t) ==
  IF St(t) # 0 THEN [stObj EXCEPT ![St(t)].handled = TRUE] ELSE stObj

-----------------------------------------------------------------------------
Init ==
  /\ th = [t \in Threads |-> [pc |-> "run", stack |-> <<>>, mode |-> "running",
                               status |-> 0, inH |-> FALSE]]
  /\ s = [pc |-> "pop", stack |-> <<>>, tc |-> NoThread,
          deferS |-> <<>>, deferR |-> <<>>, after |-> "none",
          todo |-> {}, served |-> NoThread, evt |-> Evt(NoThread, "none")]
  /\ qevt = <<>>
  /\ qcmd = [t \in Threads |-> <<>>]
  /\ stObj = [i \in 1..MaxStatus |-> [kind |-> "none", handled |-> FALSE, ev |-> 0]]
  /\ nStatus = 0
  /\ evals = <<>>
  /\ nEval = 0
  /\ stopper = FALSE
  /\ sig = 0
  /\ bud = [bp |-> NBp, load |-> NLoad, eval |-> NEval, query |-> NQuery,
            pause |-> NPause, utrap |-> NUtrap, switch |-> NSwitch]
  /\ err = "none"

Raise(cond, msg) == err' = IF err = "none" /\ cond THEN msg ELSE err

-----------------------------------------------------------------------------
(* Debuggee threads *)

Pc(t) == th[t].pc
Top(t) == th[t].stack[Len(th[t].stack)]
UserPc(t) == Pc(t) \in {"run", "eval"}

\* push a frame and jump
Call(t, f, pc) == [th EXCEPT ![t].stack = Append(@, f), ![t].pc = pc]
Goto(t, pc) == [th EXCEPT ![t].pc = pc]
WithMode(t, m, pc) == [th EXCEPT ![t].mode = m, ![t].pc = pc]

\* set_mode :running raises unless waiting
ToRunning(t, pc) ==
  /\ th' = WithMode(t, "running", pc)
  /\ Raise(th[t].mode # "waiting", "set_mode(:running) while running")

TUnchanged == UNCHANGED <<s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>

\* A breakpoint in user code.  `debugger` sets a oneshot line breakpoint (session.rb:2976-2990),
\* so it also stops in a TracePoint block.
BpHit(t) ==
  /\ UserPc(t) /\ bud.bp > 0
  /\ th' = Call(t, Frame("suspend", St(t), Pc(t), TRUE), "su_eval")
  /\ bud' = [bud EXCEPT !.bp = @ - 1]
  /\ UNCHANGED <<s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, err>>

Load(t) ==
  /\ UserPc(t) /\ bud.load > 0
  /\ th' = Call(t, Frame("reply", St(t), Pc(t), TRUE), "re_status")
  /\ bud' = [bud EXCEPT !.load = @ - 1]
  /\ UNCHANGED <<s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, err>>

\* The evaluated code ends.
EvDone(t) == Pc(t) = "eval" /\ th' = Goto(t, "ev_fin") /\ TUnchanged

\* Where a :line event can fire: user code, and debugger code not run in a TracePoint block.
LinePcs == {"su_eval", "su_status", "w_disp", "q_send", "ev_fin", "ev_send",
            "h_trap", "h_user", "ret"}
LineOK(t) == UserPc(t) \/ (Pc(t) \in LinePcs /\ ~Top(t).inTP)

\* The thread stopper's block (session.rb:1875-1891)
Line(t) ==
  /\ stopper /\ LineOK(t)
  /\ th' = Call(t, Frame("stopper", St(t), Pc(t), TRUE), "st_insub")
  /\ TUnchanged

StInsub(t) == Pc(t) = "st_insub" /\ th' = Goto(t, IF s.stack # <<>> THEN "st_run" ELSE "ret") /\ TUnchanged
StRun(t) == Pc(t) = "st_run" /\ th' = Goto(t, IF th[t].mode = "running" THEN "st_tc" ELSE "ret") /\ TUnchanged
StTc(t) ==
  /\ Pc(t) = "st_tc"
  /\ th' = IF s.tc # t THEN Call(t, Frame("pause", St(t), "ret", TRUE), "pa_status")
                       ELSE Goto(t, "ret")
  /\ TUnchanged

NewStatus(t, kind, ev, pc) ==
  /\ nStatus' = nStatus + 1
  /\ stObj' = IF nStatus < MaxStatus
                THEN [stObj EXCEPT ![nStatus + 1] = [kind |-> kind, handled |-> FALSE, ev |-> ev]]
                ELSE stObj
  /\ th' = [th EXCEPT ![t].status = nStatus + 1, ![t].pc = pc]
  /\ Raise(nStatus >= MaxStatus, "model bound MaxStatus reached")

\* ThreadClient#suspend (not :pause)
SuEval(t) ==
  /\ Pc(t) = "su_eval"
  /\ th' = [th EXCEPT ![t].stack[Len(th[t].stack)].ev = CurEval, ![t].pc = "su_status"]
  /\ TUnchanged
SuStatus(t) ==
  /\ Pc(t) = "su_status"
  /\ NewStatus(t, "suspend", Top(t).ev, "su_mode")
  /\ UNCHANGED <<s, qevt, qcmd, evals, nEval, stopper, sig, bud>>
SuMode(t) == Pc(t) = "su_mode" /\ th' = WithMode(t, "waiting", "su_send") /\ TUnchanged
SuSend(t) ==
  /\ Pc(t) = "su_send"
  /\ qevt' = Append(qevt, Evt(t, "suspend"))
  /\ th' = Goto(t, "w_check")
  /\ UNCHANGED <<s, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>

\* ThreadClient#suspend(:pause)
PaStatus(t) ==
  /\ Pc(t) = "pa_status"
  /\ NewStatus(t, "pause", 0, "pa_mode")
  /\ UNCHANGED <<s, qevt, qcmd, evals, nEval, stopper, sig, bud>>
PaMode(t) == Pc(t) = "pa_mode" /\ th' = WithMode(t, "waiting", "pa_check") /\ TUnchanged
PaCheck(t) ==
  /\ Pc(t) = "pa_check"
  /\ IF stopper
       THEN th' = Goto(t, "w_check") /\ UNCHANGED err
       ELSE ToRunning(t, "ret")
  /\ UNCHANGED <<s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud>>

\* ThreadClient#wait_reply
ReStatus(t) ==
  /\ Pc(t) = "re_status"
  /\ th' = [th EXCEPT ![t].status = 0, ![t].pc = "re_mode"]
  /\ TUnchanged
ReMode(t) == Pc(t) = "re_mode" /\ th' = WithMode(t, "waiting", "re_send") /\ TUnchanged
ReSend(t) ==
  /\ Pc(t) = "re_send"
  /\ qevt' = Append(qevt, Evt(t, "load"))
  /\ th' = Goto(t, "w_check")
  /\ UNCHANGED <<s, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>

\* ThreadClient#wait_next_action_
WCheck(t) ==
  /\ Pc(t) = "w_check"
  /\ th' = Goto(t, "w_set")
  /\ Raise(th[t].mode # "waiting", "wait_next_action while running")
  /\ UNCHANGED <<s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud>>
WSet(t) == Pc(t) = "w_set" /\ th' = WithMode(t, "waiting", "w_pop") /\ TUnchanged
WPop(t) ==
  /\ Pc(t) = "w_pop" /\ qcmd[t] # <<>>
  /\ th' = [th EXCEPT ![t].stack[Len(th[t].stack)].cmd = Head(qcmd[t]), ![t].pc = "w_run"]
  /\ qcmd' = [qcmd EXCEPT ![t] = Tail(@)]
  /\ UNCHANGED <<s, qevt, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>
WRun(t) ==
  /\ Pc(t) = "w_run"
  /\ ToRunning(t, "w_disp")
  /\ UNCHANGED <<s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud>>
WDisp(t) ==
  /\ Pc(t) = "w_disp"
  /\ LET c == Top(t).cmd IN
       th' = Goto(t, CASE c.k = "continue" -> "ret"
                       [] c.k = "resume"   -> IF c.sid = St(t) THEN "ret" ELSE "w_set"
                       [] c.k = "eval"     -> "eval"
                       [] c.k = "query"    -> "q_send")
  /\ TUnchanged
QSend(t) ==
  /\ Pc(t) = "q_send"
  /\ qevt' = Append(qevt, Evt(t, "result"))
  /\ th' = Goto(t, "w_set")
  /\ UNCHANGED <<s, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>
EvFin(t) ==   \* Session#evaluation_finished
  /\ Pc(t) = "ev_fin"
  /\ LET idx == {i \in 1..Len(evals) : ~evals[i].fin /\ evals[i].tc = t}
     IN evals' = IF idx = {} THEN evals ELSE [evals EXCEPT ![Max(idx)].fin = TRUE]
  /\ th' = Goto(t, "ev_send")
  /\ UNCHANGED <<s, qevt, qcmd, stObj, nStatus, nEval, stopper, sig, bud, err>>
EvSend(t) ==
  /\ Pc(t) = "ev_send"
  /\ qevt' = Append(qevt, Evt(t, "result"))
  /\ th' = Goto(t, "w_set")
  /\ UNCHANGED <<s, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>

\* The ensure clauses: restore @stop_status and return.
Ret(t) ==
  /\ Pc(t) = "ret"
  /\ LET f == Top(t) IN
       th' = [th EXCEPT ![t].status = f.outer, ![t].stack = Front(@), ![t].pc = f.ret,
                        ![t].inH = IF f.kind = "handler" THEN FALSE ELSE @]
  /\ TUnchanged

\* Whether the thread runs in a TracePoint block, where no TracePoint fires.
\* An eval runs with TracePoint.allow_reentry.
CtxInTP(t) == ~UserPc(t) /\ th[t].stack # <<>> /\ Top(t).inTP

\* A trap handler interrupts Main at any step and runs in the context it interrupted:
\* a breakpoint in a handler run while Main waits at a breakpoint does not fire (observed on
\* rdbg 1.12.0, see README.md, Corrections).  Handlers do not nest.
SigTrap(t) ==
  /\ t = Main /\ ~th[t].inH /\ sig > 0
  /\ th' = [Call(t, Frame("handler", St(t), Pc(t), CtxInTP(t)), "h_trap") EXCEPT ![t].inH = TRUE]
  /\ sig' = sig - 1
  /\ UNCHANGED <<s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, bud, err>>
SigUser(t) ==
  /\ t = Main /\ ~th[t].inH /\ bud.utrap > 0
  /\ th' = [Call(t, Frame("handler", St(t), Pc(t), CtxInTP(t)), "h_user") EXCEPT ![t].inH = TRUE]
  /\ bud' = [bud EXCEPT !.utrap = @ - 1]
  /\ UNCHANGED <<s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, err>>
\* ThreadClient#on_trap
HTrap(t) ==
  /\ Pc(t) = "h_trap"
  /\ th' = IF th[t].mode = "waiting" THEN Goto(t, "ret")
           ELSE Call(t, Frame("suspend", St(t), "ret", Top(t).inTP), "su_eval")
  /\ TUnchanged
\* The user's handler runs into a breakpoint: the stop is in that breakpoint's TracePoint block.
HUser(t) ==
  /\ Pc(t) = "h_user"
  /\ th' = IF Top(t).inTP THEN Goto(t, "ret")
           ELSE Call(t, Frame("suspend", St(t), "ret", TRUE), "su_eval")
  /\ TUnchanged

TNext(t) ==
  \/ BpHit(t) \/ Load(t) \/ EvDone(t) \/ Line(t)
  \/ StInsub(t) \/ StRun(t) \/ StTc(t)
  \/ SuEval(t) \/ SuStatus(t) \/ SuMode(t) \/ SuSend(t)
  \/ PaStatus(t) \/ PaMode(t) \/ PaCheck(t)
  \/ ReStatus(t) \/ ReMode(t) \/ ReSend(t)
  \/ WCheck(t) \/ WSet(t) \/ WPop(t) \/ WRun(t) \/ WDisp(t) \/ QSend(t)
  \/ EvFin(t) \/ EvSend(t) \/ Ret(t)
  \/ SigTrap(t) \/ SigUser(t) \/ HTrap(t) \/ HUser(t)

-----------------------------------------------------------------------------
(* The client's reader thread: a DAP pause sends SIGURG. *)
RPause ==
  /\ bud.pause > 0
  /\ sig' = sig + 1
  /\ bud' = [bud EXCEPT !.pause = @ - 1]
  /\ UNCHANGED <<th, s, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, err>>

-----------------------------------------------------------------------------
(* The session thread *)

SPc(pc) == [s EXCEPT !.pc = pc]
SUnchanged == UNCHANGED <<th, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>
LastS == Last(s.stack)
Send(t, c) == [qcmd EXCEPT ![t] = Append(@, c)]

\* Session#pop_event
SPop ==
  /\ s.pc = "pop"
  /\ LET idx == IF s.stack = <<>> THEN {} ELSE {i \in 1..Len(s.deferR) : s.deferR[i].tc = LastS}
     IN IF idx # {}
          THEN /\ s' = [s EXCEPT !.evt = s.deferR[Min(idx)], !.deferR = RemoveAt(@, Min(idx)), !.pc = "proc"]
               /\ UNCHANGED qevt
        ELSE IF s.stack = <<>> /\ s.deferS # <<>>
          THEN /\ s' = [s EXCEPT !.evt = Head(s.deferS), !.deferS = Tail(@), !.pc = "proc"]
               /\ UNCHANGED qevt
        ELSE /\ qevt # <<>>
             /\ s' = [s EXCEPT !.evt = Head(qevt), !.pc = "proc"]
             /\ qevt' = Tail(qevt)
  /\ UNCHANGED <<th, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>

\* Session#process_event, first part
SProc ==
  /\ s.pc = "proc"
  /\ LET e == s.evt IN
     CASE e.ev = "suspend" ->
            IF s.stack # <<>> /\ LastS # e.tc /\ s.tc # e.tc /\ ~StoppedInEval(e.tc)
              THEN /\ s' = [s EXCEPT !.deferS = Append(@, e), !.pc = "pop"]
                   /\ UNCHANGED <<qcmd, stObj>>
              ELSE /\ s' = SPc("su_tc")
                   /\ stObj' = SetHandled(e.tc)
                   /\ UNCHANGED qcmd
       [] e.ev = "result" ->
            IF InSeq(e.tc, s.stack) /\ LastS # e.tc /\ s.tc # e.tc
              THEN /\ s' = [s EXCEPT !.deferR = Append(@, e), !.pc = "pop"]
                   /\ UNCHANGED <<qcmd, stObj>>
              ELSE /\ s' = [s EXCEPT !.tc = e.tc, !.pc = "res2"]
                   /\ UNCHANGED <<qcmd, stObj>>
       [] e.ev = "load" ->
            /\ qcmd' = Send(e.tc, Cmd("continue"))
            /\ s' = SPc("pop")
            /\ UNCHANGED stObj
  /\ UNCHANGED <<th, qevt, nStatus, evals, nEval, stopper, sig, bud, err>>

OtherThreads == Threads \ {s.tc}

SSuTc == s.pc = "su_tc" /\ s' = [s EXCEPT !.tc = s.evt.tc, !.pc = "enter"] /\ SUnchanged

\* enter_subsession: stop_all_threads on the first level, then push
SEnter ==
  /\ s.pc = "enter"
  /\ stopper' = IF s.stack = <<>> THEN stopper \/ OtherThreads # {} ELSE stopper
  /\ s' = SPc("enter2")
  /\ UNCHANGED <<th, qevt, qcmd, stObj, nStatus, evals, nEval, sig, bud, err>>
SEnter2 == s.pc = "enter2" /\ s' = [s EXCEPT !.stack = Append(@, s.tc), !.pc = "cmd"] /\ SUnchanged

\* the :result branch: stop_all_threads
SRes2 ==
  /\ s.pc = "res2"
  /\ Raise(s.stack = <<>>, "[BUG] not in subsession")
  /\ stopper' = (stopper \/ OtherThreads # {})
  /\ s' = SPc("cmd")
  /\ UNCHANGED <<th, qevt, qcmd, stObj, nStatus, evals, nEval, sig, bud>>

\* The user's commands
SContinue == s.pc = "cmd" /\ s' = SPc("lv1") /\ SUnchanged
SEval ==
  /\ s.pc = "cmd" /\ bud.eval > 0
  /\ evals' = Append(Running(evals), [tc |-> s.tc, id |-> nEval + 1, depth |-> Len(s.stack), fin |-> FALSE])
  /\ nEval' = nEval + 1
  /\ s' = [s EXCEPT !.after = "send_eval", !.pc = "rst"]
  /\ bud' = [bud EXCEPT !.eval = @ - 1]
  /\ UNCHANGED <<th, qevt, qcmd, stObj, nStatus, stopper, sig, err>>
SQuery ==
  /\ s.pc = "cmd" /\ bud.query > 0
  /\ qcmd' = Send(s.tc, Cmd("query"))
  /\ s' = SPc("pop")
  /\ bud' = [bud EXCEPT !.query = @ - 1]
  /\ UNCHANGED <<th, qevt, stObj, nStatus, evals, nEval, stopper, sig, err>>
SQueryR ==
  /\ s.pc = "cmd" /\ bud.query > 0
  /\ s' = [s EXCEPT !.after = "send_query", !.pc = "rst"]
  /\ bud' = [bud EXCEPT !.query = @ - 1]
  /\ UNCHANGED <<th, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, err>>
SSwitch ==
  /\ s.pc = "cmd" /\ bud.switch > 0
  /\ \E t \in OtherThreads :
       /\ StoppedTC(t)
       /\ AvoidF1 => th[t].pc = "w_pop"
       /\ AvoidF2 => ~InSeq(t, Front(s.stack))
       /\ s' = [s EXCEPT !.tc = t]
  /\ bud' = [bud EXCEPT !.switch = @ - 1]
  /\ UNCHANGED <<th, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, err>>

\* restart_all_threads
SRst ==
  /\ s.pc = "rst"
  /\ stopper' = FALSE
  /\ s' = [s EXCEPT !.todo = OtherThreads, !.pc = "rst_loop"]
  /\ UNCHANGED <<th, qevt, qcmd, stObj, nStatus, evals, nEval, sig, bud, err>>
SRstLoop ==
  /\ s.pc = "rst_loop"
  /\ IF s.todo = {}
       THEN /\ s' = SPc(s.after)
            /\ UNCHANGED <<qcmd, stObj>>
       ELSE \E t \in s.todo :   \* ThreadClient#resume_pause
              /\ s' = [s EXCEPT !.todo = @ \ {t}]
              /\ IF PauseUnhandled(t)
                   THEN /\ stObj' = [stObj EXCEPT ![St(t)].handled = TRUE]
                        /\ qcmd' = Send(t, [k |-> "resume", sid |-> St(t)])
                   ELSE UNCHANGED <<qcmd, stObj>>
  /\ UNCHANGED <<th, qevt, nStatus, evals, nEval, stopper, sig, bud, err>>

SSendEval ==
  /\ s.pc = "send_eval"
  /\ qcmd' = Send(s.tc, Cmd("eval"))
  /\ s' = SPc("pop")
  /\ UNCHANGED <<th, qevt, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>
SSendQuery ==
  /\ s.pc = "send_query"
  /\ qcmd' = Send(s.tc, Cmd("query"))
  /\ s' = SPc("pop")
  /\ UNCHANGED <<th, qevt, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>

\* leave_subsession
SLv1 ==
  /\ s.pc = "lv1"
  /\ Raise(s.stack = <<>>, "[BUG] leave_subsession: not entered")
  /\ s' = IF s.stack = <<>> THEN s
          ELSE [s EXCEPT !.served = LastS, !.stack = Front(@), !.after = "lv3", !.pc = "rst"]
  /\ UNCHANGED <<th, qevt, qcmd, stObj, nStatus, evals, nEval, stopper, sig, bud>>
SLv3 ==
  /\ s.pc = "lv3"
  /\ qcmd' = IF s.served # s.tc THEN Send(s.served, Cmd("continue")) ELSE qcmd
  /\ s' = SPc("lv4")
  /\ UNCHANGED <<th, qevt, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>
\* Fix2: the selected thread waits at an enclosing stop, which goes on.
OuterSelected == Fix2 /\ s.tc # s.served /\ InSeq(s.tc, s.stack)
SLv4 ==
  /\ s.pc = "lv4"
  /\ IF OuterSelected
       THEN /\ s' = SPc("lv6")
            /\ UNCHANGED stObj
       ELSE /\ stObj' = SetHandled(s.tc)
            /\ s' = SPc("lv5")
  /\ UNCHANGED <<th, qevt, qcmd, nStatus, evals, nEval, stopper, sig, bud, err>>
SLv5 ==
  /\ s.pc = "lv5"
  /\ qcmd' = Send(s.tc, Cmd("continue"))
  /\ s' = SPc("lv6")
  /\ UNCHANGED <<th, qevt, stObj, nStatus, evals, nEval, stopper, sig, bud, err>>
SLv6 == s.pc = "lv6" /\ s' = [s EXCEPT !.tc = NoThread, !.pc = "pop"] /\ SUnchanged

SNext ==
  \/ SPop \/ SProc \/ SSuTc \/ SEnter \/ SEnter2 \/ SRes2
  \/ SContinue \/ SEval \/ SQuery \/ SQueryR \/ SSwitch
  \/ SRst \/ SRstLoop \/ SSendEval \/ SSendQuery
  \/ SLv1 \/ SLv3 \/ SLv4 \/ SLv5 \/ SLv6

-----------------------------------------------------------------------------
\* Everything settled: no thread waits, nothing queued but stale resumes.
GoodEnd ==
  /\ s.pc = "pop" /\ s.stack = <<>> /\ qevt = <<>>
  /\ s.deferS = <<>> /\ s.deferR = <<>>
  /\ \A t \in Threads :
       /\ th[t].pc = "run" /\ th[t].stack = <<>>
       /\ \A i \in 1..Len(qcmd[t]) : qcmd[t][i].k = "resume"

Done == GoodEnd /\ UNCHANGED vars

Next == (\E t \in Threads : TNext(t)) \/ SNext \/ RPause \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties *)

\* No raise in the debugger's own checks.
NoError == err = "none"

\* P1: no more :continue is queued than the thread has nested waits.
\* (An earlier version allowed at most one per thread; that was wrong, see README.md, Corrections.)
WaitDepth(t) == Len(SelectSeq(th[t].stack, LAMBDA f : f.kind \in {"suspend", "pause", "reply"}))
OneContinue ==
  \A t \in Threads : Len(SelectSeq(qcmd[t], LAMBDA c : c.k = "continue")) <= WaitDepth(t)

\* P1/P3: a thread outside any wait is sent no command but a (stale) resume.
NoCmdToRunner ==
  \A t \in Threads :
    th[t].stack = <<>> => \A i \in 1..Len(qcmd[t]) : qcmd[t][i].k = "resume"

\* P4: the stopper is off whenever the session waits outside a subsession.
StopperOnlyInSub == (s.pc = "pop" /\ s.stack = <<>>) => ~stopper

\* P6: a thread blocked on its queue says it is waiting.
ModeMatches ==
  \A t \in Threads : th[t].pc = "w_pop" => th[t].mode = "waiting"
=============================================================================
