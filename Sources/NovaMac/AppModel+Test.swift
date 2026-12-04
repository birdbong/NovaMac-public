import Foundation
import NovaKit

enum TestScope: String, CaseIterable, Identifiable {
    case wired = "Wired outputs"
    case all = "All outputs"
    case picked = "Picked outputs"
    var id: String { rawValue }
}

extension AppModel {
    /// Outputs the processor has (connected model first, then the show's model).
    var testPortCount: Int { mappingPortCount }

    var testPorts: [UInt8] {
        switch testScope {
        case .wired: return selected.wiredPorts
        case .all: return (0..<testPortCount).map { UInt8($0) }
        case .picked: return testPicked.sorted().filter { $0 < testPortCount }.map { UInt8($0) }
        }
    }

    private func report(_ what: String, _ r: Result<[NovaClient.PortResult], Error>) {
        switch r {
        case .success(let res):
            let bad = res.filter { $0.error != nil }
            testStatus = bad.isEmpty
                ? "\(what) on \(res.count) outputs. Live only."
                : "\(what): \(res.count - bad.count) of \(res.count) outputs. " + bad.map { "Output \(Int($0.port) + 1): \($0.error!)" }.joined(separator: "; ")
        case .failure(let e):
            testStatus = "\(what) failed: \(e)"
        }
    }

    func applyPattern(_ pattern: TestPattern) {
        let ports = testPorts
        guard !ports.isEmpty else { testStatus = "No outputs picked."; return }
        walkActive = false
        runSelected({ c, p, _ in c.eachPort(ports) { try c.setTestPattern(pattern, sender: p.senderIndex, port: $0) } },
                    done: { [weak self] r in self?.report(pattern.label, r) })
    }

    func applyBlackout(_ on: Bool) {
        let ports = testPorts
        guard !ports.isEmpty else { testStatus = "No outputs picked."; return }
        runSelected({ c, p, _ in c.eachPort(ports) { try c.setBlackout(on, sender: p.senderIndex, port: $0) } },
                    done: { [weak self] r in self?.report(on ? "Black" : "Unblack", r) })
    }

    func applyFreeze(_ on: Bool) {
        let ports = testPorts
        guard !ports.isEmpty else { testStatus = "No outputs picked."; return }
        runSelected({ c, p, _ in c.eachPort(ports) { try c.setFreeze(on, sender: p.senderIndex, port: $0) } },
                    done: { [weak self] r in self?.report(on ? "Freeze" : "Unfreeze", r) })
    }

    /// Every output back to video: unfreeze, no test pattern, unblack.
    func allNormal() {
        let ports = (0..<testPortCount).map { UInt8($0) }
        walkActive = false
        runSelected({ c, p, _ in c.eachPort(ports) { try c.setNormal(sender: p.senderIndex, port: $0) } },
                    done: { [weak self] r in self?.report("Back to video", r) })
    }

    /// One output shows the pattern, every other output goes black.
    func solo(_ port: Int) {
        soloPort = max(0, min(port, testPortCount - 1))
        walkActive = false
        let target = UInt8(soloPort), pattern = soloPattern
        let ports = (0..<testPortCount).map { UInt8($0) }
        runSelected({ c, p, _ in
            c.eachPort(ports) { q in
                if q == target { try c.setTestPattern(pattern, sender: p.senderIndex, port: q) }
                else { try c.setBlackout(true, sender: p.senderIndex, port: q) }
            }
        }, done: { [weak self] r in
            guard let self else { return }
            self.report("Output \(Int(target) + 1) solo (\(pattern.label.lowercased()), others black)", r)
        })
    }

    /// Walks one cable: the whole output red, one cabinet white. Compare the white cabinet with the map.
    func walk(port: Int, index: Int) {
        let chain = selected.layout.chain(port)
        let count = max(chain.count, 1)
        walkPort = port
        walkIndex = (index % count + count) % count
        walkActive = true
        let card = UInt16(walkIndex), q = UInt8(port)
        runSelected({ c, p, _ in
            try c.setTestPattern(.red, sender: p.senderIndex, port: q)
            try c.setTestPattern(.white, sender: p.senderIndex, port: q, card: card)
        }, done: { [weak self] r in
            guard let self else { return }
            switch r {
            case .success:
                if chain.indices.contains(Int(card)) {
                    let cell = chain[Int(card)]
                    self.testStatus = "Output \(port + 1), cabinet \(Int(card) + 1) of \(chain.count) is white. On the map it's column \(cell.col + 1), row \(cell.row + 1)."
                } else {
                    self.testStatus = "Output \(port + 1), card \(Int(card) + 1) is white. This output has no cabinets on the map."
                }
            case .failure(let e):
                self.testStatus = "Walk failed: \(e)"
            }
        })
    }
}
