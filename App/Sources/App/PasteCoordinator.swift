import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ClipDomain
import CoreGraphics
import QuickPasteFeature
import os

@MainActor
final class PasteCoordinator: ClipDelivering {
  typealias StatusHandler = @MainActor (String) -> Void

  private let copier: PasteboardClipCopier
  private let onBeforePaste: @MainActor () -> Void
  private let onStatus: StatusHandler
  private let mayHandBack: @MainActor () -> Bool
  // Keep a strong reference for the lifetime of the panel. NSWorkspace may
  // return a short-lived wrapper that disappears if retained weakly.
  private var targetApplication: NSRunningApplication?

  init(
    copier: PasteboardClipCopier,
    onBeforePaste: @escaping @MainActor () -> Void,
    onStatus: @escaping StatusHandler,
    mayHandBack: @escaping @MainActor () -> Bool = { true }
  ) {
    self.copier = copier
    self.onBeforePaste = onBeforePaste
    self.onStatus = onStatus
    self.mayHandBack = mayHandBack
  }

  func prepare(targetApplication: NSRunningApplication?) {
    guard targetApplication?.bundleIdentifier != Bundle.main.bundleIdentifier else {
      self.targetApplication = nil
      return
    }
    self.targetApplication = targetApplication
  }

  func deliver(_ clip: ClipSummary, mode: ClipDeliveryMode) async throws {
    // First: a missing image file throws before the target is used up, so
    // the panel stays open (the model reports it, records no use) and the
    // next pick still pastes into the same app.
    let item = try await copier.item(for: clip)
    let preparedTarget = targetApplication
    defer { targetApplication = nil }
    // One permission read for the whole delivery, made while the clip is copied.
    async let readAccess: PostEventAccess =
      mode == .copyOnly ? .notGranted : await PostEventAccess.read()
    try copier.write(item)

    guard mode != .copyOnly else {
      onStatus("Copied to the clipboard.")
      return
    }
    guard let targetApplication = preparedTarget, !targetApplication.isTerminated else {
      onStatus("Copied; the original application is no longer available.")
      return
    }
    let access = await readAccess
    switch access {
    case .granted:
      // A surface that takes focus (the Library trial) can't hand it back
      // once the person chose another app during the load or the read: no
      // activation, no ⌘V. Quick Paste never takes focus and always may.
      guard mayHandBack() else {
        onStatus("Copied; another app came to the front, so nothing was pasted.")
        return
      }
    case .grantedSinceLaunch:
      onBeforePaste()
      onStatus("Copied. Quit and reopen Copyloom to finish enabling automatic paste.")
      return
    case .notGranted:
      onBeforePaste()
      onStatus("Copied. Enable Automatic Paste from the Copyloom menu.")
      return
    }

    let wasAlreadyFrontmost =
      NSWorkspace.shared.frontmostApplication?.processIdentifier
      == targetApplication.processIdentifier
    onBeforePaste()
    if !wasAlreadyFrontmost {
      guard targetApplication.activate(options: []) else {
        onStatus("Copied; Copyloom could not reactivate the original application.")
        return
      }
      guard await waitUntilFrontmost(targetApplication) else {
        onStatus("Copied; the original application did not become active in time.")
        return
      }
    }

    // A nonactivating panel leaves the target app frontmost while borrowing
    // key-window status; give AppKit a short focus-settling window after
    // hiding (shorter when the app never lost frontmost status), then verify
    // the frontmost PID did not change (T5).
    try? await Task.sleep(for: .milliseconds(wasAlreadyFrontmost ? 70 : 120))
    guard
      NSWorkspace.shared.frontmostApplication?.processIdentifier
        == targetApplication.processIdentifier
    else {
      onStatus("Copied; focus changed before automatic paste.")
      return
    }

    do {
      try PasteKeystroke.postCommandV()
      onStatus(
        mode == .plainText ? "Pasted as plain text." : "Pasted into the original application.")
    } catch {
      onStatus("Copied; could not send Command-V.")
    }
  }

  /// What came of asking for Accessibility.
  enum AccessRequestOutcome {
    case granted
    /// The person chose to open System Settings, where the grant may come later.
    case pendingInSettings
    /// The person chose to copy only.
    case declined
    /// Switched on since Copyloom started; it pastes once reopened.
    case needsReopen
  }

