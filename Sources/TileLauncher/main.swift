import AppKit
import SwiftUI
import ApplicationServices
import DeckCore

final class DeckPanel: NSPanel {
    var onClose: (() -> Void)?
    var onKeyEquivalent: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performClose(_ sender: Any?) { onClose?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, onKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let runningBuild: AppBuild
    private lazy var replacement = BuildReplacement(running: runningBuild)
    init(build: AppBuild, settings: SettingsStore = SettingsStore()) {
        runningBuild = build
        self.settings = settings
        super.init()
        _ = AppIdentity.versionLabel
    }
    let settings: SettingsStore
    private let settingsNavigation = SettingsNavigation()
    let tracker = WindowTracker()
    let hold = HoldMonitor()
    let loginItem = LoginItemManager()
    let presentation = OverlayPresentation()
    private var launches = ApplicationLaunchMonitor()
    /// Platform work behind a registered app tile. Debug checks replace it.
    private lazy var registeredApps = RegisteredAppPlatform(
        process: { [weak self] url in self?.launches.registeredProcess(at: url) },
        observe: { [weak self] process, ticket, reply in
            self?.tracker.observeRegistered(process, ticket: ticket, reply: reply)
        },
        focus: { [weak self] process, id, ticket, completion in
            self?.tracker.focusRegistered(process, window: id, ticket: ticket, completion: completion)
        },
        report: { [weak self] message in self?.error(message) })
    let menuCatalog = MenuCatalog()
    private let dockHandoff = DockHandoff()
    private let appSettingsMenu = ApplicationSettingsMenu()

    private lazy var menuUsage = MenuUsageMonitor(settings: settings)
    private var menuIcons: MenuIconService?
    private var iconReadAhead: IconReadAhead?
    private var settingsSync: SettingsSyncCoordinator?
    private var visibleContent: OverlayContent?
    private var visibleSnapshot: OverlaySnapshot? { visibleContent?.snapshot }
    private var overlayRefresh: DispatchWorkItem?
    private var appRecency = Recency<String>()
    private var apps: [AppItem] = []
    private var windows: [WindowItem] = []
    private var lastContext: AppItem?
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var panel: DeckPanel?
    private var preferences: NSWindow?
    private var preferencesEditor: SettingsEditingSession?
    private var observers: [NSObjectProtocol] = []
    private var permissionTimer: Timer?
    private var trusted = false
    private var keyboardFeedbackCleanup: DispatchWorkItem?
    #if TILE_LAUNCHER_DIAGNOSTICS
    /// Debug checks only: receives the run instead of launching an app or
    /// focusing a window, so the real ⌥+number path can be counted.
    private var interceptRun: ((String) -> Void)?
    private var interceptFinder: ((URL?, FinderWindowMode) -> Void)?
    #endif
    private var heldPresentation = false
    private var optionReopen = OptionReopenMemory<PanelLayout>()
    private var browser: FolderBrowser?
    private var scrollMonitor: Any?
    private var profileScroll = ProfileScrollGesture()
    private var profileChangeRevision = 0
    #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
    private let profileDiagnosticsMenu = ProfileDiagnosticsMenuController()
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        settingsSync = SettingsSyncCoordinator(settings: settings)
        iconReadAhead = IconReadAhead(settings: settings)
        menuIcons = MenuIconService(settings: settings)
        menuIcons?.onImagesUpdated = { [weak self] appID in self?.iconReadAhead?.prepareMenus(appID: appID) }
        NSApp.setActivationPolicy(.accessory)
        configureApplicationMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = BrandMark.menuBarImage()
        statusItem.button?.toolTip = AppIdentity.name
        let menu = NSMenu()
        menu.addItem(withTitle: "\(AppIdentity.name) 열기", action: #selector(openFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "설정…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "접근성 권한 요청…", action: #selector(requestPermission), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "종료", action: #selector(quit), keyEquivalent: "q")
        for item in menu.items { item.target = self }
        #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
        // Opt-in only; items target their own controller.
        let diagnosticItems = profileDiagnosticsMenu.makeItems()
        let quitIndex = menu.items.count - 1
        menu.insertItem(.separator(), at: quitIndex)
        for (offset, item) in diagnosticItems.enumerated() { menu.insertItem(item, at: quitIndex + offset) }
        #endif
        statusMenu = menu
        // A permanently attached menu consumes both mouse buttons before the
        // target/action can distinguish them. Keep it separate for right-click.
        if let button = statusItem.button { configureStatusButton(button) }

        tracker.onFocusConfirmed = { [weak self] window in
            self?.launches.confirmWindowReady(pid: window.pid)
        }
        tracker.onChange = { [weak self] windows in
            guard let self else { return }
            self.windows = windows
            if self.panel?.isVisible == true {
                let states = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0.desktop) })
                if self.presentation.windowDesktops != states { self.presentation.windowDesktops = states }
            }
            self.scheduleOverlayRefresh()
        }
        hold.onShow = { [weak self] anchor in self?.show(held: true, anchor: anchor) }
        hold.onPrepare = { [weak self] anchor in
            // Begin a background Dock read during the hold wait. Slow reads are
            // shared with visible monitoring instead of queued again at show.
            self?.dockHandoff.refresh()
            self?.prepareOverlay(anchor: anchor)
        }
        dockHandoff.onChange = { [weak self] _ in
            guard let self, self.panel?.isVisible == true else { return }
            self.scheduleOverlayRefresh()
        }
        appSettingsMenu.onChange = { [weak self] in self?.scheduleOverlayRefresh() }
        settings.onAppSettingsVisibilityChanged = { [weak self] enabled in
            guard let self else { return }
            if enabled { self.refreshAppSettingsMenu() }
            else { self.appSettingsMenu.cancel() }
            self.scheduleOverlayRefresh()
        }
        hold.onAbandon = { [weak self] in
            guard let self else { return }
            self.discardPreparedOverlay()
            if self.panel?.isVisible != true {
                self.dockHandoff.stopMonitoring()
            }
        }
        hold.onQuickReopen = { [weak self] time, anchor in
            guard let self, let layout = self.optionReopen.take(at: time, enabled: self.settings.optionReopen.enabled) else { return false }
            // The saved layout wins; the anchor is only for its fresh fallback.
            self.show(held: true, restoring: layout, anchor: anchor)
            return true
        }
        hold.onReopenCancelled = { [weak self] in self?.optionReopen.cancel() }
        installHoldDismissal()
        hold.onCancel = { [weak self] in
            self?.clearKeyboardFeedback()
        }
        hold.canTriggerHold = { [weak self] in self?.settings.optionTriggerEnabled == true }
        hold.ownsKeyboard = { [weak self] in self?.panel?.isKeyWindow == true }
        hold.onShortcut = { [weak self] shortcut in
            guard let self else { return }
            switch shortcut {
            case .pin: self.pinOverlay()
            case .settings: self.openSettings()
            case .close: self.hide()
            case .profile(let step): self.cycleProfile(step)
            case .number(let index, let command): self.selectNumber(index, command: command)
            }
        }
        hold.start()
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible, event.window === panel,
                  self.settings.profiles.count > 1 else { return event }
            let result = self.profileScroll.scroll(x: Double(event.scrollingDeltaX), y: Double(event.scrollingDeltaY),
                precise: event.hasPreciseScrollingDeltas, inverted: event.isDirectionInvertedFromDevice,
                time: event.timestamp, began: event.phase.contains(.began),
                ended: !event.phase.intersection([.ended, .cancelled]).isEmpty,
                phased: !event.phase.isEmpty, momentum: !event.momentumPhase.isEmpty,
                cancelled: event.phase.contains(.cancelled))
            if let step = result.step { self.cycleProfile(step) }
            return result.consume ? nil : event
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reopenNotification(_:)),
            name: InstanceCoordinator.reopenName, object: String(getuid()))
        observers.append(NotificationCenter.default.addObserver(forName: .launcherFocusChanged, object: nil, queue: .main) { [weak self] note in
            #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
            let recording = ProfileDiagnosticsRecorder.shared.isRecording
            let before = recording ? self?.settings.focusProfileID : nil
            #endif
            self?.settings.recordFocusObservation(note.userInfo?["profileID"] as? String)
            #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
            if recording, let self {
                let after = self.settings.focusProfileID
                ProfileDiagnosticsRecorder.shared.noteFocusNotification(hasProfile: after != nil, changed: after != before)
            }
            #endif
        })
        #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
        ProfileDiagnosticsRecorder.shared.stateProvider = { [weak self] in self?.profileDiagnosticState() }
        refreshFocus(source: .appLaunch)
        #else
        refreshFocus()
        #endif
        updateApps()
        menuUsage.onCapture = { [weak self] in self?.scheduleOverlayRefresh() }
        menuUsage.start()

        checkPermission(force: true)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didWakeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in

                if name == NSWorkspace.didTerminateApplicationNotification,
                   let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                    self?.appSettingsMenu.invalidate(pid: app.processIdentifier)
                }
                if name == NSWorkspace.didLaunchApplicationNotification,
                   let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   let url = self?.item(app)?.url { self?.iconReadAhead?.prepareApp(url) }
                self?.updateApps()
                self?.refreshWindows()
                // Queued after that synchronize: bounded rereads of the new process only.
                // Regular apps only: a registered accessory helper can report its parent
                // bundle URL (e.g. AuthenticationServicesAgent-STP) and must not settle.
                if name == NSWorkspace.didLaunchApplicationNotification,
                   let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   self?.item(app) != nil {
                    self?.tracker.settle(pid: app.processIdentifier, process: app)
                }
                self?.checkPermission()
                if name == NSWorkspace.didLaunchApplicationNotification,
                   let self, self.settings.showAppSettingsTile,
                   let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   let item = self.item(app) {
                    self.appSettingsMenu.preloadLaunchedApp(item)
                }
                #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
            if name == NSWorkspace.didWakeNotification { self?.refreshFocus(source: .wake) }
            #else
            if name == NSWorkspace.didWakeNotification { self?.refreshFocus() }
            #endif
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication

            guard let self, let app = activated, let item = self.item(app) else { return }
            self.appRecency.touch(item.id)
            self.lastContext = item
            self.updateApps()
            self.checkPermission()
            self.tracker.activate(item)
            self.tracker.settle(pid: app.processIdentifier, process: app)
            self.iconReadAhead?.activate(item)
            self.refreshAppSettingsMenu()
            self.scheduleOverlayRefresh()
        })
        observers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if self.dismissesFollowingOptionHold(.spaceChange) { self.hide(reason: .spaceChange) }
            self.refreshWindows()
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            self?.hide()
        })
        updateApps()
        if let lastContext { iconReadAhead?.activate(lastContext) }
        refreshAppSettingsMenu()
        // Trust can be granted in System Settings while this accessory app stays inactive.
        // This checks one Boolean; it does not poll other apps or their menus.
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.checkPermission()
        }
        permissionTimer?.tolerance = 1
        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.show(held: false) }
        }
        if CommandLine.arguments.contains("--settings") {
            DispatchQueue.main.async { self.openSettings() }
        }
    }

    private func configureApplicationMenu() {
        let menu = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu(title: AppIdentity.name)
        let settingsItem = applicationMenu.addItem(withTitle: "설정…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "\(AppIdentity.name) 가리기", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "\(AppIdentity.name) 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        applicationItem.submenu = applicationMenu
        menu.addItem(applicationItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "파일")
        fileMenu.addItem(withTitle: "창 닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        menu.addItem(fileItem)
        NSApp.mainMenu = menu
    }

    private func item(_ app: NSRunningApplication) -> AppItem? {
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular, !app.isTerminated else { return nil }
        return AppItem(id: app.bundleIdentifier ?? app.bundleURL?.path ?? String(app.processIdentifier),
                       pid: app.processIdentifier, name: app.localizedName ?? "앱", url: app.bundleURL)
    }
    private func updateApps() {
        let current = NSWorkspace.shared.runningApplications.compactMap(item)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let active = NSWorkspace.shared.frontmostApplication.flatMap(item) {
            if lastContext == nil { appRecency.touch(active.id) }
            lastContext = active
        }
        // Rare apps with multiple regular processes are still one recent-app tile.
        var seen = Set<String>()
        let unique = current.filter { seen.insert($0.id).inserted }
        let index = Dictionary(uniqueKeysWithValues: unique.map { ($0.id, $0) })
        appRecency.retain(Set(index.keys))
        apps = appRecency.sorted(unique.map(\.id)).compactMap { index[$0] }
    }
    private func windowTrackingItem(_ app: NSRunningApplication) -> AppItem? {
        if let regular = item(app) { return regular }
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !app.isTerminated, app.activationPolicy == .accessory else { return nil }
        let registered = settings.profiles.flatMap(\.items).filter { $0.kind == .app }
        guard registered.contains(where: {
            ($0.bundleID != nil && $0.bundleID == app.bundleIdentifier)
                || app.bundleURL?.standardizedFileURL.path == URL(fileURLWithPath: $0.path).standardizedFileURL.path
        }) else { return nil }
        return AppItem(id: app.bundleIdentifier ?? app.bundleURL?.path ?? String(app.processIdentifier),
                       pid: app.processIdentifier, name: app.localizedName ?? "앱", url: app.bundleURL)
    }
    private func refreshWindows() {
        let all = NSWorkspace.shared.runningApplications.compactMap(windowTrackingItem)
        tracker.synchronize(apps: all, active: lastContext?.pid, trusted: trusted)
    }
    private func checkPermission(force: Bool = false) {
        let value = AXIsProcessTrusted()
        guard force || value != trusted else { return }
        let changed = value != trusted
        trusted = value
        menuUsage.refresh()
        if !value { windows = [] }
        hold.start()
        refreshWindows()
        if changed { refreshAppSettingsMenu() }
    }
    @objc func requestPermission() {
        hide()
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    private func openAppManagementSettings() {
        hide()
        // Opens the page only. System authorization remains the user's choice.
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!)
    }
    @objc func openFromMenu() {
        show(held: false)
    }
    private func configureStatusButton(_ button: NSStatusBarButton) {
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        handleStatusItemClick(NSApp.currentEvent?.type, modifiers: NSApp.currentEvent?.modifierFlags ?? [], sender: sender)
    }
    private func handleStatusItemClick(_ eventType: NSEvent.EventType?, modifiers: NSEvent.ModifierFlags = [],
                                       sender: NSStatusBarButton) {
        // Control-click is the standard secondary click and opened this menu
        // before the split, so it keeps doing so.
        if eventType == .rightMouseUp || modifiers.contains(.control) {
            sender.highlight(true)
            defer { sender.highlight(false) }
            // Top-left of the menu at the button's bottom edge; NSButton is flipped.
            let bottom = sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY
            statusMenu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: bottom), in: sender)
        } else {
            show(held: false)
        }
    }
    @objc private func reopenNotification(_ notification: Notification) {
        reopenExistingInterface(settings: notification.userInfo?["settings"] as? Bool == true, checkForUpdate: false)
    }
    private func reopenExistingInterface(settings: Bool = false, checkForUpdate: Bool = true) {
        // Finder/open may reuse this process even after the app at the same path
        // was rebuilt. Start a new instance so the normal handoff policy can run.
        if checkForUpdate {
            do {
                if try replacement.requestIfChanged(arguments: [settings ? "--settings" : "--show"], onFailure: { [weak self] in
                    self?.error("새 빌드를 열지 못했습니다. \($0)")
                }) { return }
            } catch {
                self.error("설치된 빌드를 확인하지 못했습니다. \(error.localizedDescription)")
                return
            }
        }
        // Reopening is also an explicit recovery opportunity after a temporary
        // menu/permission failure, even when the build has not changed.
        checkPermission(force: true)
        if settings { openSettings(); return }
        if let preferences, preferences.isVisible {
            NSApp.activate()
            preferences.makeKeyAndOrderFront(nil)
        } else { show(held: false) }
    }
    /// An overlay built ahead of time but not on screen yet.
    private struct PreparedOverlay {
        let panel: DeckPanel
        let content: OverlayContent
        let browser: FolderBrowser
        let hosting: NSView
        let screenFrame: CGRect
        let profileID: String
        let trusted: Bool
    }
    private var prepared: PreparedOverlay?

    /// Option went down: build the panel during the 0.25 s hold wait so the
    /// overlay only has to be ordered in when the wait ends. Nothing is shown,
    /// and shared presentation state is not touched until `show`.
    /// Keep this preload (R185/R191, user decision): data that changes during the
    /// hold is refreshed in `takePreparedOverlay`, not a reason to remove it.
    private func prepareOverlay(anchor: CGPoint) {
        guard panel?.isVisible != true, prepared == nil else { return }
        // No permission check here: a trust change restarts the hold monitor.
        // `show` checks it and rejects this overlay if trust changed meanwhile.
        updateApps()
        prepared = buildOverlay(restoring: nil, anchor: anchor, reportErrors: false)
    }
    private func discardPreparedOverlay() {
        prepared?.panel.contentView = nil
        prepared = nil
    }
    /// `held` is how the overlay was invoked, not the current Option key state.
    /// Only the Option hold (and its quick reopen) closes on release; every other
    /// invocation — status item, menu, --show, Finder/Dock or instance reopen —
    /// opens pinned, and pins/raises an overlay that is already visible.
    /// `anchor` is the Option gesture's detection-time cursor; manual calls pass
    /// nil and use the cursor at the call.
    private func show(held: Bool, restoring previousLayout: PanelLayout? = nil, anchor: CGPoint? = nil) {
        #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
        // Includes the visible-panel early return below; no-op unless recording.
        ProfileDiagnosticsRecorder.shared.noteInvocation(.show, held: held)
        ProfileDiagnosticsRecorder.shared.requestObservation(.show)
        #endif
        if MainActor.assumeIsolated({ settingsSync?.presentAccountChangeIfNeeded() == true }) { return }
        guard panel?.isVisible != true else {
            if !held { pinOverlay() }
            return
        }
        optionReopen.cancel()
        checkPermission()
        updateApps()
        let ready = previousLayout == nil ? takePreparedOverlay(anchor: anchor) : nil
        discardPreparedOverlay()
        let overlay: PreparedOverlay
        if let ready { overlay = ready } else {
            guard let built = buildOverlay(restoring: previousLayout, anchor: anchor) else { return }
            overlay = built
        }
        present(overlay, held: held)
        // After present's reset, and after the source context was captured above,
        // so activating the launcher cannot replace it.
        if !held { pinOverlay() }
    }
    /// The prepared overlay if it still matches the anchor's (or current cursor's)
    /// screen, profile, permission and size; it is moved to that point.
    private func takePreparedOverlay(anchor: CGPoint?) -> PreparedOverlay? {
        guard let ready = prepared, trusted == ready.trusted, settings.activeProfile.id == ready.profileID else { return nil }
        let point = anchor ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? NSScreen.main,
              screen.visibleFrame == ready.screenFrame else { return nil }
        // Windows/app/menus may have changed during the hold. Update the prepared
        // content to the current data (as the pinned overlay's live refresh does)
        // instead of discarding the preload; only the size is recomputed.
        ready.content.refresh(context: lastContext, apps: apps, windows: windows, trusted: trusted,
                              commands: settings.commands, manualCount: settings.automatic ? nil : settings.manualCount,
                              menuHistory: settings.menuHistory, handoff: dockHandoff.current,
                              hasAppSettings: settings.showAppSettingsTile && appSettingsMenu.hasSettings(in: lastContext),
                              appSettingsPending: settings.showAppSettingsTile && appSettingsMenu.showsPendingTile(in: lastContext),
                              appSettingsSearchStopped: appSettingsMenu.pendingTileSearchStopped(in: lastContext))
        let old = ready.content.snapshot.layout
        let moved = PanelLayout.calculate(visibleFrame: screen.visibleFrame, cursor: point, scale: PanelLayout.preferredScale)
            .fittingContent(registeredCount: settings.activeProfile.items.count, workRows: ready.content.snapshot.workRows())
            .centered(on: point, visibleFrame: screen.visibleFrame)
        guard moved.compact == old.compact, moved.scale == old.scale else { return nil }
        if moved != old {
            ready.content.snapshot.layout = moved
            ready.panel.setFrame(moved.frame, display: false)
        }
        prepared = nil
        return ready
    }
    private func buildOverlay(restoring previousLayout: PanelLayout?, anchor: CGPoint? = nil,
                              reportErrors: Bool = true) -> PreparedOverlay? {
        let point = anchor ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) })
            ?? NSScreen.main else { return nil }
        var layout: PanelLayout
        var layoutScreen = screen
        var restored = false
        if let previousLayout, let previousScreen = NSScreen.screens.first(where: { $0.visibleFrame.contains(previousLayout.frame) }) {
            layoutScreen = previousScreen
            restored = true
            layout = previousLayout.refittingContent(registeredCount: settings.activeProfile.items.count,
                                                       visibleFrame: previousScreen.visibleFrame)
        } else {
            layout = PanelLayout.calculate(visibleFrame: screen.visibleFrame, cursor: point, scale: PanelLayout.preferredScale)
                .fittingContent(registeredCount: settings.activeProfile.items.count)
        }
        guard layout.supported else {
            if reportErrors { error("작업 영역이 너무 작습니다. 화면 배율을 조절해 주세요. 최소 패널 크기는 512 × 420pt입니다.") }
            return nil
        }
        let menuNow = Date()
        let recent = OverlayContent.recentWindows(windows, context: lastContext, handoff: dockHandoff.current)
        let count = layout.windowLimit(manual: settings.automatic ? nil : settings.manualCount, actual: recent.count)
        var snapshot = OverlaySnapshot(context: lastContext,
                                       contextWindowTitle: windows.first { $0.pid == lastContext?.pid && !$0.isApplication }?.title,
                                       apps: Array(apps.prefix(3)),
                                       windows: Array(recent.prefix(count)), layout: layout, permission: trusted,
                                       pins: settings.pins, profileID: settings.activeProfile.id,
                                       profileName: settings.activeProfile.name, shortcuts: settings.numberShortcuts,
                                       commands: MenuCommand.ordered(settings.commands, appID: lastContext?.id ?? "", history: settings.menuHistory, at: menuNow),
                                       frequentMenuIDs: MenuCommand.frequentIDs(settings.commands, appID: lastContext?.id ?? "", history: settings.menuHistory, at: menuNow),
                                       hasAppSettings: settings.showAppSettingsTile && appSettingsMenu.hasSettings(in: lastContext),
                              appSettingsPending: settings.showAppSettingsTile && appSettingsMenu.showsPendingTile(in: lastContext),
                              appSettingsSearchStopped: appSettingsMenu.pendingTileSearchStopped(in: lastContext))
        layout = restored
            ? layout.refittingContent(registeredCount: settings.activeProfile.items.count, visibleFrame: layoutScreen.visibleFrame,
                                      workRows: snapshot.workRows())
            : layout.fittingContent(registeredCount: settings.activeProfile.items.count, workRows: snapshot.workRows())
                .centered(on: point, visibleFrame: layoutScreen.visibleFrame)
        snapshot.layout = layout
        snapshot.menuContextWindow = windows.first { $0.pid == lastContext?.pid && !$0.isApplication && $0.handoff == nil }

        let content = OverlayContent(snapshot)
        let folderBrowser = FolderBrowser()
        let view = DeckView(content: content, settings: settings, browser: folderBrowser, presentation: presentation, launches: launches,
                            selectApp: { [weak self] in self?.select(app: $0) },
                            selectPin: { [weak self] in self?.select(pin: $0) },
                            selectMenu: { [weak self] command, context, window in self?.select(menu: command, context: context, window: window) },
                            selectOptionMenu: { [weak self] command, context, window in self?.select(menu: command, context: context, window: window, option: true) },
                            selectAppSettings: { [weak self] context, window in self?.selectAppSettings(context: context, window: window) },
                            changeProfile: { [weak self] id in self?.changeProfile(id) },
                            cycleProfile: { [weak self] step in self?.cycleProfile(step) },
                            selectWindow: { [weak self] in self?.select(window: $0) },
                            openURL: { [weak self] in self?.select(url: $0) },
                            openInFinder: { [weak self] in self?.openBrowsedFolder($0, from: folderBrowser) },
                            showSettings: { [weak self] destination in self?.showSettings(destination, context: content.snapshot.context) },
                            requestPermission: { [weak self] in self?.performImmediately(.leave) { self?.requestPermission() } },
                            pinOverlay: { [weak self] in self?.pinOverlay() },
                            resizeForContent: { [weak self] count, rows in self?.resizeOverlay(registeredCount: count, workRows: rows) },
                            quitApplication: { [weak self] window in self?.requestQuit(windowless: window) },
                            dismiss: { [weak self] in self?.hide() })
        let hosting = NSHostingView(rootView: view)
        let surface = DeckSurfaceView(content: hosting, frame: CGRect(origin: .zero, size: layout.frame.size))
        let window = DeckPanel(contentRect: layout.frame, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        window.onClose = { [weak self] in self?.hide() }
        window.onKeyEquivalent = { [weak self] in self?.hold.handleOverlayShortcut($0) ?? false }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.isMovable = true
        window.isMovableByWindowBackground = false
        window.contentView = surface
        window.setFrame(layout.frame, display: false)
        surface.layoutSubtreeIfNeeded()
        return PreparedOverlay(panel: window, content: content, browser: folderBrowser, hosting: hosting,
                               screenFrame: layoutScreen.visibleFrame, profileID: settings.activeProfile.id, trusted: trusted)
    }
    private func present(_ overlay: PreparedOverlay, held: Bool) {
        let window = overlay.panel
        visibleContent = overlay.content
        browser = overlay.browser
        presentation.reset()
        presentation.profile = settings.activeProfile
        profileScroll.reset()
        presentation.windowDesktops = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0.desktop) })
        window.contentView?.layoutSubtreeIfNeeded()
        window.invalidateShadow()
        panel = window
        heldPresentation = held
        hold.isShowing = true
        // Both held and pinned overlays wait 0.4 s after each completed Dock
        // read. Slow reads cannot accumulate behind the click action.
        dockHandoff.startMonitoring()
        // Receive local shortcuts without activating the launcher or changing the
        // captured app context. Global monitors cannot consume another app's keys.
        window.makeKeyAndOrderFront(nil)
        #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
        // After the presentation profile and visible panel are assigned.
        ProfileDiagnosticsRecorder.shared.noteInvocation(.present, held: held)
        #endif

        #if TILE_LAUNCHER_DIAGNOSTICS
        if let index = CommandLine.arguments.firstIndex(of: "--render-check"),
           CommandLine.arguments.indices.contains(index + 1) {
            let path = CommandLine.arguments[index + 1]
            let hosting = overlay.hosting
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                hosting.layoutSubtreeIfNeeded()
                if let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                    if let data = bitmap.representation(using: .png, properties: [:]) {
                        try? data.write(to: URL(fileURLWithPath: path))
                    }
                }
                self.quit()
            }
        }
        #endif
        refreshWindows()
    }
    private func pinOverlay() {
        guard let panel, panel.isVisible else { return }
        presentation.pin()
        // A held panel leaves the source app active. Pinning opts into normal
        // app keyboard ownership, including the macOS command/menu route.
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        scheduleOverlayRefresh()
    }
    private func refreshAppSettingsMenu() {
        if settings.showAppSettingsTile {
            appSettingsMenu.refresh(app: lastContext)
        } else { appSettingsMenu.cancel() }
    }

    private func scheduleOverlayRefresh() {

        guard panel?.isVisible == true else {
            return
        }
        overlayRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshOverlayContent() }
        overlayRefresh = work
        // Coalesce activation + AX focus/title notifications without scanning menus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }
    private func refreshOverlayContent() {
        overlayRefresh = nil
        guard panel?.isVisible == true else { return }
        let mouseDown = NSEvent.pressedMouseButtons != 0
        guard OverlayRefreshPolicy.allows(showsExecution: presentation.execution != nil, mouseDown: mouseDown) else {
            // Native window dragging may not deliver mouse-up. Retry only while
            // a known refresh is deferred by that gesture, never poll app contents.

            if mouseDown { scheduleOverlayRefresh() }
            return
        }
        visibleContent?.refresh(context: lastContext, apps: apps, windows: windows, trusted: trusted,
                                commands: settings.commands, manualCount: settings.automatic ? nil : settings.manualCount,
                                menuHistory: settings.menuHistory, handoff: dockHandoff.current,
                                hasAppSettings: settings.showAppSettingsTile && appSettingsMenu.hasSettings(in: lastContext),
                              appSettingsPending: settings.showAppSettingsTile && appSettingsMenu.showsPendingTile(in: lastContext),
                              appSettingsSearchStopped: appSettingsMenu.pendingTileSearchStopped(in: lastContext))
        resizeOverlay(registeredCount: presentation.profile?.items.count ?? settings.activeProfile.items.count)
    }
    /// Shared by window selection and Space changes. Only an overlay opened by
    /// the Option hold survives them, since only that Option release closes it.
    private func dismissesFollowingOptionHold(_ reason: OverlayDismissal) -> Bool {
        presentation.dismisses(for: reason, heldPresentation: heldPresentation, optionDown: hold.optionDown)
    }
    private func installHoldDismissal() {
        hold.onHide = { [weak self] reason, time in
            guard let self, self.presentation.dismisses(for: reason) else { return }
            self.hide(reason: reason, at: time)
        }
    }
    private func hide(reason: OverlayDismissal = .interruption, at time: TimeInterval = 0) {
        #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
        // Before teardown, so the visible presentation is still observable.
        ProfileDiagnosticsRecorder.shared.noteInvocation(.hide)
        #endif
        clearKeyboardFeedback()
        // A held overlay can be dragged now; reopen where it actually is.
        let shownLayout = visibleSnapshot.map { layout in
            PanelLayout(frame: panel?.frame ?? layout.layout.frame, compact: layout.layout.compact,
                        supported: layout.layout.supported, scale: layout.layout.scale)
        }
        // A late Space notification for an overlay Option already closed must
        // not wipe the place that close remembered (D-037-1). Other closes of an
        // invisible overlay (screen change, settings) still clear it.
        if reason != .spaceChange || panel?.isVisible == true {
            optionReopen.record(shownLayout, at: time, reason: reason,
                                held: heldPresentation && panel?.isVisible == true, preferences: settings.optionReopen)
        }
        overlayRefresh?.cancel()
        overlayRefresh = nil
        dockHandoff.stopMonitoring()
        discardPreparedOverlay()
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        visibleContent = nil
        browser?.close()
        browser = nil
        hold.isShowing = false
        presentation.reset()
        profileScroll.reset()
    }
    /// Every item runs here at once, by click or ⌥+number (D-036-1, D-036-2).
    /// Whether the overlay stays is OverlayPresentation.closesAfterAction:
    /// Option held keeps it, pinned closes it, a windowless quit never closes.
    private func performImmediately(_ kind: OverlayAction, _ action: () -> Void) {
        // Any new selection stops an unfinished window switch (AC-028). hide()
        // and the Option release are not selections and leave it running.
        tracker.selections.cancel()
        clearKeyboardFeedback()
        if kind == .quit {
            // Batch quit is an in-overlay action. Survive Option release and
            // app focus changes just like a user-pinned presentation.
            presentation.pin()
            if let panel, panel.isVisible {
                NSApp.activate()
                panel.makeKeyAndOrderFront(nil)
            }
        } else if presentation.closesAfterAction(kind) { hide() }
        action()
    }
    /// A ⌥+number run has no pressed button, so briefly mark the tile that ran
    /// while the overlay stays open. A pinned overlay has already closed.
    /// True when a Debug check took the run; release builds always run it.
    private func intercepted(_ target: String) -> Bool {
        #if TILE_LAUNCHER_DIAGNOSTICS
        if let interceptRun { interceptRun(target); return true }
        #endif
        return false
    }
    private func showKeyboardExecution(target: String, title: String) {
        guard panel?.isVisible == true else { return }
        let id = presentation.showExecution(target: target, title: title)
        keyboardFeedbackCleanup?.cancel()
        let cleanup = DispatchWorkItem { [weak self] in
            self?.presentation.clearExecution(id: id)
            self?.keyboardFeedbackCleanup = nil
            self?.scheduleOverlayRefresh()
        }
        keyboardFeedbackCleanup = cleanup
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: cleanup)
    }
    private func clearKeyboardFeedback() {
        // A refresh skipped while the feedback showed would otherwise wait for
        // the next app/window change once the feedback is cleared early (D-062).
        let deferredRefresh = presentation.execution != nil
        keyboardFeedbackCleanup?.cancel()
        keyboardFeedbackCleanup = nil
        presentation.clearExecution()
        if deferredRefresh { scheduleOverlayRefresh() }
    }
    #if TILE_LAUNCHER_DIAGNOSTICS
    /// Synthetic button/menu and an offscreen panel; no status item, real menu
    /// tracking, keyboard monitor or application launch is installed. Covers the
    /// central show(held:) decision on an already visible panel; building a fresh
    /// panel needs the real screen/AX/Dock path and is left to the app itself.
    func verifyStatusItemPinningForPreview() throws {
        final class MenuProbe: NSMenu {
            var presentations = 0
            override func popUp(positioning item: NSMenuItem?, at location: NSPoint, in view: NSView?) -> Bool {
                presentations += 1
                return false
            }
        }
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: "TileLauncher.Preview", code: 70,
                                          userInfo: [NSLocalizedDescriptionKey: message]) }
        }
        let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        configureStatusButton(button)
        let mask = button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        try check(mask == Int(NSEvent.EventTypeMask([.leftMouseUp, .rightMouseUp]).rawValue)
                  && button.target === self && button.action == #selector(statusItemClicked(_:))
                  && button.menu == nil, "Status button lost split mouse routing")
        let menu = MenuProbe()
        statusMenu = menu
        let window = DeckPanel(contentRect: NSRect(x: -20000, y: -20000, width: 32, height: 32),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        panel = window
        defer { hide(); window.close(); panel = nil; statusMenu = nil }
        window.orderFront(nil)
        try check(window.isVisible, "Offscreen status invocation fixture is not visible")
        for held in [false, true] {
            heldPresentation = held
            presentation.reset()
            handleStatusItemClick(.rightMouseUp, sender: button)
            try check(!presentation.isPinned && !button.isHighlighted,
                      "Right-click changed pin state or left button highlighted")
            show(held: true)
            try check(panel === window && window.isVisible && !presentation.isPinned
                      && heldPresentation == held && presentation.dismisses(for: .release),
                      "Option hold invocation pinned or replaced the visible overlay")
            handleStatusItemClick(.leftMouseUp, sender: button)
            try check(panel === window && window.isVisible && presentation.isPinned
                      && !hold.optionDown && !presentation.dismisses(for: .release)
                      && !dismissesFollowingOptionHold(.windowSelection)
                      && !dismissesFollowingOptionHold(.spaceChange)
                      && presentation.dismisses(for: .escape), "Status click did not reuse and pin the overlay")
            handleStatusItemClick(.leftMouseUp, sender: button)
            try check(panel === window && window.isVisible && presentation.isPinned,
                      "Repeated left-click toggled the pinned overlay closed")
            redisplayProfile()
            try check(panel === window && window.isVisible && presentation.isPinned,
                      "Profile redisplay released the pin")
            // Other manual entries share the same central show(held: false).
            // Instance/Finder reopen also re-arms global monitors, so it is wired
            // by reading reopenExistingInterface rather than invoked here.
            presentation.reset()
            openFromMenu()
            try check(panel === window && window.isVisible && presentation.isPinned,
                      "Menu Open did not pin the visible overlay")
            presentation.reset()
            show(held: false)
            try check(panel === window && window.isVisible && presentation.isPinned
                      && heldPresentation == held, "Manual show did not pin the visible overlay")
        }
        try check(menu.presentations == 2 && button.menu == nil,
                  "Left-click opened a menu or right-click left an attached menu")
        handleStatusItemClick(.leftMouseUp, modifiers: .control, sender: button)
        try check(menu.presentations == 3 && button.menu == nil && !button.isHighlighted
                  && panel === window && window.isVisible && presentation.isPinned,
                  "Control-click did not open only the menu")
        hide()
        try check(!window.isVisible && !presentation.isPinned, "Explicit close did not dismiss/reset the overlay")
        print("Status item/manual show: right/left and control-click routing; status, menu Open and manual show pin an existing manual/held panel, Option hold invocation stays unpinned, profile redisplay keeps the pin; reuse and explicit close passed without Option input.")
    }
    /// R357: the prepared overlay and the rebuild fallback place one anchor
    /// identically, and taking the preload for that anchor keeps it. Uses a real
    /// screen's geometry but never orders a panel in.
    func verifyOptionAnchorPlacementForPreview() throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: "TileLauncher.HoldAnchor", code: 20,
                                          userInfo: [NSLocalizedDescriptionKey: message]) }
        }
        guard let screen = NSScreen.screens.first else { print("Option anchor placement: skipped, no screen."); return }
        let visible = screen.visibleFrame
        let anchors = [CGPoint(x: visible.midX, y: visible.midY), CGPoint(x: visible.minX + 8, y: visible.maxY - 8)]
        guard PanelLayout.calculate(visibleFrame: visible, cursor: anchors[0], scale: PanelLayout.preferredScale).supported else {
            print("Option anchor placement: skipped, screen below the supported panel size.")
            return
        }
        defer { discardPreparedOverlay() }
        for (index, anchor) in anchors.enumerated() {
            discardPreparedOverlay()
            prepareOverlay(anchor: anchor)
            guard let ready = prepared else { throw NSError(domain: "TileLauncher.HoldAnchor", code: 21) }
            let layout = ready.content.snapshot.layout
            guard let rebuilt = buildOverlay(restoring: nil, anchor: anchor, reportErrors: false) else {
                throw NSError(domain: "TileLauncher.HoldAnchor", code: 22)
            }
            rebuilt.panel.contentView = nil
            try check(rebuilt.content.snapshot.layout == layout, "Prepared and rebuilt overlays placed anchor \(index) differently")
            try check(visible.contains(layout.frame), "Anchor \(index) placed the overlay outside the visible frame")
            if index == 0 {
                try check(abs(layout.frame.midX - anchor.x) < 0.001 && abs(layout.frame.midY - anchor.y) < 0.001,
                          "A centered anchor is not the panel center")
            }
            guard let taken = takePreparedOverlay(anchor: anchor) else {
                throw NSError(domain: "TileLauncher.HoldAnchor", code: 23)
            }
            taken.panel.contentView = nil
            try check(taken.panel === ready.panel && taken.content.snapshot.layout == layout && prepared == nil,
                      "Taking the preload for its own anchor moved or rebuilt it")
        }
        print("Option anchor placement: prepared, rebuilt and taken overlays agree for centered and edge anchors without showing a panel.")
    }
    /// AC-004 AC-006 AC-007 — Isolated native verification: synthetic callbacks, no windows or app launch.
    /// Spec 2절 닫히는 규칙: with Option held a run keeps the overlay, pinned
    /// closes it; Finder places always close; a windowless quit never closes.
    func verifyClickExecutionForPreview() throws {
        hold.canTriggerHold = { false }
        guard let option = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .option,
                                            timestamp: 1, windowNumber: 0, context: nil, characters: "",
                                            charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58) else {
            throw NSError(domain: "TileLauncher.Preview", code: 60)
        }
        _ = hold.handle(option, external: false)
        defer { hold.stop(); clearKeyboardFeedback(); presentation.reset() }
        for pinned in [false, true] {
            for kind in [OverlayAction.run, .leave] {
                presentation.reset()
                if pinned { presentation.pin() }
                hold.isShowing = true
                heldPresentation = true
                var runs = 0
                // Twice: an overlay kept after the first run takes another at once.
                performImmediately(kind) { runs += 1 }
                if hold.isShowing { performImmediately(kind) { runs += 1 } }
                let stays = kind == .run && !pinned
                guard hold.optionDown, runs == (stays ? 2 : 1), hold.isShowing == stays else {
                    throw NSError(domain: "TileLauncher.Preview", code: 61, userInfo: [NSLocalizedDescriptionKey:
                        "Run rule: kind=\(kind), pinned=\(pinned), runs=\(runs), showing=\(hold.isShowing)"])
                }
                if stays {
                    // Still held and unpinned: releasing Option is what closes it.
                    guard !presentation.isPinned, presentation.dismisses(for: .release) else {
                        throw NSError(domain: "TileLauncher.Preview", code: 62)
                    }
                }
            }
        }
        for pinned in [false, true] {
            presentation.reset()
            if pinned { presentation.pin() }
            hold.isShowing = true
            var quits = 0
            let target = WindowItem(id: UUID(), pid: 123, appName: "Synthetic", appURL: nil, title: "Synthetic", minimized: false,
                                    isApplication: true)
            requestQuit(windowless: target, request: { _ in quits += 1; return nil })
            requestQuit(windowless: target, request: { _ in quits += 1; return nil })
            guard quits == 2, hold.isShowing, presentation.isPinned, !presentation.dismisses(for: .release),
                  !presentation.dismisses(for: .outsideClick), presentation.dismisses(for: .escape) else {
                throw NSError(domain: "TileLauncher.Preview", code: 65)
            }
        }
        print("AppDelegate: runs keep a held overlay and close a pinned one, Finder places close both, windowless quits keep both; nothing waits for the Option release. No real apps launched or terminated.")
    }
    /// AC-003 AC-005 AC-011 AC-030 AC-031 AC-032 AC-034 AC-036 — The real ⌥+number path (selectNumber → select → performImmediately) on an
    /// offscreen panel with fixture content. interceptRun counts each run instead
    /// of launching an app or focusing a window; Option is synthetic flagsChanged.
    func verifyNumberExecutionForPreview(content: OverlayContent) throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: "TileLauncher.Number", code: 80,
                                          userInfo: [NSLocalizedDescriptionKey: message]) }
        }
        func flags(_ modifiers: NSEvent.ModifierFlags, _ time: TimeInterval) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers,
                                               timestamp: time, windowNumber: 0, context: nil, characters: "",
                                               charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58) else {
                throw NSError(domain: "TileLauncher.Number", code: 81)
            }
            return event
        }
        let pins = content.snapshot.pins, windows = content.snapshot.windows
        try check(pins.count >= 3 && !windows.isEmpty && !content.snapshot.shortcuts.targetsWindows(command: false),
                  "Fixture lacks registered apps/windows or the default number mapping")
        let window = DeckPanel(contentRect: NSRect(x: -20000, y: -20000, width: 32, height: 32),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        var runs: [String] = []
        var time: TimeInterval = 100
        interceptRun = { runs.append($0) }
        installHoldDismissal()
        hold.hasPressedMouseButtons = { false }
        hold.canTriggerHold = { true }
        // Stands in for the 0.25 s show timer so the release counts as a held close.
        hold.onQuickReopen = { _, _ in true }
        defer {
            interceptRun = nil
            hide()
            hold.stop()
            hold.onHide = nil; hold.onQuickReopen = nil; hold.canTriggerHold = nil
            hold.hasPressedMouseButtons = { NSEvent.pressedMouseButtons != 0 }
            heldPresentation = false
            optionReopen.cancel()
            window.close()
        }
        func open(pinned: Bool) throws {
            hide()
            panel = window
            visibleContent = content
            window.orderFront(nil)
            hold.isShowing = false
            time += 1
            _ = hold.handle(try flags(.option, time), external: false)
            hold.isShowing = true
            heldPresentation = true
            if pinned { presentation.pin() }
            runs = []
            try check(window.isVisible && hold.optionDown && presentation.isPinned == pinned, "Fixture overlay did not open")
        }
        func release() throws {
            time += 1
            _ = hold.handle(try flags([], time), external: false)
        }
        // Held: ⌥2 runs at the press and stays open; releasing closes without a
        // second run and still remembers the place (D-036-2, D-037-1).
        try open(pinned: false)
        selectNumber(1, command: false)
        try check(runs.count == 1 && runs[0].hasPrefix("app:") && window.isVisible
                  && presentation.execution?.target == "pin:\(pins[1].id)", "Held ⌥2 did not run at once and stay open")
        selectNumber(2, command: false)
        try check(runs.count == 2 && window.isVisible && presentation.execution?.target == "pin:\(pins[2].id)",
                  "A second held number did not run at once")
        // An early clear (invalid number, profile switch) resumes a deferred refresh.
        clearKeyboardFeedback()
        try check(presentation.execution == nil && overlayRefresh != nil, "Early feedback clear dropped the refresh")
        try release()
        try check(runs.count == 2 && !window.isVisible && optionReopen.take(at: time + 0.1) != nil,
                  "Release ran again, stayed open or forgot the place after a run")
        // ⌥⌘1 on a window, then a Space notification arriving after the release.
        try open(pinned: false)
        selectNumber(0, command: true)
        try check(runs == ["window:\(windows[0].id)"] && window.isVisible, "Held ⌥⌘1 did not switch at once and stay open")
        try release()
        hide(reason: .spaceChange)
        try check(!window.isVisible && optionReopen.take(at: time + 0.1) != nil,
                  "A late Space notification wiped the quick-reopen place")
        // Pinned: ⌥2 runs and closes (D-034-3).
        try open(pinned: true)
        selectNumber(1, command: false)
        try check(runs.count == 1 && !window.isVisible && presentation.execution == nil, "Pinned ⌥2 did not run and close")
        try release()
        try check(runs.count == 1, "Release after a pinned run ran again")
        // ⌥X while holding, then a number: pinned rule applies.
        try open(pinned: false)
        pinOverlay()
        selectNumber(1, command: false)
        try check(runs.count == 1 && !window.isVisible, "⌥X then ⌥2 did not run and close")
        try release()
        // AC-030…032: exercise actual click, keyboard and browser routing without sending Finder events.
        var places: [(URL?, FinderWindowMode)] = []
        interceptFinder = { places.append(($0, $1)) }
        let original = content.snapshot
        let initialDefault = settings.finderWindowDefault
        defer {
            interceptFinder = nil
            content.snapshot = original
            settings.finderWindowDefault = initialDefault
        }
        // Each explicit choice must also win when it differs from the Mac default.
        let choices: [(FinderWindowMode, FinderWindowMode?, FinderWindowMode)] = [
            (.reuse, nil, .reuse), (.newWindow, nil, .newWindow),
            (.reuse, .newWindow, .newWindow), (.newWindow, .reuse, .reuse)
        ]
        for (defaultMode, choice, mode) in choices {
            settings.finderWindowDefault = defaultMode
            let folder = PinnedItem(kind: .folder, path: "/Preview/Downloads", bundleID: nil,
                                    name: "Downloads", openMode: .finder, finderWindowMode: choice)
            let trash = PinnedItem(kind: .trash, path: "/Preview/.Trash", bundleID: nil,
                                   name: "Trash", finderWindowMode: choice)
            content.snapshot = OverlaySnapshot(context: nil, contextWindowTitle: nil, apps: [], windows: [],
                layout: original.layout, permission: false, pins: [folder, trash], profileID: original.profileID,
                profileName: original.profileName, shortcuts: original.shortcuts, commands: [])
            for (index, item) in [folder, trash].enumerated() {
                for number in [false, true] {
                    try open(pinned: number)
                    places.removeAll()
                    if number { selectNumber(index, command: false) } else { select(pin: item) }
                    try release()
                    try check(!window.isVisible && places.count == 1 && places[0].1 == mode
                              && places[0].0 == (index == 0 ? folder.url : nil), "Wrong Finder target or mode")
                }
            }
            try open(pinned: false)
            let browsing = FolderBrowser()
            browser = browsing
            var root = folder
            root.setOpenMode(.overlay)
            places.removeAll()
            select(pin: root)
            try check(places.isEmpty && window.isVisible && browsing.current == folder.url, "Exploring opened Finder")
            let child = folder.url.appendingPathComponent("Child")
            browsing.path.append(child)
            openBrowsedFolder(child, from: browsing)
            try release()
            try check(!window.isVisible && browsing.current == nil && browsing.originatingPin == nil && places.count == 1
                      && places[0].0 == child && places[0].1 == mode, "Lost subfolder or originating pin mode")
        }
        print("Finder routing: Mac default and explicit overrides, click, number, unified Trash, overlay child and dismissal passed. No Finder events sent.")
        print("AppDelegate numbers: ⌥+number runs at the press through selectNumber, held stays open, pinned and ⌥X close, release never reruns, quick reopen survives a run and a late Space notification, early feedback clear refreshes. Runs were intercepted; no app launched or window focused.")
    }
    /// AC-023 AC-024 AC-025 AC-027 AC-028 — The production registered-app route
    /// (select(pin:)/selectNumber → RegisteredAppSelection → ApplicationLaunchMonitor)
    /// with a replaced platform. Callbacks are released by hand, so late results
    /// do not depend on waiting. No app is read, opened or activated. Uses a
    /// throwaway delegate: the replaced platform and monitor are not restored.
    func verifyRegisteredAppRoutingForPreview(content: OverlayContent) throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: "TileLauncher.RegisteredApp", code: 110,
                                          userInfo: [NSLocalizedDescriptionKey: message]) }
        }
        func flags(_ modifiers: NSEvent.ModifierFlags, _ time: TimeInterval) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers,
                                               timestamp: time, windowNumber: 0, context: nil, characters: "",
                                               charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58) else {
                throw NSError(domain: "TileLauncher.RegisteredApp", code: 111)
            }
            return event
        }
        let pins = content.snapshot.pins, windows = content.snapshot.windows
        try check(pins.count >= 2 && pins[0].kind == .app && pins[1].kind == .app && !windows.isEmpty
                  && !content.snapshot.shortcuts.targetsWindows(command: false),
                  "Fixture lacks registered apps/windows or the default number mapping")
        let first = pins[0].url.path, second = pins[1].url.path
        let target = UUID()
        let elsewhere = RegisteredWindowObservation(
            windows: [RegisteredWindow(id: target, desktop: .other, ordinary: true, minimized: false)])
        let current = RegisteredWindowObservation(
            windows: [RegisteredWindow(id: UUID(), desktop: .current, ordinary: true, minimized: false)])
        let folder = PinnedItem(kind: .folder, path: "/Preview/Folder", bundleID: nil, name: "폴더")
        var alive = true
        let process = RegisteredProcess(pid: -1, isSame: { alive }, isHidden: { false }, activate: { false })
        var running: Set<String> = []
        var probes: [(path: String, ticket: SelectionTicket, reply: (RegisteredWindowObservation?) -> Void)] = []
        var focuses: [(id: UUID, finish: (RegisteredFocusResult) -> Void)] = []
        var opened: [String] = [], reports: [String] = []
        var probedPath = ""
        registeredApps = RegisteredAppPlatform(
            process: { url in
                probedPath = url.path
                return running.contains(url.path) ? process : nil
            },
            observe: { _, ticket, reply in probes.append((path: probedPath, ticket: ticket, reply: reply)) },
            focus: { _, id, _, completion in focuses.append((id: id, finish: completion)) },
            report: { reports.append($0) })

        let window = DeckPanel(contentRect: NSRect(x: -20000, y: -20000, width: 32, height: 32),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        var time: TimeInterval = 100
        installHoldDismissal()
        hold.hasPressedMouseButtons = { false }
        hold.canTriggerHold = { true }
        hold.onQuickReopen = { _, _ in true }
        defer {
            interceptRun = nil
            hide()
            hold.stop()
            hold.onHide = nil; hold.onQuickReopen = nil; hold.canTriggerHold = nil
            hold.hasPressedMouseButtons = { NSEvent.pressedMouseButtons != 0 }
            heldPresentation = false
            optionReopen.cancel()
            window.close()
        }
        func open(pinned: Bool = false) throws {
            hide()
            running = [first, second]
            alive = true
            probes = []; focuses = []; opened = []; reports = []
            // A fresh gate: the previous scenario may still be "launching".
            launches = ApplicationLaunchMonitor(now: { 0 }, running: { [] }, observesSystem: false) { url, _ in
                opened.append(url.path)
            }
            panel = window
            visibleContent = content
            window.orderFront(nil)
            hold.isShowing = false
            time += 1
            _ = hold.handle(try flags(.option, time), external: false)
            hold.isShowing = true
            heldPresentation = true
            if pinned { presentation.pin() }
            try check(window.isVisible && hold.optionDown && presentation.isPinned == pinned, "Fixture overlay did not open")
        }
        func release() throws {
            time += 1
            _ = hold.handle(try flags([], time), external: false)
        }
        for number in [false, true] {
            let press: (Int) -> Void = { [self] index in
                if number { selectNumber(index, command: false) } else { select(pin: pins[index]) }
            }
            let way = number ? "⌥+number" : "click"
            // Switch: held stays until the release, pinned closes; neither the
            // close nor the release stops the switch, and a failure never opens.
            for pinned in [false, true] {
                try open(pinned: pinned)
                press(0)
                try check(probes.map(\.path) == [first] && opened.isEmpty && window.isVisible == !pinned,
                          "\(way) did not look for a window first, or the overlay rule changed (pinned=\(pinned))")
                try release()
                try check(!window.isVisible && probes[0].ticket.active, "\(way): release kept the overlay or cancelled the switch")
                probes[0].reply(elsewhere)
                try check(focuses.map(\.id) == [target] && opened.isEmpty, "\(way) did not switch to the only window once")
                focuses[0].finish(.failed(.unconfirmed))
                focuses[0].finish(.failed(.unconfirmed))
                try check(reports.count == 1 && opened.isEmpty && focuses.count == 1, "\(way): failure reopened the app or repeated its error")
            }
            // Unknown state: one ordinary open; a pending launch blocks both.
            try open()
            press(0)
            probes[0].reply(nil)
            probes[0].reply(elsewhere)
            try check(opened == [first] && focuses.isEmpty && launches.isBlocked(pins[0].url), "\(way): unknown state was not one ordinary open")
            press(0)
            try check(probes.count == 1 && opened == [first], "\(way) ran again while the app was launching")
            try release()
            // Not running: opens at once, without a window read.
            try open()
            running = []
            press(0)
            try check(probes.isEmpty && focuses.isEmpty && opened == [first] && reports.isEmpty, "\(way): a closed app was not opened once")
            try release()
            // Running at the press but gone (or replaced) when the read answers:
            // never launched again, whatever the late observation says.
            for late in [nil, current, elsewhere] as [RegisteredWindowObservation?] {
                try open()
                press(0)
                alive = false
                probes[0].reply(late)
                try check(probes.count == 1 && opened.isEmpty && focuses.isEmpty && reports.isEmpty
                          && !launches.isBlocked(pins[0].url), "\(way): an app that quit during the read was acted on")
                try release()
            }
            try open()
            press(0)
            probes[0].reply(elsewhere)
            alive = false
            focuses[0].finish(.failed(.closed))
            try check(focuses.count == 1 && opened.isEmpty && reports.isEmpty, "\(way): an app that quit during the switch was reported or reopened")
            try release()
            // A newer selection silences the older switch at both stages.
            let selections: [(name: String, opens: [String], run: () -> Void)] = [
                ("registered app", [], { press(1) }),
                ("registered app, ordinary open", [second], { running = [first]; press(1) }),
                ("recent window", [], { [self] in
                    interceptRun = { _ in }
                    select(window: windows[0])
                    interceptRun = nil
                }),
                ("folder in the overlay", [], { [self] in select(pin: folder) }),
                // Menus, app settings, recent apps and Finder folders share this entry.
                ("other run", [], { [self] in performImmediately(.run) {} })]
            for newer in selections {
                for switching in [false, true] {
                    try open()
                    press(0)
                    if switching { probes[0].reply(elsewhere) }
                    newer.run()
                    if switching { focuses[0].finish(.failed(.rejected)) } else { probes[0].reply(elsewhere) }
                    try check(!probes[0].ticket.active && focuses.count == (switching ? 1 : 0)
                              && opened == newer.opens && reports.isEmpty,
                              "\(way): a late result acted after \(newer.name) (switching=\(switching))")
                    try release()
                }
            }
            // Reverse: a recent-window/menu focus requested before the press must
            // not complete after it. This tracker is not enabled, so no AX is read.
            try open()
            var late = 0, drained = false
            tracker.focus(id: UUID()) { _ in late += 1 }
            press(0)
            try release()
            tracker.observeRegistered(process, ticket: SelectionTicket()) { _ in drained = true }
            let deadline = Date().addingTimeInterval(3)
            while !drained, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            try check(drained && late == 0 && probes.count == 1 && probes[0].ticket.active,
                      "\(way): an earlier window focus completed after the registered app was chosen")
        }
        print("AppDelegate registered apps: click and ⌥+number look for a window once, then switch or open once; release and pinned close keep the switch, failure never opens, newer selections silence late results in both directions. The platform was replaced; no app opened and no Space changed.")
    }
    /// Real HoldMonitor gestures through the production dismissal wiring and
    /// decision, with synthetic modifier events only: no panel, window, Space or app.
    func verifyOptionHoldDismissalForPreview() throws {
        func flags(_ modifiers: NSEvent.ModifierFlags, _ time: TimeInterval) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers,
                                               timestamp: time, windowNumber: 0, context: nil, characters: "",
                                               charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58) else {
                throw NSError(domain: "TileLauncher.Preview", code: 67)
            }
            return event
        }
        installHoldDismissal()
        hold.hasPressedMouseButtons = { false }
        defer {
            hold.onAbandon = nil
            hold.stop()
            hold.onHide = nil; hold.onQuickReopen = nil; hold.canTriggerHold = nil
            hold.hasPressedMouseButtons = { NSEvent.pressedMouseButtons != 0 }
            heldPresentation = false
            presentation.reset()
        }
        var time: TimeInterval = 10
        for held in [false, true] {
            for pinned in [false, true] {
                hold.onAbandon = nil
                hold.stop()
                presentation.reset()
                if pinned { presentation.pin() }
                var abandons = 0
                hold.onAbandon = { abandons += 1 }
                // Held: Option arms the real gesture; quick reopen stands in for
                // the 0.25 s show timer. Manual: the overlay is already visible.
                hold.isShowing = !held
                hold.canTriggerHold = { held }
                hold.onQuickReopen = { _, _ in held }
                time += 1
                let press = try flags(.option, time)
                _ = hold.handle(press, external: false)
                hold.isShowing = true
                heldPresentation = held
                let keeps = held || pinned
                guard hold.optionDown, dismissesFollowingOptionHold(.windowSelection) == !keeps,
                      dismissesFollowingOptionHold(.spaceChange) == !keeps,
                      dismissesFollowingOptionHold(.escape) else {
                    throw NSError(domain: "TileLauncher.Preview", code: 68, userInfo: [NSLocalizedDescriptionKey:
                        "Option hold decision: held=\(held), pinned=\(pinned)"])
                }
                time += 1
                let release = try flags([], time)
                _ = hold.handle(release, external: false)
                // Manual release only abandons the gesture; held release closes
                // through onHide unless pinned. Either way Option is now up.
                let closed = held && !pinned
                guard !hold.optionDown, hold.isShowing == !closed, abandons == (held ? 0 : 1),
                      presentation.isPinned == pinned,
                      dismissesFollowingOptionHold(.windowSelection) == !pinned,
                      dismissesFollowingOptionHold(.spaceChange) == !pinned else {
                    throw NSError(domain: "TileLauncher.Preview", code: 69, userInfo: [NSLocalizedDescriptionKey:
                        "Option release: held=\(held), pinned=\(pinned), showing=\(hold.isShowing), abandons=\(abandons)"])
                }
            }
        }
        print("AppDelegate: Option keeps window/Space transitions only for Option-held overlays; manual overlays abandon on release, held overlays close unless pinned, Escape always closes.")
    }
    #endif
    #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
    /// Same optional-LHS query, assignments and completion order as the
    /// flag-off body; the token begins inside the RHS, so the OS query (and its
    /// record) happens exactly when the original would perform it.
    private func refreshFocus(source: ProfileDiagnostics.Source, completion: (() -> Void)? = nil) {
        Task { @MainActor [weak self] in
            var token: ProfileDiagnosticsRecorder.QueryToken?
            var returned: String?
            do {
                self?.settings.recordFocusObservation(try await { @MainActor in
                    token = ProfileDiagnosticsRecorder.shared.beginQuery(source)
                    let id = try await LauncherFocusIntent.current.profile?.id
                    returned = id
                    return id
                }())
                ProfileDiagnosticsRecorder.shared.completeQuery(token, source: source, returned: returned, failed: false)
            } catch {
                self?.settings.recordFocusObservation(nil)
                ProfileDiagnosticsRecorder.shared.completeQuery(token, source: source, returned: nil, failed: true)
            }
            completion?()
        }
    }
    #else
    private func refreshFocus(completion: (() -> Void)? = nil) {
        Task { @MainActor [weak self] in
            do {
                self?.settings.recordFocusObservation(try await LauncherFocusIntent.current.profile?.id)
            }
            catch { self?.settings.recordFocusObservation(nil) }
            completion?()
        }
    }
    #endif
    #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
    /// Called by the recorder only while recording.
    private func profileDiagnosticState() -> ProfileDiagnostics.State {
        ProfileDiagnostics.State(focusProfileID: settings.focusProfileID,
                                 profileIDs: Set(settings.profiles.map(\.id)),
                                 snapshot: .make(settings: settings, presentationProfileID: presentation.profile?.id,
                                                 panelVisible: panel?.isVisible == true),
                                 defaultProfileID: settings.defaultProfileID)
    }
    #endif
    private func changeProfile(_ id: String?) {
        if let id {
            settings.selectProfile(id)
            redisplayProfile()
            #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
            ProfileDiagnosticsRecorder.shared.noteInvocation(.manualSelection)
            #endif
        } else {
            settings.followFocus = true
            #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
            ProfileDiagnosticsRecorder.shared.noteInvocation(.followFocusSelection)
            #endif
            let originalPanel = panel
            let revision = profileChangeRevision
            #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
            refreshFocus(source: .autoSelect) { [weak self, weak originalPanel] in
                guard let self, let originalPanel, self.settings.followFocus,
                      self.profileChangeRevision == revision,
                      self.panel === originalPanel, originalPanel.isVisible else { return }
                self.redisplayProfile()
            }
            #else
            refreshFocus { [weak self, weak originalPanel] in
                guard let self, let originalPanel, self.settings.followFocus,
                      self.profileChangeRevision == revision,
                      self.panel === originalPanel, originalPanel.isVisible else { return }
                self.redisplayProfile()
            }
            #endif
        }
    }
    private func redisplayProfile() {
        displayProfile(settings.activeProfile)
    }
    private func displayProfile(_ profile: LauncherProfile) {
        guard panel?.isVisible == true else { return }
        browser?.close()
        clearKeyboardFeedback()
        profileChangeRevision += 1
        presentation.profile = profile
        iconReadAhead?.prepareRegistered(profile.items)
        resizeOverlay(registeredCount: profile.items.count)
    }
    private func resizeOverlay(registeredCount: Int, workRows: CGFloat? = nil) {
        guard browser?.current == nil, let panel, panel.isVisible, let content = visibleContent,
              let screen = panel.screen ?? NSScreen.screens.first(where: { $0.visibleFrame.intersects(panel.frame) }) else { return }
        let old = content.snapshot.layout
        let current = PanelLayout(frame: panel.frame, compact: old.compact, supported: old.supported, scale: old.scale)
        let fitted = current.refittingContent(registeredCount: registeredCount, visibleFrame: screen.visibleFrame,
                                             workRows: workRows ?? content.snapshot.workRows())
        guard fitted != old || fitted.frame != panel.frame else { return }
        content.snapshot.layout = fitted
        panel.setFrame(fitted.frame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
    }
    private func cycleProfile(_ step: Int) {
        guard let currentID = presentation.profile?.id ?? visibleSnapshot?.profileID,
              let next = ProfileNavigation.target(in: settings.profiles, currentID: currentID, step: step) else { return }
        // This is a presentation override, never a change to Focus or saved manual selection.
        displayProfile(next)
        #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
        ProfileDiagnosticsRecorder.shared.noteInvocation(.temporaryCycle)
        #endif
    }
    /// ⌥+number runs the item the moment it is pressed, exactly like a click
    /// (D-036-2). Nothing waits for the Option release.
    private func selectNumber(_ index: Int, command: Bool) {
        guard let snapshot = visibleSnapshot, browser?.current == nil else { NSSound.beep(); return }
        if snapshot.shortcuts.targetsWindows(command: command) {
            guard snapshot.windows.indices.contains(index) else { NSSound.beep(); return }
            let window = snapshot.windows[index]
            if window.isApplication, let url = window.appURL, launches.isBlocked(url) { return }
            select(window: window)
            showKeyboardExecution(target: "window:\(window.id)",
                                  title: window.isApplication ? window.appName : "\(window.appName) — \(window.title)")
        } else {
            let pins = presentation.profile?.items ?? snapshot.pins
            guard pins.indices.contains(index) else { NSSound.beep(); return }
            let pin = pins[index]
            if pin.kind == .app && launches.isBlocked(pin.url) { return }
            select(pin: pin)
            // Browsing a folder inside the overlay is navigation, not a run.
            if !pin.opensInOverlay { showKeyboardExecution(target: "pin:\(pin.id)", title: pin.name) }
        }
    }
    private func select(pin: PinnedItem) {
        if pin.kind == .trash { selectFinderPlace(folder: nil, from: pin) }
        else if pin.kind == .app { selectRegisteredApp(pin) }
        else if pin.opensInOverlay {
            // Not a run, but still a new selection (AC-028). While a folder is
            // shown no window/app tile can start another switch, so entering
            // subfolders has nothing to cancel; files run performImmediately.
            tracker.selections.cancel()
            clearKeyboardFeedback()
            browser?.open(pin)
        }
        else { selectFinderPlace(folder: pin.url, from: pin) }
    }
    private func select(menu: MenuCommand, context: AppItem?, window: WindowItem?, option: Bool = false) {
        guard !option || menu.optionCommand() != nil else { return }
        let action = option ? menu.optionCommand()! : menu
        guard let context, context.id == menu.appID else { return }
        performMenu(in: context, window: window) { [weak self] in
            self?.menuUsage.suppressLauncherAction(action, primary: menu)
            self?.menuCatalog.execute(action, in: context, shortcut: { [weak self] in
                if !option { self?.settings.updateShortcut($0, for: menu.id) }
            }, identifier: { [weak self] in
                if !option { self?.settings.updateMenuIdentifier($0, for: menu.id) }
            }) { [weak self] message in
                if let message { self?.error(message) } else {
                    self?.settings.recordUse(menu.id)
                    self?.scheduleOverlayRefresh()
                }
            }
        }
    }
    private func selectAppSettings(context: AppItem?, window: WindowItem?) {
        guard settings.showAppSettingsTile, let context, appSettingsMenu.hasSettings(in: context) else { return }
        performMenu(in: context, window: window) { [weak self] in
            self?.appSettingsMenu.execute(in: context, prepare: { [weak self] command, press in
                self?.menuUsage.suppressLauncherAction(command, completion: press)
            }) { [weak self] message in
                if let message { self?.error(message) }
            }
        }
    }
    private func performMenu(in context: AppItem, window: WindowItem?, run: @escaping () -> Void) {
        performImmediately(.run) { [weak self] in
            guard let self else { return }
            guard let running = NSRunningApplication(processIdentifier: context.pid), !running.isTerminated else {
                self.error("메뉴를 사용할 앱이 종료되었습니다.")
                return
            }
            if let window {
                self.tracker.focus(id: window.id) { [weak self] message in
                    if let message { self?.error(message) } else { run() }
                }
            } else {
                NSApp.yieldActivation(to: running)
                if running.activate(options: []) { run() }
                else { self.error("메뉴를 사용할 앱을 활성화하지 못했습니다.") }
            }
        }
    }
    private func select(app: AppItem) {
        if let url = app.url, launches.isBlocked(url) { return }
        performImmediately(.run) { [weak self] in
            guard let running = NSRunningApplication(processIdentifier: app.pid) else {
                self?.error("앱이 종료되었습니다.")
                return
            }
            NSApp.yieldActivation(to: running)
            if !running.activate(options: []) { self?.error("앱을 활성화하지 못했습니다.") }
        }
    }
    private func select(window: WindowItem) {
        if let handoff = window.handoff {
            performImmediately(.run) { [weak self] in
                self?.dockHandoff.press(handoff) { message in if let message { self?.error(message) } }
            }
            return
        }
        if window.isApplication, let url = window.appURL, launches.isBlocked(url) { return }
        // A held overlay survives the switch, even to another desktop (D-066-2).
        // Only an unpinned overlay that Option no longer holds leaves with it.
        let kind: OverlayAction = window.isApplication || !dismissesFollowingOptionHold(.windowSelection) ? .run : .leave
        performImmediately(kind) { [weak self] in
            if self?.intercepted("window:\(window.id)") == true { return }
            self?.tracker.focus(id: window.id) { message in
                if let message { self?.error(message) }
            }
        }
    }
    private func requestQuit(windowless window: WindowItem,
                             request: (NSRunningApplication?) -> String? = ApplicationTermination.request) {
        guard window.isApplication else { return }
        performImmediately(.quit) { [weak self] in
            if let message = request(window.runningApplication) { self?.error(message) }
            self?.scheduleOverlayRefresh()
        }
    }
    private func select(url: URL) {
        if url.pathExtension.lowercased() == "app" {
            launchApplication(at: url)
            return
        }
        performImmediately(.run) { [weak self] in
            if !NSWorkspace.shared.open(url) { self?.error("항목을 열지 못했습니다. 이동되었거나 삭제되었는지 확인해 주세요.") }
        }
    }
    private func launchApplication(at url: URL) {
        guard !launches.isBlocked(url) else { return }
        performImmediately(.run) { [weak self] in
            if self?.intercepted("app:\(url.path)") == true { return }
            self?.launches.launch(at: url, title: url.deletingPathExtension().lastPathComponent) { [weak self] message in
                self?.error(message)
            }
        }
    }
    /// Registered app tile, by click or ⌥+number: switches to its window when
    /// that is only on another desktop, otherwise opens the app once (D-093).
    /// Folder-browser apps and recent apps do not come here.
    private func selectRegisteredApp(_ pin: PinnedItem) {
        guard !launches.isBlocked(pin.url) else { return }
        performImmediately(.run) { [weak self] in
            guard let self, !self.intercepted("app:\(pin.url.path)") else { return }
            let platform = self.registeredApps
            let ticket = self.tracker.selections.begin()
            let open: () -> Void = { [weak self] in
                _ = self?.launches.launch(at: pin.url, title: pin.name, failure: platform.report)
            }
            guard let process = platform.process(pin.url) else { open(); return }
            RegisteredAppSelection.run(ticket: ticket, sameProcess: process.isSame,
                                       observe: { platform.observe(process, ticket, $0) },
                                       focus: { platform.focus(process, $0, ticket, $1) },
                                       open: open, failure: { platform.report($0.message) })
        }
    }
    @objc func openSettings() {
        showSettings(.general, context: lastContext)
    }
    private func showSettings(_ destination: SettingsDestination, context: AppItem?) {
        tracker.selections.cancel()
        hide()
        settingsNavigation.open(destination, app: context)
        if let preferences {
            preferencesEditor?.activate()
            // A reused window may not appear again in SwiftUI; the agreed lock
            // still covers this opening's initial read and any pending choice.
            settings.syncStatus.setSettingsVisible?(true)
            settings.syncStatus.refresh?()
            if !preferences.isVisible {
                sizeSettingsWindow(preferences)
                preferences.center()
            }
            NSApp.activate()
            preferences.makeKeyAndOrderFront(nil)
            return
        }
        let editor = SettingsEditingSession(source: settings)
        preferencesEditor = editor
        let view = SettingsView(settings: settings, loginItem: loginItem, navigation: settingsNavigation,
                                requestPermission: requestPermission, openAppManagementSettings: openAppManagementSettings,
                                editor: editor)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsWindowLayout.defaultWidth, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "\(AppIdentity.name) 설정"
        window.titleVisibility = .hidden
        window.contentView = NSHostingView(rootView: view)
        sizeSettingsWindow(window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        preferences = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === preferences else { return }
        preferencesEditor?.registered.cancelDockImport()
        preferencesEditor?.pause()
        // Closing releases the settings-only edit lock; drafts are kept.
        settings.syncStatus.setSettingsVisible?(false)
    }
    private func sizeSettingsWindow(_ window: NSWindow) {
        MainActor.assumeIsolated {
            loginItem.refresh()
            let size = SettingsWindowLayout.fittedContentSize(settings: settings, loginItem: loginItem)
            SettingsWindowLayout.apply(to: window, contentSize: size,
                                       visibleFrame: window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame)
        }
    }
    private func error(_ message: String) {
        let alert = NSAlert()
        alert.messageText = AppIdentity.name
        alert.informativeText = message
        alert.addButton(withTitle: "확인")
        NSApp.activate()
        alert.runModal()
    }
    private func openBrowsedFolder(_ url: URL, from source: FolderBrowser) {
        guard source === browser, source.current == url, let pin = source.originatingPin else { return }
        selectFinderPlace(folder: url, from: pin)
    }
    /// Capture the target and mode before .leave closes and resets the folder browser.
    /// nil denotes Finder's unified Trash, never an individual volume's .Trash directory.
    private func selectFinderPlace(folder: URL?, from pin: PinnedItem) {
        let mode = pin.resolvedFinderWindowMode(defaultMode: settings.finderWindowDefault)
        performImmediately(.leave) { [weak self] in
            #if TILE_LAUNCHER_DIAGNOSTICS
            if let interceptFinder = self?.interceptFinder {
                interceptFinder(folder, mode)
                return
            }
            #endif
            if mode == .newWindow {
                guard let ticket = self?.tracker.selections.begin() else { return }
                FinderWindowOpener.openNewWindow(folder: folder, ticket: ticket) { [weak self] message in
                    self?.error(message)
                }
                return
            }
            guard let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
                self?.error("Finder를 찾지 못했습니다.")
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            if let folder {
                NSWorkspace.shared.open([folder], withApplicationAt: finder, configuration: configuration) { _, failure in
                    if let failure {
                        DispatchQueue.main.async {
                            self?.error("Finder에서 폴더를 열지 못했습니다. \(failure.localizedDescription)")
                        }
                    }
                }
                return
            }
            do {
                configuration.appleEvent = try FinderTrashRequest.makeOpenEvent()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: finder, configuration: configuration) { _, failure in
                    if let failure {
                        DispatchQueue.main.async {
                            self?.error("Finder의 통합 휴지통을 열지 못했습니다. \(failure.localizedDescription)")
                        }
                    }
                }
            } catch { self?.error(error.localizedDescription) }
        }
    }
    @objc func quit() { NSApp.terminate(nil) }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopenExistingInterface()
        return false
    }
    func applicationWillTerminate(_ notification: Notification) {
        #if TILE_LAUNCHER_PROFILE_DIAGNOSTICS
        ProfileDiagnosticsRecorder.shared.stop()   // bounded drain of accepted writes
        #endif
        MainActor.assumeIsolated { settingsSync?.shutdown() }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        dockHandoff.stopMonitoring()
        appSettingsMenu.cancel()
        iconReadAhead?.stop()
        hold.stop()
        menuUsage.stop()
        permissionTimer?.invalidate()
        DistributedNotificationCenter.default().removeObserver(self)

    }
}

