import AppKit
import ApplicationServices
import DeckCore

private struct TrackedWindow {
    var element: AXUIElement?
    var item: WindowItem
}

private typealias WindowFocusRequest = SelectionTicket

/// Handles read for one registered-app selection, used only by that selection.
private struct RegisteredWindowHandles {
    let ticket: SelectionTicket
    let windows: [UUID: (element: AXUIElement, number: CGWindowID)]
    /// This app's windows already on a visible desktop when it was observed.
    let current: Set<CGWindowID>
}

/// AX and WindowServer reads stay off the main thread. A partial AX list on a
/// different Space is not a closed-window notification.
final class WindowTracker {
    var onChange: (([WindowItem]) -> Void)?
    var onFocusConfirmed: ((WindowItem) -> Void)?
    private let queue = DispatchQueue(label: "TileLauncher.accessibility", qos: .userInitiated)
    private let desktops = DesktopWindows()
    private var apps: [pid_t: AppItem] = [:]
    private var windows: [pid_t: [TrackedWindow]] = [:]
    private var observers: [pid_t: AXObserver] = [:]
    private var destroyed: [pid_t: Set<CGWindowID>] = [:]
    private var recency = Recency<UUID>()
    private var activePID: pid_t = 0
    private var enabled = false
    private var pending: [pid_t: DispatchWorkItem] = [:]
    private var applicationIDs: [pid_t: UUID] = [:]
    /// Shared with every other selection in AppDelegate, so the newest one wins
    /// in both directions.
    let selections = SelectionSession()
    private var registeredHandles: RegisteredWindowHandles?
    private var readRetries: [pid_t: DispatchWorkItem] = [:]
    private var retryBudgets: [pid_t: AXReadRetryBudget] = [:]
    private let applicationEvents = [kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification]
    /// App-level notifications that failed transiently and still need a retry.
    private var observerPending: [pid_t: [String]] = [:]
    private lazy var settles: WindowSettleScheduler = {
        let queue = self.queue
        return WindowSettleScheduler(
            schedule: { delay, work in queue.asyncAfter(deadline: .now() + delay, execute: work) },
            tracking: { [weak self] pid in self.map { $0.enabled && $0.apps[pid] != nil } ?? false },
            read: { [weak self] pid in self?.settleRead(pid) ?? false })
    }()
    private let windowEvents = [kAXUIElementDestroyedNotification, kAXTitleChangedNotification,
                                kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
                                kAXMovedNotification, kAXResizedNotification]

