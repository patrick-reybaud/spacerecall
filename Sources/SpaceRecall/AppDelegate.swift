import AppKit
import ServiceManagement
import SpaceKit
import SpaceRecallCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let controller = RecallController()
    var statusItem: NSStatusItem!
    var hotKey: HotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        controller.onChange = { [weak self] in self?.refreshIcon() }
        controller.start()
        refreshIcon()
        hotKey = HotKey { [weak self] in self?.restoreAfterModifiersReleased() }
        CommandChannel.install(controller: controller)
        if !controller.axTrusted {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
    }

    // MARK: Icon

    func refreshIcon() {
        let s = controller.status
        let symbol: String
        switch controller.phase {
        case .restoring: symbol = "arrow.triangle.2.circlepath"
        case .incident where controller.missingDisplays.isEmpty: symbol = "hourglass"
        default:
            symbol = s.attention ? "exclamationmark.triangle" : (controller.paused ? "pause.rectangle" : "rectangle.3.group")
        }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "SpaceRecall")
        img?.isTemplate = true
        statusItem.button?.image = img
        statusItem.button?.toolTip = "SpaceRecall — \(s.headline)"
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = controller.status
        let head = NSMenuItem(title: s.headline, action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for d in s.details {
            let it = NSMenuItem(title: d, action: nil, keyEquivalent: "")
            it.isEnabled = false
            it.indentationLevel = 1
            menu.addItem(it)
        }
        menu.addItem(.separator())

        // Windows left alone: one line each, the cause below, actions in a submenu.
        for (i, p) in s.problems.prefix(6).enumerated() {
            let it = NSMenuItem(title: tr("⚠︎ Non restaurée : \(p.label)", "⚠︎ Not restored: \(p.label)"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            if p.windowID != nil && p.pid != nil {
                let show = NSMenuItem(title: tr("Afficher la fenêtre", "Show Window"), action: #selector(showProblem(_:)), keyEquivalent: "")
                show.target = self; show.tag = i; sub.addItem(show)
            }
            if p.help != nil {
                let help = NSMenuItem(title: tr("Comment la remettre en place…", "How to Put It Back…"), action: #selector(explainProblem(_:)), keyEquivalent: "")
                help.target = self; help.tag = i; sub.addItem(help)
            }
            let clear = NSMenuItem(title: tr("Effacer l’avertissement", "Clear Warning"), action: #selector(clearProblems), keyEquivalent: "")
            clear.target = self; sub.addItem(clear)
            it.submenu = sub
            menu.addItem(it)
            let why = NSMenuItem(title: p.reason, action: nil, keyEquivalent: "")
            why.isEnabled = false
            why.indentationLevel = 1
            menu.addItem(why)
        }
        if s.problems.count > 6 {
            let more = NSMenuItem(title: tr("… et \(s.problems.count - 6) autre(s) — voir le journal", "… and \(s.problems.count - 6) more — see the log"), action: nil, keyEquivalent: "")
            more.isEnabled = false; menu.addItem(more)
        }
        if !s.problems.isEmpty { menu.addItem(.separator()) }

        let idle = controller.busy == nil && controller.phase != .restoring
        add(menu, tr("Enregistrer la disposition", "Save Layout"), #selector(saveLayout), enabled: idle && controller.axTrusted)
        let restore = add(menu, tr("Restaurer maintenant", "Restore Now"), #selector(restoreNow),
                          enabled: idle && controller.axTrusted && controller.hasRestoreSource)
        let (key, mods) = HotKey.menuEquivalent
        restore.keyEquivalent = key
        restore.keyEquivalentModifierMask = mods
        add(menu, tr("Prévisualiser la restauration…", "Preview Restore…"), #selector(preview), enabled: idle && controller.hasRestoreSource)
        add(menu, tr("Annuler la dernière restauration", "Undo Last Restore"), #selector(undo), enabled: idle && !controller.undoTargets.isEmpty)
        if controller.phase == .pending || controller.phase == .incident {
            add(menu, tr("Ignorer cet incident (garder la disposition actuelle)", "Ignore This Incident (Keep the Current Layout)"), #selector(ignoreIncident), enabled: idle)
        }
        let layouts = NSMenuItem(title: tr("Dispositions", "Layouts"), action: nil, keyEquivalent: "")
        layouts.submenu = layoutsMenu(idle: idle)
        menu.addItem(layouts)
        menu.addItem(.separator())

        add(menu, tr("Restauration automatique après veille", "Restore Automatically After Sleep"), #selector(toggleAuto)).state = controller.autoRestore ? .on : .off
        add(menu, controller.paused ? tr("Reprendre l’automatisme", "Resume Automation") : tr("Mettre en pause", "Pause"), #selector(togglePause))
        add(menu, tr("Lancer à l’ouverture de session", "Open at Login"), #selector(toggleLogin)).state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        if !controller.axTrusted { add(menu, tr("Autoriser l’accessibilité…", "Grant Accessibility Access…"), #selector(openAXSettings)) }
        add(menu, tr("Ouvrir le journal", "Open Log"), #selector(openLog))
        add(menu, tr("Quitter SpaceRecall", "Quit SpaceRecall"), #selector(quit), key: "q")
    }

    /// Every saved profile, those of the present displays first. A profile made for other displays can be
    /// renamed or deleted, but not restored.
    private func layoutsMenu(idle: Bool) -> NSMenu {
        let sub = NSMenu()
        let here = controller.currentKeys, active = controller.activeProfile?.id
        let sorted = controller.profiles.sorted {
            let a = $0.displayKeys == here, b = $1.displayKeys == here
            return a != b ? a : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        for p in sorted {
            let screens = p.layout.displays.map(\.alias).joined(separator: ", ")
            let it = NSMenuItem(title: "\(p.name) — \(screens)", action: nil, keyEquivalent: "")
            it.state = p.id == active ? .on : .off
            let actions = NSMenu()
            let fits = p.displayKeys == here
            for (title, sel, enabled) in [
                (tr("Restaurer", "Restore"), #selector(recallProfile(_:)), idle && fits && controller.axTrusted),
                (tr("Renommer…", "Rename…"), #selector(renameProfile(_:)), idle),
                (tr("Supprimer…", "Delete…"), #selector(deleteProfile(_:)), idle),
            ] {
                add(actions, title, sel, enabled: enabled).representedObject = p.id
            }
            if !fits {
                let why = NSMenuItem(title: tr("Enregistrée pour d’autres écrans", "Saved for other displays"), action: nil, keyEquivalent: "")
                why.isEnabled = false
                actions.insertItem(why, at: 0)
            }
            it.submenu = actions
            sub.addItem(it)
        }
        if !sorted.isEmpty { sub.addItem(.separator()) }
        add(sub, tr("Enregistrer sous un nouveau nom…", "Save as New Layout…"), #selector(saveLayoutAs), enabled: idle && controller.axTrusted)
        return sub
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ sel: Selector, enabled: Bool = true, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: enabled ? sel : nil, keyEquivalent: key)
        it.target = self
        it.isEnabled = enabled
        menu.addItem(it)
        return it
    }

    // MARK: Actions

    @objc func saveLayout() { save(named: nil) }

    @objc func saveLayoutAs() {
        guard let name = prompt(tr("Nouvelle disposition", "New Layout"),
                                tr("Elle est enregistrée pour les écrans branchés en ce moment et devient la disposition active de ces écrans.",
                                   "It is saved for the displays connected right now and becomes the active layout for these displays."),
                                value: "") else { return }
        save(named: name)
    }

    @objc func recallProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        controller.recall(id)
    }

    @objc func renameProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let p = controller.profiles.first(where: { $0.id == id }),
              let name = prompt(tr("Renommer la disposition", "Rename Layout"), "", value: p.name) else { return }
        controller.rename(id, to: name)
    }

    @objc func deleteProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let p = controller.profiles.first(where: { $0.id == id }) else { return }
        let a = NSAlert()
        a.messageText = tr("Supprimer la disposition « \(p.name) » ?", "Delete the layout “\(p.name)”?")
        a.informativeText = tr("Les fenêtres ne bougent pas. Seul l’enregistrement est supprimé.", "No window moves. Only the saved layout is deleted.")
        a.addButton(withTitle: tr("Supprimer", "Delete"))
        a.addButton(withTitle: tr("Annuler", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { controller.delete(id) }
    }

    /// Asks for a name. Returns nil when cancelled or left empty.
    private func prompt(_ title: String, _ text: String, value: String) -> String? {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = value
        field.placeholderString = tr("Nom", "Name")
        a.accessoryView = field
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: tr("Annuler", "Cancel"))
        a.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func save(named name: String?) {
        controller.saveLayout(named: name) { profile in
            guard let profile else { return }
            let layout = profile.layout
            let names = layout.displays.map(\.alias).joined(separator: ", ")
            let nw = layout.windows.count, nd = layout.displays.count
            var text = tr("\(nw) fenêtre\(nw > 1 ? "s" : "") enregistrée\(nw > 1 ? "s" : "") sur \(nd) écran\(nd > 1 ? "s" : "") (\(names)).",
                          "\(nw) window\(nw == 1 ? "" : "s") saved on \(nd) display\(nd == 1 ? "" : "s") (\(names)).")
            let byDisplay = Dictionary(grouping: layout.windows, by: \.space.displayKey)
            for d in layout.displays {
                let ws = byDisplay[d.key] ?? []
                let desks = Set(ws.map(\.space.rank)).sorted().map(String.init).joined(separator: ", ")
                text += tr("\n• \(d.alias) : \(ws.count) fenêtre\(ws.count > 1 ? "s" : "")\(desks.isEmpty ? "" : " (bureaux \(desks))")",
                           "\n• \(d.alias): \(ws.count) window\(ws.count == 1 ? "" : "s")\(desks.isEmpty ? "" : " (desktops \(desks))")")
            }
            if !layout.unlocated.isEmpty {
                text += tr("\n\nNon localisées (\(layout.unlocated.count)) :", "\n\nNot located (\(layout.unlocated.count)):")
                for u in layout.unlocated.prefix(12) {
                    let app = u.bundleID.split(separator: ".").last.map(String.init) ?? u.bundleID
                    text += "\n• \(app) \(u.title.map { tr("« \($0.prefix(40)) »", "“\($0.prefix(40))”") } ?? "") — \(u.reason)"
                }
            }
            self.alert(tr("Disposition « \(profile.name) » enregistrée", "Layout “\(profile.name)” Saved"), text)
        }
    }

    @objc func restoreNow() { controller.restoreNow() }

    /// The shortcut's own modifiers are still down when it fires; the switcher would treat them as user input.
    func restoreAfterModifiersReleased() {
        var waited = 0.0
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] t in
            waited += 0.05
            let held = CGEventSource.flagsState(.hidSystemState).intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
            if held.isEmpty || waited > 3 { t.invalidate(); self?.controller.restoreNow() }
        }
    }

    @objc func preview() {
        controller.preview { plan in
            guard let plan else { self.alert(tr("Prévisualisation", "Preview"), tr("Aucun profil ni relevé disponible.", "No profile or snapshot available.")); return }
            var text = plan.summary
            if !plan.missingDisplays.isEmpty { text += tr("\nÉcrans absents : ", "\nMissing displays: ") + plan.missingDisplays.joined(separator: ", ") }
            for m in plan.moves.prefix(25) {
                text += "\n• \(Planner.windowLabel(m.record))\(tr(" : ", ": "))\(m.from) → \(m.to)\(m.note.map { " (\($0))" } ?? "")"
            }
            for i in plan.issues.prefix(12) { text += "\n⚠︎ \(i.label)\(tr(" : ", ": "))\(i.reason)" }
            self.alert(tr("Prévisualisation de la restauration", "Restore Preview"), text)
        }
    }

    @objc func showProblem(_ sender: NSMenuItem) {
        let ps = controller.status.problems
        guard ps.indices.contains(sender.tag) else { return }
        controller.show(ps[sender.tag])
    }

    @objc func explainProblem(_ sender: NSMenuItem) {
        let ps = controller.status.problems
        guard ps.indices.contains(sender.tag), let help = ps[sender.tag].help else { return }
        alert(ps[sender.tag].label, help)
    }

    @objc func clearProblems() { controller.clearProblems() }

    @objc func undo() { controller.undoLast() }
    @objc func ignoreIncident() { controller.ignoreIncident() }
    @objc func togglePause() { controller.paused.toggle() }

    @objc func toggleAuto() {
        if controller.autoRestore { controller.autoRestore = false; return }
        let a = NSAlert()
        a.messageText = tr("Activer la restauration automatique ?", "Turn on automatic restore?")
        a.informativeText = tr("""
        Sur les versions récentes de macOS, une fenêtre ne peut être envoyée sur un bureau précis qu’en affichant ce bureau. \
        Après un réveil ou une reconnexion des écrans, SpaceRecall fera donc défiler brièvement les bureaux \
        concernés, puis réaffichera ceux qui étaient visibles. Toute frappe ou clic pendant l’opération l’interrompt.
        """, """
        On recent versions of macOS, a window can only be sent to a specific desktop by showing that desktop. \
        After a wake or when the displays reconnect, SpaceRecall will therefore briefly cycle through the desktops \
        involved, then show again the ones that were visible. Any keystroke or click during the operation interrupts it.
        """)
        a.addButton(withTitle: tr("Activer", "Turn On"))
        a.addButton(withTitle: tr("Annuler", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { controller.autoRestore = true }
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            alert(tr("Lancement à l’ouverture de session", "Open at Login"),
                  tr("Impossible de modifier le réglage : \(error.localizedDescription)", "Could not change the setting: \(error.localizedDescription)"))
        }
    }

    @objc func openAXSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc func openLog() { NSWorkspace.shared.open(Journal.shared.url) }
    @objc func quit() { NSApp.terminate(nil) }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
