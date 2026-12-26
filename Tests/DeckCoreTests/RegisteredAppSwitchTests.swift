import XCTest
@testable import DeckCore

final class RegisteredWindowPolicyTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID()

    private func window(_ id: UUID, _ desktop: WindowDesktop = .other, ordinary: Bool = true,
                        minimized: Bool? = false) -> RegisteredWindow {
        RegisteredWindow(id: id, desktop: desktop, ordinary: ordinary, minimized: minimized)
    }
    /// Every decision must hold for both enumeration orders.
    private func expect(_ windows: [RegisteredWindow], main: UUID? = nil, focused: UUID? = nil, recent: [UUID] = [],
                        peers: Bool = false, _ expected: RegisteredWindowPolicy.Decision,
                        file: StaticString = #filePath, line: UInt = #line) {
        for list in [windows, windows.reversed()] {
            let observation = RegisteredWindowObservation(windows: list, main: main, focused: focused, recent: recent,
                                                          hasUnverifiedPeers: peers)
            XCTAssertEqual(RegisteredWindowPolicy.decide(observation), expected, file: file, line: line)
        }
    }

    /// AC-023 — one window elsewhere is enough; main, focus and history are not required.
    func testOnlyWindowOnAnotherDesktopNeedsNoHistory() {
        expect([window(a)], .focus(a))
        expect([window(a), window(b, minimized: true)], .focus(a))
        expect([window(a), window(b, ordinary: false)], .focus(a))
    }
    /// AC-024 — a usable window on any visible desktop leaves the choice to macOS.
    func testCurrentWindowOpensOrdinarily() {
        expect([window(a), window(b, .current)], main: a, focused: a, recent: [a], .ordinaryOpen)
        expect([window(a), window(b, .current, ordinary: false)], main: a, .ordinaryOpen)
        // Minimized on the current desktop is not usable there.
        expect([window(a), window(b, .current, minimized: true)], .focus(a))
    }
    /// AC-025 — nothing confirmed: ordinary open.
    func testUnconfirmedStateOpensOrdinarily() {
        XCTAssertEqual(RegisteredWindowPolicy.decide(nil), .ordinaryOpen)
        expect([], .ordinaryOpen)
        expect([window(a, minimized: true)], main: a, .ordinaryOpen)
        expect([window(a, minimized: nil)], main: a, .ordinaryOpen)
        expect([window(a, ordinary: false)], main: a, .ordinaryOpen)
        expect([window(a, .unknown)], main: a, .ordinaryOpen)
        expect([window(a), window(b, .unknown)], main: a, .ordinaryOpen)
        expect([window(a), window(b, .current, minimized: nil)], main: a, .ordinaryOpen)
        expect([], peers: true, .ordinaryOpen)
    }
    /// AC-024 AC-025 — only the known floating subroles stay out of the
    /// observation; a missing, unknown or custom one stays in it.
    func testOnlyKnownFloatingSubrolesAreAuxiliary() {
        XCTAssertEqual(RegisteredWindowKind(subrole: "AXStandardWindow"), .standard)
        XCTAssertEqual(RegisteredWindowKind(subrole: "AXDialog"), .dialog)
        for subrole in [nil, "", "AXUnknown", "AXSystemDialog", "AXFutureWindow", "com.example.CustomWindow"] as [String?] {
            XCTAssertEqual(RegisteredWindowKind(subrole: subrole), .unidentified)
        }
        for subrole in ["AXFloatingWindow", "AXSystemFloatingWindow"] {
            XCTAssertEqual(RegisteredWindowKind(subrole: subrole), .auxiliary)
        }
    }
    /// AC-024 AC-025 — an unidentified visible window blocks even a valid main
    /// window elsewhere, and is never a target itself.
    func testUnidentifiedWindowPreventsForcedSwitch() {
        for minimized in [false, nil] as [Bool?] {
            expect([window(a), window(b, .current, ordinary: false, minimized: minimized)],
                   main: a, focused: a, recent: [a], .ordinaryOpen)
        }
        expect([window(b, ordinary: false)], main: b, peers: true, .ordinaryOpen)
        expect([window(a), window(b, ordinary: false)], peers: true, .ordinaryOpen)
    }
    /// AC-024 AC-025 — the classified kind decides, as in WindowTracker: a visible
    /// unknown or custom window blocks an eligible main window on another desktop,
    /// while a known auxiliary one is left out and does not.
    func testVisibleUnknownSubroleBlocksEligibleMainElsewhere() {
        func observed(_ subrole: String?) -> [RegisteredWindow] {
            let kind = RegisteredWindowKind(subrole: subrole)
            return [window(a)] + (kind == .auxiliary ? [] : [window(b, .current, ordinary: kind == .standard)])
        }
        for subrole in ["AXFutureWindow", "com.example.CustomWindow", "AXUnknown", "", nil] as [String?] {
            expect(observed(subrole), main: a, .ordinaryOpen)
        }
        for subrole in ["AXFloatingWindow", "AXSystemFloatingWindow"] {
            expect(observed(subrole), main: a, .focus(a))
        }
    }
    /// AC-026 — main, then focused, then really used; ineligible ones are skipped.
    func testRepresentativeOrder() {
        let all = [window(a), window(b), window(c)]
        expect(all, main: a, focused: b, recent: [c], .focus(a))
        expect(all, focused: b, recent: [c, a], .focus(b))
        expect(all, recent: [c, a], .focus(c))
        expect([window(a, minimized: true), window(b), window(c)], main: a, focused: b, recent: [c], .focus(b))
        expect([window(a, minimized: true), window(b, minimized: nil), window(c), window(UUID())],
               main: a, focused: b, recent: [a, c], .focus(c))
        expect(all, main: UUID(), recent: [b], .focus(b))
    }
    /// AC-026 — several windows without evidence are not settled by list order.
    func testSeveralWithoutEvidenceOpenOrdinarily() {
        expect([window(a), window(b)], .ordinaryOpen)
        expect([window(a), window(b, minimized: nil)], .ordinaryOpen)
        expect([window(a)], peers: true, .ordinaryOpen)
        expect([window(a)], main: a, peers: true, .focus(a))
    }
    /// AC-026 — history counts only real use, unlike the display order.
    func testTouchedListsOnlyUsedKeysNewestFirst() {
        var recency = Recency<String>()
        XCTAssertEqual(recency.touched(["x", "y"]), [])
        recency.touch("x"); recency.touch("z"); recency.touch("y")
        XCTAssertEqual(recency.touched(["w", "x", "y"]), ["y", "x"])
        XCTAssertEqual(recency.sorted(["w", "x", "y"]), ["y", "x", "w"])
        recency.retain(["x"])
        XCTAssertEqual(recency.touched(["x", "y"]), ["x"])
    }
}

