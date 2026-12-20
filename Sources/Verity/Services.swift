import Foundation

// MARK: - Task-Local Dependency Injection (@Service / withServices)

/// Protocol declaring a dependency key with a production `liveValue` and a test/preview `testValue`.
///
/// ```swift
/// enum APIClientKey: ServiceKey {
///     static let liveValue: any APIClient = LiveAPIClient()
///     static let testValue: any APIClient = MockAPIClient()
/// }
///
/// extension ServiceValues {
///     var apiClient: any APIClient {
///         get { self[APIClientKey.self] }
///         set { self[APIClientKey.self] = newValue }
///     }
/// }
/// ```
public protocol ServiceKey: Sendable {
    associatedtype Value: Sendable
    static var liveValue: Value { get }
    static var testValue: Value { get }
}

public extension ServiceKey {
    static var testValue: Value {
        liveValue
    }
}

/// Task-local container of injected services, isolated cleanly per Swift Concurrency task tree.
public struct ServiceValues: Sendable {
    @TaskLocal public static var current = Self()

    private var overrides: [ObjectIdentifier: any Sendable] = [:]
    private var useTestValues: Bool

    public init(useTestValues: Bool = Self.isRunningUnderTests) {
        self.useTestValues = useTestValues
    }

    public subscript<K: ServiceKey>(key: K.Type) -> K.Value {
        get {
            if let existing = overrides[ObjectIdentifier(key)] as? K.Value {
                return existing
            }
            return useTestValues ? K.testValue : K.liveValue
        }
        set {
            overrides[ObjectIdentifier(key)] = newValue
        }
    }

    /// Returns `self` with every override from `other` layered on top (`other` wins on conflicts).
    public func merging(_ other: Self) -> Self {
        var merged = self
        merged.overrides.merge(other.overrides) { _, newer in newer }
        merged.useTestValues = other.useTestValues
        return merged
    }

    public static var isRunningUnderTests: Bool {
        let info = ProcessInfo.processInfo
        let env = info.environment
        let name = info.processName.lowercased()
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil
            || name.contains("xctest")
            || name.contains("testing-helper")
            || info.arguments.contains(where: { $0.contains(".xctest") || $0 == "--testing-library" })
            || NSClassFromString("XCTestCase") != nil
    }
}

/// Built-in ``ServiceKey`` for ``VerityClock`` (defaults to ``LiveClock`` in production and
/// ``ImmediateClock`` under tests).
enum VerityClockKey: ServiceKey {
    static var liveValue: any VerityClock {
        LiveClock()
    }

    static var testValue: any VerityClock {
        ImmediateClock()
    }
}

/// Injectable dismiss handler allowing child features to dismiss themselves via `@Service(\.dismiss)`
/// without every parent wiring a custom delegate intent.
public struct DismissEffect: Sendable {
    private let handler: @Sendable () async -> Void

    public init(_ handler: @escaping @Sendable () async -> Void = {}) {
        self.handler = handler
    }

    public func callAsFunction() async {
        await handler()
    }
}

/// Built-in ``ServiceKey`` for ``DismissEffect``.
enum DismissServiceKey: ServiceKey {
    static var liveValue: DismissEffect {
        DismissEffect()
    }

    static var testValue: DismissEffect {
        DismissEffect()
    }
}

/// Reports a misconfiguration the runtime detected (for example `.mainActor` work with no `onMainActor:`
/// handler). The default writes the message to standard error; override `\.runtimeIssue` with
/// ``withServices(_:operation:)`` to fail tests or route it into your own logging.
public struct RuntimeIssueReporter: Sendable {
    private let handler: @Sendable (String) -> Void

    public init(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }

    public func callAsFunction(_ message: String) {
        handler(message)
    }

    /// Default reporter: prints `Verity runtime issue: <message>` to standard error.
    public static var standardError: Self {
        Self { message in
            FileHandle.standardError.write(Data("Verity runtime issue: \(message)\n".utf8))
        }
    }
}

/// Built-in ``ServiceKey`` for ``RuntimeIssueReporter``.
public enum RuntimeIssueReporterKey: ServiceKey {
    public static var liveValue: RuntimeIssueReporter {
        .standardError
    }
}

/// Bridges external `@TaskLocal` context (such as `swift-dependencies` or distributed tracing)
/// from `ViewModel` / `TestDriver` initialization into every spawned work task.
///
/// Register a default bridge once at app or test startup (for example wrapping `withEscapedDependencies`),
/// or override `ServiceValues.workContext` per scope with ``withServices(_:operation:)``.
public struct WorkContextBridge: Sendable {
    public typealias Runner = @Sendable (@escaping @Sendable () async -> Void) async -> Void
    public typealias Capture = @Sendable () -> Runner

    private let _capture: Capture

    public init(capture: @escaping Capture) {
        _capture = capture
    }

    public func capture() -> Runner {
        _capture()
    }

    /// No-op bridge that leaves ambient task locals unchanged.
    public static let none = Self {
        { body in await body() }
    }

