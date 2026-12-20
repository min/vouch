---- MODULE BrokenMutex ----
VARIABLES pc, lock

P == {"a", "b"}
Init == pc = [p \in P |-> "idle"] /\ lock = FALSE

Check(p) == pc[p] = "idle" /\ ~lock /\ pc' = [pc EXCEPT ![p] = "set"] /\ UNCHANGED lock
Set(p) == pc[p] = "set" /\ lock' = TRUE /\ pc' = [pc EXCEPT ![p] = "crit"]
Leave(p) == pc[p] = "crit" /\ lock' = FALSE /\ pc' = [pc EXCEPT ![p] = "idle"]
Next == \E p \in P : Check(p) \/ Set(p) \/ Leave(p)
Spec == Init /\ [][Next]_<<pc, lock>>

Mutex == ~(pc["a"] = "crit" /\ pc["b"] = "crit")
====
