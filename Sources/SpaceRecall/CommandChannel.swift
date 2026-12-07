import AppKit
import SpaceRecallCore

/// Local test/diagnostic channel: `srprobe app <command>` posts a distributed notification,
/// the app answers in ~/Library/Application Support/SpaceRecall/command-result.txt.
/// Commands: status · preview · save · restore · undo · pause · resume · auto-on · auto-off · ignore
enum CommandChannel {
    static let name = Notification.Name("local.spacerecall.command")

    static func install(controller: RecallController) {
        DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { note in
            guard let cmd = note.object as? String else { return }
            let store = controller.store
            func reply(_ text: String) {
                try? (text + "\n").write(to: store.dir.appendingPathComponent("command-result.txt"), atomically: true, encoding: .utf8)
            }
            func statusText() -> String {
                let s = controller.status
                return (["phase=\(controller.phase.rawValue) auto=\(controller.autoRestore) paused=\(controller.paused)", s.headline] + s.details
                        + s.problems.map { "⚠︎ \($0.label) : \($0.reason)" }).joined(separator: "\n")
            }
            Journal.shared.log("command", cmd)
            switch cmd {
            case "status": reply(statusText())
            case "preview":
                controller.preview { plan in
                    guard let plan else { reply("no source"); return }
                    var t = plan.summary
                    for m in plan.moves { t += "\nmove \(Planner.windowLabel(m.record)) : \(m.from) → \(m.to)\(m.note.map { " (\($0))" } ?? "")" }
                    for i in plan.issues { t += "\nissue \(i.label) : \(i.reason)" }
                    reply(t)
                }
            case "save":
                controller.saveLayout { p in
                    reply(p.map { p in
                        let l = p.layout
                        return "saved “\(p.name)”: \(l.windows.count) windows, \(l.unlocated.count) unlocated, displays \(l.displays.map { "\($0.alias)=\($0.key)" }.joined(separator: ", "))"
                        + l.unlocated.map { "\nunlocated \($0.bundleID) : \($0.reason)" }.joined()
                    } ?? "save failed")
                }
            case "restore": controller.restoreNow(); reply("restore started")
            case "undo": controller.undoLast(); reply("undo started")
            case "pause": controller.paused = true; reply(statusText())
            case "resume": controller.paused = false; reply(statusText())
            case "auto-on": controller.autoRestore = true; reply(statusText())
            case "auto-off": controller.autoRestore = false; reply(statusText())
            case "ignore": controller.ignoreIncident(); reply(statusText())
            case "clear": controller.clearProblems(); reply(statusText())
            default: reply("unknown command \(cmd)")
            }
        }
    }
}
