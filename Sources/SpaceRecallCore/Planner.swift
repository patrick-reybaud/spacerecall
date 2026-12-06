import AppKit
import CoreGraphics
import SpaceKit

public enum PlanMode: String {
    /// After an incident: only windows whose desktop changed are moved.
    case incident
    /// Manual replay: desktop and geometry differences are corrected.
    case full
}

public struct PlannedMove {
    public var record: WindowRecord
    public var window: LiveWindow
    public var target: WindowSnapshot
    public var from: String
    public var to: String
    public var note: String?
    /// Where the window is now, to undo this move.
    public var undo: WindowSnapshot?
}

/// A window SpaceRecall left alone (or could not verify), shown in the menu until it is resolved.
public struct PlanIssue {
    /// "Visual Studio Code — Workspace_X"
    public var label: String
    /// Short cause, one menu line.
    public var reason: String
    /// What the user can do about it (shown on demand).
    public var help: String?
    public var windowID: UInt32?
    public var pid: Int32?
    /// The display the window belongs on: the warning clears by itself once the window is back there.
    public var expectedDisplayKey: String?

    public init(label: String, reason: String, help: String? = nil, windowID: UInt32? = nil, pid: Int32? = nil, expectedDisplayKey: String? = nil) {
        self.label = label; self.reason = reason; self.help = help
        self.windowID = windowID; self.pid = pid; self.expectedDisplayKey = expectedDisplayKey
    }
}

public struct Plan {
    public var mode: PlanMode
    public var moves: [PlannedMove] = []
    public var issues: [PlanIssue] = []
    public var alreadyInPlace = 0
    public var missingDisplays: [String] = []
    public var isEmpty: Bool { moves.isEmpty }

    public var summary: String {
        var parts: [String] = []
        parts.append(moves.isEmpty ? tr("Aucun déplacement nécessaire", "Nothing to move")
                     : tr("\(moves.count) fenêtre\(moves.count > 1 ? "s" : "") à replacer", "\(moves.count) window\(moves.count == 1 ? "" : "s") to put back"))
        if alreadyInPlace > 0 { parts.append(tr("\(alreadyInPlace) déjà en place", "\(alreadyInPlace) already in place")) }
        if !issues.isEmpty { parts.append(tr("\(issues.count) non traitée\(issues.count > 1 ? "s" : "")", "\(issues.count) left alone")) }
        return parts.joined(separator: " · ")
    }
}

public enum Resolver {
    /// Serial first (distinctive on this machine), then window-server UUID.
    public static func display(for key: String, ref: DisplayRef?, in live: LiveState) -> DisplayInfo? {
        if let d = live.displays.first(where: { LiveState.key(of: $0) == key }) { return d }
        if let uuid = ref?.uuid { return live.displays.first { $0.uuid == uuid && $0.alphanumericSerial == nil } }
        return nil
    }

    public enum SpaceResolution {
        case found(UInt64, byRank: Bool)
        /// macOS moved the whole desktop (same UUID) to another display; it cannot be moved back without SIP.
        case movedToOtherDisplay(UInt64)
        case missing(String)
    }

    /// Space UUID → Space ID → rank (only when the display still has the same number of ordinary desktops).
    public static func space(_ ref: SpaceRef, on display: DisplayInfo, in live: LiveState) -> SpaceResolution {
        guard let ds = live.spaces.first(where: { $0.displayUUID == display.uuid }) else { return .missing(tr("bureaux de l’écran illisibles", "cannot read this display’s desktops")) }
        let ordinary = ds.spaces.filter { $0.type == 0 }
        if let s = ordinary.first(where: { !ref.uuid.isEmpty && $0.uuid == ref.uuid }) { return .found(s.id, byRank: false) }
        if let s = ordinary.first(where: { $0.id == ref.id }) { return .found(s.id, byRank: false) }
        if ordinary.count == ref.ordinaryCount, let s = ordinary.first(where: { $0.ordinaryRank == ref.rank }) { return .found(s.id, byRank: true) }
        if !ref.uuid.isEmpty, let other = live.spaces.first(where: { $0.displayUUID != display.uuid && $0.spaces.contains { $0.uuid == ref.uuid } }),
           let s = other.spaces.first(where: { $0.uuid == ref.uuid }) {
            return .movedToOtherDisplay(s.id)
        }
        return .missing(tr("bureau \(ref.rank) introuvable (\(ordinary.count) bureaux au lieu de \(ref.ordinaryCount))",
                           "desktop \(ref.rank) not found (\(ordinary.count) desktops instead of \(ref.ordinaryCount))"))
    }

    public enum WindowResolution { case found(LiveWindow, how: String), ambiguous(Int), missing }

