---- MODULE ManyInit ----
EXTENDS Integers
VARIABLES a, b

Init == a \in 1..3 /\ b \in {a, a + 1}
Next == a' \in {a, b} /\ b' = ((a * b) % 5) - 2
Spec == Init /\ [][Next]_<<a, b>>

Range == a \in -2..4 /\ b \in -2..4
Arith == (a * 7) \div 2 >= -7 /\ -a <= 2
====
