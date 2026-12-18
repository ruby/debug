------------------------------ MODULE DapFixed ------------------------------
(***************************************************************************)
(* A fixed design of the DAP server of ruby/debug; the current one is     *)
(* ../dap/DapServer.tla, with the same client and debuggee.               *)
(*                                                                         *)
(* - The reader queues a request for a stop with the stops locked         *)
(*   (Session#synchronize_stops): while the program runs it fails it at    *)
(*   once.  The session leaves the last stop with the lock held, and fails *)
(*   the requests still queued (UI_DAP#stops_left).  So no request waits   *)
(*   while the program runs; the session holds them only while an          *)
(*   evaluation runs at the stop on top.                                   *)
(* - The reader sends configurationDone's stopped event with the stops    *)
(*   locked, so the stop it names is on top.                               *)
(* - References are invalidated whenever a stop is entered or left,      *)
(*   nested ones too (DAPReferences#invalidate_stop); a stop resumed after *)
(*   a nested one sends a new stopped event, and the client asks again.   *)
(* - continue and next carry the last stop announced when the reader took *)
(*   them, and fail at any other stop.  A stop is recorded as announced    *)
(*   after its stopped event is written (UI_DAP#send_stopped), a step of   *)
(*   its own.                                                              *)
(* - A request read when the selected thread ends is answered (failed).   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS NStop, NNest, NCont, NNext, NEval, NScopes, NPause, NEnd, Pipeline, ConfLate

VARIABLES cl, net, out, q, ss, sig, bud, bad

vars == <<cl, net, out, q, ss, sig, bud, bad>>

NoRef == [sid |-> 0, ep |-> 0]
\* sid: the stop the client saw when it sent the request (for the checks only).
\* tag: the last stop announced when the reader took it.  ann: the stops announced by then (checks only).
Req(id, k, sid, ref) == [id |-> id, k |-> k, sid |-> sid, ref |-> ref, tag |-> 0, ann |-> {}]
Resp(r, ok) == [t |-> "resp", id |-> r.id, k |-> r.k, ok |-> ok, sid |-> 0, ep |-> 0]
Stopped(sid, ep) == [t |-> "stopped", id |-> 0, k |-> "", ok |-> TRUE, sid |-> sid, ep |-> ep]
Last(sq) == sq[Len(sq)]
Front(sq) == SubSeq(sq, 1, Len(sq) - 1)

Init ==
  /\ cl = [seen |-> 0, ref |-> NoRef, pending |-> {}, nid |-> 1, ctl |-> FALSE, conf |-> FALSE, fresh |-> FALSE]
  /\ net = <<>>
  /\ out = <<>>
  /\ q = <<>>
  \* last: the last stop recorded as announced; pa: a stop whose event is written and not yet recorded;
  \* ann: every stop whose stopped event was written (checks only).
  \* ep: the references' epoch, changed at each enter and leave.
  /\ ss = [stack |-> <<>>, evals |-> <<>>, subid |-> 0, nl |-> FALSE, step |-> FALSE, last |-> 0, ann |-> {},
          ep |-> 1, pa |-> 0]
  /\ sig = TRUE
  /\ bud = [stop |-> NStop, nest |-> NNest, cont |-> NCont, next |-> NNext, eval |-> NEval,
            scopes |-> NScopes, pause |-> NPause, end |-> NEnd]
  /\ bad = {}

Running == ss.stack = <<>>
AtPrompt == ss.stack # <<>> /\ Len(ss.evals) < Len(ss.stack)
Evaluating == ss.stack # <<>> /\ Len(ss.evals) = Len(ss.stack)
TopSid == IF Running THEN 0 ELSE Last(ss.stack)

\* The session writes a stopped event; it records the stop as announced in its next step.
Announce(sv, sid) == [sv EXCEPT !.pa = sid, !.ann = @ \cup {sid}]
\* The session is not between writing a stopped event and recording it.
Free == ss.pa = 0
\* The requests still queued when the last stop ends are failed.
Fail(qq) == [i \in 1..Len(qq) |-> Resp(qq[i], FALSE)]

-----------------------------------------------------------------------------
(* Client: as in ../dap/.                                                  *)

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
  /\ UNCHANGED <<out, q, ss, sig, bud, bad>>

CStopped(k) ==
  /\ (cl.conf \/ ConfLate) /\ cl.seen # 0 /\ ~cl.ctl /\ CanSend /\ bud[k] > 0
  /\ Send(k, IF k \in {"eval", "scopes"} THEN cl.ref ELSE NoRef)
  /\ UNCHANGED <<out, q, ss, sig, bad>>

CPause ==
  /\ cl.conf /\ cl.seen = 0 /\ CanSend /\ bud.pause > 0
  /\ Send("pause", NoRef)
  /\ UNCHANGED <<out, q, ss, sig, bad>>

CRecv ==
  /\ out # <<>>
  /\ LET m == Head(out) IN
       /\ out' = Tail(out)
       /\ IF m.t = "stopped"
            THEN cl' = [cl EXCEPT !.seen = m.sid, !.ref = [sid |-> m.sid, ep |-> m.ep], !.ctl = FALSE,
                               !.fresh = TRUE]
          ELSE IF m.k \in {"cont", "next"} /\ m.ok
            THEN cl' = [cl EXCEPT !.pending = @ \ {m.id}, !.seen = 0, !.ref = NoRef, !.ctl = FALSE]
          ELSE IF m.k \in {"cont", "next"}
            THEN cl' = [cl EXCEPT !.pending = @ \ {m.id}, !.ctl = FALSE]
          ELSE cl' = [cl EXCEPT !.pending = @ \ {m.id}]
  /\ UNCHANGED <<net, q, ss, sig, bud, bad>>

-----------------------------------------------------------------------------
(* Reader thread: one step per request.                                    *)

RdRecv ==
  /\ net # <<>>
  /\ LET r == Head(net) IN
       /\ net' = Tail(net)
       /\ IF r.k = "pause"
            THEN /\ out' = Append(out, Resp(r, TRUE))
                 /\ sig' = TRUE
                 /\ UNCHANGED <<q, ss>>
          \* With the stops locked: the stop read is on top while the event is written.
          ELSE IF r.k = "conf"
            THEN /\ IF Running
                      THEN /\ out' = Append(out, Resp(r, TRUE))
                           /\ UNCHANGED ss
                      ELSE /\ out' = out \o << Resp(r, TRUE), Stopped(TopSid, ss.ep) >>
                           /\ ss' = [ss EXCEPT !.last = TopSid, !.ann = @ \cup {TopSid}]
                 /\ UNCHANGED <<q, sig>>
          ELSE IF Running
            THEN /\ out' = Append(out, Resp(r, FALSE))   \* notStopped
                 /\ UNCHANGED <<q, sig, ss>>
            ELSE /\ q' = Append(q, [r EXCEPT !.tag = ss.last, !.ann = ss.ann])
                 /\ UNCHANGED <<out, sig, ss>>
  /\ UNCHANGED <<cl, bud, bad>>

\* UI_DAP#send_stopped records the stop after it writes the event.
Record ==
  /\ ss.pa # 0
  /\ ss' = [ss EXCEPT !.last = ss.pa, !.pa = 0]
  /\ UNCHANGED <<cl, net, out, q, sig, bud, bad>>

-----------------------------------------------------------------------------
(* Session thread.                                                         *)

Enter ==
  /\ ss' = Announce([ss EXCEPT !.stack = Append(@, ss.subid + 1), !.subid = @ + 1, !.nl = FALSE,
                               !.step = FALSE, !.ep = @ + 1], ss.subid + 1)
  /\ out' = Append(out, Stopped(ss.subid + 1, ss.ep + 1))

LeaveSS(sv, step) ==
  IF Len(sv.stack) = 1
    THEN [sv EXCEPT !.stack = <<>>, !.step = step, !.ep = @ + 1]
    ELSE [sv EXCEPT !.stack = Front(@), !.nl = TRUE, !.ep = @ + 1]
\* The requests left in the queue after leaving: none once the last stop ended.
QAfter(sv, qq) == IF Len(sv.stack) = 1 THEN <<>> ELSE qq
OutAfter(sv, qq) == IF Len(sv.stack) = 1 THEN Fail(qq) ELSE <<>>

BpStop ==
  /\ Running /\ bud.stop > 0 /\ Free
  /\ Enter
  /\ bud' = [bud EXCEPT !.stop = @ - 1]
  /\ UNCHANGED <<cl, net, q, sig, bad>>

StepStop ==
  /\ Running /\ ss.step /\ Free
  /\ Enter
  /\ UNCHANGED <<cl, net, q, sig, bud, bad>>

SigStop ==
  /\ sig /\ (Running \/ Evaluating) /\ Free
  /\ sig' = FALSE
  /\ Enter
  /\ UNCHANGED <<cl, net, q, bud, bad>>

SigAtPrompt ==
  /\ sig /\ AtPrompt /\ Free
  /\ sig' = FALSE
  /\ UNCHANGED <<cl, net, out, q, ss, bud, bad>>

NestStop ==
  /\ Evaluating /\ bud.nest > 0 /\ Free
  /\ Enter
  /\ bud' = [bud EXCEPT !.nest = @ - 1]
  /\ UNCHANGED <<cl, net, q, sig, bad>>

EvalDone ==
  /\ Evaluating /\ Free
  /\ LET r == Last(ss.evals) IN
       IF ss.nl
         THEN /\ out' = out \o << Resp(r, TRUE), Stopped(TopSid, ss.ep) >>
              /\ ss' = Announce([ss EXCEPT !.evals = Front(@), !.nl = FALSE], TopSid)
         ELSE /\ out' = Append(out, Resp(r, TRUE))
              /\ ss' = [ss EXCEPT !.evals = Front(@)]
  /\ UNCHANGED <<cl, net, q, sig, bud, bad>>

\* A reference of the current epoch; it must name the stop on top.
RefOK(r) == r.ref.ep = ss.ep
RefBad(r) == IF RefOK(r) /\ r.ref.sid # TopSid THEN {"WrongReference"} ELSE {}
\* A continue or next acts only on a stop announced before the reader took it.
CtlOK(r) == r.tag = TopSid
Stale(r) == (IF r.sid # TopSid THEN {"StaleControl"} ELSE {})
            \cup (IF TopSid \notin r.ann THEN {"UnannouncedControl"} ELSE {})

TakeReq ==
  /\ AtPrompt /\ q # <<>> /\ Free
  /\ LET r == Head(q) IN
       /\ CASE r.k \in {"cont", "next"} ->
                 IF CtlOK(r)
                   THEN /\ out' = Append(out, Resp(r, TRUE)) \o OutAfter(ss, Tail(q))
                        /\ q' = QAfter(ss, Tail(q))
                        /\ ss' = LeaveSS(ss, r.k = "next")
                        /\ bad' = bad \cup Stale(r)
                   ELSE /\ out' = Append(out, Resp(r, FALSE))   \* notStopped
                        /\ q' = Tail(q)
                        /\ UNCHANGED <<ss, bad>>
            [] r.k = "eval" ->
                 /\ q' = Tail(q)
                 /\ IF RefOK(r)
                   THEN /\ ss' = [ss EXCEPT !.evals = Append(@, r)]
                        /\ bad' = bad \cup RefBad(r)
                        /\ UNCHANGED out
                   ELSE /\ out' = Append(out, Resp(r, FALSE))
                        /\ UNCHANGED <<ss, bad>>
            [] r.k = "scopes" ->
                 /\ q' = Tail(q)
                 /\ out' = Append(out, Resp(r, RefOK(r)))
                 /\ bad' = bad \cup RefBad(r)
                 /\ UNCHANGED ss
  /\ UNCHANGED <<cl, net, sig, bud>>

\* The selected thread ended: the stop ends, and the request read is answered as failed.
TakeReqThreadEnded ==
  /\ AtPrompt /\ q # <<>> /\ Len(ss.stack) = 1 /\ bud.end > 0 /\ Free
  /\ q' = <<>>
  /\ out' = out \o Fail(Tail(q)) \o << Resp(Head(q), FALSE) >>
  /\ ss' = LeaveSS(ss, FALSE)
  /\ bud' = [bud EXCEPT !.end = @ - 1]
  /\ UNCHANGED <<cl, net, sig, bad>>

-----------------------------------------------------------------------------

Quiet == net = <<>> /\ out = <<>> /\ q = <<>> /\ (cl.pending = {} \/ AtPrompt)
Done == Quiet /\ UNCHANGED vars

Next ==
  \/ CConf \/ CPause \/ CRecv
  \/ \E k \in {"cont", "next", "eval", "scopes"} : CStopped(k)
  \/ RdRecv \/ Record
  \/ BpStop \/ StepStop \/ SigStop \/ SigAtPrompt \/ NestStop \/ EvalDone
  \/ TakeReq \/ TakeReqThreadEnded
  \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
  /\ Len(ss.evals) <= Len(ss.stack)
  /\ cl.pending \subseteq 1..(cl.nid - 1)

\* No request waits while the program runs.
NoQueueWhileRunning == Running => q = <<>>

\* A stop the client may not have seen yet: a stopped event still in flight when it sent the request.
NoStaleControl == "StaleControl" \notin bad
\* A continue or next acts only on a stop announced before the reader took the request.
NoUnannouncedControl == "UnannouncedControl" \notin bad
NoWrongReference == "WrongReference" \notin bad

\* The client believes a stop that is on top or has ended since; never one not yet entered.
ClientSeenReal == cl.seen <= ss.subid

\* Reachability: each should be violated.
NotNested == Len(ss.stack) < 2
NotStopResumed == ~(ss.nl /\ Evaluating)
NotThreadEnd == bud.end = NEnd
NotHeldAtNested == ~(\E i \in 1..Len(q) : q[i].k = "scopes" /\ Len(ss.stack) = 2 /\ q[i].ref.sid = ss.stack[1])
=============================================================================
