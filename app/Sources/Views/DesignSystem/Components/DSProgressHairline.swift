import SwiftUI

public struct DSProgressHairline: View {
    public var progress: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width.isFinite ? max(0, proxy.size.width) : 0
            let fraction = progress.isFinite ? min(max(progress, 0), 1) : 0
            Capsule().fill(DS.Color.accent).frame(width: width * CGFloat(fraction), height: 2)
                .frame(maxWidth: .infinity, alignment: .leading).opacity(fraction > 0.0001 ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: fraction)
        }
        .frame(height: 2).allowsHitTesting(false).accessibilityHidden(true)
    }
}
