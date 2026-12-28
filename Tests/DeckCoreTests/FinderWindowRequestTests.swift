import XCTest
import Carbon
@testable import DeckCore

final class FinderWindowRequestTests: XCTestCase {
    /// AC-030, AC-031
    func testCreateEventMakesAFinderWindowForTheFolderURL() throws {
        let folder = URL(fileURLWithPath: "/tmp/한글 \"폴더\" & $(x)", isDirectory: true)
        let event = try FinderWindowRequest.makeCreateEvent(folder: folder)
        XCTAssertEqual(event.eventClass, AEEventClass(kAECoreSuite))
        XCTAssertEqual(event.eventID, AEEventID(kAECreateElement))
        let address = try XCTUnwrap(event.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr)))
        XCTAssertEqual(String(data: address.data, encoding: .utf8), "com.apple.finder")
        XCTAssertEqual(event.paramDescriptor(forKeyword: AEKeyword(keyAEObjectClass))?.typeCodeValue, 0x62726F77)
        let target = try XCTUnwrap(event.paramDescriptor(forKeyword: 0x746F2020))
        XCTAssertEqual(target.descriptorType, DescType(typeFileURL))
        XCTAssertEqual(target.fileURLValue?.path, folder.path)
    }

    /// AC-032
    func testNilFolderTargetsTheUnifiedTrashObject() throws {
        let event = try FinderWindowRequest.makeCreateEvent(folder: nil)
        let target = try XCTUnwrap(event.paramDescriptor(forKeyword: 0x746F2020))
        XCTAssertEqual(target.descriptorType, DescType(typeObjectSpecifier))
        XCTAssertEqual(target.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue, 0x74727368)
    }

    /// AC-030 AC-033
    func testNonFileURLIsRejected() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        XCTAssertThrowsError(try FinderWindowRequest.makeCreateEvent(folder: url))
    }

    /// AC-030
    func testActivateEventTargetsOnlyTheReturnedWindow() throws {
        let reply = makeReply()
        reply.setParam(try makeWindow(form: OSType(formUniqueID)), forKeyword: AEKeyword(keyDirectObject))
        let window = try FinderWindowRequest.createdWindow(from: reply)
        let event = FinderWindowRequest.makeActivateEvent(window: window)
        XCTAssertEqual(event.eventClass, AEEventClass(kAEMiscStandards))
        XCTAssertEqual(event.eventID, AEEventID(kAEActivate))
        let object = try XCTUnwrap(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        XCTAssertEqual(object.forKeyword(AEKeyword(keyAEKeyData))?.int32Value, 42)
    }

    /// AC-030 AC-033
    func testReplyWithoutAStableWindowIDIsRejected() throws {
        XCTAssertThrowsError(try FinderWindowRequest.createdWindow(from: makeReply()))
        let indexed = makeReply()
        indexed.setParam(try makeWindow(form: OSType(formAbsolutePosition)), forKeyword: AEKeyword(keyDirectObject))
        XCTAssertThrowsError(try FinderWindowRequest.createdWindow(from: indexed))
        let incomplete = makeReply()
        incomplete.setParam(try makeWindow(form: OSType(formUniqueID), id: .null()), forKeyword: AEKeyword(keyDirectObject))
        XCTAssertThrowsError(try FinderWindowRequest.createdWindow(from: incomplete))
        let other = makeReply()
        other.setParam(try makeWindow(form: OSType(formUniqueID), desired: OSType(cDocument)), forKeyword: AEKeyword(keyDirectObject))
        XCTAssertThrowsError(try FinderWindowRequest.createdWindow(from: other))
    }

    /// AC-033
    func testErrorInsideReplyIsThrown() throws {
        XCTAssertNoThrow(try FinderWindowRequest.checkReply(makeReply()))
        let reply = makeReply()
        reply.setParam(NSAppleEventDescriptor(int32: -1728), forKeyword: AEKeyword(keyErrorNumber))
        reply.setParam(NSAppleEventDescriptor(string: "no such object"), forKeyword: AEKeyword(keyErrorString))
        XCTAssertThrowsError(try FinderWindowRequest.createdWindow(from: reply)) { error in
            XCTAssertEqual((error as NSError).code, -1728)
            let message = FinderWindowRequest.failureMessage(error, step: .create)
            XCTAssertTrue(message.contains("no such object"))
            XCTAssertTrue(message.contains("-1728"))
        }
    }

    /// AC-033
    func testFailureMessagesGuideTheUser() {
        func message(_ code: Int, _ step: FinderWindowRequest.Step) -> String {
            FinderWindowRequest.failureMessage(NSError(domain: NSOSStatusErrorDomain, code: code), step: step)
        }
        XCTAssertTrue(message(-1743, .create).contains("자동화"))
        XCTAssertTrue(message(-1712, .create).contains("뒤늦게"))
        XCTAssertTrue(message(-1712, .activate).contains("새 창은 만들었지만"))
        XCTAssertTrue(message(-10000, .activate).contains("새 창은 만들었지만"))
    }

    private func makeReply() -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEAnswer),
                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                               transactionID: AETransactionID(kAnyTransactionID))
    }

    private func makeWindow(form: OSType, desired: OSType = 0x62726F77,
                            id: NSAppleEventDescriptor = .init(int32: 42)) throws -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: desired), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyAEContainer))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(id, forKeyword: AEKeyword(keyAEKeyData))
        return try XCTUnwrap(record.coerce(toDescriptorType: DescType(typeObjectSpecifier)))
    }
}