final class RegisteredAppSelectionTests: XCTestCase {
    private let target = UUID()
    private var reply: ((RegisteredWindowObservation?) -> Void)!
    private var finish: ((RegisteredFocusResult) -> Void)!
    private var log: [String] = []
    private var alive = true

    private var elsewhere: RegisteredWindowObservation { observation(.other) }
    private func observation(_ desktop: WindowDesktop) -> RegisteredWindowObservation {
        RegisteredWindowObservation(windows: [RegisteredWindow(id: target, desktop: desktop, ordinary: true, minimized: false)])
    }
    private func start(_ ticket: SelectionTicket) {
        RegisteredAppSelection.run(ticket: ticket, sameProcess: { self.alive },
            observe: { self.log.append("observe"); self.reply = $0 },
            focus: { self.log.append($0 == self.target ? "focus" : "wrong"); self.finish = $1 },
            open: { self.log.append("open") },
            failure: { self.log.append("error:\($0)") })
    }

    /// AC-024 AC-025 — exactly one ordinary open, even for a repeated reply.
    func testOrdinaryOpenHappensOnce() {
        start(SelectionTicket())
        XCTAssertEqual(log, ["observe"])
        reply(nil); reply(nil); reply(elsewhere)
        XCTAssertEqual(log, ["observe", "open"])
    }
    /// AC-028 — an app that quit during the read is not launched again, even if a
    /// later reply arrives after a replacement looks alive.
    func testTerminationDuringReadEndsSilently() {
        for late in [nil, observation(.current), elsewhere] as [RegisteredWindowObservation?] {
            log = []; alive = true
            start(SelectionTicket())
            alive = false
            reply(late)
            alive = true
            reply(nil); reply(elsewhere)
            XCTAssertEqual(log, ["observe"])
        }
    }
    /// AC-028 — a failure caused by the app quitting is not reported.
    func testTerminationDuringSwitchIsSilent() {
        start(SelectionTicket())
        reply(elsewhere)
        alive = false
        finish(.failed(.closed))
        XCTAssertEqual(log, ["observe", "focus"])
    }
    /// AC-027 — a started switch reports once and never opens the app.
    func testFailedSwitchNeverOpens() {
        start(SelectionTicket())
        reply(elsewhere); reply(nil)
        finish(.failed(.minimized)); finish(.failed(.closed))
        XCTAssertEqual(log, ["observe", "focus", "error:minimized"])
    }
    /// AC-023 AC-028 — success and an app that quit are both silent.
    func testConfirmedAndCancelledAreSilent() {
        for result in [RegisteredFocusResult.confirmed, .cancelled] {
            log = []
            start(SelectionTicket())
            reply(elsewhere); finish(result)
            XCTAssertEqual(log, ["observe", "focus"])
        }
    }
    /// AC-028 — a newer selection silences results of either stage.
    func testNewSelectionSilencesLateResults() {
        let session = SelectionSession()
        start(session.begin())
        _ = session.begin()
        reply(elsewhere); reply(nil)
        XCTAssertEqual(log, ["observe"])

        log = []
        start(session.begin())
        reply(elsewhere)
        session.cancel()
        finish(.failed(.rejected))
        XCTAssertEqual(log, ["observe", "focus"])
    }
    /// AC-028 — only the newest ticket is active, in both directions.
    func testSessionKeepsOnlyNewestTicket() {
        let session = SelectionSession()
        let first = session.begin(), second = session.begin()
        XCTAssertFalse(first.active)
        XCTAssertTrue(second.active)
        first.cancel()
        XCTAssertTrue(second.active)
        session.cancel()
        XCTAssertFalse(second.active)
        XCTAssertTrue(session.begin().active)
    }
}

