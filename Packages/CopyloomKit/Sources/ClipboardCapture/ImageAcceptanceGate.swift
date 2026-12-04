import ClipDomain
import Foundation

/// Everything that decides whether image bytes may be stored: the byte
/// ceiling, then the preflight (pixel limit, frames, content) under a timeout.
///
/// Capture and import share this type so an image arriving from an archive
/// faces exactly the checks an image copied from another app does.
public struct ImageAcceptanceGate: Sendable {
  private let preflight: any ImagePrivacyPreflight
  private let maximumBytes: Int
  private let timeoutSeconds: Double

  public init(
    preflight: any ImagePrivacyPreflight, maximumBytes: Int, timeoutSeconds: Double
  ) {
    self.preflight = preflight
    self.maximumBytes = maximumBytes
    self.timeoutSeconds = timeoutSeconds
  }

  public init(preflight: any ImagePrivacyPreflight, configuration: CaptureConfiguration) {
    self.init(
      preflight: preflight, maximumBytes: configuration.maximumImageBytes,
      timeoutSeconds: configuration.imagePreflightTimeoutSeconds)
  }

  public func evaluate(data: Data, uti: String) async -> ImagePreflightVerdict {
    guard data.count <= maximumBytes else { return .skip(.tooLarge) }
    let timeoutNanoseconds = UInt64(max(timeoutSeconds, 0) * 1_000_000_000)
    // The group returns only once the cancelled preflight does; the Vision
    // recognizer cancels its request when its task is cancelled.
    return await withTaskGroup(of: ImagePreflightVerdict.self) { group in
      group.addTask { await preflight.inspect(data: data, uti: uti) }
      group.addTask {
        try? await Task.sleep(nanoseconds: timeoutNanoseconds)
        return .skip(.preflightTimeout)
      }
      let first = await group.next() ?? .skip(.preflightTimeout)
      group.cancelAll()
      return first
    }
  }
}
