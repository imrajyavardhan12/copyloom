import Foundation
import LoginItemFeature
import ServiceManagement
import os

/// The app's own login item, `SMAppService.mainApp`: listed in System
/// Settings → General → Login Items, where the user can also switch it off.
@MainActor
final class SystemLoginItem: LoginItemService {
  private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "io.github.imrajyavardhan12.copyloom",
    category: "login-item")

  /// The login item this build may use: none for a Debug build, which would
  /// start beside the installed copy at login and fight it over the shortcuts.
  static func forThisBuild() -> SystemLoginItem? {
    #if DEBUG
      return nil
    #else
      return SystemLoginItem()
    #endif
  }

  var status: LoginItemStatus {
    switch SMAppService.mainApp.status {
    case .enabled: .enabled
    case .requiresApproval: .requiresApproval
    case .notRegistered: .notRegistered
    case .notFound: .notFound
    @unknown default: .notFound
    }
  }

  func register() throws {
    do {
      try SMAppService.mainApp.register()
    } catch {
      logger.error(
        "Registering the login item failed: \((error as NSError).code, privacy: .public)")
      throw error
    }
  }

  func unregister() throws {
    do {
      try SMAppService.mainApp.unregister()
    } catch {
      logger.error(
        "Unregistering the login item failed: \((error as NSError).code, privacy: .public)")
      throw error
    }
  }

  /// Opens System Settings → General → Login Items.
  static func openLoginItemsSettings() {
    SMAppService.openSystemSettingsLoginItems()
  }
}
