---- MODULE Bank ----
EXTENDS Integers
CONSTANTS Accounts, Total
VARIABLES bal, pending

Init == bal = [a \in Accounts |-> Total] /\ pending = {}

Start(a, b, n) ==
  /\ a /= b /\ bal[a] >= n
  /\ ~\E t \in pending : t.from = a
  /\ bal' = [bal EXCEPT ![a] = @ - n]
  /\ pending' = pending \cup {[from |-> a, to |-> b, amt |-> n]}

Finish(t) ==
  /\ bal' = [bal EXCEPT ![t.to] = @ + t.amt]
  /\ pending' = pending \ {t}

Next == (\E a, b \in Accounts, n \in 1..2 : Start(a, b, n)) \/ (\E t \in pending : Finish(t))
Spec == Init /\ [][Next]_<<bal, pending>>

NoOverdraft == \A a \in Accounts : bal[a] >= 0
Limited == \A a \in Accounts : bal[a] <= 3 * Total
====
