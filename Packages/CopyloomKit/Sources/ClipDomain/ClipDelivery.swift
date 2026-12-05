import Foundation

public enum ClipDeliveryMode: Equatable, Sendable {
  case primary
  case copyOnly
  case plainText
}

@MainActor
public protocol ClipDelivering: AnyObject {
  func deliver(_ clip: ClipSummary, mode: ClipDeliveryMode) async throws
}
