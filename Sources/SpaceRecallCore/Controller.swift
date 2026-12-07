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
///  stable ──(sleep, lock, display change, wake)──▶ incident ──(3 s stable)──▶
///     plan empty → stable · auto on → restoring → stable · auto off → pending (manual restore / ignore)
///
/// Each set of connected displays is a configuration with its own continuous relevé and its own named
/// profiles. When the displays come back as they were, the pre-incident relevé is restored. When the set
/// changed for good (a monitor unplugged or added), the relevé of the new configuration takes over.
public final class RecallController {
    public enum Phase: String { case stable, incident, pending, restoring }

    /// What started a restore; `label` is what the menu and the log show.
    enum Source {
        case auto, manual, undo
        var label: String {
            switch self {
            case .auto: return "auto"
            case .manual: return tr("manuelle", "manual")
            case .undo: return tr("annulation", "undo")
            }
        }
    }

    public private(set) var phase: Phase = .stable
    public private(set) var profiles: [Profile] = []
    /// Keys of the displays of the configuration in use.
    public private(set) var currentKeys: Set<String> = []
    /// The profile that "Save Layout" updates and "Restore Now" replays: the last one used for the present displays.
    public var activeProfile: Profile? { Configs.activeProfile(in: profiles, for: currentKeys) }
    /// Latest relevé of the configuration in use.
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
        set { UserDefaults.standard.set(newValue, forKey: "autoRestore"); journal.log("settings", tr("restauration auto = \(newValue)", "auto restore = \(newValue)")); notify() }
    }
    public var paused: Bool {
        get { pausedBox.value }
        set { pausedBox.set(newValue); journal.log("settings", newValue ? "pause" : tr("reprise", "resume")); notify() }
    }
    public var stabilitySeconds: Double { UserDefaults.standard.object(forKey: "stabilitySeconds") as? Double ?? 3 }
    /// How long a display may stay away, with no display event, before the remaining displays count as a new configuration.
    public var waitSeconds: Double { UserDefaults.standard.object(forKey: "waitSeconds") as? Double ?? 20 }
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
    /// Latest relevé of every configuration seen, by `Configs.key`.
    private var snapshots: [String: Layout] = [:]
    private var lastEventAt = Date.distantPast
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
        snapshots = store.load([String: Layout].self, from: Store.snapshots) ?? [:]
        if snapshots.isEmpty, let old = store.load(Layout.self, from: Store.lastReliable) { snapshots[Configs.key(old.displayKeys)] = old }
        currentKeys = Set(Displays.online().map(LiveState.key))
        lastReliable = snapshots[Configs.key(currentKeys)]
        undoTargets = store.load([WindowSnapshot].self, from: Store.undo) ?? []
        journal.log("app", tr("démarrage — profils=\(profiles.count) relevé=\(lastReliable.map { "\($0.windows.count) fenêtres" } ?? "aucun") AX=\(axTrusted)",
                               "start — profiles=\(profiles.count) snapshot=\(lastReliable.map { "\($0.windows.count) windows" } ?? "none") AX=\(axTrusted)"))

        let ws = NSWorkspace.shared.notificationCenter
        let events: [(NSNotification.Name, String)] = [
            (NSWorkspace.willSleepNotification, tr("mise en veille", "sleep")), (NSWorkspace.didWakeNotification, tr("réveil", "wake")),
            (NSWorkspace.screensDidSleepNotification, tr("écrans en veille", "displays asleep")), (NSWorkspace.screensDidWakeNotification, tr("écrans réveillés", "displays awake")),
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
        appNapGuard = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: tr("Surveillance des écrans", "Watching displays"))
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screenParametersChanged()
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.topologyEvent(tr("verrouillage", "lock")) }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.topologyEvent(tr("déverrouillage", "unlock")) }
        CGDisplayRegisterReconfigurationCallback({ display, flags, ctx in
            guard let ctx else { return }
            let me = Unmanaged<RecallController>.fromOpaque(ctx).takeUnretainedValue()
            let what = flags.contains(.removeFlag) ? tr("retrait", "removed") : flags.contains(.addFlag) ? tr("ajout", "added")
                : flags.contains(.beginConfigurationFlag) ? tr("début reconfiguration", "reconfiguration started") : "reconfiguration"
            DispatchQueue.main.async { me.topologyEvent(tr("écran \(display) : \(what)", "display \(display): \(what)")) }
        }, Unmanaged.passUnretained(self).toOpaque())

        lastScreenSignature = Displays.online().map { "\($0.uuid)@\($0.bounds)" }.sorted().joined()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    private func notify() { onChange?() }

    // MARK: - Observation of the last reliable state

    /// Every 2 s while stable: the relevé of the configuration in use.
    private func tick() {
        // The process was suspended (sleep, or a wake whose notifications are still queued): what the window
        // server shows now may already be the scrambled state, so it must not become the reference.
        let now = Date(), gap = now.timeIntervalSince(lastTick)
        lastTick = now
        if gap > 10, phase == .stable { topologyEvent(tr("reprise après \(Int(gap)) s de suspension", "resumed after \(Int(gap)) s suspended")); return }
        guard phase == .stable, !captureInFlight, axTrusted, !screensAsleep else { return }
        captureInFlight = true
        let gen = generation.value
        let excluded = excludedBundles
        work.async { [cache] in
            let live = try? Capture.live(cache: cache, excludedBundles: excluded)
            DispatchQueue.main.async {
                self.captureInFlight = false
                guard let live else { return }
                self.currentDisplays = self.aliases(of: live)
                // A capture started before an incident event is discarded: it may already contain displaced windows.
                guard gen == self.generation.value, self.phase == .stable else { return }
                if live.displayKeys != self.currentKeys { self.setConfig(live.displayKeys) }
                self.remember(Capture.layout(from: live, aliasOverrides: self.aliasOverrides))
                if Date().timeIntervalSince(self.lastPersist) > 15 { self.persistSnapshots() }
                self.warmCache(live)
                self.clearResolvedProblems(live)
                self.notify()
            }
        }
    }

    /// Makes a set of displays the configuration in use. Its relevé history starts over.
    private func setConfig(_ keys: Set<String>) {
        currentKeys = keys
        history.removeAll()
        lastReliable = snapshots[Configs.key(keys)]
    }

    /// Records a relevé of the configuration in use.
    private func remember(_ layout: Layout) {
        lastReliable = layout
        snapshots[Configs.key(layout.displayKeys)] = layout
        history.append(layout)
        if history.count > 15 { history.removeFirst(history.count - 15) }
    }

    private func persistSnapshots() {
        // Configurations seen only in passing (one monitor of two while plugging in) are not worth keeping forever.
        if snapshots.count > 8 {
            for (key, _) in snapshots.sorted(by: { $0.value.takenAt > $1.value.takenAt }).dropFirst(8) { snapshots[key] = nil }
        }
        store.save(snapshots, as: Store.snapshots)
        lastPersist = Date()
    }

    private func aliases(of live: LiveState) -> [String] {
        let names = Capture.aliases(for: live.displays, overrides: aliasOverrides)
        return live.displays.map { names[LiveState.key(of: $0)] ?? $0.name }
    }

    /// Background remote-token scans so hidden windows are reachable instantly at restore time.
    private func warmCache(_ live: LiveState) {
        let wanted = Dictionary(grouping: live.windows.filter { cache.get($0.windowID) == nil }, by: \.pid)
        for (pid, ws) in wanted where !warmed.contains(pid) {
            warmed.insert(pid)
            let ids = Set(ws.map(\.windowID))
            warm.async { [cache, journal] in
                let dt = cache.scanHidden(pid: pid, wanted: ids)
                journal.log("cache", tr("pid \(pid) : \(ids.count) fenêtre(s) cachée(s) indexée(s) en \(Int(dt * 1000)) ms",
                                    "pid \(pid): \(ids.count) hidden window(s) indexed in \(Int(dt * 1000)) ms"))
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
        if lastProblems.count != before { journal.log("warning", tr("\(before - lastProblems.count) avertissement(s) levé(s) : fenêtre revenue ou fermée",
                                      "\(before - lastProblems.count) warning(s) cleared: window back or closed")) }
    }

    public func clearProblems() {
        guard !lastProblems.isEmpty else { return }
        journal.log("warning", tr("effacé(s) par l’utilisateur : \(lastProblems.count)", "cleared by the user: \(lastProblems.count)"))
        lastProblems = []; notify()
    }

    /// Brings the window into view (switches to its desktop), so the user can move it.
    public func show(_ p: PlanIssue) {
        guard let wid = p.windowID, let pid = p.pid, busy == nil else { return }
        work.async { [cache, journal] in
            if let sid = try? Spaces.spaces(forWindow: wid).first {
                do { _ = try SpaceSwitcher.switchTo(space: sid) } catch { journal.log("show", tr("bureau non affiché : \(error)", "desktop not shown: \(error)")) }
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
        if sig != lastScreenSignature { lastScreenSignature = sig; topologyEvent(tr("paramètres d’écran", "display parameters")) }
    }

    func topologyEvent(_ reason: String) {
        generation.mutate { $0 += 1 }
        let now = Date()
        lastEventAt = now
        if phase == .stable {
            // Last complete relevé taken strictly before the incident.
            preIncident = history.last(where: { $0.takenAt < now.addingTimeInterval(-0.2) }) ?? lastReliable
            incidentStart = now
            waitTimeoutLogged = false
            phase = .incident
            journal.log("incident", tr("\(reason) — relevé de référence : \(preIncident.map { "\($0.windows.count) fenêtres, \($0.takenAt)" } ?? "aucun")",
                                    "\(reason) — reference snapshot: \(preIncident.map { "\($0.windows.count) windows, \($0.takenAt)" } ?? "none")"))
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
        switch Configs.decide(pre: preIncident, liveKeys: live.displayKeys, sinceLastEvent: Date().timeIntervalSince(lastEventAt),
                              switchDelay: waitSeconds, displaysAsleep: screensAsleep) {
        case .sameConfig: break
        case .wait(let missing, let seconds):
            // The displays may still be waking up: keep the full layout as the reference for now.
            missingDisplays = missing
            if !waitTimeoutLogged {
                waitTimeoutLogged = true
                journal.log("incident", tr("écrans absents : \(missing.joined(separator: ", ")) — bascule sur les écrans restants s’ils ne reviennent pas",
                                        "missing displays: \(missing.joined(separator: ", ")) — switching to the remaining displays if they do not come back"))
            }
            if let seconds { scheduleCheck(after: seconds + 0.2) }  // else the next display event re-arms the check
            notify(); return
        case .switchConfig:
            switchConfig(to: live)
        }
        missingDisplays = []
        guard let pre = preIncident else { journal.log("incident", tr("aucun relevé antérieur — rien à restaurer", "no earlier snapshot — nothing to restore")); endIncident(); return }
        let plan = Planner.plan(pre, live: live, mode: .incident, exclude: excludedBundles)
        journal.log("plan", tr("après stabilisation : \(plan.summary)", "after stabilisation: \(plan.summary)"))
        if plan.isEmpty {
            journal.log("incident", tr("configuration rétablie, aucune fenêtre déplacée", "configuration back, no window moved"))
            endIncident(); return
        }
        if autoRestore && !paused && axTrusted {
            execute(plan, source: .auto)
        } else {
            phase = .pending; pendingPlan = plan
            journal.log("incident", tr("\(plan.moves.count) fenêtre(s) à replacer — restauration manuelle attendue",
                                    "\(plan.moves.count) window(s) to put back — waiting for a manual restore"))
            notify()
        }
    }

    /// The set of displays changed: the reference becomes the last relevé taken with these displays,
    /// or failing that the profile saved for them. With neither, there is nothing to put back.
    private func switchConfig(to live: LiveState) {
        setConfig(live.displayKeys)
        currentDisplays = aliases(of: live)
        let profile = activeProfile
        preIncident = lastReliable ?? profile?.layout
        let names = currentDisplays.joined(separator: ", ")
        let source = lastReliable != nil ? tr("dernier relevé de cette configuration", "last snapshot of this configuration")
            : profile.map { tr("profil « \($0.name) »", "profile “\($0.name)”") } ?? tr("ni relevé ni profil", "no snapshot and no profile")
        journal.log("config", tr("configuration d’écrans : \(names) — référence : \(source)", "display configuration: \(names) — reference: \(source)"))
    }

    private func endIncident() {
        phase = .stable; preIncident = nil; incidentStart = nil; pendingPlan = nil; missingDisplays = []
        checkTimer?.invalidate()
        notify()
        tick()
    }

    /// Accept the current arrangement as the new reference.
    public func ignoreIncident() {
        journal.log("incident", tr("ignoré par l’utilisateur", "ignored by the user"))
        endIncident()
    }

    // MARK: - Actions

    /// True when "Restore Now" has something to replay.
    public var hasRestoreSource: Bool { preIncident != nil || activeProfile != nil }

    /// What a manual restore replays for the displays present: the pre-incident relevé if an incident is open
    /// with these displays, the relevé of this configuration if the displays changed meanwhile, else the active profile.
    private func restoreSource(for keys: Set<String>) -> Layout? {
        if let pre = preIncident, pre.displayKeys == keys { return pre }
        if phase != .stable, let snapshot = snapshots[Configs.key(keys)] { return snapshot }
        return Configs.activeProfile(in: profiles, for: keys)?.layout
    }

    /// Manual replay of the reference for the present displays. Corrects geometry too.
    public func restoreNow() {
        guard busy == nil, phase != .restoring else { return }
        guard hasRestoreSource else { lastResult = tr("Aucun profil pour ces écrans", "No profile for these displays"); notify(); return }
        computePlan(nil, mode: .full) { self.applyManual($0) }
    }

    /// Restores a named profile and makes it the active one for its displays.
    public func recall(_ id: UUID) {
        guard busy == nil, phase != .restoring, let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].lastUsed = Date()
        store.save(profiles, as: Store.profiles)
        journal.log("profile", tr("rappel du profil « \(profiles[i].name) »", "recalling profile “\(profiles[i].name)”"))
        computePlan(profiles[i].layout, mode: .full) { self.applyManual($0) }
    }

    private func applyManual(_ plan: Plan?) {
        guard let plan else { return }
        if plan.isEmpty {
            lastResult = "\(Self.time()) — \(plan.summary)"
            lastProblems = plan.issues
            if phase != .stable { endIncident() } else { notify() }
        } else {
            execute(plan, source: .manual)
        }
    }

    public func preview(_ done: @escaping (Plan?) -> Void) {
        guard hasRestoreSource else { done(nil); return }
        computePlan(nil, mode: .full, done)
    }

    /// Plans against a fresh relevé. `layout` nil picks the reference that fits the displays present.
    private func computePlan(_ layout: Layout?, mode: PlanMode, _ done: @escaping (Plan?) -> Void) {
        busy = tr("Analyse…", "Analysing…"); notify()
        let excluded = excludedBundles
        work.async { [cache] in
            let live = try? Capture.live(cache: cache, excludedBundles: excluded)
            DispatchQueue.main.async {
                self.busy = nil
                var plan: Plan?
                if let live, let source = layout ?? self.restoreSource(for: live.displayKeys) {
                    plan = Planner.plan(source, live: live, mode: mode, exclude: excluded)
                }
                self.notify(); done(plan)
            }
        }
    }

    public func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = profiles.firstIndex(where: { $0.id == id }), profiles[i].name != name else { return }
        journal.log("profile", tr("profil « \(profiles[i].name) » renommé « \(name) »", "profile “\(profiles[i].name)” renamed “\(name)”"))
        profiles[i].name = Configs.unique(name, taken: profiles.map(\.name))
        store.save(profiles, as: Store.profiles)
        notify()
    }

    public func delete(_ id: UUID) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        journal.log("profile", tr("profil « \(profiles[i].name) » supprimé", "profile “\(profiles[i].name)” deleted"))
        profiles.remove(at: i)
        store.save(profiles, as: Store.profiles)
        notify()
    }

    /// Saves the current arrangement for the displays present. Without a name, the active profile of these
    /// displays is updated, or a first one is created ("3 écrans"). With a name, a new profile is added.
    public func saveLayout(named newName: String? = nil, _ done: @escaping (Profile?) -> Void) {
        guard busy == nil else { done(nil); return }
        busy = tr("Enregistrement…", "Saving…"); notify()
        let excluded = excludedBundles
        let overrides = aliasOverrides
        work.async { [cache, journal] in
            guard var live = try? Capture.live(cache: cache, excludedBundles: excluded) else {
                DispatchQueue.main.async { self.busy = nil; self.notify(); done(nil) }; return
            }
            // Reach windows on hidden desktops so their titles are recorded.
            for (pid, ws) in Dictionary(grouping: live.windows.filter { cache.get($0.windowID) == nil }, by: \.pid) {
                let dt = cache.scanHidden(pid: pid, wanted: Set(ws.map(\.windowID)))
                journal.log("save", tr("balayage AX pid \(pid) : \(Int(dt * 1000)) ms", "AX scan pid \(pid): \(Int(dt * 1000)) ms"))
            }
            live = (try? Capture.live(cache: cache, excludedBundles: excluded)) ?? live
            let layout = Capture.layout(from: live, aliasOverrides: overrides)
            DispatchQueue.main.async {
                let keys = layout.displayKeys, taken = self.profiles.map(\.name), now = Date()
                let name = newName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let profile: Profile
                if name.isEmpty, let i = self.profiles.firstIndex(where: { $0.id == Configs.activeProfile(in: self.profiles, for: keys)?.id }) {
                    self.profiles[i].layout = layout
                    self.profiles[i].lastUsed = now
                    profile = self.profiles[i]
                } else {
                    profile = Profile(name: name.isEmpty ? Configs.defaultName(displayCount: layout.displays.count, taken: taken) : Configs.unique(name, taken: taken),
                                      createdAt: now, layout: layout, lastUsed: now)
                    self.profiles.append(profile)
                }
                self.store.save(self.profiles, as: Store.profiles)
                if keys != self.currentKeys { self.setConfig(keys) }
                self.remember(layout)
                self.persistSnapshots()
                self.lastProblems = []  // the current arrangement is now the reference
                journal.log("save", tr("profil « \(profile.name) » enregistré : \(layout.windows.count) fenêtres, \(layout.unlocated.count) non localisées, écrans \(layout.displays.map(\.alias).joined(separator: ", "))",
                                       "profile “\(profile.name)” saved: \(layout.windows.count) windows, \(layout.unlocated.count) not located, displays \(layout.displays.map(\.alias).joined(separator: ", "))"))
                for u in layout.unlocated { journal.log("save", tr("  non localisée \(u.bundleID) \(journal.mask(u.title)) : \(u.reason)", "  not located \(u.bundleID) \(journal.mask(u.title)): \(u.reason)")) }
                self.busy = nil
                self.notify()
                done(profile)
            }
        }
    }

    public func undoLast() {
        guard busy == nil, phase != .restoring, !undoTargets.isEmpty else { return }
        let targets = undoTargets
        run(targets: targets, labels: [:], source: .undo, issues: [], clearUndo: true)
    }

    private func execute(_ plan: Plan, source: Source) {
        undoTargets = plan.moves.compactMap(\.undo)
        store.save(undoTargets, as: Store.undo)
        for m in plan.moves {
            journal.log("plan", "\(journal.mask(m.record.projectMarker ?? m.record.title)) : \(m.from) → \(m.to)\(m.note.map { " (\($0))" } ?? "")")
        }
        let labels = Dictionary(uniqueKeysWithValues: plan.moves.map { ($0.target.windowID, Planner.windowLabel($0.record)) })
        run(targets: plan.moves.map(\.target), labels: labels, source: source, issues: plan.issues, clearUndo: false)
    }

    private func run(targets: [WindowSnapshot], labels: [UInt32: String], source: Source, issues: [PlanIssue], clearUndo: Bool) {
        let resumePhase = phase
        lastTargets = targets
        phase = .restoring; busy = tr("Restauration…", "Restoring…"); notify()
        let gen = generation.value
        journal.log("restore", tr("début (\(source.label)) : \(targets.count) fenêtre(s)", "start (\(source.label)): \(targets.count) window(s)"))
        work.async { [cache, journal, generation, pausedBox] in
            let results: [PlacementResult]
            do {
                results = try Placement.apply(targets, cache: cache, shouldContinue: {
                    if generation.value != gen { return tr("configuration des écrans modifiée", "display configuration changed") }
                    if pausedBox.value && source == .auto { return tr("mise en pause", "paused") }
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

    private func finish(_ results: [PlacementResult], labels: [UInt32: String], source: Source, issues: [PlanIssue],
                        interrupted: Bool, resumePhase: Phase, clearUndo: Bool) {
        busy = nil
        let ok = results.filter { $0.status == .verified || $0.status == .alreadyInPlace }.count
        let pids = Dictionary(lastTargets.map { ($0.windowID, $0.pid) }, uniquingKeysWith: { a, _ in a })
        var problems = results.filter { $0.status == .failed || $0.status == .skipped }
            .map { PlanIssue(label: labels[$0.windowID] ?? tr("Fenêtre", "Window"), reason: $0.reason.isEmpty ? tr("non vérifiée", "not verified") : $0.reason, windowID: $0.windowID, pid: pids[$0.windowID]) }
        problems += issues
        for r in results { journal.log("result", "\(labels[r.windowID].map { journal.mask($0) } ?? "#\(r.windowID)") \(r)") }
        lastResult = tr("\(Self.time()) — \(source.label) : \(ok)/\(results.count) vérifiée\(ok > 1 ? "s" : "")",
                        "\(Self.time()) — \(source.label): \(ok)/\(results.count) verified")
        lastProblems = problems
        if clearUndo { undoTargets = []; store.remove(Store.undo) }
        journal.log("restore", tr("fin (\(source.label)) : \(ok)/\(results.count) vérifiées, \(problems.count) problème(s)\(interrupted ? ", interrompue" : "")",
                               "end (\(source.label)): \(ok)/\(results.count) verified, \(problems.count) problem(s)\(interrupted ? ", interrupted" : "")"))

        if interrupted {
            // Topology changed mid-plan: targets are resolved again after the next stabilisation.
            phase = .incident; scheduleCheck(after: stabilitySeconds)
            if preIncident == nil { preIncident = lastReliable }
            notify(); return
        }
        if resumePhase == .stable && source == .undo { phase = .stable; notify(); return }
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
            headline = tr("Autorisation Accessibilité requise", "Accessibility permission required"); attention = true
        } else if let b = busy {
            headline = b
        } else {
            switch phase {
            case .restoring: headline = tr("Restauration en cours…", "Restoring…")
            case .incident:
                if missingDisplays.isEmpty { headline = tr("Stabilisation des écrans…", "Waiting for displays to settle…") }
                else { headline = tr("En attente : \(missingDisplays.joined(separator: ", ")) absent", "Waiting: \(missingDisplays.joined(separator: ", ")) missing"); attention = true }
            case .pending:
                let n = pendingPlan?.moves.count ?? 0
                headline = tr("\(n) fenêtre\(n > 1 ? "s" : "") à replacer", "\(n) window\(n == 1 ? "" : "s") to put back"); attention = true
            case .stable:
                headline = paused ? tr("Automatisme en pause", "Automation paused")
                    : (autoRestore ? tr("Surveillance active", "Watching") : tr("Surveillance active · restauration manuelle", "Watching · manual restore"))
            }
        }
        if let p = activeProfile {
            let n = p.layout.windows.count
            details.append(tr("Profil « \(p.name) » : \(n) fenêtre\(n > 1 ? "s" : "")", "Profile “\(p.name)”: \(n) window\(n == 1 ? "" : "s")"))
        } else {
            details.append(profiles.isEmpty ? tr("Aucun profil enregistré", "No saved profile") : tr("Aucun profil pour ces écrans", "No profile for these displays"))
        }
        if !currentDisplays.isEmpty { details.append(tr("Écrans présents : ", "Displays present: ") + currentDisplays.joined(separator: ", ")) }
        if let r = lastResult { details.append(tr("Dernière restauration : ", "Last restore: ") + r) }
        if !lastProblems.isEmpty { attention = true }
        return Status(headline: headline, details: details, attention: attention, problems: lastProblems)
    }
}
