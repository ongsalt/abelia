// copied from linebender `color` crate

#if canImport(Glibc)
  import Glibc
#elseif canImport(ucrt)
  import ucrt
#elseif canImport(Darwin)
  import Darwin
#endif

public enum ColorSpaceLayout: Sendable {
  case rectangular
  case hueThird  // (L, C, h) with h in degrees
}

public protocol ColorSpace: Sendable {
  static var layout: ColorSpaceLayout { get }
  static func toLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float>
  static func fromLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float>
}

public enum Srgb: ColorSpace {
  public static let layout = ColorSpaceLayout.rectangular
  public static func toLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float> { c.map(srgbToLinear) }
  public static func fromLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float> { c.map(linearToSrgb) }
}

public enum LinearSrgb: ColorSpace {
  public static let layout = ColorSpaceLayout.rectangular
  public static func toLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float> { c }
  public static func fromLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float> { c }
}

public enum Oklab: ColorSpace {
  public static let layout = ColorSpaceLayout.rectangular

  public static func toLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float> {
    let l = c.x + 0.3963377774 * c.y + 0.2158037573 * c.z
    let m = c.x - 0.1055613458 * c.y - 0.0638541728 * c.z
    let s = c.x - 0.0894841775 * c.y - 1.2914855480 * c.z
    let (l3, m3, s3) = (l * l * l, m * m * m, s * s * s)
    return SIMD3(
      4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3,
      -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3,
      -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3)
  }

  public static func fromLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float> {
    let l = cbrtf(0.4122214708 * c.x + 0.5363325363 * c.y + 0.0514459929 * c.z)
    let m = cbrtf(0.2119034982 * c.x + 0.6806995451 * c.y + 0.1073969566 * c.z)
    let s = cbrtf(0.0883024619 * c.x + 0.2817188376 * c.y + 0.6299787005 * c.z)
    return SIMD3(
      0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
      1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
      0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
  }
}

public enum Oklch: ColorSpace {
  public static let layout = ColorSpaceLayout.hueThird
  public static func toLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float> {
    Oklab.toLinearSrgb(toOklab(c))
  }
  public static func fromLinearSrgb(_ c: SIMD3<Float>) -> SIMD3<Float> {
    fromOklab(Oklab.fromLinearSrgb(c))
  }

  static func toOklab(_ c: SIMD3<Float>) -> SIMD3<Float> {
    let h = c.z * .pi / 180
    return SIMD3(c.x, c.y * cosf(h), c.y * sinf(h))
  }

  static func fromOklab(_ c: SIMD3<Float>) -> SIMD3<Float> {
    let h = atan2f(c.z, c.y) * 180 / .pi
    return SIMD3(c.x, (c.y * c.y + c.z * c.z).squareRoot(), h < 0 ? h + 360 : h)
  }
}

// CSS extends the transfer function to negative values by symmetry
private func srgbToLinear(_ x: Float) -> Float {
  let a = abs(x)
  let y = a <= 0.04045 ? a / 12.92 : powf((a + 0.055) / 1.055, 2.4)
  return x < 0 ? -y : y
}

private func linearToSrgb(_ x: Float) -> Float {
  let a = abs(x)
  let y = a <= 0.0031308 ? a * 12.92 : 1.055 * powf(a, 1 / 2.4) - 0.055
  return x < 0 ? -y : y
}

extension SIMD3 where Scalar == Float {
  fileprivate func map(_ f: (Float) -> Float) -> SIMD3<Float> { SIMD3(f(x), f(y), f(z)) }
}

private func convertComponents<From: ColorSpace, To: ColorSpace>(
  _ c: SIMD3<Float>, _: From.Type, _: To.Type
) -> SIMD3<Float> {
  if From.self == To.self { return c }
  if From.self == Oklab.self && To.self == Oklch.self { return Oklch.fromOklab(c) }
  if From.self == Oklch.self && To.self == Oklab.self { return Oklch.toOklab(c) }
  return To.fromLinearSrgb(From.toLinearSrgb(c))
}

// straight (non-premultiplied) alpha
public struct AlphaColor<CS: ColorSpace>: Hashable, Sendable {
  public var components: SIMD4<Float>

  public init(_ components: SIMD4<Float>) { self.components = components }
  public init(_ c0: Float, _ c1: Float, _ c2: Float, alpha: Float = 1) {
    components = SIMD4(c0, c1, c2, alpha)
  }

  public var alpha: Float { components.w }
  var color: SIMD3<Float> { SIMD3(components.x, components.y, components.z) }

  public func withAlpha(_ a: Float) -> Self {
    var c = self
    c.components.w = a
    return c
  }

  public func convert<To: ColorSpace>(_: To.Type = To.self) -> AlphaColor<To> {
    let c = convertComponents(color, CS.self, To.self)
    return AlphaColor<To>(SIMD4(c, alpha))
  }

  public func premultiplied() -> PremulColor<CS> {
    let a = alpha
    switch CS.layout {
    case .rectangular: return PremulColor(SIMD4(color * a, a))
    case .hueThird: return PremulColor(SIMD4(components.x * a, components.y * a, components.z, a))
    }
  }

