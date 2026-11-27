import Foundation
import CoreGraphics

/// Runtime-resolved private SkyLight (CGS/SLS) entry points.
/// Every symbol is optional: a missing one means the capability is reported as unavailable,
/// never a crash. Signatures follow those used by yabai / Hammerspoon.
public final class SkyLight {
    public typealias CID = Int32

    typealias MainConnectionID = @convention(c) () -> CID
    typealias CopyManagedDisplaySpaces = @convention(c) (CID) -> Unmanaged<CFArray>?
    typealias CopySpacesForWindows = @convention(c) (CID, Int32, CFArray) -> Unmanaged<CFArray>?
    typealias MoveWindowsToManagedSpace = @convention(c) (CID, CFArray, UInt64) -> Void
    typealias AddRemoveWindowsSpaces = @convention(c) (CID, CFArray, CFArray) -> Void
    typealias SpaceSetCompatID = @convention(c) (CID, UInt64, Int32) -> CGError
    typealias SetWindowListWorkspace = @convention(c) (CID, UnsafePointer<UInt32>, Int32, Int32) -> CGError
    typealias GetActiveSpace = @convention(c) (CID) -> UInt64
    typealias ManagedDisplayGetCurrentSpace = @convention(c) (CID, CFString) -> UInt64
    typealias SpaceGetType = @convention(c) (CID, UInt64) -> Int32

    public static let shared = SkyLight()

    private let handle: UnsafeMutableRawPointer?
    public private(set) var resolved: [String: Bool] = [:]

    let mainConnectionID: MainConnectionID?
    let copyManagedDisplaySpaces: CopyManagedDisplaySpaces?
    let copySpacesForWindows: CopySpacesForWindows?
    let moveWindowsToManagedSpace: MoveWindowsToManagedSpace?
    let addWindowsToSpaces: AddRemoveWindowsSpaces?
    let removeWindowsFromSpaces: AddRemoveWindowsSpaces?
    let spaceSetCompatID: SpaceSetCompatID?
    let setWindowListWorkspace: SetWindowListWorkspace?
    let getActiveSpace: GetActiveSpace?
    let managedDisplayGetCurrentSpace: ManagedDisplayGetCurrentSpace?
    let spaceGetType: SpaceGetType?

    private init() {
        let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        handle = lib
        var res: [String: Bool] = [:]
        func load<T>(_ names: [String], as: T.Type) -> T? {
            for n in names {
                if let h = lib, let p = dlsym(h, n) {
                    res[names[0]] = true
                    return unsafeBitCast(p, to: T.self)
                }
            }
            res[names[0]] = false
            return nil
        }
        mainConnectionID = load(["SLSMainConnectionID", "CGSMainConnectionID"], as: MainConnectionID.self)
        copyManagedDisplaySpaces = load(["SLSCopyManagedDisplaySpaces", "CGSCopyManagedDisplaySpaces"], as: CopyManagedDisplaySpaces.self)
        copySpacesForWindows = load(["SLSCopySpacesForWindows", "CGSCopySpacesForWindows"], as: CopySpacesForWindows.self)
        moveWindowsToManagedSpace = load(["SLSMoveWindowsToManagedSpace", "CGSMoveWindowsToManagedSpace"], as: MoveWindowsToManagedSpace.self)
        addWindowsToSpaces = load(["SLSAddWindowsToSpaces", "CGSAddWindowsToSpaces"], as: AddRemoveWindowsSpaces.self)
        removeWindowsFromSpaces = load(["SLSRemoveWindowsFromSpaces", "CGSRemoveWindowsFromSpaces"], as: AddRemoveWindowsSpaces.self)
        spaceSetCompatID = load(["SLSSpaceSetCompatID"], as: SpaceSetCompatID.self)
        setWindowListWorkspace = load(["SLSSetWindowListWorkspace"], as: SetWindowListWorkspace.self)
        getActiveSpace = load(["SLSGetActiveSpace", "CGSGetActiveSpace"], as: GetActiveSpace.self)
        managedDisplayGetCurrentSpace = load(["SLSManagedDisplayGetCurrentSpace", "CGSManagedDisplayGetCurrentSpace"], as: ManagedDisplayGetCurrentSpace.self)
        spaceGetType = load(["SLSSpaceGetType", "CGSSpaceGetType"], as: SpaceGetType.self)
        resolved = res
    }

    public var connection: CID? { mainConnectionID?() }
}

/// `_AXUIElementGetWindow` is exported by HIServices; it maps an AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("_AXUIElementCreateWithRemoteToken")
func _AXUIElementCreateWithRemoteToken(_ token: CFData) -> Unmanaged<AXUIElement>?

import ApplicationServices