// Register with AppKit, then acquire before constructing monitors or the status item.
let application = NSApplication.shared
#if TILE_LAUNCHER_DIAGNOSTICS
if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
    // Xcode's canvas owns its preview hosts. Never install global monitors,
    // acquire the user's app instance lock or create a status item here.
    application.setActivationPolicy(.prohibited)
    application.run()
    exit(0)
}

if let index = CommandLine.arguments.firstIndex(of: "--render-previews"),
   CommandLine.arguments.indices.contains(index + 1) {
    application.setActivationPolicy(.prohibited)
    do {
        try MainActor.assumeIsolated {
            try PreviewExport.render(to: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true))
        }
        exit(0)
    } catch {
        fputs("Preview export failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
// R390 saved profile/Focus eligibility with isolated defaults only.
if CommandLine.arguments.contains("--check-focus-profile-policy") {
    application.setActivationPolicy(.prohibited)
    do {
        try MainActor.assumeIsolated { try FocusProfilePolicyValidation.verify() }
        exit(0)
    } catch {
        fputs("Focus profile policy check failed.\n", stderr)
        exit(1)
    }
}
if let index = CommandLine.arguments.firstIndex(of: "--check-profile-settings-ui") {
    guard CommandLine.arguments.indices.contains(index + 1) else {
        fputs("Usage: --check-profile-settings-ui <output directory>\n", stderr)
        exit(2)
    }
    application.setActivationPolicy(.prohibited)
    let output = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
    Task { @MainActor in
        do {
            try await ProfileSettingsUIValidation.verify(to: output)
            exit(0)
        } catch {
            fputs("Profile settings UI check failed.\n", stderr)
            exit(1)
        }
    }
    application.run()
    exit(0)
}
// R383 synthetic caption/tile rendering; exits before the production instance.
if let index = CommandLine.arguments.firstIndex(of: "--check-menu-tile-caption") {
    application.setActivationPolicy(.prohibited)
    guard CommandLine.arguments.indices.contains(index + 1) else {
        fputs("Usage: --check-menu-tile-caption <output directory>\n", stderr)
        exit(2)
    }
    do {
        try MainActor.assumeIsolated {
            try MenuTileCaptionValidation.verify(to: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true))
        }
        exit(0)
    } catch {
        fputs("Menu tile caption check failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
// R357 Option anchor plus the hold regressions it touches: synthetic
// HoldMonitor events and unshown/offscreen panels; no event monitor, instance
// lock, status item or user settings (each delegate gets its own fixture suite).
if CommandLine.arguments.contains("--check-option-hold-anchor") {
    application.setActivationPolicy(.prohibited)
    do {
        try MainActor.assumeIsolated {
            func delegate(_ fixture: PreviewFixture) -> AppDelegate {
                AppDelegate(build: AppBuild(version: "preview", build: "1", fingerprint: "preview"), settings: fixture.settings)
            }
            try HoldAnchorValidation.verify()
            try PreviewExport.verifyQuickOptionReopen()
            for check in [{ try $0.verifyOptionHoldDismissalForPreview() }, { try $0.verifyStatusItemPinningForPreview() },
                          { try $0.verifyClickExecutionForPreview() },
                          { try $0.verifyOptionAnchorPlacementForPreview() }] as [(AppDelegate) throws -> Void] {
                let fixture = PreviewFixture(theme: .classic)
                try withExtendedLifetime(fixture) { try check(delegate(fixture)) }
            }
            let numberFixture = PreviewFixture(theme: .classic)
            try withExtendedLifetime(numberFixture) {
                try delegate(numberFixture).verifyNumberExecutionForPreview(content: numberFixture.content)
            }
            let registeredFixture = PreviewFixture(theme: .classic)
            try withExtendedLifetime(registeredFixture) {
                try delegate(registeredFixture).verifyRegisteredAppRoutingForPreview(content: registeredFixture.content)
            }
        }
        exit(0)
    } catch {
        fputs("Option hold anchor check failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
// R183 glass comparison: synthetic panels only, bypasses the production instance.
if let index = CommandLine.arguments.firstIndex(of: "--check-menu-icons"), CommandLine.arguments.indices.contains(index + 1) {
    application.setActivationPolicy(.prohibited)
    do {
        try MainActor.assumeIsolated {
            try MenuIconValidation.verify(to: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true))
        }
        exit(0)
    } catch { fputs("Menu icon check failed: \(error.localizedDescription)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--glass-compare") {
    application.setActivationPolicy(.accessory)
    let seconds = CommandLine.arguments.indices.contains(index + 1)
        ? TimeInterval(CommandLine.arguments[index + 1]) ?? 120 : 120
    MainActor.assumeIsolated { GlassComparison.show(seconds: seconds) }
    application.run()
    exit(0)
}
// R192 uncommitted press test: `--press-handoff <output.json> [seconds]`.
if let index = CommandLine.arguments.firstIndex(of: "--press-handoff"), CommandLine.arguments.indices.contains(index + 1) {
    application.setActivationPolicy(.prohibited)
    let seconds = CommandLine.arguments.indices.contains(index + 2) ? TimeInterval(CommandLine.arguments[index + 2]) ?? 600 : 600
    DockDiagnostics.press(output: URL(fileURLWithPath: CommandLine.arguments[index + 1]), seconds: seconds)
    application.run()
    exit(0)
}
// R192 read-only Dock probe: `--diagnose-dock <output.jsonl> [seconds]`. Bypasses the
// production instance; never presses Dock items.
if let index = CommandLine.arguments.firstIndex(of: "--diagnose-dock"), CommandLine.arguments.indices.contains(index + 1) {
    application.setActivationPolicy(.prohibited)
    let seconds = CommandLine.arguments.indices.contains(index + 2) ? TimeInterval(CommandLine.arguments[index + 2]) ?? 120 : 120
    DockDiagnostics.run(output: URL(fileURLWithPath: CommandLine.arguments[index + 1]), seconds: seconds)
    application.run()
    exit(0)
}
// Targeted read-only inventory diagnostics bypass the production instance and all UI.
if let index = CommandLine.arguments.firstIndex(of: "--diagnose-window-inventory") {
    application.setActivationPolicy(.prohibited)
    let ids = Set(CommandLine.arguments.dropFirst(index + 1))
    guard !ids.isEmpty, AXIsProcessTrusted() else {
        fputs("Inventory diagnostics need bundle IDs and existing AX trust; no prompt is shown.\n", stderr)
        exit(2)
    }
    let targets = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier.map(ids.contains) == true }
    let probe = WindowTracker()
    probe.onChange = { items in
        let rows: [[String: Any]] = items.map {
            ["app": $0.appName, "pid": $0.pid, "applicationOnly": $0.isApplication,
             "windowID": $0.windowID.map { NSNumber(value: $0) } ?? NSNull(), "desktop": $0.desktop.rawValue]
        }
        let data = try! JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
        print(String(data: data, encoding: .utf8)!)
        exit(0)
    }
    probe.synchronize(apps: targets.map { AppItem(id: $0.bundleIdentifier!, pid: $0.processIdentifier,
                                                 name: $0.localizedName ?? "", url: $0.bundleURL) },
                      active: nil, trusted: true)
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fputs("Inventory diagnostic timeout.\n", stderr); exit(3) }
    withExtendedLifetime(probe) { application.run() }
    exit(0)
}
#endif
#if TILE_LAUNCHER_DIAGNOSTICS || TILE_LAUNCHER_MENU_CAPTURE_DIAGNOSTICS
// Synthetic ticket/queue checks must exit before acquiring the live instance.
if CommandLine.arguments.contains("--check-menu-help-deferred") {
    application.setActivationPolicy(.prohibited)
    do {
        try MenuHelpDeferredValidation.run()
        exit(0)
    } catch {
        fputs("Deferred Help check failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
#endif
#if TILE_LAUNCHER_MENU_CAPTURE_DIAGNOSTICS
// R358 menu capture diagnostics check, compiled only with its own flag. Runs
// before the instance lock, monitors, status item and user settings; a missing
// path exits instead of falling through to the production app.
if let index = CommandLine.arguments.firstIndex(of: "--check-menu-capture-diagnostics") {
    application.setActivationPolicy(.prohibited)
    guard CommandLine.arguments.indices.contains(index + 1) else {
        fputs("Usage: --check-menu-capture-diagnostics <output directory>\n", stderr)
        exit(2)
    }
    do {
        try MainActor.assumeIsolated {
            try MenuCaptureDiagnosticsValidation.verify(to: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true))
        }
        exit(0)
    } catch {
        fputs("Menu capture diagnostics check failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
#endif
#if TILE_LAUNCHER_DIAGNOSTICS && TILE_LAUNCHER_PROFILE_DIAGNOSTICS
// R386 synthetic profile-diagnostics validation (Debug + profile flag only; no
// runtime recording start). Runs on the main run loop so injected async
// observers can complete; exits before the instance lock, delegate, status
// item and global monitors.
if let index = CommandLine.arguments.firstIndex(of: "--check-profile-diagnostics") {
    guard CommandLine.arguments.indices.contains(index + 1) else {
        fputs("Usage: --check-profile-diagnostics <output directory>\n", stderr)
        exit(2)
    }
    application.setActivationPolicy(.prohibited)
    let output = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
    Task { @MainActor in
        do {
            try await ProfileDiagnosticsValidation.verify(to: output)
            exit(0)
        } catch {
            fputs("Profile diagnostics check failed.\n", stderr)
            exit(1)
        }
    }
    application.run()
    exit(0)
}
#endif
let instanceLock: InstanceLock
let runningBuild: AppBuild
do {
    runningBuild = try InstanceCoordinator.build(at: Bundle.main.bundleURL)
    guard let lock = try InstanceCoordinator.acquire(build: runningBuild) else {

        exit(0)
    }
    instanceLock = lock
} catch {
    let alert = NSAlert()
    alert.messageText = "\(AppIdentity.name)를 시작하지 못했습니다."
    alert.informativeText = "중복 실행 확인에 실패했습니다. \(error.localizedDescription)"
    alert.runModal()
    exit(1)
}
let delegate = AppDelegate(build: runningBuild)
application.delegate = delegate
withExtendedLifetime(instanceLock) { application.run() }
