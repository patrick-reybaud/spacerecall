import Foundation
import CoreGraphics
import ColorSync

public struct SpaceInfo: Codable {
    public var id: UInt64
    public var uuid: String
    /// 0 = ordinary desktop, 4 = native fullscreen / Split View, others = system.
    public var type: Int
    /// 1-based rank among ordinary desktops of the same display; nil for non-ordinary spaces.
    public var ordinaryRank: Int?
    public var isCurrent: Bool

    public init(id: UInt64, uuid: String, type: Int, ordinaryRank: Int?, isCurrent: Bool) {
        self.id = id; self.uuid = uuid; self.type = type; self.ordinaryRank = ordinaryRank; self.isCurrent = isCurrent
    }
}

public struct DisplaySpaces: Codable {
    /// Display UUID as reported by the window server ("Main" is resolved to the main display UUID).
    public var displayUUID: String
    public var rawIdentifier: String
    public var spaces: [SpaceInfo]
    public var currentSpaceID: UInt64?

    public init(displayUUID: String, rawIdentifier: String, spaces: [SpaceInfo], currentSpaceID: UInt64?) {
        self.displayUUID = displayUUID; self.rawIdentifier = rawIdentifier; self.spaces = spaces; self.currentSpaceID = currentSpaceID
    }
}

public enum MoveMethod: String, CaseIterable {
    /// SLSMoveWindowsToManagedSpace — historical path (broken for foreign windows since 14.5).
    case managed
    /// SLSSpaceSetCompatID + SLSSetWindowListWorkspace — workaround used by yabai on 15.x.
    case compat
    /// SLSAddWindowsToSpaces + SLSRemoveWindowsFromSpaces.
    case addRemove = "addremove"
}

public enum SpacesError: Error, CustomStringConvertible {
    case unavailable(String)
    case failed(String)
    public var description: String {
        switch self {
        case .unavailable(let s): return "capability unavailable: \(s)"
        case .failed(let s): return "failed: \(s)"
        }
    }
}

public enum Spaces {
    static var sl: SkyLight { .shared }

    public static func inventory() throws -> [DisplaySpaces] {
        guard let cid = sl.connection, let copy = sl.copyManagedDisplaySpaces else {
            throw SpacesError.unavailable("SLSCopyManagedDisplaySpaces")
        }
        guard let arr = copy(cid)?.takeRetainedValue() as? [[String: Any]] else {
            throw SpacesError.failed("CopyManagedDisplaySpaces returned nil")
        }
        let mainUUID = CGDisplayCreateUUIDFromDisplayID(CGMainDisplayID())
            .map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? "Main"
        return arr.map { d in
            let raw = d["Display Identifier"] as? String ?? "?"
            let current = (d["Current Space"] as? [String: Any]).flatMap { idOf($0) }
            var rank = 0
            let spaces = (d["Spaces"] as? [[String: Any]] ?? []).map { s -> SpaceInfo in
                let type = s["type"] as? Int ?? -1
                var r: Int? = nil
                if type == 0 { rank += 1; r = rank }
                let id = idOf(s) ?? 0
                return SpaceInfo(id: id, uuid: s["uuid"] as? String ?? "", type: type, ordinaryRank: r, isCurrent: id == current)
            }
            return DisplaySpaces(displayUUID: raw == "Main" ? mainUUID : raw, rawIdentifier: raw, spaces: spaces, currentSpaceID: current)
        }
    }

    static func idOf(_ d: [String: Any]) -> UInt64? {
        if let n = d["id64"] as? NSNumber { return n.uint64Value }
        if let n = d["ManagedSpaceID"] as? NSNumber { return n.uint64Value }
        return nil
    }

    /// Spaces a window belongs to (mask 7 = all spaces incl. non-visible).
    public static func spaces(forWindow wid: CGWindowID) throws -> [UInt64] {
        guard let cid = sl.connection, let f = sl.copySpacesForWindows else {
            throw SpacesError.unavailable("SLSCopySpacesForWindows")
        }
        let list = [NSNumber(value: wid)] as CFArray
        let res = f(cid, 0x7, list)?.takeRetainedValue() as? [NSNumber] ?? []
        return res.map { $0.uint64Value }
    }

    public static func move(window wid: CGWindowID, toSpace sid: UInt64, method: MoveMethod) throws {
        guard let cid = sl.connection else { throw SpacesError.unavailable("SLSMainConnectionID") }
        let list = [NSNumber(value: wid)] as CFArray
        switch method {
        case .managed:
            guard let f = sl.moveWindowsToManagedSpace else { throw SpacesError.unavailable("SLSMoveWindowsToManagedSpace") }
            f(cid, list, sid)
        case .compat:
            guard let setCompat = sl.spaceSetCompatID, let setWS = sl.setWindowListWorkspace else {
                throw SpacesError.unavailable("SLSSpaceSetCompatID/SLSSetWindowListWorkspace")
            }
            let tag: Int32 = 0x79616265
            var w = wid
            let e1 = setCompat(cid, sid, tag)
            let e2 = setWS(cid, &w, 1, tag)
            let e3 = setCompat(cid, sid, 0)
            if e1 != .success || e2 != .success || e3 != .success {
                throw SpacesError.failed("compat errors: \(e1.rawValue) \(e2.rawValue) \(e3.rawValue)")
            }
        case .addRemove:
            guard let add = sl.addWindowsToSpaces, let rem = sl.removeWindowsFromSpaces else {
                throw SpacesError.unavailable("SLSAddWindowsToSpaces/SLSRemoveWindowsFromSpaces")
            }
            let current = try spaces(forWindow: wid).filter { $0 != sid }
            add(cid, list, [NSNumber(value: sid)] as CFArray)
            if !current.isEmpty { rem(cid, list, current.map { NSNumber(value: $0) } as CFArray) }
        }
    }
}
