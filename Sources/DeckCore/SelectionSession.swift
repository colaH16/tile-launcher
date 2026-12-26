import Foundation

/// One user selection that may still be working after the press (window focus,
/// registered-app switch). Checked before every delayed read, action and callback.
public final class SelectionTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public var active: Bool { lock.lock(); defer { lock.unlock() }; return !cancelled }
    public func cancel() { lock.lock(); defer { lock.unlock() }; cancelled = true }
}

/// Only the newest selection may act. Cancellation happens at the press, not
/// when a worker queue gets to it. Requests already submitted to macOS cannot
/// be recalled; an Option release or a closing overlay is not a new selection.
public final class SelectionSession: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SelectionTicket?
    public init() {}
    public func begin() -> SelectionTicket {
        lock.lock(); defer { lock.unlock() }
        current?.cancel()
        let ticket = SelectionTicket()
        current = ticket
        return ticket
    }
    public func cancel() {
        lock.lock(); defer { lock.unlock() }
        current?.cancel()
        current = nil
    }
}

/// Window operations of a directly chosen recent window. Each one can wait on
/// the target app, so the ticket is checked again before the next is submitted.
public enum DirectWindowRaise {
    public enum Outcome: Equatable { case raised, superseded, restoreFailed }

    /// The delayed second raise leaves out `minimized`/`restore`.
    public static func run(ticket: SelectionTicket, minimized: () -> Bool = { false }, restore: () -> Bool = { true },
                           setMain: () -> Void, raise: () -> Void) -> Outcome {
        guard ticket.active else { return .superseded }
        if minimized() {
            guard ticket.active else { return .superseded }
            guard restore() else { return .restoreFailed }
        }
        guard ticket.active else { return .superseded }
        setMain()
        guard ticket.active else { return .superseded }
        raise()
        return ticket.active ? .raised : .superseded
    }
}
