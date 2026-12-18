// Fixed Swift Concurrency actor: marks `isRefreshing = true` BEFORE suspending at `await`.
// Run: swift run verity Examples/TokenRefreshActorFixed.swift

@Tasks(2)
@NoDeadlock
actor TokenManagerFixed {
    var tokenValid = false
    var isRefreshing = false
    var inFlight = 0
    var refreshCount = 0

    func getToken() async {
        if !tokenValid, !isRefreshing {
            isRefreshing = true
            inFlight += 1
            await fetchToken()
            tokenValid = true
            refreshCount += 1
            inFlight -= 1
            isRefreshing = false
        }
    }

    var singleRefresh: Bool {
        inFlight <= 1 && refreshCount <= 1
    }
}
