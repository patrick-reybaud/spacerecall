import AppKit
import ApplicationServices
import CoreGraphics
import SpaceKit

public enum Capture {
    /// Reads displays, Spaces and every layer-0 window of regular apps (all Spaces).
    /// Titles come from cached AX elements first, so hidden windows keep their title without Screen Recording.
    public static func live(cache: AXCache, excludedBundles: Set<String> = []) throws -> LiveState {
        let displays = Displays.online()
        let spaces = try Spaces.inventory()
        var apps: [Int32: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            apps[app.processIdentifier] = app
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        cache.refreshVisible(pids: Set(apps.keys).subtracting([ownPID]))

        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return LiveState(displays: displays, spaces: spaces, windows: [])
        }
        var windows: [LiveWindow] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let wid = w[kCGWindowNumber as String] as? UInt32,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != ownPID,
                  let app = apps[pid], let bundle = app.bundleIdentifier, !excludedBundles.contains(bundle) else { continue }
            var r = CGRect.zero
            if let b = w[kCGWindowBounds as String] { CGRectMakeWithDictionaryRepresentation(b as! CFDictionary, &r) }
            if r.width < 80 || r.height < 60 { continue }
            var title: String? = nil
            if let el = cache.get(wid) {
                var t: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &t) == .success { title = t as? String }
            }
            if title == nil || title?.isEmpty == true { title = w[kCGWindowName as String] as? String }
            // Windows without a title and never seen through AX are typically helper surfaces; keep them only if AX knows them.
            windows.append(LiveWindow(windowID: wid, pid: pid, bundleID: bundle, title: title,
                                      spaceIDs: (try? Spaces.spaces(forWindow: wid)) ?? [], frame: r, appHidden: app.isHidden))
        }
        cache.prune(keeping: Set(windows.map(\.windowID)))
        return LiveState(displays: displays, spaces: spaces, windows: windows)
    }

    /// Default aliases: built-in → "MacBook"; externals left→right, with "gauche/droit" ("left/right") when two share a model.
    public static func aliases(for displays: [DisplayInfo], overrides: [String: String] = [:]) -> [String: String] {
        var out: [String: String] = [:]
        let externals = displays.filter { !$0.isBuiltin }.sorted { $0.bounds.minX < $1.bounds.minX }
        for d in displays where d.isBuiltin { out[LiveState.key(of: d)] = "MacBook" }
        let byModel = Dictionary(grouping: externals) { "\($0.vendor):\($0.model)" }
        for (_, group) in byModel {
            let base = group[0].name.replacingOccurrences(of: #" \(\d+\)$"#, with: "", options: .regularExpression)
            for (i, d) in group.enumerated() {
                let pos = group.count == 2 ? (i == 0 ? tr(" gauche", " left") : tr(" droit", " right")) : (group.count > 2 ? " \(i + 1)" : "")
                out[LiveState.key(of: d)] = base + pos
            }
        }
        for (k, v) in overrides { out[k] = v }
        return out
    }

    public static func layout(from live: LiveState, aliasOverrides: [String: String] = [:]) -> Layout {
        let aliases = aliases(for: live.displays, overrides: aliasOverrides)
        let refs = live.displays.map { d in
            DisplayRef(uuid: d.uuid, serial: d.alphanumericSerial, vendor: d.vendor, model: d.model, isBuiltin: d.isBuiltin,
                       alias: aliases[LiveState.key(of: d)] ?? d.name, bounds: d.bounds, visibleBounds: d.visibleBounds)
        }
        var records: [WindowRecord] = []
        var unlocated: [UnlocatedWindow] = []
        for w in live.windows {
            func skip(_ why: String) { unlocated.append(UnlocatedWindow(windowID: w.windowID, bundleID: w.bundleID, title: w.title, reason: why)) }
            if w.appHidden { skip(tr("application masquée", "application hidden")); continue }
            guard !w.spaceIDs.isEmpty else { skip(tr("aucun bureau (minimisée ou fenêtre auxiliaire)", "no desktop (minimised or helper window)")); continue }
            guard w.spaceIDs.count == 1, let sid = w.spaceIDs.first else { skip(tr("présente sur plusieurs bureaux", "on several desktops")); continue }
            guard let (d, s) = live.displayAndSpace(of: sid) else { skip(tr("bureau inconnu", "unknown desktop")); continue }
            guard s.type == 0, let rank = s.ordinaryRank else { skip(tr("plein écran / Split View (non pris en charge)", "full screen / Split View (not supported)")); continue }
            let count = live.spaces.first { $0.displayUUID == d.uuid }?.spaces.filter { $0.type == 0 }.count ?? 0
            let key = LiveState.key(of: d)
            let rel = CGRect(x: w.frame.minX - d.visibleBounds.minX, y: w.frame.minY - d.visibleBounds.minY,
                             width: w.frame.width, height: w.frame.height)
            records.append(WindowRecord(windowID: w.windowID, pid: w.pid, bundleID: w.bundleID, title: w.title,
                                        projectMarker: Titles.projectMarker(w.title),
                                        space: SpaceRef(id: sid, uuid: s.uuid, rank: rank, ordinaryCount: count, displayKey: key),
                                        frame: w.frame, frameInVisible: rel))
        }
        return Layout(takenAt: live.takenAt, displays: refs, windows: records, unlocated: unlocated)
    }
}
