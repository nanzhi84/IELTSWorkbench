import CoreGraphics
import Foundation
import SwiftUI

public struct Reicon: View, Equatable {
    public enum OpticalSize: Hashable, Sendable {
        case chevron, inline, body, standard

        var metrics: (frame: CGFloat, glyph: CGFloat) {
            switch self {
            case .chevron: (DS.Space.s3, 11.5)
            case .inline: (DS.Space.s4, 14)
            case .body: (DS.Space.iconSlotSize, 15)
            case .standard: (DS.Space.iconFrameSize, 18)
            }
        }
        public var frameSize: CGFloat { metrics.frame }
        public var glyphSize: CGFloat { metrics.glyph }
    }

    public let name: ReiconName
    public let color: Color?
    public let frameSize: CGFloat
    public let glyphSize: CGFloat
    public let strokeWidth: CGFloat

    public init(
        _ name: ReiconName, color: Color? = nil, frameSize: CGFloat = DS.Space.iconFrameSize,
        glyphSize: CGFloat = 18, strokeWidth: CGFloat = 1.5
    ) {
        self.name = name
        self.color = color
        self.frameSize = frameSize
        self.glyphSize = glyphSize
        self.strokeWidth = strokeWidth
    }

    public init(_ name: ReiconName, size: OpticalSize, color: Color? = nil) {
        self.init(name, color: color, frameSize: size.frameSize, glyphSize: size.glyphSize)
    }

    public var body: some View {
        let style = StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
        let shape = ReiconShape(name: name, glyphSize: glyphSize)
        Group {
            if name.isFilled {
                ZStack {
                    if let color {
                        shape.fill(color)
                        shape.stroke(color, style: style)
                    } else {
                        shape.fill()
                        shape.stroke(style: style)
                    }
                }
            } else if let color {
                shape.stroke(color, style: style)
            } else {
                shape.stroke(style: style)
            }
        }
        .frame(width: frameSize, height: frameSize).contentShape(Rectangle()).accessibilityHidden(true)
    }
}

extension ReiconName {
    public var isFilled: Bool { self == .frame5Filled }
}

private struct ReiconShape: Shape, Equatable {
    let name: ReiconName
    let glyphSize: CGFloat
    func path(in rect: CGRect) -> Path {
        ReiconPathCache.shared.scaledPath(for: name, glyphSize: glyphSize, center: CGPoint(x: rect.midX, y: rect.midY))
    }
}

private final class ReiconPathCache: @unchecked Sendable {
    static let shared = ReiconPathCache()

    private struct ScaledPathKey: Hashable {
        let name: ReiconName
        let glyphTenths: Int
        let cxTenths: Int
        let cyTenths: Int
    }

    private let baseCache = BoundedValueCache<ReiconName, CGPath>(countLimit: 64, registerMemoryPurge: false)
    private let scaledCache = BoundedValueCache<ScaledPathKey, Path>(countLimit: 256)

    func scaledPath(for name: ReiconName, glyphSize: CGFloat, center: CGPoint) -> Path {
        let g = glyphSize.isFinite ? glyphSize : 18
        let x = center.x.isFinite ? center.x : 12
        let y = center.y.isFinite ? center.y : 12
        let key = ScaledPathKey(
            name: name, glyphTenths: Int((g * 10).rounded()),
            cxTenths: Int((x * 10).rounded()), cyTenths: Int((y * 10).rounded())
        )
        return scaledCache.getOrInsert(key) {
            let base = baseCache.getOrInsert(name) {
                let m = CGMutablePath()
                SVGPathParser.append(pathData: name.rawValue, to: m)
                return m.copy() ?? m
            }
            let scale = g / 20.0
            var t = CGAffineTransform.identity.translatedBy(x: x, y: y).scaledBy(x: scale, y: scale).translatedBy(x: -12, y: -12)
            return Path(base.copy(using: &t) ?? base)
        }
    }
}

private enum SVGPathParser {
    static func append(pathData: String, to path: CGMutablePath) {
        var copy = pathData
        copy.withUTF8 { bytes in
            var i = 0
            let n = bytes.count
            var cur = CGPoint.zero
            var start = CGPoint.zero
            var lastCubic: CGPoint?
            var activeCmd: UInt8 = 0

            func skip() {
                while i < n, bytes[i] == 32 || bytes[i] == 44 || bytes[i] == 9 || bytes[i] == 10 || bytes[i] == 13 {
                    i += 1
                }
            }

            func num() -> CGFloat? {
                skip()
                guard i < n else { return nil }
                let mark = i
                let neg = bytes[i] == 45
                if neg || bytes[i] == 43 { i += 1 }
                var val = 0.0
                var div = 1.0
                var frac = false
                var digits = false
                while i < n {
                    let b = bytes[i]
                    if b >= 48 && b <= 57 {
                        digits = true
                        val = val * 10 + Double(b - 48)
                        if frac { div *= 10 }
                    } else if b == 46 && !frac {
                        frac = true
                    } else {
                        break
                    }
                    i += 1
                }
                guard digits else {
                    i = mark
                    return nil
                }
                return CGFloat((neg ? -val : val) / div)
            }

            func pt(_ rel: Bool) -> CGPoint? {
                guard let x = num(), let y = num() else { return nil }
                return rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
            }

            while true {
                skip()
                guard i < n else { break }
                let b = bytes[i]
                let cmd: UInt8
                if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) {
                    cmd = b
                    activeCmd = b
                    i += 1
                } else if activeCmd != 0 {
                    cmd = activeCmd == 77 ? 76 : (activeCmd == 109 ? 108 : activeCmd)
                } else {
                    break
                }
                let rel = cmd >= 97
                let upper = cmd & 0xDF
                switch upper {
                case 77:
                    guard let p = pt(rel) else { return }
                    path.move(to: p)
                    cur = p
                    start = p
                    lastCubic = nil
                case 76, 72, 86:
                    let next: CGPoint? = switch upper {
                    case 76: pt(rel)
                    case 72: num().map { CGPoint(x: rel ? cur.x + $0 : $0, y: cur.y) }
                    default: num().map { CGPoint(x: cur.x, y: rel ? cur.y + $0 : $0) }
                    }
                    guard let p = next else { return }
                    path.addLine(to: p)
                    cur = p
                    lastCubic = nil
                case 67, 83:
                    guard let c1 = upper == 67
                        ? pt(rel)
                        : (lastCubic.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur),
                          let c2 = pt(rel), let end = pt(rel) else { return }
                    path.addCurve(to: end, control1: c1, control2: c2)
                    cur = end
                    lastCubic = c2
                case 90:
                    path.closeSubpath()
                    cur = start
                    lastCubic = nil
                    activeCmd = 0
                default: return
                }
            }
        }
    }
}
