import Foundation
import CryptoKit
import SpaceKit

/// Local persistence with atomic writes (~/Library/Application Support/SpaceRecall).
public final class Store {
    public let dir: URL
    public init(dir: URL? = nil) {
        self.dir = dir ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpaceRecall", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
    }

    private let enc: JSONEncoder = {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }()
    private let dec: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    public func save<T: Encodable>(_ value: T, as name: String) {
        do { try enc.encode(value).write(to: dir.appendingPathComponent(name), options: .atomic) }
        catch { Journal.shared.log("store", tr("écriture \(name) impossible : \(error)", "cannot write \(name): \(error)")) }
    }

    public func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        do { return try dec.decode(type, from: data) }
        catch { Journal.shared.log("store", tr("lecture \(name) impossible : \(error)", "cannot read \(name): \(error)")); return nil }
    }

    public func remove(_ name: String) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }

    public static let profiles = "profiles.json"
    /// Last continuous relevé of each display configuration (`Configs.key` → layout).
    public static let snapshots = "snapshots.json"
    /// Single relevé written before 0.4; read once to seed `snapshots`.
    public static let lastReliable = "last-reliable.json"
    public static let undo = "undo.json"
}

/// Local diagnostic log of transitions (~/Library/Logs/SpaceRecall/SpaceRecall.log).
/// Titles and paths are masked unless `verboseTitles` is set.
public final class Journal: @unchecked Sendable {
    public static let shared = Journal()
    public let url: URL
    public var verboseTitles = UserDefaults.standard.bool(forKey: "logTitles")
    private let queue = DispatchQueue(label: "spacerecall.journal")
    private let df: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f }()

    init() {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/SpaceRecall", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("SpaceRecall.log")
        rotateIfNeeded()
    }

    public func mask(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "∅" }
        if verboseTitles { return "«\(s)»" }
        let h = SHA256.hash(data: Data(s.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
        return "‹\(s.count)c#\(h)›"
    }

    public func log(_ category: String, _ message: String) {
        let line = "\(df.string(from: Date())) [\(category)] \(message)\n"
        queue.async { [url] in
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
        #if DEBUG
        FileHandle.standardError.write(Data(line.utf8))
        #endif
    }

    private func rotateIfNeeded() {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > 5_000_000 {
            let old = url.deletingPathExtension().appendingPathExtension("1.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
    }
}
