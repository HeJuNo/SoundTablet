import SwiftUI

/// Settings applied to every newly imported track.
struct DefaultsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var choosingStudio = false
    @State private var studioResult: String?

    var body: some View {
        @Bindable var m = model
        NavigationStack {
            Form {
                Section("New tracks start with") {
                    HStack { Text("Volume"); Slider(value: $m.defaults.volume, in: 0...1) }
                    Toggle("Loop", isOn: $m.defaults.loop)
                    Toggle("Solo", isOn: $m.defaults.solo)
                    Stepper("Fade in: \(m.defaults.fadeIn, specifier: "%.1f") s", value: $m.defaults.fadeIn, in: 0...10, step: 0.5)
                    Stepper("Fade out: \(m.defaults.fadeOut, specifier: "%.1f") s", value: $m.defaults.fadeOut, in: 0...10, step: 0.5)
                }
                Section {
                    Button("Scan library and match volume", systemImage: "waveform.badge.magnifyingglass") {
                        Task { await model.scanLibrary() }
                    }
                    .disabled(model.loudnessProgress != nil || model.boards.isEmpty)
                    if let p = model.loudnessProgress {
                        ProgressView(value: Double(p.done), total: Double(max(p.total, 1))) {
                            Text("Measuring \(p.done + 1) of \(p.total)…")
                        }
                    } else if model.referenceDB != nil {
                        Text("Every button plays at the same volume; the quietest button sets the level. New buttons join automatically. Scan again after deleting files.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("Measures every button and turns each one to the volume of all the others. New buttons join automatically.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text("Volume matching") }
                Section("Display") {
                    VStack(alignment: .leading) {
                        HStack { Text("Button size"); Spacer(); Text("\(Int(m.tileMinWidth)) pt").foregroundStyle(.secondary).monospacedDigit() }
                        Slider(value: $m.tileMinWidth, in: AppModel.tileWidthRange, step: 10) {
                            Text("Button size")
                        } minimumValueLabel: { Image(systemName: "square.grid.3x3").accessibilityHidden(true) }
                          maximumValueLabel: { Image(systemName: "square.grid.2x2").accessibilityHidden(true) }
                    }
                    Text("The grid fits as many buttons per row as the screen allows at this size.").font(.footnote).foregroundStyle(.secondary)
                    Picker("Board buttons", selection: $m.boardBarStyle) {
                        ForEach(BoardBarStyle.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Pause / Stop / Fade out", selection: $m.transportStyle) {
                        ForEach(TransportStyle.allCases) { Text($0.title).tag($0) }
                    }
                }
                Section("Import") {
                    Button("Import Soundboard Studio folder…", systemImage: "square.and.arrow.down") { choosingStudio = true }
                    if let studioResult { Text(studioResult).font(.footnote).foregroundStyle(.secondary) }
                }
                Section("iCloud Drive") {
                    Button("Sync now", systemImage: "arrow.triangle.2.circlepath") { Task { await model.syncNow() } }
                        .disabled(model.isSyncing)
                    Text(model.syncStatus).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .fileImporter(isPresented: $choosingStudio, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { studioResult = "Importing…"; Task { studioResult = await model.importSoundboardStudio(url) } }
            }
            .navigationTitle("Defaults")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.fontWeight(.semibold).foregroundStyle(.primary) }  // the prominent blue pill is only ~3.6:1
        }
    }
}
