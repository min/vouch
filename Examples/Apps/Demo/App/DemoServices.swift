import Foundation
import VerityExamples

/// In-memory stand-ins for a search backend and a payment provider.
enum DemoServices {
    struct Failure: Error {}

    /// Three pages of twenty results per query, after a short delay.
    /// The query "none" has no results and "fail" always errors.
    static let search: SearchService = { query, page in
        try await Task.sleep(for: .milliseconds(400))
        if query == "fail" { throw Failure() }
        if query == "none" { return SearchPage(items: [], hasMore: false) }
        let items = (0..<20).map { index in
            SearchMachine.Item(id: page * 20 + index, title: "\(query) result \(page * 20 + index)")
        }
        return SearchPage(items: items, hasMore: page < 2)
    }

    /// Behaviour is chosen with the `DEMO_PAYMENT` environment variable:
    /// `challenge` (the bank asks for confirmation), `declined`, `slow` (the first attempt takes five
    /// seconds, leaving time to cancel), or anything else for an immediate approval.
    static func payments() -> PaymentService {
        let mode = ProcessInfo.processInfo.environment["DEMO_PAYMENT"] ?? "approve"
        return PaymentService(
            authorize: { attempt in
                let delay: Duration = mode == "slow" && attempt == 1 ? .seconds(5) : .milliseconds(600)
                try await Task.sleep(for: delay)
                switch mode {
                case "challenge": return .needsChallenge
                case "declined": return .declined
                default: return .authorized
                }
            },
            capture: { _ in
                try await Task.sleep(for: .milliseconds(600))
            }
        )
    }
}
