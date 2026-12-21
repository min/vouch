// Swift Concurrency actor with an optional: the cached token is `nil` until the first fetch.
// Run: swift run verity Examples/OptionalToken.swift

@Tasks(2)
@NoDeadlock
actor OptionalToken {
    var token: Int?
    var fetches = 0

    func getToken() async {
        if token == nil {
            await fetch()
            token = 7
            fetches += 1
        }
    }

    var fetchedOnce: Bool {
        fetches <= 1
    }

    var tokenIsSeven: Bool {
        token == nil || token == 7
    }
}