/// The operation boundary WindowTracker uses for recent windows and menus.
final class DirectWindowRaiseTests: XCTestCase {
    /// Runs with a selection change arriving while `cancelDuring` is waiting.
    private func submit(minimized: Bool = true, restores: Bool = true,
                        cancelDuring: String? = nil) -> (DirectWindowRaise.Outcome, [String]) {
        let ticket = SelectionTicket()
        var log: [String] = []
        func operation(_ name: String) {
            log.append(name)
            if name == cancelDuring { ticket.cancel() }
        }
        let outcome = DirectWindowRaise.run(ticket: ticket,
            minimized: { operation("read"); return minimized }, restore: { operation("restore"); return restores },
            setMain: { operation("main") }, raise: { operation("raise") })
        return (outcome, log)
    }
    /// AC-027 — a directly chosen minimized recent window is still restored.
    func testDirectSelectionKeepsRestore() {
        XCTAssertTrue(submit() == (.raised, ["read", "restore", "main", "raise"]))
        XCTAssertTrue(submit(minimized: false) == (.raised, ["read", "main", "raise"]))
        XCTAssertTrue(submit(restores: false) == (.restoreFailed, ["read", "restore"]))
    }
    /// AC-028 — a change during one operation prevents every following one.
    func testCancellationBetweenOperations() {
        let order = ["read", "restore", "main", "raise"]
        for (index, name) in order.enumerated() {
            XCTAssertTrue(submit(cancelDuring: name) == (.superseded, Array(order[...index])), name)
        }
    }
    /// AC-028 — the delayed second raise has the same boundary and no restore.
    func testDelayedRaiseStopsAfterMain() {
        let ticket = SelectionTicket()
        var log: [String] = []
        XCTAssertEqual(DirectWindowRaise.run(ticket: ticket, setMain: { log.append("main"); ticket.cancel() },
                                             raise: { log.append("raise") }), .superseded)
        XCTAssertEqual(DirectWindowRaise.run(ticket: ticket, setMain: { log.append("main") },
                                             raise: { log.append("raise") }), .superseded)
        XCTAssertEqual(log, ["main"])
    }
}

final class RegisteredFocusSequenceTests: XCTestCase {
    private static let raised = ["main", "read", "raise"]

