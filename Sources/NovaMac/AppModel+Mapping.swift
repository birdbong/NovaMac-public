import Foundation
import AppKit
import UniformTypeIdentifiers
import NovaKit

/// A cancel switch the device queue can check while the main thread flips it.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
}

extension AppModel {
    // MARK: What we are designing for

    /// The connected sender's model, or the one set for the processor in the show.
    var mappingModel: NovaModel { currentSender?.model ?? selected.model }
    var mappingPortCount: Int { min(mappingModel.ports ?? MappingRegister.maxPorts, MappingRegister.maxPorts) }
    var mappingIssues: [MappingIssue] { layout.validate(portCount: mappingPortCount) }
    var mappingPlan: MappingPlan { MappingPlan(layout: layout) }

    func portPixels(_ port: Int) -> Int { layout.chain(port).count * layout.cabinetWidth * layout.cabinetHeight }

    // MARK: Editing

    func pushUndo() {
        layoutUndo.append((selectedID, layout))
        if layoutUndo.count > 200 { layoutUndo.removeFirst(layoutUndo.count - 200) }
    }

    func undoLayout() {
        guard let (id, l) = layoutUndo.popLast(), let i = show.processors.firstIndex(where: { $0.id == id }) else { return }
        show.processors[i].layout = l
        selectedID = id
    }

    /// Changes grid size, dropping cabinets that fall outside it.
    func resize(columns: Int, rows: Int) {
        let c = max(1, min(columns, 128)), r = max(1, min(rows, 128))
        guard c != layout.columns || r != layout.rows else { return }
        pushUndo()
        var l = layout
        l.columns = c; l.rows = r
        l.trimToGrid()
        layout = l
    }

    func autoWire() {
        pushUndo()
        var l = layout
        let left = l.autoDistribute(perPort: perPort, pattern: mappingPattern, firstPort: activePort,
                                    portCount: mappingPortCount)
        layout = l
        mappingStatus = left > 0
            ? "\(left) cabinets are left over: not enough outputs at \(perPort) per port."
            : "Wired \(layout.chains.reduce(0) { $0 + $1.cells.count }) cabinets across \(layout.chains.count) outputs."
    }

    func fillActivePort(cols: ClosedRange<Int>, rows: ClosedRange<Int>) {
        pushUndo()
        layout.fill(port: activePort, cols: cols, rows: rows, pattern: mappingPattern)
    }

    func clearPort(_ p: Int) {
        guard !layout.chain(p).isEmpty else { return }
        pushUndo()
        layout.clear(port: p)
    }

    func clearAllPorts() {
        guard !layout.chains.isEmpty else { return }
        pushUndo()
        layout.chains = []
    }

    func removeCell(_ cell: GridCell) {
        guard let o = layout.owner(of: cell) else { return }
        var c = layout.chain(o.port)
        c.remove(at: o.index)
        layout.setChain(o.port, c)
    }

    // MARK: Show files

    func newShow() {
        disconnectAll()
        show = ShowFile.starter()
        selectedID = show.processors[0].id
        showFileURL = nil
        layoutUndo = []
        mappingStatus = "New show"
    }

