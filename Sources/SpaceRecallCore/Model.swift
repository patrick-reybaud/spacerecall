import Foundation
import CoreGraphics
import SpaceKit

/// Stable reference to a physical display.
public struct DisplayRef: Codable, Hashable {
    public var uuid: String
    /// Alphanumeric EDID serial (distinguishes the two identical TCLs); nil for the built-in panel.
    public var serial: String?
    public var vendor: UInt32
    public var model: UInt32
    public var isBuiltin: Bool
    public var alias: String
    public var bounds: CGRect
    public var visibleBounds: CGRect

    /// Identity key: the serial when the display has one, else the window-server UUID.
    public var key: String { serial.map { "sn:\($0)" } ?? "uuid:\(uuid)" }

    public init(uuid: String, serial: String?, vendor: UInt32, model: UInt32, isBuiltin: Bool, alias: String, bounds: CGRect, visibleBounds: CGRect) {
        self.uuid = uuid; self.serial = serial; self.vendor = vendor; self.model = model
        self.isBuiltin = isBuiltin; self.alias = alias; self.bounds = bounds; self.visibleBounds = visibleBounds
    }
}

/// Reference to an ordinary Mission Control desktop.
public struct SpaceRef: Codable, Hashable {
    public var id: UInt64
    public var uuid: String
    /// 1-based rank among ordinary desktops of its display.
    public var rank: Int
    /// Number of ordinary desktops on that display when recorded (validates rank fallback).
    public var ordinaryCount: Int
    public var displayKey: String

    public init(id: UInt64, uuid: String, rank: Int, ordinaryCount: Int, displayKey: String) {
        self.id = id; self.uuid = uuid; self.rank = rank; self.ordinaryCount = ordinaryCount; self.displayKey = displayKey
    }
}

public struct WindowRecord: Codable {
    public var windowID: UInt32
    public var pid: Int32
    public var bundleID: String
    public var title: String?
    /// Stable part of the title (e.g. VS Code workspace after the last " — ").
    public var projectMarker: String?
    public var space: SpaceRef
    /// Absolute frame (CG global coordinates, top-left origin).
    public var frame: CGRect
    /// Frame relative to the display's visible area origin.
    public var frameInVisible: CGRect

    public init(windowID: UInt32, pid: Int32, bundleID: String, title: String?, projectMarker: String?, space: SpaceRef, frame: CGRect, frameInVisible: CGRect) {
        self.windowID = windowID; self.pid = pid; self.bundleID = bundleID; self.title = title
        self.projectMarker = projectMarker; self.space = space; self.frame = frame; self.frameInVisible = frameInVisible
    }
}

public struct UnlocatedWindow: Codable {
    public var windowID: UInt32
    public var bundleID: String
    public var title: String?
    public var reason: String
}

/// A full relevé: displays, every locatable window, and what could not be located.
public struct Layout: Codable {
    public var takenAt: Date
    public var displays: [DisplayRef]
    public var windows: [WindowRecord]
    public var unlocated: [UnlocatedWindow]

    public var displayKeys: Set<String> { Set(displays.map(\.key)) }
    public func display(_ key: String) -> DisplayRef? { displays.first { $0.key == key } }

    public init(takenAt: Date, displays: [DisplayRef], windows: [WindowRecord], unlocated: [UnlocatedWindow]) {
        self.takenAt = takenAt; self.displays = displays; self.windows = windows; self.unlocated = unlocated
    }
}

/// A named layout. It belongs to the set of displays it was saved with: it is only offered, and only
/// restored, when exactly those displays are connected.
public struct Profile: Codable, Identifiable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var layout: Layout
    /// Last save or recall. Absent from files written before 0.4.
    public var lastUsed: Date?
    public var usedAt: Date { lastUsed ?? createdAt }
    public var displayKeys: Set<String> { layout.displayKeys }
    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(), layout: Layout, lastUsed: Date? = nil) {
        self.id = id; self.name = name; self.createdAt = createdAt; self.layout = layout; self.lastUsed = lastUsed
    }
}

/// A display configuration is the set of connected displays. Each one has its own continuous relevé and
/// its own named profiles, so the laptop alone and the laptop with its monitors never overwrite each other.
public enum Configs {
    /// Stable identifier of a set of displays.
    public static func key(_ displayKeys: Set<String>) -> String { displayKeys.sorted().joined(separator: "|") }

