import SwiftUI
import AppKit
import NovaKit

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            ShowSidebar()
                .navigationSplitViewColumnWidth(min: 280, ideal: 310, max: 380)
        } detail: {
            VStack(spacing: 0) {
                if model.monitoring, let p = model.bannerProblem {
                    HealthBanner(problem: p)
                }
                Group {
                    switch model.tab {
                    case .processor:
                        ScrollView {
                            if model.isConnected {
                                DevicePanel().padding(20)
                            } else {
                                NotConnectedView().padding(40)
                            }
                        }
                    case .mapping:
                        MappingView()
                    case .test:
                        TestView()
                    case .health:
                        HealthView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.showLog {
                    Divider()
                    LogPanel().frame(height: 170)
                }
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("View", selection: $model.tab) {
                        ForEach(MainTab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 420)
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("New show") { model.newShow() }
                        Button("Open show…") { model.openShowFile() }
                        Button("Save show") { model.saveShowFile() }
                        Button("Save show as…") { model.saveShowFile(saveAs: true) }
                        Divider()
                        Button("Import a layout into \(model.selected.name)…") { model.importLayout() }
                        Button("Export \(model.selected.name)'s layout…") { model.exportLayout() }
                    } label: {
                        Label("Show", systemImage: "doc.on.doc")
                    }
                    .help("Open, save and import show files")
                }
                ToolbarItem(placement: .primaryAction) {
                    Toggle(isOn: $model.showLog) { Label("Packet log", systemImage: "list.bullet.rectangle") }
                        .help("Show or hide the packet log")
                }
            }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorText != nil }, set: { if !$0 { model.errorText = nil } }
        )) {
            Button("OK") { model.errorText = nil }
        } message: {
            Text(model.errorText ?? "")
        }
    }
}

// MARK: - Sidebar

struct ShowSidebar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section {
                TextField("Show name", text: $model.show.name)
                if let url = model.showFileURL {
                    Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                } else {
                    Text("Not saved to a file yet").font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Show")
            }

            Section {
                ForEach(model.show.processors) { p in processorRow(p) }
                HStack {
                    Menu {
                        Button("MCTRL4K") { model.addProcessor(modelID: 0x1103) }
                        Button("VX1000") { model.addProcessor(modelID: 0x620C) }
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                    .fixedSize()
                    Button(role: .destructive) { model.removeSelectedProcessor() } label: {
                        Label("Remove", systemImage: "minus")
                    }
                    .disabled(model.show.processors.count < 2)
                    Spacer()
                }
                HStack {
                    Button("Connect all") { model.connectAll() }
                    Button("Disconnect all") { model.disconnectAll() }.disabled(!model.anyConnected)
                }
                Toggle("Connect all when NovaMac opens", isOn: $model.connectOnLaunch)
                    .toggleStyle(.checkbox)
            } header: {
                Text("Processors")
            }

            ConnectionSection()
        }
        .formStyle(.grouped)
    }

    private func processorRow(_ p: RigProcessor) -> some View {
        let s = model.state(p.id)
        let alarm = model.healthProblems[p.id]?.first { $0.severity == .alarm }
        let color: Color = alarm != nil ? .red : (!s.problems.isEmpty ? .orange : (s.busy ? .yellow : (s.connected ? .green : .gray)))
        let isSel = p.id == model.selectedID
        return HStack(spacing: 8) {
            Circle().fill(color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(p.name).fontWeight(isSel ? .semibold : .regular)
                Text("\(p.model.name) · \(p.connection.summary)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let alarm {
                    Text(alarm.message).font(.caption2).foregroundStyle(Color.red).lineLimit(2)
                } else if s.busy || !s.problems.isEmpty {
                    Text(s.problems.first ?? s.status).font(.caption2).foregroundStyle(s.problems.isEmpty ? Color.secondary : Color.orange).lineLimit(2)
                }
            }
            Spacer()
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSel ? Color.accentColor.opacity(0.18) : .clear))
        .contentShape(Rectangle())
        .onTapGesture { model.select(p.id) }
    }
}

