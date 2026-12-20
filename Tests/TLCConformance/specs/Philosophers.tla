---- MODULE Philosophers ----
EXTENDS Integers
CONSTANT N
VARIABLES fork, state

P == 0..(N - 1)
Left(p) == p
Right(p) == (p + 1) % N

Init == fork = [f \in P |-> -1] /\ state = [p \in P |-> "thinking"]

TakeLeft(p) == state[p] = "thinking" /\ fork[Left(p)] = -1
               /\ fork' = [fork EXCEPT ![Left(p)] = p] /\ state' = [state EXCEPT ![p] = "hasLeft"]
TakeRight(p) == state[p] = "hasLeft" /\ fork[Right(p)] = -1
                /\ fork' = [fork EXCEPT ![Right(p)] = p] /\ state' = [state EXCEPT ![p] = "eating"]
Release(p) == state[p] = "eating"
              /\ fork' = [fork EXCEPT ![Left(p)] = -1, ![Right(p)] = -1]
              /\ state' = [state EXCEPT ![p] = "thinking"]

Next == \E p \in P : TakeLeft(p) \/ TakeRight(p) \/ Release(p)
Spec == Init /\ [][Next]_<<fork, state>>

ForksHeldByNeighbors == \A f \in P : fork[f] \in {-1, f, (f + N - 1) % N}
====
