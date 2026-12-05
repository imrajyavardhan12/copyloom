import AppKit
import Carbon.HIToolbox
import ClipDomain
import LibraryFeature
import QuickPasteFeature
import SwiftUI
import os

/// AppKit-managed Library window hosting the SwiftUI Library view.
///
/// A SwiftUI `Window` scene paired with `openWindow` was tried first and
/// reverted: the only messengers available to a menu-bar app (menu-view
/// observers) exist solely while the menu is open, so a hotkey fired with
/// the menu closed reached nobody. Owning the window here keeps one
/// always-live path, mirroring `QuickPastePanelController`.
///
/// The window is created on first use, not in `init`. `AppModel` is built
/// inside the App's own state graph, and `setFrameAutosaveName` restores a
/// saved frame that differs from the default, which forces a SwiftUI layout.
/// Doing that mid-`init` is a nested graph update and aborts the process
/// (reproduced whenever the saved size differed from the default).
@MainActor
final class LibraryWindowController: NSObject, NSWindowDelegate {
  private let model: LibraryModel
  private let pasteQueue: PasteQueueModel?
  private var window: NSWindow?
  /// Panel experiment (ADR 0009 trial, Debug only): host the clipboard
  /// surface in a non-activating panel, like Quick Paste, so summoning never
  /// activates Copyloom (AeroSpace switched workspaces to show the activating
  /// window). `false` restores the activating-window trial exactly. Release's
  /// Library (no paste coordinator) is never a panel.
  private static let hostsClipboardSurfaceInPanel = true
  /// Set when the Library is the clipboard surface (ADR 0009 trial, Debug
  /// only): Return pastes back through the same coordinator as Quick Paste.
  private let pasteCoordinator: PasteCoordinator?
  /// The app the Library was summoned from, captured before Copyloom
  /// activated: the only app a paste goes to, and where Escape returns focus.
  /// Forgotten when focus moves to another app while the window stays open.
  private var target: NSRunningApplication?

