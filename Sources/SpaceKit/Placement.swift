import AppKit
import ApplicationServices
import CoreGraphics

/// Target location of a window, in current window-server IDs (resolved by the caller).
public struct WindowSnapshot: Codable {
    public var windowID: UInt32
    public var pid: Int32
    public var bundleID: String?
    public var title: String?
    public var spaceID: UInt64
    public var displayUUID: String
    public var frame: CGRect

    public init(windowID: UInt32, pid: Int32, bundleID: String?, title: String?, spaceID: UInt64, displayUUID: String, frame: CGRect) {
        self.windowID = windowID; self.pid = pid; self.bundleID = bundleID; self.title = title
        self.spaceID = spaceID; self.displayUUID = displayUUID; self.frame = frame
    }
}

public struct PlacementResult: CustomStringConvertible, Codable {
    public enum Status: String, Codable { case verified, alreadyInPlace = "already-in-place", skipped, failed }
    public var windowID: UInt32
    public var status: Status
    public var reason: String
    public var description: String { "wid=\(windowID) \(status.rawValue)\(reason.isEmpty ? "" : " — \(reason)")" }
    public init(windowID: UInt32, status: Status, reason: String) { self.windowID = windowID; self.status = status; self.reason = reason }
}

/// Session cache CGWindowID → AXUIElement. Elements stay valid when their window changes Space, so
/// filling it while windows are visible avoids the slow remote-token scan at restore time.
public final class AXCache: @unchecked Sendable {
    private var map: [UInt32: AXUIElement] = [:]
    private let lock = NSLock()
    public init() {}

    public func get(_ wid: UInt32) -> AXUIElement? { lock.lock(); defer { lock.unlock() }; return map[wid] }
    public func put(_ wid: UInt32, _ el: AXUIElement) { lock.lock(); map[wid] = el; lock.unlock() }
    public func prune(keeping alive: Set<UInt32>) { lock.lock(); map = map.filter { alive.contains($0.key) }; lock.unlock() }
    public var count: Int { lock.lock(); defer { lock.unlock() }; return map.count }

    /// Cheap: windows on visible Spaces via kAXWindows.
    public func refreshVisible(pids: Set<pid_t>) {
        for pid in pids { for (wid, el) in Windows.axWindows(pid: pid) { put(wid, el) } }
    }

    /// Expensive fallback: remote-token scan, stopping as soon as every wanted window is found.
    @discardableResult
    public func scanHidden(pid: pid_t, wanted: Set<UInt32>) -> TimeInterval {
        let t0 = Date()
        for (wid, el) in Windows.axWindowsIncludingHidden(pid: pid, maxElementID: 200_000, wanted: wanted) { put(wid, el) }
        return Date().timeIntervalSince(t0)
    }

    public func resolve(_ targets: [WindowSnapshot], log: (String) -> Void) -> [UInt32: AXUIElement] {
        refreshVisible(pids: Set(targets.map(\.pid)).filter { pid in targets.contains { $0.pid == pid && get($0.windowID) == nil } })
        for (pid, group) in Dictionary(grouping: targets.filter { get($0.windowID) == nil }, by: \.pid) {
            let dt = scanHidden(pid: pid, wanted: Set(group.map(\.windowID)))
            log("AX token scan pid \(pid): \(Int(dt * 1000))ms")
        }
        var out: [UInt32: AXUIElement] = [:]
        for t in targets { if let el = get(t.windowID) { out[t.windowID] = el } }
        return out
    }
}

/// No-SIP placement engine: make each target Space visible, move the window there with AX,
/// read back Space + geometry, then restore the Spaces that were visible and the frontmost app.
public enum Placement {
    public static func snapshot(windowIDs: [UInt32]) throws -> [WindowSnapshot] {
        let inv = try Spaces.inventory()
        let all = Windows.all()
        return windowIDs.compactMap { wid in
            guard let w = all.first(where: { $0.windowID == wid }), w.spaceIDs.count == 1,
                  let sid = w.spaceIDs.first,
                  let d = inv.first(where: { $0.spaces.contains { $0.id == sid } }) else { return nil }
            return WindowSnapshot(windowID: wid, pid: w.pid, bundleID: w.bundleID, title: w.title,
                                  spaceID: sid, displayUUID: d.displayUUID, frame: w.bounds)
        }
    }

