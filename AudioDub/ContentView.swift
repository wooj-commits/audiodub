import AVFoundation
import SwiftUI
import Translation

struct ContentView: View {
    @Bindable var controller: DubbingController
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appearanceMode") private var appearanceMode = "system"
    @State private var showVoiceSheet = false
    @State private var preferSetup = false
    @State private var acknowledgedNoAudio = false

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                VStack {
                    Spacer(minLength: 24)
                    content
                        .frame(maxWidth: 640)
                    Spacer(minLength: 24)
                }
                .frame(maxWidth: .infinity)
                .padding(28)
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
        }
        .translationTask(controller.translationConfiguration) { session in
            await controller.handleTranslationSession(session)
        }
        .sheet(isPresented: $showVoiceSheet) {
            VoiceAndOriginalSheet(controller: controller, appearanceMode: $appearanceMode)
        }
        .preferredColorScheme(preferredColorScheme)
    }

    @ViewBuilder
    private var content: some View {
        if controller.isRunning {
            LiveHUD(
                controller: controller,
                acknowledgedNoAudio: $acknowledgedNoAudio,
                openVoiceSheet: { showVoiceSheet = true }
            )
            .transition(.opacity.combined(with: .scale(scale: 0.98)))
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

// MARK: - Setup

private struct SetupCard: View {
    @Bindable var controller: DubbingController
    var openVoiceSheet: () -> Void

    var body: some View {
        Card {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    AppMark(size: 44)
                    Text("Audio Dub")
                        .font(.title2.weight(.bold))
                    Text("Dubs audio from other apps — YouTube, meetings, anything — in the language you choose. Start, then play something.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 420)
                }

                LanguagePair(controller: controller)

                VStack(spacing: 10) {
                    Button(primaryTitle) {
                        Task { await controller.start() }
                    }
                    .buttonStyle(GradientButtonStyle())
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(!controller.canStart)
                    .frame(maxWidth: 360)

                    ReadyLine(controller: controller)
                }

                if let errorMessage = controller.errorMessage {
                    VStack(spacing: 8) {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        if controller.permissionHint {
                            Button("Open privacy settings") { controller.openPrivacySettings() }
                                .buttonStyle(.link)
                        }
                    }
                }

                Button("Voice & original…", action: openVoiceSheet)
                    .buttonStyle(.link)
                    .font(.callout)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }

    private var primaryTitle: String {
        controller.packStatus == .needsDownload ? "Download pack & start" : "Start dubbing"
    }
}

private struct LanguagePair: View {
    @Bindable var controller: DubbingController

    var body: some View {
        HStack(spacing: 12) {
            LanguagePill(title: "Listening to", selection: $controller.sourceID, choices: controller.sourceChoices)
                .disabled(controller.isRunning || controller.isPreparing)
            Image(systemName: "arrow.right")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.secondary)
            LanguagePill(title: "Dub into", selection: $controller.targetID, choices: controller.targetChoices)
                .disabled(controller.isRunning || controller.isPreparing)
        }
        .frame(maxWidth: 480)
    }
}

private struct LanguagePill: View {
    var title: String
    @Binding var selection: String
    var choices: [LanguageChoice]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
            Picker(title, selection: $selection) {
                ForEach(choices) { choice in
                    Text(choice.name).tag(choice.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.large)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }
}

private struct ReadyLine: View {
    @Bindable var controller: DubbingController

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ready ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
        }
    }

    private var ready: Bool {
        controller.packStatus == .installed && controller.speechReady && controller.voiceReady
    }

    private var text: String {
        var parts: [String] = []
        parts.append(ready ? "Ready" : "Almost ready")
        switch controller.packStatus {
        case .installed: parts.append("language pack installed")
        case .needsDownload: parts.append("language pack downloads on start")
        case .checking: parts.append("checking language pack")
        case .unsupported: parts.append("pair not supported")
        }
        if let voice = controller.voiceOptions.first(where: { $0.id == controller.voiceID }) {
            parts.append(voice.title)
        } else {
            parts.append("no natural voice installed")
        }
        if AppleIntelligenceDub.isAvailable {
            parts.append("Apple Intelligence")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Preparing

private struct PreparingCard: View {
    @Bindable var controller: DubbingController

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
            .padding(.vertical, 24)
        }
    }

    private var message: String {
        if case .preparing(let text) = controller.phase { return text }
        return "Preparing…"
    }
}

// MARK: - States

private struct PackMissingCard: View {
    @Bindable var controller: DubbingController
    var chooseLanguages: () -> Void

    var body: some View {
        StateCard(
            badge: PairBadge(controller: controller),
            symbol: "arrow.down",
            title: "Language pack missing",
            message: "Apple Translate needs the \(pairName) pack on this Mac. Download once — then Start works offline.",
            primaryTitle: "Download pack",
            primaryAction: { Task { await controller.start() } },
            secondaryTitle: "Choose different languages",
            secondaryAction: chooseLanguages
        )
    }

    private var pairName: String {
        let source = controller.sourceChoices.first { $0.id == controller.sourceID }?.name ?? "source"
        let target = controller.targetChoices.first { $0.id == controller.targetID }?.name ?? "target"
        return "\(source) → \(target)"
    }
}

private struct UnsupportedPairCard: View {
    @Bindable var controller: DubbingController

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
            .padding(.vertical, 10)
        }
    }
}

