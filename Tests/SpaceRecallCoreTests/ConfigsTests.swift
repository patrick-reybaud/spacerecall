import XCTest
import CoreGraphics
import SpaceKit
@testable import SpaceRecallCore

private func ref(_ serial: String?, _ alias: String) -> DisplayRef {
    DisplayRef(uuid: "\(alias)-UUID", serial: serial, vendor: 0, model: 0, isBuiltin: serial == nil, alias: alias, bounds: .zero, visibleBounds: .zero)
}

private let macbook = ref(nil, "MacBook"), left = ref("X2500000001", "27R83U gauche"), right = ref("X2600000002", "27R83U droit")

private func layout(_ displays: [DisplayRef]) -> Layout {
    Layout(takenAt: Date(timeIntervalSince1970: 0), displays: displays, windows: [], unlocated: [])
}

private func profile(_ name: String, _ displays: [DisplayRef], used: TimeInterval) -> Profile {
    Profile(name: name, createdAt: Date(timeIntervalSince1970: 0), layout: layout(displays), lastUsed: Date(timeIntervalSince1970: used))
}

/// One relevé and its named profiles per set of connected displays.
final class ConfigsTests: XCTestCase {
    override func setUp() { L10n.override = .fr }
    override func tearDown() { L10n.override = nil }

    private let desk = layout([macbook, left, right])
    private var deskKeys: Set<String> { desk.displayKeys }
    private var aloneKeys: Set<String> { layout([macbook]).displayKeys }

    func testActiveProfileIsTheLastUsedOneForExactlyTheseDisplays() {
        let profiles = [profile("Bureau", [macbook, left, right], used: 10), profile("Réunion", [macbook, left, right], used: 30),
                        profile("Nomade", [macbook], used: 50)]
        XCTAssertEqual(Configs.activeProfile(in: profiles, for: deskKeys)?.name, "Réunion")
        XCTAssertEqual(Configs.activeProfile(in: profiles, for: aloneKeys)?.name, "Nomade")
        // A profile made for three displays is not offered with two: its windows would have nowhere to go.
        XCTAssertNil(Configs.activeProfile(in: profiles, for: layout([macbook, left]).displayKeys))
    }

    func testSameDisplaysAfterWakeRestoreThePreIncidentLayout() {
        XCTAssertEqual(Configs.decide(pre: desk, liveKeys: deskKeys, sinceLastEvent: 3, switchDelay: 20, displaysAsleep: false), .sameConfig)
    }

    func testMissingMonitorsAreAwaitedBeforeSwitching() {
        // Just after a wake the externals are not back yet: wait for the rest of the delay.
        XCTAssertEqual(Configs.decide(pre: desk, liveKeys: aloneKeys, sinceLastEvent: 3, switchDelay: 20, displaysAsleep: false),
                       .wait(missing: ["27R83U gauche", "27R83U droit"], seconds: 17))
        // No display event for the whole delay: they were unplugged.
        XCTAssertEqual(Configs.decide(pre: desk, liveKeys: aloneKeys, sinceLastEvent: 20.2, switchDelay: 20, displaysAsleep: false), .switchConfig)
    }

    func testNoSwitchWhileTheDisplaysSleep() {
        // Monitors that drop off the bus in deep sleep must not make the laptop layout take over overnight.
        XCTAssertEqual(Configs.decide(pre: desk, liveKeys: aloneKeys, sinceLastEvent: 3600, switchDelay: 20, displaysAsleep: true),
                       .wait(missing: ["27R83U gauche", "27R83U droit"], seconds: nil))
    }

    func testAddedDisplaySwitchesAtOnce() {
        // Plugging the monitors in: restoring the laptop-only layout would pull every window back onto the laptop.
        XCTAssertEqual(Configs.decide(pre: layout([macbook]), liveKeys: deskKeys, sinceLastEvent: 3, switchDelay: 20, displaysAsleep: false), .switchConfig)
        XCTAssertEqual(Configs.decide(pre: nil, liveKeys: deskKeys, sinceLastEvent: 3, switchDelay: 20, displaysAsleep: false), .switchConfig)
    }

    func testDefaultNamesFollowTheNumberOfDisplays() {
        XCTAssertEqual(Configs.defaultName(displayCount: 1, taken: []), "1 écran")
        XCTAssertEqual(Configs.defaultName(displayCount: 3, taken: ["1 écran"]), "3 écrans")
        XCTAssertEqual(Configs.defaultName(displayCount: 3, taken: ["3 écrans", "3 écrans (2)"]), "3 écrans (3)")
        L10n.override = .en
        XCTAssertEqual(Configs.defaultName(displayCount: 1, taken: []), "1 display")
        XCTAssertEqual(Configs.defaultName(displayCount: 2, taken: []), "2 displays")
    }

    func testConfigurationKeyIgnoresDisplayOrder() {
        XCTAssertEqual(Configs.key(layout([right, macbook, left]).displayKeys), Configs.key(deskKeys))
        XCTAssertNotEqual(Configs.key(aloneKeys), Configs.key(deskKeys))
    }

    func testProfilesWrittenBefore04StillLoad() throws {
        // 0.3 wrote a single profile without `lastUsed`.
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: enc.encode(profile("Disposition principale", [macbook, left, right], used: 0))) as? [String: Any])
        object["lastUsed"] = nil
        let old = try dec.decode([Profile].self, from: JSONSerialization.data(withJSONObject: [object]))
        XCTAssertNil(old[0].lastUsed)
        XCTAssertEqual(old[0].usedAt, old[0].createdAt)
        XCTAssertEqual(Configs.activeProfile(in: old, for: deskKeys)?.name, "Disposition principale")
    }
}