    /// Same window during the session (ID + bundle); after relaunch, a unique match by project marker then exact title.
    /// Two equivalent candidates are never guessed between.
    public static func windows(for records: [WindowRecord], in live: LiveState) -> [UInt32: WindowResolution] {
        var out: [UInt32: WindowResolution] = [:]
        var taken = Set<UInt32>()
        for r in records {
            if let w = live.windows.first(where: { $0.windowID == r.windowID && $0.bundleID == r.bundleID }) {
                out[r.windowID] = .found(w, how: "session"); taken.insert(w.windowID)
            }
        }
        let unresolved = records.filter { out[$0.windowID] == nil }
        for r in unresolved {
            let pool = live.windows.filter { $0.bundleID == r.bundleID && !taken.contains($0.windowID) }
            func unique(_ key: (WindowRecord) -> String?, _ live: (LiveWindow) -> String?) -> WindowResolution? {
                guard let k = key(r) else { return nil }
                let cands = pool.filter { live($0) == k }
                let rivals = unresolved.filter { key($0) == k }.count
                if cands.count == 1 && rivals == 1 { return .found(cands[0], how: "") }
                if cands.count > 1 || (cands.count == 1 && rivals > 1) { return .ambiguous(max(cands.count, rivals)) }
                return nil
            }
            let res = unique({ $0.projectMarker }, { Titles.projectMarker($0.title) }).map { r -> WindowResolution in
                if case .found(let w, _) = r { return .found(w, how: "projet") }; return r }
                ?? unique({ $0.title }, { $0.title }).map { r -> WindowResolution in
                if case .found(let w, _) = r { return .found(w, how: "titre") }; return r }
                ?? .missing
            if case .found(let w, _) = res { taken.insert(w.windowID) }
            out[r.windowID] = res
        }
        return out
    }
}

public enum Planner {
    /// Maps the recorded frame onto the display as it is now. Identical visible area → exact frame;
    /// otherwise proportional, clamped so the title bar stays reachable.
    public static func targetFrame(_ r: WindowRecord, recorded: DisplayRef?, on d: DisplayInfo) -> CGRect {
        let vb = d.visibleBounds
        var f: CGRect
        if let old = recorded?.visibleBounds, abs(old.width - vb.width) > 1 || abs(old.height - vb.height) > 1 {
            let sx = vb.width / max(old.width, 1), sy = vb.height / max(old.height, 1)
            f = CGRect(x: vb.minX + r.frameInVisible.minX * sx, y: vb.minY + r.frameInVisible.minY * sy,
                       width: r.frameInVisible.width * sx, height: r.frameInVisible.height * sy)
        } else {
            f = r.frameInVisible.offsetBy(dx: vb.minX, dy: vb.minY)
        }
        f.size.width = min(f.width, vb.width); f.size.height = min(f.height, vb.height)
        f.origin.x = max(vb.minX, min(f.minX, vb.maxX - f.width))
        f.origin.y = max(vb.minY, min(f.minY, vb.maxY - f.height))
        return f.integral
    }

    public static func label(_ live: LiveState, space sid: UInt64, aliases: [String: String]) -> String {
        guard let (d, s) = live.displayAndSpace(of: sid) else { return tr("bureau inconnu", "unknown desktop") }
        let name = aliases[LiveState.key(of: d)] ?? d.name
        return s.type == 0 ? "\(name) · \(tr("bureau", "desktop")) \(s.ordinaryRank ?? 0)" : "\(name) · \(tr("plein écran", "full screen"))"
    }

    /// "Visual Studio Code — Workspace_X", "Safari « Mails — … »". Falls back on the live title when the relevé had none.
    public static func windowLabel(_ r: WindowRecord, live w: LiveWindow? = nil) -> String {
        let app = AppNames.name(bundleID: r.bundleID)
        let title = r.title ?? w?.title
        if let marker = r.projectMarker ?? Titles.projectMarker(title) { return "\(app) — \(marker)" }
        if let t = title, !t.isEmpty {
            let short = t.count > 40 ? t.prefix(39) + "…" : Substring(t)
            return tr("\(app) « \(short) »", "\(app) “\(short)”")
        }
        return "\(app) (\(tr("fenêtre sans titre", "untitled window")))"
    }

