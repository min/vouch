---- MODULE EventuallyAlwaysFails ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Up == x < 3 /\ x' = x + 1
Flip == x = 3 /\ x' = 2
Next == Up \/ Flip
Spec == Init /\ [][Next]_x /\ WF_x(Next)
Settles == <>[](x >= 2)
SettlesAtThree == <>[](x = 3)
====
