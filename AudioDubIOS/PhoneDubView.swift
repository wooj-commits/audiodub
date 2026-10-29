import AVFoundation
import ReplayKit
import SwiftUI
import Translation

@main
struct AudioDubIOSApp: App {
    @State private var controller = PhoneDubController()

    var body: some Scene {
        WindowGroup {
            PhoneDubView(controller: controller)
        }
    }
}

struct PhoneDubView: View {
    @Bindable var controller: PhoneDubController
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("ios.appearanceMode") private var appearanceMode = "system"
    @State private var showVoiceSheet = false
    @State private var preferSetup = false
    @State private var acknowledgedNoAudio = false

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                VStack(spacing: 0) {
                    content
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
        }
        .task { await controller.loadLanguages() }
        .onChange(of: controller.sourceID) { _, _ in
            preferSetup = false
            controller.languagesChanged()
        }
        .onChange(of: controller.targetID) { _, _ in
            preferSetup = false
            controller.languagesChanged()
        }
        .onChange(of: controller.isRunning) { _, running in
            if running { acknowledgedNoAudio = false }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { controller.refreshInstalledVoices() }
            if phase == .background || phase == .active {
                controller.keepPlayingInBackground()
            }
        }
        .translationTask(controller.translationConfiguration) { session in
            await controller.handleTranslationSession(session)
        }
        .sheet(isPresented: $showVoiceSheet) {
            VoiceSheet(controller: controller, appearanceMode: $appearanceMode)
        }
        .sheet(isPresented: $controller.showVoiceDownloadHelp) {
            VoiceDownloadHelpView(
                targetLanguageName: controller.targetChoices.first { $0.id == controller.targetID }?.name ?? "the dub language",
                openSettings: controller.openSystemVoiceSettings
            )
        }
        .preferredColorScheme(preferredColorScheme)
    }

    @ViewBuilder
    private var content: some View {
        if controller.isRunning {
            LiveHUD(controller: controller, acknowledgedNoAudio: $acknowledgedNoAudio, openVoiceSheet: { showVoiceSheet = true })
        } else if controller.isPreparing {
            PreparingCard(controller: controller)
        } else if controller.packStatus == .unsupported {
            UnsupportedPairCard(controller: controller)
        } else if controller.packStatus == .needsDownload && !preferSetup {
            PackMissingCard(controller: controller, chooseLanguages: { preferSetup = true })
        } else {
            SetupCard(controller: controller, openVoiceSheet: { showVoiceSheet = true })
        }
    }

    private var preferredColorScheme: ColorScheme? {
        switch appearanceMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
}

// MARK: - Setup: three taps to dub

private struct SetupCard: View {
    @Bindable var controller: PhoneDubController
    var openVoiceSheet: () -> Void

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    AppMark(size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Audio Dub")
                            .font(.title3.weight(.bold))
                        Text("Three taps to dub")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 14) {
                    Step(number: 1, title: "Choose languages") {
                        LanguagePair(controller: controller)
                    }
                    Step(number: 2, title: "Start broadcast", detail: "Pick Audio Dub in the system prompt, then Start Broadcast.")
                    Step(number: 3, title: "Play any audio", detail: "Leave Audio Dub in the background. The dubbed voice plays over whatever is making sound.")
                }

                VStack(spacing: 10) {
                    Button(primaryTitle) {
                        Task { await controller.start() }
                    }
                    .buttonStyle(GradientButtonStyle())
                    .disabled(!controller.canStart)

                    ReadyLine(controller: controller)
                }

                if let errorMessage = controller.errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if controller.permissionHint {
                            Button("Open Settings") { controller.openAppSettings() }
                                .font(.callout)
                        }
                    }
                }

                Button("Voice settings…", action: openVoiceSheet)
                    .font(.callout)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var primaryTitle: String {
        controller.packStatus == .needsDownload ? "Download pack & start" : "Start dubbing"
    }
}

private struct Step<Content: View>: View {
    var number: Int
    var title: String
    var detail: String?
    var content: Content?

    init(number: Int, title: String, detail: String? = nil) where Content == EmptyView {
        self.number = number
        self.title = title
        self.detail = detail
        self.content = nil
    }

    init(number: Int, title: String, @ViewBuilder content: () -> Content) {
        self.number = number
        self.title = title
        self.detail = nil
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.heavy))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(
                    LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: Circle()
                )
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.callout.weight(.semibold))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let content {
                    content
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct LanguagePair: View {
    @Bindable var controller: PhoneDubController

    var body: some View {
        HStack(spacing: 10) {
            LanguagePill(title: "Listening to", selection: $controller.sourceID, choices: controller.sourceChoices)
            Image(systemName: "arrow.right")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.secondary)
            LanguagePill(title: "Dub into", selection: $controller.targetID, choices: controller.targetChoices)
        }
        .disabled(controller.isRunning || controller.isPreparing)
    }
}

