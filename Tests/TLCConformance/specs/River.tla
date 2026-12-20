---- MODULE River ----
VARIABLES left, boat

Items == {"wolf", "goat", "cabbage"}
Unsafe(side) == ({"wolf", "goat"} \subseteq side) \/ ({"goat", "cabbage"} \subseteq side)

Init == left = Items /\ boat = "left"

CrossAlone ==
  /\ boat' = IF boat = "left" THEN "right" ELSE "left"
  /\ UNCHANGED left

CrossWith(i) ==
  /\ IF boat = "left" THEN i \in left ELSE i \notin left
  /\ left' = IF boat = "left" THEN left \ {i} ELSE left \cup {i}
  /\ boat' = IF boat = "left" THEN "right" ELSE "left"

Safe == IF boat = "left" THEN ~Unsafe(Items \ left) ELSE ~Unsafe(left)

Next == (CrossAlone \/ \E i \in Items : CrossWith(i)) /\ Safe'

NotSolved == ~(left = {} /\ boat = "right")
====
