import XCTest
import CoreGraphics
import SpaceKit
@testable import SpaceRecallCore

// Reference machine: MacBook (built-in) + two identical TCL 27R83U, distinguished only by serial.
private let mbVisible = CGRect(x: 0, y: 39, width: 2056, height: 1290)
private let leftVisible = CGRect(x: -1655, y: -1440, width: 2560, height: 1410)
private let rightVisible = CGRect(x: 905, y: -1440, width: 2560, height: 1410)

private func display(_ id: UInt32, _ uuid: String, serial: String?, builtin: Bool, visible: CGRect) -> DisplayInfo {
    DisplayInfo(displayID: id, uuid: uuid, name: builtin ? "Built-in Retina Display" : "27R83U (\(id))", vendor: builtin ? 1552 : 20588,
                model: builtin ? 41040 : 9985, cgSerial: 0, alphanumericSerial: serial, ioLocation: nil, isBuiltin: builtin,
                isMain: builtin, bounds: visible, visibleBounds: visible, pixelWidth: 0, pixelHeight: 0, scale: 2)
}

private func desktops(_ uuid: String, _ ids: [(UInt64, String)], current: UInt64) -> DisplaySpaces {
    DisplaySpaces(displayUUID: uuid, rawIdentifier: uuid,
                  spaces: ids.enumerated().map { i, s in SpaceInfo(id: s.0, uuid: s.1, type: 0, ordinaryRank: i + 1, isCurrent: s.0 == current) },
                  currentSpaceID: current)
}

/// Live state "before": Alpha + Beta on the right TCL (desktops 2 and 3), Gamma on the left TCL (desktop 1).
private func referenceLive(windows: [LiveWindow]? = nil, leftUUID: String = "L-UUID", rightUUID: String = "R-UUID") -> LiveState {
    let displays = [display(1, "MB-UUID", serial: nil, builtin: true, visible: mbVisible),
                    display(4, leftUUID, serial: "X2500000001", builtin: false, visible: leftVisible),
                    display(5, rightUUID, serial: "X2600000002", builtin: false, visible: rightVisible)]
    let spaces = [desktops("MB-UUID", [(5, "mb1"), (12, "mb2")], current: 12),
                  desktops(leftUUID, [(1243, "l1"), (44, "l2")], current: 44),
                  desktops(rightUUID, [(642, "r1"), (875, "r2"), (884, "r3")], current: 642)]
    let full = CGSize(width: 2560, height: 1410)
    let ws = windows ?? [
        LiveWindow(windowID: 38041, pid: 731, bundleID: "com.microsoft.VSCode", title: "a.c — Workspace_Alpha", spaceIDs: [875], frame: CGRect(origin: rightVisible.origin, size: full)),
        LiveWindow(windowID: 18527, pid: 731, bundleID: "com.microsoft.VSCode", title: "b.c — Workspace_Beta", spaceIDs: [884], frame: CGRect(origin: rightVisible.origin, size: full)),
        LiveWindow(windowID: 18491, pid: 731, bundleID: "com.microsoft.VSCode", title: "c.c — Workspace_Gamma", spaceIDs: [1243], frame: CGRect(origin: leftVisible.origin, size: full)),
    ]
    return LiveState(displays: displays, spaces: spaces, windows: ws)
}

/// The same windows after the incident: all dumped on the MacBook's visible desktop.
private func scattered(_ live: LiveState, titles: [UInt32: String]? = nil, ids: [UInt32: UInt32] = [:]) -> LiveState {
    var l = live
    l.windows = live.windows.enumerated().map { i, w in
        var w = w
        w.windowID = ids[w.windowID] ?? w.windowID
        if let t = titles?[w.windowID] { w.title = t }
        w.spaceIDs = [12]
        w.frame = CGRect(x: CGFloat(i) * 40, y: 39 + CGFloat(i) * 40, width: 1936, height: 1170)
        return w
    }
    return l
}

final class PlannerTests: XCTestCase {
    // The assertions below quote the French wording; the English one is checked in LocalizationTests.
    override func setUp() { L10n.override = .fr }
    override func tearDown() { L10n.override = nil }

