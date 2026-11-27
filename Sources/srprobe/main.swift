import AppKit
import SpaceKit

// srprobe — capability probe for SpaceRecall on the target Mac.
//   srprobe caps                         symbols + permissions
//   srprobe displays [--raw]             display identity (UUID, serial, geometry)
//   srprobe spaces                       Spaces per display, current, ordinary rank
//   srprobe windows [bundleID]           layer-0 windows across all Spaces + membership
//   srprobe move <wid> <spaceID> [method] [--back]   move + read back (methods: managed|compat|addremove)
//   srprobe selftest [method]            move a window owned by srprobe itself

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let cmd = args.first ?? "caps"

func spaceLabel(_ sid: UInt64, _ inv: [DisplaySpaces], _ displays: [DisplayInfo]) -> String {
    for d in inv {
        if let s = d.spaces.first(where: { $0.id == sid }) {
            let name = displays.first { $0.uuid == d.displayUUID }?.name ?? "offline \(d.displayUUID.prefix(8))"
            let kind = s.type == 0 ? "desktop \(s.ordinaryRank!)" : "type\(s.type)"
            return "\(sid)[\(name) · \(kind)\(s.isCurrent ? " · visible" : "")]"
        }
    }
    return "\(sid)[unknown]"
}

func readback(_ wid: CGWindowID, expect sid: UInt64, timeout: TimeInterval = 1.5) -> [UInt64] {
    let deadline = Date().addingTimeInterval(timeout)
    var got: [UInt64] = []
    repeat {
        got = (try? Spaces.spaces(forWindow: wid)) ?? []
        if got == [sid] { return got }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    } while Date() < deadline
    return got
}

func doMove(_ wid: CGWindowID, _ sid: UInt64, _ method: MoveMethod) -> Bool {
    let displays = Displays.online()
    let inv = (try? Spaces.inventory()) ?? []
    let before = (try? Spaces.spaces(forWindow: wid)) ?? []
    print("before: \(before.map { spaceLabel($0, inv, displays) })")
    do { try Spaces.move(window: wid, toSpace: sid, method: method) } catch { print("move error: \(error)"); return false }
    let after = readback(wid, expect: sid)
    let ok = after == [sid]
    print("after [\(method.rawValue)]: \(after.map { spaceLabel($0, inv, displays) }) -> \(ok ? "VERIFIED" : "NOT VERIFIED")")
    return ok
}

