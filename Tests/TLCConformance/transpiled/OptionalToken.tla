---- MODULE OptionalToken ----
EXTENDS Integers, Sequences, FiniteSets, TLC
CONSTANTS Nil
VARIABLES token, fetches, pc

Tasks == (1 .. 2)

Init ==
  /\ (token = Nil)
  /\ (fetches = 0)
  /\ (pc = [t \in Tasks |-> "idle"])

fetchedOnce == (fetches <= 1)

tokenIsSeven == ((token = Nil) \/ (token = 7))

getToken_step1(t) ==
  /\ (pc[t] = "idle")
  /\ (token = Nil)
  /\ (pc' = [pc EXCEPT ![t] = "getToken_await_1_fetch"])
  /\ UNCHANGED <<token, fetches>>

getToken_step2(t) ==
  /\ (pc[t] = "getToken_await_1_fetch")
  /\ (token' = 7)
  /\ (fetches' = (fetches + 1))
  /\ (pc' = [pc EXCEPT ![t] = "idle"])

getToken_step3(t) ==
  /\ (pc[t] = "idle")
  /\ ~((token = Nil))
  /\ (pc' = [pc EXCEPT ![t] = "idle"])
  /\ UNCHANGED <<token, fetches>>

vars == <<token, fetches, pc>>

Next == (\E t \in Tasks : (getToken_step1(t) \/ getToken_step2(t) \/ getToken_step3(t)))

Spec ==
  /\ Init
  /\ [][Next]_vars

====
