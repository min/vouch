---- MODULE Operators ----
EXTENDS Integers, Sequences
VARIABLES stack, log

Max(a, b) == IF a > b THEN a ELSE b
Push(s, v) == <<v>> \o s
Top(s) == s[1]

Init == stack = <<>> /\ log = 0
DoPush == Len(stack) < 3 /\ \E v \in 1..2 : stack' = Push(stack, v) /\ log' = Max(log, v)
DoPop == stack /= <<>> /\ stack' = Tail(stack) /\ log' = LET t == Top(stack) IN Max(log, t)
Next == DoPush \/ DoPop
Spec == Init /\ [][Next]_<<stack, log>>

LogBound == log \in 0..2
TopBound == stack /= <<>> => Top(stack) <= log
Lambda == LET Twice(n) == 2 * n IN Twice(log) <= 4
Kind == CASE log = 0 -> stack = <<>> [] log >= 1 -> TRUE
====
