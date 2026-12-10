import SwiftUI

public struct DSPageToolbar<L: View, C: View, T: View>: View {
    var progress: Double? = nil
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
            .padding(.horizontal, DS.Space.s6).frame(height: DS.Space.toolbarHeight).frame(maxWidth: .infinity)
            if let progress { DSProgressHairline(progress: progress) }
        }
        .frame(maxWidth: .infinity).background(DS.Color.canvas)
    }
}