private struct PairBadge: View {
    @Bindable var controller: DubbingController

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

private struct StateCard<Badge: View>: View {
    var badge: Badge
    var symbol: String
    var title: String
    var message: String
    var primaryTitle: String
    var primaryAction: () -> Void
    var secondaryTitle: String
    var secondaryAction: () -> Void

    var body: some View {
        Card {
            VStack(spacing: 18) {
                badge
                Image(systemName: symbol)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.blue)
                    .frame(width: 44, height: 44)
                    .background(Color.blue.opacity(0.12), in: Circle())
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 420)
                Button(primaryTitle, action: primaryAction)
                    .buttonStyle(GradientButtonStyle())
                    .frame(maxWidth: 360)
                Button(secondaryTitle, action: secondaryAction)
                    .buttonStyle(.link)
                    .font(.callout)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }
}

// MARK: - Live HUD

private struct LiveHUD: View {
    @Bindable var controller: DubbingController
    @Binding var acknowledgedNoAudio: Bool
    var openVoiceSheet: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                AppMark(size: 30)
                Text("LIVE")
                    .font(.caption.weight(.heavy))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.green.opacity(0.18), in: Capsule())
                    .overlay(alignment: .leading) {
                        Circle().fill(Color.green).frame(width: 6, height: 6).offset(x: -2)
                    }
                Spacer()
                Text(codePair)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.10), in: Capsule())
            }

            WavePanel(level: controller.inputLevel, active: true)

            if hasAudio || acknowledgedNoAudio {
                VStack(alignment: .leading, spacing: 10) {
                    Text(headline)
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentTransition(.opacity)
                    Text(subline)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .animation(.easeOut(duration: 0.25), value: headline)
            } else {
                NoAudioState(
                    acknowledge: { acknowledgedNoAudio = true },
                    openPrivacy: { controller.openPrivacySettings() }
                )
            }

            HStack(spacing: 12) {
                Button {
                    controller.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(minWidth: 90)
                }
                .buttonStyle(PillButtonStyle(tint: .red))
                .keyboardShortcut(.return, modifiers: [])

                Button("Voice…", action: openVoiceSheet)
                    .buttonStyle(PillButtonStyle(tint: .white))

                Spacer()

                HStack(spacing: 8) {
                    Text("Original")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Slider(value: $controller.originalLevel, in: 0...1)
                        .frame(width: 120)
                        .tint(.white)
                    Text("\(Int(controller.originalLevel * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 36, alignment: .trailing)
                }
            }

            if recent.count > 0 {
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
        .padding(22)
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
        .shadow(color: .black.opacity(0.25), radius: 30, x: 0, y: 18)
        .environment(\.colorScheme, .dark)
    }

    private var hasAudio: Bool {
        !controller.lines.isEmpty || !controller.liveHeard.isEmpty || controller.inputLevel > 0.02
    }

    private var headline: String {
        if let last = controller.lines.last {
            return last.spoken.isEmpty ? "Translating…" : last.spoken
        }
        return controller.liveHeard.isEmpty ? "Listening…" : "Listening…"
    }

    private var subline: String {
        if !controller.liveHeard.isEmpty { return controller.liveHeard }
        if let last = controller.lines.last { return last.heard }
        return "Speech from the video shows here as it’s heard."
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

private struct NoAudioState: View {
    var acknowledge: () -> Void
    var openPrivacy: () -> Void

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
            Text("Play something in another app — YouTube, Safari, Zoom — then Audio Dub catches the next pause or 8-second window.")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("I’m playing audio", action: acknowledge)
                .buttonStyle(GradientButtonStyle())
                .frame(maxWidth: 300)
            Button("Open privacy settings", action: openPrivacy)
                .buttonStyle(.link)
                .font(.caption)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

private struct WavePanel: View {
    var level: Float
    var active: Bool

    var body: some View {
        HStack(spacing: 18) {
            WaveformBars(level: level, active: active)
                .frame(maxWidth: .infinity)
            LevelRing(level: level)
                .frame(width: 44, height: 44)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct WaveformBars: View {
    var level: Float
    var active: Bool
    private let count = 32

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
                        .frame(width: 4, height: max(4, 54 * min(height, 1)))
                }
            }
            .frame(height: 56)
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
                .font(.caption.weight(.bold))
                .foregroundStyle(.white.opacity(0.85))
        }
    }
}

// MARK: - Voice & original sheet

private struct VoiceAndOriginalSheet: View {
    @Bindable var controller: DubbingController
    @Binding var appearanceMode: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Voice & original")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Section("Voice") {
                        voicePicker("Voice", $controller.voiceID)
                        HStack {
                            Button("Preview") { controller.previewVoice() }
                                .disabled(controller.voiceID.isEmpty || controller.isPreparing)
                            Button("Download voices…") { controller.openVoiceSettings() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        StatusRow(symbol: controller.voiceReady ? "speaker.wave.2" : "speaker.slash", tint: controller.voiceSoundsSynthetic ? .orange : .blue, text: controller.voiceDetail)
                        StatusRow(symbol: controller.speechReady ? "checkmark.circle" : "exclamationmark.circle", tint: controller.speechReady ? .green : .orange, text: controller.speechDetail)
                    }

                    Section("Speech") {
                        TuningSlider(title: "Rate", value: $controller.speechRate, range: Double(AVSpeechUtteranceMinimumSpeechRate)...Double(AVSpeechUtteranceMaximumSpeechRate), format: "%.2f")
                        TuningSlider(title: "Pitch", value: $controller.speechPitch, range: 0.5...2.0, format: "%.2f")
                        TuningSlider(title: "Speech volume", value: $controller.speechVolume, range: 0...1, format: "%.0f%%", scale: 100)
                        TuningSlider(title: "Sentence pause", value: $controller.sentencePause, range: 0...2, format: "%.1fs")
                    }

                    Section("Original audio") {
                        TuningSlider(title: "Original behind the dub", value: $controller.originalLevel, range: 0...1, format: "%.0f%%", scale: 100)
                        Text("The dubbed voice stays at full volume. The video’s own audio plays quietly behind it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Section("Appearance") {
                        Picker("Appearance", selection: $appearanceMode) {
                            Text("System").tag("system")
                            Text("Light").tag("light")
                            Text("Dark").tag("dark")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 460, height: 620)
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

private struct Section<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.caption2.weight(.heavy))
                .foregroundStyle(.secondary)
            content
        }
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
            .font(.callout)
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
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
    }
}

// MARK: - Chrome

private struct Backdrop: View {
    var body: some View {
        LinearGradient(
            colors: [Color(nsColor: .windowBackgroundColor), Color.blue.opacity(0.07), Color.pink.opacity(0.05)],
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
            .padding(26)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.10), radius: 28, x: 0, y: 16)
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
            .padding(.vertical, 12)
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
            .padding(.vertical, 9)
            .background(tint.opacity(tint == .white ? 0.12 : 0.18), in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
