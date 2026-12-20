---- MODULE Recursive ----
EXTENDS Integers
VARIABLE n

RECURSIVE Factorial(_)
Factorial(k) == IF k = 0 THEN 1 ELSE k * Factorial(k - 1)

Init == n = 0
Next == n < 4 /\ n' = n + 1
Spec == Init /\ [][Next]_n

Bounded == Factorial(n) <= 24
====
