---- MODULE TokenRingWeak ----
EXTENDS Integers
CONSTANT N
VARIABLES token, served

Nodes == 0..(N - 1)
vars == <<token, served>>

Init == token = 0 /\ served = [n \in Nodes |-> FALSE]
Serve == ~served[token] /\ served' = [served EXCEPT ![token] = TRUE] /\ UNCHANGED token
Pass == token' = (token + 1) % N /\ UNCHANGED served
Clear == (\A n \in Nodes : served[n]) /\ served' = [n \in Nodes |-> FALSE] /\ UNCHANGED token
Next == Serve \/ Pass \/ Clear
Spec == Init /\ [][Next]_vars /\ WF_vars(Pass) /\ WF_vars(Serve) /\ WF_vars(Clear)

EveryoneServed == \A n \in Nodes : []<>served[n]
TokenMoves == \A n \in Nodes : []<>(token = n)
ServedLeadsToCleared == \A n \in Nodes : served[n] ~> ~served[n]
====