    public static func plan(_ layout: Layout, live: LiveState, mode: PlanMode, exclude: Set<String> = []) -> Plan {
        var plan = Plan(mode: mode)
        let liveKeys = live.displayKeys
        plan.missingDisplays = layout.displays.filter { !liveKeys.contains($0.key) }.map(\.alias)
        let aliases = Dictionary(uniqueKeysWithValues: layout.displays.map { ($0.key, $0.alias) })
            .merging(Capture.aliases(for: live.displays)) { recorded, _ in recorded }
        let records = layout.windows.filter { !exclude.contains($0.bundleID) }
        let resolved = Resolver.windows(for: records, in: live)

        for r in records {
            guard case .found(let w, let how)? = resolved[r.windowID] else {
                if case .ambiguous(let n)? = resolved[r.windowID] {
                    plan.issues.append(PlanIssue(label: windowLabel(r), reason: tr("\(n) fenêtres équivalentes, aucune n’a été déplacée", "\(n) equivalent windows, none was moved"),
                                                 help: tr("Plusieurs fenêtres ont le même titre : SpaceRecall ne devine pas laquelle va où. Replacez-les à la main puis enregistrez la disposition.",
                                                          "Several windows have the same title: SpaceRecall does not guess which one goes where. Put them back by hand, then save the layout.")))
                }
                // A missing window (closed since) is not an error worth surfacing on every wake.
                continue
            }
            let name = windowLabel(r, live: w)
            func issue(_ reason: String, _ help: String? = nil) {
                plan.issues.append(PlanIssue(label: name, reason: reason, help: help, windowID: w.windowID, pid: w.pid,
                                             expectedDisplayKey: r.space.displayKey))
            }
            let ref = layout.display(r.space.displayKey)
            let screenName = ref?.alias ?? "?"
            guard let d = Resolver.display(for: r.space.displayKey, ref: ref, in: live) else {
                issue(tr("écran \(screenName) absent", "display \(screenName) missing")); continue
            }
            let sid: UInt64, byRank: Bool
            switch Resolver.space(r.space, on: d, in: live) {
            case .found(let s, let rank): sid = s; byRank = rank
            case .movedToOtherDisplay(let s):
                let now = label(live, space: s, aliases: aliases)
                issue(tr("macOS a déplacé son bureau vers \(now)", "macOS moved its desktop to \(now)"), tr("""
                    Pendant la reconnexion des écrans, macOS a déplacé le bureau entier de cette fenêtre de \(screenName) vers \(now). \
                    Seul Mission Control peut ramener un bureau sur un autre écran : ouvrez Mission Control, puis faites glisser \
                    la vignette « \(now) » vers la rangée de bureaux de \(screenName). La fenêtre suivra avec son bureau. \
                    Vous pouvez aussi déplacer simplement la fenêtre. L’avertissement disparaît dès qu’elle est revenue sur \(screenName).
                    """, """
                    While the displays were reconnecting, macOS moved this window’s whole desktop from \(screenName) to \(now). \
                    Only Mission Control can bring a desktop back to another display: open Mission Control, then drag \
                    the “\(now)” thumbnail to the row of desktops of \(screenName). The window follows its desktop. \
                    You can also simply move the window. The warning goes away once it is back on \(screenName).
                    """))
                continue
            case .missing(let why):
                issue(why, tr("""
                    Le bureau d’origine de cette fenêtre n’existe plus sur \(screenName), ou le nombre de bureaux a changé : \
                    SpaceRecall ne devine pas lequel choisir. Placez la fenêtre sur le bon bureau, puis « Enregistrer la disposition ». \
                    L’avertissement disparaît dès qu’elle est revenue sur \(screenName).
                    """, """
                    This window’s original desktop no longer exists on \(screenName), or the number of desktops changed: \
                    SpaceRecall does not guess which one to pick. Put the window on the right desktop, then choose “Save Layout”. \
                    The warning goes away once it is back on \(screenName).
                    """))
                continue
            }
            if w.appHidden { issue(tr("application masquée", "application hidden")); continue }
            if w.spaceIDs.count != 1 { issue(w.spaceIDs.isEmpty ? tr("minimisée ou sans bureau", "minimised or on no desktop") : tr("sur plusieurs bureaux", "on several desktops")); continue }
            if let cur = w.spaceIDs.first, let (_, s) = live.displayAndSpace(of: cur), s.type != 0 {
                issue(tr("en plein écran (non pris en charge)", "full screen (not supported)")); continue
            }
            let frame = targetFrame(r, recorded: ref, on: d)
            let spaceOK = w.spaceIDs == [sid]
            let frameOK = Placement.close(w.frame, frame)
            if spaceOK && (mode == .incident || frameOK) { plan.alreadyInPlace += 1; continue }
            var notes: [String] = []
            if how == "projet" { notes.append(tr("retrouvée par projet", "matched by project")) }
            if how == "titre" { notes.append(tr("retrouvée par titre", "matched by title")) }
            if byRank { notes.append(tr("bureau retrouvé par son rang", "desktop matched by its rank")) }
            plan.moves.append(PlannedMove(
                record: r, window: w,
                target: WindowSnapshot(windowID: w.windowID, pid: w.pid, bundleID: w.bundleID, title: w.title,
                                       spaceID: sid, displayUUID: d.uuid, frame: frame),
                from: w.spaceIDs.first.map { label(live, space: $0, aliases: aliases) } ?? "?",
                to: label(live, space: sid, aliases: aliases),
                note: notes.isEmpty ? nil : notes.joined(separator: ", "),
                undo: w.spaceIDs.first.flatMap { cur in live.displayAndSpace(of: cur).map { (cd, _) in
                    WindowSnapshot(windowID: w.windowID, pid: w.pid, bundleID: w.bundleID, title: w.title,
                                   spaceID: cur, displayUUID: cd.uuid, frame: w.frame) } }))
        }
        return plan
    }
}


/// Human app names ("Visual Studio Code" rather than "VSCode"), cached.
public enum AppNames {
    private static var cache: [String: String] = [:]
    private static let lock = NSLock()

    public static func name(bundleID: String) -> String {
        lock.lock(); defer { lock.unlock() }
        if let n = cache[bundleID] { return n }
        var n = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            n = FileManager.default.displayName(atPath: url.path)
            if n.hasSuffix(".app") { n = String(n.dropLast(4)) }
        }
        cache[bundleID] = n
        return n
    }
}
