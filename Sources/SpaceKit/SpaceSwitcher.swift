import AppKit
import CoreGraphics

/// Makes a given Space visible on its display, without SIP changes.
/// `.keys` synthesizes the Mission Control "move one space left/right" shortcuts (Ctrl+←/→)
/// after warping the cursor onto the target display, then reads back the current Space.
public enum SpaceSwitcher {
    public enum Method: String { case keys, sls }

    public struct SwitchResult: CustomStringConvertible {
        public var ok: Bool
        public var steps: Int
        public var elapsed: TimeInterval
        public var detail: String
        /// Set when real user input stopped the switch: the whole plan must stop, not just this desktop.
        public var interruption: String? = nil
        public var description: String { "\(ok ? "OK" : "FAILED") steps=\(steps) \(Int(elapsed * 1000))ms \(detail)" }
    }

    static let kVK_LeftArrow: CGKeyCode = 123
    static let kVK_RightArrow: CGKeyCode = 124

    public static func currentSpace(displayUUID: String) -> UInt64? {
        guard let cid = SkyLight.shared.connection, let f = SkyLight.shared.managedDisplayGetCurrentSpace else { return nil }
        let v = f(cid, displayUUID as CFString)
        return v == 0 ? nil : v
    }

    public static func switchTo(space sid: UInt64, method: Method = .keys, stepTimeout: TimeInterval = 2.0) throws -> SwitchResult {
        let t0 = Date()
        guard let disp = try Spaces.inventory().first(where: { $0.spaces.contains { $0.id == sid } }) else {
            throw SpacesError.failed("space \(sid) not found")
        }
        guard let target = disp.spaces.first(where: { $0.id == sid }), target.type == 0 else {
            throw SpacesError.failed("space \(sid) is not an ordinary desktop")
        }
        guard let displayInfo = Displays.online().first(where: { $0.uuid == disp.displayUUID }) else {
            throw SpacesError.failed("display of space \(sid) is offline")
        }
        let order = disp.spaces.map(\.id)  // keyboard navigation walks all spaces incl. fullscreen ones
        guard var cur = currentSpace(displayUUID: disp.displayUUID) else { throw SpacesError.unavailable("current space") }
        if cur == sid { return SwitchResult(ok: true, steps: 0, elapsed: 0, detail: "already visible") }

        switch method {
        case .sls:
            throw SpacesError.unavailable("sls switching not enabled in this build")
        case .keys:
            let savedCursor = CGEvent(source: nil)?.location
            // Whatever happens, leave no synthetic modifier down and give the cursor back.
            defer {
                releaseModifiers()
                if let p = savedCursor { CGWarpMouseCursorPosition(p) }
            }
            CGWarpMouseCursorPosition(CGPoint(x: displayInfo.bounds.midX, y: displayInfo.bounds.midY))
            usleep(80_000)
            var steps = 0
            let maxSteps = order.count + 2
            while cur != sid && steps < maxSteps {
                if let why = userActivity() {
                    return SwitchResult(ok: false, steps: steps, elapsed: Date().timeIntervalSince(t0),
                                        detail: tr("interrompue : \(why)", "interrupted: \(why)"), interruption: why)
                }
                guard let ci = order.firstIndex(of: cur), let ti = order.firstIndex(of: sid) else { break }
                postCtrl(ti > ci ? kVK_RightArrow : kVK_LeftArrow)
                steps += 1
                let expected = order[ti > ci ? ci + 1 : ci - 1]
                var now = cur
                _ = waitUntil(stepTimeout) {
                    now = currentSpace(displayUUID: disp.displayUUID) ?? cur
                    return now == expected
                }
                if now == cur {
                    return SwitchResult(ok: false, steps: steps, elapsed: Date().timeIntervalSince(t0),
                                        detail: tr("le raccourci n’a eu aucun effet sur l’écran \(displayInfo.name) (toujours \(cur))",
                                                   "shortcut had no effect on display \(displayInfo.name) (still \(cur))"))
                }
                cur = now
            }
            let ok = currentSpace(displayUUID: disp.displayUUID) == sid
            return SwitchResult(ok: ok, steps: steps, elapsed: Date().timeIntervalSince(t0), detail: ok ? "" : tr("arrêt sur \(cur)", "ended on \(cur)"))
        }
    }

    static var lastOwnPost = Date.distantPast

    /// Real user input since our last synthetic event, or a held modifier, aborts the switch:
    /// a held ⇧/⌥/⌘ would turn Ctrl+→ into another shortcut, and the user's latest action wins.
    public static func userActivity(window: TimeInterval = 0.4) -> String? {
        let flags = CGEventSource.flagsState(.hidSystemState)  // hardware only: our synthetic events use a private source
        let held: CGEventFlags = [.maskShift, .maskAlternate, .maskCommand, .maskControl]
        if !flags.intersection(held).isEmpty { return tr("touche de modification enfoncée", "modifier key held") }
        let sinceOwn = Date().timeIntervalSince(lastOwnPost)
        for (type, fr, en) in [(CGEventType.keyDown, "frappe au clavier", "keyboard input"), (.leftMouseDown, "clic", "click"),
                               (.rightMouseDown, "clic", "click"), (.leftMouseDragged, "glissement à la souris", "mouse drag"),
                               (.scrollWheel, "défilement", "scrolling")] {
            let age = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
            if age < window && age < sinceOwn { return tr(fr, en) }
        }
        return nil
    }

    static let kVK_Control: CGKeyCode = 59

    /// Full, balanced chord: Ctrl down → arrow down/up → Ctrl up. Never leaves Ctrl latched in HID state.
    static func postCtrl(_ key: CGKeyCode) {
        defer { lastOwnPost = Date() }
        let src = CGEventSource(stateID: .privateState)
        func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap); usleep(12_000) }
        let ctrlDown = CGEvent(keyboardEventSource: src, virtualKey: kVK_Control, keyDown: true)
        ctrlDown?.type = .flagsChanged; ctrlDown?.flags = .maskControl
        post(ctrlDown)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
            e?.flags = [.maskControl, .maskNumericPad, .maskSecondaryFn]  // as real arrow-key events
            post(e)
        }
        releaseModifiers()
    }

    /// Posts a Control key-up with empty flags (safety net, idempotent).
    public static func releaseModifiers() {
        let src = CGEventSource(stateID: .privateState)
        let up = CGEvent(keyboardEventSource: src, virtualKey: kVK_Control, keyDown: false)
        up?.type = .flagsChanged; up?.flags = []
        up?.post(tap: .cghidEventTap)
        usleep(12_000)
    }
}