/// Connection settings for the selected processor.
struct ConnectionSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            TextField("Name", text: Binding(get: { model.selected.name },
                                           set: { model.show.processors[model.selectedIndex].name = $0 }))
            if !model.isConnected {
                Picker("Model", selection: Binding(get: { model.selected.modelID },
                                                   set: { model.show.processors[model.selectedIndex].modelID = $0 })) {
                    Text("MCTRL4K (16 outputs)").tag(UInt16(0x1103))
                    Text("VX1000 (10 outputs)").tag(UInt16(0x620C))
                }
            }
            Picker("Link", selection: $model.kind) {
                ForEach(LinkKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(model.isConnected)

            switch model.kind {
            case .network: networkFields
            case .serial: serialFields
            case .demo: demoFields
            }

            Stepper(value: Binding(get: { Int(model.selectedSender) }, set: { model.selectedSender = UInt8(max(0, min($0, 15))) }),
                    in: 0...15) {
                Text("Sender on this link: \(model.selectedSender)")
            }
            .help("0 unless processors are cascaded on one cable. Cascaded processors share one link: give each the same IP or port and a different sender number.")

            if model.isConnected {
                Button(role: .destructive) { model.disconnect() } label: {
                    Label("Disconnect", systemImage: "xmark.circle")
                }
            } else {
                Button { model.connect() } label: {
                    Label("Connect", systemImage: "bolt.horizontal.circle")
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(model.isBusy)
            }
            HStack(spacing: 6) {
                if model.isBusy { ProgressView().controlSize(.small) }
                Text(model.status).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.state(model.selectedID).problems, id: \.self) { p in
                Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
            if !model.state(model.selectedID).problems.isEmpty, model.currentSender != nil {
                Button("Remember this processor") { model.rememberIdentity() }
                    .help("This is the right box: store its model and serial number in the show")
            } else if !model.selected.expectedSerial.isEmpty {
                Text("Expects serial \(model.selected.expectedSerial)").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text(model.selected.name)
        }
    }

    @ViewBuilder private var networkFields: some View {
        TextField("IP address", text: $model.host, prompt: Text("192.168.0.10"))
            .disabled(model.isConnected)
        TextField("TCP port", text: $model.tcpPortText)
            .disabled(model.isConnected)
        Button {
            model.discover()
        } label: {
            if model.isDiscovering { Label("Searching…", systemImage: "antenna.radiowaves.left.and.right") }
            else { Label("Find on network", systemImage: "magnifyingglass") }
        }
        .disabled(model.isDiscovering || model.isConnected)
        ForEach(model.discovered, id: \.self) { d in
            Button {
                model.use(d)
            } label: {
                VStack(alignment: .leading) {
                    Text(d.endpoint).font(.system(.body, design: .monospaced))
                    if !d.info.isEmpty { Text(d.info).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .buttonStyle(.plain)
            .disabled(model.isConnected)
        }
    }

    @ViewBuilder private var serialFields: some View {
        if model.serialPorts.isEmpty {
            Text("No USB serial ports found. Plug in the processor's USB cable, then press Refresh. If it still doesn't show up, install the Silicon Labs CP210x driver. You can also type a path below.")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            Picker("Port", selection: $model.serialPath) {
                ForEach(model.serialPorts, id: \.self) { Text($0.replacingOccurrences(of: "/dev/", with: "")).tag($0) }
                if !model.serialPorts.contains(model.serialPath) && !model.serialPath.isEmpty {
                    Text("Custom path").tag(model.serialPath)
                }
            }
            .disabled(model.isConnected)
        }
        TextField("Path", text: $model.serialPath, prompt: Text("/dev/cu.SLAB_USBtoUART"))
            .font(.system(.body, design: .monospaced))
            .disabled(model.isConnected)
        Button { model.refreshSerialPorts() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
            .disabled(model.isConnected)
        Text("115200 baud, 8N1").font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var demoFields: some View {
        Picker("Pretend to be", selection: $model.demoModelID) {
            Text("MCTRL4K").tag(UInt16(0x1103))
            Text("VX1000").tag(UInt16(0x620C))
        }
        .disabled(model.isConnected)
        Text("A pretend processor inside the app, for trying things out without hardware.")
            .font(.callout).foregroundStyle(.secondary)
    }
}

// MARK: - Main area

struct NotConnectedView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.split.3x3").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Connect \(model.selected.name)").font(.title2)
            VStack(alignment: .leading, spacing: 6) {
                Text("• Each processor in the show has its own link, in the sidebar.")
                Text("• Network: the processor's Ethernet control port, TCP 5200. Use Find on network or type its IP.")
                Text("• USB serial: the USB cable to the processor (shows as a cu.SLAB or cu.usbserial port).")
                Text("• Demo: a pretend MCTRL4K or VX1000, no hardware needed.")
                Text("• Screen mapping works offline too, for planning layouts.")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 520, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
    }
}

struct DevicePanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            devices
            brightness
            saving
            registerReader
        }
        .frame(maxWidth: 760, alignment: .leading)
    }

    private var devices: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if model.senders.count > 1 {
                    Text("\(model.senders.count) senders answered on this link. This processor uses sender \(model.selectedSender); change it in the sidebar.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let d = model.currentSender {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        row("Model", d.model.name + String(format: "  (0x%04X)", d.model.id))
                        row("Name", d.name.isEmpty ? "—" : d.name)
                        row("Serial number", d.serialNumber.isEmpty ? "—" : d.serialNumber)
                        row("Outputs", d.model.ports.map { "\($0) ports" } ?? "unknown for this model")
                        row("Max packet", "\(d.maxPacketSize) bytes")
                        row("Sender index", "\(d.senderIndex)")
                    }
                } else {
                    Text("No sender \(model.selectedSender) on this link.").foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Label(model.selected.name, systemImage: "cpu")
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).textSelection(.enabled)
        }
    }

    private var brightness: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Slider(value: $model.brightnessPercent, in: 0...100, step: 1, onEditingChanged: { editing in
                        if !editing && model.applyOnRelease { model.applyBrightness() }
                    })
                    Text("\(Int(model.brightnessPercent))%")
                        .font(.system(.title3, design: .monospaced))
                        .frame(width: 64, alignment: .trailing)
                }
                HStack {
                    ForEach([0, 25, 50, 75, 100], id: \.self) { p in
                        Button("\(p)%") {
                            model.brightnessPercent = Double(p)
                            if model.applyOnRelease { model.applyBrightness() }
                        }
                    }
                    Spacer()
                    Text("= \(model.brightnessByte)/255").foregroundStyle(.secondary).font(.callout)
                }
                HStack {
                    Text("Output ports")
                    TextField("e.g. 0-15", text: $model.portsText).frame(width: 140)
                    Button("All") { model.resetPortsText() }.disabled(model.currentSender?.model.ports == nil)
                    Spacer()
                    Toggle("Apply when I let go", isOn: $model.applyOnRelease).toggleStyle(.checkbox)
                }
                HStack {
                    Button { model.applyBrightness() } label: { Label("Apply", systemImage: "sun.max") }
                        .keyboardShortcut("b", modifiers: [.command])
                        .disabled(model.isBusy)
                    Button { model.readBrightness() } label: { Label("Read current", systemImage: "arrow.down.circle") }
                        .disabled(model.isBusy)
                }
                if !model.brightnessResult.isEmpty {
                    Text(model.brightnessResult).font(.callout).textSelection(.enabled)
                }
                Text("Brightness goes live right away. Use Save to processor below to keep it after a power cycle. The last level you apply is also stored in the show.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(6)
        } label: {
            Label("Brightness", systemImage: "sun.max")
        }
    }

    private var saving: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("Keeps everything this processor is running now (mapping and brightness) after a power cycle.")
                    .font(.callout)
                Button { model.showSaveConfirm = true } label: { Label("Save to processor…", systemImage: "externaldrive.badge.checkmark") }
                    .disabled(model.isBusy)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Label("Save", systemImage: "externaldrive")
        }
        .alert("Save to \(model.selected.name)?", isPresented: $model.showSaveConfirm) {
            Button("Save") { model.saveToProcessor() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.saveSummary)
        }
    }

    private var registerReader: some View {
        GroupBox {
            DisclosureGroup("Read a register (advanced, read only)") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TextField("Address", text: $model.regAddress).frame(width: 130)
                        TextField("Bytes", text: $model.regLength).frame(width: 60)
                        Toggle("Receiving card", isOn: $model.regReceivingCard).toggleStyle(.checkbox)
                        if model.regReceivingCard {
                            TextField("Port", text: $model.regPort).frame(width: 50)
                            TextField("Card", text: $model.regCard).frame(width: 60)
                        }
                        Button("Read") { model.readRegister() }.disabled(model.isBusy)
                    }
                    if !model.regResult.isEmpty {
                        Text(model.regResult)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("Known: 0x00000002 model ID (2), 0x00000016 serial (8), 0x14000000 name block (88), 0x02000001 brightness on a receiving card (1).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
            .padding(6)
        } label: {
            Label("Registers", systemImage: "memorychip")
        }
    }
}

// MARK: - Packet log

struct LogPanel: View {
    @EnvironmentObject var model: AppModel
    private static let time: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Packet log").font(.headline)
                Spacer()
                Toggle("Record", isOn: $model.logEnabled).toggleStyle(.checkbox)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.logText(), forType: .string)
                }
                Button("Clear") { model.log.removeAll() }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(model.log) { line in
                            HStack(alignment: .top, spacing: 8) {
                                Text(Self.time.string(from: line.time)).foregroundStyle(.secondary)
                                Text(line.source).foregroundStyle(.secondary).lineLimit(1).frame(width: 110, alignment: .leading)
                                Text(line.direction).foregroundStyle(color(line.direction)).frame(width: 22, alignment: .leading)
                                Text(line.text).textSelection(.enabled)
                            }
                            .font(.system(size: 11, design: .monospaced))
                            .id(line.id)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.log.count) { _ in
                    if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func color(_ d: String) -> Color {
        switch d {
        case "TX": return .blue
        case "RX": return .green
        default: return .secondary
        }
    }
}
