import AppKit
import ApplicationServices
import CoreGraphics
import SpaceKit

final class Locked<T>: @unchecked Sendable {
    private var v: T
    private let lock = NSLock()
    init(_ v: T) { self.v = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return v }
    func set(_ nv: T) { lock.lock(); v = nv; lock.unlock() }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}

/// Sleep / reconnection state machine. Lives on the main thread; window-server and AX work
/// runs on a serial queue so the menu never blocks.
///
///  stable ──(sleep, lock, display change, wake)──▶ incident ──(3 s stable + all profile displays)──▶
///     plan empty → stable · auto on → restoring → stable · auto off → pending (manual restore / ignore)
public final class RecallController {
    public enum Phase: String { case stable, incident, pending, restoring }

    public private(set) var phase: Phase = .stable
    public private(set) var profiles: [Profile] = []
    public var activeProfile: Profile? { profiles.first }
    public private(set) var lastReliable: Layout?
    public private(set) var preIncident: Layout?
    public private(set) var incidentStart: Date?
    public private(set) var pendingPlan: Plan?
    public private(set) var missingDisplays: [String] = []
    public private(set) var lastResult: String?
    public private(set) var lastProblems: [PlanIssue] = []
    public private(set) var undoTargets: [WindowSnapshot] = []
    public private(set) var currentDisplays: [String] = []
    public private(set) var busy: String?

    public var onChange: (() -> Void)?

    public var autoRestore: Bool {
        get { UserDefaults.standard.bool(forKey: "autoRestore") }
        set { UserDefaults.standard.set(newValue, forKey: "autoRestore"); journal.log("settings", "restauration auto = \(newValue)"); notify() }
    }
    public var paused: Bool {
        get { pausedBox.value }
        set { pausedBox.set(newValue); journal.log("settings", newValue ? "pause" : "reprise"); notify() }
    }
    public var stabilitySeconds: Double { UserDefaults.standard.object(forKey: "stabilitySeconds") as? Double ?? 3 }
    public var waitSeconds: Double { UserDefaults.standard.object(forKey: "waitSeconds") as? Double ?? 30 }
    var excludedBundles: Set<String> { Set(UserDefaults.standard.stringArray(forKey: "excludedBundles") ?? []) }
    var aliasOverrides: [String: String] { UserDefaults.standard.dictionary(forKey: "displayAliases") as? [String: String] ?? [:] }
    public var axTrusted: Bool { AXIsProcessTrusted() }

    let cache = AXCache()
    public let store: Store
    let journal = Journal.shared
    private let work = DispatchQueue(label: "spacerecall.work", qos: .userInitiated)
    private let warm = DispatchQueue(label: "spacerecall.warm", qos: .utility)
    private let generation = Locked(0)
    private let pausedBox = Locked(false)
    private var history: [Layout] = []
    private var tickTimer: Timer?
    private var checkTimer: Timer?
    private var captureInFlight = false
    private var lastPersist = Date.distantPast
    private var waitTimeoutLogged = false
    private var warmed = Set<Int32>()
    /// No relevé while the displays sleep: on wake, macOS may already be shuffling windows before any notification arrives.
    private var screensAsleep = false
    private var lastTick = Date()
    private var appNapGuard: NSObjectProtocol?
    private var lastTargets: [WindowSnapshot] = []

    public init(store: Store = Store()) {
        self.store = store
    }

    // MARK: - Lifecycle

    public func start() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        profiles = store.load([Profile].self, from: Store.profiles) ?? []
        lastReliable = store.load(Layout.self, from: Store.lastReliable)
        undoTargets = store.load([WindowSnapshot].self, from: Store.undo) ?? []
        journal.log("app", "démarrage — profils=\(profiles.count) relevé=\(lastReliable.map { "\($0.windows.count) fenêtres" } ?? "aucun") AX=\(axTrusted)")

