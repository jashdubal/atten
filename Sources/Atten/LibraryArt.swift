import AttenCore
import SwiftUI

/// A fixed set of grayscale plates. Titles stay native and no book data enters the cache.
enum LibraryPlate: CaseIterable, Sendable {
    case panorama, tide, orbit, fold, loop, daylight

    static func jacket(for key: String) -> Self {
        let index = key.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
        return [Self.tide, .orbit, .fold, .loop][Int(index % 4)]
    }

    var dark: Bool { self != .fold && self != .orbit && self != .daylight }
}

actor LibraryPress {
    static let shared = LibraryPress()
    private var cache: [LibraryPlate: CGImage] = [:]

    func image(for plate: LibraryPlate) -> CGImage? {
        if let image = cache[plate] { return image }
        // Share the panorama's bytes. Invert at decode, including in AppKit snapshots.
        if plate == .daylight {
            guard let night = image(for: .panorama), let data = night.dataProvider else { return nil }
            let day = CGImage(width: night.width, height: night.height, bitsPerComponent: 8, bitsPerPixel: 8,
                              bytesPerRow: night.bytesPerRow, space: CGColorSpaceCreateDeviceGray(),
                              bitmapInfo: night.bitmapInfo, provider: data, decode: [1, 0],
                              shouldInterpolate: true, intent: .defaultIntent)
            cache[plate] = day
            return day
        }
        let wide = plate == .panorama
        let w = wide ? 2200 : 560
        let h = wide ? 810 : 840
        guard let g = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        g.translateBy(x: 0, y: CGFloat(h))
        g.scaleBy(x: 1, y: -1)
        g.setFillColor(gray: plate.dark ? 0.035 : plate == .fold ? 0.72 : 0.91, alpha: 1)
        g.fill(CGRect(x: 0, y: 0, width: w, height: h))
        if !wide {
            g.translateBy(x: 0, y: 104)
            g.scaleBy(x: 560 / 660, y: 560 / 660)
        }
        switch plate {
        case .panorama, .daylight, .tide: contours(g, wide: wide)
        case .orbit: orbit(g)
        case .fold: fold(g)
        case .loop:
            g.translateBy(x: 326, y: 485)
            g.rotate(by: -0.76)
            g.setLineWidth(2.4)
            for j in 0..<128 {
                let x = 285 - Double(j) * 0.93
                let y = 112 - Double(j) * 0.61
                g.setStrokeColor(gray: 0.98, alpha: 0.84 - Double(j) / 185)
                g.strokeEllipse(in: CGRect(x: -x, y: -y, width: x * 2, height: y * 2))
                g.rotate(by: 0.021)
            }
        }
        // Reproducible grain, with a narrow binding at the left edge of jackets.
        if let bytes = g.data?.assumingMemoryBound(to: UInt8.self) {
            var seed: UInt32 = 7140
            for y in 0..<h {
                for x in 0..<w {
                    seed = seed &* 1664525 &+ 1013904223
                    let noise = Int(seed >> (wide ? 29 : 27)) - (wide ? 4 : 16)
                    let spine = wide || x > 32 ? 0 : Int(28 * sin(Double(x) * 0.25))
                    let i = y * w + x
                    bytes[i] = UInt8(clamping: Int(bytes[i]) + noise + spine)
                }
            }
        }
        let image = g.makeImage()
        cache[plate] = image
        return image
    }

    private func contours(_ g: CGContext, wide: Bool) {
        g.saveGState()
        g.translateBy(x: wide ? 470 : -255, y: wide ? 85 : 225)
        g.scaleBy(x: (wide ? 1860 : 1000) / 1800, y: 0.88)
        g.setFillColor(gray: 0.035, alpha: 1)
        g.setLineWidth(1.8)
        // Draw from back to front, masking each contour below the next ridge.
        for row in 0...225 {
            let z = Double(row) / 225
            let line = CGMutablePath()
            for k in 0...600 {
                let u = Double(k) / 600
                let offset = u - 0.69 + 0.37 * z
                let swell = exp(-offset * offset / 0.041)
                var y = 475 + 416 * z - (360 + 120 * z) * swell
                y += 90 * sin(u * 7 + z * 5) - 85 * cos(9 * u - 4 * z) + 29 * sin(u * 16 + 3 * z)
                y += 11 * sin(u * 36 + z * 7) * sin(u * 5 + z * 3) + 3 * cos(u * 81 - z * 11)
                let point = CGPoint(x: Double(k * 3), y: y)
                if k == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            let light = 0.2 + 0.72 * pow(0.5 + 0.5 * cos(z * 11 - 0.28), 2)
            g.setStrokeColor(gray: 1, alpha: light)
            g.addPath(line)
            g.strokePath()
            line.addLine(to: CGPoint(x: 1800, y: 1100))
            line.addLine(to: CGPoint(x: 0, y: 1100))
            g.addPath(line)
            g.fillPath()
        }
        g.restoreGState()
        if wide {
            g.setFillColor(gray: 1, alpha: 0.55)
            for (x, y) in [(1043, 251), (1997, 154), (1795, 664), (1298, 535)] {
                g.fill(CGRect(x: x - 10, y: y, width: 21, height: 1))
                g.fill(CGRect(x: x, y: y - 10, width: 1, height: 21))
            }
        }
    }

    private func orbit(_ g: CGContext) {
        g.translateBy(x: 350, y: 505)
        g.rotate(by: -0.35)
        let disc = CGRect(x: -258, y: -258, width: 516, height: 516)
        g.setFillColor(gray: 0.075, alpha: 1)
        g.fillEllipse(in: disc)
        g.fillEllipse(in: CGRect(x: 257, y: -239, width: 46, height: 46))
        g.saveGState()
        g.addEllipse(in: disc)
        g.clip()
        g.setFillColor(gray: 0.9, alpha: 0.75)
        for j in stride(from: -255.0, through: 255, by: 5) {
            g.fill(CGRect(x: -270, y: j, width: 540, height: 1.2 + 1.16 * sin(j / 88)))
        }
        g.restoreGState()
        for j in 0..<22 {
            let x = 390 + j * 6
            let y = 55 + j * 2
            g.setLineWidth(1.5)
            g.setStrokeColor(gray: 0.06, alpha: 1)
            g.strokeEllipse(in: CGRect(x: -x, y: -y, width: x * 2, height: y * 2))
            g.saveGState()
            g.clip(to: CGRect(x: -x, y: 0, width: x * 2, height: y + 2))
            g.setLineWidth(2)
            g.setStrokeColor(gray: 0.91, alpha: 1)
            g.strokeEllipse(in: CGRect(x: -x, y: -y, width: x * 2, height: y * 2))
            g.restoreGState()
        }
    }

    private func fold(_ g: CGContext) {
        guard let shade = CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(),
                                     colorComponents: [0.97, 1, 0.47, 1, 0.09, 1],
                                     locations: [0, 0.38, 1], count: 3) else { return }
        for j in 0..<10 {
            let x = 400 - j * 55
            let y = 218 + j * 42
            g.setFillColor(gray: 0.08, alpha: 1)
            g.addLines(between: [CGPoint(x: x, y: y), CGPoint(x: x + 550, y: y + 296),
                                 CGPoint(x: x + 550, y: 900), CGPoint(x: x, y: 900)])
            g.saveGState()
            g.clip()
            g.fill(CGRect(x: x, y: y, width: 86, height: 900))
            g.clip(to: CGRect(x: x + 86, y: y, width: 464, height: 900))
            g.drawLinearGradient(shade, start: CGPoint(x: x + 86, y: 0), end: CGPoint(x: x + 465, y: 90),
                                 options: [.drawsAfterEndLocation])
            g.restoreGState()
        }
    }
}