    func openShowFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Open a NovaMac show (or a single-wall layout from NovaMac 0.2)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let s = try ShowFile.decode(Data(contentsOf: url))
            guard !s.processors.isEmpty else { errorText = "That show has no processors in it."; return }
            disconnectAll()
            show = s
            selectedID = s.processors[0].id
            showFileURL = url
            layoutUndo = []
            mappingStatus = "Opened \(url.lastPathComponent): \(s.processors.count) processors"
        } catch {
            errorText = "Couldn't open \(url.lastPathComponent): it isn't a NovaMac show or layout file.\n\(error)"
        }
    }

    func saveShowFile(saveAs: Bool = false) {
        var url = showFileURL
        if url == nil || saveAs {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = (show.name.isEmpty ? "Show" : show.name) + ".json"
            guard panel.runModal() == .OK else { return }
            url = panel.url
        }
        guard let url else { return }
        do {
            try show.encoded().write(to: url)
            showFileURL = url
            mappingStatus = "Saved \(url.lastPathComponent)"
        } catch {
            errorText = "Couldn't save: \(error)"
        }
    }

    /// Replaces the selected processor's wall with one from a layout or show file.
    func importLayout() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Pick a layout file. Its wall replaces \(selected.name)'s."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let s = try ShowFile.decode(Data(contentsOf: url))
            guard let l = s.processors.first?.layout else { return }
            pushUndo()
            layout = l
            mappingStatus = "Imported \(url.lastPathComponent) into \(selected.name)"
        } catch {
            errorText = "Couldn't read \(url.lastPathComponent): \(error)"
        }
    }

    func exportLayout() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = (layout.name.isEmpty ? "Layout" : layout.name) + ".json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
            try e.encode(layout).write(to: url)
            mappingStatus = "Exported \(url.lastPathComponent)"
        } catch {
            errorText = "Couldn't export: \(error)"
        }
    }

    // MARK: One processor

    func readMappingFromProcessor() {
        let id = selectedID
        mappingStatus = "Reading mapping from \(selected.name)…"
        runSelected({ c, p, ident in try c.readShowProcessor(p, identity: ident) }, done: { [weak self] r in
            guard let self, let i = self.show.processors.firstIndex(where: { $0.id == id }) else { return }
            let name = self.show.processors[i].name
            switch r {
            case .failure(let e):
                self.mappingStatus = "\(name): couldn't read the mapping: \(e)"
            case .success(let res):
                let used = res.readback.ports.filter { $0.cardCount > 0 }
                guard !used.isEmpty else {
                    self.mappingStatus = "\(name) reports no cabinets on any output."
                    return
                }
                if let l = res.layout {
                    self.layoutUndo.append((id, self.show.processors[i].layout))
                    self.show.processors[i].layout = l
                    if let b = res.brightness { self.show.processors[i].brightness = b }
                    let size = res.readback.cardWidth != nil ? "cabinet size from the cards" : "cabinet size from your setting"
                    self.mappingStatus = "\(name): read \(used.count) outputs, \(used.reduce(0) { $0 + $1.cardCount }) cabinets (\(size))."
                } else {
                    let summary = used.map { "port \($0.port + 1): \($0.cardCount) cards" }.joined(separator: ", ")
                    self.mappingStatus = "\(name): read it (\(summary)), but positions don't line up on a grid. Mixed cabinet sizes can't be shown yet."
                }
            }
        })
    }

    /// Checks the layout and asks for confirmation.
    func requestSendMapping() {
        guard isConnected, currentSender != nil else { return }
        let errors = mappingIssues.filter { $0.level == .error }
        if !errors.isEmpty {
            errorText = "Fix these first:\n" + errors.map(\.message).joined(separator: "\n")
            return
        }
        if let problem = state(selectedID).problems.first {
            errorText = "Not sending: \(problem)\nConnect to the right processor, or use Remember this processor if it's correct."
            return
        }
        showSendConfirm = true
    }

    var sendSummary: String {
        let plan = mappingPlan
        let w = plan.inputWindow
        let n = layout.chains.reduce(0) { $0 + $1.cells.count }
        let b = selected.brightness.map { " Brightness \(Int((Double($0) / 255 * 100).rounded()))% goes with it." } ?? ""
        return """
        \(n) cabinets on \(plan.ports.count) outputs of \(selected.name) (\(currentSender?.model.name ?? "")).
        Input window: \(w.width) x \(w.height) at (\(w.x), \(w.y)).\(b)
        This replaces the mapping that's running now. "Send" is live only; "Send and save" also keeps it after a power cycle.
        """
    }

    func sendMapping(save: Bool) {
        let id = selectedID
        let cancel = mappingCancel
        cancel.set(false)
        mappingStepLabel = "Starting…"
        mappingStatus = "Sending to \(selected.name)…"
        runSelected({ [weak self] c, p, ident in
            try c.sendShowProcessor(p, identity: ident, save: save, progress: { label in
                Task { @MainActor in
                    self?.mappingStepLabel = label
                    self?.update(id) { $0.status = label }
                }
            }, shouldCancel: { cancel.isSet })
        }, done: { [weak self] r in
            guard let self else { return }
            self.mappingStepLabel = ""
            let name = self.processor(id)?.name ?? ""
            self.update(id) { $0.status = "Connected" }
            switch r {
            case .success(let res):
                self.mappingStatus = Self.describe(name, res)
            case .failure(let e):
                self.mappingStatus = "\(name): send stopped: \(e). The screen may be partly updated; send again or power-cycle to go back."
            }
        })
    }

    static func describe(_ name: String, _ r: NovaClient.ShowSendResult) -> String {
        var s = "\(name): mapping sent"
        if r.brightnessPorts > 0 { s += ", brightness on \(r.brightnessPorts) outputs" }
        if !r.brightnessFailures.isEmpty { s += " (\(r.brightnessFailures.count) failed)" }
        if let save = r.save {
            s += save.senderSaved && save.cardsStored ? ", saved to the processor" : ", save incomplete"
            if !save.notes.isEmpty { s += " (" + save.notes.joined(separator: "; ") + ")" }
        } else {
            s += ". Live only, not saved."
        }
        return s
    }

    // MARK: Saving

    var saveSummary: String {
        let secs = 3 + max(1, layout.cabinetWidth * layout.cabinetHeight * ControlRegister.storeTimeBase / 1024 / 1000) + 1
        return """
        Saves what \(selected.name) is running now (mapping and receiving-card settings like brightness) to its flash, replacing what's saved there. Outputs showing a test pattern go back to video first. Takes about \(secs) seconds.
        NovaLCT keeps its own copy of the screen layout in the processor; NovaMac doesn't update that copy, so NovaLCT's "read from hardware" may still show the old layout.
        """
    }

    func saveToProcessor() {
        let id = selectedID
        mappingStatus = "Saving \(selected.name)…"
        runSelected({ [weak self] c, p, _ in
            try c.saveToFlash(sender: p.senderIndex, cabinetPixels: p.layout.cabinetWidth * p.layout.cabinetHeight,
                              checkPort: p.wiredPorts.first, ports: p.wiredPorts.isEmpty ? (0..<UInt8(p.portCount)).map { $0 } : p.wiredPorts,
                              progress: { label in Task { @MainActor in self?.update(id) { $0.status = label } } })
        }, done: { [weak self] r in
            guard let self else { return }
            let name = self.processor(id)?.name ?? ""
            self.update(id) { $0.status = "Connected" }
            switch r {
            case .success(let rep):
                var s = rep.senderSaved && rep.cardsStored ? "\(name): saved. It will come back like this after a power cycle." : "\(name): save incomplete."
                if !rep.cardsConfirmed { s += " The cards didn't confirm; check the wall after a power cycle." }
                if !rep.notes.isEmpty { s += " " + rep.notes.joined(separator: "; ") }
                self.mappingStatus = s
                self.brightnessResult = s
            case .failure(let e):
                self.mappingStatus = "\(name): save failed: \(e)"
                self.brightnessResult = self.mappingStatus
            }
        })
    }

    // MARK: The whole show

    /// Processors that are connected and pass their checks.
    var sendableProcessors: [RigProcessor] {
        show.processors.filter { state($0.id).connected && state($0.id).problems.isEmpty && identity($0.id) != nil }
    }

    var sendAllSummary: String {
        let ready = sendableProcessors
        let skipped = show.processors.filter { p in !ready.contains { $0.id == p.id } }
        var s = ready.map { p in
            "• \(p.name): \(p.layout.chains.reduce(0) { $0 + $1.cells.count }) cabinets on \(p.wiredPorts.count) outputs"
        }.joined(separator: "\n")
        if !skipped.isEmpty {
            s += "\nSkipped (not connected, or the wrong box): " + skipped.map(\.name).joined(separator: ", ")
        }
        return s + "\nThis replaces the mapping running on each of them."
    }

    func requestSendAll() {
        let ready = sendableProcessors
        guard !ready.isEmpty else {
            errorText = "No processor is connected and ready. Connect them first (Connect all in the sidebar)."
            return
        }
        for p in ready {
            let errors = p.layout.validate(portCount: p.portCount).filter { $0.level == .error }
            if !errors.isEmpty {
                errorText = "\(p.name): fix these first:\n" + errors.map(\.message).joined(separator: "\n")
                return
            }
        }
        showSendAllConfirm = true
    }

    func sendAll(save: Bool) {
        let ready = sendableProcessors
        sendAllResults = [:]
        mappingStatus = "Sending to \(ready.count) processors…"
        for p in ready {
            let id = p.id
            run(on: id, { [weak self] c, p, ident in
                try c.sendShowProcessor(p, identity: ident, save: save, progress: { label in
                    Task { @MainActor in self?.update(id) { $0.status = label } }
                })
            }, done: { [weak self] r in
                guard let self else { return }
                self.update(id) { $0.status = "Connected" }
                switch r {
                case .success(let res): self.sendAllResults[id] = Self.describe(p.name, res)
                case .failure(let e): self.sendAllResults[id] = "\(p.name): stopped: \(e)"
                }
                self.mappingStatus = ready.map { self.sendAllResults[$0.id] ?? "\($0.name): sending…" }.joined(separator: "\n")
            })
        }
    }

    func readAll() {
        for p in show.processors where state(p.id).connected {
            let id = p.id
            run(on: id, { c, p, ident in try c.readShowProcessor(p, identity: ident) }, done: { [weak self] r in
                guard let self, let i = self.show.processors.firstIndex(where: { $0.id == id }) else { return }
                if case .success(let res) = r, let l = res.layout {
                    self.layoutUndo.append((id, self.show.processors[i].layout))
                    self.show.processors[i].layout = l
                    if let b = res.brightness { self.show.processors[i].brightness = b }
                    self.update(id) { $0.status = "Read \(l.chains.reduce(0) { $0 + $1.cells.count }) cabinets" }
                } else {
                    self.update(id) { $0.status = "Couldn't read the mapping" }
                }
            })
        }
    }

    func cancelMapping() { mappingCancel.set(true) }
}
