import Foundation
import SwiftUI
import NovaKit

enum MainTab: String, CaseIterable, Identifiable {
    case processor = "Processor"
    case mapping = "Screen mapping"
    case test = "Test"
    case health = "Health"
    var id: String { rawValue }
}

extension LinkKind {
    var label: String {
        switch self {
        case .network: return "Network"
        case .serial: return "USB serial"
        case .demo: return "Demo"
        }
    }
}

struct LogLine: Identifiable {
    let id = UUID()
    let time: Date
    let source: String
    let direction: String
    let text: String
}

/// Owns one NovaClient (one link) and the one queue all its I/O runs on.
final class DeviceSession: @unchecked Sendable {
    let client: NovaClient
    let label: String
    private let queue: DispatchQueue

    init(client: NovaClient, label: String) {
        self.client = client
        self.label = label
        queue = DispatchQueue(label: "novamac.io.\(label)")
    }

    func run<T>(_ work: @escaping (NovaClient) throws -> T, done: @escaping @MainActor (Result<T, Error>) -> Void) {
        queue.async {
            let r = Result { try work(self.client) }
            Task { @MainActor in done(r) }
        }
    }
}

/// What we know right now about one processor in the show.
struct LiveState {
    var connected = false
    var busy = false
    var status = "Not connected"
    var senders: [DeviceIdentity] = []
    var problems: [String] = []
}

@MainActor
final class AppModel: ObservableObject {
    static let defaults = UserDefaults.standard

    // Which page the main area shows. (Kept here, not in @State: with only the Command Line
    // Tools, the SwiftUI macro plugin behind @State is missing.)
    @Published var tab: MainTab = MainTab(rawValue: UserDefaults.standard.string(forKey: "mainTab") ?? "") ?? .processor {
        didSet { Self.defaults.set(tab.rawValue, forKey: "mainTab") }
    }

    // MARK: The show (kept between launches)

    @Published var show: ShowFile = AppModel.loadSavedShow() {
        didSet { saveShowToDefaults() }
    }
    @Published var showFileURL: URL? = UserDefaults.standard.string(forKey: "showFilePath").map { URL(fileURLWithPath: $0) } {
        didSet { Self.defaults.set(showFileURL?.path, forKey: "showFilePath") }
    }
    @Published var selectedID: UUID = UUID()
    @Published var live: [UUID: LiveState] = [:]
    /// Open links by connection key, and which processors use each.
    var links: [String: DeviceSession] = [:]
    var linkUsers: [String: Set<UUID>] = [:]

    // Network and serial helpers
    @Published var serialPorts: [String] = []
    @Published var discovered: [DiscoveredDevice] = []
    @Published var isDiscovering = false
    @Published var errorText: String?
    @Published var connectOnLaunch: Bool = UserDefaults.standard.bool(forKey: "connectOnLaunch") {
        didSet { Self.defaults.set(connectOnLaunch, forKey: "connectOnLaunch") }
    }

    // Brightness
    @Published var brightnessPercent: Double = 100
    @Published var applyOnRelease = false
    @Published var portsText = ""
    @Published var brightnessResult = ""

    // Register reader (read only)
    @Published var regAddress = "0x00000002"
    @Published var regLength = "2"
    @Published var regReceivingCard = false
    @Published var regPort = "0"
    @Published var regCard = "0"
    @Published var regResult = ""

    // Screen mapping
    @Published var activePort = 0
    @Published var mappingPattern = WiringPattern()
    @Published var perPort = 8
    @Published var showCableOrder = true
    @Published var showAllWalls = true
    @Published var mappingStatus = ""
    @Published var mappingStepLabel = ""
    @Published var showSendConfirm = false
    @Published var showSendAllConfirm = false
    @Published var showSaveConfirm = false
    @Published var fillFromCol = 1
    @Published var fillToCol = 1
    @Published var fillFromRow = 1
    @Published var fillToRow = 1
    var layoutUndo: [(UUID, ScreenLayout)] = []
    var sendAllResults: [UUID: String] = [:]
    let mappingCancel = CancelFlag()

    // Test page
    @Published var testScope: TestScope = .wired
    @Published var testPicked: Set<Int> = []
    @Published var soloPort = 0
    @Published var soloPattern: TestPattern = .white
    @Published var walkPort = 0
    @Published var walkIndex = 0
    @Published var walkActive = false
    @Published var testStatus = ""

