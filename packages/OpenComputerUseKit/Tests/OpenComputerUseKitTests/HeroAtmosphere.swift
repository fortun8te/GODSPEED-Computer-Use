import CoreGraphics
import Foundation

@MainActor
final class HeroAtmosphere {
    private static let width = 960
    private static let height = 540
    private static let bleed = 28
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let nativeBitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
        | CGImageAlphaInfo.premultipliedFirst.rawValue

    private let sky: CGImage
    private let veils: CGImage
    private let printDots: CGImage

    init() {
        sky = Self.makeSky()
        veils = Self.makeVeils()
        printDots = Self.makePrintDots()
    }

    func draw(_ c: CGContext, time: Double) {
        let phase = time.truncatingRemainder(dividingBy: 18) * (2 * Double.pi / 18)
        let horizontalDrift = cos(phase) - 1
        let verticalDrift = sin(phase)

        c.saveGState()
        c.clip(to: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))

        // Keep the 2× grain aligned with the film pixels so it stays sharp in motion.
        c.interpolationQuality = .none
        c.setBlendMode(.copy)
        c.draw(sky, in: Self.layerRect(
            dx: (10 * horizontalDrift).rounded() / 2,
            dy: (12 * verticalDrift).rounded() / 2
        ))

        c.setBlendMode(.normal)
        c.draw(veils, in: Self.layerRect(
            dx: (38 * verticalDrift).rounded() / 2,
            dy: (26 * horizontalDrift).rounded() / 2
        ))
        c.draw(printDots, in: Self.layerRect(
            dx: (-4 * verticalDrift).rounded() / 2,
            dy: (5 * horizontalDrift).rounded() / 2
        ))
        c.restoreGState()
    }

    private static func layerRect(dx: Double = 0, dy: Double = 0) -> CGRect {
        CGRect(
            x: dx - Double(bleed), y: dy - Double(bleed),
            width: Double(width + 2 * bleed), height: Double(height + 2 * bleed)
        )
    }

    private static func makeSky() -> CGImage {
        let flow = NoiseGrid(seed: 3519)
        let mottling = NoiseGrid(seed: 1009)
        var random = Random(seed: 671)

        return raster(scale: 2) { x, y in
            let broadFlow = flow.value(x * 3.8, y * 4.1)
            let smallFlow = flow.value(18 + x * 7.3, 21 + y * 7.7)
            let broadX = x + 0.13 * broadFlow + 0.05 * smallFlow
            let broadY = y + 0.16 * flow.value(36 + x * 4.6, y * 4.8)
                + 0.06 * flow.value(15 + x * 9.1, 21 + y * 7.5)
            let pulp = mottling.value(x * 84, y * 45)
                + 0.56 * mottling.value(15 + x * 171, 71 + y * 98)
            let speck = random.signed() + 0.53 * random.signed()
            let detail = pulp * 0.035 + speck * 0.026

            var color = RGB(248, 250, 245)
            color = color.mixed(
                RGB(183, 238, 251),
                plume(x, y, atX: 0.16, y: 0.84, sx: 0.57, sy: 0.46, slope: -0.22) * 0.95
            )
            color = color.mixed(
                RGB(174, 218, 250),
                plume(broadX, broadY, atX: 0.65, y: 1.09, sx: 0.46, sy: 0.50, slope: -0.18) * 0.62
            )

            // The dark ink crosses the bright field diagonally, with dry, feathered edges.
            let blueBank = plume(broadX, broadY, atX: 0.27, y: 0.26, sx: 0.52, sy: 0.30, slope: 0.71)
            let blueJut = plume(broadX, broadY, atX: 0.40, y: 0.62, sx: 0.14, sy: 0.43, slope: 2.1)
            let farBlue = plume(broadX, broadY, atX: 0.97, y: 0.63, sx: 0.24, sy: 0.50, slope: 1.7)
            let ink = smooth(0.32, 1.15, max(0.92 * blueBank + 0.34 * blueJut, 0.96 * farBlue) + detail * 3.1)
            color = color.mixed(RGB(93, 177, 229), ink * 0.83)
            color = color.mixed(RGB(53, 121, 205), smooth(0.59, 0.98, ink) * 0.76)

            let leftHaze = plume(broadX, broadY, atX: -0.08, y: 0.46, sx: 0.42, sy: 0.24, slope: 0.18)
            let daylight = plume(broadX, broadY, atX: 0.63, y: 0.28, sx: 0.43, sy: 0.40, slope: 0.73)
            color = color.mixed(RGB(242, 252, 253), smooth(0.32, 1, leftHaze + detail) * 0.73)
            color = color.mixed(RGB(253, 253, 248), smooth(0.24, 1, daylight + detail) * 0.97)

            let silk = plume(broadX, broadY, atX: 0.73, y: 0.035, sx: 0.51, sy: 0.14, slope: -0.26)
            color = color.mixed(RGB(255, 246, 228), silk * 0.58)
            let blush = plume(broadX, broadY, atX: 0.16, y: -0.06, sx: 0.40, sy: 0.15, slope: 0.42)
            color = color.mixed(RGB(250, 202, 195), blush * 0.48)
            let lilac = plume(broadX, broadY, atX: 0.96, y: -0.10, sx: 0.66, sy: 0.16, slope: -0.18)
            color = color.mixed(RGB(201, 202, 242), lilac * 0.42)

            // Fine neutral grain is stronger inside the colored ink.
            return color.pixel(grain: (0.50 + 0.50 * ink) * (3.1 * speck + 2.5 * pulp))
        }
    }

    private static func makeVeils() -> CGImage {
        let flow = NoiseGrid(seed: 9307)

        return raster(scale: 2) { x, y in
            let wispX = x + 0.07 * flow.value(x * 5, y * 5)
            let wispY = y + 0.12 * flow.value(20 + x * 6.2, y * 7)
            let shelf = plume(wispX, wispY, atX: 0.42, y: 0.93, sx: 0.36, sy: 0.047, slope: -0.70)
            let groundMist = plume(wispX, wispY, atX: 0.10, y: 0.045, sx: 0.42, sy: 0.072, slope: 0.27)
            let rightFeather = plume(wispX, wispY, atX: 0.88, y: 0.47, sx: 0.24, sy: 0.040, slope: 1.1)
            let veil = shelf * 0.37 + groundMist * 0.24 + rightFeather * 0.22
            let tint = RGB(236, 248, 255).mixed(RGB(255, 247, 239), groundMist)
            return tint.pixel(alpha: veil * 0.91)
        }
    }

    private static func makePrintDots() -> CGImage {
        let width = (Self.width + 2 * bleed) * 2
        let height = (Self.height + 2 * bleed) * 2
        let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: nativeBitmapInfo
        )!
        context.translateBy(x: CGFloat(bleed * 2), y: CGFloat(bleed * 2))
        context.scaleBy(x: 2, y: 2)
        var random = Random(seed: 7231)
        let flow = NoiseGrid(seed: 6119)
        let pitch = 11.6

        for row in -3...49 {
            for column in -3...86 {
                let x = Double(column) * pitch + 3
                let y = Double(row) * pitch + 2
                let u = x / Double(Self.width)
                let v = y / Double(Self.height)
                let leftHalftone = plume(u, v, atX: 0.105, y: 0.885, sx: 0.145, sy: 0.37, slope: -2.3)
                let rightHalftone = plume(u, v, atX: 0.955, y: 0.55, sx: 0.19, sy: 0.62, slope: 1.7)
                let lowerHalftone = plume(u, v, atX: 0.275, y: 0.065, sx: 0.20, sy: 0.12, slope: 0.1)
                let irregularity = 0.11 * flow.value(u * 18, v * 13)
                let coverage = smooth(0.25, 0.91, max(leftHalftone, rightHalftone, lowerHalftone * 0.71) + irregularity)
                if coverage <= 0.004 { continue }

                let pressure = random.signed()
                let radius = 0.46 + 1.57 * pow(coverage, 0.66) + pressure * 0.21
                let opacity = (0.12 + 0.41 * coverage + random.signed() * 0.06) * sqrt(coverage)
                let horizontalJitter = random.signed() * 0.21
                let verticalJitter = random.signed() * 0.21

                context.setFillColor(red: 0.986, green: 0.994, blue: 1, alpha: opacity)
                context.fillEllipse(in: CGRect(
                    x: x + horizontalJitter - radius, y: y + verticalJitter - radius,
                    width: radius * 2, height: radius * 2
                ))
            }
        }
        return context.makeImage()!
    }

    private static func raster(
        scale: Int,
        sample: (Double, Double) -> (UInt8, UInt8, UInt8, UInt8)
    ) -> CGImage {
        let rasterWidth = (width + 2 * bleed) * scale
        let rasterHeight = (height + 2 * bleed) * scale
        let stride = ((rasterWidth * 4 + 63) / 64) * 64
        var data = Data(count: rasterHeight * stride)
        data.withUnsafeMutableBytes { rawBytes in
            let bytes = rawBytes.bindMemory(to: UInt8.self)
            for row in 0..<rasterHeight {
                let y = ((Double(rasterHeight - row) - 0.5) / Double(scale) - Double(bleed)) / Double(height)
                for column in 0..<rasterWidth {
                    let x = ((Double(column) + 0.5) / Double(scale) - Double(bleed)) / Double(width)
                    let (r, g, b, a) = sample(x, y)
                    let index = row * stride + column * 4
                    bytes[index] = b
                    bytes[index + 1] = g
                    bytes[index + 2] = r
                    bytes[index + 3] = a
                }
            }
        }
        return CGImage(
            width: rasterWidth, height: rasterHeight, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: stride, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: nativeBitmapInfo),
            provider: CGDataProvider(data: data as CFData)!, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent
        )!
    }

    private static func plume(
        _ x: Double, _ y: Double, atX centerX: Double, y centerY: Double,
        sx: Double, sy: Double, slope: Double
    ) -> Double {
        let dx = x - centerX
        let dy = y - centerY - slope * dx
        let u = dx / sx
        let v = dy / sy
        return exp(-2 * (u * u + v * v))
    }

    private static func smooth(_ low: Double, _ high: Double, _ value: Double) -> Double {
        let t = min(1, max(0, (value - low) / (high - low)))
        return t * t * (3 - 2 * t)
    }

    private struct RGB {
        let r: Double
        let g: Double
        let b: Double

        init(_ r: Double, _ g: Double, _ b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }

        func mixed(_ other: RGB, _ amount: Double) -> RGB {
            RGB(
                r + (other.r - r) * amount,
                g + (other.g - g) * amount,
                b + (other.b - b) * amount
            )
        }

        func pixel(grain: Double = 0, alpha: Double = 1) -> (UInt8, UInt8, UInt8, UInt8) {
            func channel(_ value: Double) -> UInt8 {
                UInt8((min(255, max(0, value + grain)) * alpha).rounded())
            }
            return (channel(r), channel(g), channel(b), UInt8((255 * alpha).rounded()))
        }
    }

    private struct NoiseGrid {
        private let values: [Double]

        init(seed: UInt64) {
            var random = Random(seed: seed)
            values = (0..<(256 * 256)).map { _ in random.signed() }
        }

        func value(_ x: Double, _ y: Double) -> Double {
            let ix = Int(floor(x))
            let iy = Int(floor(y))
            let fx = x - Double(ix)
            let fy = y - Double(iy)
            let u = fx * fx * (3 - 2 * fx)
            let v = fy * fy * (3 - 2 * fy)
            let top = (iy & 255) * 256
            let bottom = ((iy + 1) & 255) * 256
            let left = ix & 255
            let right = (ix + 1) & 255
            let a = values[top + left] + u * (values[top + right] - values[top + left])
            let b = values[bottom + left] + u * (values[bottom + right] - values[bottom + left])
            return a + v * (b - a)
        }
    }

    private struct Random {
        var seed: UInt64

        mutating func signed() -> Double {
            seed = 2_862_933_555_777_941_757 &* seed &+ 3_037_000_493
            return Double(seed >> 40) / 8_388_608 - 1
        }
    }
}
