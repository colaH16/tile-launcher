import AppKit
import DeckCore

/// Opens one new Finder window per call. Never retries: after a timeout Finder
/// may still create the window, so a second request could open two.
enum FinderWindowOpener {
    private static let queue = DispatchQueue(label: "TileLauncher.finder-window", qos: .userInitiated)
    private static let createTimeout: TimeInterval = 10
    private static let activateTimeout: TimeInterval = 5

    /// Call on main; `onFailure` is also delivered on main. A nil folder is Finder's unified Trash.
    static func openNewWindow(folder: URL?, ticket: SelectionTicket, onFailure: @escaping (String) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        queue.async {
            var step = FinderWindowRequest.Step.create
            do {
                let created = try send(FinderWindowRequest.makeCreateEvent(folder: folder), timeout: createTimeout)
                let window = try FinderWindowRequest.createdWindow(from: created)
                // Honor each explicit create, but a newer selection owns the focus.
                DispatchQueue.main.sync {
                    guard ticket.active else { return }
                    MainActor.assumeIsolated {
                        NSApp.yieldActivation(toApplicationWithBundleIdentifier: FinderWindowRequest.finderBundleID)
                    }
                }
                guard ticket.active else { return }
                step = .activate
                let activated = try send(FinderWindowRequest.makeActivateEvent(window: window), timeout: activateTimeout)
                try FinderWindowRequest.checkReply(activated)
            } catch {
                let message = FinderWindowRequest.failureMessage(error, step: step)
                DispatchQueue.main.async { if ticket.active { onFailure(message) } }
            }
        }
    }

    private static func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout)
    }
}
