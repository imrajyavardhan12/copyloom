/// Whether Copyloom may post Command-V, from the two answers macOS gives.
///
/// The switch in System Settings (Privacy & Security → Accessibility; on
/// macOS 27, Device Control and Data Access) grants Accessibility trust, which
/// `AXIsProcessTrustedWithOptions` reads live. `CGPreflightPostEventAccess`
/// (and `IOHIDCheckAccess`) keep the answer the process started with: measured
/// on macOS 27.2 (docs/validation/m2-auto-paste.md); Apple DTS (Developer
/// Forums 720840, 727984) and Chromium describe the same.
public enum AutomaticPasteAccess: Equatable, Sendable {
  case granted
  /// Switched on after this process started; it takes effect when Copyloom
  /// is reopened.
  case grantedSinceLaunch
  case notGranted

  /// - Parameters:
  ///   - trustedNow: Accessibility trust as it is now.
  ///   - grantedAtLaunch: the post-event answer, the one the process started with.
  ///   - trustSeen: whether this process has seen Accessibility trust. Once it
  ///     has, losing it means the switch was turned off. Until then a launch
  ///     grant without trust stands: a system can grant posting on its own,
  ///     and only macOS 27 has been measured.
  public init(trustedNow: Bool, grantedAtLaunch: Bool, trustSeen: Bool) {
    if trustedNow {
      self = grantedAtLaunch ? .granted : .grantedSinceLaunch
    } else {
      self = grantedAtLaunch && !trustSeen ? .granted : .notGranted
    }
  }
}
