import AppKit
import SwiftUI

extension View {
  /// Gives a custom, floating surface Apple's Liquid Glass (`glassEffect`, `regular` variant) on
  /// macOS 26 and later, and a system material on earlier systems.
  ///
  /// Liquid Glass is for the functional layer that floats above content, so this is applied to a
  /// whole panel, never to rows or controls inside it. The system handles Reduce Transparency and
  /// the user's Liquid Glass preference. Hosted CI builds with an SDK that predates
  /// `glassEffect`, so the glass branch compiles only when the compiler knows it.
  func glassSurface(cornerRadius: CGFloat) -> some View {
    modifier(GlassSurface(cornerRadius: cornerRadius))
  }
}

/// Calm, non-activating Liquid Glass pill for headless shortcuts (Paste Next,
/// Queue, Ignore Next Copy, sensitive skip). Carries fixed text and an SF Symbol
/// only—never clip content.
@MainActor
final class ToastHUD {
  private var panel: NSPanel?
  private var dismissTask: Task<Void, Never>?

  func show(_ message: String, symbol: String, duration: Duration = .milliseconds(1_400)) {
    dismissTask?.cancel()
    let panel = ensurePanel()
    let pill = ToastPillView(symbol: symbol, message: message)
    let hosting = NSHostingView(rootView: pill)
    let size = hosting.fittingSize
    panel.setContentSize(size)
    panel.contentView = hosting
    position(panel)
    panel.alphaValue = 1
    panel.orderFrontRegardless()
    NSAccessibility.post(
      element: NSApp as Any,
      notification: .announcementRequested,
      userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue]
    )

    dismissTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: duration)
      guard !Task.isCancelled else { return }
      self?.hide()
    }
  }

  func hide() {
    dismissTask?.cancel()
    dismissTask = nil
    panel?.orderOut(nil)
  }

  private func ensurePanel() -> NSPanel {
    if let panel { return panel }
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 220, height: 36),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.isReleasedWhenClosed = false
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    self.panel = panel
    return panel
  }

  private func position(_ panel: NSPanel) {
    let mouse = NSEvent.mouseLocation
    let screen =
      NSScreen.screens.first { $0.frame.contains(mouse) }
      ?? NSScreen.main
      ?? NSScreen.screens.first
    guard let frame = screen?.visibleFrame else { return }
    panel.setFrameOrigin(
      NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 48))
  }
}

private struct ToastPillView: View {
  let symbol: String
  let message: String

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: symbol)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.secondary)
      Text(message)
        .font(.system(size: 13, weight: .medium))
        .lineLimit(1)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 9)
    .glassSurface(cornerRadius: 18)
  }
}

private struct GlassSurface: ViewModifier {
  let cornerRadius: CGFloat
  @Environment(\.usesGlassSurface) private var usesGlassSurface

  private var shape: RoundedRectangle {
    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
  }

  @ViewBuilder
  func body(content: Content) -> some View {
    if !usesGlassSurface {
      content
    } else {
      #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
          content.glassEffect(.regular, in: shape)
        } else {
          material(content)
        }
      #else
        material(content)
      #endif
    }
  }

  private func material(_ content: Content) -> some View {
    content
      .background(.ultraThickMaterial)
      .clipShape(shape)
      .overlay { shape.strokeBorder(.separator.opacity(0.7), lineWidth: 1) }
  }
}

extension EnvironmentValues {
  /// Off in preview snapshots: an offscreen window has nothing behind it for glass to sample.
  @Entry var usesGlassSurface = true
}