private struct LanguagePill: View {
    var title: String
    @Binding var selection: String
    var choices: [LanguageChoice]

    private var selectedName: String {
        choices.first { $0.id == selection }?.name ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Menu {
                Picker(selection: $selection) {
                    ForEach(choices) { choice in
                        Text(choice.name).tag(choice.id)
                    }
                } label: {
                    EmptyView()
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 4) {
                    Text(selectedName)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .allowsTightening(true)
                        .frame(minWidth: 0, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .accessibilityLabel(title)
            .accessibilityValue(selectedName)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct ReadyLine: View {
    @Bindable var controller: PhoneDubController

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ready ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity)
    }

    private var ready: Bool {
        controller.packStatus == .installed && controller.speechReady && controller.voiceReady
    }

    private var text: String {
        var parts: [String] = [ready ? "Ready" : "Almost ready"]
        switch controller.packStatus {
        case .installed: parts.append("pack installed")
        case .needsDownload: parts.append("pack downloads on start")
        case .checking: parts.append("checking pack")
        case .unsupported: parts.append("pair not supported")
        }
        if let voice = controller.voiceOptions.first(where: { $0.id == controller.voiceID }) {
            parts.append(voice.title)
        } else {
            parts.append("no natural voice")
        }
        if AppleIntelligenceDub.isAvailable {
            parts.append("Apple Intelligence")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Preparing / states

private struct PreparingCard: View {
    @Bindable var controller: PhoneDubController

    var body: some View {
        Card {
            VStack(spacing: 18) {
                ProgressView()
                    .controlSize(.large)
                Text(message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Button("Cancel") { controller.stop() }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        }
    }

    private var message: String {
        if case .preparing(let text) = controller.phase { return text }
        return "Preparing…"
    }
}

private struct PackMissingCard: View {
    @Bindable var controller: PhoneDubController
    var chooseLanguages: () -> Void

    var body: some View {
        Card {
            VStack(spacing: 18) {
                PairBadge(controller: controller)
                Image(systemName: "arrow.down")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.blue)
                    .frame(width: 44, height: 44)
                    .background(Color.blue.opacity(0.12), in: Circle())
                Text("Language pack missing")
                    .font(.title3.weight(.semibold))
                Text("Apple Translate needs the \(pairName) pack on this iPhone. Download once — then Start works offline.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Download pack") { Task { await controller.start() } }
                    .buttonStyle(GradientButtonStyle())
                Button("Choose different languages", action: chooseLanguages)
                    .font(.callout)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    private var pairName: String {
        let source = controller.sourceChoices.first { $0.id == controller.sourceID }?.name ?? "source"
        let target = controller.targetChoices.first { $0.id == controller.targetID }?.name ?? "target"
        return "\(source) → \(target)"
    }
}

private struct UnsupportedPairCard: View {
    @Bindable var controller: PhoneDubController

    var body: some View {
        Card {
            VStack(spacing: 18) {
                PairBadge(controller: controller)
                Image(systemName: "xmark")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.red)
                    .frame(width: 44, height: 44)
                    .background(Color.red.opacity(0.12), in: Circle())
                Text("Apple Translate can’t do this pair")
                    .font(.title3.weight(.semibold))
                Text("Pick a different pair of languages to continue.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                LanguagePair(controller: controller)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }
}

private struct PairBadge: View {
    @Bindable var controller: PhoneDubController

    var body: some View {
        HStack(spacing: 8) {
            Text(controller.sourceChoices.first { $0.id == controller.sourceID }?.name ?? "—")
            Image(systemName: "arrow.right").font(.caption.weight(.bold))
            Text(controller.targetChoices.first { $0.id == controller.targetID }?.name ?? "—")
        }
        .font(.callout.weight(.semibold))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.blue.opacity(0.10), in: Capsule())
        .foregroundStyle(.blue)
    }
}

// MARK: - Live HUD

private struct LiveHUD: View {
    @Bindable var controller: PhoneDubController
    @Binding var acknowledgedNoAudio: Bool
    var openVoiceSheet: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                AppMark(size: 28)
                Text(controller.hearingDevice ? "LIVE" : "WAITING")
                    .font(.caption.weight(.heavy))
                    .foregroundStyle(controller.hearingDevice ? .green : .orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background((controller.hearingDevice ? Color.green : Color.orange).opacity(0.18), in: Capsule())
                Spacer()
                Text(codePair)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.10), in: Capsule())
            }

            WavePanel(level: controller.inputLevel, active: controller.hearingDevice)

            if !controller.hearingDevice {
                BroadcastPrompt()
            } else if hasAudio || acknowledgedNoAudio {
                VStack(alignment: .leading, spacing: 10) {
                    Text(headline)
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(subline)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .animation(.easeOut(duration: 0.25), value: headline)
            } else {
                NoAudioState(acknowledge: { acknowledgedNoAudio = true })
            }

            HStack(spacing: 12) {
                Button {
                    controller.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(tint: .red))

                Button("Voice…", action: openVoiceSheet)
                    .buttonStyle(PillButtonStyle(tint: .white))
            }

            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("RECENT")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.white.opacity(0.45))
                    ForEach(recent) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.spoken.isEmpty ? "Translating…" : line.spoken)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.white.opacity(0.85))
                            Text(line.heard)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.45))
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [Color(red: 0.07, green: 0.09, blue: 0.16), Color(red: 0.10, green: 0.12, blue: 0.22)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 26, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.25), radius: 26, x: 0, y: 16)
        .environment(\.colorScheme, .dark)
    }

    private var hasAudio: Bool {
        !controller.lines.isEmpty || !controller.liveHeard.isEmpty || controller.inputLevel > 0.02
    }

    private var headline: String {
        if let last = controller.lines.last {
            return last.spoken.isEmpty ? "Translating…" : last.spoken
        }
        return "Listening…"
    }

    private var subline: String {
        if !controller.liveHeard.isEmpty { return controller.liveHeard }
        if let last = controller.lines.last { return last.heard }
        return "Speech shows here as it’s heard."
    }

    private var recent: [DubLine] {
        Array(controller.lines.dropLast().suffix(4).reversed())
    }

    private var codePair: String {
        let source = controller.sourceLanguage?.languageCode?.identifier.uppercased() ?? "—"
        let target = controller.targetLanguage?.languageCode?.identifier.uppercased() ?? "—"
        return "\(source) → \(target)"
    }
}

private struct BroadcastPrompt: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "record.circle")
                .font(.title3.weight(.bold))
                .foregroundStyle(.orange)
                .frame(width: 40, height: 40)
                .background(Color.orange.opacity(0.18), in: Circle())
            Text("Start the broadcast")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Text("Tap the button below, choose Audio Dub, then Start Broadcast. After the countdown, play any audio.")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            ZStack {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.25, green: 0.55, blue: 1.0), Color(red: 0.62, green: 0.42, blue: 1.0), Color(red: 1.0, green: 0.45, blue: 0.70)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                Label("Start broadcast", systemImage: "dot.radiowaves.left.and.right")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                SystemBroadcastButton()
                    .opacity(0.02)
            }
            .frame(height: 46)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

private struct NoAudioState: View {
    var acknowledge: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "speaker.slash.fill")
                .font(.title3.weight(.bold))
                .foregroundStyle(.orange)
                .frame(width: 40, height: 40)
                .background(Color.orange.opacity(0.18), in: Circle())
            Text("No audio detected")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Text("Play any audio in another app. Audio Dub catches the next pause or 8-second window.")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("I’m playing audio", action: acknowledge)
                .buttonStyle(GradientButtonStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

private struct WavePanel: View {
    var level: Float
    var active: Bool

    var body: some View {
        HStack(spacing: 16) {
            WaveformBars(level: level, active: active)
                .frame(maxWidth: .infinity)
            LevelRing(level: level)
                .frame(width: 40, height: 40)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct WaveformBars: View {
    var level: Float
    var active: Bool
    private let count = 26

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: !active)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 4) {
                ForEach(0..<count, id: \.self) { index in
                    let wobble = 0.35 + 0.65 * abs(sin(time * 2.6 + Double(index) * 0.55))
                    let envelope = sin(Double(index) / Double(count) * .pi)
                    let height = active ? max(0.10, (Double(level) * 1.6 * wobble * envelope) + 0.08) : 0.10
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.25, green: 0.55, blue: 1.0), Color(red: 0.62, green: 0.42, blue: 1.0), Color(red: 1.0, green: 0.45, blue: 0.70)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: 4, height: max(4, 50 * min(height, 1)))
                }
            }
            .frame(height: 52)
        }
    }
}