    /// Hand-driven platform: `step()` runs the next main/delayed block.
    private final class Harness {
        var facts = RegisteredFocusFacts(sameProcess: true, permitted: true, hidden: false, windowExists: true,
                                         minimized: false, desktop: .other, currentWindowAppeared: false)
        var accepts = true
        var status: (Int) -> WindowFocusStatus = { _ in .confirmed }
        var onRead: () -> Void = {}
        /// Something that happens while the named operation is waiting.
        var during: [String: () -> Void] = [:]
        var log: [String] = []
        var results: [RegisteredFocusResult] = []
        private var pending: [() -> Void] = []
        let ticket = SelectionTicket()

        private func operation(_ name: String) { log.append(name); during[name]?() }
        func start() {
            let platform = RegisteredFocusSequence.Platform(
                sameProcess: { self.facts.sameProcess }, hidden: { self.facts.hidden },
                facts: { let facts = self.facts; self.onRead(); return facts },
                setMain: { self.operation("main") },
                minimized: { self.operation("read"); return self.facts.minimized },
                raise: { self.operation("raise") },
                activate: { self.operation("activate"); return self.accepts },
                status: { self.operation("verify"); return self.status($0) },
                main: { self.pending.append($0) }, after: { self.pending.append($1) })
            RegisteredFocusSequence.start(ticket: ticket, platform: platform) { self.results.append($0) }
        }
        func step() { if !pending.isEmpty { pending.removeFirst()() } }
        func drain() { while !pending.isEmpty { step() } }
    }

