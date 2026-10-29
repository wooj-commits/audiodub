import AppKit
import SwiftUI
import Translation

@main
struct AudioDubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var controller = DubbingController()

    var body: some Scene {
        Window("Audio Dub", id: "main") {
            ContentView(controller: controller)
                .frame(minWidth: 680, minHeight: 580)
                .onAppear { appDelegate.controller = controller }
        }
        .defaultSize(width: 760, height: 700)

        MenuBarExtra {
            MenuBarPopover(controller: controller)
        } label: {
            Image(systemName: controller.isRunning ? "waveform" : "waveform.slash")
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarPopover: View {
    @Bindable var controller: DubbingController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                pill(controller.sourceChoices.first { $0.id == controller.sourceID }?.name ?? "—")
                Image(systemName: "arrow.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                pill(controller.targetChoices.first { $0.id == controller.targetID }?.name ?? "—")
                Spacer()
                if controller.isRunning {
                    Text("LIVE")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.15), in: Capsule())
                }
            }

            Text(status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    if controller.isRunning || controller.isPreparing {
                        controller.stop()
                    } else {
                        openWindow(id: "main")
                        Task { await controller.start() }
                    }
                } label: {
                    Label(
                        controller.isRunning || controller.isPreparing ? "Stop" : "Start dubbing",
                        systemImage: controller.isRunning || controller.isPreparing ? "stop.fill" : "play.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.isRunning || controller.isPreparing ? .red : .blue)
                .disabled(!controller.isRunning && !controller.isPreparing && !controller.canStart)

                Button("Open Audio Dub") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.bordered)
            }

            Divider()

            Button("Quit Audio Dub") {
                controller.stop()
                NSApp.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)
            .keyboardShortcut("q")
        }
        .padding(16)
        .frame(width: 320)
    }

    private var status: String {
        switch controller.phase {
        case .idle: return "One click to start. Dubbing runs here even when the window is closed."
        case .preparing(let message): return message
        case .listening: return "Dubbing is on. Each pause or 8-second window is spoken over the original."
        }
    }

    private func pill(_ text: String) -> some View {
        Text(text)
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.blue.opacity(0.10), in: Capsule())
            .foregroundStyle(.blue)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: DubbingController?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stop()
    }
}

struct MenuBarMenu: View {
    @Bindable var controller: DubbingController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(controller.isRunning || controller.isPreparing ? "Stop Dubbing" : "Start Dubbing") {
            if controller.isRunning || controller.isPreparing {
                controller.stop()
            } else {
                openWindow(id: "main")
                Task { await controller.start() }
            }
        }
        .disabled(!controller.isRunning && !controller.isPreparing && !controller.canStart)

        if let source = controller.sourceChoices.first(where: { $0.id == controller.sourceID })?.name,
           let target = controller.targetChoices.first(where: { $0.id == controller.targetID })?.name {
            Text("\(source) to \(target)")
        }

        Divider()

        Button("Open Audio Dub") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut("o")

        Button("Quit Audio Dub") {
            controller.stop()
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
