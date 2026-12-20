import Foundation

#if canImport(SwiftUI)
    import SwiftUI
#endif

// MARK: - Value-Type Alerts & Confirmation Dialogs

/// Visual/semantic role for an alert or confirmation dialog button.
public enum DialogButtonRole: Hashable, Sendable {
    case `default`
    case cancel
    case destructive
}

/// Value-type button descriptor for ``AlertState`` and ``ConfirmationDialogState``.
public struct DialogButton<Intent: Hashable & Sendable>: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let role: DialogButtonRole
    public let intent: Intent?

    public init(
        id: String? = nil,
        title: String,
        role: DialogButtonRole = .default,
        intent: Intent? = nil
    ) {
        self.id = id ?? "\(role):\(title)"
        self.title = title
        self.role = role
        self.intent = intent
    }

    public static func `default`(_ title: String, send intent: Intent? = nil) -> Self {
        Self(title: title, role: .default, intent: intent)
    }

    public static func cancel(_ title: String = "Cancel", send intent: Intent? = nil) -> Self {
        Self(title: title, role: .cancel, intent: intent)
    }

    public static func destructive(_ title: String, send intent: Intent? = nil) -> Self {
        Self(title: title, role: .destructive, intent: intent)
    }
}

/// Standard presentation intent wrapper for alerts and confirmation dialogs.
public enum DialogIntent<Action: Hashable & Sendable>: Hashable, Sendable {
    case presented(Action)
    case dismiss
}

/// State-driven, `Hashable & Sendable` alert model — 100% testable and formally verifiable inside `StateMachine`.
///
/// ```swift
/// struct State: Hashable, Sendable {
///     var alert: AlertState<AlertAction>?
/// }
/// ```
public struct AlertState<Intent: Hashable & Sendable>: Hashable, Sendable {
    public let title: String
    public let message: String?
    public let buttons: [DialogButton<Intent>]

    public init(
        title: String,
        message: String? = nil,
        buttons: [DialogButton<Intent>] = [.default("OK")]
    ) {
        self.title = title
        self.message = message
        self.buttons = buttons
    }
}

/// Title visibility option for ``ConfirmationDialogState``.
public enum DialogTitleVisibility: Hashable, Sendable {
    case automatic
    case visible
    case hidden
}

/// State-driven, `Hashable & Sendable` confirmation dialog (action sheet) model.
public struct ConfirmationDialogState<Intent: Hashable & Sendable>: Hashable, Sendable {
    public let title: String
    public let message: String?
    public let titleVisibility: DialogTitleVisibility
    public let buttons: [DialogButton<Intent>]

    public init(
        title: String,
        message: String? = nil,
        titleVisibility: DialogTitleVisibility = .automatic,
        buttons: [DialogButton<Intent>] = []
    ) {
        self.title = title
        self.message = message
        self.titleVisibility = titleVisibility
        self.buttons = buttons
    }
}

// MARK: - SwiftUI Modifiers & ViewModel Bindings

#if canImport(SwiftUI)
    private extension DialogButtonRole {
        var swiftUIRole: ButtonRole? {
            switch self {
            case .default: nil
            case .cancel: .cancel
            case .destructive: .destructive
            }
        }
    }

    private extension DialogTitleVisibility {
        var swiftUIVisibility: Visibility {
            switch self {
            case .automatic: .automatic
            case .visible: .visible
            case .hidden: .hidden
            }
        }
    }

    /// `isPresented` binding for an optional presentation value.
    ///
    /// Dismissal clears only the value that was on screen when the binding was made. If a button's action
    /// has already replaced it with a new alert or dialog, SwiftUI's follow-up `isPresented = false` for
    /// the old one must not wipe out the new one.
    @MainActor
    package func dismissalBinding(for item: Binding<(some Equatable & Sendable)?>) -> Binding<Bool> {
        let presented = item.wrappedValue
        return Binding<Bool>(
            get: { item.wrappedValue != nil },
            set: { newValue in
                if !newValue, item.wrappedValue == presented {
                    item.wrappedValue = nil
                }
            }
        )
    }

    public extension View {
        /// Presents a SwiftUI `alert` driven by a `Binding<AlertState<Action>?>`, automatically
        /// dispatching button actions and clearing the binding on dismissal.
        func verityAlert<Action: Hashable & Sendable>(
            _ alert: Binding<AlertState<Action>?>,
            onAction: @escaping @MainActor (Action) -> Void
        ) -> some View {
            let isPresented = dismissalBinding(for: alert)
            let current = alert.wrappedValue
            return self.alert(
                current?.title ?? "",
                isPresented: isPresented,
                presenting: current
            ) { state in
                ForEach(state.buttons) { button in
                    Button(button.title, role: button.role.swiftUIRole) {
                        if let intent = button.intent {
                            onAction(intent)
                        }
                    }
                }
            } message: { state in
                if let message = state.message {
                    Text(message)
                }
            }
        }

        /// Presents a SwiftUI `confirmationDialog` driven by a `Binding<ConfirmationDialogState<Action>?>`.
        func verityConfirmationDialog<Action: Hashable & Sendable>(
            _ dialog: Binding<ConfirmationDialogState<Action>?>,
            onAction: @escaping @MainActor (Action) -> Void
        ) -> some View {
            let isPresented = dismissalBinding(for: dialog)
            let current = dialog.wrappedValue
            return confirmationDialog(
                current?.title ?? "",
                isPresented: isPresented,
                titleVisibility: current?.titleVisibility.swiftUIVisibility ?? .automatic,
                presenting: current
            ) { state in
                ForEach(state.buttons) { button in
                    Button(button.title, role: button.role.swiftUIRole) {
                        if let intent = button.intent {
                            onAction(intent)
                        }
                    }
                }
            } message: { state in
                if let message = state.message {
                    Text(message)
                }
            }
        }
    }

    public extension ViewModel {
        /// Creates a `Binding<AlertState<Action>?>` that dispatches `dismissIntent` when the alert closes.
        func alertBinding<Action: Hashable & Sendable>(
            _ keyPath: KeyPath<M.State, AlertState<Action>?>,
            onDismiss dismissIntent: M.Intent
        ) -> Binding<AlertState<Action>?> {
            Binding(
                get: { self.state[keyPath: keyPath] },
                set: { newValue in
                    if newValue == nil, self.state[keyPath: keyPath] != nil {
                        self.send(dismissIntent)
                    }
                }
            )
        }

        /// Creates a `Binding<ConfirmationDialogState<Action>?>` that dispatches `dismissIntent` on close.
        func confirmationDialogBinding<Action: Hashable & Sendable>(
            _ keyPath: KeyPath<M.State, ConfirmationDialogState<Action>?>,
            onDismiss dismissIntent: M.Intent
        ) -> Binding<ConfirmationDialogState<Action>?> {
            Binding(
                get: { self.state[keyPath: keyPath] },
                set: { newValue in
                    if newValue == nil, self.state[keyPath: keyPath] != nil {
                        self.send(dismissIntent)
                    }
                }
            )
        }
    }
#endif