  // CSS-style: out-of-gamut values pass through untouched until asked
  public func clampedToGamut() -> Self {
    let srgb = convertComponents(color, CS.self, Srgb.self).clamped(
      lowerBound: .zero, upperBound: .one)
    return AlphaColor(SIMD4(convertComponents(srgb, Srgb.self, CS.self), min(max(alpha, 0), 1)))
  }
}

public struct OpaqueColor<CS: ColorSpace>: Hashable, Sendable {
  public var components: SIMD3<Float>

  public init(_ components: SIMD3<Float>) { self.components = components }

  public func withAlpha(_ a: Float) -> AlphaColor<CS> { AlphaColor(SIMD4(components, a)) }
  public func convert<To: ColorSpace>(_: To.Type = To.self) -> OpaqueColor<To> {
    OpaqueColor<To>(convertComponents(components, CS.self, To.self))
  }
}

// hue isn't premultiplied in polar spaces
public struct PremulColor<CS: ColorSpace>: Hashable, Sendable {
  public var components: SIMD4<Float>

  public init(_ components: SIMD4<Float>) { self.components = components }

  public var alpha: Float { components.w }

  public func unpremultiplied() -> AlphaColor<CS> {
    let a = alpha
    guard a != 0 else { return AlphaColor(SIMD4(components.x, components.y, components.z, 0)) }
    switch CS.layout {
    case .rectangular:
      return AlphaColor(SIMD4(components.x / a, components.y / a, components.z / a, a))
    case .hueThird: return AlphaColor(SIMD4(components.x / a, components.y / a, components.z, a))
    }
  }
}

public typealias Color = AlphaColor<Srgb>

extension AlphaColor where CS == Srgb {
  public init(srgb r: Float, _ g: Float, _ b: Float, alpha: Float = 1) {
    self.init(r, g, b, alpha: alpha)
  }

  // 0xRRGGBB
  public init(hex: UInt32, alpha: Float = 1) {
    self.init(
      Float((hex >> 16) & 0xFF) / 255, Float((hex >> 8) & 0xFF) / 255, Float(hex & 0xFF) / 255,
      alpha: alpha)
  }

  public init(oklch l: Float, _ c: Float, _ h: Float, alpha: Float = 1) {
    self = AlphaColor<Oklch>(l, c, h, alpha: alpha).convert()
  }

  public static let black = Color(0, 0, 0)
  public static let white = Color(1, 1, 1)
  public static let clear = Color(0, 0, 0, alpha: 0)

  public static let red = Color(srgb: 1.0, 0.2196, 0.2353)
  public static let orange = Color(srgb: 1.0, 0.5529, 0.1569)
  public static let yellow = Color(srgb: 1.0, 0.8, 0.0)
  public static let green = Color(srgb: 0.2039, 0.7804, 0.349)
  public static let mint = Color(srgb: 0.0, 0.7843, 0.702)
  public static let teal = Color(srgb: 0.0, 0.7647, 0.8157)
  public static let cyan = Color(srgb: 0.0, 0.7529, 0.9098)
  public static let blue = Color(srgb: 0.0, 0.5333, 1.0)
  public static let indigo = Color(srgb: 0.3804, 0.3333, 0.9608)
  public static let purple = Color(srgb: 0.7961, 0.1882, 0.8784)
  public static let pink = Color(srgb: 1.0, 0.1765, 0.3333)
  public static let brown = Color(srgb: 0.6745, 0.498, 0.3686)

}

public enum HueDirection: Sendable {
  case shorter, longer, increasing, decreasing
}

// premultiplied interpolation in CS, as in CSS Color 4
public struct ColorInterpolator<CS: ColorSpace>: Sendable {
  let start: PremulColor<CS>
  let end: PremulColor<CS>

  public func callAsFunction(_ t: Float) -> AlphaColor<CS> {
    var c = PremulColor<CS>(start.components + (end.components - start.components) * t)
      .unpremultiplied()
    if CS.layout == .hueThird {
      let h = fmodf(c.components.z, 360)
      c.components.z = h < 0 ? h + 360 : h
    }
    return c
  }
}

public func interpolate<CS: ColorSpace, A: ColorSpace, B: ColorSpace>(
  _ a: AlphaColor<A>, _ b: AlphaColor<B>, in _: CS.Type, hue: HueDirection = .shorter
) -> ColorInterpolator<CS> {
  var from = a.convert(CS.self)
  var to = b.convert(CS.self)
  if CS.layout == .hueThird {
    // an achromatic color has no meaningful hue, so it borrows the other's
    if from.components.y < 1e-4 { from.components.z = to.components.z }
    if to.components.y < 1e-4 { to.components.z = from.components.z }
    to.components.z = adjustedHue(from.components.z, to.components.z, hue)
  }
  return ColorInterpolator(start: from.premultiplied(), end: to.premultiplied())
}

private func adjustedHue(_ h1: Float, _ h2: Float, _ direction: HueDirection) -> Float {
  let d = h2 - h1
  switch direction {
  case .shorter: return d > 180 ? h2 - 360 : d < -180 ? h2 + 360 : h2
  case .longer: return (0 < d && d < 180) ? h2 - 360 : (-180 < d && d <= 0) ? h2 + 360 : h2
  case .increasing: return d < 0 ? h2 + 360 : h2
  case .decreasing: return d > 0 ? h2 - 360 : h2
  }
}
