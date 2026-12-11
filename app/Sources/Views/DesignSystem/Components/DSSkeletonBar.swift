import SwiftUI

public struct DSSkeletonBar: View, Equatable {
    public var width: CGFloat?
    public var height: CGFloat
    public var cornerRadius: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDimmed = false

    public init(width: CGFloat? = nil, height: CGFloat = DS.Space.s4, cornerRadius: CGFloat = DS.Radius.r8) {
        self.width = width
        self.height = height
        self.cornerRadius = cornerRadius
    }

    public static func == (lhs: DSSkeletonBar, rhs: DSSkeletonBar) -> Bool {
        lhs.width == rhs.width && lhs.height == rhs.height && lhs.cornerRadius == rhs.cornerRadius
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(DS.Color.fillHover)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
            .opacity(reduceMotion ? 1.0 : (isDimmed ? 0.55 : 1.0))
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 1.1).repeatForever(autoreverses: true),
                value: isDimmed
            )
            .onAppear { if !reduceMotion { isDimmed = true } }
            .onDisappear { isDimmed = false }
            .accessibilityHidden(true)
    }
}
