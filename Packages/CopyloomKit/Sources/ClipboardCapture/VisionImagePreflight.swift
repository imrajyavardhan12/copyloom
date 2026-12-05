import ClipDomain
import CoreGraphics
import Foundation
import ImageIO
import Vision

/// OCR engine seam. The production implementation calls Vision; tests inject
/// canned strings or failures so no test depends on ML behavior.
public protocol VisionTextRecognizing: Sendable {
  func recognizeText(in image: CGImage) async throws -> [String]
}

/// Thin Vision wrapper. `perform` runs synchronously inside the caller's
/// task, so the service invokes it from a task-group child off the main actor.
/// Cancelling the task cancels the request, which is what lets the gate's
/// timeout return: a task group waits for its cancelled children.
public struct VisionTextRecognizer: VisionTextRecognizing, Sendable {
  public init() {}

  public func recognizeText(in image: CGImage) async throws -> [String] {
    // Not Sendable; `cancel()` is the only call made from another thread.
    nonisolated(unsafe) let request = VNRecognizeTextRequest()
    // Accurate over fast: a missed secret persists pixels, while slowness
    // only costs latency already bounded by the service timeout.
    // Language correction stays off: secrets and code are not prose, and
    // "correcting" random tokens can only hide them from the detector.
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
      try Task.checkCancellation()
    } onCancel: {
      request.cancel()
    }
    // A request that didn't finish has no results: fail closed, not "no text".
    guard let results = request.results else { throw CancellationError() }
    return results.compactMap { $0.topCandidates(1).first?.string }
  }
}

/// Fail-closed Vision privacy gate (ADR-0004 slice 3).
///
/// 1. Header-only pixel limit over every frame; nothing is decoded before it
///    passes.
/// 2. OCR strictly in memory; recognized strings never touch disk.
/// 3. Existing local sensitive-content detector over the OCR text.
///
/// Every failure (undecodable, OCR error, sensitive match) refuses persistence
/// with a content-free reason. OCR text is not stored or indexed here; that
/// stays M3 behind the Vault-aware search design.
public struct VisionImagePreflight: ImagePrivacyPreflight, Sendable {
  private let recognizer: any VisionTextRecognizing
  private let detector: any SensitiveContentDetecting
  private let maximumPixels: Int

  public init(
    recognizer: any VisionTextRecognizing = VisionTextRecognizer(),
    detector: any SensitiveContentDetecting = LocalSensitiveContentDetector(),
    maximumPixels: Int = 40_000_000
  ) {
    self.recognizer = recognizer
    self.detector = detector
    self.maximumPixels = maximumPixels
  }

  public func inspect(data: Data, uti: String) async -> ImagePreflightVerdict {
    guard PasteboardTypeIdentifier.imageTypes.contains(uti.lowercased()) else {
      return .skip(.unsupportedType)
    }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetCount(source) > 0
    else {
      return .skip(.unreadableImage)
    }
    // Every frame is stored and exported, so every frame is screened, and all
    // of them count against one pixel limit read from the headers.
    let frames = 0..<CGImageSourceGetCount(source)
    var pixels = 0
    for index in frames {
      guard
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
          as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
      else {
        return .skip(.unreadableImage)
      }
      let (framePixels, overflow) = width.multipliedReportingOverflow(by: height)
      guard !overflow, framePixels <= maximumPixels - pixels else { return .skip(.tooLarge) }
      pixels += framePixels
    }
    var observations: [String] = []
    var size = (width: 0, height: 0)
    for index in frames {
      guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else {
        return .skip(.unreadableImage)
      }
      if index == 0 { size = (image.width, image.height) }
      do {
        observations += try await recognizer.recognizeText(in: image)
      } catch {
        return .skip(.preflightTimeout)
      }
    }
    let recognizedText = observations.joined(separator: "\n")
    guard detector.inspect(recognizedText) == .safe else {
      return .skip(.sensitiveContent)
    }
    // Refusing header-bearing images is consistent: the text path refuses
    // the same headers. See `OCRPEMHeaderCheck` for why this is separate.
    guard !OCRPEMHeaderCheck.matches(recognizedText) else {
      return .skip(.sensitiveContent)
    }
    return .allow(width: size.width, height: size.height, recognizedText: recognizedText)
  }
}
