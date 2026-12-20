---- MODULE Functions ----
EXTENDS Integers
VARIABLE f

D == {"a", "b"}

Init == f \in [D -> 0..1]
Bump(k) == f[k] < 2 /\ f' = [f EXCEPT ![k] = @ + 1]
Reset == (\A k \in D : f[k] = 2) /\ f' = [k \in D |-> 0]
Next == Reset \/ \E k \in D : Bump(k)
Spec == Init /\ [][Next]_f

TypeOK == f \in [D -> 0..2] /\ DOMAIN f = D
Sum == f["a"] + f["b"] <= 4
Max == LET m == CHOOSE v \in 0..2 : \A k \in D : f[k] <= v /\ \E j \in D : f[j] = v
       IN m >= f["a"]
Kind == CASE f["a"] = 0 -> TRUE
          [] f["a"] = 1 -> f["a"] > 0
          [] OTHER -> f["a"] = 2
====
