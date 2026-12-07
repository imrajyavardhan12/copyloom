import AppKit
import Carbon.HIToolbox
import ClipDomain
import LibraryFeature
import QuickPasteFeature
import SwiftUI
import os

/// AppKit-managed Library panel hosting the SwiftUI Library view (ADR 0009).
///
/// Hosted in a non-activating floating `NSPanel` so summoning with `⌃⌘V` or
/// `⌃⌘L` appears over the active app without switching Spaces or AeroSpace
/// workspaces. The panel is created on first use, not in `init`: `AppModel` is
/// built inside the App's own state graph, and `setFrameAutosaveName` restores
/// a saved frame that differs from the default, which forces a SwiftUI layout.
@MainActor
final class LibraryWindowController: NSObject, NSWindowDelegate {
  private let model: LibraryModel
  private let bridge = LibraryWindowBridge()
  private let pasteQueue: PasteQueueModel?
  private let onToggleCollectMode: (@MainActor () -> Void)?
  private var window: NSWindow?
  private let pasteCoordinator: PasteCoordinator
  /// The app the Library was summoned from: the only app a paste goes to.
  /// Forgotten when another app activates while the panel stays open.
  private var target: NSRunningApplication?
  private var workspaceObserver: (any NSObjectProtocol)?
  private var resignObserver: (any NSObjectProtocol)?
  /// Last user-chosen panel size so clamping onto a smaller display does not
  /// permanently shrink the panel when returning to a larger monitor.
  private var preferredFrameSize: NSSize?
  private var isRepositioningForScreen = false

