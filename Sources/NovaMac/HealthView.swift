import SwiftUI
import AppKit
import NovaKit

/// Live health: what each output sees, missing or hot cabinets on the map, and an event log.
struct HealthView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HealthToolbar()
                Divider()
                HealthMap()
                    .frame(minWidth: 320, maxWidth: .infinity, minHeight: 180, maxHeight: .infinity)
                HealthLegend()
                Divider()
                HealthEventList()
                    .frame(height: 200)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.show.processors) { p in HealthTile(processor: p) }
                    HealthSettings()
                }
                .padding(12)
            }
            .frame(width: 360)
            .frame(maxHeight: .infinity)
        }
    }
}

struct HealthToolbar: View {
    @EnvironmentObject var model: AppModel

    private static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    var body: some View {
        HStack(spacing: 10) {
            if model.monitoring {
                Button { model.stopMonitoring() } label: { Label("Stop monitoring", systemImage: "stop.circle") }
            } else {
                Button { model.startMonitoring() } label: { Label("Start monitoring", systemImage: "waveform.path.ecg") }
                    .buttonStyle(.borderedProminent)
            }
            Text(statusText)
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            if !model.anyConnected {
                Button("Connect all") { model.connectAll() }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var statusText: String {
        guard model.monitoring else {
            return model.anyConnected ? "Not monitoring" : "Not monitoring. Connect the processors first (sidebar)."
        }
        var s = "Watching \(model.monitoredCount) of \(model.show.processors.count) processors, \(model.watchedCabinets) cabinets, every \(AppModel.intervalLabel(model.healthInterval))"
        if let t = model.lastHealthCheck { s += ". Last check \(Self.time.string(from: t))" }
        return s
    }
}

/// Every wall at its stage position, with missing and hot cabinets marked.
struct HealthMap: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { proxy in
            let ws = model.show.processors.map { StageGeometry.Wall(id: $0.id, x: $0.stageX, y: $0.stageY, layout: $0.layout) }
            let geo = StageGeometry(size: proxy.size, walls: ws)
            Canvas { ctx, _ in
                for w in ws {
                    let m = model.healthMarks(w.id)
                    var painter = WallPainter(geo: geo, wall: w, active: true, activePort: nil, showCableOrder: false,
                                              title: title(w.id))
                    painter.marks = m.marks
                    painter.crossed = m.crossed
                    painter.notes = m.notes
                    painter.draw(ctx)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func title(_ id: UUID) -> String {
        guard let p = model.processor(id) else { return "" }
        if !model.state(id).connected { return "\(p.name) (not connected)" }
        if model.healthError[id] != nil { return "\(p.name): not answering" }
        if let h = model.health[id] { return "\(p.name): \(h.answeringCards)/\(h.expectedCards)" }
        return p.name
    }
}

struct HealthLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            swatch(.red, "Not answering")
            swatch(.orange, "Too hot")
            swatch(.yellow, "Low voltage")
            swatch(.gray, "Processor not answering")
            Spacer()
            Text("Temperatures show on the cabinets when the map has room. Hover an output on the right for every reading.")
                .foregroundStyle(.secondary).lineLimit(1)
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    private func swatch(_ c: Color, _ s: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 3).fill(c.opacity(0.75)).frame(width: 12, height: 12)
            Text(s)
        }
    }
}

// MARK: - One processor

struct HealthTile: View {
    @EnvironmentObject var model: AppModel
    let processor: RigProcessor

    var body: some View {
        let id = processor.id
        let h = model.health[id]
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if !model.state(id).connected {
                    Text("Not connected.").foregroundStyle(.secondary)
                } else if !model.monitoring {
                    Text("Connected. Start monitoring to see it live.").foregroundStyle(.secondary)
                } else if let e = model.healthError[id] {
                    Label("Not answering: \(e)", systemImage: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red).lineLimit(3)
                } else if h == nil {
                    Text(model.state(id).busy ? "Busy, checking after it finishes…" : "Checking…").foregroundStyle(.secondary)
                }
                if let h {
                    let stale = model.healthError[id] != nil
                    if stale {
                        Text("Last good reading, from before it stopped answering:").font(.caption).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        input(h)
                        outputs(h)
                        extremes(h)
                    }
                    .opacity(stale ? 0.4 : 1)
                }
                ForEach(model.healthMismatch[id] ?? [], id: \.self) { n in
                    Label(n, systemImage: "arrow.left.arrow.right")
                        .font(.caption).foregroundStyle(.orange).lineLimit(2)
                }
                if !(model.healthMismatch[id] ?? []).isEmpty {
                    Text("Send the mapping, or read it back into the show, so the map shows the right cabinets.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                ForEach(Array((model.healthProblems[id] ?? []).enumerated()), id: \.offset) { _, p in
                    Label(p.message, systemImage: p.severity == .alarm ? "exclamationmark.triangle.fill" : "thermometer.high")
                        .font(.caption).foregroundStyle(p.severity == .alarm ? Color.red : Color.orange).lineLimit(3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Circle().fill(dot(model.healthLevel(id))).frame(width: 9, height: 9)
                Text(processor.name).fontWeight(.semibold)
                Spacer()
                if let h, model.healthError[id] == nil {
                    Text("\(h.answeringCards)/\(h.expectedCards) cabinets").monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
    }

    private func dot(_ l: AppModel.HealthLevel) -> Color {
        switch l {
        case .off: return .gray
        case .ok: return .green
        case .warning: return .orange
        case .alarm: return .red
        }
    }

    private func input(_ h: ProcessorHealth) -> some View {
        HStack(spacing: 6) {
            switch h.inputSignal {
            case .some(true): Image(systemName: "checkmark.circle.fill").foregroundStyle(.green); Text("Input signal")
            case .some(false): Image(systemName: "xmark.octagon.fill").foregroundStyle(.red); Text("No input signal").foregroundStyle(.red)
            case .none: Image(systemName: "questionmark.circle").foregroundStyle(.secondary); Text("Input unknown")
            }
            if let hz = h.refreshHz, h.inputSignal == true { Text(String(format: "%.1f Hz", hz)).foregroundStyle(.secondary) }
        }
        .font(.callout)
    }

    private func outputs(_ h: ProcessorHealth) -> some View {
        let missing = model.healthMissing[processor.id] ?? [:]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
            ForEach(h.ports, id: \.port) { p in
                let state = portState(p, missing: missing[p.port]?.count ?? 0)
                VStack(spacing: 1) {
                    Text("Out \(p.port + 1)").font(.caption2).foregroundStyle(.secondary)
                    Text(p.link == false && p.expected > 0 ? "no link" : "\(p.answering)/\(p.expected)")
                        .font(.system(.callout, design: .monospaced)).fontWeight(.semibold)
                    Text(p.maxTemperature.map { String(format: "%.0f°C", $0) } ?? " ")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(state.opacity(0.22)))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(state.opacity(0.7), lineWidth: 1))
                .help(detail(p))
            }
        }
    }

    private func portState(_ p: PortHealth, missing: Int) -> Color {
        if p.expected == 0 { return .gray }
        if p.link == false || missing > 0 { return .red }
        if p.answering < p.expected { return .yellow }   // a miss that hasn't counted as an alarm yet
        let ps = model.healthProblems[processor.id] ?? []
        if ps.contains(where: {
            if case .hot(let port, _) = $0.kind { return port == p.port }
            if case .lowVoltage(let port, _) = $0.kind { return port == p.port }
            return false
        }) { return .orange }
        return .green
    }

    private func detail(_ p: PortHealth) -> String {
        var lines = ["Output \(p.port + 1): \(p.answering) of \(p.expected) cabinets answering" + (p.link == false ? ", no link" : "")]
        for c in p.cards {
            var s = "  \(c.index + 1): " + (c.answered ? "ok" : "not answering")
            if let t = c.temperature { s += String(format: ", %.1f °C", t) }
            if let v = c.voltage { s += String(format: ", %.1f V", v) }
            lines.append(s)
        }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder private func extremes(_ h: ProcessorHealth) -> some View {
        let temps = h.ports.flatMap { p in p.cards.compactMap { c in c.temperature.map { (p.port, c.index, $0) } } }
        let volts = h.ports.flatMap { p in p.cards.compactMap { c in c.voltage.map { (p.port, c.index, $0) } } }
        if let hot = temps.max(by: { $0.2 < $1.2 }) {
            Text(String(format: "Hottest %.1f °C (output %d, cabinet %d)", hot.2, hot.0 + 1, hot.1 + 1)
                 + (volts.min(by: { $0.2 < $1.2 }).map { String(format: ". Lowest %.1f V", $0.2) } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
        } else if h.expectedCards > 0 {
            Text("The cards aren't reporting temperature or voltage.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Settings

struct HealthSettings: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Check every", selection: $model.healthInterval) {
                    ForEach([1.0, 2, 5, 10, 30], id: \.self) { Text(AppModel.intervalLabel($0)).tag($0) }
                }
                Stepper(value: $model.healthThresholds.maxTemperature, in: 40...100, step: 1) {
                    Text("Warn at \(Int(model.healthThresholds.maxTemperature)) °C")
                }
                Stepper(value: $model.healthThresholds.minVoltage, in: 3.0...5.5, step: 0.1) {
                    Text(String(format: "Warn below %.1f V", model.healthThresholds.minVoltage))
                }
                Stepper(value: $model.healthThresholds.missesBeforeAlarm, in: 1...5) {
                    Text(model.healthThresholds.missesBeforeAlarm == 1 ? "Alarm on the first missed check"
                         : "Alarm after \(model.healthThresholds.missesBeforeAlarm) missed checks in a row")
                }
                Divider()
                Toggle("Sound (repeats every 10 s until silenced)", isOn: $model.alarmSound)
                Toggle("macOS notifications", isOn: $model.alarmNotifications)
                Toggle("Start monitoring when NovaMac opens", isOn: $model.monitorOnLaunch)
                Text("The temperature and voltage limits are my starting points, not Novastar's. Check your cabinet maker's specs.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Alarms", systemImage: "bell")
        }
    }
}

// MARK: - Event log

struct HealthEventList: View {
    @EnvironmentObject var model: AppModel

    private static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Events").font(.headline)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.healthEventsText(), forType: .string)
                }
                .disabled(model.healthEvents.isEmpty)
                Button("Clear") { model.clearHealthEvents() }.disabled(model.healthEvents.isEmpty)
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    // Newest first, so the latest alarm is always on screen.
                    ForEach(model.healthEvents.reversed()) { e in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(Self.time.string(from: e.time)).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                            Image(systemName: icon(e.severity)).foregroundStyle(color(e.severity))
                            Text(e.message).font(.callout).lineLimit(2).textSelection(.enabled)
                        }
                    }
                    if model.healthEvents.isEmpty {
                        Text("Alarms, warnings and recoveries show up here with the time they happened.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.bottom, 8)
            }
        }
    }

    private func icon(_ s: HealthEvent.Severity) -> String {
        switch s {
        case .alarm: return "exclamationmark.triangle.fill"
        case .warning: return "thermometer.high"
        case .ok: return "checkmark.circle"
        }
    }

    private func color(_ s: HealthEvent.Severity) -> Color {
        switch s {
        case .alarm: return .red
        case .warning: return .orange
        case .ok: return .green
        }
    }
}

// MARK: - Banner on every page

struct HealthBanner: View {
    @EnvironmentObject var model: AppModel
    let problem: HealthProblem

    var body: some View {
        let more = model.activeProblemCount - 1
        HStack(spacing: 10) {
            Image(systemName: problem.severity == .alarm ? "exclamationmark.triangle.fill" : "thermometer.high")
            Text(problem.message).fontWeight(.semibold).lineLimit(1)
            if more > 0 { Text("+\(more) more").opacity(0.85) }
            Spacer()
            if !model.alarmsAcknowledged && model.activeAlarmCount > 0 {
                Button("Silence") { model.acknowledgeAlarms() }
            }
            if model.tab != .health {
                Button("Show") { model.tab = .health }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(problem.severity == .alarm ? Color.red : Color.orange)
    }
}
