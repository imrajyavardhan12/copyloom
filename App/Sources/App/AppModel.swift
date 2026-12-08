import AppKit
import Carbon.HIToolbox
import ClipArchive
import ClipDomain
import ClipStore
import ClipboardCapture
import Foundation
import LibraryFeature
import LoginItemFeature
import Observation
import QuickPasteFeature

@MainActor
@Observable
final class AppModel {
  private(set) var captureEnabled: Bool
  private(set) var capturePaused: Bool
  private(set) var clipCount = 0
  private(set) var postEventAccess = PostEventAccess.notGranted
  var automaticPasteEnabled: Bool { postEventAccess == .granted }
  private(set) var statusText: String
  private(set) var lastEventText: String?
  private(set) var retentionDays: Int = CaptureSettings.defaultRetentionDays
  private(set) var ignoredAppCount = 0
  private(set) var ignoredBundleIdentifiers: [String] = []
  /// Settings → General → "Open Copyloom at login"; off until the user turns it on.
  /// Made on first use: reading the status asks the system's login-item
  /// service, which a launch that never opens Settings shouldn't wait for.
  @ObservationIgnored private(set) lazy var openAtLogin = OpenAtLoginModel(
    service: SystemLoginItem.forThisBuild())

  @ObservationIgnored private let settingsStore: CaptureSettingsStore
  @ObservationIgnored private var settings: CaptureSettings
  @ObservationIgnored private var database: AppDatabase?
  @ObservationIgnored private var captureService: ClipboardCaptureService?
  @ObservationIgnored private var monitor: PasteboardPollingMonitor?
  @ObservationIgnored private var libraryWindowController: LibraryWindowController?
  @ObservationIgnored private let toastHUD = ToastHUD()
  @ObservationIgnored private var globalHotKey: GlobalHotKey?
  @ObservationIgnored private var libraryHotKey: GlobalHotKey?
  @ObservationIgnored private var pasteNextHotKey: GlobalHotKey?
  @ObservationIgnored private var collectModeHotKey: GlobalHotKey?
  @ObservationIgnored private var ocrTask: Task<Void, Never>?
  @ObservationIgnored private var permissionWatch: Task<Void, Never>?
  @ObservationIgnored private var prewarmTask: Task<Void, Never>?
  @ObservationIgnored private var notificationObservers:
    [(center: NotificationCenter, token: any NSObjectProtocol)] = []
  /// Numbers each permission read, so one that finishes late can't replace a newer answer.
  @ObservationIgnored private var accessReadCount = 0
  private(set) var libraryModel: LibraryModel?
  /// Session-only Paste Queue (ADR 0007); nil when storage is unavailable.
  private(set) var pasteQueue: PasteQueueModel?

