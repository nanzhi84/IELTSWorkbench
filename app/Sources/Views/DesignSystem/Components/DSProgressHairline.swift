import SwiftUI

public struct DSProgressHairline: View {
    public var progress: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var indeterminateAtTrailing = false

    public var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width.isFinite ? max(0, proxy.size.width) : 0
            if let progress {
                let fraction = progress.isFinite ? min(max(progress, 0), 1) : 0
                Capsule().fill(DS.Color.accent).frame(width: width * CGFloat(fraction), height: 2)
                    .frame(maxWidth: .infinity, alignment: .leading).opacity(fraction > 0.0001 ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: fraction)
            } else {
                let segWidth = max(24, width * 0.28)
                let travel = max(0, width - segWidth)
                Capsule().fill(DS.Color.accent).frame(width: min(width, segWidth), height: 2)
                    .offset(x: reduceMotion ? travel * 0.5 : (indeterminateAtTrailing ? travel : 0))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onAppear {
                        guard !reduceMotion else { return }
                        indeterminateAtTrailing = false
                        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                            indeterminateAtTrailing = true
                        }
                    }
                    .onDisappear { indeterminateAtTrailing = false }
            }
        }
        .frame(height: 2).allowsHitTesting(false).accessibilityHidden(true)
    }
}
