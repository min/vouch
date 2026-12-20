---- MODULE SetOps ----
EXTENDS Integers, FiniteSets
VARIABLES s, n

Base == 1..4

Init == s = {} /\ n = 0

Add == \E e \in Base \ s : s' = s \cup {e} /\ n' = n + 1
Drop == \E e \in s : s' = s \ {e} /\ n' = n - 1
Next == Add \/ Drop
Spec == Init /\ [][Next]_<<s, n>>

CardMatches == Cardinality(s) = n
IsSubset == s \in SUBSET Base /\ s \subseteq Base
Evens == {e \in s : e % 2 = 0} \subseteq {2, 4}
Doubled == {2 * e : e \in s} \subseteq 2..8
Pairs == Cardinality(s \X s) = n * n
Unions == UNION {{e} : e \in s} = s
Inter == s \cap Base = s
====
