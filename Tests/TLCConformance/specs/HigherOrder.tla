---- MODULE HigherOrder ----
EXTENDS Integers
VARIABLE n

Max(a, b) == IF a > b THEN a ELSE b
Apply(Op(_, _), a, b) == Op(a, b)

Init == n = 0
Next == n < 3 /\ n' = n + 1
Spec == Init /\ [][Next]_n

Bounded == Apply(Max, n, 2) <= 3
====
