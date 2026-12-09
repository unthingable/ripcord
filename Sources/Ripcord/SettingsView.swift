import AppKit
import SwiftUI
import ServiceManagement
import TranscribeKit

enum AppearanceMode: String, CaseIterable {
    case system, light, dark

    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    static func apply(_ mode: AppearanceMode) {
        NSApp.appearance = mode.nsAppearance
    }
}

struct SettingsView: View {
    @Bindable var manager: RecordingManager
    var updateChecker: UpdateChecker

    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var appearanceMode: AppearanceMode = {
        let raw = UserDefaults.standard.string(forKey: SettingsKey.appearanceOverride) ?? "system"
        return AppearanceMode(rawValue: raw) ?? .system
    }()
    @State private var installedModels: [InstalledModel] = []
    @State private var modelToDelete: InstalledModel?
    @State private var modelsExpanded = false
    @State private var speakersExpanded = false
    @State private var advancedExpanded = false
    @State private var showUpdatePopover = false

    private var isRecording: Bool {
        manager.state == .recording || manager.state == .paused || manager.isFinalizingRecording
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Form {
                Section("Recording") {
                    Picker("Buffer Duration", selection: Binding(
                        get: { manager.bufferDurationSeconds },
                        set: { manager.updateBufferDuration($0) }
                    )) {
                        Text("1 min").tag(60)
                        Text("5 min").tag(300)
                        Text("10 min").tag(600)
                        Text("15 min").tag(900)
                    }
                    .disabled(isRecording)

                    Picker("Format", selection: Binding(
                        get: { manager.outputFormat },
                        set: { manager.updateOutputFormat($0) }
                    )) {
                        ForEach(AudioOutputFormat.allCases) { format in
                            Text(format.rawValue).tag(format)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isRecording)

                    if manager.outputFormat == .wav {
                        LabeledContent("Quality", value: "16 kHz, 16-bit stereo")
                    } else {
                        Picker("Quality", selection: Binding(
                            get: { manager.audioQuality },
                            set: { manager.updateAudioQuality($0) }
                        )) {
                            ForEach(AudioQuality.allCases) { quality in
                                Text(quality.label(for: manager.outputFormat)).tag(quality)
                            }
                        }
                        .disabled(isRecording)
                    }

                    Toggle(micStatusLabel, isOn: Binding(
                        get: { manager.micEnabled },
                        set: { enabled in
                            Task { await manager.setMicEnabled(enabled) }
                        }
                    ))

                    Toggle("Split channels", isOn: Binding(
                        get: { manager.channelSplit },
                        set: { manager.updateChannelSplit($0) }
                    ))
                    .help("When on, system audio goes to the left channel and mic to the right. When off, both are mixed together.")
                }

                Section("Silence Detection") {
                    Toggle("Auto-pause", isOn: Binding(
                        get: { manager.silenceAutoPauseEnabled },
                        set: { manager.updateSilenceAutoPause(enabled: $0) }
                    ))

                    Picker("Pause after", selection: Binding(
                        get: { manager.silenceTimeoutSeconds },
                        set: { manager.updateSilenceTimeout($0) }
                    )) {
                        Text("1s").tag(1.0)
                        Text("3s").tag(3.0)
                        Text("5s").tag(5.0)
                        Text("10s").tag(10.0)
                    }
                    .disabled(!manager.silenceAutoPauseEnabled)

                    Picker("Auto-stop after", selection: Binding(
                        get: { manager.silenceAutoStopSeconds },
                        set: { manager.updateSilenceAutoStopSeconds($0) }
                    )) {
                        Text("Off").tag(0)
                        Text("5 min").tag(300)
                        Text("15 min").tag(900)
                        Text("30 min").tag(1800)
                        Text("1 hr").tag(3600)
                        Text("2 hr").tag(7200)
                    }

                    HStack {
                        Text("Threshold")
                        Slider(
                            value: Binding(
                                get: { manager.silenceThreshold },
                                set: { manager.updateSilenceThreshold($0) }
                            ),
                            in: 0.001...0.1
                        )
                        Text(String(format: "%.3f", manager.silenceThreshold))
                            .font(.caption)
                            .monospacedDigit()
                            .frame(width: 40)
                    }
                    .disabled(!manager.silenceAutoPauseEnabled && manager.silenceAutoStopSeconds == 0)
                }

                Section("Appearance") {
                    Picker("Theme", selection: $appearanceMode) {
                        ForEach(AppearanceMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: appearanceMode) { _, newValue in
                        UserDefaults.standard.set(newValue.rawValue, forKey: SettingsKey.appearanceOverride)
                        AppearanceMode.apply(newValue)
                    }
                }

                Section("General") {
                    LabeledContent("File Prefix") {
                        VStack(alignment: .trailing, spacing: 2) {
                            TextField("", text: Binding(
                                get: { manager.filePrefix },
                                set: { manager.updateFilePrefix($0) }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)

                            let preview = manager.filePrefix.trimmingCharacters(in: .whitespaces).isEmpty
                                ? "2024-01-01_12-00-00.wav"
                                : "\(manager.filePrefix.trimmingCharacters(in: .whitespaces))_2024-01-01_12-00-00.wav"
                            Text(preview)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    LabeledContent("Recordings") {
                        HStack {
                            Text(manager.outputDirectory.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button("Change\u{2026}") {
                                chooseOutputDirectory()
                            }
                        }
                    }

                    Toggle("Launch at Login", isOn: $launchAtLogin)
                        .onChange(of: launchAtLogin) { _, newValue in
                            setLaunchAtLogin(newValue)
                        }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.defaultMinListRowHeight, 4)

            Form {
                Section("Transcription") {
                    transcriptionSection
                }

                Section("Live Transcript") {
                    Toggle("Enable", isOn: Binding(
                        get: { manager.liveTranscriptEnabled },
                        set: { enabled in
                            Task { await manager.setLiveTranscriptEnabled(enabled) }
                        }
                    ))
                    .disabled(!manager.transcriptionService.modelsLoaded)

                    Toggle("Start with recording", isOn: Binding(
                        get: { manager.autoLiveTranscript },
                        set: { manager.updateAutoLiveTranscript($0) }
                    ))
                    .disabled(!manager.transcriptionService.modelsLoaded)

                    LabeledContent("Socket") {
                        Text("/tmp/ripcord-transcript.sock")
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                    .opacity(manager.liveTranscriptEnabled ? 1 : 0.4)

                    LabeledContent("Clients") {
                        Text("\(manager.liveTranscriptClientCount)")
                            .font(.caption)
                    }
                    .opacity(manager.liveTranscriptEnabled ? 1 : 0.4)
                }

            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.defaultMinListRowHeight, 4)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 640)
        .transaction { $0.animation = nil }
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 4) {
                Text("v\(updateChecker.currentVersion)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if let update = updateChecker.availableUpdate {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Button("\(update) available") {
                        showUpdatePopover = true
                    }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.blue)
                    .instantPopover(isPresented: $showUpdatePopover, arrowEdge: .top) {
                        UpdatePopover(checker: updateChecker, manager: manager) {
                            showUpdatePopover = false
                        }
                    }
                } else {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    switch updateChecker.checkState {
                    case .checking:
                        Text("Checking…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    case .upToDate:
                        Text("Up to date")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    case .failed(let message):
                        Button("Check failed") {
                            updateChecker.checkManually()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help(message)
                    case .idle:
                        Button("Check for updates") {
                            updateChecker.checkManually()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(8)
        }
        .onAppear {
            updateChecker.checkIfNeeded()
            refreshModels()
        }
        .alert("Delete Model",
               isPresented: Binding(
                   get: { modelToDelete != nil },
                   set: { if !$0 { modelToDelete = nil } }
               )
        ) {
            Button("Cancel", role: .cancel) { modelToDelete = nil }
            Button("Delete", role: .destructive) {
                if let model = modelToDelete {
                    try? ModelManager.deleteModel(model)
                    refreshModels()
                }
                modelToDelete = nil
            }
        } message: {
            if let model = modelToDelete {
                Text("Delete \(model.name)? You'll need to re-download it to use this feature again.")
            }
        }
    }

    private func refreshModels() {
        installedModels = ModelManager.installedModels(config: manager.transcriptionConfig)
    }

    @ViewBuilder
    private var transcriptionSection: some View {
        let tsState = manager.transcriptionService.state

        switch tsState {
        case .idle:
            Button("Download Models\u{2026}") {
                manager.downloadTranscriptionModels()
            }
            Text("Required for transcription")
                .font(.caption)

        case .loadingModels:
            ProgressView()
                .controlSize(.small)
            Text("Loading models\u{2026}")
                .font(.caption)

        case .downloadingModels(let progress):
            ProgressView(value: progress)
            Text("Downloading models\u{2026}")
                .font(.caption)

        case .failed(let error):
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
            Button("Retry") {
                manager.downloadTranscriptionModels()
            }
            .font(.caption)

        case .ready, .transcribing:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
                Text("Models ready")
                    .font(.caption)
            }

            if !installedModels.isEmpty {
                let totalBytes = installedModels.reduce(into: Int64(0)) { $0 += $1.sizeBytes }
                expandableHeader("Downloaded — \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))",
                                 isExpanded: $modelsExpanded)
                if modelsExpanded {
                    modelsSection
                }
            }

            Picker("Auto transcribe", selection: Binding(
                get: { manager.postRecordingTranscriptionMode },
                set: { manager.updatePostRecordingTranscriptionMode($0) }
            )) {
                ForEach(PostRecordingTranscriptionMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                        .help(mode.helpText)
                }
            }
            .pickerStyle(.segmented)

            Picker("Language Model", selection: manager.transcriptionConfigBinding(\.asrModelVersion)) {
                Text("Multilingual (v3)").tag(ModelVersion.v3)
                Text("English (v2)").tag(ModelVersion.v2)
            }
            .pickerStyle(.segmented)

            Picker("Transcript Format", selection: manager.transcriptionConfigBinding(\.transcriptFormat)) {
                ForEach(OutputFormat.allCases, id: \.self) { format in
                    Text(format.rawValue.uppercased()).tag(format)
                }
            }
            .pickerStyle(.segmented)

            Toggle("Remove filler words", isOn: manager.transcriptionConfigBinding(\.removeFillerWords))

            Toggle("Speaker attribution", isOn: manager.transcriptionConfigBinding(\.diarizationEnabled))

            Picker("Diarizer", selection: manager.transcriptionConfigBinding(\.diarizationEngine)) {
                Text("Pyannote").tag(DiarizationEngine.offline)
                Text("LS-EEND").tag(DiarizationEngine.lseend)
                Text("Sortformer").tag(DiarizationEngine.sortformer)
            }
            .pickerStyle(.segmented)
            .disabled(!manager.transcriptionConfig.diarizationEnabled)

            Picker("Quality", selection: manager.transcriptionConfigBinding(\.diarizationQuality)) {
                Text("Fast").tag(DiarizationQuality.fast)
                Text("Balanced").tag(DiarizationQuality.balanced)
            }
            .pickerStyle(.segmented)
            .disabled(!manager.transcriptionConfig.diarizationEnabled)

            Picker("Speaker sensitivity", selection: manager.transcriptionConfigBinding(\.speakerSensitivity)) {
                Text("Low").tag(SpeakerSensitivity.low)
                Text("Medium").tag(SpeakerSensitivity.medium)
                Text("High").tag(SpeakerSensitivity.high)
            }
            .disabled(!manager.transcriptionConfig.diarizationEnabled)

            Picker("Expected speakers", selection: manager.transcriptionConfigBinding(\.expectedSpeakerCount)) {
                Text("Auto").tag(-1)
                ForEach(2...10, id: \.self) { n in
                    Text("\(n)").tag(n)
                }
            }
            .disabled(!manager.transcriptionConfig.diarizationEnabled)

            if manager.transcriptionConfig.diarizationEnabled {
                Text("Speakers merged? Raise sensitivity or set speaker count.\nToo many speakers? Lower sensitivity.\nFor 2-person calls, set speakers to 2.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if !manager.speakerProfileStore.profiles.isEmpty {
                expandableHeader("Saved Speakers (\(manager.speakerProfileStore.profiles.count))",
                                 isExpanded: $speakersExpanded)
                if speakersExpanded {
                    ForEach(manager.speakerProfileStore.profiles) { profile in
                        HStack {
                            Text(profile.name)
                                .font(.caption)
                            Spacer()
                            Text("\(profile.observationCount)x")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Button(role: .destructive) {
                                manager.speakerProfileStore.removeProfile(id: profile.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Delete speaker profile")
                        }
                    }
                }
            }

            Group {
                expandableHeader("Advanced", isExpanded: $advancedExpanded)
                if advancedExpanded {
                    HStack {
                        Text("Speech threshold")
                        DefaultMarkSlider(
                            value: manager.transcriptionConfigBinding(\.speechThreshold),
                            range: 0.1...0.9, step: 0.05, defaultValue: 0.5
                        )
                        Text(String(format: "%.2f", manager.transcriptionConfig.speechThreshold))
                            .font(.caption)
                            .monospacedDigit()
                            .frame(width: 34)
                    }

                    HStack {
                        Text("Min segment")
                        DefaultMarkSlider(
                            value: manager.transcriptionConfigBinding(\.minSegmentDuration),
                            range: 0.05...2.0, step: 0.05, defaultValue: 1.0
                        )
                        Text(String(format: "%.2fs", manager.transcriptionConfig.minSegmentDuration))
                            .font(.caption)
                            .monospacedDigit()
                            .frame(width: 40)
                    }

                    HStack {
                        Text("Min gap")
                        DefaultMarkSlider(
                            value: manager.transcriptionConfigBinding(\.minGapDuration),
                            range: 0.0...1.0, step: 0.05, defaultValue: 0.1
                        )
                        Text(String(format: "%.2fs", manager.transcriptionConfig.minGapDuration))
                            .font(.caption)
                            .monospacedDigit()
                            .frame(width: 40)
                    }
                }
            }
            .disabled(!manager.transcriptionConfig.diarizationEnabled)
        }
    }

    @ViewBuilder
    private var modelsSection: some View {
        if installedModels.isEmpty {
            Text("No models downloaded")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 6) {
                ForEach(installedModels) { model in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(model.name)
                                    .font(.caption)
                                if !model.isUsed {
                                    Text("unused")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text(ByteCountFormatter.string(fromByteCount: model.sizeBytes, countStyle: .file))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            modelToDelete = model
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Delete \(model.name)")
                    }
                }
            }
        }
    }

    private func expandableHeader(_ title: String, isExpanded: Binding<Bool>) -> some View {
        Button {
            isExpanded.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(isExpanded.wrappedValue ? .degrees(90) : .zero)
                Text(title)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var micStatusLabel: String {
        switch manager.micStatus {
        case .permissionDenied:  "Microphone (no permission)"
        case .failed:            "Microphone (failed)"
        case .off, .active:      "Microphone"
        }
    }

    private func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = manager.outputDirectory
        panel.prompt = "Choose"

        if panel.runModal() == .OK, let url = panel.url {
            manager.updateOutputDirectory(url)
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
