import ClipDomain
import Foundation

/// Judgment on one image snapshot.
public enum ImagePreflightVerdict: Equatable, Sendable {
  case allow(width: Int, height: Int, recognizedText: String? = nil)
  case skip(CaptureSkipReason)
}

/// Judges one image before it is stored. An implementation that allows an
/// image owns its pixel limit, checked before decoding; the gate around it
/// owns the byte limit and the timeout.
public protocol ImagePrivacyPreflight: Sendable {
  func inspect(data: Data, uti: String) async -> ImagePreflightVerdict
}

/// Fail-closed placeholder until the Vision implementation lands (slice 3).
/// Every image is refused with a content-free reason, so wiring the capture
/// path early can never silently persist uninspected pixels.
public struct DisabledImagePreflight: ImagePrivacyPreflight, Sendable {
  public init() {}

  public func inspect(data: Data, uti: String) async -> ImagePreflightVerdict {
    .skip(.preflightTimeout)
  }
}
