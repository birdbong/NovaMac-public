import SwiftUI
import NovaKit

/// Test patterns, black, freeze, one output at a time, and walking a cable cabinet by cabinet.
struct TestView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Picker("Processor", selection: Binding(get: { model.selectedID }, set: { model.select($0) })) {
                        ForEach(model.show.processors) { p in Text(p.name).tag(p.id) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 200)
                    Spacer()
                    if model.isBusy { ProgressView().controlSize(.small) }
                    Text(model.isConnected ? model.status : "Not connected").font(.callout).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
                TestPreview()
                    .frame(minWidth: 320, maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
                Divider()
                Text(model.testStatus.isEmpty ? "Patterns come from the receiving cards themselves, so they show exactly how the cabinets are cabled, whatever the video input is doing." : model.testStatus)
                    .font(.callout).foregroundStyle(model.testStatus.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(3)
                    .layoutPriority(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            TestControls()
                .frame(width: 340)
                .frame(maxHeight: .infinity)
        }
    }
}

/// The selected processor's wall, with the soloed output or walked cabinet highlighted.
struct TestPreview: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { proxy in
            let w = StageGeometry.Wall(id: model.selectedID, x: 0, y: 0, layout: model.layout)
            let geo = StageGeometry(size: proxy.size, walls: [w], labelSpace: 0)
            Canvas { ctx, _ in
                let focus: Int? = model.walkActive ? model.walkPort : model.soloPort
                var painter = WallPainter(geo: geo, wall: w, active: true, activePort: focus,
                                          showCableOrder: true)
                if model.walkActive { painter.highlight = (model.walkPort, model.walkIndex) }
                painter.draw(ctx)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

struct TestControls: View {
    @EnvironmentObject var model: AppModel

    private let patterns: [TestPattern] = [.red, .green, .blue, .white, .horizontalLines, .verticalLines,
                                           .diagonalLines, .grayRamp, .aging]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !model.isConnected {
                    Label("Connect \(model.selected.name) first (sidebar).", systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(.secondary)
                }
                Button { model.allNormal() } label: {
                    Label("Everything back to video", systemImage: "play.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(!model.isConnected || model.isBusy)
                screen
                solo
                walk
                Text("All of this is live only. A power cycle clears it, and Save to processor puts every output back to video before saving.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
        }
        .disabled(!model.isConnected)
    }

    // Whole outputs

    private var screen: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Apply to", selection: $model.testScope) {
                    ForEach(TestScope.allCases) { Text($0.rawValue).tag($0) }
                }
                if model.testScope == .picked {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
                        ForEach(0..<model.testPortCount, id: \.self) { p in
                            Toggle("\(p + 1)", isOn: Binding(get: { model.testPicked.contains(p) },
                                                             set: { on in if on { model.testPicked.insert(p) } else { model.testPicked.remove(p) } }))
                                .toggleStyle(.checkbox)
                        }
                    }
                }
                HStack {
                    Button("Black") { model.applyBlackout(true) }
                    Button("Freeze") { model.applyFreeze(true) }
                    Button("Video") { model.applyPattern(.normal) }
                }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(patterns) { p in
                        Button(p.label) { model.applyPattern(p) }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .disabled(model.isBusy)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Patterns", systemImage: "square.grid.3x3.fill")
        }
    }

    // One output on, the rest black

    private var solo: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("Shows one output and blacks out the rest, so you can see exactly which cabinets it feeds.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Pattern", selection: $model.soloPattern) {
                    ForEach([TestPattern.white, .red, .green, .blue, .grayRamp]) { Text($0.label).tag($0) }
                }
                HStack {
                    Button { model.solo(model.soloPort - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(model.soloPort == 0)
                    Text("Output \(model.soloPort + 1)").monospacedDigit().frame(minWidth: 80)
                    Button { model.solo(model.soloPort + 1) } label: { Image(systemName: "chevron.right") }
                        .disabled(model.soloPort >= model.testPortCount - 1)
                    Spacer()
                    Button("Solo") { model.solo(model.soloPort) }.buttonStyle(.borderedProminent)
                }
                let n = model.layout.chain(model.soloPort).count
                Text(n == 0 ? "No cabinets on this output in the map." : "\(n) cabinets on this output in the map.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(model.isBusy)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Check one output", systemImage: "cable.connector")
        }
    }

    // Walk a cable

    private var walk: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("Turns one output red and one cabinet on it white, in cable order. Step through and compare the white cabinet with the highlighted one on the map.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Output", selection: $model.walkPort) {
                    ForEach(0..<model.testPortCount, id: \.self) { p in
                        Text("Output \(p + 1) (\(model.layout.chain(p).count))").tag(p)
                    }
                }
                let n = max(model.layout.chain(model.walkPort).count, 1)
                HStack {
                    Button { model.walk(port: model.walkPort, index: model.walkIndex - 1) } label: { Image(systemName: "chevron.left") }
                    Text(model.walkActive ? "Cabinet \(model.walkIndex + 1) of \(n)" : "Cabinet 1 of \(n)")
                        .monospacedDigit().frame(minWidth: 110)
                    Button { model.walk(port: model.walkPort, index: model.walkActive ? model.walkIndex + 1 : 0) } label: {
                        Image(systemName: "chevron.right")
                    }
                    Spacer()
                    Button(model.walkActive ? "Restart" : "Start") { model.walk(port: model.walkPort, index: 0) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .disabled(model.isBusy)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Walk a cable", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
        }
    }
}
