// Real-world Swift Concurrency actor reentrancy bug!
// Swift 6 compiles this with zero warnings, yet two concurrent tasks calling
// `getToken()` can both pass `if !tokenValid`, suspend at `await fetchToken()`,
// and trigger duplicate concurrent refreshes.
//
// Run: swift run verity Examples/TokenRefreshActor.swift

@Tasks(2)
@NoDeadlock
actor TokenManager {
    var tokenValid = false
    var inFlight = 0
    var refreshCount = 0

    func getToken() async {
        if !tokenValid {
            inFlight += 1
            await fetchToken()
            tokenValid = true
            refreshCount += 1
            inFlight -= 1
        }
    }

    var singleRefresh: Bool {
        inFlight <= 1 && refreshCount <= 1
    }
}