  @discardableResult
  func requestPostEventAccess() -> AccessRequestOutcome {
    switch PostEventAccess.current() {
    case .granted:
      onStatus("Automatic paste is enabled.")
      return .granted
    case .grantedSinceLaunch:
      onStatus("Quit and reopen Copyloom to finish enabling automatic paste.")
      return .needsReopen
    case .notGranted:
      break
    }

    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "Enable Automatic Paste?"
    alert.informativeText = """
      Copyloom can copy without permission. To paste the selected clip into the application you were using, macOS requires Accessibility permission so Copyloom can send Command-V.

      Copyloom does not use this permission to monitor your keyboard. You can continue using Command-Return for copy-only behavior.
      """
    alert.addButton(withTitle: "Open Accessibility Settings")
    alert.addButton(withTitle: "Copy Only")
    guard alert.runModal() == .alertFirstButtonReturn else {
      onStatus("Automatic paste remains disabled; copy-only still works.")
      return .declined
    }

    // Adds Copyloom to the list on its first request, with macOS's own prompt.
    // Its answer is the one the process started with (`PostEventAccess`), so
    // the live state decides whether the list still needs opening.
    _ = CGRequestPostEventAccess()
    if PostEventAccess.current() == .granted {
      onStatus("Automatic paste is enabled.")
      return .granted
    }
    Self.openAccessibilitySettings()
    // The name System Settings lists: a Debug build is "Copyloom Debug" (ADR 0008).
    let name =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
      ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Copyloom"
    onStatus("Switch on \(name) under Accessibility in System Settings.")
    return .pendingInSettings
  }

  /// The Accessibility list in System Settings (on macOS 27 it is under
  /// Device Control and Data Access).
  static func openAccessibilitySettings() {
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      NSWorkspace.shared.open(url)
    }
  }

  private func waitUntilFrontmost(_ target: NSRunningApplication) async -> Bool {
    for _ in 0..<20 {
      if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
        return true
      }
      try? await Task.sleep(for: .milliseconds(20))
      guard !Task.isCancelled else { return false }
    }
    return false
  }
}

typealias PostEventAccess = AutomaticPasteAccess

/// Reads both answers macOS gives (see `AutomaticPasteAccess`).
extension AutomaticPasteAccess {
  /// Whether this process has seen Accessibility trust.
  private nonisolated static let trustSeen = OSAllocatedUnfairLock(initialState: false)

  /// Asks the permission service, which can block briefly while the setting
  /// changes: on the main actor only at launch and when the person asks for
  /// access; elsewhere `read()` does it off the main actor.
  nonisolated static func current() -> AutomaticPasteAccess {
    let trustedNow = AXIsProcessTrustedWithOptions(nil)
    let seen = trustSeen.withLock { seen in
      if trustedNow { seen = true }
      return seen
    }
    return AutomaticPasteAccess(
      trustedNow: trustedNow, grantedAtLaunch: CGPreflightPostEventAccess(), trustSeen: seen)
  }

  nonisolated static func read() async -> AutomaticPasteAccess {
    await Task.detached { current() }.value
  }
}

/// Posts one synthetic Command-V. Shared by Quick Paste and the Paste Queue;
/// callers check `PostEventAccess` first.
enum PasteKeystroke {
  static func postCommandV() throws {
    guard let source = CGEventSource(stateID: .combinedSessionState),
      let keyDown = CGEvent(
        keyboardEventSource: source,
        virtualKey: CGKeyCode(kVK_ANSI_V),
        keyDown: true
      ),
      let keyUp = CGEvent(
        keyboardEventSource: source,
        virtualKey: CGKeyCode(kVK_ANSI_V),
        keyDown: false
      )
    else {
      throw PasteError.unableToCreateEvent
    }

    keyDown.flags = .maskCommand
    keyUp.flags = .maskCommand
    keyDown.post(tap: .cgSessionEventTap)
    keyUp.post(tap: .cgSessionEventTap)
  }
}

private enum PasteError: Error {
  case unableToCreateEvent
}
