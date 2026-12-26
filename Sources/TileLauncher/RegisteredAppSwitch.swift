import AppKit
import DeckCore

/// The exact living process behind a registered app tile. The closures re-read
/// the process, so a later step cannot act on a reused PID or another copy.
struct RegisteredProcess {
    let pid: pid_t
    let isSame: () -> Bool
    let isHidden: () -> Bool
    /// Main thread only.
    let activate: () -> Bool
}

/// Platform work behind a registered app tile. Debug checks replace it, so the
/// click/⌥+number route, policy and cancellation run without touching real apps.
struct RegisteredAppPlatform {
    /// nil when the app is not running, still launching or not uniquely identified.
    var process: (URL) -> RegisteredProcess?
    var observe: (RegisteredProcess, SelectionTicket, @escaping (RegisteredWindowObservation?) -> Void) -> Void
    var focus: (RegisteredProcess, UUID, SelectionTicket, @escaping (RegisteredFocusResult) -> Void) -> Void
    var report: (String) -> Void
}

extension RegisteredFocusFailure {
    var message: String {
        switch self {
        case .permission: return "접근성 권한이 해제되었습니다."
        case .hidden: return "앱이 숨겨져 있어 창 전환을 멈췄습니다."
        case .closed: return "이 창이 닫혔습니다."
        case .minimized: return "창이 최소화되어 창 전환을 멈췄습니다."
        case .minimizedUnknown: return "창 상태를 확인하지 못해 창 전환을 멈췄습니다."
        case .desktopChanged: return "데스크탑 상태가 바뀌어 창 전환을 멈췄습니다. 다시 선택해 주세요."
        case .rejected: return "앱을 활성화하지 못했습니다."
        case .unconfirmed: return "선택한 창으로 전환됐는지 확인하지 못했습니다. 해당 데스크탑에서 창 상태를 확인해 주세요."
        }
    }
}

extension ApplicationLaunchMonitor {
    /// Same identity rule as a launch request. Two matching processes, or one
    /// that has not finished launching, are left to the ordinary open.
    static func registeredProcess(at url: URL, running: [NSRunningApplication]) -> RegisteredProcess? {
        let bundle = Bundle(url: url)
        let executable = bundle?.executableURL
        let identity = ApplicationLaunchIdentity(bundlePath: key(url), bundleID: bundle?.bundleIdentifier,
                                                 executablePath: executable.map(key))
        let matches: (NSRunningApplication) -> Bool = { app in
            if identity.matches(bundleID: app.bundleIdentifier, bundlePath: { app.bundleURL.map(key) },
                                executablePath: { app.executableURL.map(key) }) { return true }
            // A system app can report another path to the very same file. A
            // separate copy with the same identifier is a different file.
            guard let expected = identity.bundleID, expected == app.bundleIdentifier,
                  let executable, let other = app.executableURL else { return false }
            return isSameFile(executable, other)
        }
        let found = running.filter { !$0.isTerminated && matches($0) }
        guard found.count == 1, let app = found.first, app.isFinishedLaunching else { return nil }
        let pid = app.processIdentifier
        return RegisteredProcess(pid: pid, isSame: {
            guard !app.isTerminated, let current = NSRunningApplication(processIdentifier: pid) else { return false }
            return current.isEqual(app) && matches(current)
        }, isHidden: { app.isHidden }, activate: {
            NSApp.yieldActivation(to: app)
            return app.activate(options: [])
        })
    }
    private static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        func identifier(_ url: URL) -> NSObjectProtocol? {
            (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier
        }
        guard let left = identifier(lhs), let right = identifier(rhs) else { return false }
        return left.isEqual(right)
    }
}
