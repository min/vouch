---- MODULE BankTransfer ----
EXTENDS Integers, Sequences, FiniteSets, TLC
VARIABLES alice, bob

Init ==
  /\ (alice = 4)
  /\ (bob = 2)

conservation == ((((alice + bob) = 6) /\ (alice >= 0)) /\ (bob >= 0))

transfer ==
  \/ (\E amount \in (1 .. 2) : ((alice >= amount) /\ (alice' = (alice - amount)) /\ (bob' = (bob + amount))))
  \/ (\E amount \in (1 .. 2) : ((bob >= amount) /\ (alice' = (alice + amount)) /\ (bob' = (bob - amount))))

vars == <<alice, bob>>

Next == transfer

Spec ==
  /\ Init
  /\ [][Next]_vars
  /\ WF_vars(transfer)

====