  init(
    model: LibraryModel, pasteQueue: PasteQueueModel? = nil,
    pasteCoordinator: PasteCoordinator? = nil
  ) {
    self.model = model
    self.pasteQueue = pasteQueue
    self.pasteCoordinator = pasteCoordinator
    super.init()
    guard pasteCoordinator != nil else { return }
    model.setDelivery(self) { [weak self] restoreFocus in self?.dismiss(restoreFocus: restoreFocus)
    }
    // The panel never makes Copyloom active, so leaving for a third app shows
    // up only as that app activating.
    if usesPanel {
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
      ) { [weak self] note in
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        let pid = app?.processIdentifier
        MainActor.assumeIsolated { self?.appActivated(pid: pid) }
      }
    }
    // Another app came to the front while the Library stayed open: its target
    // is stale, so Return copies only until the next summon (T5). A paste or
    // Escape also lands here once the target is active; nothing is lost.
    NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.target = nil
        self?.model.appDidResignActive()
      }
    }
  }

  var isVisible: Bool { window?.isVisible ?? false }
  var isClipboardSurface: Bool { pasteCoordinator != nil }
  private var usesPanel: Bool { isClipboardSurface && Self.hostsClipboardSurfaceInPanel }

  /// Panel only: an app other than the target (and not Copyloom) came to
  /// the front while the Library is open or delivering. The person chose it:
  /// forget the target (Return copies only) and refuse a hand-back already
  /// under way. Never retargets.
  private func appActivated(pid: pid_t?) {
    guard isVisible || model.isDelivering else { return }
    guard pid != ProcessInfo.processInfo.processIdentifier, pid != target?.processIdentifier
    else { return }
    target = nil
    model.appDidResignActive()
  }

  /// The coordinator's last check before it activates the target and posts
  /// ⌘V. With the panel the target is still frontmost, or Copyloom is (a
  /// sheet or Settings took focus); anything else means the person switched
  /// apps and the notification hasn't arrived yet, so nothing is pasted.
  func mayHandBack() -> Bool {
    if usesPanel {
      let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
      guard
        front == ProcessInfo.processInfo.processIdentifier
          || (front != nil && front == target?.processIdentifier)
      else {
        model.appDidResignActive()
        return false
      }
    }
    return model.beginHandBack()
  }

  #if DEBUG
    /// For `COPYLOOM_PREVIEW=measure` only.
    var measuredWindow: NSWindow? { window }
  #endif

  /// ⌃⌘V, ⌃⌘L and the menu entry when the Library is the clipboard surface.
  /// `target` is the app that was frontmost before Copyloom activated.
  /// Frontmost and key: dismiss. Visible behind another app: bring it
  /// forward as it is. Hidden: a fresh summon (History, cleared search,
  /// first result), unless a sheet or an edit is in progress.
  func summon(target newTarget: NSRunningApplication?, canPaste: Bool, toggles: Bool = true) {
    let start = CFAbsoluteTimeGetCurrent()
    // A Return already pressed finishes (and dismisses) first.
    guard !model.isDelivering else { return }
    // The panel is key without Copyloom being active: a second summon from
    // the same app closes it; from another app it takes that app instead.
    let summonedFromSameApp =
      usesPanel ? newTarget?.processIdentifier == target?.processIdentifier : NSApp.isActive
    if toggles, isVisible, summonedFromSameApp, window?.isKeyWindow == true {
      dismiss()
      return
    }
    let wasVisible = isVisible
    // Copyloom itself frontmost (a sheet or Settings key): an open Library
    // keeps the app it was summoned from.
    if newTarget?.bundleIdentifier != Bundle.main.bundleIdentifier {
      target = newTarget
    } else if !wasVisible {
      target = nil
    }
    model.pasteTargetName = canPaste ? target?.localizedName : nil
    let window = ensureWindow()
    let editor = window.firstResponder as? NSTextView
    let editInProgress =
      isEditing(in: window) && (editor?.string.isEmpty == false || editor?.hasMarkedText() == true)
    guard !wasVisible, window.attachedSheet == nil, !editInProgress else {
      show()
      return
    }
    // Reset before the window shows, so it never flashes the last session.
    // The field too: SwiftUI clears it a turn later, and a Return before
    // then would read the old text.
    let load = model.summon()
    searchField(in: window)?.stringValue = ""
    show()
    focusSearch(in: window)
    Task { @MainActor in
      await load.value
      // Numeric-only telemetry: shortcut to a usable, selected result.
      os_log(
        "library summon-ready %.2fms count=%d", log: .library, type: .default,
        (CFAbsoluteTimeGetCurrent() - start) * 1_000, Int32(model.items.count))
    }
  }

  /// Escape, a finished copy or paste: hide without writing anything and
  /// give focus back to the app the Library was summoned from, unless the
  /// person chose another app during the delivery.
  func dismiss(restoreFocus: Bool = true) {
    hide()
    // The panel never took focus, so there is nothing to give back; and
    // activating would switch AeroSpace workspaces.
    if restoreFocus, !usesPanel, let target, !target.isTerminated, !target.isActive {
      target.activate()
    }
    target = nil
  }

  func toggle() {
    isVisible ? hide() : show()
  }

  func show() {
    let window = ensureWindow()
    if usesPanel {
      // Like Quick Paste: key for typing, Copyloom stays inactive.
      window.orderFrontRegardless()
      window.makeKey()
    } else {
      // A library summon is a destination switch, unlike Quick Paste's
      // focus-preserving panel: activation is intended here.
      NSApp.activate()
      window.makeKeyAndOrderFront(nil)
    }
    updateInspectorPresentation()
  }

  func hide() {
    model.setInspectorPresented(false)
    window?.orderOut(nil)
  }

  func windowWillClose(_ notification: Notification) {
    model.setInspectorPresented(false)
  }

  func windowDidChangeOcclusionState(_ notification: Notification) {
    updateInspectorPresentation()
  }

  private func updateInspectorPresentation() {
    model.setInspectorPresented(
      window?.isVisible == true && window?.occlusionState.contains(.visible) == true)
  }

  private func ensureWindow() -> NSWindow {
    if let window { return window }
    let contentRect = NSRect(x: 0, y: 0, width: 1120, height: 720)
    let onKeyEvent: (NSEvent) -> Bool = { [weak self] event in
      self?.handleKeyEvent(event) ?? false
    }
    let window: NSWindow
    if usesPanel {
      let panel = LibraryPanel(
        contentRect: contentRect,
        styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
        backing: .buffered, defer: false)
      // Quick Paste's panel behaviour.
      panel.level = .floating
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
      panel.onKeyEvent = onKeyEvent
      window = panel
    } else {
      let regular = LibraryWindow(
        contentRect: contentRect,
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: false)
      if pasteCoordinator != nil { regular.onKeyEvent = onKeyEvent }
      window = regular
    }
    window.delegate = self
    window.title = "Copyloom Library"
    window.contentView = NSHostingView(
      rootView: LibraryView(model: model).environment(pasteQueue))
    window.minSize = NSSize(width: 880, height: 520)
    window.center()
    window.setFrameAutosaveName("CopyloomLibrary")
    window.isReleasedWhenClosed = false
    self.window = window
    return window
  }

  // MARK: - Browsing keys (ADR 0009 trial)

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

  /// Quick Paste's keys, while browsing only. Sheets are their own windows;
  /// other editors, and the search field while composing (marked text),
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
    if modifiers.contains(.command), let number = Int(event.charactersIgnoringModifiers ?? ""),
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
    case kVK_ANSI_F where modifiers.contains(.command):
      focusSearch(in: window)
      return true
    case kVK_Escape:
      // A Return already pressed (waiting on results) finishes and dismisses.
      if model.isDelivering { return true }
      // A search with text clears first, as the field does natively.
      if let search, !search.string.isEmpty { return false }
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
    guard let pasteCoordinator else { return }
    pasteCoordinator.prepare(targetApplication: target)
    // No target (forgotten, or none at summon): the hint said "Copy".
    do {
      try await pasteCoordinator.deliver(
        clip, mode: target == nil && mode == .primary ? .copyOnly : mode)
    } catch _ where window?.isVisible == false {
      // The coordinator hides the window only after writing the clipboard,
      // so only posting ⌘V failed: the clip was copied, so count the use and
      // finish the dismissal instead of showing an error on a hidden window.
    }
  }
}

private final class LibraryWindow: NSWindow {
  var onKeyEvent: ((NSEvent) -> Bool)?

  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, onKeyEvent?(event) == true { return }
    super.sendEvent(event)
  }
}

/// The panel experiment's host (see `hostsClipboardSurfaceInPanel`).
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
