---- MODULE Queue ----
EXTENDS Integers, Sequences
CONSTANT Cap
VARIABLES q, sent, got

Init == q = <<>> /\ sent = 0 /\ got = <<>>

Put == Len(q) < Cap /\ sent < 3 /\ q' = Append(q, sent + 1) /\ sent' = sent + 1 /\ UNCHANGED got
Get == q /= <<>> /\ got' = got \o <<Head(q)>> /\ q' = Tail(q) /\ UNCHANGED sent
Next == Put \/ Get
Spec == Init /\ [][Next]_<<q, sent, got>>

Bounded == Len(q) <= Cap
InOrder == \A i \in 1..Len(got) : got[i] = i
Conserved == Len(got) + Len(q) = sent
Prefix == Len(got) > 1 => SubSeq(got, 1, 2) = <<1, 2>>
====
