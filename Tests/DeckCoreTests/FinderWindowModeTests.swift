import XCTest
@testable import DeckCore

/// AC-029, AC-032 (D-095), AC-034, AC-035, AC-036: the Finder window choice of
/// each registered item and the Mac-wide default it follows when unset.
final class FinderWindowModeTests: XCTestCase {
    private func folder(_ path: String = "/tmp/folder", openMode: FolderOpenMode = .overlay,
                        window: FinderWindowMode? = nil) -> PinnedItem {
        PinnedItem(kind: .folder, path: path, bundleID: nil, name: "자료", openMode: openMode, finderWindowMode: window)
    }
    private func decode(_ json: String) throws -> PinnedItem {
        try JSONDecoder().decode(PinnedItem.self, from: Data(json.utf8))
    }
    private func decodeFolder(_ fields: String) throws -> PinnedItem {
        try decode("""
        {"kind":"folder","path":"/tmp/a","name":"A","openMode":"finder",\(fields)}
        """)
    }
    private func encodedKeys(_ item: PinnedItem) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
    }

    /// AC-034 AC-035
    func testChoicesAndNewItemsInheritTheDefault() {
        XCTAssertEqual(FinderWindowMode.allCases, [.reuse, .newWindow])
        XCTAssertEqual(FinderWindowMode.allCases.map(\.title), ["기존 창으로 전환", "항상 새 창"])
        for kind in [PinnedItem.Kind.app, .folder, .trash] {
            XCTAssertNil(PinnedItem(kind: kind, path: "/tmp/x", bundleID: nil, name: "x").finderWindowMode)
        }
    }

    /// AC-034 AC-036
    func testOnlyItemsWithoutAnExplicitChoiceFollowTheDefault() {
        for kind in [PinnedItem.Kind.folder, .trash] {
            var item = PinnedItem(kind: kind, path: "/tmp/x", bundleID: nil, name: "x")
            for defaultMode in FinderWindowMode.allCases {
                item.setFinderWindowMode(nil)
                XCTAssertEqual(item.resolvedFinderWindowMode(defaultMode: defaultMode), defaultMode)
                for choice in FinderWindowMode.allCases {
                    item.setFinderWindowMode(choice)
                    XCTAssertEqual(item.resolvedFinderWindowMode(defaultMode: defaultMode), choice)
                }
            }
        }
    }

    /// AC-035: data saved before build 89 has no window choice.
    func testLegacyProfilesMigrateToInheritWithoutLosingOtherValues() throws {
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
        XCTAssertEqual(items.map(\.finderWindowMode), [nil, nil, nil, nil])
        XCTAssertEqual(items.prefix(3).map(\.openMode), [.finder, .overlay, .finder])
    }

    /// AC-035: build 89 wrote `reuse` for untouched items too.
    func testBuild89KeepsOnlyNewWindowAsAnExplicitChoice() throws {
        let kept = try decodeFolder(#""finderWindowMode":"newWindow""#)
        XCTAssertEqual(kept.finderWindowMode, .newWindow)
        XCTAssertEqual(kept.openMode, .finder)
        let inherited = try decodeFolder(#""finderWindowMode":"reuse""#)
        XCTAssertNil(inherited.finderWindowMode)
        XCTAssertEqual(inherited.openMode, .finder)
        // The migrated meaning must not change after the next save.
        for item in [kept, inherited] {
            XCTAssertEqual(try JSONDecoder().decode(PinnedItem.self, from: JSONEncoder().encode(item)), item)
        }
    }

    /// AC-035: a value from a newer version or damaged data keeps the item.
    func testUnknownOrMalformedValuesInherit() throws {
        for value in ["\"futureMode\"", "null", "7", "{}"] {
            for key in ["finderWindowMode", "finderWindowOverride"] {
                let item = try decodeFolder("\"\(key)\":\(value)")
                XCTAssertNil(item.finderWindowMode, "\(key) \(value)")
                XCTAssertEqual(item.openMode, .finder, "\(key) \(value)")
            }
        }
    }

    /// AC-035
    func testPresentNewKeyNeverFallsBackToTheOldKey() throws {
        for value in ["null", "\"futureMode\"", "7", "{}"] {
            let item = try decodeFolder("\"finderWindowOverride\":\(value),\"finderWindowMode\":\"newWindow\"")
            XCTAssertNil(item.finderWindowMode, value)
        }
        let item = try decodeFolder(#""finderWindowOverride":"reuse","finderWindowMode":"newWindow""#)
        XCTAssertEqual(item.finderWindowMode, .reuse)
    }

    /// AC-034 AC-035
    func testAllThreeChoicesSurviveSavingUnderTheNewKey() throws {
        for choice in [nil, .reuse, .newWindow] as [FinderWindowMode?] {
            let item = folder(window: choice)
            let keys = try encodedKeys(item)
            XCTAssertEqual(keys["finderWindowOverride"] as? String, choice?.rawValue)
            XCTAssertNil(keys["finderWindowMode"])
            let restored = try JSONDecoder().decode(PinnedItem.self, from: JSONEncoder().encode(item))
            XCTAssertEqual(restored, item)
            XCTAssertEqual(restored.finderWindowMode, choice)
        }
    }

    /// AC-034 AC-035
    func testSameFolderKeepsAnIndependentChoiceInEachProfileAfterSaving() throws {
        var profiles = ["a", "b", "c"].map { LauncherProfile(id: $0, name: $0, items: [folder()]) }
        profiles[0].items[0].setFinderWindowMode(.newWindow)
        profiles[1].items[0].setFinderWindowMode(.reuse)
        let restored = LauncherProfile.restore(profiles: try JSONEncoder().encode(profiles), legacyPins: nil)
        XCTAssertEqual(restored, profiles)
        XCTAssertEqual(restored.map { $0.items[0].finderWindowMode }, [.newWindow, .reuse, nil])
    }

    /// AC-034 AC-035
    func testChoiceSurvivesFolderOpenModeChanges() {
        var item = folder(window: .newWindow)
        item.setOpenMode(.finder)
        XCTAssertEqual(item.finderWindowMode, .newWindow)
        item.setOpenMode(.overlay)
        XCTAssertEqual(item.finderWindowMode, .newWindow)
        item.setFinderWindowMode(nil)
        XCTAssertNil(item.finderWindowMode)
        XCTAssertEqual(item.openMode, .overlay)
        XCTAssertTrue(item.opensInOverlay)
    }

    /// AC-035, AC-032 (existing Trash choice)
    func testDockImportKeepsExistingChoicesAndNewFoldersInherit() throws {
        let trash = PinnedItem(kind: .trash, path: "/tmp/.Trash", bundleID: nil, name: "휴지통", finderWindowMode: .reuse)
        let profile = LauncherProfile(id: "work", name: "업무", items: [folder(openMode: .finder, window: .newWindow), trash])
        let imported = DockImportResult(items: [
            folder("/tmp/new"), folder("/tmp/folder/"),
            PinnedItem(kind: .trash, path: "/other/.Trash", bundleID: nil, name: "Bin")], skipped: 0)
        let change = DockImportChange(profile: profile, imported: imported)
        var target = profile
        target.items = try XCTUnwrap(change.applying(to: target))
        XCTAssertEqual(target.items.map(\.path), ["/tmp/new", "/tmp/folder", "/tmp/.Trash"])
        XCTAssertEqual(target.items.map(\.finderWindowMode), [nil, .newWindow, .reuse])
        XCTAssertEqual(change.undoing(in: target), profile.items)
        // Even choosing the current default explicitly is a user edit that
        // undo must not overwrite.
        target.items[0].setFinderWindowMode(.reuse)
        XCTAssertNil(change.undoing(in: target))
    }

    /// AC-035
    func testTrashNewlyAddedFromTheDockInherits() throws {
        let profile = LauncherProfile(id: "work", name: "업무", items: [])
        let trash = PinnedItem(kind: .trash, path: "/tmp/.Trash", bundleID: nil, name: "휴지통")
        let change = DockImportChange(profile: profile, imported: DockImportResult(items: [trash], skipped: 0))
        let items = try XCTUnwrap(change.applying(to: profile))
        XCTAssertEqual(items.map(\.kind), [.trash])
        XCTAssertEqual(items.map(\.finderWindowMode), [nil])
    }

    /// AC-034, AC-032: only the opening mode is fixed for the Trash.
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

    /// AC-034: apps have no Finder window choice.
    func testAppsIgnoreTheWindowChoice() throws {
        var app = PinnedItem(kind: .app, path: "/Applications/A.app", bundleID: "app.a", name: "A", finderWindowMode: .newWindow)
        XCTAssertNil(app.finderWindowMode)
        app.setFinderWindowMode(.newWindow)
        XCTAssertNil(app.finderWindowMode)
        for key in ["finderWindowMode", "finderWindowOverride"] {
            XCTAssertEqual(try decode("""
            {"kind":"app","path":"/Applications/A.app","bundleID":"app.a","name":"A","\(key)":"newWindow"}
            """), app)
        }
    }

    private var registered: RegisteredSettingsDraft {
        .init(profiles: [.init(id: "default", name: "기본", items: [folder()]), .init(id: "work", name: "작업", items: [])],
              defaultProfileID: "default", manualProfileID: "default", followsFocus: true)
    }

    /// AC-036
    func testDraftDefaultStartsAsReuseAndCountsAsAChange() {
        XCTAssertEqual(registered.finderWindowDefault, .reuse)
        XCTAssertEqual(RegisteredSettingsDraft(profiles: [], selectedID: "default", followsFocus: true).finderWindowDefault, .reuse)
        var edit = registered
        edit.finderWindowDefault = .newWindow
        XCTAssertNotEqual(edit, registered)
    }

    /// AC-036
    func testEditedDefaultMergesWithOtherLatestChanges() throws {
        let base = registered
        var edit = base; edit.finderWindowDefault = .newWindow
        var live = base
        live.followsFocus = false
        live.manualProfileID = "work"
        live.profiles[0].items[0].setFinderWindowMode(.reuse)
        let merged = try edit.rebased(from: base, onto: live)
        XCTAssertEqual(merged.finderWindowDefault, .newWindow)
        XCTAssertFalse(merged.followsFocus)
        XCTAssertEqual(merged.manualProfileID, "work")
        XCTAssertEqual(merged.profiles, live.profiles)
    }

    /// AC-036
    func testUneditedDefaultKeepsTheLatestValue() throws {
        let base = registered
        var edit = base; edit.profiles[0].items[0].setFinderWindowMode(.reuse)
        var live = base; live.finderWindowDefault = .newWindow
        let merged = try edit.rebased(from: base, onto: live)
        XCTAssertEqual(merged.finderWindowDefault, .newWindow)
        XCTAssertEqual(merged.profiles[0].items[0].finderWindowMode, .reuse)
    }
}
