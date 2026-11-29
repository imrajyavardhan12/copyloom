import Testing

@testable import LoginItemFeature

/// Open at Login, through the model the Settings toggle uses. The login item
/// itself is macOS's (`SMAppService.mainApp`); a fake stands in for it, and
/// the real one is checked by hand (docs/validation/open-at-login.md).
@MainActor
@Suite("Open at Login")
struct OpenAtLoginModelTests {
  @Test("a build that may not open at login shows it unavailable and ignores the switch")
  func unavailableWithoutService() {
    let model = OpenAtLoginModel(service: nil)
    #expect(model.state == .unavailable)

    model.setOpensAtLogin(true)

    #expect(model.state == .unavailable)
    #expect(model.failure == nil)
  }

  @Test(
    "shows the answer macOS gives",
    arguments: [
      (LoginItemStatus.enabled, OpenAtLoginModel.State.on),
      (.requiresApproval, .needsApproval),
      (.notRegistered, .off),
      (.notFound, .off),
    ])
  func reflectsStatus(status: LoginItemStatus, expected: OpenAtLoginModel.State) {
    let model = OpenAtLoginModel(service: FakeLoginItemService(status: status))
    #expect(model.state == expected)
  }

  @Test("turning it on registers the app")
  func turningOnRegisters() {
    let model = OpenAtLoginModel(service: FakeLoginItemService(status: .notRegistered))

    model.setOpensAtLogin(true)

    #expect(model.state == .on)
    #expect(model.failure == nil)
  }

  @Test(
    "waiting for approval shows the switch off: it is how macOS reports a switch-off in Login Items"
  )
  func needsApprovalShowsOff() {
    let model = OpenAtLoginModel(service: FakeLoginItemService(status: .requiresApproval))
    #expect(model.state == .needsApproval)
    #expect(!model.opensAtLogin)
  }

  @Test("turning it on can leave it waiting for approval, which is guidance, not a failure")
  func turningOnMayNeedApproval() {
    let service = FakeLoginItemService(status: .notRegistered)
    service.statusAfterRegister = .requiresApproval
    let model = OpenAtLoginModel(service: service)

    model.setOpensAtLogin(true)

    #expect(model.state == .needsApproval)
    #expect(!model.opensAtLogin)
    #expect(model.failure == nil)
  }

  @Test("turning it off unregisters the app")
  func turningOffUnregisters() {
    let model = OpenAtLoginModel(service: FakeLoginItemService(status: .enabled))

    model.setOpensAtLogin(false)

    #expect(model.state == .off)
  }

  @Test("a refresh that finds nothing changed keeps the warning just shown")
  func refreshWithoutChangeKeepsFailure() {
    let service = FakeLoginItemService(status: .notRegistered)
    service.failsToRegister = true
    let model = OpenAtLoginModel(service: service)
    model.setOpensAtLogin(true)

    model.refresh()

    #expect(model.failure == .couldNotTurnOn)
  }

  @Test("asking for what macOS already reports clears an earlier warning")
  func matchingRequestClearsFailure() {
    let service = FakeLoginItemService(status: .enabled)
    service.failsToUnregister = true
    let model = OpenAtLoginModel(service: service)
    model.setOpensAtLogin(false)
    #expect(model.failure == .couldNotTurnOff)

    model.setOpensAtLogin(true)

    #expect(model.state == .on)
    #expect(model.failure == nil)
  }

  @Test("a failure keeps the answer macOS gives and says so; the next success clears it")
  func failureIsReported() {
    let service = FakeLoginItemService(status: .notRegistered)
    service.failsToRegister = true
    let model = OpenAtLoginModel(service: service)

    model.setOpensAtLogin(true)

    #expect(model.state == .off)
    #expect(model.failure == .couldNotTurnOn)

    service.failsToRegister = false
    model.setOpensAtLogin(true)

    #expect(model.state == .on)
    #expect(model.failure == nil)
  }

  @Test("a change macOS accepts but doesn't make is reported as a failure")
  func ignoredChangeIsReported() {
    let service = FakeLoginItemService(status: .notRegistered)
    service.statusAfterRegister = .notRegistered
    let model = OpenAtLoginModel(service: service)

    model.setOpensAtLogin(true)

    #expect(model.state == .off)
    #expect(model.failure == .couldNotTurnOn)
  }

  @Test("a call that throws but ends where the user asked is not a failure")
  func thrownErrorWithRequestedOutcomeIsNoFailure() {
    let service = FakeLoginItemService(status: .notRegistered)
    service.statusAfterRegister = .requiresApproval
    service.throwsAfterRegistering = true
    let model = OpenAtLoginModel(service: service)

    model.setOpensAtLogin(true)

    #expect(model.state == .needsApproval)
    #expect(model.failure == nil)
  }

  @Test("a warning goes away once macOS's answer changes, such as a fix in System Settings")
  func failureClearsWhenStateChanges() {
    let service = FakeLoginItemService(status: .notRegistered)
    service.failsToRegister = true
    let model = OpenAtLoginModel(service: service)
    model.setOpensAtLogin(true)
    #expect(model.failure == .couldNotTurnOn)

    service.status = .enabled
    model.refresh()

    #expect(model.state == .on)
    #expect(model.failure == nil)
  }

  @Test("a failure to turn it off is reported too")
  func failureToTurnOffIsReported() {
    let service = FakeLoginItemService(status: .enabled)
    service.failsToUnregister = true
    let model = OpenAtLoginModel(service: service)

    model.setOpensAtLogin(false)

    #expect(model.state == .on)
    #expect(model.failure == .couldNotTurnOff)
  }

  @Test("refreshing follows a change made in System Settings")
  func refreshFollowsSystemSettings() {
    let service = FakeLoginItemService(status: .enabled)
    let model = OpenAtLoginModel(service: service)

    service.status = .notRegistered
    model.refresh()

    #expect(model.state == .off)
  }
}

@MainActor
private final class FakeLoginItemService: LoginItemService {
  struct Failure: Error {}

  var status: LoginItemStatus
  var statusAfterRegister = LoginItemStatus.enabled
  var failsToRegister = false
  var throwsAfterRegistering = false
  var failsToUnregister = false

  init(status: LoginItemStatus) {
    self.status = status
  }

  func register() throws {
    if failsToRegister { throw Failure() }
    status = statusAfterRegister
    if throwsAfterRegistering { throw Failure() }
  }

  func unregister() throws {
    if failsToUnregister { throw Failure() }
    status = .notRegistered
  }
}
