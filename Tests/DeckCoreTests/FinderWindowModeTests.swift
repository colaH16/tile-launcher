import XCTest
@testable import DeckCore

/// AC-029, AC-032 (D-095): the Finder window choice of each registered item.
final class FinderWindowModeTests: XCTestCase {
    private func folder(_ path: String = "/tmp/folder", openMode: FolderOpenMode = .overlay,
                        window: FinderWindowMode = .reuse) -> PinnedItem {
        PinnedItem(kind: .folder, path: path, bundleID: nil, name: "자료", openMode: openMode, finderWindowMode: window)
    }
    private func decode(_ json: String) throws -> PinnedItem {
        try JSONDecoder().decode(PinnedItem.self, from: Data(json.utf8))
    }

    /// AC-029
    func testChoicesAndDefaultForNewItems() {
        XCTAssertEqual(FinderWindowMode.allCases, [.reuse, .newWindow])
        XCTAssertEqual(FinderWindowMode.allCases.map(\.title), ["기존 창으로 전환", "항상 새 창"])
        for kind in [PinnedItem.Kind.app, .folder, .trash] {
            XCTAssertEqual(PinnedItem(kind: kind, path: "/tmp/x", bundleID: nil, name: "x").finderWindowMode, .reuse)
        }
    }

    /// AC-029: data saved before 2.4.0 has no window choice.
    func testLegacyProfilesMigrateToReuseWithoutLosingOtherValues() throws {
        let json = """
        [{"id":"work","name":"업무","items":[
          {"kind":"folder","path":"/tmp/a","name":"A","openMode":"finder"},
          {"kind":"folder","path":"/tmp/b","name":"B"},
          {"kind":"trash","path":"/tmp/.Trash","name":"휴지통"},
          {"kind":"app","path":"/Applications/A.app","bundleID":"app.a","name":"앱"}]}]
        """
        let profiles = LauncherProfile.restore(profiles: Data(json.utf8), legacyPins: nil)
        XCTAssertEqual(profiles.map(\.id), ["work"])
        let items = try XCTUnwrap(profiles.first).items
        XCTAssertEqual(items.map(\.name), ["A", "B", "휴지통", "앱"])
        XCTAssertEqual(items.map(\.finderWindowMode), [.reuse, .reuse, .reuse, .reuse])
        XCTAssertEqual(items.prefix(3).map(\.openMode), [.finder, .overlay, .finder])
    }

    /// AC-029: a value from a newer version or damaged data keeps the item.
    func testUnknownOrMalformedValuesFallBackToReuse() throws {
        for value in ["\"futureMode\"", "null", "7", "{}"] {
            let item = try decode("""
            {"kind":"folder","path":"/tmp/a","name":"A","openMode":"finder","finderWindowMode":\(value)}
            """)
            XCTAssertEqual(item.finderWindowMode, .reuse, value)
            XCTAssertEqual(item.openMode, .finder, value)
        }
    }

    /// AC-029
    func testSameFolderKeepsAnIndependentChoiceInEachProfileAfterSaving() throws {
        var profiles = [LauncherProfile(id: "a", name: "A", items: [folder()]),
                        LauncherProfile(id: "b", name: "B", items: [folder()])]
        profiles[0].items[0].setFinderWindowMode(.newWindow)
        let restored = LauncherProfile.restore(profiles: try JSONEncoder().encode(profiles), legacyPins: nil)
        XCTAssertEqual(restored, profiles)
        XCTAssertEqual(restored.map { $0.items[0].finderWindowMode }, [.newWindow, .reuse])
    }

    /// AC-029
    func testChoiceSurvivesFolderOpenModeChanges() {
        var item = folder(window: .newWindow)
        item.setOpenMode(.finder)
        XCTAssertEqual(item.finderWindowMode, .newWindow)
        item.setOpenMode(.overlay)
        XCTAssertEqual(item.finderWindowMode, .newWindow)
        item.setFinderWindowMode(.reuse)
        XCTAssertEqual(item.openMode, .overlay)
        XCTAssertTrue(item.opensInOverlay)
    }

    /// AC-029, AC-032 (existing Trash choice)
    func testDockImportKeepsExistingChoicesAndAddsNewFoldersAsReuse() throws {
        let trash = PinnedItem(kind: .trash, path: "/tmp/.Trash", bundleID: nil, name: "휴지통", finderWindowMode: .newWindow)
        let profile = LauncherProfile(id: "work", name: "업무", items: [folder(openMode: .finder, window: .newWindow), trash])
        let imported = DockImportResult(items: [
            folder("/tmp/new"), folder("/tmp/folder/"),
            PinnedItem(kind: .trash, path: "/other/.Trash", bundleID: nil, name: "Bin")], skipped: 0)
        let change = DockImportChange(profile: profile, imported: imported)
        var target = profile
        target.items = try XCTUnwrap(change.applying(to: target))
        XCTAssertEqual(target.items.map(\.path), ["/tmp/new", "/tmp/folder", "/tmp/.Trash"])
        XCTAssertEqual(target.items.map(\.finderWindowMode), [.reuse, .newWindow, .newWindow])
        XCTAssertEqual(change.undoing(in: target), profile.items)
        // A later window choice is a user edit that undo must not overwrite.
        target.items[0].setFinderWindowMode(.newWindow)
        XCTAssertNil(change.undoing(in: target))
    }

    /// AC-029, AC-032: only the opening mode is fixed for the Trash.
    func testTrashStaysFinderOnlyButItsWindowChoiceIsIndependent() throws {
        var trash = PinnedItem(kind: .trash, path: "/tmp/.Trash", bundleID: nil, name: "휴지통", openMode: .overlay)
        trash.setFinderWindowMode(.newWindow)
        trash.setOpenMode(.overlay)
        XCTAssertEqual(trash.openMode, .finder)
        XCTAssertFalse(trash.opensInOverlay)
        XCTAssertEqual(trash.finderWindowMode, .newWindow)
        let restored = try JSONDecoder().decode(PinnedItem.self, from: JSONEncoder().encode(trash))
        XCTAssertEqual(restored, trash)
    }

    /// AC-029: apps have no Finder window choice.
    func testAppsIgnoreTheWindowChoice() throws {
        var app = PinnedItem(kind: .app, path: "/Applications/A.app", bundleID: "app.a", name: "A", finderWindowMode: .newWindow)
        app.setFinderWindowMode(.newWindow)
        XCTAssertEqual(app.finderWindowMode, .reuse)
        XCTAssertEqual(try decode("""
        {"kind":"app","path":"/Applications/A.app","bundleID":"app.a","name":"A","finderWindowMode":"newWindow"}
        """), app)
    }
}
