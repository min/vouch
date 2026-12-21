import Foundation

/// Builds the function that performs an ``AsyncWork`` item and reports its outcome through an
/// ``IntentSink``.
///
/// This is the one place that decides which declared outcome a finished operation delivers. `ViewModel`
/// uses it, and so does any other runtime that hosts a `StateMachine` (for example an adapter for another
/// architecture), so every runtime delivers outcomes the way proofs assume.
public enum AsyncWorkRunner {
    public typealias Runner<Operation: Hashable & Sendable, Intent: Hashable & Sendable> =
        @Sendable (AsyncWork<Operation, Intent>, IntentSink<Intent>) async -> Void

    /// A runner for handlers that perform an operation and return nothing: a normal return delivers
    /// `onComplete` / `onSuccess`, a throw delivers `onFailure`.
    ///
    /// - Parameters:
    ///   - onStream: Performs `.stream(...)` work, emitting through the sink.
    ///   - onBranch: Performs `.branching(...)` work and returns which declared outcome happened.
    ///   - reportIssue: Receives a message whenever the handlers break what the work declares.
    public static func run<Operation: Hashable & Sendable, Intent: Hashable & Sendable>(
        onStream: (@Sendable (Operation, IntentSink<Intent>) async -> Void)? = nil,
        onBranch: (@Sendable (Operation) async -> Intent?)? = nil,
        reportIssue: RuntimeIssueReporter = ServiceValues.current.runtimeIssue,
        run handler: @escaping @Sendable (Operation) async throws -> Void
    ) -> Runner<Operation, Intent> {
        { work, send in
            switch work.kind {
            case .run(let onComplete):
                try? await handler(work.operation)
                await send.finish(with: onComplete)
            case .throwing(let onSuccess, let onFailure):
                do {
                    try await handler(work.operation)
                    await send.finish(with: onSuccess)
                } catch {
                    await send.finish(with: onFailure)
                }
            case .branching(let outcomes):
                if let onBranch {
                    guard let chosen = await onBranch(work.operation) else { return }
                    if !send.validatesOutcomes, !outcomes.contains(chosen) {
                        reportIssue(
                            "onBranch returned \(chosen) for \(work.operation), which is not one of its declared "
                                + "outcomes \(outcomes); proofs did not explore this completion."
                        )
                    }
                    await send.finish(with: chosen)
                } else {
                    try? await handler(work.operation)
                    if outcomes.count == 1 {
                        await send.finish(with: outcomes[0])
                    } else {
                        reportIssue(
                            "Branching work \(work.operation) declares \(outcomes.count) outcomes but the ViewModel "
                                + "has no onBranch: handler to choose one; no outcome was delivered."
                        )
                    }
                }
            case .stream, .dynamicStream:
                if let onStream {
                    let streamSink = validatedStreamSink(for: work, wrapping: send, reportIssue: reportIssue)
                    await onStream(work.operation, streamSink)
                } else {
                    try? await handler(work.operation)
                }
            case .fireAndForget:
                try? await handler(work.operation)
            case .dynamic:
                if let onBranch {
                    if let chosen = await onBranch(work.operation) {
                        await send.finish(with: chosen)
                    }
                } else {
                    try? await handler(work.operation)
                    if !Task.isCancelled {
                        reportIssue(
                            "Dynamic work \(work.operation) ran with a run: handler and no onBranch: handler, so it "
                                + "cannot deliver a completion intent; no outcome was delivered. Use onBranch:, "
                                + "the execute: initializer, or .fireAndForget if no intent is intended."
                        )
                    }
                }
            case .finiteStream(_, let completion):
                if let onStream {
                    let streamSink = validatedStreamSink(for: work, wrapping: send, reportIssue: reportIssue)
                    await onStream(work.operation, streamSink)
                    await finishFiniteStream(work, completion, send, reportIssue)
                } else {
                    switch completion {
                    case .complete(let intent):
                        try? await handler(work.operation)
                        await send.finish(with: intent)
                    case .throwing(let onSuccess, let onFailure):
                        do {
                            try await handler(work.operation)
                            await send.finish(with: onSuccess)
                        } catch {
                            await send.finish(with: onFailure)
                        }
                    case .branching:
                        try? await handler(work.operation)
                        await finishFiniteStream(work, completion, send, reportIssue)
                    }
                }
            }
        }
    }

