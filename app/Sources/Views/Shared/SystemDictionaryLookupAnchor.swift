import SwiftUI

struct SystemDictionaryLookupAnchor: View {
    let term: String
    @Binding var triggerToken: Int

    var body: some View {
        DictionaryLookupAnchorRepresentable(term: term, token: triggerToken, initialToken: 0)
    }
}
