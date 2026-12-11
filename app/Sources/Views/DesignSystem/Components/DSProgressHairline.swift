import SwiftUI

public struct DSProgressHairline: View {
    public var progress: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(progress: Double) { self.progress = progress }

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

public struct DSIndeterminateHairline: View {
    public var isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(isActive: Bool) { self.isActive = isActive }

    public var body: some View {
        ZStack {
            if isActive {
                DSIndeterminateHairlineTrack(reduceMotion: reduceMotion)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 2)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct DSIndeterminateHairlineTrack: View {
    let reduceMotion: Bool
    @State private var sweepForward = false

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width.isFinite ? max(0, proxy.size.width) : 0
            if reduceMotion {
                Capsule().fill(DS.Color.accent.opacity(0.45)).frame(width: width, height: 2)
            } else {
                let segmentWidth = max(48, width * 0.28)
                let travel = width + segmentWidth
                Capsule().fill(DS.Color.accent).frame(width: segmentWidth, height: 2)
                    .offset(x: sweepForward ? travel - segmentWidth : -segmentWidth)
                    .animation(.easeInOut(duration: 1.05).repeatForever(autoreverses: false), value: sweepForward)
            }
        }
        .onAppear { if !reduceMotion { sweepForward = true } }
        .onChange(of: reduceMotion) { _, reduced in sweepForward = !reduced }
    }
}
