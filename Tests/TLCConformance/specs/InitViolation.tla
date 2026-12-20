---- MODULE InitViolation ----
EXTENDS Integers
VARIABLE x
Init == x \in 1..3
Next == x' = x
Spec == Init /\ [][Next]_x
NotTwo == x /= 2
====