  init(defaults: UserDefaults = .standard) {
    let store = CaptureSettingsStore(defaults: defaults)
    let loaded = store.load()
    settingsStore = store
    settings = loaded.settings
    retentionDays = loaded.settings.retentionDays
    ignoredAppCount = loaded.settings.ignoredBundleIdentifiers.count
    ignoredBundleIdentifiers = loaded.settings.ignoredBundleIdentifiers.sorted()

    let initialCaptureEnabled = loaded.settings.captureEnabled
    let initialCapturePaused = initialCaptureEnabled && loaded.settings.capturePaused
    captureEnabled = initialCaptureEnabled
    capturePaused = initialCapturePaused
    if loaded.didFailClosed {
      statusText = "Settings invalid — capture is off"
      lastEventText =
        loaded.errorDescription
        ?? "Capture settings were unreadable. Exclusions were restored to safe defaults."
    } else {
      statusText =
        initialCaptureEnabled
        ? (initialCapturePaused ? "Capture is paused" : "Monitoring clipboard")
        : "Capture is off"
    }

    do {
      let database = try AppDatabase.open(at: Self.databaseURL())
      self.database = database
      let service = ClipboardCaptureService(
        pasteboard: NSPasteboardReader(),
        repository: database.repository,
        configuration: captureConfiguration(),
        // Slice 4 activates real image capture: the Vision gate from slice 3
        // replaces the disabled default. Images now persist after screening.
        imagePreflight: VisionImagePreflight()
      )
      captureService = service
      monitor = PasteboardPollingMonitor(service: service) { [weak self] outcome in
        self?.handle(outcome)
      }
      let repository = database.repository
      let pasteQueue = PasteQueueModel(
        repository: repository,
        delivery: PasteQueueDelivery(
          copier: PasteboardClipCopier { await repository.image(for: $0) })
      )
      self.pasteQueue = pasteQueue
      // Transform results saved as clips pass the same text gate as a real
      // copy: size ceiling, sensitive detector, then kind classification.
      let outputGate = TextOutputGate()
      // Export applies the same gate as capture to every stored text, and
      // skips images whose OCR text was withheld. The gate is a required
      // argument of `ArchiveExporter`, so it cannot be left out.
      let archiveExporter = ArchiveExporter(
        source: database.archiveSource(),
        isExportable: { outputGate.kind(for: $0) != nil },
        createdBy: ArchiveManifest.CreatedBy(
          app: "Copyloom",
          appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "0",
          schemaVersion: AppDatabase.schemaVersion)
      )
      // Import applies the same gates as capture to everything an archive
      // carries (text gate, and the Vision-backed image gate), and nothing
      // is written until the user has seen the plan.
      let importActions = LibraryImportWiring.actions(
        database: database,
        textGate: outputGate,
        imageGate: ImageAcceptanceGate(
          preflight: VisionImagePreflight(), configuration: captureConfiguration()),
        retentionDays: { [weak self] in await self?.retentionDays }
      )
      let libraryModel = LibraryModel(
        repository: database.repository,
        transformOutputKind: { outputGate.kind(for: $0) },
        clipboardRead: { [weak self] in
          CapturePolicy().readSafeSnippetClipboard(
            from: NSPasteboardReader(),
            ignoredBundleIdentifiers: self?.settings.ignoredBundleIdentifiers
              ?? CaptureSettings.defaultIgnoredBundleIdentifiers
          )
        },
        libraryExporter: { destination in
          do {
            let manifest = try await archiveExporter.export(to: destination)
            return LibraryExportSummary(
              clips: manifest.counts.clips, attachments: manifest.counts.attachments,
              snippets: manifest.counts.snippets,
              skippedSensitive: manifest.skipped.sensitive,
              skippedQuarantinedImages: manifest.skipped.quarantinedImage,
              skippedMissingAttachments: manifest.skipped.missingAttachment)
          } catch ArchiveError.destinationExists {
            throw LibraryExportFailure.destinationExists
          }
        },
        libraryImportPlanner: importActions.plan,
        libraryImporter: importActions.apply
      )
      self.libraryModel = libraryModel
      // ADR 0009: the non-activating Library panel is Copyloom's unified
      // clipboard surface in both Debug and Release builds.
      let libraryCoordinator = PasteCoordinator(
        copier: PasteboardClipCopier { await repository.image(for: $0) },
        onBeforePaste: { [weak self] in self?.libraryWindowController?.hide() },
        onStatus: { [weak self] in self?.lastEventText = $0 },
        mayHandBack: { [weak self] in self?.libraryWindowController?.mayHandBack() ?? false })
      self.libraryWindowController = LibraryWindowController(
        model: libraryModel, pasteQueue: pasteQueue, pasteCoordinator: libraryCoordinator,
        onToggleCollectMode: { [weak self] in self?.toggleCollectMode() })
      // M3 slice 4: serial background OCR over stored images. Idle
      // priority, cancellable, crash-resumable via image_ocr_jobs; the
      // 5 s poll also picks up captures made after launch within seconds.
      let ocrQueue = ImageOCRQueue(
        repository: database.repository,
        recognizer: VisionTextRecognizer()
      )
      ocrTask = Task.detached(priority: .background) {
        await ocrQueue.runUntilCancelled(pollInterval: .seconds(5))
      }
      #if DEBUG
        // Offscreen preview renders and measurements must not claim the installed copy's shortcuts.
        let registersShortcuts = !PreviewMode.isEnabled || PreviewMode.isLive
      #else
        let registersShortcuts = true
      #endif
      if registersShortcuts {
        do {
          globalHotKey = try GlobalHotKey(
            keyCode: kVK_ANSI_V, modifiers: cmdKey | controlKey,
            identifier: GlobalHotKey.quickPasteIdentifier
          ) { [weak self] in self?.toggleLibrary() }
        } catch {
          lastEventText = "The ⌃⌘V shortcut is unavailable; use the Copyloom menu."
        }
        do {
          // Separate registration so a ⌃⌘L conflict degrades to menu-only
          // Library access without disturbing the paste shortcut.
          libraryHotKey = try GlobalHotKey(
            keyCode: kVK_ANSI_L, modifiers: cmdKey | controlKey,
            identifier: GlobalHotKey.libraryIdentifier
          ) { [weak self] in self?.toggleLibrary() }
        } catch {
          lastEventText =
            (lastEventText.map { $0 + " " } ?? "")
            + "The ⌃⌘L Library shortcut is unavailable; use the Copyloom menu."
        }
        do {
          // Own registration, like ⌃⌘L: a clash leaves Paste Next in the menu.
          pasteNextHotKey = try GlobalHotKey(
            keyCode: kVK_ANSI_V, modifiers: controlKey | optionKey,
            identifier: GlobalHotKey.pasteNextIdentifier
          ) { [weak self] in self?.pasteNextFromQueue() }
        } catch {
          lastEventText =
            (lastEventText.map { $0 + " " } ?? "")
            + "The ⌃⌥V Paste Next shortcut is unavailable; use the Copyloom menu."
        }
        do {
          // Own registration: a clash leaves Collect Mode in the menu.
          collectModeHotKey = try GlobalHotKey(
            keyCode: kVK_ANSI_C, modifiers: controlKey | optionKey,
            identifier: GlobalHotKey.collectModeIdentifier
          ) { [weak self] in self?.toggleCollectMode() }
        } catch {
          lastEventText =
            (lastEventText.map { $0 + " " } ?? "")
            + "The ⌃⌥C Collect Mode shortcut is unavailable; use the Copyloom menu."
        }
      }
      #if DEBUG
        let isPreview = PreviewMode.isEnabled
      #else
        let isPreview = false
      #endif
      // Preview mode (developer-only, DEBUG) runs on a synthetic database:
      // never start capture or retention there.
      if captureEnabled && !capturePaused && !isPreview {
        monitor?.start()
      }
      refreshClipCount()
      if !isPreview {
        runRetentionCleanup()
        prewarmTask = Task { @MainActor [weak self] in
          try? await Task.sleep(for: .milliseconds(400))
          guard !Task.isCancelled else { return }
          self?.libraryWindowController?.prewarm()
        }
      }
      #if DEBUG
        if isPreview {
          PreviewMode.launch(
            model: self, repository: database.repository, libraryModel: libraryModel)
        }
      #endif
    } catch {
      captureEnabled = false
      capturePaused = false
      statusText = "Storage unavailable — capture is off"
      lastEventText = "Copyloom preserved the database and did not start capture."
    }
    // Outside the database setup: the status menu shows the grant even when
    // storage failed to open.
    postEventAccess = PostEventAccess.current()
    // Opening a menu reads the grant again, so the status menu shows it
    // switched on or off in System Settings without a relaunch: the read
    // finishes after the menu is drawn, so by its next opening at the latest.
    // Any menu of the app triggers it; only a change re-renders.
    observe(NotificationCenter.default, NSMenu.didBeginTrackingNotification) {
      $0.refreshPermissionStatus()
    }
    // Cleanly stop timers, OCR, hotkeys, and SQLite on ⌘Q or logout/shutdown.
    observe(NotificationCenter.default, NSApplication.willTerminateNotification) {
      $0.shutdown()
    }
    // Pause polling while the Mac sleeps and adopt the post-wake changeCount on wake.
    let workspaceCenter = NSWorkspace.shared.notificationCenter
    observe(workspaceCenter, NSWorkspace.willSleepNotification) { $0.handleWillSleep() }
    observe(workspaceCenter, NSWorkspace.didWakeNotification) { $0.handleDidWake() }
  }

