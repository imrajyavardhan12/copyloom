import Observation

/// What macOS says about the app's login item; mirrors `SMAppService.Status`.
public enum LoginItemStatus: Equatable, Sendable {
  case enabled
  /// Registered, but switched off or not yet allowed in System Settings →
  /// General → Login Items.
  case requiresApproval
  case notRegistered
  case notFound
}

/// The app's login item. The app passes `SMAppService.mainApp`.
@MainActor
public protocol LoginItemService: AnyObject {
  var status: LoginItemStatus { get }
  func register() throws
  func unregister() throws
}

/// The Settings switch "Open Copyloom at login". Off until the user turns it
/// on (docs/permissions.md). The state is always macOS's answer, read again on
/// every change and refresh, because the user can also change it in System
/// Settings.
@MainActor
@Observable
public final class OpenAtLoginModel {
  public enum State: Equatable, Sendable {
    case on
    /// Registered, but not allowed in System Settings → General → Login
    /// Items: macOS reports a switch-off there this way, and may on a first
    /// registration. Only the user can allow it, there.
    case needsApproval
    case off
    /// This build may not open at login (a Debug build, which would start
    /// beside the installed copy and fight it over the shortcuts).
    case unavailable
  }

  public enum Failure: Equatable, Sendable {
    case couldNotTurnOn
    case couldNotTurnOff
  }

  public private(set) var state: State
  public private(set) var failure: Failure?

  @ObservationIgnored private let service: (any LoginItemService)?

  /// - Parameter service: the login item, or nil when this build may not
  ///   open at login.
  public init(service: (any LoginItemService)?) {
    self.service = service
    state = Self.state(for: service)
  }

  /// Whether Copyloom will open at login, which is what the switch shows.
  public var opensAtLogin: Bool { state == .on }

  /// Reads macOS's answer again. A change also clears a warning from an
  /// earlier attempt: the user may have fixed it in System Settings.
  public func refresh() {
    let next = Self.state(for: service)
    guard next != state else { return }
    state = next
    failure = nil
  }

  public func setOpensAtLogin(_ on: Bool) {
    refresh()
    guard let service else { return }
    guard on != opensAtLogin else {
      failure = nil  // already as asked: an earlier warning no longer applies
      return
    }
    // Judge by macOS's answer afterwards, not by whether the call threw: a
    // register that returns can leave the app unregistered, and one that
    // throws can still leave it waiting for approval. Waiting for approval
    // isn't a failure to report: the view points to System Settings instead.
    if on { try? service.register() } else { try? service.unregister() }
    refresh()
    let failed = on ? state == .off : state == .on
    failure = failed ? (on ? .couldNotTurnOn : .couldNotTurnOff) : nil
  }

  private static func state(for service: (any LoginItemService)?) -> State {
    guard let service else { return .unavailable }
    switch service.status {
    case .enabled: return .on
    case .requiresApproval: return .needsApproval
    case .notRegistered, .notFound: return .off
    }
  }
}
