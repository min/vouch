---- MODULE ValueEquality ----
EXTENDS Integers, Sequences, FiniteSets, TLC
VARIABLE x

Init == x = 0
Next == x < 2 /\ x' = x + 1
Spec == Init /\ [][Next]_x

SeqIsFunction == <<1, 2>> = [i \in 1..2 |-> i]
RecordIsFunction == [a |-> 1, b |-> 2] = ("a" :> 1 @@ "b" :> 2)
SetForms == {1, 2, 3} = 1..3 /\ {3, 1, 2, 1} = {1, 2, 3}
EmptyForms == {} = 1..0 /\ <<>> = [i \in {} |-> i]
SeqDomain == DOMAIN <<7, 8, 9>> = 1..3
NegMod == (-3) % 2 = 1 /\ (-7) % 3 = 2
NegDiv == (-3) \div 2 = -2 /\ (-7) \div 3 = -3 /\ 7 \div 3 = 2
Power == 2 ^ 5 = 32 /\ 3 ^ 0 = 1
TupleInProduct == <<1, "a">> \in (1..2) \X {"a", "b"}
Powerset == Cardinality(SUBSET (1..3)) = 8 /\ {} \in SUBSET (1..3)
Merge == (1 :> "x" @@ 2 :> "y")[2] = "y" /\ (1 :> "x" @@ 1 :> "y")[1] = "x"
FuncSetSize == Cardinality([1..2 -> {"a", "b", "c"}]) = 9
Nested == [a |-> <<1, 2>>, b |-> {3}].a[2] = 2
Bools == (TRUE => FALSE) = FALSE /\ (FALSE <=> FALSE) /\ BOOLEAN = {TRUE, FALSE}
Strings == "ab" /= "ba" /\ "a" \in {"a", "b"}
SeqOps == Tail(<<1, 2, 3>>) = <<2, 3>> /\ Head(<<4, 5>>) = 4 /\ <<1>> \o <<2>> = <<1, 2>>
          /\ SubSeq(<<5, 6, 7, 8>>, 2, 3) = <<6, 7>> /\ Len(<<>>) = 0 /\ Append(<<>>, 1) = <<1>>
ChooseSmallest == (CHOOSE n \in {3, 1, 2} : \A m \in {3, 1, 2} : n <= m) = 1
Quantifiers == (\A a, b \in 1..2 : a + b >= 2) /\ (\E a \in 1..2, b \in {"q"} : a = 2 /\ b = "q")
               /\ (\A a \in {} : FALSE) /\ ~(\E a \in {} : TRUE)
====
