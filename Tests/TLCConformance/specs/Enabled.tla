---- MODULE Enabled ----
EXTENDS Integers
VARIABLES x, y
Init == x = 0 /\ y = 0
IncX == x < 2 /\ x' = x + 1 /\ UNCHANGED y
IncY == y < x /\ y' = y + 1 /\ UNCHANGED x
Reset == x = 2 /\ y = 2 /\ x' = 0 /\ y' = 0
Next == IncX \/ IncY \/ Reset
Spec == Init /\ [][Next]_<<x, y>>
EnabledMatches == (ENABLED IncY) <=> (y < x)
SomeStep == ENABLED Next
====