    func testRecallsExactDesktopsIncludingHiddenOnes() {
        let before = Capture.layout(from: referenceLive())
        let plan = Planner.plan(before, live: scattered(referenceLive()), mode: .incident)
        XCTAssertEqual(plan.moves.count, 3)
        let targets = Dictionary(uniqueKeysWithValues: plan.moves.map { ($0.target.windowID, $0.target) })
        XCTAssertEqual(targets[38041]?.spaceID, 875)
        XCTAssertEqual(targets[18527]?.spaceID, 884)
        XCTAssertEqual(targets[18491]?.spaceID, 1243)
        XCTAssertEqual(targets[38041]?.frame, CGRect(origin: rightVisible.origin, size: CGSize(width: 2560, height: 1410)))
        XCTAssertEqual(targets[18491]?.displayUUID, "L-UUID")
        XCTAssertNotNil(plan.moves.first?.undo, "each move keeps the pre-restore position for undo")
    }

    func testNothingToDoWhenMacOSRestoredEverything() {
        let before = Capture.layout(from: referenceLive())
        let plan = Planner.plan(before, live: referenceLive(), mode: .incident)
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.alreadyInPlace, 3)
    }

    func testIdenticalTCLsStayDistinctWhenUUIDsChange() {
        // Window-server UUIDs swapped after reconnection; serials still identify left and right.
        let before = Capture.layout(from: referenceLive())
        var after = scattered(referenceLive(leftUUID: "R-UUID-new", rightUUID: "L-UUID-new"))
        after.spaces = after.spaces.map { ds in
            var ds = ds
            if ds.displayUUID == "R-UUID-new" { ds.spaces = ds.spaces.map { var s = $0; s.id += 10_000; return s } }  // left: new IDs, same UUIDs
            return ds
        }
        let plan = Planner.plan(before, live: after, mode: .incident)
        let t = Dictionary(uniqueKeysWithValues: plan.moves.map { ($0.target.windowID, $0.target) })
        XCTAssertEqual(t[18491]?.displayUUID, "R-UUID-new", "Gamma follows the left TCL's serial, not its old UUID")
        XCTAssertEqual(t[18491]?.spaceID, 1243 + 10_000, "desktop found by its Space UUID despite a new ID")
        XCTAssertEqual(t[38041]?.displayUUID, "L-UUID-new")
    }

    func testRankFallbackOnlyWhenDesktopCountUnchanged() {
        let before = Capture.layout(from: referenceLive())
        var after = scattered(referenceLive())
        // Right TCL: every desktop recreated (new IDs and UUIDs), same count → rank is usable.
        after.spaces[2] = desktops("R-UUID", [(9001, "x1"), (9002, "x2"), (9003, "x3")], current: 9001)
        var plan = Planner.plan(before, live: after, mode: .incident)
        XCTAssertEqual(plan.moves.first { $0.target.windowID == 18527 }?.target.spaceID, 9003)
        XCTAssertEqual(plan.moves.first { $0.target.windowID == 18527 }?.note, "bureau retrouvé par son rang")
        // One desktop fewer → ambiguous, reported, window left where it is.
        after.spaces[2] = desktops("R-UUID", [(9001, "x1"), (9002, "x2")], current: 9001)
        plan = Planner.plan(before, live: after, mode: .incident)
        XCTAssertNil(plan.moves.first { $0.target.windowID == 18527 })
        XCTAssertTrue(plan.issues.contains { $0.reason.contains("introuvable") })
    }

    /// 27/11 13:32: during the wake reconnection macOS moved the left TCL's desktop (with its window) to the MacBook.
    func testDesktopMovedToAnotherDisplayIsNamedNotGuessed() {
        let before = Capture.layout(from: referenceLive())
        var after = referenceLive()
        after.spaces[0] = desktops("MB-UUID", [(5, "mb1"), (12, "mb2"), (1243, "l1")], current: 12)
        after.spaces[1] = desktops("L-UUID", [(44, "l2")], current: 44)
        let plan = Planner.plan(before, live: after, mode: .incident)
        XCTAssertNil(plan.moves.first { $0.window.windowID == 18491 }, "no other desktop of the left TCL is guessed")
        let issue = plan.issues.first { $0.windowID == 18491 }
        XCTAssertEqual(issue?.label, "Code — Workspace_Gamma".replacingOccurrences(of: "Code", with: AppNames.name(bundleID: "com.microsoft.VSCode")))
        XCTAssertEqual(issue?.reason, "macOS a déplacé son bureau vers MacBook · bureau 3")
        XCTAssertEqual(issue?.expectedDisplayKey, "sn:X2500000001")
        XCTAssertNotNil(issue?.help)
    }

    func testAfterRelaunchProjectMarkerFindsWindowDespiteChangedFile() {
        let before = Capture.layout(from: referenceLive())
        // VS Code relaunched: new window IDs, active file changed, workspace marker unchanged.
        let after = scattered(referenceLive(), titles: [138041: "other.h — Workspace_Alpha", 118527: "x — Workspace_Beta", 118491: "y — Workspace_Gamma"],
                              ids: [38041: 138041, 18527: 118527, 18491: 118491])
        let plan = Planner.plan(before, live: after, mode: .incident)
        let t = Dictionary(uniqueKeysWithValues: plan.moves.map { ($0.target.windowID, $0.target.spaceID) })
        XCTAssertEqual(t[138041], 875)
        XCTAssertEqual(t[118527], 884)
        XCTAssertEqual(t[118491], 1243)
        XCTAssertTrue(plan.moves.allSatisfy { $0.note == "retrouvée par projet" })
    }

    func testTwoIdenticalTitlesWithoutSessionIdentityAreNeverSwapped() {
        let same = "Sans titre"
        let full = CGSize(width: 2560, height: 1410)
        let ws = [LiveWindow(windowID: 1, pid: 9, bundleID: "com.apple.TextEdit", title: same, spaceIDs: [875], frame: CGRect(origin: rightVisible.origin, size: full)),
                  LiveWindow(windowID: 2, pid: 9, bundleID: "com.apple.TextEdit", title: same, spaceIDs: [1243], frame: CGRect(origin: leftVisible.origin, size: full))]
        let before = Capture.layout(from: referenceLive(windows: ws))
        // Same session: IDs still valid → restored by identity.
        XCTAssertEqual(Planner.plan(before, live: scattered(referenceLive(windows: ws)), mode: .incident).moves.count, 2)
        // After relaunch: new IDs, identical titles → ambiguous, no automatic move.
        let relaunched = scattered(referenceLive(windows: ws), ids: [1: 101, 2: 102])
        let plan = Planner.plan(before, live: relaunched, mode: .incident)
        XCTAssertTrue(plan.moves.isEmpty)
        XCTAssertEqual(plan.issues.count, 2)
        XCTAssertTrue(plan.issues.allSatisfy { $0.reason.contains("équivalentes") })
    }

    func testIncidentModeIgnoresGeometryButFullModeCorrectsIt() {
        let before = Capture.layout(from: referenceLive())
        var live = referenceLive()
        live.windows[0].frame = live.windows[0].frame.insetBy(dx: 100, dy: 100)  // right desktop, other size
        XCTAssertTrue(Planner.plan(before, live: live, mode: .incident).isEmpty)
        XCTAssertEqual(Planner.plan(before, live: live, mode: .full).moves.map(\.target.windowID), [38041])
    }

    func testMissingDisplayIsReportedAndItsWindowsWait() {
        let before = Capture.layout(from: referenceLive())
        var live = scattered(referenceLive())
        live.displays.removeAll { $0.alphanumericSerial == "X2600000002" }
        live.spaces.removeAll { $0.displayUUID == "R-UUID" }
        let plan = Planner.plan(before, live: live, mode: .incident)
        XCTAssertEqual(plan.missingDisplays, ["27R83U droit"])
        XCTAssertEqual(plan.moves.map(\.target.windowID), [18491], "only the window whose display is present can move")
        XCTAssertEqual(plan.issues.count, 2)
    }

    func testGeometryAdaptsToChangedResolutionAndKeepsTitleBarReachable() {
        let r = WindowRecord(windowID: 1, pid: 1, bundleID: "b", title: nil, projectMarker: nil,
                             space: SpaceRef(id: 1, uuid: "u", rank: 1, ordinaryCount: 1, displayKey: "k"),
                             frame: .zero, frameInVisible: CGRect(x: 1280, y: 700, width: 1280, height: 710))
        let recorded = DisplayRef(uuid: "u", serial: "s", vendor: 0, model: 0, isBuiltin: false, alias: "a", bounds: rightVisible, visibleBounds: rightVisible)
        let smaller = display(5, "u", serial: "s", builtin: false, visible: CGRect(x: 905, y: -1080, width: 1920, height: 1050))
        let f = Planner.targetFrame(r, recorded: recorded, on: smaller)
        XCTAssertEqual(f, CGRect(x: 905 + 960, y: -1080 + 521, width: 960, height: 529))
        XCTAssertTrue(smaller.visibleBounds.contains(f))
    }

    func testDefaultAliasesSplitIdenticalModelsByPosition() {
        let a = Capture.aliases(for: referenceLive().displays)
        XCTAssertEqual(a["sn:X2500000001"], "27R83U gauche")
        XCTAssertEqual(a["sn:X2600000002"], "27R83U droit")
        XCTAssertEqual(a["uuid:MB-UUID"], "MacBook")
    }

    func testProjectMarker() {
        XCTAssertEqual(Titles.projectMarker("Restauration fenêtres et… — Workspace_SpaceRecall"), "Workspace_SpaceRecall")
        XCTAssertNil(Titles.projectMarker("Sans titre"))
    }
}

