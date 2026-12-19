--------------------------- MODULE ConsoleProtocol ---------------------------
(***************************************************************************)
(* The console protocol of a remote client (rdbg -A): the client, the     *)
(* server's reader thread (UI_ServerBase#process) and the session thread  *)
(* (UI_ServerBase#readline at a prompt).                                   *)
(*                                                                         *)
(* The server sends `input` at each prompt and `out` lines; the client     *)
(* answers a prompt with `command`, asks for Ruby candidates with          *)
(* `complete <id>` while it edits, and sends `pause` (Ctrl-C) while the    *)
(* program runs.  The reader queues commands and completion requests to   *)
(* @q_msg if the session is at a prompt; else it raises on a command and  *)
(* answers a completion request with no candidate.  The session takes     *)
(* @q_msg only at a prompt: it answers a completion request there and     *)
(* waits on, and runs a command.                                           *)
(*                                                                         *)
(* The client reads the socket only while it waits for a completion (it   *)
(* keeps the other lines for its main loop) or between prompts.  It takes *)
(* the answer with its id, drops the others, and may give up waiting      *)
(* (the timeout) if Timeout.                                               *)
(*                                                                         *)
(* The debuggee is abstract: while it runs it may stop (a breakpoint, or  *)
(* the SIGURG of a pause).  The selected thread may end while its prompt  *)
(* waits: the session sees it only when it takes a command               *)
(* (take_quiet_events returns :left after readline), drops that command  *)
(* and leaves the stop, telling the client so if Tell.                    *)
(* Ghost fields (p) name the stop a message was made at.                  *)
(***************************************************************************)
EXTENDS Naturals, Sequences, TLC

CONSTANTS NStop,   \* breakpoint stops
          NCompl,  \* completion requests (Tab)
          NEval,   \* commands that do not resume (p): the prompt comes again
          NPause,  \* pause requests (Ctrl-C)
          NEnd,    \* stops that end by themselves while the prompt waits
          Timeout, \* the client may give up waiting for a completion
          Tell     \* the session tells the client about a command it drops (FALSE: v1.12.0)

VARIABLES cl,   \* the client
          c2s,  \* client to server
          s2c,  \* server to client
          rd,   \* the reader thread is alive
          q,    \* @q_msg
          ss,   \* the session
          sig,  \* a SIGURG sent by pause and not yet taken
          bud,  \* remaining budgets
          bad   \* what went wrong (history)

vars == <<cl, c2s, s2c, rd, q, ss, sig, bud, bad>>

Init ==
  \* st: run (main loop), edit (readline), wait (for a completion); p: the stop of the prompt edited;
  \* id: the completion waited for; pend: lines kept while waiting.
  /\ cl = [st |-> "run", p |-> 0, id |-> 0, nid |-> 1, pend |-> <<>>]
  /\ c2s = <<>>
  /\ s2c = <<>>
  /\ rd = TRUE
  /\ q = <<>>
  \* st: run or prompt; stop: the stop of the prompt (0 while running); n: stops so far;
  \* ended: the selected thread ended (a :thread_end event waits in @q_evt).
  /\ ss = [st |-> "run", stop |-> 0, n |-> 0, ended |-> FALSE]
  /\ sig = FALSE
  /\ bud = [stop |-> NStop, compl |-> NCompl, eval |-> NEval, pause |-> NPause, end |-> NEnd]
  /\ bad = {}

-----------------------------------------------------------------------------
(* Client                                                                   *)

\* The main loop takes a kept line first, else one from the socket.
CRecv ==
  /\ cl.st = "run"
  /\ cl.pend # <<>> \/ s2c # <<>>
  /\ LET fromPend == cl.pend # <<>>
         m == IF fromPend THEN Head(cl.pend) ELSE Head(s2c)
         pend == IF fromPend THEN Tail(cl.pend) ELSE cl.pend
     IN /\ s2c' = IF fromPend THEN s2c ELSE Tail(s2c)
        /\ cl' = IF m.t = "input"
                   THEN [cl EXCEPT !.st = "edit", !.p = m.p, !.pend = pend]
                   ELSE [cl EXCEPT !.pend = pend]  \* out, or a completion given up
  /\ UNCHANGED <<c2s, rd, q, ss, sig, bud, bad>>

\* Enter: a command for the prompt edited.
CEnter(c) ==
  /\ cl.st = "edit"
  /\ c = "eval" => bud.eval > 0
  /\ c2s' = Append(c2s, [t |-> "cmd", c |-> c, p |-> cl.p, id |-> 0])
  /\ cl' = [cl EXCEPT !.st = "run"]
  /\ bud' = IF c = "eval" THEN [bud EXCEPT !.eval = @ - 1] ELSE bud
  /\ UNCHANGED <<s2c, rd, q, ss, sig, bad>>

CTab ==
  /\ cl.st = "edit" /\ bud.compl > 0
  /\ c2s' = Append(c2s, [t |-> "compl", c |-> "", p |-> cl.p, id |-> cl.nid])
  /\ cl' = [cl EXCEPT !.st = "wait", !.id = cl.nid, !.nid = @ + 1]
  /\ bud' = [bud EXCEPT !.compl = @ - 1]
  /\ UNCHANGED <<s2c, rd, q, ss, sig, bad>>

CWaitRecv ==
  /\ cl.st = "wait" /\ s2c # <<>>
  /\ LET m == Head(s2c) IN
       /\ s2c' = Tail(s2c)
       /\ IF m.t = "completion" /\ m.id = cl.id
            THEN /\ cl' = [cl EXCEPT !.st = "edit"]
                 \* p = 0: the reader answered, with no candidate.
                 /\ bad' = IF m.p # 0 /\ m.p # cl.p THEN bad \cup {"StaleCandidates"} ELSE bad
          ELSE IF m.t = "completion"
            THEN UNCHANGED <<cl, bad>>
          ELSE /\ cl' = [cl EXCEPT !.pend = Append(@, m)]
               /\ UNCHANGED bad
  /\ UNCHANGED <<c2s, rd, q, ss, sig, bud>>

CGiveUp ==
  /\ Timeout /\ cl.st = "wait"
  /\ cl' = [cl EXCEPT !.st = "edit"]
  /\ UNCHANGED <<c2s, s2c, rd, q, ss, sig, bud, bad>>

\* Ctrl-C between prompts (readline takes it as Interrupt).
CPause ==
  /\ cl.st = "run" /\ bud.pause > 0
  /\ c2s' = Append(c2s, [t |-> "pause", c |-> "", p |-> 0, id |-> 0])
  /\ bud' = [bud EXCEPT !.pause = @ - 1]
  /\ UNCHANGED <<cl, s2c, rd, q, ss, sig, bad>>

-----------------------------------------------------------------------------
(* Reader thread                                                            *)

RStep ==
  /\ rd /\ c2s # <<>>
  /\ LET m == Head(c2s) IN
       /\ c2s' = Tail(c2s)
       /\ CASE m.t = "pause" ->
                 /\ sig' = TRUE
                 /\ UNCHANGED <<rd, q, s2c, bad>>
            [] m.t = "cmd" /\ ss.st = "prompt" ->
                 /\ q' = Append(q, m)
                 /\ UNCHANGED <<rd, s2c, sig, bad>>
            [] m.t = "cmd" ->
                 \* raise "not in subsession": the reader thread ends.
                 /\ rd' = FALSE
                 /\ bad' = bad \cup {"Raise"}
                 /\ UNCHANGED <<q, s2c, sig>>
            [] m.t = "compl" /\ ss.st = "prompt" ->
                 /\ q' = Append(q, m)
                 /\ UNCHANGED <<rd, s2c, sig, bad>>
            [] OTHER ->
                 /\ s2c' = Append(s2c, [t |-> "completion", id |-> m.id, p |-> 0])
                 /\ UNCHANGED <<rd, q, sig, bad>>
  /\ UNCHANGED <<cl, ss, bud>>

-----------------------------------------------------------------------------
(* Session thread                                                           *)

Prompt(stop) == [t |-> "input", id |-> 0, p |-> stop]
Out == [t |-> "out", id |-> 0, p |-> 0]

\* A breakpoint, or the SIGURG of a pause.
SStop ==
  /\ ss.st = "run" /\ (bud.stop > 0 \/ sig)
  /\ ss' = [st |-> "prompt", stop |-> ss.n + 1, n |-> ss.n + 1, ended |-> FALSE]
  /\ s2c' = Append(s2c, Prompt(ss.n + 1))
  /\ IF sig THEN sig' = FALSE /\ UNCHANGED bud
            ELSE bud' = [bud EXCEPT !.stop = @ - 1] /\ UNCHANGED sig
  /\ UNCHANGED <<cl, c2s, rd, q, bad>>

STake ==
  /\ ss.st = "prompt" /\ q # <<>>
  /\ LET m == Head(q) IN
       /\ q' = Tail(q)
       /\ bad' = (IF m.t = "cmd" /\ m.p # ss.stop THEN {"WrongPrompt"} ELSE {})
                 \cup (IF m.t = "cmd" /\ ss.ended /\ ~Tell THEN {"SilentDrop"} ELSE {}) \cup bad
       /\ CASE m.t = "compl" ->
                 /\ s2c' = Append(s2c, [t |-> "completion", id |-> m.id, p |-> ss.stop])
                 /\ UNCHANGED ss
            [] ss.ended ->
                 \* The command is dropped, and the stop left; the client is told (Tell).
                 /\ ss' = [ss EXCEPT !.st = "run", !.stop = 0, !.ended = FALSE]
                 /\ s2c' = IF Tell THEN Append(s2c, Out) ELSE s2c
            [] m.c = "eval" ->
                 /\ s2c' = s2c \o <<Out, Prompt(ss.stop)>>
                 /\ UNCHANGED ss
            [] OTHER ->
                 /\ ss' = [ss EXCEPT !.st = "run", !.stop = 0]
                 /\ UNCHANGED s2c
  /\ UNCHANGED <<cl, c2s, rd, sig, bud>>

\* The selected thread ends while the prompt waits.
SEnd ==
  /\ ss.st = "prompt" /\ ~ss.ended /\ bud.end > 0
  /\ ss' = [ss EXCEPT !.ended = TRUE]
  /\ bud' = [bud EXCEPT !.end = @ - 1]
  /\ UNCHANGED <<cl, c2s, s2c, rd, q, sig, bad>>

-----------------------------------------------------------------------------

\* Nothing more happens: the program runs on, and the client waits between prompts.
Finished ==
  /\ ss.st = "run" /\ bud.stop = 0 /\ ~sig
  /\ cl.st = "run" /\ cl.pend = <<>> /\ c2s = <<>> /\ s2c = <<>>

Next ==
  \/ CRecv \/ CEnter("cont") \/ CEnter("eval") \/ CTab \/ CWaitRecv \/ CGiveUp \/ CPause
  \/ RStep
  \/ SStop \/ STake \/ SEnd
  \/ (Finished /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ cl.st \in {"run", "edit", "wait"}
  /\ ss.st \in {"run", "prompt"}
  /\ rd \in BOOLEAN /\ sig \in BOOLEAN

\* The reader never gets a command while no prompt waits.
NoRaise == "Raise" \notin bad
\* A command runs at the prompt it was typed at.
NoWrongPrompt == "WrongPrompt" \notin bad
\* The candidates the client takes were made at the stop of the prompt it edits.
NoStaleCandidates == "StaleCandidates" \notin bad
\* A command is not dropped without telling the client.
NoSilentDrop == "SilentDrop" \notin bad
\* Reachability checks (each should be violated in base): two Tabs, an answer from the session,
\* a stop by a pause (NStop = 2 gives two stops without it), a command that does not resume.
NotTwoTabs == cl.nid < 3
NotSessionAnswer == \A i \in 1..Len(s2c): ~(s2c[i].t = "completion" /\ s2c[i].p # 0)
NotPausedStop == ss.n < 3
NotEval == bud.eval = NEval
\* In end: a stop whose thread ended is left (and the program stops again).
NotEndedStopLeft == ~(bud.end = 0 /\ ss.n = 2 /\ ss.st = "prompt")
=============================================================================
