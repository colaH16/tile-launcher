import Foundation

/// Read again right before each window action; nothing is reused from the decision.
public struct RegisteredFocusFacts: Equatable {
    /// The same living process, not a reused PID or another copy of the app.
    public var sameProcess: Bool
    public var permitted: Bool
    public var hidden: Bool
    /// The accessibility element still answers for the same WindowServer window.
    public var windowExists: Bool
    public var minimized: Bool?
    public var desktop: WindowDesktop
    /// A window of this app showed up on a visible desktop after the decision.
    public var currentWindowAppeared: Bool
    public init(sameProcess: Bool, permitted: Bool, hidden: Bool, windowExists: Bool, minimized: Bool?,
                desktop: WindowDesktop, currentWindowAppeared: Bool) {
        self.sameProcess = sameProcess; self.permitted = permitted; self.hidden = hidden
        self.windowExists = windowExists; self.minimized = minimized; self.desktop = desktop
        self.currentWindowAppeared = currentWindowAppeared
    }
}

public enum RegisteredFocusFailure: Equatable {
    case permission, hidden, closed, minimized, minimizedUnknown, desktopChanged, rejected, unconfirmed
}
public enum RegisteredFocusResult: Equatable {
    /// `cancelled`: the app quit during the switch. Not reported and never reopened.
    case confirmed, cancelled, failed(RegisteredFocusFailure)
}

/// The recent-window raise/activate/raise/verify timing for a registered app,
/// except that it never restores a minimized window. Runs on the caller's worker;
/// `main` hops to the main thread and `after` returns to the worker.
public final class RegisteredFocusSequence {
    public struct Platform {
        let sameProcess: () -> Bool
        let hidden: () -> Bool
        let facts: () -> RegisteredFocusFacts
        /// `setMain` and `raise` are separate: either can wait on the app, and
        /// `minimized` is read again between them.
        let setMain: () -> Void
        let minimized: () -> Bool?
        let raise: () -> Void
        let activate: () -> Bool
        let status: (Int) -> WindowFocusStatus
        let main: (@escaping () -> Void) -> Void
        let after: (TimeInterval, @escaping () -> Void) -> Void
        public init(sameProcess: @escaping () -> Bool, hidden: @escaping () -> Bool,
                    facts: @escaping () -> RegisteredFocusFacts, setMain: @escaping () -> Void,
                    minimized: @escaping () -> Bool?, raise: @escaping () -> Void,
                    activate: @escaping () -> Bool, status: @escaping (Int) -> WindowFocusStatus,
                    main: @escaping (@escaping () -> Void) -> Void,
                    after: @escaping (TimeInterval, @escaping () -> Void) -> Void) {
            self.sameProcess = sameProcess; self.hidden = hidden; self.facts = facts
            self.setMain = setMain; self.minimized = minimized; self.raise = raise
            self.activate = activate; self.status = status; self.main = main; self.after = after
        }
    }

    private let ticket: SelectionTicket
    private let platform: Platform
    private let completion: (RegisteredFocusResult) -> Void
    private init(ticket: SelectionTicket, platform: Platform, completion: @escaping (RegisteredFocusResult) -> Void) {
        self.ticket = ticket; self.platform = platform; self.completion = completion
    }
    /// A newer selection stops every later step without a completion.
    public static func start(ticket: SelectionTicket, platform: Platform,
                             completion: @escaping (RegisteredFocusResult) -> Void) {
        RegisteredFocusSequence(ticket: ticket, platform: platform, completion: completion).begin()
    }

    /// nil lets the window action proceed.
    static func obstacle(_ facts: RegisteredFocusFacts, first: Bool) -> RegisteredFocusResult? {
        guard facts.sameProcess else { return .cancelled }
        guard facts.permitted else { return .failed(.permission) }
        guard !facts.hidden else { return .failed(.hidden) }
        guard facts.windowExists else { return .failed(.closed) }
        if let failure = minimizedObstacle(facts.minimized) { return .failed(failure) }
        // After the first raise the visible desktop is expected to change.
        guard first else { return nil }
        switch facts.desktop {
        case .current: return nil
        case .unknown: return .failed(.desktopChanged)
        case .other: return facts.currentWindowAppeared ? .failed(.desktopChanged) : nil
        }
    }

    private static func minimizedObstacle(_ minimized: Bool?) -> RegisteredFocusFailure? {
        guard let minimized else { return .minimizedUnknown }
        return minimized ? .minimized : nil
    }

    /// A result read from an app that has quit meanwhile is a cancellation.
    private func finish(_ result: RegisteredFocusResult) {
        guard ticket.active else { return }
        completion(platform.sameProcess() ? result : .cancelled)
    }
    /// Between any two operations: the previous one may have waited on the app.
    private func proceeds() -> Bool {
        guard ticket.active else { return false }
        guard platform.sameProcess() else { finish(.cancelled); return false }
        // Activating or raising a hidden app could reveal it.
        guard !platform.hidden() else { finish(.failed(.hidden)); return false }
        return ticket.active
    }
    private func raise(first: Bool) -> Bool {
        guard ticket.active else { return false }
        if let result = Self.obstacle(platform.facts(), first: first) { finish(result); return false }
        guard proceeds() else { return false }
        platform.setMain()
        guard proceeds() else { return false }
        let minimized = platform.minimized()
        guard proceeds() else { return false }
        if let failure = Self.minimizedObstacle(minimized) { finish(.failed(failure)); return false }
        platform.raise()
        return ticket.active
    }
    private func begin() {
        guard raise(first: true) else { return }
        platform.main { self.activate() }
    }
    private func activate() {
        guard proceeds() else { return }
        guard platform.activate() else { finish(.failed(.rejected)); return }
        platform.after(0.12) {
            guard self.raise(first: false) else { return }
            self.verify(attempt: 0)
        }
    }
    private func verify(attempt: Int) {
        guard ticket.active else { return }
        guard platform.sameProcess() else { finish(.cancelled); return }
        switch platform.status(attempt) {
        case .confirmed: finish(.confirmed)
        case .closed: finish(.failed(.closed))
        case .unconfirmed: finish(.failed(.unconfirmed))
        case .retry: platform.after(0.15) { self.verify(attempt: attempt + 1) }
        }
    }
}
