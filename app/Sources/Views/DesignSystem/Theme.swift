import AppKit
import SwiftUI

public enum DS {
    public enum Color {
        private static func srgb(_ r: Int, _ g: Int, _ b: Int, _ a: CGFloat = 1) -> NSColor {
            NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: a)
        }
        private static func adaptive(_ light: NSColor, _ dark: NSColor) -> NSColor {
            NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
        }
        private static func col(_ light: NSColor, _ dark: NSColor) -> SwiftUI.Color {
            SwiftUI.Color(nsColor: adaptive(light, dark))
        }

        public static let nsInk = adaptive(srgb(0x18, 0x18, 0x18), srgb(0xF5, 0xF5, 0xF7))
        public static let nsInkSecondary = adaptive(srgb(0x6A, 0x6A, 0x6A), srgb(0xA1, 0xA1, 0xA6))
        public static let nsCanvas = adaptive(srgb(0xFF, 0xFF, 0xFF), srgb(0x16, 0x16, 0x17))
        public static let nsFillHover = adaptive(srgb(0x18, 0x18, 0x18, 0.04), srgb(0xFF, 0xFF, 0xFF, 0.06))
        public static let nsFillSelected = adaptive(srgb(0x18, 0x18, 0x18, 0.06), srgb(0xFF, 0xFF, 0xFF, 0.10))
        public static let nsHairline = adaptive(srgb(0xE8, 0xE8, 0xED), srgb(0x2C, 0x2C, 0x2E))
        public static let nsAccent = adaptive(srgb(0x00, 0x71, 0xE3), srgb(0x29, 0x97, 0xFF))
        public static let nsAccentTint = adaptive(srgb(0x00, 0x71, 0xE3, 0.08), srgb(0x29, 0x97, 0xFF, 0.16))
        public static let nsAccentHighlight = adaptive(srgb(0x00, 0x71, 0xE3, 0.15), srgb(0x29, 0x97, 0xFF, 0.24))