struct LibraryPrint: View {
    let plate: LibraryPlate
    @State private var image: CGImage?

    var body: some View {
        (plate.dark ? AttenColor.printInk : AttenColor.printPaper)
            .overlay {
                if let image { Image(decorative: image, scale: 2).resizable() }
            }
            .task(id: plate) {
                image = nil
                let next = await LibraryPress.shared.image(for: plate)
                if !Task.isCancelled { image = next }
            }
            .accessibilityHidden(true)
    }
}

struct LibraryJacket: View {
    let title: String
    let seed: String
    let source: String
    let isPlaying: Bool

    var body: some View {
        let plate = LibraryPlate.jacket(for: seed)
        GeometryReader { geometry in
            let width = geometry.size.width
            LibraryPrint(plate: plate)
                .overlay(alignment: .topLeading) {
                    if width >= GeneratedCover.minimumTitledWidth {
                        VStack(alignment: .leading, spacing: 5) {
                            // Avoid repeated font fitting when many long titles enter the viewport.
                            let count = title.prefix(17).count
                            let scale = count > 16 ? 0.093 : count > 10 ? 0.12 : 0.17
                            Text(title)
                                .font(.system(size: width * scale, weight: plate == .fold ? .bold : .medium))
                                .tracking(-width * scale * 0.025)
                                .lineLimit(2)
                                .frame(maxHeight: width * 0.29, alignment: .topLeading)
                            Text(source.uppercased())
                                .font(.system(size: max(9, width * 0.04), design: .monospaced))
                                .tracking(0.7)
                                .lineLimit(1)
                        }
                        .padding(width * 0.09)
                        .foregroundStyle(plate.dark ? AttenColor.printPaper : AttenColor.printInk)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if isPlaying { PlayingGlyph().padding(8) }
                }
        }
        .accessibilityHidden(true)
    }
}
