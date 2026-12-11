import SwiftUI
import UniformTypeIdentifiers

struct MuseEQCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: MuseModel
    let settingsPanel: MuseSettingsPanel?
    let edit: () -> Void

    var body: some Commands {
        CommandMenu("EQ") {
            Button(L10n.text("eq.edit")) { openWindow(id: "library"); edit() }
                .disabled(settingsPanel != nil)
            Divider()
            Picker(L10n.text("eq.presets"), selection: Binding(get: { model.eqPresets.active(on: model.eqOutputUID)?.id }, set: { id in
                guard let uid = model.eqOutputUID else { return }
                do { try model.editEQPresets { try $0.select(id, on: uid) } }
                catch { NSAlert(error: error).runModal() }
            })) {
                Text(L10n.text("replayGain.off")).tag(nil as UUID?)
                ForEach(model.eqPresets.presets) { preset in Text(preset.name).tag(Optional(preset.id)) }
            }.pickerStyle(.inline).disabled(model.eqOutputUID == nil || settingsPanel == .eq)
        }
    }
}

struct MuseEQEditor: View {
    @EnvironmentObject private var model: MuseModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: HeadphonePreset
    @State private var preview = false
    @State private var error: String?
    @State private var deleting = false
    @State private var catalog = false
    @State private var originalOutput: String?
    @State private var importing: Task<Void, Never>?
    @State private var invalidNumber = false
    @State private var fieldsRevision = 0
    init(initial: HeadphonePreset?, outputUID: String?) {
        _draft = State(initialValue: initial ?? HeadphonePreset(name: "", eq: .flat))
        _preview = State(initialValue: initial != nil)
        _originalOutput = State(initialValue: outputUID)
    }
    private var sameOutput: Bool { originalOutput == model.eqOutputUID }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L10n.text("eq.title"), systemImage: "slider.vertical.3").font(.title2.bold())
                Spacer()
                Button(L10n.text("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("eq.save")) {
                    do {
                        try model.saveEQPreset(draft, forEditedOutput: originalOutput)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.disabled(!draftIsValid)
            }.padding(20)
            if let message = error ?? model.eqLoadError {
                Text(message).foregroundStyle(.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 10)
            }
            Divider()
            Form {
                Section(L10n.text("eq.presets")) { presetControls }
                Section(L10n.text("eq.filter")) { filterControls }
                Section(L10n.text("eq.preview")) { previewControls }
            }.formStyle(.grouped)
        }
        .frame(width: 620, height: 600)
        .disabled(importing != nil)
        .onPreferenceChange(InvalidEQNumber.self) { invalidNumber = $0 }
        .overlay { if importing != nil { ProgressView() } }
        .onChange(of: draft.eq) { _, _ in if sameOutput && preview { audition() } }
        .onChange(of: model.eqOutputUID) { _, _ in
            if sameOutput {
                if preview { audition() } else { model.applyHeadphoneEQ(nil) }
            }
        }
        .onDisappear { importing?.cancel(); model.restoreHeadphoneEQ() }
        .sheet(isPresented: $catalog) { MuseEQCatalogView { replace($0) } }
        .confirmationDialog(L10n.text("eq.delete"), isPresented: $deleting) {
            Button(L10n.text("common.remove"), role: .destructive) {
                do { try model.editEQPresets { $0.remove(draft.id) }; dismiss() }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    private func setPreamp(_ value: Double) {
        draft.eq.preamp = MuseVolumeScale.sliderValue(value, in: -30...30, step: 0.1)
    }

    @ViewBuilder private var presetControls: some View {
        Menu(L10n.text("eq.presets")) {
            Button(L10n.text("eq.new")) { replace(HeadphonePreset(name: "", eq: .flat)) }
            ForEach(model.eqPresets.presets) { p in Button(p.name) { replace(p) } }
            Divider()
            Button(L10n.text("eq.import")) { importText() }
            Button(L10n.text("eq.lookup")) { catalog = true }
            if model.eqPresets.presets.contains(where: { $0.id == draft.id }) {
                Button(L10n.text("common.remove"), role: .destructive) { deleting = true }
            }
        }.fixedSize()
        LabeledContent(L10n.text("eq.name")) {
            TextField(L10n.text("eq.name"), text: $draft.name).labelsHidden()
        }
        if let source = draft.source {
            Text([source, draft.target].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    @ViewBuilder private var filterControls: some View {
        EQResponseView(eq: draft.eq)
        HStack {
            Text(L10n.text("eq.preamp"))
            Slider(value: Binding(get: { draft.eq.preamp }, set: setPreamp), in: -30...30)
                .accessibilityLabel(L10n.text("eq.preamp"))
                .accessibilityValue("\(draft.eq.preamp.formatted()) dB")
                .onKeyPress(keys: [.leftArrow, .rightArrow, .downArrow, .upArrow]) { press in
                    setPreamp(draft.eq.preamp + (press.key == .rightArrow || press.key == .upArrow ? 0.1 : -0.1))
                    return .handled
                }
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: setPreamp(draft.eq.preamp + 0.1)
                    case .decrement: setPreamp(draft.eq.preamp - 0.1)
                    @unknown default: break
                    }
                }
            EQNumber(value: $draft.eq.preamp, width: 58)
                .id(fieldsRevision).accessibilityLabel(L10n.text("eq.preamp"))
            Text("dB")
        }
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
            GridRow {
                Text(L10n.text("eq.on")); Text(L10n.text("eq.filter")); Text("Hz")
                Text("dB"); Text("Q"); Text("")
            }.font(.caption).foregroundStyle(.secondary)
            ForEach(draft.eq.bands.indices, id: \.self) { index in
                GridRow {
                    Toggle("", isOn: $draft.eq.bands[index].enabled).labelsHidden()
                    Picker("", selection: $draft.eq.bands[index].kind) {
                        ForEach(EQBandKind.allCases, id: \.self) { kind in Text(L10n.text("eq." + kind.rawValue)).tag(kind) }
                    }.labelsHidden().frame(width: 130)
                    EQNumber(value: $draft.eq.bands[index].frequency, width: 76).accessibilityLabel("Hz")
                    EQNumber(value: $draft.eq.bands[index].gain, width: 64).accessibilityLabel("dB")
                    EQNumber(value: $draft.eq.bands[index].q, width: 64).accessibilityLabel("Q")
                    Button { draft.eq.bands.remove(at: index); fieldsRevision += 1 } label: { Image(systemName: "minus.circle") }
                        .disabled(draft.eq.bands.count <= 1).accessibilityLabel(L10n.text("common.remove"))
                }
            }
        }.id(fieldsRevision)
        Button(L10n.text("eq.addBand")) { draft.eq.bands.append(EQBand(kind: .peak, frequency: 1000, gain: 0, q: 1)) }
            .disabled(draft.eq.bands.count >= 10)
    }

    @ViewBuilder private var previewControls: some View {
        if !sameOutput { Text(L10n.text("eq.outputChanged")).font(.caption).foregroundStyle(.secondary) }
        if model.hardwareVolume && model.headphoneEQ != nil {
            Label(L10n.text("eq.bitPerfect"), systemImage: "waveform.slash").font(.caption)
        }
        Toggle(L10n.text("eq.preview"), isOn: Binding(get: { sameOutput && preview }, set: { enabled in
            preview = enabled
            if enabled { audition() } else { model.applyHeadphoneEQ(nil) }
        })).toggleStyle(.switch)
            .disabled(!sameOutput || model.eqOutputUID == nil || model.hardwareVolume
                      || (!preview && !draftIsValid))
        if sameOutput, originalOutput != nil { Text(L10n.text("eq.previewHelp")).font(.caption).foregroundStyle(.secondary) }
        Text(L10n.text("eq.bypass")).font(.caption).foregroundStyle(.secondary)
    }

    private var draftIsValid: Bool { !invalidNumber && (try? draft.eq.validated()) != nil }

    private func audition() {
        do { try model.auditionHeadphoneEQ(draft.eq); error = nil }
        catch { self.error = error.localizedDescription }
    }
    private func replace(_ preset: HeadphonePreset) { draft = preset; fieldsRevision += 1; error = nil }
    private func importText() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importing = Task {
            defer { importing = nil }
            do {
                let eq = try await MuseLibraryWork.run {
                    let file = try FileHandle(forReadingFrom: url)
                    defer { try? file.close() }
                    let limit = EQCatalog.importByteLimit
                    let data = try file.read(upToCount: limit + 1) ?? Data()
                    guard data.count <= limit, let text = String(data: data, encoding: .utf8) else {
                        throw MuseError.message(L10n.text("eq.importFormat"))
                    }
                    return try EQCatalog.parse(text)
                }
                try Task.checkCancellation()
                replace(HeadphonePreset(name: url.deletingPathExtension().lastPathComponent, eq: eq,
                                        source: L10n.text("eq.importSource", url.lastPathComponent)))
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private struct MuseEQCatalogView: View {
        @Environment(\.dismiss) private var dismiss
        let select: (HeadphonePreset) -> Void
        @State private var query = ""
        @State private var matches: [EQCatalogMatch] = []
        @State private var work: Task<Void, Never>?
        @State private var searched = false
        @State private var error: String?
        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("eq.lookup")).font(.title2.bold())
                Text(L10n.text("eq.onlineHelp")).font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField(L10n.text("eq.name"), text: $query).onSubmit { search() }
                        .disabled(work != nil)
                        .onChange(of: query) { _, _ in matches = []; searched = false; error = nil }
                    Button(L10n.text("eq.search")) { search() }.disabled(term.isEmpty || work != nil)
                }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if searched && matches.isEmpty && error == nil && work == nil {
                    Text(L10n.text("eq.noResults")).foregroundStyle(.secondary)
                }
                List(matches) { match in
                    Button {
                        work = Task {
                            defer { work = nil }
                            do {
                                let eq = try await EQCatalog.load(match)
                                try Task.checkCancellation()
                                select(HeadphonePreset(name: match.model, eq: eq, source: match.source, target: match.target))
                                dismiss()
                            } catch {
                                if !Task.isCancelled { self.error = error.localizedDescription }
                            }
                        }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(match.model)
                            Text(match.source + " · " + match.target).font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.disabled(work != nil)
                HStack {
                    if work != nil { ProgressView().controlSize(.small) }
                    Spacer(); Button(L10n.text("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }.padding().frame(width: 520, height: 400)
            .onDisappear { work?.cancel() }
        }
        private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
        private func search() {
            guard !term.isEmpty, work == nil else { return }
            let searchTerm = term
            matches = []; error = nil; searched = false
            work = Task {
                defer { work = nil }
                do {
                    let result = try await EQCatalog.search(searchTerm)
                    try Task.checkCancellation()
                    matches = result; searched = true
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
    }
}

private struct EQNumber: View {
    @Environment(\.locale) private var locale
    @Binding var value: Double
    let width: CGFloat
    @State private var text: String?
    private var formatted: String { value.formatted(.number.locale(locale).grouping(.never).precision(.fractionLength(0...3))) }

    private func parse(_ raw: String) -> Double? {
        let normalized = raw.replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
        guard let number = Double(normalized), number.isFinite else { return nil }
        return number
    }

    var body: some View {
        let invalid = text.map { parse($0) == nil } ?? false
        TextField("", text: Binding(get: { text ?? formatted }, set: { raw in
            text = raw
            if let number = parse(raw) { value = number }
        }))
            .multilineTextAlignment(.trailing).monospacedDigit().frame(width: width)
            .foregroundStyle(invalid ? Color.red : .primary)
            .preference(key: InvalidEQNumber.self, value: invalid)
            .onChange(of: value) { _, new in if let text, parse(text) != new { self.text = nil } }
    }
}

private enum InvalidEQNumber: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}
private struct EQResponseView: View {
    let eq: HeadphoneEQ
    var body: some View {
        let hz = (0...360).map { 10 * pow(2000, Double($0) / 360) }
        let valid = (try? eq.validated()) != nil
        let values = valid ? eq.responseDecibels(at: hz, sampleRate: 48000) : []
        let peak = valid ? eq.estimatedPeakDecibels(plotted: values, sampleRate: 48000) : 0
        VStack(alignment: .leading, spacing: 4) {
            Canvas { context, size in
                let span = max(12, values.map(abs).max() ?? 12)
                func y(_ db: Double) -> CGFloat { size.height * (0.5 - db / (2 * span)) }
                var zero = Path(); zero.move(to: CGPoint(x: 0, y: y(0))); zero.addLine(to: CGPoint(x: size.width, y: y(0)))
                context.stroke(zero, with: .color(.secondary), lineWidth: 0.5)
                var path = Path()
                for (i, db) in values.enumerated() {
                    let p = CGPoint(x: size.width * Double(i) / Double(values.count - 1), y: y(db))
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                context.stroke(path, with: .color(.accentColor), lineWidth: 2)
            }.frame(height: 70).accessibilityHidden(true)
            HStack {
                Text("10 Hz"); Spacer(); Text(L10n.text("eq.curve")); Spacer(); Text("20 kHz")
            }.font(.caption2).foregroundStyle(.secondary)
            if !valid { Text(L10n.text("eq.invalid")).font(.caption).foregroundStyle(.red) }
            else if peak > 0.05 {
                Text(L10n.text("eq.headroom", peak.formatted(.number.precision(.fractionLength(1)))))
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }
}