switch cmd {
case "caps":
    let sl = SkyLight.shared
    print("connection: \(sl.connection.map(String.init) ?? "nil")")
    for (k, v) in sl.resolved.sorted(by: { $0.key < $1.key }) { print("  \(v ? "✓" : "✗") \(k)") }
    print("AX trusted: \(Windows.axTrusted)")
    print("Screen recording (titles via CG): \(CGPreflightScreenCaptureAccess())")
    if args.contains("--prompt") { Windows.promptForAccessibility() }

case "displays":
    for d in Displays.online() {
        print(d)
        if args.contains("--raw"), let raw = Displays.rawInfoDictionary(d.displayID) {
            for (k, v) in raw.sorted(by: { $0.key < $1.key }) where !(v is Data) { print("    \(k) = \(v)") }
        }
    }
    if args.contains("--raw") { print("IORegistry serials:"); for (k, v) in Displays.ioRegistrySerialsByLocation() { print("  \(v) @ \(k)") } }

case "spaces":
    let displays = Displays.online()
    do {
        for d in try Spaces.inventory() {
            let disp = displays.first { $0.uuid == d.displayUUID }
            guard disp != nil || args.contains("--all") else { continue }
            print("\(disp.map { "\($0.name) #\($0.displayID)" } ?? "offline") uuid=\(d.displayUUID) current=\(d.currentSpaceID.map(String.init) ?? "-")")
            for s in d.spaces {
                print("   \(s.isCurrent ? "▶" : " ") id=\(s.id) type=\(s.type) rank=\(s.ordinaryRank.map(String.init) ?? "-") uuid=\(s.uuid)")
            }
        }
    } catch { print(error) }

case "windows":
    let displays = Displays.online()
    let inv = (try? Spaces.inventory()) ?? []
    let filter = args.dropFirst().first { !$0.hasPrefix("-") }
    for w in Windows.all(bundleFilter: filter) {
        let title = args.contains("--titles") ? (w.title ?? "∅") : (w.title.map { "‹\($0.count) chars›" } ?? "∅")
        print("wid=\(w.windowID) \(w.bundleID ?? w.owner) onscreen=\(w.onScreen) \(fmtRect(w.bounds)) spaces=\(w.spaceIDs.map { spaceLabel($0, inv, displays) }) title=\(title)")
    }

case "move":
    guard args.count >= 3, let wid = UInt32(args[1]), let sid = UInt64(args[2]) else { print("usage: move <wid> <spaceID> [method] [--back]"); exit(2) }
    let method = args.count > 3 ? MoveMethod(rawValue: args[3]) ?? .compat : .compat
    let original = (try? Spaces.spaces(forWindow: wid)) ?? []
    let ok = doMove(wid, sid, method)
    if args.contains("--back"), let home = original.first, home != sid {
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        print("moving back to \(home)…")
        _ = doMove(wid, home, method)
    }
    exit(ok ? 0 : 1)

case "selftest":
    let method = args.count > 1 ? MoveMethod(rawValue: args[1]) ?? .compat : .compat
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let win = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
    win.title = "srprobe selftest"
    win.orderFrontRegardless()
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    let wid = CGWindowID(win.windowNumber)
    let inv = (try? Spaces.inventory()) ?? []
    let home = (try? Spaces.spaces(forWindow: wid))?.first
    guard let target = inv.flatMap(\.spaces).first(where: { $0.type == 0 && !$0.isCurrent && $0.id != home }) else { print("no target space"); exit(1) }
    print("own window wid=\(wid) home=\(home.map(String.init) ?? "-") target=\(target.id)")
    _ = doMove(wid, target.id, method)
    win.close()

case "axcount":
    // Does AX expose windows that live on non-visible Spaces?
    let all = Windows.all()
    for (pid, ws) in Dictionary(grouping: all, by: \.pid) {
        let ax = Set(Windows.axWindows(pid: pid).map(\.0))
        let hidden = ws.filter { !$0.onScreen }
        print("\(ws[0].bundleID ?? ws[0].owner): cg=\(ws.count) ax=\(ax.count) hiddenCG=\(hidden.count) hiddenSeenByAX=\(hidden.filter { ax.contains($0.windowID) }.count)")
    }

case "axhidden":
    let all = Windows.all()
    for (pid, ws) in Dictionary(grouping: all, by: \.pid) {
        let t0 = Date()
        let limit = UInt64(args.dropFirst().first ?? "2000") ?? 2000
        let ax = Set(Windows.axWindowsIncludingHidden(pid: pid, maxElementID: limit).map(\.0))
        let hidden = ws.filter { !$0.onScreen }
        print("\(ws[0].bundleID ?? ws[0].owner): cg=\(ws.count) hiddenCG=\(hidden.count) remoteTokenAX=\(ax.count) hiddenReached=\(hidden.filter { ax.contains($0.windowID) }.count) in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
    }

case "switch":
    // switch <spaceID> : make that Space visible on its display (Ctrl+←/→), read back.
    guard args.count >= 2, let sid = UInt64(args[1]) else { print("usage: switch <spaceID>"); exit(2) }
    do { print(try SpaceSwitcher.switchTo(space: sid)) } catch { print(error); exit(1) }

case "place":
    // place <wid> <spaceID> : full no-SIP placement = show target Space, AX move, verify, restore view.
    guard args.count >= 3, let wid = UInt32(args[1]), let sid = UInt64(args[2]) else { print("usage: place <wid> <spaceID>"); exit(2) }
    let displays = Displays.online()
    let inv = try Spaces.inventory()
    guard let w = Windows.all().first(where: { $0.windowID == wid }) else { print("window \(wid) not found"); exit(1) }
    guard let tDisp = inv.first(where: { $0.spaces.contains { $0.id == sid } }),
          let tInfo = displays.first(where: { $0.uuid == tDisp.displayUUID }) else { print("target space/display not available"); exit(1) }
    let t0 = Date()
    guard let el = Windows.axElement(for: wid, pid: w.pid) else { print("window not reachable via AX"); exit(1) }
    print("AX element resolved in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
    let savedCurrent = Dictionary(uniqueKeysWithValues: inv.compactMap { d in d.currentSpaceID.map { (d.displayUUID, $0) } })
    let front = NSWorkspace.shared.frontmostApplication
    print("before: \(fmtRect(w.bounds)) \(w.spaceIDs.map { spaceLabel($0, inv, displays) }) front=\(front?.bundleIdentifier ?? "-")")

    // Keep the offset relative to the source display's visible area; clamp so the title bar stays reachable.
    let src = displays.first { $0.bounds.intersects(w.bounds) } ?? tInfo
    let vb = tInfo.visibleBounds
    var frame = w.bounds
    frame.origin.x = vb.minX + (w.bounds.minX - src.visibleBounds.minX)
    frame.origin.y = vb.minY + (w.bounds.minY - src.visibleBounds.minY)
    frame.size.width = min(frame.width, vb.width); frame.size.height = min(frame.height, vb.height)
    frame.origin.x = max(vb.minX, min(frame.minX, vb.maxX - frame.width))
    frame.origin.y = max(vb.minY, min(frame.minY, vb.maxY - frame.height))

    let sw = try SpaceSwitcher.switchTo(space: sid)
    print("show target: \(sw)")
    guard sw.ok else { exit(1) }
    let (e1, e2) = Windows.setFrame(el, frame)
    let placed = readback(wid, expect: sid)
    print("AX pos=\(e1.rawValue) size=\(e2.rawValue) -> \(placed.map { spaceLabel($0, inv, displays) }) \(placed == [sid] ? "VERIFIED" : "NOT VERIFIED")")
    if let back = savedCurrent[tDisp.displayUUID], back != sid {
        print("restore view: \(try SpaceSwitcher.switchTo(space: back))")
    }
    front?.activate()
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    let final = (try? Spaces.spaces(forWindow: wid)) ?? []
    let inv2 = try Spaces.inventory()
    let viewsOK = inv2.allSatisfy { d in savedCurrent[d.displayUUID] == nil || d.currentSpaceID == savedCurrent[d.displayUUID] }
    let fw = Windows.all().first { $0.windowID == wid }
    print("final: \(fw.map { fmtRect($0.bounds) } ?? "?") \(final.map { spaceLabel($0, inv2, displays) }) window=\(final == [sid] ? "VERIFIED" : "NOT VERIFIED") views-restored=\(viewsOK) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-") total=\(Int(Date().timeIntervalSince(t0) * 1000))ms")
    exit(final == [sid] && viewsOK ? 0 : 1)

case "snapshot":
    // snapshot <file.json> <wid>... : record Space + geometry of the given windows.
    guard args.count >= 3 else { print("usage: snapshot <file> <wid>..."); exit(2) }
    let snaps = try Placement.snapshot(windowIDs: args.dropFirst(2).compactMap { UInt32($0) })
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(snaps).write(to: URL(fileURLWithPath: args[1]), options: .atomic)
    let inv = try Spaces.inventory(), displays = Displays.online()
    for s in snaps { print("saved wid=\(s.windowID) \(spaceLabel(s.spaceID, inv, displays)) \(fmtRect(s.frame))") }

case "restore":
    // restore <file.json> : replay a snapshot with the no-SIP engine.
    guard args.count >= 2 else { print("usage: restore <file>"); exit(2) }
    let snaps = try JSONDecoder().decode([WindowSnapshot].self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
    let results = try Placement.apply(snaps)
    results.forEach { print($0) }
    exit(results.allSatisfy { $0.status != .failed } ? 0 : 1)

case "guardtest":
    // guardtest <spaceID> : simulate a user keystroke (F19, unbound) just before a switch; expect an interruption.
    guard args.count >= 2, let sid = UInt64(args[1]) else { print("usage: guardtest <spaceID>"); exit(2) }
    let src = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: 80, keyDown: down)?.post(tap: .cghidEventTap) }
    usleep(50_000)
    print(try SpaceSwitcher.switchTo(space: sid))

case "fullscreen":
    // fullscreen <wid> on|off : toggle native fullscreen via AX (creates/removes a type-4 Space).
    guard args.count >= 3, let wid = UInt32(args[1]), let w = Windows.all().first(where: { $0.windowID == wid }),
          let el = Windows.axElement(for: wid, pid: w.pid) else { print("usage: fullscreen <wid> on|off"); exit(2) }
    let e = AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, (args[2] == "on") as CFBoolean)
    print("AXFullScreen=\(args[2]) err=\(e.rawValue)")

case "app":
    // app <command> : drive a running SpaceRecall.app through its local command channel and print the reply.
    guard args.count >= 2 else { print("usage: app status|preview|save|restore|undo|pause|resume|auto-on|auto-off|ignore"); exit(2) }
    let result = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SpaceRecall/command-result.txt")
    let before = (try? FileManager.default.attributesOfItem(atPath: result.path)[.modificationDate] as? Date) ?? .distantPast
    DistributedNotificationCenter.default().postNotificationName(.init("local.spacerecall.command"), object: args[1], userInfo: nil, deliverImmediately: true)
    let deadline = Date().addingTimeInterval(Double(args.dropFirst(2).first ?? "") ?? 60)
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        if let m = try? FileManager.default.attributesOfItem(atPath: result.path)[.modificationDate] as? Date, m > before {
            print((try? String(contentsOf: result, encoding: .utf8)) ?? "", terminator: ""); exit(0)
        }
    }
    print("no reply (is SpaceRecall.app running?)"); exit(1)

case "moveto":
    // moveto <wid> <spaceID> : engine placement keeping the current geometry (relative to the target display).
    guard args.count >= 3, let wid = UInt32(args[1]), let sid = UInt64(args[2]) else { print("usage: moveto <wid> <spaceID>"); exit(2) }
    let inv = try Spaces.inventory()
    guard var s = try Placement.snapshot(windowIDs: [wid]).first,
          let d = inv.first(where: { $0.spaces.contains { $0.id == sid } }) else { print("window or space not found"); exit(1) }
    let displays = Displays.online()
    if s.displayUUID != d.displayUUID, let from = displays.first(where: { $0.uuid == s.displayUUID }), let to = displays.first(where: { $0.uuid == d.displayUUID }) {
        s.frame.origin.x += to.visibleBounds.minX - from.visibleBounds.minX
        s.frame.origin.y += to.visibleBounds.minY - from.visibleBounds.minY
    }
    s.spaceID = sid; s.displayUUID = d.displayUUID
    let results = try Placement.apply([s])
    results.forEach { print($0) }
    exit(results.allSatisfy { $0.status != .failed } ? 0 : 1)

case "scatter":
    // scatter <wid>... : simulate the sleep incident — dump windows on the built-in display's visible desktop.
    let displays = Displays.online()
    guard let mb = displays.first(where: \.isBuiltin), let sid = SpaceSwitcher.currentSpace(displayUUID: mb.uuid) else { print("built-in display not found"); exit(1) }
    let all = Windows.all()
    let targets = args.dropFirst().compactMap { UInt32($0) }.enumerated().compactMap { (i: Int, wid: UInt32) -> WindowSnapshot? in
        guard let w = all.first(where: { $0.windowID == wid }) else { return nil }
        let v = mb.visibleBounds
        return WindowSnapshot(windowID: wid, pid: w.pid, bundleID: w.bundleID, title: nil, spaceID: sid, displayUUID: mb.uuid,
                              frame: CGRect(x: v.minX + CGFloat(i) * 40, y: v.minY + CGFloat(i) * 40, width: v.width - 120, height: v.height - 120))
    }
    let results = try Placement.apply(targets)
    results.forEach { print($0) }

case "axmove":
    // axmove <wid> <x> <y> : AX position change (global CG coords), then report Space membership.
    guard args.count >= 4, let wid = UInt32(args[1]), let x = Double(args[2]), let y = Double(args[3]) else { print("usage: axmove <wid> <x> <y>"); exit(2) }
    guard let w = Windows.all().first(where: { $0.windowID == wid }), let el = Windows.axElement(for: wid, pid: w.pid) else { print("window not reachable via AX"); exit(1) }
    let displays = Displays.online()
    let inv = (try? Spaces.inventory()) ?? []
    print("before: \(fmtRect(w.bounds)) \(w.spaceIDs.map { spaceLabel($0, inv, displays) })")
    let (e1, e2) = Windows.setFrame(el, CGRect(x: x, y: y, width: w.bounds.width, height: w.bounds.height))
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    let after = Windows.all().first { $0.windowID == wid }
    let inv2 = (try? Spaces.inventory()) ?? []
    print("AX errors pos=\(e1.rawValue) size=\(e2.rawValue)")
    print("after: \(after.map { fmtRect($0.bounds) } ?? "?") \(after?.spaceIDs.map { spaceLabel($0, inv2, displays) } ?? [])")

default:
    print("unknown command \(cmd)")
    exit(2)
}

func fmtRect(_ r: CGRect) -> String { "(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))" }
