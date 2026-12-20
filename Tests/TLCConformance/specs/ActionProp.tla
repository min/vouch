---- MODULE ActionProp ----
EXTENDS Integers
VARIABLE x

Init == x = 0
Next == x' = IF x = 3 THEN 0 ELSE x + 1
Spec == Init /\ [][Next]_x

Monotonic == [][x' >= x]_x
====