        let ws = NSWorkspace.shared.notificationCenter
        let events: [(NSNotification.Name, String)] = [
            (NSWorkspace.willSleepNotification, "mise en veille"), (NSWorkspace.didWakeNotification, "réveil"),
            (NSWorkspace.screensDidSleepNotification, "écrans en veille"), (NSWorkspace.screensDidWakeNotification, "écrans réveillés"),
            (NSWorkspace.sessionDidResignActiveNotification, "session inactive"), (NSWorkspace.sessionDidBecomeActiveNotification, "session active"),
        ]
        for (name, label) in events { ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.topologyEvent(label) } }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.screensAsleep = true }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.screensAsleep = false }
        }
        // A menu bar app without windows gets App Nap: its timers drift by many seconds and the reference relevé goes stale.
        appNapGuard = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "Surveillance des écrans")
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screenParametersChanged()
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.topologyEvent("verrouillage") }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.topologyEvent("déverrouillage") }
        CGDisplayRegisterReconfigurationCallback({ display, flags, ctx in
            guard let ctx else { return }
            let me = Unmanaged<RecallController>.fromOpaque(ctx).takeUnretainedValue()
            let what = flags.contains(.removeFlag) ? "retrait" : flags.contains(.addFlag) ? "ajout" : flags.contains(.beginConfigurationFlag) ? "début reconfiguration" : "reconfiguration"
            DispatchQueue.main.async { me.topologyEvent("écran \(display) : \(what)") }
        }, Unmanaged.passUnretained(self).toOpaque())

        lastScreenSignature = Displays.online().map { "\($0.uuid)@\($0.bounds)" }.sorted().joined()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    private func notify() { onChange?() }

    // MARK: - Observation of the last reliable state

    /// Every 2 s while stable and the profile's displays are all present.
    private func tick() {
        // The process was suspended (sleep, or a wake whose notifications are still queued): what the window
        // server shows now may already be the scrambled state, so it must not become the reference.
        let now = Date(), gap = now.timeIntervalSince(lastTick)
        lastTick = now
        if gap > 10, phase == .stable { topologyEvent("reprise après \(Int(gap)) s de suspension"); return }
        guard phase == .stable, !captureInFlight, axTrusted, !screensAsleep else { return }
        captureInFlight = true
        let gen = generation.value
        let excluded = excludedBundles
        work.async { [cache] in
            let live = try? Capture.live(cache: cache, excludedBundles: excluded)
            DispatchQueue.main.async {
                self.captureInFlight = false
                guard let live else { return }
                self.currentDisplays = live.displays.map { d in Capture.aliases(for: live.displays, overrides: self.aliasOverrides)[LiveState.key(of: d)] ?? d.name }
                // A capture started before an incident event is discarded: it may already contain displaced windows.
                guard gen == self.generation.value, self.phase == .stable else { return }
                if let p = self.activeProfile, !p.layout.displayKeys.isSubset(of: live.displayKeys) {
                    // Configuration incomplete (e.g. a TCL deliberately unplugged): keep the 3-display state.
                    self.notify(); return
                }
                let layout = Capture.layout(from: live, aliasOverrides: self.aliasOverrides)
                self.lastReliable = layout
                self.history.append(layout)
                if self.history.count > 15 { self.history.removeFirst(self.history.count - 15) }
                if Date().timeIntervalSince(self.lastPersist) > 15 {
                    self.store.save(layout, as: Store.lastReliable); self.lastPersist = Date()
                }
                self.warmCache(live)
                self.clearResolvedProblems(live)
                self.notify()
            }
        }
    }

    /// Background remote-token scans so hidden windows are reachable instantly at restore time.
    private func warmCache(_ live: LiveState) {
        let wanted = Dictionary(grouping: live.windows.filter { cache.get($0.windowID) == nil }, by: \.pid)
        for (pid, ws) in wanted where !warmed.contains(pid) {
            warmed.insert(pid)
            let ids = Set(ws.map(\.windowID))
            warm.async { [cache, journal] in
                let dt = cache.scanHidden(pid: pid, wanted: ids)
                journal.log("cache", "pid \(pid) : \(ids.count) fenêtre(s) cachée(s) indexée(s) en \(Int(dt * 1000)) ms")
            }
        }
    }

    /// A warning goes away once its window is back on its display, or closed.
    private func clearResolvedProblems(_ live: LiveState) {
        guard !lastProblems.isEmpty else { return }
        let before = lastProblems.count
        lastProblems.removeAll { p in
            guard let wid = p.windowID else { return false }
            guard let w = live.windows.first(where: { $0.windowID == wid }) else { return true }
            guard let key = p.expectedDisplayKey, let sid = w.spaceIDs.first, let (d, _) = live.displayAndSpace(of: sid) else { return false }
            return LiveState.key(of: d) == key
        }
        if lastProblems.count != before { journal.log("avertissement", "\(before - lastProblems.count) avertissement(s) levé(s) : fenêtre revenue ou fermée") }
    }

    public func clearProblems() {
        guard !lastProblems.isEmpty else { return }
        journal.log("avertissement", "effacé(s) par l’utilisateur : \(lastProblems.count)")
        lastProblems = []; notify()
    }

    /// Brings the window into view (switches to its desktop), so the user can move it.
    public func show(_ p: PlanIssue) {
        guard let wid = p.windowID, let pid = p.pid, busy == nil else { return }
        work.async { [cache, journal] in
            if let sid = try? Spaces.spaces(forWindow: wid).first {
                do { _ = try SpaceSwitcher.switchTo(space: sid) } catch { journal.log("show", "bureau non affiché : \(error)") }
            }
            if let el = cache.get(wid) ?? Windows.axElement(for: wid, pid: pid) {
                AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(el, kAXRaiseAction as CFString)
            }
            DispatchQueue.main.async { NSRunningApplication(processIdentifier: pid)?.activate() }
        }
    }

    // MARK: - Incident detection

    private var lastScreenSignature = ""
    private func screenParametersChanged() {
        // This notification also fires for Dock / menu-bar changes; only a topology change is an incident.
        let sig = Displays.online().map { "\($0.uuid)@\($0.bounds)" }.sorted().joined()
        if sig != lastScreenSignature { lastScreenSignature = sig; topologyEvent("paramètres d’écran") }
    }

    func topologyEvent(_ reason: String) {
        generation.mutate { $0 += 1 }
        let now = Date()
        if phase == .stable {
            // Last complete relevé taken strictly before the incident.
            preIncident = history.last(where: { $0.takenAt < now.addingTimeInterval(-0.2) }) ?? lastReliable
            incidentStart = now
            waitTimeoutLogged = false
            phase = .incident
            journal.log("incident", "\(reason) — relevé de référence : \(preIncident.map { "\($0.windows.count) fenêtres, \($0.takenAt)" } ?? "aucun")")
        } else {
            journal.log("event", reason)
            if phase == .pending { phase = .incident; pendingPlan = nil }
        }
        scheduleCheck(after: stabilitySeconds)
        notify()
    }

    private func scheduleCheck(after s: Double) {
        checkTimer?.invalidate()
        checkTimer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in self?.runCheck() }
    }

    private func runCheck() {
        guard phase == .incident else { return }
        if captureInFlight || busy != nil { scheduleCheck(after: 1); return }
        let gen = generation.value
        let excluded = excludedBundles
        work.async { [cache] in
            let live = try? Capture.live(cache: cache, excludedBundles: excluded)
            DispatchQueue.main.async { self.evaluate(live, gen: gen) }
        }
    }

    private func evaluate(_ live: LiveState?, gen: Int) {
        guard phase == .incident, gen == generation.value else { return }  // newer events: another check is armed
        guard let live else { scheduleCheck(after: 2); return }
        guard let pre = preIncident else { journal.log("incident", "aucun relevé antérieur — rien à restaurer"); endIncident(); return }
        let plan = Planner.plan(pre, live: live, mode: .incident, exclude: excludedBundles)
        missingDisplays = plan.missingDisplays
        if !missingDisplays.isEmpty {
            // Keep the full layout and wait: the next display event re-arms the check.
            if let t = incidentStart, Date().timeIntervalSince(t) > waitSeconds, !waitTimeoutLogged {
                waitTimeoutLogged = true
                journal.log("incident", "attente dépassée (\(Int(waitSeconds)) s) — écrans absents : \(missingDisplays.joined(separator: ", ")). Vérification relancée au retour de l’écran.")
            }
            notify(); return
        }
        journal.log("plan", "après stabilisation : \(plan.summary)")
        if plan.isEmpty {
            journal.log("incident", "configuration rétablie, aucune fenêtre déplacée")
            endIncident(); return
        }
        if autoRestore && !paused && axTrusted {
            execute(plan, source: "auto")
        } else {
            phase = .pending; pendingPlan = plan
            journal.log("incident", "\(plan.moves.count) fenêtre(s) à replacer — restauration manuelle attendue")
            notify()
        }
    }

    private func endIncident() {
        phase = .stable; preIncident = nil; incidentStart = nil; pendingPlan = nil; missingDisplays = []
        checkTimer?.invalidate()
        notify()
        tick()
    }

    /// Accept the current arrangement as the new reference.
    public func ignoreIncident() {
        journal.log("incident", "ignoré par l’utilisateur")
        endIncident()
    }

    // MARK: - Actions

    /// Manual replay: the pre-incident relevé if an incident is open, else the saved profile. Corrects geometry too.
    public func restoreNow() {
        guard busy == nil, phase != .restoring else { return }
        guard let source = preIncident ?? activeProfile?.layout else { lastResult = "Aucun profil enregistré"; notify(); return }
        computePlan(source, mode: .full) { plan in
            guard let plan else { return }
            if plan.isEmpty {
                self.lastResult = "\(Self.time()) — \(plan.summary)"
                self.lastProblems = plan.issues
                if self.phase != .stable { self.endIncident() } else { self.notify() }
            } else {
                self.execute(plan, source: "manuelle")
            }
        }
    }

    public func preview(_ done: @escaping (Plan?) -> Void) {
        guard let source = preIncident ?? activeProfile?.layout else { done(nil); return }
        computePlan(source, mode: .full, done)
    }

    private func computePlan(_ layout: Layout, mode: PlanMode, _ done: @escaping (Plan?) -> Void) {
        busy = "Analyse…"; notify()
        let excluded = excludedBundles
        work.async { [cache] in
            let live = try? Capture.live(cache: cache, excludedBundles: excluded)
            let plan = live.map { Planner.plan(layout, live: $0, mode: mode, exclude: excluded) }
            DispatchQueue.main.async { self.busy = nil; self.notify(); done(plan) }
        }
    }

    public func saveLayout(_ done: @escaping (Layout?) -> Void) {
        guard busy == nil else { done(nil); return }
        busy = "Enregistrement…"; notify()
        let excluded = excludedBundles
        let overrides = aliasOverrides
        work.async { [cache, journal] in
            guard var live = try? Capture.live(cache: cache, excludedBundles: excluded) else {
                DispatchQueue.main.async { self.busy = nil; self.notify(); done(nil) }; return
            }
            // Reach windows on hidden desktops so their titles are recorded.
            for (pid, ws) in Dictionary(grouping: live.windows.filter { cache.get($0.windowID) == nil }, by: \.pid) {
                let dt = cache.scanHidden(pid: pid, wanted: Set(ws.map(\.windowID)))
                journal.log("save", "balayage AX pid \(pid) : \(Int(dt * 1000)) ms")
            }
            live = (try? Capture.live(cache: cache, excludedBundles: excluded)) ?? live
            let layout = Capture.layout(from: live, aliasOverrides: overrides)
            DispatchQueue.main.async {
                let profile = Profile(name: "Disposition principale", layout: layout)
                if self.profiles.isEmpty { self.profiles = [profile] } else { self.profiles[0] = profile }
                self.store.save(self.profiles, as: Store.profiles)
                self.lastReliable = layout
                self.history.append(layout)
                self.store.save(layout, as: Store.lastReliable)
                self.lastProblems = []  // the current arrangement is now the reference
                journal.log("save", "profil enregistré : \(layout.windows.count) fenêtres, \(layout.unlocated.count) non localisées, écrans \(layout.displays.map(\.alias).joined(separator: ", "))")
                for u in layout.unlocated { journal.log("save", "  non localisée \(u.bundleID) \(journal.mask(u.title)) : \(u.reason)") }
                self.busy = nil
                self.notify()
                done(layout)
            }
        }
    }

    public func undoLast() {
        guard busy == nil, phase != .restoring, !undoTargets.isEmpty else { return }
        let targets = undoTargets
        run(targets: targets, labels: [:], source: "annulation", issues: [], clearUndo: true)
    }

    private func execute(_ plan: Plan, source: String) {
        undoTargets = plan.moves.compactMap(\.undo)
        store.save(undoTargets, as: Store.undo)
        for m in plan.moves {
            journal.log("plan", "\(journal.mask(m.record.projectMarker ?? m.record.title)) : \(m.from) → \(m.to)\(m.note.map { " (\($0))" } ?? "")")
        }
        let labels = Dictionary(uniqueKeysWithValues: plan.moves.map { ($0.target.windowID, Planner.windowLabel($0.record)) })
        run(targets: plan.moves.map(\.target), labels: labels, source: source, issues: plan.issues, clearUndo: false)
    }

    private func run(targets: [WindowSnapshot], labels: [UInt32: String], source: String, issues: [PlanIssue], clearUndo: Bool) {
        let resumePhase = phase
        lastTargets = targets
        phase = .restoring; busy = "Restauration…"; notify()
        let gen = generation.value
        journal.log("restore", "début (\(source)) : \(targets.count) fenêtre(s)")
        work.async { [cache, journal, generation, pausedBox] in
            let results: [PlacementResult]
            do {
                results = try Placement.apply(targets, cache: cache, shouldContinue: {
                    if generation.value != gen { return "configuration des écrans modifiée" }
                    if pausedBox.value && source == "auto" { return "mise en pause" }
                    return nil
                }, log: { journal.log("restore", $0) })
            } catch {
                results = targets.map { PlacementResult(windowID: $0.windowID, status: .failed, reason: "\(error)") }
            }
            DispatchQueue.main.async {
                self.finish(results, labels: labels, source: source, issues: issues, interrupted: generation.value != gen,
                            resumePhase: resumePhase, clearUndo: clearUndo)
            }
        }
    }

    private func finish(_ results: [PlacementResult], labels: [UInt32: String], source: String, issues: [PlanIssue],
                        interrupted: Bool, resumePhase: Phase, clearUndo: Bool) {
        busy = nil
        let ok = results.filter { $0.status == .verified || $0.status == .alreadyInPlace }.count
        let pids = Dictionary(lastTargets.map { ($0.windowID, $0.pid) }, uniquingKeysWith: { a, _ in a })
        var problems = results.filter { $0.status == .failed || $0.status == .skipped }
            .map { PlanIssue(label: labels[$0.windowID] ?? "Fenêtre", reason: $0.reason.isEmpty ? "non vérifiée" : $0.reason, windowID: $0.windowID, pid: pids[$0.windowID]) }
        problems += issues
        for r in results { journal.log("result", "\(labels[r.windowID].map { journal.mask($0) } ?? "#\(r.windowID)") \(r)") }
        lastResult = "\(Self.time()) — \(source) : \(ok)/\(results.count) vérifiée\(ok > 1 ? "s" : "")"
        lastProblems = problems
        if clearUndo { undoTargets = []; store.remove(Store.undo) }
        journal.log("restore", "fin (\(source)) : \(ok)/\(results.count) vérifiées, \(problems.count) problème(s)\(interrupted ? ", interrompue" : "")")

        if interrupted {
            // Topology changed mid-plan: targets are resolved again after the next stabilisation.
            phase = .incident; scheduleCheck(after: stabilitySeconds)
            if preIncident == nil { preIncident = lastReliable }
            notify(); return
        }
        if resumePhase == .stable && source == "annulation" { phase = .stable; notify(); return }
        endIncident()
    }

    static func time() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: Date())
    }

    // MARK: - Status for the menu

    public struct Status {
        public var headline: String
        public var details: [String]
        public var attention: Bool
        public var problems: [PlanIssue]
    }

    public var status: Status {
        var details: [String] = []
        var attention = false
        let headline: String
        if !axTrusted {
            headline = "Autorisation Accessibilité requise"; attention = true
        } else if let b = busy {
            headline = b
        } else {
            switch phase {
            case .restoring: headline = "Restauration en cours…"
            case .incident:
                if missingDisplays.isEmpty { headline = "Stabilisation des écrans…" }
                else { headline = "En attente : \(missingDisplays.joined(separator: ", ")) absent"; attention = true }
            case .pending:
                let n = pendingPlan?.moves.count ?? 0
                headline = "\(n) fenêtre\(n > 1 ? "s" : "") à replacer"; attention = true
            case .stable:
                headline = paused ? "Automatisme en pause" : (autoRestore ? "Surveillance active" : "Surveillance active · restauration manuelle")
            }
        }
        if let p = activeProfile {
            details.append("Profil : \(p.layout.windows.count) fenêtres · \(p.layout.displays.map(\.alias).joined(separator: ", "))")
        } else {
            details.append("Aucun profil enregistré")
        }
        if !currentDisplays.isEmpty { details.append("Écrans présents : \(currentDisplays.joined(separator: ", "))") }
        if let r = lastResult { details.append("Dernière restauration : \(r)") }
        if !lastProblems.isEmpty { attention = true }
        return Status(headline: headline, details: details, attention: attention, problems: lastProblems)
    }
}