  func enableCapture() {
    guard captureService != nil else { return }

    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "Enable Clipboard Capture?"
    alert.informativeText = """
      Copyloom will read new clipboard changes and save accepted history locally. Protected clipboard markers and high-confidence secrets are skipped before storage. No clipboard content leaves this Mac.

      On newer macOS versions, allow pasteboard access when the system asks. You can pause or disable capture at any time.
      """
    alert.addButton(withTitle: "Enable Capture")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }

    settings.captureEnabled = true
    settings.capturePaused = false
    persistSettings()
    captureEnabled = true
    capturePaused = false
    applyConfiguration()
    captureService?.adoptCurrentChangeCount()
    monitor?.start()
    statusText = "Monitoring clipboard"
    lastEventText = "Waiting for the next copy."
    runRetentionCleanup()
  }

  func disableCapture() {
    pasteQueue?.stopCollecting()
    monitor?.stop()
    captureService?.adoptCurrentChangeCount()
    settings.captureEnabled = false
    settings.capturePaused = false
    persistSettings()
    captureEnabled = false
    capturePaused = false
    applyConfiguration()
    statusText = "Capture is off"
    lastEventText = nil
  }

  func togglePause() {
    guard captureEnabled else { return }
    capturePaused.toggle()
    settings.capturePaused = capturePaused
    persistSettings()
    applyConfiguration()

    if capturePaused {
      pasteQueue?.stopCollecting()
      monitor?.stop()
      captureService?.adoptCurrentChangeCount()
      statusText = "Capture is paused"
      lastEventText = nil
    } else {
      captureService?.adoptCurrentChangeCount()
      monitor?.start()
      statusText = "Monitoring clipboard"
      lastEventText = "Copies made while paused were not captured."
    }
  }

  func ignoreNextCopy() {
    guard captureEnabled && !capturePaused else { return }
    captureService?.ignoreNextCopy()
    lastEventText = "The next clipboard change will be ignored."
    showToast("Next copy will be ignored", symbol: "eye.slash")
  }

  // MARK: - Privacy settings (M2.6)

  func addIgnoredBundleID(_ bundleID: String) {
    let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return }
    settings.ignoredBundleIdentifiers.insert(trimmed)
    settings = settings.normalized()
    persistSettings()
    applyConfiguration()
    lastEventText = "Copies from \(trimmed) will not be saved."
  }

  func removeIgnoredBundleID(_ bundleID: String) {
    settings.ignoredBundleIdentifiers.remove(bundleID.lowercased())
    // Never allow an empty exclusion set to persist silently; restore defaults
    // if the user removes everything so password managers stay excluded.
    if settings.ignoredBundleIdentifiers.isEmpty {
      settings.ignoredBundleIdentifiers = CaptureSettings.defaultIgnoredBundleIdentifiers
      lastEventText = "Ignore list was empty; restored safe defaults."
    }
    settings = settings.normalized()
    persistSettings()
    applyConfiguration()
  }

  func resetIgnoredToDefaults() {
    settings.ignoredBundleIdentifiers = CaptureSettings.defaultIgnoredBundleIdentifiers
    settings = settings.normalized()
    persistSettings()
    applyConfiguration()
    lastEventText = "Ignored applications reset to safe defaults."
  }

  func updateRetentionDays(_ days: Int) {
    settings.retentionDays = days
    settings = settings.normalized()
    persistSettings()
    // Lowering the window should purge immediately, not on next launch.
    runRetentionCleanup()
  }

  func refreshPermissionStatus() {
    Task { @MainActor [weak self] in await self?.readPostEventAccess() }
  }

  /// Reads the grant and shows it, unless a read started later has already
  /// answered; returns what it read.
  @discardableResult
  private func readPostEventAccess() async -> PostEventAccess {
    accessReadCount &+= 1
    let read = accessReadCount
    let access = await PostEventAccess.read()
    // Set only on a change: every set re-renders the menu, and this runs as it opens.
    if read == accessReadCount, access != postEventAccess {
      postEventAccess = access
    }
    return postEventAccess
  }

  /// macOS says nothing when Accessibility is switched, so while the person
  /// is likely to be in System Settings this reads the grant once a second,
  /// for up to five minutes, until it changes, and says so when it is granted.
  private func watchForPostEventAccess(from start: PostEventAccess) {
    permissionWatch?.cancel()
    // The setup message, replaced when the grant arrives unless something
    // else has been reported since.
    let setupMessage = lastEventText
    permissionWatch = Task { @MainActor [weak self] in
      for _ in 0..<300 {
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, let self else { return }
        let access = await readPostEventAccess()
        guard !Task.isCancelled else { return }
        if access != start {
          if access != .notGranted, lastEventText == setupMessage {
            lastEventText =
              access == .granted
              ? "Automatic paste is enabled."
              : "Quit and reopen Copyloom to finish enabling automatic paste."
          }
          return
        }
      }
    }
  }

  func openAccessibilitySettings() {
    // The watch follows changes from the grant as it is now, not as shown.
    Task { @MainActor [weak self] in
      guard let self else { return }
      watchForPostEventAccess(from: await readPostEventAccess())
    }
    PasteCoordinator.openAccessibilitySettings()
  }

  struct RunningAppCandidate: Identifiable, Hashable {
    let bundleIdentifier: String
    let displayName: String
    var id: String { bundleIdentifier }
  }

  func runningAppCandidates() -> [RunningAppCandidate] {
    let ownBundleID = Bundle.main.bundleIdentifier?.lowercased()
    let ignored = Set(settings.ignoredBundleIdentifiers.map { $0.lowercased() })
    return NSWorkspace.shared.runningApplications.compactMap { app in
      guard let bundleID = app.bundleIdentifier?.lowercased(), !bundleID.isEmpty else {
        return nil
      }
      guard bundleID != ownBundleID, !ignored.contains(bundleID) else { return nil }
      let name = app.localizedName ?? bundleID
      return RunningAppCandidate(bundleIdentifier: bundleID, displayName: name)
    }
    .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
  }

  /// Deletes clips older than the retention window. Pinned/favorite exempt.
  /// Tombstones older than the window are hard-purged in the same pass so
  /// disk stays bounded to roughly two retention windows.
  func deleteExpiredNow() {
    guard let repository = database?.repository else { return }
    let days = settings.retentionDays
    Task { [weak self] in
      do {
        let cutoff = Date().addingTimeInterval(TimeInterval(-days * 24 * 3_600))
        let expired = try await repository.deleteExpired(before: cutoff)
        let purged = try await repository.purgeDeleted(before: cutoff)
        // Disk only: if it fails, the next pass removes the files.
        _ = try? await self?.database?.reconcileAttachments()
        guard !Task.isCancelled else { return }
        self?.refreshClipCount()
        if expired > 0 {
          let noun = expired == 1 ? "clip" : "clips"
          var message = "Deleted \(expired) expired \(noun) older than \(days) days."
          if purged > 0 {
            message += " Purged \(purged) old deletions."
          }
          self?.lastEventText = message
        } else if purged > 0 {
          self?.lastEventText = "Purged \(purged) old deletions."
        } else {
          self?.lastEventText = "No clips older than \(days) days."
        }
      } catch {
        self?.lastEventText = "Retention cleanup failed; history was left untouched."
      }
    }
  }

  func toggleLibrary() {
    guard let library = libraryWindowController else { return }
    summonLibrary(library, target: NSWorkspace.shared.frontmostApplication, toggles: true)
  }

  #if DEBUG
    /// For `COPYLOOM_PREVIEW=measure` only.
    var measuredLibrary: LibraryWindowController? { libraryWindowController }
  #endif

  /// Menu bar "Open Library": opens it or brings it forward, never closes it.
  func showLibrary() {
    guard let library = libraryWindowController else { return }
    summonLibrary(library, target: NSWorkspace.shared.frontmostApplication, toggles: false)
  }

  private func summonLibrary(
    _ library: LibraryWindowController, target: NSRunningApplication?, toggles: Bool
  ) {
    // Open immediately using the cached permission grant so `tccd` IPC never
    // stalls the panel, then reconcile with a fresh read in the background.
    library.summon(target: target, canPaste: postEventAccess == .granted, toggles: toggles)
    Task { @MainActor [weak self] in
      guard let self else { return }
      let access = await readPostEventAccess()
      if library.isVisible {
        library.updatePasteAvailability(canPaste: access == .granted)
      }
    }
  }

  /// Pastes the next Paste Queue item into the frontmost app (⌃⌥V or the
  /// menu). From the menu, the status menu is still closing when the click
  /// lands, so give focus a moment to settle back first (Quick Paste needs
  /// the same before posting ⌘V).
  func pasteNextFromQueue(fromMenu: Bool = false) {
    guard let pasteQueue else { return }
    Task { @MainActor [weak self] in
      if fromMenu { try? await Task.sleep(for: .milliseconds(200)) }
      let outcome = await pasteQueue.pasteNext()
      guard let self else { return }
      // A fresh read: the shown state can be older than the delivery's.
      let access = await readPostEventAccess()
      guard let message = Self.statusText(for: outcome, access: access) else { return }
      lastEventText = message
      if let toast = Self.toast(for: outcome) {
        showToast(toast.message, symbol: toast.symbol)
      }
      if case .delivered = outcome { refreshClipCount() }
    }
  }

  var isCollectingCopies: Bool { pasteQueue?.isCollecting == true }

  func toggleCollectMode() {
    guard let pasteQueue else { return }
    if pasteQueue.isCollecting {
      let skipped = pasteQueue.collectSkippedCount
      pasteQueue.stopCollecting()
      let skippedNote = skipped > 0 ? " (\(skipped) skipped by privacy rules)" : ""
      lastEventText = "Collect Mode stopped · \(pasteQueue.count) queued\(skippedNote)."
      showToast("Stopped collecting · \(pasteQueue.count) queued", symbol: "tray")
      return
    }
    guard captureEnabled else {
      lastEventText = "Enable clipboard capture to use Collect Mode."
      showToast("Enable capture to collect copies", symbol: "exclamationmark.circle")
      return
    }
    guard !capturePaused else {
      lastEventText = "Resume clipboard capture to use Collect Mode."
      showToast("Resume capture to collect copies", symbol: "pause.circle")
      return
    }
    pasteQueue.startCollecting()
    lastEventText = "Collect Mode is on — each accepted copy appends to the Paste Queue."
    showToast("Collecting copies · ⌃⌥C to stop", symbol: "tray.and.arrow.down.fill")
  }

  func clearPasteQueue() {
    pasteQueue?.clear()
    lastEventText = "Paste Queue cleared."
  }

  /// Status lines name the kind and counts, never clip content.
  static func statusText(
    for outcome: PasteNextOutcome, access: PostEventAccess = .notGranted
  ) -> String? {
    func clips(_ count: Int) -> String { count == 1 ? "1 clip" : "\(count) clips" }
    func skippedNote(_ skipped: Int) -> String {
      skipped == 0 ? "" : " Skipped \(clips(skipped)) deleted since queueing."
    }
    switch outcome {
    case .busy:
      return nil
    case .empty:
      return "Paste Queue is empty. Add clips with ⇧↵ in the Library."
    case .exhausted(let skipped):
      return "Paste Queue finished.\(skippedNote(skipped))"
    case .refused(.copyloomFrontmost, _, let skipped):
      return
        "Switch to the app you want to paste into, then press ⌃⌥V. The queue did not advance.\(skippedNote(skipped))"
    case .refused(.keysHeld, _, let skipped):
      return
        "Release ⌃⌥ to paste; nothing was pasted and the queue did not advance.\(skippedNote(skipped))"
    case .refused(.targetChanged, _, let skipped):
      return
        "Another app came to the front, so nothing was pasted and the queue did not advance.\(skippedNote(skipped))"
    case .failed(let remaining, let skipped):
      return
        "Could not paste the queued clip; it stays next (\(clips(remaining)) queued).\(skippedNote(skipped))"
    case .delivered(let result, let kind, let remaining, let skipped):
      let left = remaining == 0 ? " Paste Queue finished." : " \(remaining) left in the queue."
      switch result {
      case .pasted:
        return "Pasted queued \(kind.label).\(left)\(skippedNote(skipped))"
      case .copied:
        return
          "Copied queued \(kind.label); press ⌘V to paste. \(access == .grantedSinceLaunch ? "Reopen Copyloom" : "Enable Automatic Paste") to paste directly.\(left)\(skippedNote(skipped))"
      case .unavailable, .refused:
        return nil
      }
    }
  }

  func requestAutomaticPastePermission() {
    // Let the status-menu click finish before presenting a modal alert. Without
    // this handoff, the originating click can activate the alert's default
    // button before the user has a chance to read the explanation.
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(500))
      guard let self else { return }
      let outcome = libraryWindowController?.requestPostEventAccess()
      let access = await readPostEventAccess()
      if outcome == .pendingInSettings { watchForPostEventAccess(from: access) }
    }
  }

  /// Exact app bundle path for the running process. Ad-hoc dev builds change
  /// identity on every rebuild, so the TCC entry must match this binary.
  var runningAppPath: String {
    Bundle.main.bundlePath
  }

  func revealRunningAppInFinder() {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: runningAppPath)])
  }

  func shutdown() {
    ocrTask?.cancel()
    ocrTask = nil
    permissionWatch?.cancel()
    permissionWatch = nil
    prewarmTask?.cancel()
    prewarmTask = nil
    for (center, token) in notificationObservers {
      center.removeObserver(token)
    }
    notificationObservers.removeAll()
    monitor?.stop()
    toastHUD.hide()
    libraryWindowController?.shutdown()
    libraryWindowController = nil
    globalHotKey = nil
    libraryHotKey = nil
    pasteNextHotKey = nil
    collectModeHotKey = nil
    pasteQueue?.clear()
    if let pendingID = libraryModel?.consumePendingDeleteForShutdown() {
      try? database?.deleteClipSynchronously(id: pendingID)
    }
    try? database?.close()
    database = nil
  }

  private func observe(
    _ center: NotificationCenter, _ name: Notification.Name,
    handler: @escaping @MainActor (AppModel) -> Void
  ) {
    let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        handler(self)
      }
    }
    notificationObservers.append((center, token))
  }

  private func handleWillSleep() {
    pasteQueue?.stopCollecting()
    monitor?.stop()
  }

  private func handleDidWake() {
    #if DEBUG
      if PreviewMode.isEnabled { return }
    #endif
    captureService?.adoptCurrentChangeCount()
    if captureEnabled && !capturePaused {
      monitor?.start()
    }
  }

  private func captureConfiguration() -> CaptureConfiguration {
    CaptureConfiguration(
      isEnabled: settings.captureEnabled,
      isPaused: settings.capturePaused,
      ignoredBundleIdentifiers: settings.ignoredBundleIdentifiers
    )
  }

  private func persistSettings() {
    settingsStore.save(settings)
    retentionDays = settings.retentionDays
    ignoredAppCount = settings.ignoredBundleIdentifiers.count
    ignoredBundleIdentifiers = settings.ignoredBundleIdentifiers.sorted()
  }

  private func applyConfiguration() {
    captureService?.updateConfiguration(captureConfiguration())
  }

  private func runRetentionCleanup() {
    guard database != nil else { return }
    let days = settings.retentionDays
    Task { [weak self] in
      guard let self else { return }
      do {
        let cutoff = Date().addingTimeInterval(TimeInterval(-days * 24 * 3_600))
        let expired = try await self.database?.repository.deleteExpired(before: cutoff) ?? 0
        _ = try await self.database?.repository.purgeDeleted(before: cutoff)
        // Deletes the files of attachments purged above, and crash orphans.
        // Disk only: if it fails, the next pass removes the files.
        _ = try? await self.database?.reconcileAttachments()
        guard !Task.isCancelled else { return }
        if expired > 0 {
          self.refreshClipCount()
        }
      } catch {
        // Leave history untouched; surface only on manual cleanup.
      }
    }
  }

  private func handle(_ outcome: CaptureOutcome) {
    switch outcome {
    case .noChange:
      break
    case .captured(let clip):
      statusText = "Monitoring clipboard"
      let queued = pasteQueue?.recordCapturedClip(clip.id) == true
      let source = clip.source?.applicationName ?? clip.source?.bundleIdentifier
      let base =
        source.map { "Captured \(clip.kind.label) from \($0)" }
        ?? "Captured \(clip.kind.label)"
      lastEventText = queued ? "\(base) (queued #\(pasteQueue?.count ?? 1))." : "\(base)."
      if queued {
        showToast(
          "Queued #\(pasteQueue?.count ?? 1) for Paste Next", symbol: "tray.and.arrow.down.fill")
      }
      refreshClipCount()
    case .skipped(.accessDenied):
      statusText = "Clipboard access is denied"
      lastEventText = "Allow Copyloom under Privacy & Security → Paste from Other Apps."
    case .skipped(.concealed), .skipped(.transient), .skipped(.autoGenerated):
      let collecting = isCollectingCopies
      pasteQueue?.recordCollectSkip()
      lastEventText =
        collecting
        ? "Protected copy was not saved or queued."
        : "Protected clipboard content was not saved."
      showToast(
        collecting ? "Not queued · protected" : "Protected copy skipped", symbol: "lock.shield")
    case .skipped(.sensitiveContent):
      let collecting = isCollectingCopies
      pasteQueue?.recordCollectSkip()
      lastEventText =
        collecting
        ? "Sensitive copy was not saved or queued."
        : "Sensitive content was not saved."
      showToast(
        collecting ? "Not queued · sensitive" : "Sensitive copy skipped", symbol: "hand.raised")
    case .skipped(.preflightTimeout):
      let collecting = isCollectingCopies
      pasteQueue?.recordCollectSkip()
      lastEventText =
        collecting
        ? "An image was not saved or queued during safety screening."
        : "An image was not saved during safety screening."
      if collecting { showToast("Not queued · image skipped", symbol: "exclamationmark.triangle") }
    case .skipped(.unreadableImage):
      let collecting = isCollectingCopies
      pasteQueue?.recordCollectSkip()
      lastEventText =
        collecting
        ? "An unreadable image was not saved or queued."
        : "An image could not be read and was not saved."
      if collecting {
        showToast("Not queued · unreadable image", symbol: "exclamationmark.triangle")
      }
    case .skipped(.ignoredApplication):
      let collecting = isCollectingCopies
      pasteQueue?.recordCollectSkip()
      lastEventText =
        collecting
        ? "A copy from an ignored app was not saved or queued."
        : "A copy from an ignored application was not saved."
      if collecting { showToast("Not queued · ignored app", symbol: "eye.slash") }
    case .skipped(.tooLarge):
      let collecting = isCollectingCopies
      pasteQueue?.recordCollectSkip()
      lastEventText =
        collecting
        ? "Oversize item was not saved or queued."
        : "Clipboard item exceeded the safety limit and was not saved."
      showToast(
        collecting ? "Not queued · item too large" : "Clipboard item too large",
        symbol: "exclamationmark.triangle")
    case .skipped(.ignoredNextCopy):
      lastEventText = "Clipboard change ignored."
    case .skipped(.emptyText), .skipped(.emptyImage), .skipped(.unsupportedType),
      .skipped(.ownWrite),
      .skipped(.inconsistentSnapshot):
      break
    case .skipped(.disabled), .skipped(.paused):
      break
    case .failed(.storage):
      statusText = "Capture encountered a storage error"
      lastEventText = "Capture is still running; no clipboard content was logged."
    }
  }

  private func showToast(_ message: String, symbol: String) {
    #if DEBUG
      if PreviewMode.isEnabled { return }
    #endif
    toastHUD.show(message, symbol: symbol)
  }

  private static func toast(for outcome: PasteNextOutcome) -> (message: String, symbol: String)? {
    switch outcome {
    case .busy:
      nil
    case .empty:
      ("Paste Queue is empty", "tray")
    case .exhausted:
      ("Paste Queue finished", "checkmark.circle")
    case .refused(.keysHeld, _, _):
      ("Release ⌃⌥ to paste next", "keyboard")
    case .refused(.copyloomFrontmost, _, _):
      ("Switch to target app to paste", "arrow.turn.up.right")
    case .refused(.targetChanged, _, _):
      ("Focus changed — not pasted", "exclamationmark.circle")
    case .failed:
      ("Could not paste queued clip", "exclamationmark.triangle")
    case .delivered(let result, _, let remaining, _):
      switch result {
      case .pasted:
        (
          remaining == 0 ? "Pasted · Queue finished" : "Pasted · \(remaining) left in queue",
          "checkmark.circle"
        )
      case .copied:
        (
          remaining == 0 ? "Copied · Press ⌘V" : "Copied · \(remaining) left in queue",
          "doc.on.doc"
        )
      case .unavailable, .refused:
        nil
      }
    }
  }

  private func refreshClipCount() {
    guard let repository = database?.repository else { return }
    Task { [weak self] in
      do {
        let count = try await repository.count()
        guard !Task.isCancelled else { return }
        self?.clipCount = count
      } catch {
        self?.statusText = "Unable to read local history"
      }
    }
  }

  private static func databaseURL() throws -> URL {
    let applicationSupport = try FileManager.default.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    )
    #if DEBUG
      let directoryName = PreviewMode.isEnabled ? PreviewMode.dataDirectoryName : "Copyloom"
    #else
      let directoryName = "Copyloom"
    #endif
    let directory = applicationSupport.appending(path: directoryName, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appending(path: "history.sqlite")
  }
}

extension ClipKind {
  fileprivate var label: String {
    switch self {
    case .text: "text"
    case .link: "link"
    case .image: "image"
    case .code: "code"
    case .color: "color"
    case .file: "file"
    }
  }
}
