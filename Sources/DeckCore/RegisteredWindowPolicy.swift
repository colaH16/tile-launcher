import Foundation

/// A window read through accessibility for this selection. A WindowServer-only
/// record is never one of these: it cannot prove the window is not minimized.
public struct RegisteredWindow: Equatable {
    public let id: UUID
    public let desktop: WindowDesktop
    /// A standard window, not a dialog, still presented by WindowServer.
    public let ordinary: Bool
    /// nil when the app did not answer. Never replaced with false.
    public let minimized: Bool?
    public init(id: UUID, desktop: WindowDesktop, ordinary: Bool, minimized: Bool?) {
        self.id = id; self.desktop = desktop; self.ordinary = ordinary; self.minimized = minimized
    }
}

/// What an element with the window role is, from its AXSubrole.
public enum RegisteredWindowKind: Equatable {
    case standard, dialog
    /// A floating palette: the only subroles known not to be a usable window.
    case auxiliary
    /// Everything else: no subrole, "unknown", or one this app does not know.
    /// It may be a usable window, so it is kept as evidence against a forced
    /// switch but is never a switch target itself.
    case unidentified
    public init(subrole: String?) {
        switch subrole {
        case "AXStandardWindow": self = .standard
        case "AXDialog": self = .dialog
        case "AXFloatingWindow", "AXSystemFloatingWindow": self = .auxiliary
        default: self = .unidentified
        }
    }
}

public struct RegisteredWindowObservation: Equatable {
    public let windows: [RegisteredWindow]
    public let main: UUID?
    public let focused: UUID?
    /// Really used windows only, newest first (`Recency.touched`).
    public let recent: [UUID]
    /// Other windows may exist that accessibility did not describe.
    public let hasUnverifiedPeers: Bool
    public init(windows: [RegisteredWindow], main: UUID? = nil, focused: UUID? = nil, recent: [UUID] = [],
                hasUnverifiedPeers: Bool = false) {
        self.windows = windows; self.main = main; self.focused = focused; self.recent = recent
        self.hasUnverifiedPeers = hasUnverifiedPeers
    }
}

/// D-093, D-094: which window a registered app tile brings forward.
public enum RegisteredWindowPolicy {
    public enum Decision: Equatable { case focus(UUID), ordinaryOpen }

    /// nil: hidden app, no permission, or a read that failed or was incomplete.
    public static func decide(_ observation: RegisteredWindowObservation?) -> Decision {
        guard let observation else { return .ordinaryOpen }
        // A window that is, or may be, usable on a visible desktop of any display.
        if observation.windows.contains(where: { $0.desktop != .other && $0.minimized != true }) { return .ordinaryOpen }
        let elsewhere = observation.windows.filter { $0.desktop == .other && $0.ordinary }
        let eligible = elsewhere.filter { $0.minimized == false }.map(\.id)
        let ranked = [observation.main, observation.focused].compactMap { $0 } + observation.recent
        if let id = ranked.first(where: eligible.contains) { return .focus(id) }
        // A single known window needs no history. Several without any evidence
        // are not settled by enumeration order.
        if eligible.count == 1, !observation.hasUnverifiedPeers, !elsewhere.contains(where: { $0.minimized == nil }) {
            return .focus(eligible[0])
        }
        return .ordinaryOpen
    }
}

/// One registered-app selection: observe, then either one ordinary open or one
/// window switch. A switch that was started never falls back to opening.
/// Only for an app that was running at the press: `sameProcess` is asked again
/// when each result arrives, and an app that quit meanwhile ends the selection
/// silently instead of being launched again (AC-028).
public enum RegisteredAppSelection {
    public static func run(ticket: SelectionTicket, sameProcess: @escaping () -> Bool,
                           observe: (@escaping (RegisteredWindowObservation?) -> Void) -> Void,
                           focus: @escaping (UUID, @escaping (RegisteredFocusResult) -> Void) -> Void,
                           open: @escaping () -> Void,
                           failure: @escaping (RegisteredFocusFailure) -> Void) {
        var decided = false
        observe { observation in
            guard ticket.active, !decided else { return }
            decided = true
            guard sameProcess() else { return }
            switch RegisteredWindowPolicy.decide(observation) {
            case .ordinaryOpen: open()
            case .focus(let id):
                var finished = false
                focus(id) { result in
                    guard ticket.active, !finished else { return }
                    finished = true
                    if case .failed(let reason) = result, sameProcess() { failure(reason) }
                }
            }
        }
    }
}