private struct LevelRing: View {
    var level: Float

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.15), lineWidth: 4)
            Circle()
                .trim(from: 0, to: CGFloat(min(max(level, 0.02), 1)))
                .stroke(
                    AngularGradient(colors: [.blue, .purple, .pink, .blue], center: .center),
                    style: StrokeStyle(lineWidth: 4, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.15), value: level)
            Image(systemName: "waveform")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.85))
        }
    }
}

// MARK: - Voice sheet

private struct VoiceSheet: View {
    @Bindable var controller: PhoneDubController
    @Binding var appearanceMode: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Voice") {
                    voicePicker("Voice", $controller.voiceID)
                    HStack {
                        Button("Preview") { controller.previewVoice() }
                            .disabled(controller.voiceID.isEmpty || controller.isPreparing)
                        Spacer()
                        Button("Download voices…") { controller.openVoiceSettings() }
                    }
                    .buttonStyle(.borderless)
                    StatusRow(symbol: controller.voiceReady ? "speaker.wave.2" : "speaker.slash", tint: controller.voiceSoundsSynthetic ? .orange : .blue, text: controller.voiceDetail)
                    StatusRow(symbol: controller.speechReady ? "checkmark.circle" : "exclamationmark.circle", tint: controller.speechReady ? .green : .orange, text: controller.speechDetail)
                }

                Section("Speech") {
                    TuningSlider(title: "Rate", value: $controller.speechRate, range: Double(AVSpeechUtteranceMinimumSpeechRate)...Double(AVSpeechUtteranceMaximumSpeechRate), format: "%.2f")
                    TuningSlider(title: "Pitch", value: $controller.speechPitch, range: 0.5...2.0, format: "%.2f")
                    TuningSlider(title: "Speech volume", value: $controller.speechVolume, range: 0...1, format: "%.0f%%", scale: 100)
                    TuningSlider(title: "Sentence pause", value: $controller.sentencePause, range: 0...2, format: "%.1fs")
                }

                Section("Appearance") {
                    Picker("Appearance", selection: $appearanceMode) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("Voice settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func voicePicker(_ title: String, _ selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            ForEach(controller.voiceOptions) { voice in
                Text(voice.title).tag(voice.id)
            }
        }
        .disabled(controller.voiceOptions.isEmpty)
    }
}