        public static let ink = SwiftUI.Color(nsColor: nsInk)
        public static let inkSecondary = SwiftUI.Color(nsColor: nsInkSecondary)
        public static let canvas = SwiftUI.Color(nsColor: nsCanvas)
        public static let surface = col(srgb(0xF5, 0xF5, 0xF7), srgb(0x1D, 0x1D, 0x1F))
        public static let fillHover = SwiftUI.Color(nsColor: nsFillHover)
        public static let fillSelected = SwiftUI.Color(nsColor: nsFillSelected)
        public static let fillPressed = col(srgb(0x18, 0x18, 0x18, 0.08), srgb(0xFF, 0xFF, 0xFF, 0.14))
        public static let hairline = SwiftUI.Color(nsColor: nsHairline)
        internal static let floatingHairline = col(srgb(0x18, 0x18, 0x18, 0.08), srgb(0xFF, 0xFF, 0xFF, 0.10))
        internal static let floatingShadow = col(srgb(0x18, 0x18, 0x18, 0.08), srgb(0x00, 0x00, 0x00, 0.32))
        public static let chartMuted = col(srgb(0xD2, 0xD2, 0xD7), srgb(0x48, 0x48, 0x4A))
        public static let accent = SwiftUI.Color(nsColor: nsAccent)
        public static let accentTint = SwiftUI.Color(nsColor: nsAccentTint)
        public static let accentHighlight = SwiftUI.Color(nsColor: nsAccentHighlight)
        public static let accentOnFill = SwiftUI.Color(nsColor: srgb(0xFF, 0xFF, 0xFF))
        public static let accentOverlayHover = SwiftUI.Color(nsColor: srgb(0x00, 0x00, 0x00, 0.08))
        public static let accentOverlayPressed = SwiftUI.Color(nsColor: srgb(0x00, 0x00, 0x00, 0.16))
        public static let mediaMat = SwiftUI.Color(nsColor: srgb(0xFF, 0xFF, 0xFF))
        public static let disabledOpacity: Double = 0.40
    }

    public enum Font {
        private typealias R = GeistFontRegistry
        private static func sf(_ ps: String, _ size: CGFloat, tab: Bool = false) -> SwiftUI.Font {
            R.swiftUIFont(postScriptName: ps, size: size, tabular: tab)
        }
        private static func nf(_ ps: String, _ size: CGFloat, _ w: NSFont.Weight, tab: Bool = false) -> NSFont {
            R.nsFont(postScriptName: ps, size: size, fallbackWeight: w, tabular: tab)
        }

        public static let lh28: CGFloat = 28
        public static let lh24: CGFloat = 24
        public static let lh20: CGFloat = 20
        public static let lineSpacingTitle: CGFloat = 4
        public static let lineSpacingReading: CGFloat = 8
        public static let lineSpacingBodyMultiline: CGFloat = 4

        public static let focal = sf(R.boldPostScriptName, 18)
        public static let focalTabular = sf(R.boldPostScriptName, 18, tab: true)
        public static let title = sf(R.semiBoldPostScriptName, 18)
        public static let titleTabular = sf(R.semiBoldPostScriptName, 18, tab: true)
        public static let reading = sf(R.regularPostScriptName, 16)
        public static let readingStrong = sf(R.mediumPostScriptName, 16)
        public static let body = sf(R.regularPostScriptName, 14)
        public static let bodyTabular = sf(R.regularPostScriptName, 14, tab: true)
        public static let bodyStrong = sf(R.mediumPostScriptName, 14)
        public static let bodyStrongTabular = sf(R.mediumPostScriptName, 14, tab: true)

        public static let nsTitle = nf(R.semiBoldPostScriptName, 18, .semibold)
        public static let nsReading = nf(R.regularPostScriptName, 16, .regular)
        public static let nsReadingStrong = nf(R.mediumPostScriptName, 16, .medium)
        public static let nsBody = nf(R.regularPostScriptName, 14, .regular)
        public static let nsBodyStrong = nf(R.mediumPostScriptName, 14, .medium)

        private static let nsBodyTab = nf(R.regularPostScriptName, 14, .regular, tab: true)
        private static let nsBodyStrongTab = nf(R.mediumPostScriptName, 14, .medium, tab: true)
        public static func nsBody(tabular: Bool = false) -> NSFont { tabular ? nsBodyTab : nsBody }
        public static func nsBodyStrong(tabular: Bool = false) -> NSFont { tabular ? nsBodyStrongTab : nsBodyStrong }
    }

    public enum Space {
        public static let s1: CGFloat = 4
        public static let s2: CGFloat = 8
        public static let s3: CGFloat = 12
        public static let s4: CGFloat = 16
        public static let s6: CGFloat = 24
        public static let s9: CGFloat = 36
        public static let s12: CGFloat = 48
        public static let s16: CGFloat = 64
        public static let toolbarHeight: CGFloat = 56
        public static let sidebarWidth: CGFloat = 200
        public static let sidebarTopInset: CGFloat = 52
        public static let sidebarRowHeight: CGFloat = 40
        public static let listRowMinHeight: CGFloat = 40
        public static let menuRowHeight: CGFloat = 32
        public static let buttonHeight: CGFloat = 32
        public static let primaryButtonHeight: CGFloat = 36
        public static let iconHitSize: CGFloat = 32
        public static let compactHitSize: CGFloat = 28
        public static let iconFrameSize: CGFloat = 24
        public static let iconSlotSize: CGFloat = 20
        public static let iconFlushSlotWidth: CGFloat = 16
        public static let iconSlotClusterSpacing: CGFloat = 12
        public static let splitInset: CGFloat = 36
        public static let pageInset: CGFloat = 48
        public static let qNumColumn: CGFloat = 32
        public static let optionKeyColumn: CGFloat = 32
        public static let hangingGutter: CGFloat = 48
    }

    public enum Radius {
        public static let r8: CGFloat = 8
        public static let r12: CGFloat = 12
        public static let r16: CGFloat = 16
        public static let r24: CGFloat = 24
        public static let r40: CGFloat = 40
        public static func concentric(outer: CGFloat, inset: CGFloat) -> CGFloat { max(r8, outer - inset) }
    }

    public enum Layout {
        public static let proseMaxWidth: CGFloat = 640
        public static let singleColumnMaxWidth: CGFloat = 720
        public static let sprintStageMaxWidth: CGFloat = 560
        public static let reviewSplitRatio: CGFloat = 0.5
    }

    public enum Motion {
        public static let hover: Double = 0.10
        public static let reveal: Double = 0.12
        public static let select: Double = 0.14
        public static func hoverAnimation(reduceMotion: Bool) -> Animation? { reduceMotion ? nil : .easeOut(duration: hover) }
        public static func tabIndicatorAnimation(reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.18)
        }
    }
}

public extension View {
    func floatingSurface(cornerRadius: CGFloat = DS.Radius.r12) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background { shape.fill(DS.Color.canvas).shadow(color: DS.Color.floatingShadow, radius: 12, x: 0, y: 8) }
            .overlay { shape.strokeBorder(DS.Color.floatingHairline, lineWidth: 1) }
    }
}
