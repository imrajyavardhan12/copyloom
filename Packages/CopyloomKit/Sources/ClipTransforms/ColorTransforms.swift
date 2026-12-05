import ClipDomain
import Foundation

/// Normalized sRGB channels and opacity for a recognized color literal.
/// Presentation shares the one parser; no stored content is changed.
public struct ClipColorComponents: Equatable, Sendable {
  public let red: Double
  public let green: Double
  public let blue: Double
  public let alpha: Double
  public let hex: String
  public let rgb: String
  public let hsl: String

  public init?(text: String) {
    guard let color = ColorLiteral(text) else { return nil }
    red = Double(color.red) / 255
    green = Double(color.green) / 255
    blue = Double(color.blue) / 255
    alpha = color.alpha
    hex = ColorTransforms.render(color, as: .hex)
    rgb = ColorTransforms.render(color, as: .rgb)
    hsl = ColorTransforms.render(color, as: .hsl)
  }

  /// True when white text has stronger contrast over this swatch than black text.
  public var prefersLightForeground: Bool {
    (0.2126 * red + 0.7152 * green + 0.0722 * blue) < 0.5
  }
}

/// HEX / RGB / HSL conversions for clips classified as colors.
///
/// Capture classifies `.color` with the same `ColorLiteral` parser, so every
/// color clip is convertible and nothing else is offered.
enum ColorTransforms {
  static let all: [FunctionTransform] = [
    transform(id: "color.hex", title: "Convert to HEX", target: .hex),
    transform(id: "color.rgb", title: "Convert to RGB", target: .rgb),
    transform(id: "color.hsl", title: "Convert to HSL", target: .hsl),
  ]

  private static func transform(id: String, title: String, target: ColorLiteral.Format)
    -> FunctionTransform
  {
    FunctionTransform(
      id: id, title: title,
      isRelevant: { clip in
        guard clip.kind == .color, let color = ColorLiteral(clip.text) else { return false }
        return color.format != target
      },
      transform: { input in
        guard let color = ColorLiteral(input) else {
          throw TransformError("Not a recognized color")
        }
        return render(color, as: target)
      })
  }

  // MARK: - Rendering

  static func render(_ color: ColorLiteral, as target: ColorLiteral.Format) -> String {
    let opaque = color.alpha >= 1
    switch target {
    case .hex:
      var result = "#" + hexByte(color.red) + hexByte(color.green) + hexByte(color.blue)
      if !opaque { result += hexByte(Int((color.alpha * 255).rounded())) }
      return result
    case .rgb:
      let channels = "\(color.red), \(color.green), \(color.blue)"
      return opaque ? "rgb(\(channels))" : "rgba(\(channels), \(alphaText(color.alpha)))"
    case .hsl:
      let (hue, saturation, lightness) = rgbToHSL(
        red: color.red, green: color.green, blue: color.blue)
      let channels = "\(hue), \(saturation)%, \(lightness)%"
      return opaque ? "hsl(\(channels))" : "hsla(\(channels), \(alphaText(color.alpha)))"
    }
  }

  private static func hexByte(_ value: Int) -> String {
    let text = String(value, radix: 16)
    return text.count == 1 ? "0" + text : text
  }

  /// Two decimals with trailing zeros dropped: 0.5, 0.25, 0.
  private static func alphaText(_ alpha: Double) -> String {
    var text = String(format: "%.2f", alpha)
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text
  }

  // MARK: - Color-space math

  private static func rgbToHSL(red: Int, green: Int, blue: Int) -> (Int, Int, Int) {
    let r = Double(red) / 255
    let g = Double(green) / 255
    let b = Double(blue) / 255
    let high = max(r, g, b)
    let low = min(r, g, b)
    let delta = high - low
    let lightness = (high + low) / 2
    guard delta > 0 else { return (0, 0, Int((lightness * 100).rounded())) }
    let saturation = delta / (1 - abs(2 * lightness - 1))
    var hue: Double
    switch high {
    case r: hue = 60 * (((g - b) / delta).truncatingRemainder(dividingBy: 6))
    case g: hue = 60 * ((b - r) / delta + 2)
    default: hue = 60 * ((r - g) / delta + 4)
    }
    if hue < 0 { hue += 360 }
    let roundedHue = Int(hue.rounded()) % 360
    return (roundedHue, Int((saturation * 100).rounded()), Int((lightness * 100).rounded()))
  }
}
