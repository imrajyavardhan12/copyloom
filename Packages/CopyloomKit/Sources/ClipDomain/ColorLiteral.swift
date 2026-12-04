import Foundation

/// A color written as text: `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, or
/// integer `rgb()/rgba()/hsl()/hsla()`. The one parser behind capture's
/// `.color` kind, the color transforms and the color swatch, so a clip
/// classified as a color can always be shown and converted.
public struct ColorLiteral: Equatable, Sendable {
  public enum Format: Equatable, Sendable { case hex, rgb, hsl }

  public let red: Int
  public let green: Int
  public let blue: Int
  public let alpha: Double
  /// How it was written.
  public let format: Format

  public init?(_ text: String) {
    guard let color = Self.parse(text) else { return nil }
    self = color
  }

  private init(red: Int, green: Int, blue: Int, alpha: Double, format: Format) {
    self.red = red
    self.green = green
    self.blue = blue
    self.alpha = alpha
    self.format = format
  }

  private static func parse(_ input: String) -> ColorLiteral? {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if text.hasPrefix("#") { return parseHex(text.dropFirst()) }
    // The name first: capture runs this on every text clip, and only these
    // four are worth splitting.
    if let open = text.firstIndex(of: "("), text.hasSuffix(")"),
      case let name = String(text[..<open]), ["rgb", "rgba", "hsl", "hsla"].contains(name)
    {
      let parts = text[text.index(after: open)..<text.index(before: text.endIndex)]
        .split(separator: ",", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces) }
      return name.hasPrefix("rgb")
        ? parseRGB(parts, hasAlpha: name == "rgba") : parseHSL(parts, hasAlpha: name == "hsla")
    }
    return nil
  }

  private static func parseHex(_ hex: Substring) -> ColorLiteral? {
    guard [3, 4, 6, 8].contains(hex.count), hex.allSatisfy(\.isHexDigit) else { return nil }
    var digits = Array(hex)
    if digits.count <= 4 { digits = digits.flatMap { [$0, $0] } }
    // isHexDigit also accepts Unicode forms that radix parsing does not.
    // Fail the whole literal instead of substituting zero for bad bytes.
    guard let value = UInt64(String(digits), radix: 16) else { return nil }
    let hasAlpha = digits.count == 8
    let rgb = hasAlpha ? value >> 8 : value
    return ColorLiteral(
      red: Int((rgb >> 16) & 0xFF), green: Int((rgb >> 8) & 0xFF), blue: Int(rgb & 0xFF),
      alpha: hasAlpha ? Double(value & 0xFF) / 255 : 1, format: .hex)
  }

  private static func parseRGB(_ parts: [String], hasAlpha: Bool) -> ColorLiteral? {
    guard parts.count == (hasAlpha ? 4 : 3) else { return nil }
    let channels = parts.prefix(3).compactMap(Int.init)
    guard channels.count == 3, channels.allSatisfy({ (0...255).contains($0) }) else {
      return nil
    }
    guard let alpha = parseAlpha(parts, hasAlpha: hasAlpha) else { return nil }
    return ColorLiteral(
      red: channels[0], green: channels[1], blue: channels[2], alpha: alpha, format: .rgb)
  }

  private static func parseHSL(_ parts: [String], hasAlpha: Bool) -> ColorLiteral? {
    guard parts.count == (hasAlpha ? 4 : 3) else { return nil }
    guard let hue = Int(parts[0]), (0...360).contains(hue),
      parts[1].hasSuffix("%"), parts[2].hasSuffix("%"),
      let saturation = Int(parts[1].dropLast()), (0...100).contains(saturation),
      let lightness = Int(parts[2].dropLast()), (0...100).contains(lightness),
      let alpha = parseAlpha(parts, hasAlpha: hasAlpha)
    else {
      return nil
    }
    let (red, green, blue) = hslToRGB(
      hue: Double(hue), saturation: Double(saturation) / 100, lightness: Double(lightness) / 100)
    return ColorLiteral(red: red, green: green, blue: blue, alpha: alpha, format: .hsl)
  }

  private static func parseAlpha(_ parts: [String], hasAlpha: Bool) -> Double? {
    guard hasAlpha else { return 1 }
    guard let alpha = Double(parts[3]), (0...1).contains(alpha) else { return nil }
    return alpha
  }

  private static func hslToRGB(
    hue: Double, saturation: Double, lightness: Double
  ) -> (Int, Int, Int) {
    let chroma = (1 - abs(2 * lightness - 1)) * saturation
    let sector = hue.truncatingRemainder(dividingBy: 360) / 60
    let secondary = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
    let (r, g, b): (Double, Double, Double)
    switch sector {
    case ..<1: (r, g, b) = (chroma, secondary, 0)
    case ..<2: (r, g, b) = (secondary, chroma, 0)
    case ..<3: (r, g, b) = (0, chroma, secondary)
    case ..<4: (r, g, b) = (0, secondary, chroma)
    case ..<5: (r, g, b) = (secondary, 0, chroma)
    default: (r, g, b) = (chroma, 0, secondary)
    }
    let match = lightness - chroma / 2
    func channel(_ value: Double) -> Int { Int(((value + match) * 255).rounded()) }
    return (channel(r), channel(g), channel(b))
  }
}
