import AppKit
import ApplicationServices
import CoreGraphics

public struct WindowInfo: Codable {
    public var windowID: UInt32
    public var pid: Int32
    public var owner: String
    public var bundleID: String?
    public var title: String?
    public var bounds: CGRect
    public var layer: Int
    public var onScreen: Bool
    public var spaceIDs: [UInt64]
}

public enum Windows {
    public static var axTrusted: Bool { AXIsProcessTrusted() }

    public static func promptForAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// All layer-0 windows of regular apps, across every Space.
    public static func all(bundleFilter: String? = nil) -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var axTitles: [UInt32: String] = [:]
        var bundles: [Int32: String] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            bundles[app.processIdentifier] = app.bundleIdentifier
        }
        return list.compactMap { w -> WindowInfo? in
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let wid = w[kCGWindowNumber as String] as? UInt32,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let bundle = bundles[pid] else { return nil }
            if let f = bundleFilter, bundle != f { return nil }
            var r = CGRect.zero
            if let b = w[kCGWindowBounds as String] { CGRectMakeWithDictionaryRepresentation(b as! CFDictionary, &r) }
            // Skip tiny utility surfaces.
            if r.width < 80 || r.height < 60 { return nil }
            if axTitles.isEmpty, axTrusted { axTitles = axWindowTitles() }
            return WindowInfo(
                windowID: wid, pid: pid,
                owner: w[kCGWindowOwnerName as String] as? String ?? "?",
                bundleID: bundle,
                title: axTitles[wid] ?? (w[kCGWindowName as String] as? String),
                bounds: r, layer: layer,
                onScreen: (w[kCGWindowIsOnscreen as String] as? Bool) ?? false,
                spaceIDs: (try? Spaces.spaces(forWindow: wid)) ?? [])
        }
    }

    /// CGWindowID -> AX title, for every regular app. Only windows on the current Spaces are
    /// guaranteed to be exposed by AX; others may be missing (that's one thing the probe measures).
    public static func axWindowTitles() -> [UInt32: String] {
        var out: [UInt32: String] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            for (wid, el) in axWindows(pid: app.processIdentifier) {
                var t: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &t) == .success, let s = t as? String {
                    out[wid] = s
                }
            }
        }
        return out
    }

    public static func axWindows(pid: pid_t) -> [(UInt32, AXUIElement)] {
        let app = AXUIElementCreateApplication(pid)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
              let wins = v as? [AXUIElement] else { return [] }
        return wins.compactMap { el in
            var wid: CGWindowID = 0
            return _AXUIElementGetWindow(el, &wid) == .success ? (wid, el) : nil
        }
    }

    public static func axElement(for wid: CGWindowID, pid: pid_t) -> AXUIElement? {
        axWindows(pid: pid).first { $0.0 == wid }?.1
            ?? axWindowsIncludingHidden(pid: pid, maxElementID: 200_000).first { $0.0 == wid }?.1
    }

    /// Windows on non-visible Spaces are absent from kAXWindowsAttribute. They can be reached by
    /// forging remote AX tokens (pid, 0, 'coco', elementID) and probing a small ID range —
    /// the technique used by AltTab. Read-only discovery; no SIP change needed.
    public static func axWindowsIncludingHidden(pid: pid_t, maxElementID: UInt64 = 2000, wanted: Set<UInt32>? = nil) -> [(UInt32, AXUIElement)] {
        var out: [(UInt32, AXUIElement)] = []
        var remaining = wanted ?? []
        var token = Data(count: 20)
        for eid in 0..<maxElementID {
            token.withUnsafeMutableBytes { p in
                p.storeBytes(of: pid, toByteOffset: 0, as: Int32.self)
                p.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
                p.storeBytes(of: Int32(0x636f636f), toByteOffset: 8, as: Int32.self)
                p.storeBytes(of: eid, toByteOffset: 12, as: UInt64.self)
            }
            guard let el = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) == .success,
                  (role as? String) == (kAXWindowRole as String) else { continue }
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(el, &wid) == .success {
                out.append((wid, el))
                if wanted != nil { remaining.remove(wid); if remaining.isEmpty { break } }
            }
        }
        return out
    }

    public static func setFrame(_ el: AXUIElement, _ r: CGRect) -> (AXError, AXError) {
        var p = r.origin, s = r.size
        let pv = AXValueCreate(.cgPoint, &p)!, sv = AXValueCreate(.cgSize, &s)!
        let e1 = AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, pv)
        let e2 = AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sv)
        return (e1, e2)
    }
}
