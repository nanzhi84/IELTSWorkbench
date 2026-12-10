import SwiftUI

public struct DSPageToolbar<L: View, C: View, T: View>: View {
    public enum Progress: Equatable, Sendable { case none, determinate(Double), indeterminate }

    var progress: Progress = .none
    var horizontalInset: CGFloat = DS.Space.s6
    @ViewBuilder var leading: () -> L
    @ViewBuilder var center: () -> C
    @ViewBuilder var trailing: () -> T

    public var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                HStack(alignment: .center, spacing: DS.Space.s4) {
                    leading()
                    Spacer(minLength: DS.Space.s4)
                    trailing()
                }
                center()
            }
            .padding(.horizontal, horizontalInset).frame(height: DS.Space.toolbarHeight).frame(maxWidth: .infinity)

            switch progress {
            case .none: EmptyView()
            case .determinate(let value): DSProgressHairline(progress: value)
            case .indeterminate: DSProgressHairline(progress: nil)
            }
        }
        .frame(maxWidth: .infinity).background(DS.Color.canvas)
    }
}
