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

public struct Profile: Codable, Identifiable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var layout: Layout
    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(), layout: Layout) {
        self.id = id; self.name = name; self.createdAt = createdAt; self.layout = layout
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