    // Health monitor
    @Published var monitoring = false
    @Published var healthInterval: Double = UserDefaults.standard.object(forKey: "healthInterval") as? Double ?? 2 {
        didSet {
            Self.defaults.set(healthInterval, forKey: "healthInterval")
            if monitoring { startHealthTimer() }
        }
    }
    @Published var healthThresholds: HealthThresholds = AppModel.loadThresholds() {
        didSet {
            healthTracker.thresholds = healthThresholds
            if let d = try? JSONEncoder().encode(healthThresholds) { Self.defaults.set(d, forKey: "healthThresholds") }
        }
    }
    @Published var health: [UUID: ProcessorHealth] = [:]
    @Published var healthError: [UUID: String] = [:]
    @Published var healthProblems: [UUID: [HealthProblem]] = [:]
    @Published var healthMissing: [UUID: [Int: Set<Int>]] = [:]
    @Published var healthMismatch: [UUID: [String]] = [:]
    @Published var healthEvents: [HealthEvent] = []
    @Published var lastHealthCheck: Date?
    @Published var alarmsAcknowledged = true
    @Published var alarmSound: Bool = UserDefaults.standard.object(forKey: "alarmSound") as? Bool ?? true {
        didSet { Self.defaults.set(alarmSound, forKey: "alarmSound") }
    }
    @Published var alarmNotifications: Bool = UserDefaults.standard.object(forKey: "alarmNotifications") as? Bool ?? true {
        didSet {
            Self.defaults.set(alarmNotifications, forKey: "alarmNotifications")
            if alarmNotifications { requestNotificationPermission() }
        }
    }
    @Published var monitorOnLaunch: Bool = UserDefaults.standard.bool(forKey: "monitorOnLaunch") {
        didSet { Self.defaults.set(monitorOnLaunch, forKey: "monitorOnLaunch") }
    }
    let healthTracker = HealthTracker()
    var healthTimer: Timer?
    var healthInFlight: Set<UUID> = []
    /// No health checks on a processor until this time: just after a send, save or test, cards can be busy.
    var healthHoldUntil: [UUID: Date] = [:]
    var lastAlarmBeep = Date.distantPast

    // Packet log
    @Published var log: [LogLine] = []
    @Published var logEnabled = true
    @Published var showLog: Bool = UserDefaults.standard.object(forKey: "showLog") as? Bool ?? true {
        didSet { Self.defaults.set(showLog, forKey: "showLog") }
    }

