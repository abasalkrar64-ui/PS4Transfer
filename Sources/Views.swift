import SwiftUI

private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .binary) }
private func speed(_ v: Double) -> String { bytes(Int64(v)) + "/s" }
private func clock(_ s: Double?) -> String {
    guard let s, s.isFinite, s < 360_000 else { return "--:--" }
    let t = Int(s)
    return String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
}

struct TransferView: View {
    @EnvironmentObject var engine: Engine
    @State private var url = ""
    @State private var kind = PkgKind.base

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Mode", selection: $engine.mode) {
                        ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(engine.running)
                } footer: {
                    Text(engine.mode == .ftpCopy
                         ? "Streams the file through this iPhone to \(engine.preset.folder). Keep the app open."
                         : "The PS4 downloads the URL itself. Open Remote Package Installer on the PS4 first.")
                }

                Section("Live dashboard") {
                    let s = engine.stats
                    LabeledContent("State", value: s.state)
                    if !s.file.isEmpty { Text(s.file).font(.footnote).lineLimit(2) }
                    ProgressView(value: s.total > 0 ? min(1, Double(s.done) / Double(s.total)) : 0)
                    LabeledContent("Transferred", value: "\(bytes(s.done)) / \(bytes(s.total))")
                    LabeledContent(engine.mode == .ftpCopy ? "Download" : "PS4 download", value: speed(s.downSpeed))
                    if engine.mode == .ftpCopy {
                        LabeledContent("FTP upload", value: speed(s.upSpeed))
                        LabeledContent("Chunk", value: "\(s.chunk) / \(s.chunks)")
                    }
                    LabeledContent("ETA", value: clock(s.eta))
                }

                Section("Add package") {
                    TextField("https://…/game.pkg", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Type", selection: $kind) {
                        ForEach(PkgKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Button("Add to queue") { if engine.add(url, kind: kind) { url = "" } }
                }

                Section("Queue (swipe to delete, hold to move)") {
                    ForEach(engine.queue) { item in
                        VStack(alignment: .leading) {
                            Text("\(item.kind.rawValue) · \(item.state.rawValue)").font(.headline)
                            Text(item.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .onDelete { if !engine.running { engine.queue.remove(atOffsets: $0) } }
                    .onMove { if !engine.running { engine.queue.move(fromOffsets: $0, toOffset: $1) } }
                    Button("Sort: base, update, DLC") { engine.sortQueue() }.disabled(engine.running)
                }
            }
            .navigationTitle("PS4 Transfer")
            .safeAreaInset(edge: .bottom) {
                Button {
                    engine.running ? engine.stop() : engine.start()
                } label: {
                    Text(engine.running ? "Stop" : "Start queue").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding()
                .background(.ultraThinMaterial)
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var engine: Engine

    var body: some View {
        NavigationStack {
            Form {
                Section("Preset") {
                    Picker("Active", selection: $engine.selected) {
                        ForEach(Array(engine.presets.enumerated()), id: \.element.id) { item in Text(item.element.name).tag(item.offset) }
                    }
                    TextField("Name", text: $engine.preset.name)
                    Button("New preset") { engine.addPreset() }
                    Button("Delete preset", role: .destructive) { engine.deletePreset() }
                        .disabled(engine.presets.count < 2)
                }
                Section("Connection") {
                    field("PS4 IP") { TextField("192.168.1.50", text: $engine.preset.host).keyboardType(.numbersAndPunctuation) }
                    field("FTP port") { TextField("2121", value: $engine.preset.port, format: .number.grouping(.never)).keyboardType(.numberPad) }
                    field("User") { TextField("anonymous", text: $engine.preset.user) }
                    field("Password") {
                        SecureField("optional", text: $engine.password)
                            .onChange(of: engine.password) { _ in engine.savePassword() }
                    }
                    field("Folder") { TextField("/data/pkg", text: $engine.preset.folder) }
                    HStack {
                        Button("/data/pkg") { engine.preset.folder = "/data/pkg" }
                        Spacer()
                        Button("USB 0") { engine.preset.folder = "/mnt/usb0" }
                    }
                    .buttonStyle(.borderless)
                    field("Installer port") { TextField("12800", value: $engine.preset.rpiPort, format: .number.grouping(.never)).keyboardType(.numberPad) }
                    Button("Check connection") { Task { await engine.check() } }
                    Text(engine.reachability).font(.footnote).foregroundStyle(.secondary)
                }
                Section("Transfer") {
                    Stepper("Chunk: \(engine.options.chunkMB) MB", value: $engine.options.chunkMB, in: 2...8)
                    Stepper("Retries: \(engine.options.maxRetries)", value: $engine.options.maxRetries, in: 0...30)
                    Picker("Speed limit", selection: $engine.options.limitMBps) {
                        Text("Unlimited").tag(0.0)
                        ForEach([2.0, 5.0, 10.0, 20.0, 40.0], id: \.self) { Text("\(Int($0)) MB/s").tag($0) }
                    }
                    Toggle("Keep screen awake", isOn: $engine.options.keepAwake)
                    Toggle("Download to iPhone first", isOn: $engine.options.stageOnPhone)
                } footer: {
                    Text("Download to iPhone first keeps downloading in the background, but needs free space for the whole file.")
                }
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .navigationTitle("PS4")
            .disabled(engine.running)
        }
    }

    private func field<V: View>(_ label: String, @ViewBuilder content: () -> V) -> some View {
        HStack {
            Text(label)
            Spacer()
            content().multilineTextAlignment(.trailing)
        }
    }
}

struct LogView: View {
    @EnvironmentObject var engine: Engine

    var body: some View {
        NavigationStack {
            List(Array(engine.log.enumerated().reversed()), id: \.offset) { item in
                Text(item.element).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            .navigationTitle("Log")
            .toolbar {
                ShareLink(item: engine.log.joined(separator: "\n"))
                Button("Clear") { engine.log.removeAll() }
            }
        }
    }
}
