---- MODULE Counter ----
EXTENDS Integers, Sequences, FiniteSets, TLC
VARIABLES count

Init == (count = 0)

increment ==
  /\ (count < 5)
  /\ (count' = (count + 1))

small == (count < 3)

vars == <<count>>

Next == increment

Spec ==
  /\ Init
  /\ [][Next]_vars

====