    init() {
        if show.processors.isEmpty { show = ShowFile.starter() }
        selectedID = show.processors[0].id
        refreshSerialPorts()
        healthTracker.thresholds = healthThresholds
        if connectOnLaunch {
            DispatchQueue.main.async { [weak self] in self?.connectAll() }
        }
        if monitorOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.startMonitoring() }
        }
    }

    static func loadThresholds() -> HealthThresholds {
        guard let d = UserDefaults.standard.data(forKey: "healthThresholds"),
              let t = try? JSONDecoder().decode(HealthThresholds.self, from: d) else { return HealthThresholds() }
        return t
    }

    // MARK: Show storage

    static func loadSavedShow() -> ShowFile {
        if let d = UserDefaults.standard.data(forKey: "showFile"), let s = try? ShowFile.decode(d) { return s }
        // First launch after 0.2: bring the single saved layout along as the first processor.
        if let d = UserDefaults.standard.data(forKey: "mappingLayout"), let l = try? JSONDecoder().decode(ScreenLayout.self, from: d) {
            var s = ShowFile.starter()
            s.processors[0].layout = l
            return s
        }
        return ShowFile.starter()
    }

    func saveShowToDefaults() {
        if let d = try? show.encoded() { Self.defaults.set(d, forKey: "showFile") }
    }

    // MARK: The selected processor

    var selectedIndex: Int {
        show.processors.firstIndex { $0.id == selectedID } ?? 0
    }

    var selected: RigProcessor {
        get { show.processors[selectedIndex] }
        set { show.processors[selectedIndex] = newValue }
    }

    var layout: ScreenLayout {
        get { selected.layout }
        set { show.processors[selectedIndex].layout = newValue }
    }

    func state(_ id: UUID) -> LiveState { live[id] ?? LiveState() }
    func processor(_ id: UUID) -> RigProcessor? { show.processors.first { $0.id == id } }
    func linkKey(_ p: RigProcessor) -> String { p.connection.key(for: p.id) }
    func session(for id: UUID) -> DeviceSession? {
        guard let p = processor(id), state(id).connected else { return nil }
        return links[linkKey(p)]
    }
    func identity(_ id: UUID) -> DeviceIdentity? {
        guard let p = processor(id) else { return nil }
        return state(id).senders.first { $0.senderIndex == p.senderIndex }
    }

    var isConnected: Bool { state(selectedID).connected }
    var isBusy: Bool { state(selectedID).busy }
    var status: String { state(selectedID).status }
    var senders: [DeviceIdentity] { state(selectedID).senders }
    var currentSender: DeviceIdentity? { identity(selectedID) }
    var session: DeviceSession? { session(for: selectedID) }
    var anyConnected: Bool { show.processors.contains { state($0.id).connected } }

    var selectedSender: UInt8 {
        get { selected.senderIndex }
        set { show.processors[selectedIndex].senderIndex = newValue; checkIdentity(selectedID) }
    }

    // Connection fields of the selected processor (bound by the sidebar)
    var kind: LinkKind {
        get { selected.connection.kind }
        set { show.processors[selectedIndex].connection.kind = newValue }
    }
    var host: String {
        get { selected.connection.host }
        set { show.processors[selectedIndex].connection.host = newValue }
    }
    var tcpPortText: String {
        get { String(selected.connection.tcpPort) }
        set { if let v = UInt16(newValue) { show.processors[selectedIndex].connection.tcpPort = v } }
    }
    var serialPath: String {
        get { selected.connection.serialPath }
        set { show.processors[selectedIndex].connection.serialPath = newValue }
    }
    var demoModelID: UInt16 {
        get { selected.connection.demoModelID }
        set {
            show.processors[selectedIndex].connection.demoModelID = newValue
            show.processors[selectedIndex].modelID = newValue
        }
    }

    func update(_ id: UUID, _ change: (inout LiveState) -> Void) {
        var s = state(id)
        change(&s)
        live[id] = s
    }

    // MARK: Processors in the show

    func addProcessor(modelID: UInt16) {
        let pos = show.nextStagePosition()
        let n = show.processors.filter { $0.modelID == modelID }.count
        let name = NovaModel(id: modelID).name + (n > 0 ? " \(n + 1)" : "")
        var conn = ConnectionSpec()
        conn.demoModelID = modelID
        let p = RigProcessor(name: name, connection: conn, modelID: modelID,
                             layout: ScreenLayout(name: name + " wall"), stageX: pos.x, stageY: pos.y)
        show.processors.append(p)
        selectedID = p.id
    }

    func removeSelectedProcessor() {
        guard show.processors.count > 1 else {
            errorText = "A show needs at least one processor."
            return
        }
        let id = selectedID
        disconnect(id)
        show.processors.removeAll { $0.id == id }
        live[id] = nil
        selectedID = show.processors[0].id
    }

    func select(_ id: UUID) {
        selectedID = id
        if activePort >= mappingPortCount { activePort = 0 }
        resetPortsText()
    }

    /// Remembers the connected box's model and serial number in the show.
    func rememberIdentity() {
        guard let id = currentSender else { return }
        show.processors[selectedIndex].modelID = id.model.id
        show.processors[selectedIndex].expectedSerial = id.serialNumber
        checkIdentity(selectedID)
    }

    func checkIdentity(_ id: UUID) {
        guard let p = processor(id) else { return }
        if let ident = identity(id) {
            update(id) { $0.problems = p.check(ident).problems }
        } else if state(id).connected {
            update(id) { $0.problems = ["\(p.name): no sender \(p.senderIndex) on this link"] }
        }
    }

    // MARK: Connection

    func refreshSerialPorts() {
        serialPorts = SerialTransport.availablePorts()
        // Keep a path the user typed (e.g. novasim's /dev/ttys pty); otherwise pick the likeliest port.
        if kind == .serial && serialPath.isEmpty {
            serialPath = serialPorts.first { $0.contains("SLAB") } ?? serialPorts.first ?? ""
        }
    }

    func discover() {
        isDiscovering = true
        discovered = []
        let target = host.trimmingCharacters(in: .whitespaces)
        DispatchQueue.global().async {
            // Broadcast first; if nothing answers and an IP is typed, ask it directly.
            var found = (try? LANDiscovery.discover(wait: 2)) ?? []
            if found.isEmpty, !target.isEmpty { found = (try? LANDiscovery.discover(targetIP: target, wait: 1.5)) ?? [] }
            let result = found
            Task { @MainActor in
                let found = result
                self.discovered = found
                self.isDiscovering = false
                self.mappingStatus = found.isEmpty ? "No devices answered on the network" : "Found \(found.count) on the network"
            }
        }
    }

    func use(_ d: DiscoveredDevice) {
        host = d.ip
        tcpPortText = String(d.port)
    }

    func connect() { connect(selectedID) }

    func connectAll() {
        for p in show.processors where !state(p.id).connected && !state(p.id).busy { connect(p.id) }
    }

    func connect(_ id: UUID) {
        guard let p = processor(id), !state(id).busy, !state(id).connected else { return }
        switch p.connection.kind {
        case .network where p.connection.host.trimmingCharacters(in: .whitespaces).isEmpty:
            errorText = "\(p.name): enter the processor's IP address, or use Find on network."
            return
        case .serial where p.connection.serialPath.isEmpty:
            errorText = "\(p.name): no serial port selected. Plug in the USB cable and press Refresh."
            return
        default: break
        }
        let key = linkKey(p)
        let s: DeviceSession
        let isNew: Bool
        if let existing = links[key] {
            s = existing; isNew = false
        } else {
            let client = NovaClient(transport: p.connection.makeTransport())
            let label = p.connection.summary
            client.onLog = { [weak self] e in
                Task { @MainActor in self?.appendLog(e, source: label) }
            }
            s = DeviceSession(client: client, label: label)
            isNew = true
        }
        update(id) { $0.busy = true; $0.status = "Connecting to \(s.client.transport.label)…" }
        s.run({ c -> [DeviceIdentity] in
            if isNew {
                try c.open()
                try c.arrangeAddresses()
            }
            let found = c.identifyAll()
            if found.isEmpty {
                if isNew { c.close() }
                throw NovaError.badReply("connected, but no processor answered the identify request")
            }
            return found
        }, done: { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let found):
                self.links[key] = s
                self.linkUsers[key, default: []].insert(id)
                // Everyone on this link sees the same senders.
                for other in self.linkUsers[key] ?? [] {
                    self.update(other) { $0.senders = found }
                }
                self.update(id) {
                    $0.connected = true; $0.busy = false
                    $0.status = "Connected to \(s.client.transport.label)"
                }
                // First connection: remember the box, so a wrong one is caught next time.
                if let ident = self.identity(id), let i = self.show.processors.firstIndex(where: { $0.id == id }),
                   self.show.processors[i].expectedSerial.isEmpty, ident.model.id == self.show.processors[i].modelID {
                    self.show.processors[i].expectedSerial = ident.serialNumber
                }
                self.checkIdentity(id)
                if id == self.selectedID {
                    if self.activePort >= self.mappingPortCount { self.activePort = 0 }
                    self.resetPortsText()
                    self.readBrightness()
                }
            case .failure(let e):
                self.update(id) { $0.busy = false; $0.status = "Not connected" }
                self.errorText = "\(p.name): \(e)"
            }
        })
    }

    func disconnect() { disconnect(selectedID) }

    func disconnectAll() { for p in show.processors { disconnect(p.id) } }

    func disconnect(_ id: UUID) {
        guard let p = processor(id) else { return }
        let key = linkKey(p)
        linkUsers[key]?.remove(id)
        if linkUsers[key]?.isEmpty ?? true, let s = links[key] {
            s.run({ $0.close() }, done: { _ in })
            links[key] = nil
            linkUsers[key] = nil
        }
        live[id] = LiveState()
        clearHealth(id)
        if id == selectedID {
            brightnessResult = ""
            regResult = ""
        }
    }

    /// Runs work on the selected processor's link with its busy flag set.
    func runSelected<T>(_ work: @escaping (NovaClient, RigProcessor, DeviceIdentity) throws -> T,
                        done: @escaping @MainActor (Result<T, Error>) -> Void) {
        run(on: selectedID, work, done: done)
    }

    func run<T>(on id: UUID, _ work: @escaping (NovaClient, RigProcessor, DeviceIdentity) throws -> T,
                done: @escaping @MainActor (Result<T, Error>) -> Void) {
        guard let s = session(for: id), let p = processor(id), !state(id).busy else { return }
        guard let ident = identity(id) else {
            errorText = "\(p.name): sender \(p.senderIndex) isn't on this link."
            return
        }
        update(id) { $0.busy = true }
        s.run({ c in try work(c, p, ident) }, done: { [weak self] r in
            self?.update(id) { $0.busy = false }
            // Give the cards a moment after a send or save before checking them again.
            self?.healthHoldUntil[id] = Date().addingTimeInterval(3)
            done(r)
        })
    }

    // MARK: Brightness

    func resetPortsText() {
        if let n = currentSender?.model.ports ?? selected.model.ports { portsText = "0-\(n - 1)" } else { portsText = "" }
    }

    /// Parses "0-15" or "0,2,5" into port indexes.
    func parsedPorts() -> [UInt8]? {
        let t = portsText.replacingOccurrences(of: " ", with: "")
        guard !t.isEmpty else { return nil }
        var out: [UInt8] = []
        for part in t.split(separator: ",") {
            if part.contains("-") {
                let ends = part.split(separator: "-").compactMap { UInt8($0) }
                guard ends.count == 2, ends[0] <= ends[1] else { return nil }
                out += Array(ends[0]...ends[1])
            } else if let v = UInt8(part) { out.append(v) } else { return nil }
        }
        return out.isEmpty ? nil : out
    }

    var brightnessByte: UInt8 { UInt8((brightnessPercent / 100 * 255).rounded()) }

    func readBrightness() {
        let port = parsedPorts()?.first ?? selected.wiredPorts.first ?? 0
        let id = selectedID
        runSelected({ c, p, _ in try c.readBrightness(sender: p.senderIndex, port: port) }, done: { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let v):
                if id == self.selectedID {
                    self.brightnessPercent = (Double(v) / 255 * 100).rounded()
                    self.brightnessResult = "Read \(Int(self.brightnessPercent))% (\(v)/255) from port \(port)"
                }
            case .failure(let e):
                self.brightnessResult = "Couldn't read brightness: \(e)"
            }
        })
    }

    func applyBrightness() {
        guard let ports = parsedPorts() else {
            errorText = "Enter the output ports to change, like 0-15 or 0,1,2."
            return
        }
        let value = brightnessByte
        let pct = Int(brightnessPercent)
        let id = selectedID
        runSelected({ c, p, _ in c.setBrightness(value, sender: p.senderIndex, ports: ports) }, done: { [weak self] r in
            guard let self, case .success(let results) = r else { return }
            let failed = results.filter { $0.error != nil }
            if failed.isEmpty {
                self.brightnessResult = "Set \(pct)% on all \(results.count) ports. Live only until you save."
                // Keep it in the show so Send all puts it back.
                if let i = self.show.processors.firstIndex(where: { $0.id == id }) { self.show.processors[i].brightness = value }
            } else {
                let list = failed.map { "port \($0.port): \($0.error!)" }.joined(separator: "\n")
                self.brightnessResult = "Set \(pct)% on \(results.count - failed.count) of \(results.count) ports.\n\(list)"
            }
        })
    }

    // MARK: Register reader

    func readRegister() {
        let a = regAddress.lowercased().replacingOccurrences(of: "0x", with: "").trimmingCharacters(in: .whitespaces)
        guard let addr = UInt32(a, radix: 16), let len = UInt16(regLength), len > 0, len <= 1024 else {
            regResult = "Address must be hex (like 0x00000002) and length 1-1024."
            return
        }
        let card = regReceivingCard
        let port = UInt8(regPort) ?? 0
        let cardIndex = UInt16(regCard) ?? 0
        runSelected({ c, p, _ in
            try c.readRegister(addr, length: len, sender: p.senderIndex, deviceType: card ? .receivingCard : .sender,
                               port: port, card: cardIndex)
        }, done: { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let b): self.regResult = Self.hexDump(b)
            case .failure(let e): self.regResult = "\(e)"
            }
        })
    }

    static func hexDump(_ b: [UInt8]) -> String {
        stride(from: 0, to: b.count, by: 16).map { i in
            let row = b[i..<min(i + 16, b.count)]
            let hex = row.map { String(format: "%02X", $0) }.joined(separator: " ")
            let ascii = String(row.map { (0x20...0x7E).contains($0) ? Character(UnicodeScalar($0)) : "." })
            return String(format: "%04X  ", i) + hex.padding(toLength: 48, withPad: " ", startingAt: 0) + " " + ascii
        }.joined(separator: "\n")
    }

    // MARK: Log

    private func appendLog(_ e: PacketLogEntry, source: String) {
        guard logEnabled else { return }
        log.append(LogLine(time: e.time, source: source, direction: e.direction.rawValue, text: e.text))
        if log.count > 800 { log.removeFirst(log.count - 800) }
    }

    func logText() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        return log.map { "\(f.string(from: $0.time)) [\($0.source)] \($0.direction) \($0.text)" }.joined(separator: "\n")
    }
}