    private static let defaultBridge = Locked<Self?>(nil)

    /// Registers a process-wide default bridge used whenever `ServiceValues.workContext` is not overridden.
    public static func registerDefault(_ bridge: Self?) {
        defaultBridge.withLock { $0 = bridge }
    }

    static var activeDefault: Self {
        defaultBridge.withLock { $0 } ?? .none
    }
}

/// Built-in ``ServiceKey`` for ``WorkContextBridge``.
public enum WorkContextBridgeKey: ServiceKey {
    public static var liveValue: WorkContextBridge {
        WorkContextBridge.activeDefault
    }

    public static var testValue: WorkContextBridge {
        WorkContextBridge.activeDefault
    }
}

public extension ServiceValues {
    var runtimeIssue: RuntimeIssueReporter {
        get { self[RuntimeIssueReporterKey.self] }
        set { self[RuntimeIssueReporterKey.self] = newValue }
    }

    var clock: any VerityClock {
        get { self[VerityClockKey.self] }
        set { self[VerityClockKey.self] = newValue }
    }

    var dismiss: DismissEffect {
        get { self[DismissServiceKey.self] }
        set { self[DismissServiceKey.self] = newValue }
    }

    var workContext: WorkContextBridge {
        get { self[WorkContextBridgeKey.self] }
        set { self[WorkContextBridgeKey.self] = newValue }
    }
}

/// Error thrown by ``unimplementedService(_:file:line:)`` when a test invokes a service that was
/// not overridden via ``withServices(_:operation:)``.
public struct UnimplementedServiceError: Error, CustomStringConvertible, Sendable, Equatable {
    public let name: String
    public let file: String
    public let line: UInt

    public init(name: String, file: String, line: UInt) {
        self.name = name
        self.file = file
        self.line = line
    }

    public var description: String {
        "Unimplemented service '\(name)' called at \(file):\(line). Override it with withServices { ... }."
    }
}

/// Reports an unmocked test dependency via `ServiceValues.current.runtimeIssue` and returns `fallback`.
///
/// Use inside a ``ServiceKey/testValue`` endpoint so tests that forget to override a dependency via
/// ``withServices(_:operation:)`` fail loudly instead of silently executing production code.
public func unimplementedService<T>(
    _ name: String,
    returning fallback: T,
    file: StaticString = #fileID,
    line: UInt = #line
) -> T {
    ServiceValues.current.runtimeIssue(
        "Unimplemented service '\(name)' called at \(file):\(line). Override it with withServices { ... }."
    )
    return fallback
}

/// Reports an unmocked test dependency via `ServiceValues.current.runtimeIssue` and throws
/// ``UnimplementedServiceError``.
public func unimplementedService(
    _ name: String,
    file: StaticString = #fileID,
    line: UInt = #line
) throws -> Never {
    let error = UnimplementedServiceError(name: name, file: "\(file)", line: line)
    ServiceValues.current.runtimeIssue(error.description)
    throw error
}

/// Convenience helper binding a child dismiss closure into `@Service(\.dismiss)` for `operation`.
public func withDismiss<R>(
    _ handler: @escaping @Sendable () async -> Void,
    operation: () throws -> R
) rethrows -> R {
    try withServices({ $0.dismiss = DismissEffect(handler) }, operation: operation)
}

/// Property wrapper reading a task-local dependency from ``ServiceValues/current``.
///
/// ```swift
/// @Service(\.clock) var clock
/// ```
@propertyWrapper
public struct Service<Value: Sendable>: Sendable {
    private let keyPath: KeyPath<ServiceValues, Value> & Sendable

    public init(_ keyPath: KeyPath<ServiceValues, Value> & Sendable) {
        self.keyPath = keyPath
    }

    public var wrappedValue: Value {
        ServiceValues.current[keyPath: keyPath]
    }
}

/// Runs `operation` with task-locally overridden services — safe for parallel tests and SwiftUI Previews.
public func withServices<R>(
    _ update: (inout ServiceValues) -> Void,
    operation: () throws -> R
) rethrows -> R {
    var copy = ServiceValues.current
    update(&copy)
    return try ServiceValues.$current.withValue(copy, operation: operation)
}

// Async variant of ``withServices(_:operation:)`` preserving overrides across all structured child tasks.
#if compiler(>=6.2)
    public nonisolated(nonsending) func withServices<R>(
        _ update: (inout ServiceValues) -> Void,
        operation: nonisolated(nonsending) () async throws -> R
    ) async rethrows -> R {
        var copy = ServiceValues.current
        update(&copy)
        return try await ServiceValues.$current.withValue(copy, operation: operation)
    }
#else
    public func withServices<R>(
        _ update: (inout ServiceValues) -> Void,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> R
    ) async rethrows -> R {
        var copy = ServiceValues.current
        update(&copy)
        return try await ServiceValues.$current.withValue(copy, operation: operation, isolation: isolation)
    }
#endif