    func synchronize(apps list: [AppItem], active: pid_t?, trusted: Bool) {
        queue.async {
            self.activePID = active ?? 0
            self.enabled = trusted
            let newApps = Dictionary(uniqueKeysWithValues: list.map { ($0.pid, $0) })
            for pid in Set(self.apps.keys).subtracting(newApps.keys) { self.remove(pid) }
            self.apps = newApps
            if !trusted {
                self.settles.cancelAll()
                for pid in Array(self.readRetries.keys) { self.cancelReadRetry(pid, reset: true) }
                for pid in Array(self.observers.keys) { self.remove(pid) }
                self.windows.removeAll()
                self.publish()
                return
            }
            self.refreshDesktops()
            let ordered = list.sorted { ($0.pid == active) && ($1.pid != active) }
            for app in ordered {
                self.observe(app.pid)
                self.refresh(app.pid, focusEvent: app.pid == active)
            }
            self.publish()
        }
    }
    func activate(_ app: AppItem) {
        queue.async {
            self.cancelReadRetry(app.pid, reset: true)
            self.activePID = app.pid
            self.apps[app.pid] = app
            guard self.enabled else { return }
            self.refreshDesktops()
            self.observe(app.pid)
            self.refresh(app.pid, focusEvent: true)
            self.publish()
        }
    }
    /// After this process launched or activated without a real window: a few
    /// bounded rereads of it alone, even after a successful empty AX list.
    /// One allowance per living process; repeated events do not extend it.
    func settle(pid: pid_t, process: NSRunningApplication) {
        guard process.processIdentifier == pid else { return }
        queue.async {
            // Alive means this same process still owns the PID, not merely a reused number.
            self.settles.arm(pid, hasRealWindow: self.hasRealWindow(pid), isAlive: {
                !process.isTerminated && NSRunningApplication(processIdentifier: pid)?.isEqual(process) == true
            })
        }
    }
    private func hasRealWindow(_ pid: pid_t) -> Bool {
        windows[pid]?.contains { !$0.item.isApplication } == true
    }
    private func settleRead(_ pid: pid_t) -> Bool {
        #if TILE_LAUNCHER_DIAGNOSTICS
        // Debug validation only: replaces the AX/WindowServer read, keeps publish.
        if let settleReadOverride {
            windows[pid] = settleReadOverride(pid).map { TrackedWindow(element: nil, item: $0) }
            publish()
            return hasRealWindow(pid)
        }
        #endif
        observe(pid)
        refreshDesktops(target: pid)
        refresh(pid, focusEvent: activePID == pid)
        publish()
        return hasRealWindow(pid)
    }
    func focus(id: UUID, completion: @escaping (String?) -> Void) {
        // Taken at the press: a selection made before the worker runs wins.
        let request = selections.begin()
        queue.async {
            guard request.active else { return }
            let complete: (String?) -> Void = { message in
                if request.active { completion(message) }
            }
            guard self.enabled, AXIsProcessTrusted(),
                  let target = self.windows.values.joined().first(where: { $0.item.id == id }) else {
                DispatchQueue.main.async { complete("창에 접근할 수 없습니다. 접근성 권한과 창 상태를 확인해 주세요.") }
                return
            }
            self.refreshDesktops()
            if target.item.isApplication {
                DispatchQueue.main.async {
                    guard request.active else { return }
                    guard let app = target.item.runningApplication, !app.isTerminated else {
                        complete("앱이 종료되었습니다."); return
                    }
                    NSApp.yieldActivation(to: app)
                    complete(app.activate(options: []) ? nil : "앱을 활성화하지 못했습니다.")
                }
                return
            }
            if let number = target.item.windowID, self.desktops.valid,
               self.desktops.records[number]?.pid != target.item.pid {
                DispatchQueue.main.async { complete("이 창이 닫혔습니다.") }
                return
            }
            if let element = target.element, self.isInvalid(element) {
                DispatchQueue.main.async { complete("이 창이 닫혔거나 응답하지 않습니다.") }
                return
            }
            // Let AppKit/AX and the Dock coordinate visibility and transitions.
            // WindowServer's direct Space setter can leave both Spaces visible.
            self.resolveFocus(target, request: request, attempt: 0, delay: 0, completion: complete)
        }
    }
    private func resolveFocus(_ target: TrackedWindow, request: WindowFocusRequest, attempt: Int, delay: TimeInterval,
                              completion: @escaping (String?) -> Void) {
        queue.asyncAfter(deadline: .now() + delay) {
            guard request.active else { return }
            guard self.enabled, AXIsProcessTrusted() else {
                DispatchQueue.main.async { completion("접근성 권한이 해제되었습니다.") }; return
            }
            self.refreshDesktops()
            if let number = target.item.windowID, self.desktops.valid,
               self.desktops.records[number]?.pid != target.item.pid {
                DispatchQueue.main.async { completion("이 창이 닫혔습니다.") }; return
            }
            self.refresh(target.item.pid, focusEvent: false)
            let match = self.windows[target.item.pid]?.first { $0.item.id == target.item.id }
            if let element = match?.element ?? target.element, !self.isInvalid(element) {
                self.raise(element, item: target.item, request: request, completion: completion)
                return
            }
            if attempt < 4 {
                if attempt == 0 {
                    // Safari can own the menu bar while its restored window is
                    // still off-Space and absent from AXWindows. Re-activating an
                    // already-active app may not reveal that window. Establish
                    // a real cooperative handoff once, then resolve the same ID.
                    DispatchQueue.main.async {
                        guard request.active else { return }
                        guard let app = NSRunningApplication(processIdentifier: target.item.pid), !app.isTerminated else {
                            completion("앱이 종료되었습니다."); return
                        }
                        if !NSApp.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() { NSApp.activate() }
                        self.handoffForMissingWindow(app, target: target, request: request,
                                                     attempt: 0, completion: completion)
                    }
                } else {
                    self.resolveFocus(target, request: request, attempt: attempt + 1, delay: 0.2, completion: completion)
                }
            } else {
                DispatchQueue.main.async {
                    completion("이 앱이 해당 창의 제어 정보를 제공하지 않았습니다. 해당 데스크탑에서 창을 한 번 연 뒤 다시 선택해 주세요.")
                }
            }
        }
    }
    private func handoffForMissingWindow(_ app: NSRunningApplication, target: TrackedWindow,
                                         request: WindowFocusRequest, attempt: Int,
                                         completion: @escaping (String?) -> Void) {
        // Main-thread run-loop turns allow the source activation to complete.
        // No panel close/pin, synthetic key release, app reopen or Space setter.
        guard request.active else { return }
        guard !app.isTerminated else { completion("앱이 종료되었습니다."); return }
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let decision = WindowActivationHandoff.evaluate(sourceActive: NSApp.isActive,
            sourceFrontmost: frontmost == getpid(), targetActive: app.isActive, attempt: attempt)
        if decision == .wait {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                self?.handoffForMissingWindow(app, target: target, request: request,
                                             attempt: attempt + 1, completion: completion)
            }
            return
        }
        NSApp.yieldActivation(to: app)
        let accepted = decision == .cooperative
            ? app.activate(from: NSRunningApplication.current, options: [])
            : app.activate(options: [])
        guard accepted else { completion("앱을 활성화하지 못했습니다."); return }
        resolveFocus(target, request: request, attempt: 1, delay: 0.2, completion: completion)
    }
    private func raise(_ element: AXUIElement, item: WindowItem, request: WindowFocusRequest, completion: @escaping (String?) -> Void) {
        // Establish the intended window before app activation so macOS does not
        // choose a different main window/Space for an app with several windows.
        switch DirectWindowRaise.run(ticket: request,
            minimized: { self.value(element, kAXMinimizedAttribute) as? Bool == true },
            restore: { AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success },
            setMain: { self.setMain(element) }, raise: { self.performRaise(element) }) {
        case .superseded: return
        case .restoreFailed:
            DispatchQueue.main.async { completion("이 앱의 최소화된 창을 복원하지 못했습니다.") }
            return
        case .raised: break
        }
        DispatchQueue.main.async {
            guard request.active else { return }
            guard let app = NSRunningApplication(processIdentifier: item.pid), !app.isTerminated else {
                completion("앱이 종료되었습니다."); return
            }
            NSApp.yieldActivation(to: app)
            guard app.activate(options: []) else { completion("앱을 활성화하지 못했습니다."); return }
            self.queue.asyncAfter(deadline: .now() + 0.12) {
                guard DirectWindowRaise.run(ticket: request, setMain: { self.setMain(element) },
                                            raise: { self.performRaise(element) }) == .raised else { return }
                self.verifyFocus(element, item: item, request: request, attempt: 0, completion: completion)
            }
        }
    }
    private func setMain(_ element: AXUIElement) {
        _ = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
    }
    private func performRaise(_ element: AXUIElement) {
        _ = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }
    private func verifyFocus(_ element: AXUIElement, item: WindowItem, request: WindowFocusRequest, attempt: Int,
                             completion: @escaping (String?) -> Void) {
        guard request.active else { return }
        switch focusStatus(element, item: item, attempt: attempt) {
        case .confirmed: DispatchQueue.main.async { [weak self] in
            guard request.active else { return }
            self?.onFocusConfirmed?(item)
            completion(nil)
        }
        case .closed: DispatchQueue.main.async { completion("이 창이 닫혔습니다.") }
        case .unconfirmed:
            DispatchQueue.main.async {
                completion("선택한 창으로 전환됐는지 확인하지 못했습니다. 해당 데스크탑에서 창 상태를 확인해 주세요.")
            }
        case .retry:
            queue.asyncAfter(deadline: .now() + 0.15) {
                self.verifyFocus(element, item: item, request: request, attempt: attempt + 1, completion: completion)
            }
        }
    }
    /// `confirmsDesktop`: a registered app must be seen on a visible desktop; a
    /// recent window still accepts public AX confirmation when that is unknown.
    private func focusStatus(_ element: AXUIElement, item: WindowItem, attempt: Int,
                             confirmsDesktop: Bool = false) -> WindowFocusStatus {
        // A registered switch asks only about its own app on each attempt.
        refreshDesktops(target: confirmsDesktop ? item.pid : nil)
        let app = AXUIElementCreateApplication(item.pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let focused = value(app, kAXFocusedWindowAttribute)
        let matches = focused.map { CFGetTypeID($0) == AXUIElementGetTypeID() && CFEqual($0, element) } ?? false
        let exists = desktops.valid ? item.windowID.map { desktops.records[$0]?.pid == item.pid } : nil
        let desktop = desktops.desktop(for: item.windowID)
        return WindowFocusStatus.evaluate(targetExists: exists,
            frontmost: value(app, kAXFrontmostAttribute) as? Bool == true, focused: matches,
            desktop: confirmsDesktop && desktop == .unknown ? .other : desktop, attempt: attempt)
    }

    // MARK: Registered app (D-093, D-094)

    /// Reads only this process, once, on the worker. Replies on the main thread;
    /// nil means the ordinary open. Published windows and MRU stay untouched.
    func observeRegistered(_ process: RegisteredProcess, ticket: SelectionTicket,
                           reply: @escaping (RegisteredWindowObservation?) -> Void) {
        queue.async {
            guard ticket.active else { return }
            let observation = self.readRegistered(process, ticket: ticket)
            DispatchQueue.main.async { reply(observation) }
        }
    }
    private func readRegistered(_ process: RegisteredProcess, ticket: SelectionTicket) -> RegisteredWindowObservation? {
        registeredHandles = nil
        let pid = process.pid
        guard enabled, AXIsProcessTrusted(), process.isSame(), !process.isHidden() else { return nil }
        refreshDesktops(target: pid)
        guard desktops.valid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var rawWindows: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &rawWindows)
        guard (result == .success && rawWindows is [AXUIElement]) || result == .noValue else { return nil }
        let listed = rawWindows as? [AXUIElement] ?? []
        let main = windowReference(app, kAXMainWindowAttribute)
        let focused = windowReference(app, kAXFocusedWindowAttribute)
        guard main.answered, focused.answered else { return nil }
        // Windows of another desktop are often missing from AXWindows. The main
        // and focused windows and handles kept from earlier reads can still answer.
        let tracked = windows[pid, default: []]
        var elements: [AXUIElement] = []
        for element in listed + [main.element, focused.element].compactMap({ $0 }) + tracked.compactMap(\.element) {
            if !elements.contains(where: { CFEqual($0, element) }) { elements.append(element) }
        }
        var found: [RegisteredWindow] = []
        var handles: [UUID: (element: AXUIElement, number: CGWindowID)] = [:]
        var described: Set<CGWindowID> = []
        var mainID: UUID?, focusedID: UUID?
        var unverified = false
        for element in elements {
            guard ticket.active else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.15)
            guard let attributes = windowAttributes(element) else { return nil }
            guard attributes[0] as? String == kAXWindowRole else { continue }
            let number = desktops.id(for: element, pid: pid, bounds: Self.bounds(position: attributes[4], size: attributes[5]))
            if let number { described.insert(number) }
            let kind = RegisteredWindowKind(subrole: attributes[1] as? String)
            guard kind != .auxiliary else { continue }
            let presented = number.flatMap { desktops.records[$0]?.isCandidate } == true
            // A kept handle whose window is gone or ordered out is not a window here.
            if !presented, kind == .unidentified || !listed.contains(where: { CFEqual($0, element) }) { continue }
            let desktop = desktops.desktop(for: number)
            // On a visible desktop it blocks the switch by itself; elsewhere it
            // is one more window that could have been the intended one.
            if kind == .unidentified, desktop == .other, attributes[3] as? Bool != true { unverified = true }
            // History belongs to this exact element, never to a reused window number.
            let id = tracked.first { $0.element.map { CFEqual($0, element) } ?? false }?.item.id ?? UUID()
            if let reference = main.element, CFEqual(reference, element) { mainID = id }
            if let reference = focused.element, CFEqual(reference, element) { focusedID = id }
            found.append(RegisteredWindow(id: id, desktop: desktop, ordinary: presented && kind == .standard,
                                          minimized: attributes[3] as? Bool))
            if let number { handles[id] = (element, number) }
        }
        for record in desktops.records.values where record.pid == pid && record.isCandidate && !described.contains(record.id) {
            if desktops.desktop(for: record.id) == .current {
                // Something of this app is visible here that AX did not describe.
                if record.onScreen { return nil }
            } else { unverified = true }
        }
        guard process.isSame(), !process.isHidden() else { return nil }
        registeredHandles = RegisteredWindowHandles(ticket: ticket, windows: handles, current: currentWindows(of: pid))
        return RegisteredWindowObservation(windows: found, main: mainID, focused: focusedID,
                                           recent: recency.touched(found.map(\.id)), hasUnverifiedPeers: unverified)
    }
    private func windowReference(_ app: AXUIElement, _ key: String) -> (answered: Bool, element: AXUIElement?) {
        var raw: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, key as CFString, &raw)
        guard result == .success, let value = raw, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return (result != .cannotComplete, nil)
        }
        return (true, (value as! AXUIElement))
    }
    private func currentWindows(of pid: pid_t) -> Set<CGWindowID> {
        Set(desktops.records.values.filter {
            $0.pid == pid && $0.isCandidate && $0.onScreen && desktops.desktop(for: $0.id) == .current
        }.map(\.id))
    }
    /// Brings forward the window this selection observed. Never restores a
    /// minimized window and never opens the app. Completes on the main thread.
    func focusRegistered(_ process: RegisteredProcess, window id: UUID, ticket: SelectionTicket,
                         completion: @escaping (RegisteredFocusResult) -> Void) {
        queue.async {
            guard ticket.active else { return }
            let observed = self.registeredHandles
            self.registeredHandles = nil
            guard let handles = observed, handles.ticket === ticket, let target = handles.windows[id] else {
                DispatchQueue.main.async { completion(.failed(.closed)) }
                return
            }
            let item = WindowItem(id: id, pid: process.pid, appName: self.apps[process.pid]?.name ?? "", appURL: nil,
                                  title: "", minimized: false, windowID: target.number)
            let platform = RegisteredFocusSequence.Platform(
                sameProcess: process.isSame, hidden: process.isHidden,
                facts: { self.registeredFacts(process, target: target, knownCurrent: handles.current) },
                setMain: { self.setMain(target.element) },
                minimized: { self.value(target.element, kAXMinimizedAttribute) as? Bool },
                raise: { self.performRaise(target.element) },
                activate: process.activate,
                status: { self.focusStatus(target.element, item: item, attempt: $0, confirmsDesktop: true) },
                main: { work in DispatchQueue.main.async { work() } },
                after: { delay, work in self.queue.asyncAfter(deadline: .now() + delay) { work() } })
            RegisteredFocusSequence.start(ticket: ticket, platform: platform) { result in
                DispatchQueue.main.async {
                    guard ticket.active else { return }
                    // The app may have quit while this waited for the main queue.
                    let outcome = process.isSame() ? result : .cancelled
                    if outcome == .confirmed { self.onFocusConfirmed?(item) }
                    completion(outcome)
                }
            }
        }
    }
    private func registeredFacts(_ process: RegisteredProcess, target: (element: AXUIElement, number: CGWindowID),
                                 knownCurrent: Set<CGWindowID>) -> RegisteredFocusFacts {
        let pid = process.pid
        // No AX message to a process that is no longer the selected one.
        guard process.isSame() else {
            return RegisteredFocusFacts(sameProcess: false, permitted: true, hidden: false, windowExists: false,
                                        minimized: nil, desktop: .unknown, currentWindowAppeared: false)
        }
        refreshDesktops(target: pid)
        AXUIElementSetMessagingTimeout(target.element, 0.15)
        let attributes = windowAttributes(target.element)
        let frame = attributes.flatMap { Self.bounds(position: $0[4], size: $0[5]) }
        let role = attributes.flatMap { $0[0] as? String }
        // An unanswered read is an unknown state, not a closed window.
        let exists = desktops.valid && desktops.records[target.number]?.pid == pid
            && (attributes == nil || (role == kAXWindowRole
                && desktops.id(for: target.element, pid: pid, bounds: frame) == target.number))
        return RegisteredFocusFacts(
            sameProcess: process.isSame(), permitted: enabled && AXIsProcessTrusted(), hidden: process.isHidden(),
            windowExists: exists, minimized: attributes.flatMap { $0[3] as? Bool },
            desktop: desktops.desktop(for: target.number),
            currentWindowAppeared: !currentWindows(of: pid).subtracting(knownCurrent).subtracting([target.number]).isEmpty)
    }
    /// One global WindowServer snapshot always rebuilds every record. `target`
    /// limits only the per-window ordering queries to that process; readers of
    /// `orderedIn` use the PID they refreshed and other paths refresh first.
    private func refreshDesktops(target: pid_t? = nil) {
        desktops.trackedPIDs = target.map { [$0] } ?? Set(apps.keys)
        desktops.knownWindowIDs = Set(windows.values.joined().compactMap(\.item.windowID))
        desktops.refresh()
    }
    private func windowAttributes(_ element: AXUIElement) -> [CFTypeRef?]? {
        WindowAttributeReader.read(element)
    }
    private func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }
    private func isInvalid(_ element: AXUIElement) -> Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .invalidUIElement
    }
    private func observe(_ pid: pid_t) {
        if let observer = observers[pid] {
            // An observer object is not proof of subscription: a starting app may
            // reject registration transiently. Retry only those names.
            if let names = observerPending[pid] { register(names, pid: pid, observer: observer) }
            return
        }
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, context in
            guard let context else { return }
            let owner = Unmanaged<WindowTracker>.fromOpaque(context).takeUnretainedValue()
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            owner.schedule(pid, element: element, notification: notification as String)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        observers[pid] = observer
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        register(applicationEvents, pid: pid, observer: observer)
    }
    private func register(_ names: [String], pid: pid_t, observer: AXObserver) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let results = names.map { name in
            (name: name, code: AXObserverAddNotification(observer, app, name as CFString,
                                                         Unmanaged.passUnretained(self).toOpaque()).rawValue)
        }
        let pending = AXNotificationRegistration.pending(results)
        observerPending[pid] = pending.isEmpty ? nil : pending
    }
    private func schedule(_ pid: pid_t, element: AXUIElement, notification: String) {
        queue.async { [self] in
            let pid = pid != 0 ? pid : self.windows.first(where: { entry in
                entry.value.contains { $0.element.map { CFEqual($0, element) } ?? false }
            })?.key ?? 0
            guard self.enabled, self.apps[pid] != nil else { return }
            if notification == kAXUIElementDestroyedNotification {
                let matches = self.windows[pid, default: []].filter { $0.element.map { CFEqual($0, element) } ?? false }
                for match in matches {
                    if let id = match.item.windowID { self.destroyed[pid, default: []].insert(id) }
                }
                self.windows[pid]?.removeAll { window in matches.contains { $0.item.id == window.item.id } }
                self.publish()
            }
            let focused = notification == kAXFocusedWindowChangedNotification
            // Do not coalesce focus events with title/minimize notifications:
            // each focus change contributes to the user's global MRU order.
            if focused {
                self.refreshDesktops()
                self.refresh(pid, focusEvent: pid == self.activePID)
                self.publish()
                return
            }
            self.pending[pid]?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pending[pid] = nil
                self.refreshDesktops()
                self.refresh(pid, focusEvent: false)
                self.publish()
            }
            self.pending[pid] = work
            self.queue.asyncAfter(deadline: .now() + 0.1, execute: work)
        }
    }
    private func refresh(_ pid: pid_t, focusEvent: Bool) {
        guard enabled, let appInfo = apps[pid] else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var rawWindows: CFTypeRef?
        let readResult = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &rawWindows)
        let elements = rawWindows as? [AXUIElement] ?? []
        let axComplete = (readResult == .success && rawWindows is [AXUIElement]) || readResult == .noValue
        // A busy/hung app already used its timeout on the list. Do not spend a
        // further timeout per known window; keep them until the app answers.
        var unresponsive = readResult == .cannotComplete
        defer {
            if unresponsive { scheduleReadRetry(pid, focusEvent: focusEvent) }
            else { cancelReadRetry(pid, reset: true) }
        }
        func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            guard !unresponsive else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.15)
            var raw: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, key as CFString, &raw)
            if result == .cannotComplete { unresponsive = true }
            return result == .success ? raw : nil
        }
        let applicationHidden = NSRunningApplication(processIdentifier: pid)?.isHidden == true
        let old = windows[pid] ?? []
        var next: [TrackedWindow] = []
        if desktops.valid {
            destroyed[pid] = destroyed[pid, default: []].filter { desktops.records[$0]?.pid == pid }
        }
        for element in elements {
            AXUIElementSetMessagingTimeout(element, 0.15)
            // One timed-out window means the app is busy: stop asking for this
            // refresh and keep the remaining known windows as they were.
            guard let attributes = windowAttributes(element) else { unresponsive = true; break }
            let role = attributes[0] as? String
            let subrole = attributes[1] as? String
            guard role == kAXWindowRole,
                  subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole else { continue }
            let frame = Self.bounds(position: attributes[4], size: attributes[5])
            let number = desktops.id(for: element, pid: pid, bounds: frame)
            let prior = old.first { entry in
                (number != nil && entry.item.windowID == number) || (entry.element.map { CFEqual($0, element) } ?? false)
            }
            let id = prior?.item.id ?? UUID()
            if next.contains(where: { $0.item.id == id }) { continue }
            if let number { destroyed[pid]?.remove(number) }
            let title = (attributes[2] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "제목 없는 창"
            let item = WindowItem(id: id, pid: pid, appName: appInfo.name, appURL: appInfo.url,
                                  title: title, minimized: attributes[3] as? Bool ?? false,
                                  windowID: number ?? prior?.item.windowID, appID: appInfo.id,
                                  desktop: desktops.desktop(for: number ?? prior?.item.windowID),
                                  bounds: (number ?? prior?.item.windowID).flatMap { desktops.records[$0]?.bounds }
                                      ?? frame ?? prior?.item.bounds)
            next.append(TrackedWindow(element: element, item: item))
            if prior?.element == nil, let observer = observers[pid] {
                for key in windowEvents {
                    _ = AXObserverAddNotification(observer, element, key as CFString, Unmanaged.passUnretained(self).toOpaque())
                }
            }
        }
        // Preserve off-Space AX handles/titles and MRU IDs until there is positive
        // evidence of closure. A timeout or an incomplete app list is not closure.
        for var missing in old where !missing.item.isApplication && !next.contains(where: { $0.item.id == missing.item.id }) {
            let number = missing.item.windowID
            let record = number.flatMap { desktops.records[$0] }
            let minimized = unresponsive ? missing.item.minimized
                : missing.element.flatMap { read($0, kAXMinimizedAttribute) as? Bool } ?? missing.item.minimized
            var invalid = false
            if !unresponsive, let element = missing.element {
                AXUIElementSetMessagingTimeout(element, 0.15)
                var role: CFTypeRef?
                let result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
                invalid = result == .invalidUIElement
                if result == .cannotComplete { unresponsive = true }
            }
            let retainedAX = missing.element != nil && WindowPresence.retainMissingAX(
                orderedIn: record?.orderedIn, axComplete: axComplete && !unresponsive,
                minimized: minimized, applicationHidden: applicationHidden)
            let exists = desktops.valid ? number.map {
                desktops.records[$0]?.pid == pid && (retainedAX || desktops.records[$0]?.isCandidate == true)
            } : nil
            guard WindowRetention.keepMissing(serverStillContains: exists,
                                               axInvalid: invalid,
                                               destroyed: number.map { destroyed[pid, default: []].contains($0) } ?? false) else {
                if let element = missing.element, let observer = observers[pid] {
                    for key in windowEvents { _ = AXObserverRemoveNotification(observer, element, key as CFString) }
                }
                continue
            }
            missing.item.desktop = desktops.desktop(for: number)
            missing.item.bounds = record?.bounds ?? missing.item.bounds
            next.append(missing)
        }
        // A cold start may not have an AX object for a different Space yet. Keep
        // a stable WindowServer identity and resolve AX after explicit selection.
        for server in desktops.records.values.sorted(by: { $0.id < $1.id }) where server.pid == pid {
            guard !next.contains(where: { $0.item.windowID == server.id }),
                  !destroyed[pid, default: []].contains(server.id),
                  server.isCandidate,
                  desktops.desktop(for: server.id) == .other else { continue }
            next.append(TrackedWindow(element: nil, item: WindowItem(
                id: UUID(), pid: pid, appName: appInfo.name, appURL: appInfo.url,
                title: server.title ?? "다른 데스크탑의 창", minimized: false,
                windowID: server.id, appID: appInfo.id, desktop: .other, bounds: server.bounds)))
        }
        let serverCandidates = desktops.records.values.filter { $0.pid == pid && $0.isCandidate }.count
        if unresponsive, next.isEmpty, let prior = old.first(where: { $0.item.isApplication }) {
            next.append(prior)
        }
        if WindowPresence.applicationOnly(axComplete: axComplete && !unresponsive, inventoryComplete: desktops.valid,
                                          accessibleWindows: next.count, serverCandidates: serverCandidates) {
            let id = applicationIDs[pid] ?? UUID()
            applicationIDs[pid] = id
            next.append(TrackedWindow(element: nil, item: WindowItem(
                id: id, pid: pid, appName: appInfo.name, appURL: appInfo.url,
                title: "", minimized: false, appID: appInfo.id, isApplication: true,
                runningApplication: NSRunningApplication(processIdentifier: pid))))
        }
        windows[pid] = next
        if focusEvent, !unresponsive, let focused = read(app, kAXFocusedWindowAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID(),
           let match = next.first(where: { $0.element.map { CFEqual($0, focused) } ?? false }) {
            recency.touch(match.item.id)
        } else if focusEvent, let application = next.first(where: { $0.item.isApplication }) {
            recency.touch(application.item.id)
        }
    }
    private func cancelReadRetry(_ pid: pid_t, reset: Bool) {
        readRetries.removeValue(forKey: pid)?.cancel()
        if reset { retryBudgets.removeValue(forKey: pid) }
    }
    private func scheduleReadRetry(_ pid: pid_t, focusEvent: Bool) {
        guard enabled, apps[pid] != nil, readRetries[pid] == nil else { return }
        var budget = retryBudgets[pid] ?? AXReadRetryBudget()
        guard let delay = budget.nextDelay() else { return }
        retryBudgets[pid] = budget
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.enabled, self.apps[pid] != nil else { return }
            self.readRetries[pid] = nil
            self.refreshDesktops()
            self.refresh(pid, focusEvent: focusEvent && self.activePID == pid)
            self.publish()
        }
        readRetries[pid] = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func remove(_ pid: pid_t) {
        settles.cancel(pid)
        observerPending[pid] = nil
        cancelReadRetry(pid, reset: true)
        pending.removeValue(forKey: pid)?.cancel()
        windows[pid] = nil
        destroyed[pid] = nil
        applicationIDs[pid] = nil
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }
    private static func bounds(position rawPosition: CFTypeRef?, size rawSize: CFTypeRef?) -> CGRect? {
        guard let rawPosition, let rawSize, CFGetTypeID(rawPosition) == AXValueGetTypeID(),
              CFGetTypeID(rawSize) == AXValueGetTypeID() else { return nil }
        let position = unsafeBitCast(rawPosition, to: AXValue.self)
        let size = unsafeBitCast(rawSize, to: AXValue.self)
        guard AXValueGetType(position) == .cgPoint, AXValueGetType(size) == .cgSize else { return nil }
        var origin = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }
    private func publish() {
        let all = windows.keys.sorted().flatMap { windows[$0, default: []].map(\.item) }
        let index = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        recency.retain(Set(index.keys))
        let result = recency.sorted(all.map(\.id)).compactMap { index[$0] }
        DispatchQueue.main.async { [weak self] in self?.onChange?(result) }
    }
    #if TILE_LAUNCHER_DIAGNOSTICS
    private var settleReadOverride: ((pid_t) -> [WindowItem])?
    /// Drives the production settle → scheduler → settleRead → publish → onChange
    /// path with a synthetic read and this process as the live lifetime handle.
    /// No AX, WindowServer, app launch or activation. The workspace launch/activate
    /// observers in main and real OS window readiness remain user verification.
    static func verifySettlePublishForPreview() throws {
        let tracker = WindowTracker()
        let process = NSRunningApplication.current
        let pid = process.processIdentifier
        let lock = NSLock()
        var reads: [pid_t] = []
        var published: [[WindowItem]] = []
        let placeholder = WindowItem(id: UUID(), pid: pid, appName: "Settle", appURL: nil, title: "",
                                     minimized: false, isApplication: true)
        let late = WindowItem(id: UUID(), pid: pid, appName: "Settle", appURL: nil, title: "Synthetic", minimized: false)
        tracker.settleReadOverride = { pid in
            lock.lock(); defer { lock.unlock() }
            reads.append(pid)
            return reads.count >= 2 ? [late] : [placeholder]   // app-only first, real window later
        }
        tracker.onChange = { published.append($0) }
        // Tracking state only; synchronize would perform real AX reads.
        tracker.queue.sync {
            tracker.enabled = true
            tracker.apps[pid] = AppItem(id: "preview.settle", pid: pid, name: "Settle", url: nil)
        }
        tracker.settle(pid: pid, process: process)
        tracker.settle(pid: pid, process: process)   // duplicate event: no extra work
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !published.contains(where: { $0.contains { $0.id == late.id } }) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        // Past where a duplicate sequence's next read (another 0.3 s) would land.
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let running = tracker.queue.sync { tracker.settles.isRunning(pid) }
        lock.lock(); let observed = reads; lock.unlock()
        guard observed == [pid, pid], !running,
              published.first?.map(\.id) == [placeholder.id], published.last?.map(\.id) == [late.id] else {
            throw NSError(domain: "TileLauncher.WindowSettle", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "Settle publish: reads=\(observed.count) running=\(running) published=\(published.map(\.count))"])
        }
        print("Window tracker: settle published a late synthetic window through onChange without synchronize/reopen; duplicate arm added no read and only the armed PID was read.")
    }
    /// Compares DeckCore's raw registration codes with the SDK enum; no AX call.
    static func verifyRegistrationCodesForPreview() throws {
        let expected: [(AXError, AXNotificationRegistration)] = [
            (.success, .registered), (.notificationAlreadyRegistered, .registered),
            (.notificationUnsupported, .unsupported), (.notImplemented, .unsupported),
            (.cannotComplete, .transient), (.failure, .transient)]
        guard expected.allSatisfy({ AXNotificationRegistration(errorCode: $0.0.rawValue) == $0.1 }) else {
            throw NSError(domain: "TileLauncher.WindowSettle", code: 1)
        }
        print("Window tracker: AX notification registration codes match the SDK (registered/unsupported/transient).")
    }
    #endif
}