    /// A runner for handlers that return the concrete completion intent (for example one carrying
    /// runtime data inside ``ProofIgnored``).
    ///
    /// - Single-shot work calls `execute` and checks that the returned intent is one of the work's
    ///   declared outcomes. Returning `nil` delivers nothing and is reported, because proofs assume
    ///   single-shot work always completes with a declared outcome.
    /// - Streaming work calls `onStream`. For a finite stream, returning normally delivers its
    ///   `onComplete` / `onSuccess` unless `finish(with:)` was already called, and throwing delivers
    ///   `onFailure`.
    public static func execute<Operation: Hashable & Sendable, Intent: Hashable & Sendable>(
        onStream: (@Sendable (Operation, IntentSink<Intent>) async throws -> Void)? = nil,
        reportIssue: RuntimeIssueReporter = ServiceValues.current.runtimeIssue,
        execute handler: @escaping @Sendable (Operation) async -> Intent?
    ) -> Runner<Operation, Intent> {
        typealias Work = AsyncWork<Operation, Intent>
        typealias Deliver = @Sendable (Work, Intent, [Intent], IntentSink<Intent>) async -> Void
        let deliverValidated: Deliver = { work, chosen, declared, send in
            if !send.validatesOutcomes, !declared.isEmpty, !declared.contains(chosen) {
                reportIssue(
                    "execute returned \(chosen) for \(work.operation), which is not one of its declared "
                        + "outcomes \(declared); proofs did not explore this completion."
                )
            }
            await send.finish(with: chosen)
        }

        typealias RunStream = @Sendable (Work, StreamCompletion<Intent>?, IntentSink<Intent>) async -> Void
        let runStream: RunStream = { work, completion, send in
            guard let onStream else {
                if let chosen = await handler(work.operation) {
                    let allowed = work.autoOutcomes + work.autoTerminalOutcomes
                    await deliverValidated(work, chosen, allowed, send)
                }
                return
            }
            do {
                let streamSink = validatedStreamSink(for: work, wrapping: send, reportIssue: reportIssue)
                try await onStream(work.operation, streamSink)
                guard let completion else { return }
                await finishFiniteStream(work, completion, send, reportIssue)
            } catch {
                guard !Task.isCancelled, !send.hasFinished else { return }
                if case .throwing(_, let onFailure)? = completion {
                    await send.finish(with: onFailure)
                } else if completion != nil {
                    reportIssue(
                        "Finite stream \(work.operation) threw \(error) but declares no failure outcome; "
                            + "no terminal outcome was delivered, which proofs assume cannot happen."
                    )
                }
            }
        }

        return { work, send in
            switch work.kind {
            case .run, .throwing, .branching:
                guard let chosen = await handler(work.operation) else {
                    // Proofs assume single-shot work with declared outcomes always delivers one of them.
                    if !Task.isCancelled, !work.autoOutcomes.isEmpty {
                        reportIssue(
                            "execute returned nil for \(work.operation), which declares outcomes "
                                + "\(work.autoOutcomes); nothing was delivered, which proofs assume cannot happen."
                        )
                    }
                    return
                }
                await deliverValidated(work, chosen, work.autoOutcomes, send)
            case .fireAndForget:
                _ = await handler(work.operation)
            case .dynamic:
                if let chosen = await handler(work.operation) {
                    await send.finish(with: chosen)
                }
            case .stream, .dynamicStream:
                await runStream(work, nil, send)
            case .finiteStream(_, let completion):
                await runStream(work, completion, send)
            }
        }
    }

    /// Ends a finite stream whose handler returned without calling `finish(with:)`. Proofs assume a
    /// finite stream always delivers one terminal outcome, so ending with none is reported.
    private static func finishFiniteStream<Intent: Hashable & Sendable>(
        _ work: AsyncWork<some Hashable & Sendable, Intent>,
        _ completion: StreamCompletion<Intent>,
        _ send: IntentSink<Intent>,
        _ reportIssue: RuntimeIssueReporter
    ) async {
        guard !send.hasFinished else { return }
        switch completion {
        case .complete(let intent), .throwing(let intent, _):
            await send.finish(with: intent)
        case .branching(let outcomes):
            if outcomes.count == 1 {
                await send.finish(with: outcomes[0])
            } else if !Task.isCancelled {
                reportIssue(
                    "Finite stream \(work.operation) ended without calling finish(with:) and declares "
                        + "\(outcomes.count) terminal outcomes, so none was delivered; proofs assume one is."
                )
            }
        }
    }

    private static func validatedStreamSink<Intent: Hashable & Sendable>(
        for work: AsyncWork<some Hashable & Sendable, Intent>,
        wrapping sink: IntentSink<Intent>,
        reportIssue: RuntimeIssueReporter
    ) -> IntentSink<Intent> {
        guard !sink.validatesOutcomes, !work.hasUnverifiedOutcomes else { return sink }
        let declaredMid = work.autoOutcomes
        let declaredTerminal = work.autoTerminalOutcomes
        return IntentSink<Intent>(
            validatesOutcomes: true,
            send: { intent in
                if !declaredMid.isEmpty, !declaredMid.contains(intent) {
                    reportIssue(
                        "Stream work \(work.operation) emitted \(intent), which is not one of its declared "
                            + "outcomes \(declaredMid); proofs did not explore this emission."
                    )
                }
                await sink(intent)
            },
            finish: { intent in
                let allowed = declaredTerminal.isEmpty ? declaredMid : declaredTerminal
                if !allowed.isEmpty, !allowed.contains(intent) {
                    reportIssue(
                        "Stream work \(work.operation) finished with \(intent), which is not one of its declared "
                            + "outcomes \(allowed); proofs did not explore this completion."
                    )
                }
                await sink.finish(with: intent)
            }
        )
    }
}
