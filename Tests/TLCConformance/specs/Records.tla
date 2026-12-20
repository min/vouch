---- MODULE Records ----
EXTENDS Integers
VARIABLE acct

Init == acct \in [bal : 0..2, open : BOOLEAN]

Deposit == acct.open /\ acct.bal < 3 /\ acct' = [acct EXCEPT !.bal = @ + 1]
Close == acct.open /\ acct' = [acct EXCEPT !.open = FALSE]
Reopen == ~acct.open /\ acct' = [bal |-> 0, open |-> TRUE]
Next == Deposit \/ Close \/ Reopen
Spec == Init /\ [][Next]_acct

TypeOK == acct \in [bal : 0..3, open : BOOLEAN]
Fields == DOMAIN acct = {"bal", "open"}
NeverRich == acct.bal < 3
====