    public static func close(_ a: CGRect, _ b: CGRect, tol: CGFloat = 4) -> Bool {
        abs(a.minX - b.minX) <= tol && abs(a.minY - b.minY) <= tol && abs(a.width - b.width) <= tol && abs(a.height - b.height) <= tol
    }

    static func liveState(_ wid: UInt32) -> (spaces: [UInt64], frame: CGRect)? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]],
              let w = list.first, let b = w[kCGWindowBounds as String] else { return nil }
        var r = CGRect.zero
        CGRectMakeWithDictionaryRepresentation(b as! CFDictionary, &r)
        return ((try? Spaces.spaces(forWindow: wid)) ?? [], r)
    }

    /// - Parameter shouldContinue: polled before each desktop switch and each window; returning a reason
    ///   (topology changed, paused…) stops the plan. Remaining windows are reported, never silently dropped.
    public static func apply(_ targets: [WindowSnapshot],
                             cache: AXCache = AXCache(),
                             shouldContinue: () -> String? = { nil },
                             log: (String) -> Void = { print($0) }) throws -> [PlacementResult] {
        let t0 = Date()
        let inv = try Spaces.inventory()
        let displays = Displays.online()
        let savedCurrent = Dictionary(uniqueKeysWithValues: inv.compactMap { d in d.currentSpaceID.map { (d.displayUUID, $0) } })
        let front = NSWorkspace.shared.frontmostApplication
        var results: [PlacementResult] = []
        var planState: [UInt32: (spaces: [UInt64], frame: CGRect)] = [:]

        // 1. Diff: skip windows already where they belong.
        var todo: [WindowSnapshot] = []
        for t in targets {
            guard let s = liveState(t.windowID) else { results.append(.init(windowID: t.windowID, status: .failed, reason: tr("la fenêtre n’existe plus", "window no longer exists"))); continue }
            guard inv.contains(where: { $0.displayUUID == t.displayUUID && $0.spaces.contains { $0.id == t.spaceID } }),
                  displays.contains(where: { $0.uuid == t.displayUUID }) else {
                results.append(.init(windowID: t.windowID, status: .failed, reason: tr("écran ou bureau de destination indisponible", "target display or desktop unavailable"))); continue
            }
            if s.spaces == [t.spaceID] && close(s.frame, t.frame) {
                results.append(.init(windowID: t.windowID, status: .alreadyInPlace, reason: ""))
            } else { todo.append(t); planState[t.windowID] = s }
        }
        if todo.isEmpty { return results }

        let elements = cache.resolve(todo, log: log)
        var touchedDisplays = Set<String>()
        var abortReason: String?

        // 2. One visible switch per target desktop, grouped by display.
        let groups = Dictionary(grouping: todo, by: \.spaceID).sorted { ($0.value[0].displayUUID, $0.key) < ($1.value[0].displayUUID, $1.key) }
        for (sid, group) in groups {
            if abortReason == nil { abortReason = shouldContinue() }
            if let why = abortReason {
                for t in group { results.append(.init(windowID: t.windowID, status: .skipped, reason: tr("restauration interrompue : \(why)", "restore interrupted: \(why)"))) }
                continue
            }
            let uuid = group[0].displayUUID
            if SpaceSwitcher.currentSpace(displayUUID: uuid) != sid {
                touchedDisplays.insert(uuid)
                let sw = try SpaceSwitcher.switchTo(space: sid)
                log("show desktop \(sid): \(sw)")
                if !sw.ok {
                    abortReason = sw.interruption
                    let reason = sw.interruption.map { tr("restauration interrompue : \($0)", "restore interrupted: \($0)") }
                        ?? tr("impossible d’afficher le bureau de destination : \(sw.detail)", "could not show the target desktop: \(sw.detail)")
                    for t in group { results.append(.init(windowID: t.windowID, status: abortReason == nil ? .failed : .skipped, reason: reason)) }
                    continue
                }
            }
            for t in group {
                if abortReason == nil { abortReason = shouldContinue() }
                if let why = abortReason { results.append(.init(windowID: t.windowID, status: .skipped, reason: tr("restauration interrompue : \(why)", "restore interrupted: \(why)"))); continue }
                guard let el = elements[t.windowID] else {
                    results.append(.init(windowID: t.windowID, status: .failed, reason: tr("fenêtre inaccessible par l’API d’accessibilité", "window not reachable through Accessibility"))); continue
                }
                // The user's latest action wins: a window moved since planning is left alone.
                if let before = planState[t.windowID], let now = liveState(t.windowID),
                   now.spaces != before.spaces || !close(now.frame, before.frame) {
                    results.append(.init(windowID: t.windowID, status: .skipped, reason: tr("déplacée par l’utilisateur pendant la restauration", "moved by the user during the restore"))); continue
                }
                // An AX move only changes the Space when the window changes display. If the window
                // already sits on the target display (wrong desktop), bounce it via another display first.
                if let curSpace = (try? Spaces.spaces(forWindow: t.windowID))?.first, curSpace != t.spaceID,
                   inv.first(where: { $0.spaces.contains { $0.id == curSpace } })?.displayUUID == t.displayUUID,
                   let via = displays.first(where: { $0.uuid != t.displayUUID }),
                   let viaSpace = SpaceSwitcher.currentSpace(displayUUID: via.uuid) {
                    var p = CGPoint(x: via.visibleBounds.minX + 20, y: via.visibleBounds.minY + 20)
                    AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
                    let ok = waitUntil(1.5) { (try? Spaces.spaces(forWindow: t.windowID)) == [viaSpace] }
                    log("bounce wid=\(t.windowID) via \(via.name): \(ok ? "ok" : "no effect")")
                }
                // Position first (so the size fits the destination), size, then position again.
                _ = Windows.setFrame(el, t.frame)
                var p = t.frame.origin
                AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
                var last: (spaces: [UInt64], frame: CGRect) = ([], .zero)
                _ = waitUntil(1.5) {
                    last = liveState(t.windowID) ?? ([], .zero)
                    return last.spaces == [t.spaceID] && close(last.frame, t.frame)
                }
                if last.spaces != [t.spaceID] {
                    results.append(.init(windowID: t.windowID, status: .failed, reason: tr("arrivée sur le bureau \(last.spaces) au lieu de \(t.spaceID)", "landed on desktop \(last.spaces) instead of \(t.spaceID)")))
                } else if !close(last.frame, t.frame) {
                    results.append(.init(windowID: t.windowID, status: .failed, reason: tr("bon bureau, géométrie \(fmt(last.frame)) ≠ \(fmt(t.frame))", "right desktop, geometry \(fmt(last.frame)) ≠ \(fmt(t.frame))")))
                } else {
                    results.append(.init(windowID: t.windowID, status: .verified, reason: ""))
                    planState[t.windowID] = last
                }
            }
        }

        // 3. Put back the desktops that were visible before we started, and the frontmost app.
        for uuid in touchedDisplays {
            if let back = savedCurrent[uuid], SpaceSwitcher.currentSpace(displayUUID: uuid) != back,
               inv.first(where: { $0.displayUUID == uuid })?.spaces.contains(where: { $0.id == back && $0.type == 0 }) == true {
                let sw = try SpaceSwitcher.switchTo(space: back)
                log("restore view \(uuid.prefix(8)): \(sw)")
            }
        }
        front?.activate()
        Thread.sleep(forTimeInterval: 0.4)

        // 4. Final re-read: a window that drifted after its own check is reported, not hidden.
        results = results.map { r in
            guard r.status == .verified, let t = targets.first(where: { $0.windowID == r.windowID }), let s = liveState(r.windowID) else { return r }
            return s.spaces == [t.spaceID] && close(s.frame, t.frame) ? r
                : .init(windowID: r.windowID, status: .failed, reason: tr("déplacée après vérification : \(s.spaces) \(fmt(s.frame))", "moved after verification: \(s.spaces) \(fmt(s.frame))"))
        }
        let viewsOK = savedCurrent.allSatisfy { SpaceSwitcher.currentSpace(displayUUID: $0.key) == $0.value }
        log("views restored=\(viewsOK) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-") total=\(Int(Date().timeIntervalSince(t0) * 1000))ms")
        return results
    }
}

/// Polls `cond` every 50 ms without spinning a run loop (safe off the main thread).
@discardableResult
func waitUntil(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return cond()
}
