import AppKit
import SwiftUI

@main
struct CopyloomApp: App {
  @State private var model = AppModel()

  var body: some Scene {
    MenuBarExtra {
      Label(model.statusText, systemImage: model.capturePaused ? "pause.circle" : "clipboard")
        .accessibilityLabel(model.statusText)

      Text("\(model.clipCount) clips stored locally")

      if let lastEvent = model.lastEventText {
        Text(lastEvent)
      }

      Divider()

      Button("Open Library") {
        model.showLibrary()
      }
      .keyboardShortcut("v", modifiers: [.control, .command])

      if let queue = model.pasteQueue {
        Button(queue.count == 0 ? "Paste Queue Is Empty" : "Paste Next (\(queue.count) Queued)") {
          model.pasteNextFromQueue(fromMenu: true)
        }
        .keyboardShortcut("v", modifiers: [.control, .option])
        .disabled(queue.count == 0)

        Button(
          queue.isCollecting
            ? "Stop Collecting Copies (\(queue.count) Queued)"
            : "Start Collecting Copies"
        ) {
          model.toggleCollectMode()
        }
        .keyboardShortcut("c", modifiers: [.control, .option])
        .disabled(!queue.isCollecting && (!model.captureEnabled || model.capturePaused))

        if queue.count > 0 {
          Button("Clear Paste Queue") {
            model.clearPasteQueue()
          }
        }
      }

      switch model.postEventAccess {
      case .granted:
        Label("Automatic Paste Enabled", systemImage: "checkmark.circle")
      case .grantedSinceLaunch:
        // A process keeps the grant it started with (PostEventAccess).
        Label("Reopen Copyloom to Finish Enabling Paste", systemImage: "arrow.clockwise.circle")
      case .notGranted:
        Button("Enable Automatic Paste…") {
          model.requestAutomaticPastePermission()
        }
      }

      Divider()

      if model.captureEnabled {
        Button(model.capturePaused ? "Resume Capture" : "Pause Capture") {
          model.togglePause()
        }

        Button("Ignore Next Copy") {
          model.ignoreNextCopy()
        }
        .disabled(model.capturePaused)

        Button("Delete Expired History (\(model.retentionDays)d, keeps pinned/favorites)…") {
          model.deleteExpiredNow()
        }

        Button("Turn Off Capture") {
          model.disableCapture()
        }
      } else {
        Button("Enable Clipboard Capture…") {
          model.enableCapture()
        }
      }

      Divider()

      Text("Ignoring \(model.ignoredAppCount) apps · keeps history \(model.retentionDays) days")
        .foregroundStyle(.secondary)

      Divider()

      SettingsLink {
        Text("Settings…")
      }
      .keyboardShortcut(",")

      Button("Quit Copyloom") {
        model.shutdown()
        NSApplication.shared.terminate(nil)
      }
      .keyboardShortcut("q")
    } label: {
      if model.isCollectingCopies {
        HStack(spacing: 3) {
          Image("MenuBarMark")
            .renderingMode(.template)
          Text("\(model.pasteQueue?.count ?? 0)")
            .monospacedDigit()
        }
        .accessibilityLabel("Copyloom")
      } else {
        Image("MenuBarMark")
          .renderingMode(.template)
          .accessibilityLabel("Copyloom")
      }
    }
    .menuBarExtraStyle(.menu)

    Settings {
      SettingsView(model: model)
    }
  }
}