    /// AC-023 — raise, activate, raise again, then confirm.
    func testSwitchOrder() {
        let run = Harness()
        run.start(); run.drain()
        XCTAssertEqual(run.log, Self.raised + ["activate"] + Self.raised + ["verify"])
        XCTAssertEqual(run.results, [.confirmed])
    }
    /// AC-028 — a new selection or the app quitting while one operation waits
    /// prevents the next one, in the first and in the delayed raise.
    func testChangeBetweenOperationsStopsTheNext() {
        for delayed in [false, true] {
            for name in ["main", "read", "raise"] {
                for quits in [false, true] {
                    let run = Harness()
                    let arm = {
                        run.during[name] = { if quits { run.facts.sameProcess = false } else { run.ticket.cancel() } }
                    }
                    if !delayed { arm() }
                    run.start()
                    if delayed { run.step(); arm() }
                    run.drain()
                    let stopped = Array(Self.raised[...Self.raised.firstIndex(of: name)!])
                    XCTAssertEqual(run.log, (delayed ? Self.raised + ["activate"] : []) + stopped, "\(name) \(quits)")
                    XCTAssertEqual(run.results, quits ? [.cancelled] : [], "\(name) \(quits)")
                    run.during = [:]
                }
            }
        }
    }
    /// AC-027 — minimized, unreadable or hidden while AXMain waits: no raise.
    func testStateIsReadAgainRightBeforeRaise() {
        let cases: [((inout RegisteredFocusFacts) -> Void, [String], RegisteredFocusFailure)] = [
            ({ $0.minimized = true }, ["main", "read"], .minimized),
            ({ $0.minimized = nil }, ["main", "read"], .minimizedUnknown),
            ({ $0.hidden = true }, ["main"], .hidden)]
        for (change, log, failure) in cases {
            let run = Harness()
            run.during["main"] = { change(&run.facts) }
            run.start(); run.drain()
            XCTAssertEqual(run.log, log)
            XCTAssertEqual(run.results, [.failed(failure)])
            run.during = [:]
        }
    }
    /// AC-028 — a status read finished after the app quit or a new selection
    /// neither confirms nor fails the switch.
    func testChangeDuringVerification() {
        for status in [WindowFocusStatus.confirmed, .closed, .unconfirmed] {
            for quits in [false, true] {
                let run = Harness()
                run.status = { _ in status }
                run.during["verify"] = { if quits { run.facts.sameProcess = false } else { run.ticket.cancel() } }
                run.start(); run.drain()
                XCTAssertEqual(run.results, quits ? [.cancelled] : [])
                run.during = [:]
            }
        }
    }
    /// AC-027 — anything uncertain right before the first raise stops everything.
    func testFirstRaiseGuards() {
        let cases: [((inout RegisteredFocusFacts) -> Void, RegisteredFocusResult)] = [
            ({ $0.minimized = true }, .failed(.minimized)),
            ({ $0.minimized = nil }, .failed(.minimizedUnknown)),
            ({ $0.windowExists = false }, .failed(.closed)),
            ({ $0.hidden = true }, .failed(.hidden)),
            ({ $0.permitted = false }, .failed(.permission)),
            ({ $0.desktop = .unknown }, .failed(.desktopChanged)),
            ({ $0.currentWindowAppeared = true }, .failed(.desktopChanged)),
            ({ $0.sameProcess = false }, .cancelled)]
        for (change, expected) in cases {
            let run = Harness()
            change(&run.facts)
            run.start(); run.drain()
            XCTAssertEqual(run.log, [])
            XCTAssertEqual(run.results, [expected])
        }
    }
    /// AC-027 — minimized between the raises: no second raise, no restore.
    func testDelayedRaiseChecksAgain() {
        for (minimized, expected) in [(true, RegisteredFocusFailure.minimized), (nil, .minimizedUnknown)] as [(Bool?, RegisteredFocusFailure)] {
            let run = Harness()
            run.start(); run.step()
            run.facts.minimized = minimized
            run.drain()
            XCTAssertEqual(run.log, Self.raised + ["activate"])
            XCTAssertEqual(run.results, [.failed(expected)])
        }
    }
    /// AC-023 — the visible desktop is expected to change after the first raise.
    func testDesktopChangeAfterFirstRaiseContinues() {
        let run = Harness()
        run.start(); run.step()
        run.facts.desktop = .current
        run.facts.currentWindowAppeared = true
        run.drain()
        XCTAssertEqual(run.results, [.confirmed])
    }
    /// AC-027 — a hidden app is not revealed and a refused activation ends the run.
    func testActivationGuards() {
        let hidden = Harness()
        hidden.start()
        hidden.facts.hidden = true
        hidden.drain()
        XCTAssertEqual(hidden.log, Self.raised)
        XCTAssertEqual(hidden.results, [.failed(.hidden)])

        let refused = Harness()
        refused.accepts = false
        refused.start(); refused.drain()
        XCTAssertEqual(refused.log, Self.raised + ["activate"])
        XCTAssertEqual(refused.results, [.failed(.rejected)])
    }
    /// AC-027 — verification is bounded by the shared status rule and fails once.
    func testVerificationEndsOnce() {
        let run = Harness()
        run.status = { attempt in
            WindowFocusStatus.evaluate(targetExists: true, frontmost: true, focused: true, desktop: .other, attempt: attempt)
        }
        run.start(); run.drain()
        XCTAssertEqual(run.log.filter { $0 == "raise" }.count, 2)
        XCTAssertEqual(run.log.filter { $0 == "verify" }.count, 8)
        XCTAssertEqual(run.results, [.failed(.unconfirmed)])
    }
    /// AC-028 — a new selection stops every later step, whatever stage it hits.
    func testCancellationAtEveryStage() {
        let expected: [[String]] = [Self.raised, Self.raised + ["activate"],
                                    Self.raised + ["activate"] + Self.raised + ["verify"]]
        for (steps, log) in expected.enumerated() {
            let run = Harness()
            run.status = { _ in .retry }
            run.start()
            for _ in 0..<steps { run.step() }
            run.ticket.cancel()
            run.drain()
            XCTAssertEqual(run.log, log)
            XCTAssertEqual(run.results, [])
        }
        // Cancelled while the state was being read, just before the raise.
        let reading = Harness()
        reading.onRead = { reading.ticket.cancel() }
        reading.start(); reading.drain()
        XCTAssertEqual(reading.log, [])
        XCTAssertEqual(reading.results, [])
        reading.onRead = {}
    }
    /// AC-028 — the app quitting mid-switch ends it as cancelled, not as an error.
    func testTerminationCancels() {
        for steps in 0...2 {
            let run = Harness()
            run.status = { _ in .retry }
            run.start()
            for _ in 0..<steps { run.step() }
            run.facts.sameProcess = false
            run.drain()
            XCTAssertEqual(run.results, [.cancelled])
        }
    }
}
