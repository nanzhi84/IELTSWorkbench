import AppKit
import SwiftUI

struct SystemDictionaryLookupAnchor: NSViewRepresentable {
    let term: String
    @Binding var triggerToken: Int

    final class Coordinator { var lastHandledToken: Int = 0 }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.wantsLayer = false
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard triggerToken != context.coordinator.lastHandledToken else { return }
        context.coordinator.lastHandledToken = triggerToken
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        DispatchQueue.main.async { [weak nsView] in
            guard let view = nsView, view.window != nil else { return }
            LocalDictionaryPopoverPresenter.shared.present(term: cleaned, relativeTo: view.bounds, of: view)
        }
    }
}
