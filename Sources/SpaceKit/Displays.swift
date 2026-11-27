import AppKit
import CoreGraphics
import IOKit
import ColorSync

public struct DisplayInfo: Codable, CustomStringConvertible {
    public var displayID: UInt32
    public var uuid: String
    public var name: String
    public var vendor: UInt32
    public var model: UInt32
    public var cgSerial: UInt32
    public var alphanumericSerial: String?
    public var ioLocation: String?
    public var isBuiltin: Bool
    public var isMain: Bool
    /// Global CG coordinates (origin top-left of main display).
    public var bounds: CGRect
    /// NSScreen visibleFrame converted to CG (top-left) coordinates.
    public var visibleBounds: CGRect
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var scale: CGFloat

    public init(displayID: UInt32, uuid: String, name: String, vendor: UInt32, model: UInt32, cgSerial: UInt32,
                alphanumericSerial: String?, ioLocation: String?, isBuiltin: Bool, isMain: Bool,
                bounds: CGRect, visibleBounds: CGRect, pixelWidth: Int, pixelHeight: Int, scale: CGFloat) {
        self.displayID = displayID; self.uuid = uuid; self.name = name; self.vendor = vendor; self.model = model
        self.cgSerial = cgSerial; self.alphanumericSerial = alphanumericSerial; self.ioLocation = ioLocation
        self.isBuiltin = isBuiltin; self.isMain = isMain; self.bounds = bounds; self.visibleBounds = visibleBounds
        self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight; self.scale = scale
    }

    public var description: String {
        let serial = alphanumericSerial ?? (cgSerial != 0 ? String(cgSerial) : "—")
        return "#\(displayID) \(name) uuid=\(uuid) serial=\(serial) vendor=\(vendor) model=\(model) builtin=\(isBuiltin) main=\(isMain) bounds=\(fmt(bounds)) visible=\(fmt(visibleBounds)) px=\(pixelWidth)x\(pixelHeight)@\(scale)x"
    }
}

func fmt(_ r: CGRect) -> String {
    "(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))"
}

public enum Displays {
    typealias CreateInfoDict = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    static let coreDisplayInfo: CreateInfoDict? = {
        guard let h = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let p = dlsym(h, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        return unsafeBitCast(p, to: CreateInfoDict.self)
    }()

    public static func rawInfoDictionary(_ id: CGDirectDisplayID) -> [String: Any]? {
        coreDisplayInfo?(id)?.takeRetainedValue() as? [String: Any]
    }

    public static func online() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let screens = NSScreen.screens
        let ioSerials = ioRegistrySerialsByLocation()

        return ids.prefix(Int(count)).map { id in
            let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? "?"
            let screen = screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
            var visible = CGDisplayBounds(id)
            if let s = screen {
                let v = s.visibleFrame
                visible = CGRect(x: v.minX, y: mainHeight - v.maxY, width: v.width, height: v.height)
            }
            let mode = CGDisplayCopyDisplayMode(id)
            let info = rawInfoDictionary(id)
            let location = info?["IODisplayLocation"] as? String
            var alnum = info?["kDisplaySerialString"] as? String ?? info?["DisplaySerialString"] as? String
            if alnum == nil, let loc = location { alnum = ioSerials.first { loc.hasPrefix($0.key) || $0.key.hasPrefix(loc) }?.value }
            return DisplayInfo(
                displayID: id, uuid: uuid,
                name: screen?.localizedName ?? "display \(id)",
                vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), cgSerial: CGDisplaySerialNumber(id),
                alphanumericSerial: alnum, ioLocation: location,
                isBuiltin: CGDisplayIsBuiltin(id) != 0, isMain: CGDisplayIsMain(id) != 0,
                bounds: CGDisplayBounds(id), visibleBounds: visible,
                pixelWidth: mode?.pixelWidth ?? 0, pixelHeight: mode?.pixelHeight ?? 0,
                scale: screen?.backingScaleFactor ?? 1)
        }
    }

    /// Registry path of each framebuffer service -> AlphanumericSerialNumber from its DisplayAttributes.
    public static func ioRegistrySerialsByLocation() -> [String: String] {
        var out: [String: String] = [:]
        for cls in ["IOMobileFramebufferShim", "AppleCLCD2", "IOMobileFramebuffer"] {
            var iter: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iter) }
            while case let svc = IOIteratorNext(iter), svc != 0 {
                defer { IOObjectRelease(svc) }
                guard let attrs = IORegistryEntryCreateCFProperty(svc, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                      let prod = attrs["ProductAttributes"] as? [String: Any],
                      let serial = prod["AlphanumericSerialNumber"] as? String else { continue }
                var path = [CChar](repeating: 0, count: 512)
                if IORegistryEntryGetPath(svc, kIOServicePlane, &path) == KERN_SUCCESS {
                    out[String(cString: path)] = serial
                }
            }
        }
        return out
    }
}
