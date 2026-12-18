------------------------------ MODULE DapServer ------------------------------
(***************************************************************************)
(* The DAP server of ruby/debug: a client, the reader thread (UI_DAP)     *)
(* and the session thread.                                                 *)
(*                                                                         *)
(* The reader takes each request from the socket in order.  It answers     *)
(* some itself (pause, configurationDone) and queues the rest to @q_msg,  *)
(* which the session reads only at a prompt.  It decides by the session's *)
(* state (in_subsession?, subsession_id, serving_thread_client), which    *)
(* the session can change meanwhile: a read and the action on it are two  *)
(* steps.  Responses and events of both threads go out in one order (the  *)
(* send lock).                                                             *)
(*                                                                         *)
(* The debuggee is abstract: while it runs it may stop (a breakpoint, a    *)
(* step, the pending SIGURG); an evaluation may stop again (a nested       *)
(* stop).  The thread control under it is ../thread-actors/.               *)
(*                                                                         *)
(* A frame or variable reference names a stop; the server keeps them      *)
(* valid until the outermost stop ends (DAPReferences#invalidate_stop),   *)
(* modelled by the generation gen.                                         *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS NStop,    \* breakpoint stops of the running program
          NNest,    \* stops in an evaluation (nested)
          NCont,    \* continue requests
          NNext,    \* next requests
          NEval,    \* evaluate requests (with a frameId)
          NScopes,  \* scopes/variables requests (with a reference)
          NPause,   \* pause requests
          NEnd,     \* the selected thread ends while its prompt waits
          Pipeline, \* the client may send a request before the previous ones are answered
          ConfLate  \* configurationDone may follow other requests (else it is the first)

VARIABLES cl,     \* the client
          net,    \* requests on the socket, to the reader
          out,    \* responses and events, to the client
          rd,     \* the reader thread
          q,      \* @q_msg
          ss,     \* the session
          sig,    \* a SIGURG sent by pause and not yet taken
          bud,    \* remaining budgets
          bad     \* what went wrong (history)

vars == <<cl, net, out, rd, q, ss, sig, bud, bad>>

NoRef == [sid |-> 0, gen |-> 0]
Req(id, k, sid, ref) == [id |-> id, k |-> k, sid |-> sid, ref |-> ref, tag |-> 0]
Resp(r, ok) == [t |-> "resp", id |-> r.id, k |-> r.k, ok |-> ok, sid |-> 0, gen |-> 0]
Stopped(sid, gen) == [t |-> "stopped", id |-> 0, k |-> "", ok |-> TRUE, sid |-> sid, gen |-> gen]
Last(sq) == sq[Len(sq)]
Front(sq) == SubSeq(sq, 1, Len(sq) - 1)

Init ==
  \* seen: the stop of the last stopped event, 0 once a continue or next is answered.
  \* ctl: a continue or next sent at seen.
  \* fresh: a stopped event came after the last request sent.
  /\ cl = [seen |-> 0, ref |-> NoRef, pending |-> {}, nid |-> 1, ctl |-> FALSE, conf |-> FALSE, fresh |-> FALSE]
  /\ net = <<>>
  /\ out = <<>>
  /\ rd = [st |-> "idle", req |-> Req(0, "", 0, NoRef), top |-> 0]
  /\ q = <<>>
  \* stack: the stops served, nested (subsession ids); evals: the evaluation running at each stop
  \* (an id per stop below the top); subid: the last subsession id; nl: a nested stop ended (stop_resumed).
  /\ ss = [stack |-> <<>>, evals |-> <<>>, subid |-> 0, gen |-> 1, nl |-> FALSE, step |-> FALSE]
  \* The reader pauses the program once a client connects (@need_pause_at_first).
  /\ sig = TRUE
  /\ bud = [stop |-> NStop, nest |-> NNest, cont |-> NCont, next |-> NNext, eval |-> NEval,
            scopes |-> NScopes, pause |-> NPause, end |-> NEnd]
  /\ bad = {}

Running == ss.stack = <<>>
AtPrompt == ss.stack # <<>> /\ Len(ss.evals) < Len(ss.stack)
Evaluating == ss.stack # <<>> /\ Len(ss.evals) = Len(ss.stack)
TopSid == IF Running THEN 0 ELSE Last(ss.stack)

-----------------------------------------------------------------------------
(* Client: sends requests that are valid by what it has seen.             *)

\* Without Pipeline the client waits for its responses, unless a stop came meanwhile (a nested stop
\* in an evaluation it waits for).
CanSend == Pipeline \/ cl.pending = {} \/ cl.fresh

Send(k, ref) ==
  /\ net' = Append(net, Req(cl.nid, k, cl.seen, ref))
  /\ cl' = [cl EXCEPT !.nid = @ + 1, !.pending = @ \cup {cl.nid}, !.fresh = FALSE,
                      !.ctl = (@ \/ k \in {"cont", "next"})]
  /\ bud' = [bud EXCEPT ![k] = @ - 1]

CConf ==
  /\ ~cl.conf /\ (ConfLate \/ cl.nid = 1)
  /\ net' = Append(net, Req(cl.nid, "conf", cl.seen, NoRef))
  /\ cl' = [cl EXCEPT !.nid = @ + 1, !.pending = @ \cup {cl.nid}, !.conf = TRUE]
  /\ UNCHANGED <<out, rd, q, ss, sig, bud, bad>>

CStopped(k) ==
  /\ (cl.conf \/ ConfLate) /\ cl.seen # 0 /\ ~cl.ctl /\ CanSend /\ bud[k] > 0
  /\ Send(k, IF k \in {"eval", "scopes"} THEN cl.ref ELSE NoRef)
  /\ UNCHANGED <<out, rd, q, ss, sig, bad>>

CPause ==
  /\ cl.conf /\ cl.seen = 0 /\ CanSend /\ bud.pause > 0
  /\ Send("pause", NoRef)
  /\ UNCHANGED <<out, rd, q, ss, sig, bad>>

CRecv ==
  /\ out # <<>>
  /\ LET m == Head(out) IN
       /\ out' = Tail(out)
       /\ IF m.t = "stopped"
            THEN cl' = [cl EXCEPT !.seen = m.sid, !.ref = [sid |-> m.sid, gen |-> m.gen], !.ctl = FALSE,
                               !.fresh = TRUE]
          ELSE IF m.k \in {"cont", "next"} /\ m.ok
            THEN cl' = [cl EXCEPT !.pending = @ \ {m.id}, !.seen = 0, !.ref = NoRef, !.ctl = FALSE]
          ELSE IF m.k \in {"cont", "next"}
            THEN cl' = [cl EXCEPT !.pending = @ \ {m.id}, !.ctl = FALSE]
          ELSE cl' = [cl EXCEPT !.pending = @ \ {m.id}]
  /\ UNCHANGED <<net, rd, q, ss, sig, bud, bad>>

-----------------------------------------------------------------------------
(* Reader thread (UI_DAP#process_request).                                *)

RdRecv ==
  /\ rd.st = "idle" /\ net # <<>>
  /\ LET r == Head(net) IN
       /\ net' = Tail(net)
       /\ CASE r.k = "pause" ->
                 \* send_response, then SIGURG (@trap_pending)
                 /\ out' = Append(out, Resp(r, TRUE))
                 /\ sig' = TRUE
                 /\ UNCHANGED <<rd, q>>
            [] r.k = "conf" ->
                 \* send_response, then SESSION.serving_thread_client
                 /\ out' = Append(out, Resp(r, TRUE))
                 /\ rd' = [st |-> "conf", req |-> r, top |-> TopSid]
                 /\ UNCHANGED <<q, sig>>
            [] r.k = "cont" ->
                 \* subsession_id, then in_subsession?: one read here
                 /\ rd' = [st |-> "cont", req |-> [r EXCEPT !.tag = ss.subid], top |-> TopSid]
                 /\ UNCHANGED <<out, q, sig>>
            [] r.k = "next" ->
                 /\ rd' = [st |-> "next", req |-> r, top |-> TopSid]
                 /\ UNCHANGED <<out, q, sig>>
            [] r.k \in {"eval", "scopes"} ->
                 /\ q' = Append(q, r)
                 /\ UNCHANGED <<out, rd, sig>>
  /\ UNCHANGED <<cl, ss, bud, bad>>

RdAct ==
  /\ rd.st # "idle"
  /\ rd' = [rd EXCEPT !.st = "idle"]
  /\ CASE rd.st = "conf" ->
            \* send_event 'stopped' for the stop it read
            /\ IF rd.top # 0
                 THEN /\ out' = Append(out, Stopped(rd.top, ss.gen))
                      /\ bad' = IF rd.top # TopSid THEN bad \cup {"StaleStoppedEvent"} ELSE bad
                 ELSE UNCHANGED <<out, bad>>
            /\ UNCHANGED q
       [] rd.st \in {"cont", "next"} ->
            /\ IF rd.top = 0
                 THEN /\ out' = Append(out, Resp(rd.req, FALSE))  \* notStopped
                      /\ UNCHANGED q
                 ELSE /\ q' = Append(q, rd.req)
                      /\ UNCHANGED out
            /\ UNCHANGED bad
  /\ UNCHANGED <<cl, net, ss, sig, bud>>

-----------------------------------------------------------------------------
(* Session thread.                                                         *)

\* enter_subsession and the stopped event
Enter(new) ==
  /\ ss' = [ss EXCEPT !.stack = Append(@, ss.subid + 1), !.subid = @ + 1, !.nl = FALSE, !.step = FALSE]
  /\ out' = Append(out, Stopped(ss.subid + 1, ss.gen))

\* leave_subsession: the outermost stop ends the references (invalidate_stop)
LeaveSS(sv, step) ==
  IF Len(sv.stack) = 1
    THEN [sv EXCEPT !.stack = <<>>, !.gen = @ + 1, !.step = step]
    ELSE [sv EXCEPT !.stack = Front(@), !.nl = TRUE]

BpStop ==
  /\ Running /\ bud.stop > 0
  /\ Enter(0)
  /\ bud' = [bud EXCEPT !.stop = @ - 1]
  /\ UNCHANGED <<cl, net, rd, q, sig, bad>>

StepStop ==
  /\ Running /\ ss.step
  /\ Enter(0)
  /\ UNCHANGED <<cl, net, rd, q, sig, bud, bad>>

\* The SIGURG trap stops the program, or a stop in an evaluation (served in it).
SigStop ==
  /\ sig /\ (Running \/ Evaluating)
  /\ sig' = FALSE
  /\ Enter(0)
  /\ UNCHANGED <<cl, net, rd, q, bud, bad>>

\* At a prompt the pause is not needed: the session continues it.
SigAtPrompt ==
  /\ sig /\ AtPrompt
  /\ sig' = FALSE
  /\ UNCHANGED <<cl, net, out, rd, q, ss, bud, bad>>

NestStop ==
  /\ Evaluating /\ bud.nest > 0
  /\ Enter(0)
  /\ bud' = [bud EXCEPT !.nest = @ - 1]
  /\ UNCHANGED <<cl, net, rd, q, sig, bad>>

\* The evaluation at the top stop ends: its response, then stop_resumed if a nested stop ended.
EvalDone ==
  /\ Evaluating
  /\ LET r == Last(ss.evals) IN
       /\ out' = IF ss.nl THEN out \o << Resp(r, TRUE), Stopped(TopSid, ss.gen) >>
                          ELSE Append(out, Resp(r, TRUE))
  /\ ss' = [ss EXCEPT !.evals = Front(@), !.nl = FALSE]
  /\ UNCHANGED <<cl, net, rd, q, sig, bud, bad>>

\* A reference used at the stop on top: answered if its generation is current.
RefOK(r) == r.ref.gen = ss.gen
RefBad(r) == IF RefOK(r) /\ r.ref.sid # TopSid THEN {"WrongReference"} ELSE {}
Stale(r) == IF r.sid # TopSid THEN {"StaleControl"} ELSE {}

\* wait_command: readline, then take_quiet_events, then the request.
TakeReq ==
  /\ AtPrompt /\ q # <<>>
  /\ LET r == Head(q) IN
       /\ q' = Tail(q)
       /\ CASE r.k = "cont" ->
                 IF r.tag = ss.subid
                   THEN /\ out' = Append(out, Resp(r, TRUE))
                        /\ ss' = LeaveSS(ss, FALSE)
                        /\ bad' = bad \cup Stale(r)
                   ELSE /\ out' = Append(out, Resp(r, FALSE))
                        /\ UNCHANGED <<ss, bad>>
            [] r.k = "next" ->
                 /\ out' = Append(out, Resp(r, TRUE))
                 /\ ss' = LeaveSS(ss, TRUE)
                 /\ bad' = bad \cup Stale(r)
            [] r.k = "eval" ->
                 IF RefOK(r)
                   THEN /\ ss' = [ss EXCEPT !.evals = Append(@, r)]
                        /\ bad' = bad \cup RefBad(r)
                        /\ UNCHANGED out
                   ELSE /\ out' = Append(out, Resp(r, FALSE))
                        /\ UNCHANGED <<ss, bad>>
            [] r.k = "scopes" ->
                 /\ out' = Append(out, Resp(r, RefOK(r)))
                 /\ bad' = bad \cup RefBad(r)
                 /\ UNCHANGED ss
  /\ UNCHANGED <<cl, net, rd, sig, bud>>

\* take_quiet_events finds the selected thread ended: the stop ends and the request read is dropped.
TakeReqThreadEnded ==
  /\ AtPrompt /\ q # <<>> /\ Len(ss.stack) = 1 /\ bud.end > 0
  /\ q' = Tail(q)
  /\ ss' = LeaveSS(ss, FALSE)
  /\ bud' = [bud EXCEPT !.end = @ - 1]
  /\ bad' = bad \cup {"DroppedRequest"}
  /\ UNCHANGED <<cl, net, out, rd, sig>>

-----------------------------------------------------------------------------

\* Nothing more to do: nothing in flight, and every request answered or the user is at a prompt
\* (an evaluation waits for a nested stop to be continued).
Quiet == net = <<>> /\ out = <<>> /\ rd.st = "idle" /\ q = <<>> /\ (cl.pending = {} \/ AtPrompt)
Done == Quiet /\ UNCHANGED vars

Next ==
  \/ CConf \/ CPause \/ CRecv
  \/ \E k \in {"cont", "next", "eval", "scopes"} : CStopped(k)
  \/ RdRecv \/ RdAct
  \/ BpStop \/ StepStop \/ SigStop \/ SigAtPrompt \/ NestStop \/ EvalDone
  \/ TakeReq \/ TakeReqThreadEnded
  \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants.  A state with nothing enabled but not Quiet is a request   *)
(* the client waits for for ever: TLC reports it as a deadlock.            *)

TypeOK ==
  /\ Len(ss.evals) <= Len(ss.stack)
  /\ cl.pending \subseteq 1..(cl.nid - 1)

\* A continue or next acts on the stop the client sent it at.
NoStaleControl == "StaleControl" \notin bad
\* A reference is answered only at the stop it was made at.
NoWrongReference == "WrongReference" \notin bad
\* A stopped event names the stop on top.
NoStaleStoppedEvent == "StaleStoppedEvent" \notin bad

\* A request read is answered.
NoDroppedRequest == "DroppedRequest" \notin bad

\* Reachability: each should be violated.
NotNested == Len(ss.stack) < 2
NotStopResumed == ~(ss.nl /\ Evaluating)
=============================================================================
