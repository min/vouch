---- MODULE Mutex ----
EXTENDS Integers
VARIABLES pc, turn

Procs == {1, 2}
vars == <<pc, turn>>

Init ==
  /\ pc = [p \in Procs |-> "idle"]
  /\ turn = 1

Request(p) ==
  /\ pc[p] = "idle"
  /\ pc' = [pc EXCEPT ![p] = "wait"]
  /\ UNCHANGED turn

Enter(p) ==
  /\ pc[p] = "wait"
  /\ turn = p
  /\ pc' = [pc EXCEPT ![p] = "crit"]
  /\ UNCHANGED turn

Exit(p) ==
  /\ pc[p] = "crit"
  /\ pc' = [pc EXCEPT ![p] = "idle"]
  /\ turn' = IF p = 1 THEN 2 ELSE 1

PassTurn(p) ==
  /\ pc[p] = "idle"
  /\ turn = p
  /\ turn' = IF p = 1 THEN 2 ELSE 1
  /\ UNCHANGED pc

Next ==
  \E p \in Procs :
    \/ Request(p)
    \/ Enter(p)
    \/ Exit(p)
    \/ PassTurn(p)

Spec ==
  /\ Init
  /\ [][Next]_vars
  /\ \A p \in Procs : WF_vars(Enter(p))
  /\ \A p \in Procs : WF_vars(Exit(p))
  /\ \A p \in Procs : WF_vars(PassTurn(p))

MutualExclusion == ~(pc[1] = "crit" /\ pc[2] = "crit")

StarvationFree == \A p \in Procs : (pc[p] = "wait") ~> (pc[p] = "crit")
====
