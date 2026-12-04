import Foundation
import SwiftUI
import AppKit
import UserNotifications
import NovaKit

/// The live health monitor: polls every connected processor in the background, turns the readings
/// into alarms, and raises them with a banner, a sound, the Dock badge and a macOS notification.
extension AppModel {

    // MARK: Start and stop

    func startMonitoring() {
        guard !monitoring else { return }
        monitoring = true
        alarmsAcknowledged = true
        if alarmNotifications { requestNotificationPermission() }
        record([HealthEvent(processor: show.name, severity: .ok,
                            message: "Monitoring started, checking every \(Self.intervalLabel(healthInterval))")], quiet: true)
        healthTick()
        startHealthTimer()
    }

    func stopMonitoring() {
        guard monitoring else { return }
        monitoring = false
        healthTimer?.invalidate()
        healthTimer = nil
        for p in show.processors { clearHealth(p.id) }
        record([HealthEvent(processor: show.name, severity: .ok, message: "Monitoring stopped")], quiet: true)
        updateDockBadge()
    }

    func startHealthTimer() {
        healthTimer?.invalidate()
        let t = Timer(timeInterval: max(0.5, healthInterval), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.healthTick() }
        }
        // .common keeps it running while a menu is open or the window is being resized.
        RunLoop.main.add(t, forMode: .common)
        healthTimer = t
    }

    func clearHealth(_ id: UUID) {
        healthTracker.reset(id)
        health[id] = nil
        healthError[id] = nil
        healthProblems[id] = nil
        healthMissing[id] = nil
        healthMismatch[id] = nil
        healthInFlight.remove(id)
        updateDockBadge()
    }

    static func intervalLabel(_ s: Double) -> String { s == 1 ? "second" : "\(Int(s)) seconds" }

    // MARK: Polling

    func healthTick() {
        guard monitoring else { return }
        for p in show.processors { pollHealth(p.id) }
        repeatAlarmSoundIfNeeded()
    }

    /// One check of one processor, on its own link's queue. Skipped while the processor is busy with
    /// something the user started, and it never sets the busy flag itself.
    func pollHealth(_ id: UUID) {
        guard let p = processor(id), state(id).connected, !state(id).busy, !healthInFlight.contains(id),
              (healthHoldUntil[id] ?? .distantPast) <= Date(),
              let s = session(for: id), let ident = identity(id) else { return }
        healthInFlight.insert(id)
        let sender = p.senderIndex
        // The link bits NovaLCT reads cover 16 outputs; both supported processors have 16 or fewer.
        let ports = min(ident.model.ports ?? p.portCount, 16)
        let part = ident.maxPacketSize
        s.run({ c -> (ProcessorHealth, [Int: Int]) in
            c.logMuted = true
            defer { c.logMuted = false }
            // The link dropped (processor rebooted, cable pulled): try to open it again every check,
            // so monitoring picks up again by itself when the processor comes back.
            if !c.isOpen {
                try c.open()
                try c.arrangeAddresses()
            }
            let counts = try c.readCardCounts(sender: sender, portCount: ports)
            let h = try c.readHealth(sender: sender, expected: counts, portCount: ports, partSize: part, cardTimeout: 0.3)
            return (h, counts)
        }, done: { [weak self] r in self?.healthDone(id, r) })
    }

    private func healthDone(_ id: UUID, _ r: Result<(ProcessorHealth, [Int: Int]), Error>) {
        healthInFlight.remove(id)
        // Dropped if the user disconnected or stopped monitoring while the check was running.
        guard monitoring, state(id).connected, let p = processor(id) else { return }
        var notes: [String] = []
        switch r {
        case .success(let (h, counts)):
            health[id] = h
            healthError[id] = nil
            for port in 0..<16 {
                let want = p.layout.chain(port).count, have = counts[port] ?? 0
                if want != have {
                    notes.append("Output \(port + 1): the show has \(want) cabinets, the processor is set for \(have)")
                }
            }
        case .failure(let e):
            healthError[id] = "\(e)"
        }
        healthMismatch[id] = notes
        // Grid positions only mean something when the show matches what the processor is running.
        let events = healthTracker.ingest(id: id, name: p.name, layout: notes.isEmpty ? p.layout : nil,
                                          result: r.map { $0.0 })
        healthProblems[id] = healthTracker.problems[id] ?? []
        healthMissing[id] = healthTracker.missingCards[id] ?? [:]
        lastHealthCheck = Date()
        if !events.isEmpty { record(events) }
        updateDockBadge()
    }

    // MARK: Raising alarms

    func record(_ events: [HealthEvent], quiet: Bool = false) {
        healthEvents.append(contentsOf: events)
        if healthEvents.count > 1000 { healthEvents.removeFirst(healthEvents.count - 1000) }
        guard !quiet else { return }
        let alarm = events.contains { $0.severity == .alarm }
        let warning = events.contains { $0.severity == .warning }
        if alarm { alarmsAcknowledged = false }
        if alarmSound {
            if alarm { playSound("Sosumi"); lastAlarmBeep = Date() }
            else if warning { playSound("Ping") }
            else if activeProblemCount == 0 { playSound("Glass") }
        }
        for e in events.prefix(4) { notify(e) }
    }

    /// Repeats the alarm sound every 10 s until someone presses Silence or the alarm clears.
    func repeatAlarmSoundIfNeeded() {
        guard alarmSound, !alarmsAcknowledged, activeAlarmCount > 0,
              Date().timeIntervalSince(lastAlarmBeep) >= 10 else { return }
        playSound("Sosumi")
        lastAlarmBeep = Date()
    }

    func acknowledgeAlarms() { alarmsAcknowledged = true }

    func clearHealthEvents() { healthEvents.removeAll() }

    func healthEventsText() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return healthEvents.map { "\(f.string(from: $0.time))  \($0.severity.rawValue.uppercased())  \($0.message)" }
            .joined(separator: "\n")
    }

    private func playSound(_ name: String) {
        (NSSound(named: NSSound.Name(name)) ?? NSSound(named: NSSound.Name("Funk")))?.play()
    }

    func requestNotificationPermission() {
        // UserNotifications needs a real app bundle; `swift run` has none.
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(_ e: HealthEvent) {
        guard alarmNotifications, Bundle.main.bundleIdentifier != nil else { return }
        let c = UNMutableNotificationContent()
        switch e.severity {
        case .alarm: c.title = "LED alarm"
        case .warning: c.title = "LED warning"
        case .ok: c.title = "LED back to normal"
        }
        c.body = e.message
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: e.id.uuidString, content: c, trigger: nil))
    }

    func updateDockBadge() {
        let n = activeProblemCount
        NSApp?.dockTile.badgeLabel = monitoring && n > 0 ? "\(n)" : nil
    }

    // MARK: What the page shows

    var allProblems: [HealthProblem] { show.processors.flatMap { healthProblems[$0.id] ?? [] } }
    var activeProblemCount: Int { allProblems.count }
    var activeAlarmCount: Int { allProblems.filter { $0.severity == .alarm }.count }

    /// The problem the banner shows: an alarm first, then the newest warning.
    var bannerProblem: HealthProblem? {
        allProblems.first { $0.severity == .alarm } ?? allProblems.first
    }

    var monitoredCount: Int { show.processors.filter { state($0.id).connected }.count }
    var watchedCabinets: Int { show.processors.reduce(0) { $0 + (health[$1.id]?.expectedCards ?? 0) } }

    enum HealthLevel { case off, ok, warning, alarm }

    func healthLevel(_ id: UUID) -> HealthLevel {
        guard monitoring, state(id).connected, health[id] != nil || healthError[id] != nil else { return .off }
        let ps = healthProblems[id] ?? []
        if ps.contains(where: { $0.severity == .alarm }) { return .alarm }
        if !ps.isEmpty { return .warning }
        return .ok
    }

    /// Map overlay for one processor's wall: missing cabinets red and crossed out, hot ones orange,
    /// low voltage yellow, and temperatures as a second line.
    func healthMarks(_ id: UUID) -> (marks: [GridCell: Color], crossed: Set<GridCell>, notes: [GridCell: String]) {
        var marks: [GridCell: Color] = [:], crossed = Set<GridCell>(), notes: [GridCell: String] = [:]
        guard monitoring, let p = processor(id), healthMismatch[id]?.isEmpty ?? true else { return (marks, crossed, notes) }
        let l = p.layout
        func cell(_ port: Int, _ i: Int) -> GridCell? {
            let c = l.chain(port)
            return c.indices.contains(i) ? c[i] : nil
        }
        let problems = healthProblems[id] ?? []
        if problems.contains(where: { $0.kind == .unreachable }) {
            for c in l.chains.flatMap(\.cells) { marks[c] = .gray }
            return (marks, crossed, notes)
        }
        for ph in health[id]?.ports ?? [] {
            for card in ph.cards {
                if let t = card.temperature, let c = cell(ph.port, card.index) { notes[c] = String(format: "%.0f°", t) }
            }
        }
        for pr in problems {
            switch pr.kind {
            case .hot(let port, let i): if let c = cell(port, i) { marks[c] = .orange }
            case .lowVoltage(let port, let i): if let c = cell(port, i), marks[c] == nil { marks[c] = .yellow }
            default: break
            }
        }
        for (port, gone) in healthMissing[id] ?? [:] {
            for i in gone { if let c = cell(port, i) { marks[c] = .red; crossed.insert(c); notes[c] = nil } }
        }
        return (marks, crossed, notes)
    }
}
