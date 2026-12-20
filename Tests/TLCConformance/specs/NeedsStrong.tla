---- MODULE NeedsStrong ----
VARIABLES flag, done

Init == flag = FALSE /\ done = FALSE
Toggle == ~done /\ flag' = ~flag /\ UNCHANGED done
Finish == flag /\ ~done /\ done' = TRUE /\ UNCHANGED flag
Next == Toggle \/ Finish
vars == <<flag, done>>
Spec == Init /\ [][Next]_vars /\ WF_vars(Toggle) /\ WF_vars(Finish)

Finishes == <>done
====