final class LocalizationTests: XCTestCase {
    override func tearDown() { L10n.override = nil }

    /// French when the preferred languages lead to French, English for anything else.
    func testLanguageFollowsSystemPreferences() {
        XCTAssertEqual(L10n.resolve(["fr-FR", "en-FR"]), .fr)
        XCTAssertEqual(L10n.resolve(["fr-CA"]), .fr)
        XCTAssertEqual(L10n.resolve(["en-US", "fr-FR"]), .en)
        XCTAssertEqual(L10n.resolve(["de-DE"]), .en)
        XCTAssertEqual(L10n.resolve(["ja-JP", "es-ES"]), .en)
        XCTAssertEqual(L10n.resolve([]), .en)
    }

    func testEnglishWording() {
        L10n.override = .en
        let a = Capture.aliases(for: referenceLive().displays)
        XCTAssertEqual(a["sn:X2500000001"], "27R83U left")
        XCTAssertEqual(a["sn:X2600000002"], "27R83U right")

        let before = Capture.layout(from: referenceLive())
        var after = referenceLive()
        after.spaces[0] = desktops("MB-UUID", [(5, "mb1"), (12, "mb2"), (1243, "l1")], current: 12)
        after.spaces[1] = desktops("L-UUID", [(44, "l2")], current: 44)
        let plan = Planner.plan(before, live: after, mode: .incident)
        let issue = plan.issues.first { $0.windowID == 18491 }
        XCTAssertEqual(issue?.reason, "macOS moved its desktop to MacBook · desktop 3")
        XCTAssertEqual(issue?.help?.contains("Mission Control"), true)
        XCTAssertFalse(plan.summary.contains("fenêtre"))
    }

    func testFrenchAndEnglishPlurals() {
        var plan = Plan(mode: .full)
        L10n.override = .en
        XCTAssertEqual(plan.summary, "Nothing to move")
        plan.alreadyInPlace = 2
        XCTAssertEqual(plan.summary, "Nothing to move · 2 already in place")
        L10n.override = .fr
        XCTAssertEqual(plan.summary, "Aucun déplacement nécessaire · 2 déjà en place")
    }
}
