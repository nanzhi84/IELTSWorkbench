import AppKit
import Foundation
import IELTSData
import SwiftUI

public struct DictionaryLookupRequest: Equatable, Identifiable, Sendable {
    public static let fallbackPoint = CGPoint(x: 180, y: 180)
    public let id: UUID
    public let term: String
    public let point: CGPoint

    public init(id: UUID = UUID(), term: String, point: CGPoint) {
        self.id = id
        self.term = term
        self.point = CGPoint(x: point.x.isFinite ? point.x : Self.fallbackPoint.x, y: point.y.isFinite ? point.y : Self.fallbackPoint.y)
    }

    public init(id: UUID = UUID(), draft: SelectionClipDraft) {
        self.init(id: id, term: draft.selectedText, point: Self.lookupPoint(for: draft))
    }

    public static func lookupPoint(for draft: SelectionClipDraft) -> CGPoint {
        let hasX = draft.anchorX.isFinite && draft.anchorWidth.isFinite && (draft.anchorX > 0.5 || draft.anchorWidth > 0.5)
        let hasY = draft.anchorY.isFinite && draft.anchorHeight.isFinite && (draft.anchorY > 0.5 || draft.anchorHeight > 0.5)
        return CGPoint(
            x: hasX ? CGFloat(draft.anchorX + max(draft.anchorWidth, 16) * 0.5) : fallbackPoint.x,
            y: hasY ? CGFloat(draft.anchorY + max(draft.anchorHeight, 18)) : fallbackPoint.y
        )
    }
}

@MainActor
public final class DictionaryLookupStore: ObservableObject {
    @Published public private(set) var request: DictionaryLookupRequest?
    public init() {}
    public func trigger(term: String, at point: CGPoint) { request = DictionaryLookupRequest(term: term, point: point) }
    public func trigger(draft: SelectionClipDraft) { request = DictionaryLookupRequest(draft: draft) }
    public func clear() { if request != nil { request = nil } }
}

@MainActor
public final class DictionaryLookupHostBox: ObservableObject {
    public let store = DictionaryLookupStore()
    public init() {}
}

public struct ClipHostContainer<Content: View>: View {
    var anchorRef: ReviewOverlayAnchorRef
    var host: SelectionClipHostController
    var databaseManager: DatabaseManager
    var lookupStore: DictionaryLookupStore
    var isSuppressed: Bool = false
    var selectionCoordinator: ReviewTextSelectionCoordinator? = nil
    var clipTargetContext: ReviewClipTargetContext? = nil
    var onLookUp: ((SelectionClipDraft) -> Bool)? = nil
    var onToggleHighlight: ((SelectionClipDraft) -> Void)? = nil
    var onClearSelection: (() -> Void)? = nil
    var onClipSaved: () -> Void = {}
    var onError: ((String) -> Void)? = nil
    var onOptimisticSave: ((String) -> Void)? = nil
    var onSaveRollback: ((String) -> Void)? = nil
    @ViewBuilder var content: () -> Content

    public static func lookupPoint(for draft: SelectionClipDraft) -> CGPoint { DictionaryLookupRequest.lookupPoint(for: draft) }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            content()
            DictionaryLookupStoreAnchorHost(store: lookupStore)
            SelectionClipHostOverlay(
                controller: host, databaseManager: databaseManager, isSuppressed: isSuppressed,
                onLookUp: { draft in
                    if let onLookUp, onLookUp(draft) { return }
                    if let selectionCoordinator,
                       selectionCoordinator.lookUpCurrentSelection(fallbackText: draft.selectedText) { return }
                    lookupStore.trigger(draft: draft)
                },
                onToggleHighlight: onToggleHighlight,
                onClearSelection: {
                    selectionCoordinator?.clearSelection()
                    onClearSelection?()
                },
                onClipSaved: onClipSaved, onError: onError,
                onOptimisticSave: onOptimisticSave, onSaveRollback: onSaveRollback
            )
        }
        .background(
            ReviewOverlayCoordinateAnchor(anchorRef: anchorRef, hoverSink: host, clipTargetContext: clipTargetContext)
                .allowsHitTesting(false)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DictionaryLookupStoreAnchorHost: View {
    @ObservedObject var store: DictionaryLookupStore
    @Environment(\.isIntentRevealActive) private var isSurfaceActive

    var body: some View {
        let active = isSurfaceActive ? store.request : nil
        let point = active?.point ?? DictionaryLookupRequest.fallbackPoint
        DictionaryLookupRequestAnchor(request: active)
            .frame(width: 1, height: 1).offset(x: point.x, y: point.y).allowsHitTesting(false)
            .onChange(of: isSurfaceActive) { _, isActive in
                guard !isActive else { return }
                store.clear()
                LocalDictionaryPopoverPresenter.shared.dismiss()
            }
    }
}

private struct DictionaryLookupRequestAnchor: NSViewRepresentable {
    let request: DictionaryLookupRequest?
    final class Coordinator { var lastHandledId: UUID? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.wantsLayer = false
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let request, request.id != context.coordinator.lastHandledId else { return }
        context.coordinator.lastHandledId = request.id
        let cleaned = request.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        DispatchQueue.main.async { [weak nsView] in
            guard let view = nsView, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
            LocalDictionaryPopoverPresenter.shared.present(term: cleaned, relativeTo: view.bounds, of: view)
        }
    }
}