private struct TuningSlider: View {
    var title: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var format: String
    var scale: Double = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value * scale))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
        }
    }
}

private struct StatusRow: View {
    var symbol: String
    var tint: Color
    var text: String

    var body: some View {
        Label {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
    }
}

// MARK: - Shared chrome

private struct SystemBroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = "com.woojincho.AudioDub.broadcast"
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        for subview in uiView.subviews {
            subview.frame = uiView.bounds
            subview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
    }
}

private struct VoiceDownloadHelpView: View {
    let targetLanguageName: String
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Text("Get a better \(targetLanguageName) voice")
                    .font(.title2.weight(.semibold))

                Text("Apple does not let Audio Dub download system voices for you. Download the voice once in Settings, then come back and it appears here.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 12) {
                    helpStep(1, "Open Settings")
                    helpStep(2, "Pull down and search for Voices")
                    helpStep(3, "Open Voices under Read & Speak, Speech, or Spoken Content")
                    helpStep(4, "Choose \(targetLanguageName)")
                    helpStep(5, "Download a Premium or Enhanced voice")
                }

                Button("Open Settings") { openSettings() }
                    .buttonStyle(GradientButtonStyle())

                Text("If search does not find it, browse manually: Settings → Accessibility → Read & Speak, Speech, or Spoken Content → Voices.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()
            }
            .padding(24)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func helpStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.heavy))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(
                    LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: Circle()
                )
            Text(text)
        }
    }
}

private struct Backdrop: View {
    var body: some View {
        LinearGradient(
            colors: [Color(uiColor: .systemGroupedBackground), Color.blue.opacity(0.08), Color.pink.opacity(0.06)],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }
}

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.08), radius: 22, x: 0, y: 12)
    }
}

private struct AppMark: View {
    var size: CGFloat

    var body: some View {
        Image("AppLogo")
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
    }
}

private struct GradientButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.25, green: 0.55, blue: 1.0), Color(red: 0.62, green: 0.42, blue: 1.0), Color(red: 1.0, green: 0.45, blue: 0.70)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
    }
}

private struct PillButtonStyle: ButtonStyle {
    var tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(tint == .white ? Color.white : tint)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(tint.opacity(tint == .white ? 0.12 : 0.18), in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