    /// The profile in use for these displays: the one saved or recalled last among those made for exactly this set.
    public static func activeProfile(in profiles: [Profile], for displayKeys: Set<String>) -> Profile? {
        profiles.filter { $0.displayKeys == displayKeys }.max { $0.usedAt < $1.usedAt }
    }

    /// "1 écran", "3 écrans"; then "3 écrans (2)" when the name is taken.
    public static func defaultName(displayCount n: Int, taken: [String]) -> String {
        let base = tr("\(n) écran\(n > 1 ? "s" : "")", "\(n) display\(n == 1 ? "" : "s")")
        return unique(base, taken: taken)
    }

    public static func unique(_ name: String, taken: [String]) -> String {
        guard taken.contains(name) else { return name }
        var i = 2
        while taken.contains("\(name) (\(i))") { i += 1 }
        return "\(name) (\(i))"
    }

    public enum Decision: Equatable {
        /// Same displays as before the incident: put back what moved.
        case sameConfig
        /// Displays are missing and may still be waking up. `seconds` is nil while the displays sleep:
        /// the next display event runs the check again.
        case wait(missing: [String], seconds: Double?)
        /// The set of displays changed for good: switch to the relevé and profiles of the present one.
        case switchConfig
    }

    /// What to do once the displays have been stable for a moment after an incident.
    /// A display that is added switches at once; a display that goes away only after `switchDelay` seconds
    /// without any display event, because external monitors come back one by one after a wake.
    public static func decide(pre: Layout?, liveKeys: Set<String>, sinceLastEvent: Double, switchDelay: Double, displaysAsleep: Bool) -> Decision {
        guard let pre else { return .switchConfig }
        if pre.displayKeys == liveKeys { return .sameConfig }
        let missing = pre.displays.filter { !liveKeys.contains($0.key) }.map(\.alias)
        if missing.isEmpty { return .switchConfig }
        if displaysAsleep { return .wait(missing: missing, seconds: nil) }
        if sinceLastEvent < switchDelay { return .wait(missing: missing, seconds: switchDelay - sinceLastEvent) }
        return .switchConfig
    }
}

/// Live window as seen right now.
public struct LiveWindow {
    public var windowID: UInt32
    public var pid: Int32
    public var bundleID: String
    public var title: String?
    public var spaceIDs: [UInt64]
    public var frame: CGRect
    public var appHidden: Bool
    public init(windowID: UInt32, pid: Int32, bundleID: String, title: String?, spaceIDs: [UInt64], frame: CGRect, appHidden: Bool = false) {
        self.windowID = windowID; self.pid = pid; self.bundleID = bundleID; self.title = title
        self.spaceIDs = spaceIDs; self.frame = frame; self.appHidden = appHidden
    }
}

/// Everything the planner needs about the present, so planning stays a pure function.
public struct LiveState {
    public var takenAt: Date
    public var displays: [DisplayInfo]
    public var spaces: [DisplaySpaces]
    public var windows: [LiveWindow]
    public init(takenAt: Date = Date(), displays: [DisplayInfo], spaces: [DisplaySpaces], windows: [LiveWindow]) {
        self.takenAt = takenAt; self.displays = displays; self.spaces = spaces; self.windows = windows
    }

    public static func key(of d: DisplayInfo) -> String { d.alphanumericSerial.map { "sn:\($0)" } ?? "uuid:\(d.uuid)" }
    public var displayKeys: Set<String> { Set(displays.map(Self.key)) }

    /// Display key + topology, used to detect changes and stability.
    public var topologySignature: String {
        displays.map { "\(Self.key(of: $0))@\(Int($0.bounds.minX)),\(Int($0.bounds.minY)),\(Int($0.bounds.width))x\(Int($0.bounds.height))" }
            .sorted().joined(separator: "|")
    }

    public func displayAndSpace(of sid: UInt64) -> (DisplayInfo, SpaceInfo)? {
        for ds in spaces {
            if let s = ds.spaces.first(where: { $0.id == sid }), let d = displays.first(where: { $0.uuid == ds.displayUUID }) { return (d, s) }
        }
        return nil
    }
}

public enum Titles {
    /// "file.swift — Workspace_Gamma" → "Workspace_Gamma". VS Code's default `window.title` ends with the workspace.
    public static func projectMarker(_ title: String?) -> String? {
        guard let t = title, let r = t.range(of: " — ", options: .backwards) else { return nil }
        let m = t[r.upperBound...].trimmingCharacters(in: .whitespaces)
        return m.isEmpty ? nil : m
    }
}
