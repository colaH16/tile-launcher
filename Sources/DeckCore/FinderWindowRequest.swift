import Foundation
import Carbon

/// Builds the two events for "always open a new window" and reads Finder's replies.
/// Create first so we can request activation of the new window specifically.
public enum FinderWindowRequest {
    public enum Step { case create, activate }

    public static let finderBundleID = "com.apple.finder"
    static let finderWindowClass: OSType = 0x62726F77   // 'brow' in Finder.sdef
    static let targetParameter: AEKeyword = 0x746F2020  // 'to  ' in Finder.sdef
    private static let invalidRequest = 1
    private static let missingWindow = 2
    private static let errorDomain = "TileLauncher.FinderWindow"

    /// `make new Finder window to <folder or trash>`. A nil folder is the unified Trash.
    public static func makeCreateEvent(folder: URL?) throws -> NSAppleEventDescriptor {
        let target: NSAppleEventDescriptor
        if let folder {
            guard folder.isFileURL else { throw NSError(domain: errorDomain, code: invalidRequest) }
            target = NSAppleEventDescriptor(fileURL: folder)
        } else {
            target = try FinderTrashRequest.makeTrashObject()
        }
        let event = makeEvent(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAECreateElement))
        event.setParam(NSAppleEventDescriptor(typeCode: finderWindowClass), forKeyword: AEKeyword(keyAEObjectClass))
        event.setParam(target, forKeyword: targetParameter)
        return event
    }

    /// `activate <window>`, using exactly the object Finder returned.
    public static func makeActivateEvent(window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let event = makeEvent(eventClass: AEEventClass(kAEMiscStandards), eventID: AEEventID(kAEActivate))
        event.setParam(window, forKeyword: AEKeyword(keyDirectObject))
        return event
    }

    /// Finder can deliver a reply successfully and still report a failure inside it.
    public static func checkReply(_ reply: NSAppleEventDescriptor) throws {
        guard let number = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value,
              number != 0 else { return }
        var info: [String: Any] = [:]
        if let text = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString))?.stringValue {
            info[NSLocalizedDescriptionKey] = text
        }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(number), userInfo: info)
    }

    /// Accepts only a window identified by unique ID. An index or name could
    /// resolve to a different window by the time it is activated.
    public static func createdWindow(from reply: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        try checkReply(reply)
        guard let window = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              window.descriptorType == DescType(typeObjectSpecifier),
              let desired = window.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue,
              desired == finderWindowClass || desired == OSType(cWindow),
              window.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == OSType(formUniqueID),
              let id = window.forKeyword(AEKeyword(keyAEKeyData)), !id.data.isEmpty else {
            throw NSError(domain: errorDomain, code: missingWindow)
        }
        return window
    }

    public static func failureMessage(_ error: Error, step: Step) -> String {
        let error = error as NSError
        if error.domain == errorDomain {
            return error.code == missingWindow
                ? "Finder가 새 창 정보를 돌려주지 않아 앞으로 가져오지 못했습니다. Finder에 새 창이 열렸는지 확인해 주세요."
                : "Finder 새 창 요청을 만들지 못했습니다. 폴더 위치를 확인해 주세요."
        }
        let isAppleEventError = error.domain == NSOSStatusErrorDomain
        if isAppleEventError, [Int(errAEEventNotPermitted), -1744].contains(error.code) {
            return "Finder를 제어할 권한이 없어 새 창을 \(step == .create ? "열지" : "앞으로 가져오지") 못했습니다. 시스템 설정 > 개인정보 보호 및 보안 > 자동화에서 Tile Launcher의 Finder 항목을 켠 뒤 다시 시도해 주세요."
        }
        if isAppleEventError, error.code == Int(errAETimeout) {
            return step == .create
                ? "Finder가 제때 응답하지 않았습니다. 새 창이 뒤늦게 열릴 수 있으니 Finder를 확인한 뒤 다시 시도해 주세요."
                : "새 창은 만들었지만 Finder가 제때 응답하지 않아 앞으로 가져왔는지 확인하지 못했습니다. Finder를 확인해 주세요."
        }
        if isAppleEventError, error.code == Int(procNotFound) {
            return "Finder가 실행 중이 아닙니다. Finder를 실행한 뒤 다시 시도해 주세요."
        }
        let detail = "\(error.localizedDescription) (오류 \(error.code))"
        return step == .create
            ? "Finder에서 새 창을 열지 못했습니다. \(detail)"
            : "새 창은 만들었지만 앞으로 가져오지 못했습니다. Finder에서 확인해 주세요. \(detail)"
    }

    private static func makeEvent(eventClass: AEEventClass, eventID: AEEventID) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: eventClass, eventID: eventID,
                               targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: finderBundleID),
                               returnID: AEReturnID(kAutoGenerateReturnID),
                               transactionID: AETransactionID(kAnyTransactionID))
    }
}
