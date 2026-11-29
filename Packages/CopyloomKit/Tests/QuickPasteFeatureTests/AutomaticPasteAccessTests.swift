import Testing

@testable import QuickPasteFeature

/// Whether Copyloom may paste, from the two answers macOS gives: Accessibility
/// trust, which follows the switch live, and the post-event answer, which is
/// the one the process started with (docs/permissions.md).
@Suite("Automatic paste access")
struct AutomaticPasteAccessTests {
  @Test("trusted now and at launch pastes")
  func grantedWhenTrustedAndLaunched() {
    #expect(
      AutomaticPasteAccess(trustedNow: true, grantedAtLaunch: true, trustSeen: true) == .granted)
  }

  @Test("trusted since launch asks for a reopen, since macOS applies it at the next start")
  func reopenWhenTrustedSinceLaunch() {
    #expect(
      AutomaticPasteAccess(trustedNow: true, grantedAtLaunch: false, trustSeen: true)
        == .grantedSinceLaunch)
  }

  @Test("trust lost after it was seen means the switch was turned off, whatever the launch answer")
  func notGrantedWhenTrustIsLost() {
    #expect(
      AutomaticPasteAccess(trustedNow: false, grantedAtLaunch: true, trustSeen: true)
        == .notGranted)
  }

  @Test("posting granted at launch without trust ever seen keeps the launch answer")
  func launchAnswerWhenTrustNeverSeen() {
    // A system can grant posting on its own; without a loss of trust to go
    // by, the launch answer is all there is.
    #expect(
      AutomaticPasteAccess(trustedNow: false, grantedAtLaunch: true, trustSeen: false) == .granted)
  }

  @Test("neither answer grants means no paste")
  func notGrantedWithoutEither() {
    #expect(
      AutomaticPasteAccess(trustedNow: false, grantedAtLaunch: false, trustSeen: false)
        == .notGranted)
    #expect(
      AutomaticPasteAccess(trustedNow: false, grantedAtLaunch: false, trustSeen: true)
        == .notGranted)
  }
}
