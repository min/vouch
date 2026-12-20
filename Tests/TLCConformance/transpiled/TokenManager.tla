---- MODULE TokenManager ----
EXTENDS Integers, Sequences, FiniteSets, TLC
VARIABLES tokenValid, inFlight, refreshCount, pc

Tasks == (1 .. 2)

Init ==
  /\ (tokenValid = FALSE)
  /\ (inFlight = 0)
  /\ (refreshCount = 0)
  /\ (pc = [t \in Tasks |-> "idle"])

singleRefresh == ((inFlight <= 1) /\ (refreshCount <= 1))

getToken_step1(t) ==
  /\ (pc[t] = "idle")
  /\ ~tokenValid
  /\ (inFlight' = (inFlight + 1))
  /\ (pc' = [pc EXCEPT ![t] = "getToken_await_1_fetchToken"])
  /\ UNCHANGED <<tokenValid, refreshCount>>

getToken_step2(t) ==
  /\ (pc[t] = "getToken_await_1_fetchToken")
  /\ (tokenValid' = TRUE)
  /\ (inFlight' = (inFlight - 1))
  /\ (refreshCount' = (refreshCount + 1))
  /\ (pc' = [pc EXCEPT ![t] = "idle"])

getToken_step3(t) ==
  /\ (pc[t] = "idle")
  /\ ~(~tokenValid)
  /\ (pc' = [pc EXCEPT ![t] = "idle"])
  /\ UNCHANGED <<tokenValid, inFlight, refreshCount>>

vars == <<tokenValid, inFlight, refreshCount, pc>>

Next == (\E t \in Tasks : (getToken_step1(t) \/ getToken_step2(t) \/ getToken_step3(t)))

Spec ==
  /\ Init
  /\ [][Next]_vars

====