  init(
    model: LibraryModel, pasteQueue: PasteQueueModel? = nil,
    pasteCoordinator: PasteCoordinator,
    onToggleCollectMode: (@MainActor () -> Void)? = nil
  ) {
    self.model = model
    self.pasteQueue = pasteQueue
    self.pasteCoordinator = pasteCoordinator
    self.onToggleCollectMode = onToggleCollectMode
    super.init()
    model.setDelivery(self) { [weak self] _ in self?.dismiss() }
    // The panel never makes Copyloom active, so leaving for a third app shows
    // up only as that app activating.
    workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      let pid = app?.processIdentifier
      MainActor.assumeIsolated { self?.appActivated(pid: pid) }
    }
    resignObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.target = nil
        self?.model.appDidResignActive()
      }
    }
  }

  var isVisible: Bool { window?.isVisible ?? false }

  /// Builds the panel and SwiftUI host ahead of the first summon so `⌃⌘V`
  /// doesn't pay cold view-hierarchy creation latency.
  func prewarm() {
    _ = ensureWindow()
  }

  func updatePasteAvailability(canPaste: Bool) {
    let nextPasteTargetName = canPaste ? target?.localizedName : nil
    if model.pasteTargetName != nextPasteTargetName {
      model.pasteTargetName = nextPasteTargetName
    }
  }

  @discardableResult
  func requestPostEventAccess() -> PasteCoordinator.AccessRequestOutcome {
    pasteCoordinator.requestPostEventAccess()
  }

  /// An app other than the target (and not Copyloom) came to the front while
  /// the panel is open or delivering: forget the target (Return copies only)
  /// and refuse a hand-back already under way. Never retargets.
  private func appActivated(pid: pid_t?) {
    guard isVisible || model.isDelivering else { return }
    guard pid != ProcessInfo.processInfo.processIdentifier, pid != target?.processIdentifier
    else { return }
    target = nil
    model.appDidResignActive()
  }

  /// The coordinator's last check before it activates the target and posts
  /// ⌘V. The target must still be frontmost, or Copyloom (a sheet/Settings);
  /// anything else means the user switched apps, so nothing is pasted.
  func mayHandBack() -> Bool {
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    guard
      front == ProcessInfo.processInfo.processIdentifier
        || (front != nil && front == target?.processIdentifier)
    else {
      model.appDidResignActive()
      return false
    }
    return model.beginHandBack()
  }

  #if DEBUG
    /// For `COPYLOOM_PREVIEW=measure` only.
    var measuredWindow: NSWindow? { window }
  #endif

  /// ⌃⌘V, ⌃⌘L and the menu entry when the Library is the clipboard surface.
  func summon(target newTarget: NSRunningApplication?, canPaste: Bool, toggles: Bool = true) {
    let start = CFAbsoluteTimeGetCurrent()
    guard !model.isDelivering else { return }
    let isOwnApp = newTarget?.bundleIdentifier == Bundle.main.bundleIdentifier
    let summonedFromSameApp =
      (target == nil && isOwnApp)
      || (target != nil && newTarget?.processIdentifier == target?.processIdentifier)
    if toggles, isVisible, summonedFromSameApp, window?.isKeyWindow == true {
      dismiss()
      return
    }
    let wasVisible = isVisible
    if !isOwnApp {
      target = newTarget
    } else if !wasVisible {
      target = nil
    }
    let nextPasteTargetName = canPaste ? target?.localizedName : nil
    if model.pasteTargetName != nextPasteTargetName {
      model.pasteTargetName = nextPasteTargetName
    }
    let window = ensureWindow()
    let editor = window.firstResponder as? NSTextView
    let editInProgress =
      isEditing(in: window) && (editor?.string.isEmpty == false || editor?.hasMarkedText() == true)
    guard !wasVisible, window.attachedSheet == nil, !editInProgress else {
      model.clearDeliveryError()
      if window.attachedSheet == nil { positionOnActiveScreen(window) }
      show()
      return
    }
    let load = model.summon()
    let tSummon = CFAbsoluteTimeGetCurrent()
    if let field = searchField(in: window), !field.stringValue.isEmpty {
      field.stringValue = ""
    }
    bridge.acknowledgedSearchClearRevision = model.searchClearRevision
    if !bridge.searchQuery.isEmpty { bridge.searchQuery = "" }
    positionOnActiveScreen(window)
    show()
    let tShow = CFAbsoluteTimeGetCurrent()
    focusSearch(in: window)
    let tFocus = CFAbsoluteTimeGetCurrent()
    Task {
      let tTaskStart = CFAbsoluteTimeGetCurrent()
      await load.value
      let tReady = CFAbsoluteTimeGetCurrent()
      os_log(
        "library summon-ready %.2fms (model=%.2fms show=%.2fms focus=%.2fms mainBlock=%.2fms load=%.2fms) count=%d",
        log: .library, type: .default,
        (tReady - start) * 1_000,
        (tSummon - start) * 1_000,
        (tShow - tSummon) * 1_000,
        (tFocus - tShow) * 1_000,
        (tTaskStart - tFocus) * 1_000,
        (tReady - tTaskStart) * 1_000,
        Int32(model.items.count))
    }
  }

  /// Escape, a finished copy or paste: hide without touching the clipboard.
  /// The non-activating panel never took focus, so dismissal never activates.
  func dismiss() {
    Task { await model.commitPendingDelete() }
    hide()
    target = nil
  }

  func show() {
    let window = ensureWindow()
    window.orderFrontRegardless()
    (window.attachedSheet ?? window).makeKey()
    updateInspectorPresentation()
  }

  func hide() {
    window?.orderOut(nil)
    model.setInspectorPresented(false)
  }

  func shutdown() {
    if let workspaceObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
    }
    workspaceObserver = nil
    if let resignObserver {
      NotificationCenter.default.removeObserver(resignObserver)
    }
    resignObserver = nil
    hide()
  }

  func windowWillClose(_ notification: Notification) {
    model.setInspectorPresented(false)
  }

  func windowDidChangeOcclusionState(_ notification: Notification) {
    updateInspectorPresentation()
  }

  func windowDidResize(_ notification: Notification) {
    guard !isRepositioningForScreen, let size = window?.frame.size else { return }
    preferredFrameSize = size
  }

  private func updateInspectorPresentation() {
    model.setInspectorPresented(
      window?.isVisible == true && window?.occlusionState.contains(.visible) == true)
  }

  /// Moves the panel onto the display under the pointer when its current
  /// position lies on another screen (or an unplugged display), preserving
  /// the user's preferred window size and same-screen position.
  private func positionOnActiveScreen(_ window: NSWindow) {
    let mouse = NSEvent.mouseLocation
    let screen =
      NSScreen.screens.first(where: { $0.frame.contains(mouse) })
      ?? NSScreen.screens.first(where: {
        mouse.x >= $0.frame.minX && mouse.x <= $0.frame.maxX
          && mouse.y >= $0.frame.minY && mouse.y <= $0.frame.maxY
      })
      ?? NSScreen.main ?? NSScreen.screens.first
    guard let screen else { return }
    let visible = screen.visibleFrame
    let frame = window.frame
    let center = CGPoint(x: frame.midX, y: frame.midY)
    guard !visible.contains(center) else { return }
    let preferred = preferredFrameSize ?? frame.size
    let width = max(min(preferred.width, visible.width), window.minSize.width)
    let height = max(min(preferred.height, visible.height), window.minSize.height)
    let origin = CGPoint(
      x: visible.minX + max(0, (visible.width - width) / 2),
      y: visible.minY + max(0, (visible.height - height) / 2)
    )
    isRepositioningForScreen = true
    window.setFrame(
      NSRect(origin: origin, size: NSSize(width: width, height: height)), display: false)
    isRepositioningForScreen = false
  }

  private func ensureWindow() -> NSWindow {
    if let window { return window }
    let panel = LibraryPanel(
      contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    panel.onKeyEvent = { [weak self] event in self?.handleKeyEvent(event) ?? false }
    panel.delegate = self
    panel.title = "Copyloom Library"
    panel.contentView = NSHostingView(
      rootView: LibraryView(
        model: model, bridge: bridge, onToggleCollectMode: onToggleCollectMode
      )
      .environment(pasteQueue))
    panel.minSize = NSSize(width: 880, height: 520)
    panel.center()
    panel.setFrameAutosaveName("CopyloomLibrary")
    preferredFrameSize = panel.frame.size
    panel.isReleasedWhenClosed = false
    self.window = panel
    return panel
  }

  // MARK: - Browsing keys

  /// The toolbar search field's editor, when it has focus.
  private func searchEditor(in window: NSWindow) -> NSTextView? {
    guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
      editor.delegate is NSSearchField
    else {
      return nil
    }
    return editor
  }

  /// Focus in another editable field (a tag, a name, the transform
  /// output): it keeps every key. Selectable preview text doesn't count.
  private func isEditing(in window: NSWindow) -> Bool {
    guard let editor = window.firstResponder as? NSTextView, editor.isEditable else { return false }
    return searchEditor(in: window) == nil
  }

  private func searchField(in window: NSWindow) -> NSSearchField? {
    window.toolbar?.items.lazy.compactMap { ($0 as? NSSearchToolbarItem)?.searchField }.first
  }

  private func focusSearch(in window: NSWindow) {
    if let field = searchField(in: window) { window.makeFirstResponder(field) }
  }

  /// Keyboard shortcuts while browsing the Library panel. Sheets are their own
  /// windows; other editors, and the search field while composing (marked text),
  /// keep every key.
  private func handleKeyEvent(_ event: NSEvent) -> Bool {
    guard let window, window.attachedSheet == nil, !isEditing(in: window) else { return false }
    let search = searchEditor(in: window)
    if search?.hasMarkedText() == true { return false }
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    // The field's own text, not SwiftUI's copy, which can lag fast typing: a
    // delivery then waits for that text's results.
    func syncTypedQuery() {
      if let field = searchField(in: window) { model.updateQuery(field.stringValue) }
    }
    if modifiers == .command, let number = Int(event.charactersIgnoringModifiers ?? ""),
      (1...9).contains(number)
    {
      syncTypedQuery()
      Task { await model.activate(index: number - 1) }
      return true
    }
    let shiftOnly =
      modifiers.contains(.shift) && modifiers.isDisjoint(with: [.command, .option, .control])
    switch Int(event.keyCode) {
    // The list moves its own selection; from the search field, the arrows do.
    case kVK_UpArrow where search != nil:
      model.moveSelection(by: -1)
      return true
    case kVK_DownArrow where search != nil:
      model.moveSelection(by: 1)
      return true
    case kVK_Return where shiftOnly && pasteQueue != nil,
      kVK_ANSI_KeypadEnter where shiftOnly && pasteQueue != nil:
      // Queue from the typed query's results, like Return.
      syncTypedQuery()
      Task { if let id = await model.settledSelectionID() { pasteQueue?.add(id) } }
      return true
    case kVK_Return, kVK_ANSI_KeypadEnter:
      let mode: ClipDeliveryMode =
        modifiers.contains(.command)
        ? .copyOnly : modifiers.contains(.option) ? .plainText : .primary
      syncTypedQuery()
      Task { await model.activateSelected(mode: mode) }
      return true
    case kVK_ANSI_K where modifiers == .command:
      guard !model.isLoading else { return true }
      if let clip = model.selectedClip, !model.transforms(for: clip).isEmpty {
        bridge.requestTransformPalette()
      }
      return true
    case kVK_Tab
    where modifiers.isDisjoint(with: [.command, .option, .control, .shift])
      && search != nil && !model.isShowingSnippets:
      guard let field = searchField(in: window),
        let first = FilterSuggestions.suggestions(for: field.stringValue).first
      else {
        return false
      }
      let completed = FilterSuggestions.applying(first, to: field.stringValue)
      field.stringValue = completed
      search?.setSelectedRange(NSRange(location: completed.utf16.count, length: 0))
      model.updateQuery(completed)
      bridge.searchQuery = completed
      return true
    case kVK_ANSI_F where modifiers == [.command, .shift]:
      guard !model.isLoading else { return true }
      if let id = model.selectedID { Task { await model.toggleFavorite(id: id) } }
      return true
    case kVK_ANSI_F where modifiers == .command:
      focusSearch(in: window)
      return true
    case kVK_ANSI_P where modifiers == .command:
      guard !model.isLoading else { return true }
      if let id = model.selectedID { Task { await model.togglePin(id: id) } }
      return true
    case kVK_Delete
    where (modifiers == .command && (search == nil || search?.string.isEmpty == true))
      || (modifiers == .option && search == nil):
      guard !model.isLoading else { return true }
      if model.isShowingSnippets {
        if model.selectedSnippetID != nil { bridge.requestSnippetDelete() }
      } else if let id = model.selectedID {
        Task { await model.scheduleDelete(id: id) }
      }
      return true
    case kVK_ANSI_Z
    where modifiers == .command
      && model.pendingDelete != nil && (search == nil || search?.string.isEmpty == true):
      model.undoPendingDelete()
      return true
    case kVK_ANSI_LeftBracket where modifiers == .command:
      Task { await model.cycleSection(by: -1) }
      return true
    case kVK_ANSI_RightBracket where modifiers == .command:
      Task { await model.cycleSection(by: 1) }
      return true
    case kVK_Escape:
      // A Return already pressed (waiting on results) finishes and dismisses.
      if model.isDelivering { return true }
      // A search with text clears first, whether search or list has focus.
      if let search, !search.string.isEmpty { return false }
      if let field = searchField(in: window), !field.stringValue.isEmpty {
        field.stringValue = ""
        model.updateQuery("")
        bridge.searchQuery = ""
        return true
      }
      dismiss()
      return true
    default:
      return false
    }
  }
}

extension LibraryWindowController: ClipDelivering {
  /// Prepares the shared coordinator with this summon's target at every
  /// delivery, so a target dropped by an earlier delivery or forgotten after
  /// a focus change is never reused.
  func deliver(_ clip: ClipSummary, mode: ClipDeliveryMode) async throws {
    pasteCoordinator.prepare(targetApplication: target)
    // No target (forgotten, or none at summon): both ↩ and ⌥↩ copy cleanly.
    try await pasteCoordinator.deliver(clip, mode: target == nil ? .copyOnly : mode)
  }
}

/// Non-activating panel hosting the Library clipboard surface.
private final class LibraryPanel: NSPanel {
  var onKeyEvent: ((NSEvent) -> Bool)?

  override var canBecomeKey: Bool { true }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, onKeyEvent?(event) == true { return }
    super.sendEvent(event)
  }
}

extension OSLog {
  fileprivate static let library = OSLog(
    subsystem: Bundle.main.bundleIdentifier ?? "io.github.imrajyavardhan12.copyloom",
    category: "Library")
}
