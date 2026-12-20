---- MODULE Constraint ----
EXTENDS Integers
VARIABLES x, y

Init == x = 0 /\ y = 0
Next == \/ x' = x + 1 /\ y' = y
        \/ y' = y + 1 /\ x' = x
Spec == Init /\ [][Next]_<<x, y>>

Bound == x + y < 6
NonNeg == x >= 0 /\ y >= 0
====
