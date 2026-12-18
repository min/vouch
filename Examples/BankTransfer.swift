// Non-deterministic bank transfers with conservation invariant and liveness.
// Run: swift run verity Examples/BankTransfer.swift

@NoDeadlock
struct BankTransfer {
    var alice = 4
    var bob = 2

    @Fair
    mutating func transfer() {
        let amount = choose(in: 1...2)
        either(
            {
                guard alice >= amount else { return }
                alice -= amount
                bob += amount
            },
            {
                guard bob >= amount else { return }
                bob -= amount
                alice += amount
            }
        )
    }

    var conservation: Bool {
        alice + bob == 6 && alice >= 0 && bob >= 0
    }
}
