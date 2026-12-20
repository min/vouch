---- MODULE Peterson ----
EXTENDS Integers
VARIABLES pc, want, turn

P == {0, 1}
Other(p) == 1 - p
vars == <<pc, want, turn>>

Init == pc = [p \in P |-> "idle"] /\ want = [p \in P |-> FALSE] /\ turn = 0

Raise(p) == pc[p] = "idle" /\ want' = [want EXCEPT ![p] = TRUE] /\ pc' = [pc EXCEPT ![p] = "yield"] /\ UNCHANGED turn
Yield(p) == pc[p] = "yield" /\ turn' = Other(p) /\ pc' = [pc EXCEPT ![p] = "wait"] /\ UNCHANGED want
Enter(p) == pc[p] = "wait" /\ (~want[Other(p)] \/ turn = p) /\ pc' = [pc EXCEPT ![p] = "crit"] /\ UNCHANGED <<want, turn>>
Leave(p) == pc[p] = "crit" /\ want' = [want EXCEPT ![p] = FALSE] /\ pc' = [pc EXCEPT ![p] = "idle"] /\ UNCHANGED turn

Proc(p) == Raise(p) \/ Yield(p) \/ Enter(p) \/ Leave(p)
Next == \E p \in P : Proc(p)
Spec == Init /\ [][Next]_vars /\ \A p \in P : WF_vars(Yield(p) \/ Enter(p) \/ Leave(p))

Mutex == ~(pc[0] = "crit" /\ pc[1] = "crit")
Progress == \A p \in P : (pc[p] = "yield") ~> (pc[p] = "crit")
Recurs == []<>(pc[0] /= "crit")
====
