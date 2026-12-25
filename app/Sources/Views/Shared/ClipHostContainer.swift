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
    var observabilityRecorder: ObservabilityRecorder? = nil
    var isSuppressed = false
    var deleteScope: StudyClipMatchScope = .exactContext
    var isDraftClipped: ((SelectionClipDraft) -> Bool)? = nil
    var selectionCoordinator: ReviewTextSelectionCoordinator? = nil
    var clipTargetContext: ReviewClipTargetContext? = nil
    var onLookUp: ((SelectionClipDraft) -> Bool)? = nil
    var onClearSelection: (() -> Void)? = nil
    var onClipSaved: () -> Void = {}
    var onClipRemoved: () -> Void = {}
    var onError: ((String) -> Void)? = nil
    var onRemoveError: ((String) -> Void)? = nil
    var onOptimisticSave: ((String) -> Void)? = nil
    var onSaveRollback: ((String) -> Void)? = nil
    var onBeginOptimisticSave: ((String) -> SelectionClipOptimisticHooks)? = nil
    var onBeginOptimisticRemove: ((String) -> SelectionClipOptimisticHooks)? = nil
    @ViewBuilder var content: () -> Content

    public var body: some View {
        ZStack(alignment: .topLeading) {
            content()
            DictionaryLookupStoreAnchorHost(store: lookupStore)
            SelectionClipHostOverlay(
                controller: host, databaseManager: databaseManager, observabilityRecorder: observabilityRecorder,
                isSuppressed: isSuppressed, deleteScope: deleteScope, isDraftClipped: isDraftClipped,
                onLookUp: { draft in
                    if let onLookUp, onLookUp(draft) { return }
                    if let selectionCoordinator,
                       selectionCoordinator.lookUpCurrentSelection(fallbackText: draft.selectedText) { return }
                    lookupStore.trigger(draft: draft)
                },
                onClearSelection: {
                    selectionCoordinator?.clearSelection()
                    onClearSelection?()
                },
                onClipSaved: onClipSaved, onClipRemoved: onClipRemoved, onError: onError, onRemoveError: onRemoveError,
                onOptimisticSave: onOptimisticSave, onSaveRollback: onSaveRollback,
                onBeginOptimisticSave: onBeginOptimisticSave, onBeginOptimisticRemove: onBeginOptimisticRemove
            )
        }
        .background {
            ReviewOverlayCoordinateAnchor(anchorRef: anchorRef, hoverSink: host, clipTargetContext: clipTargetContext)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DictionaryLookupStoreAnchorHost: View {
    @ObservedObject var store: DictionaryLookupStore
    @Environment(\.isIntentRevealActive) private var isSurfaceActive

    var body: some View {
        let active = isSurfaceActive ? store.request : nil
        let point = active?.point ?? DictionaryLookupRequest.fallbackPoint
        DictionaryLookupAnchorRepresentable(term: active?.term, token: active?.id, initialToken: nil)
            .frame(width: 1, height: 1).offset(x: point.x, y: point.y).allowsHitTesting(false)
            .onChange(of: isSurfaceActive) { _, isActive in
                guard !isActive else { return }
                store.clear()
                LocalDictionaryPopoverPresenter.shared.dismiss()
            }
    }
}

internal struct DictionaryLookupAnchorRepresentable<Token: Equatable>: NSViewRepresentable {
    let term: String?
    let token: Token
    let initialToken: Token

    final class Coordinator {
        var lastHandledToken: Token
        init(_ initial: Token) { self.lastHandledToken = initial }
    }

    func makeCoordinator() -> Coordinator { Coordinator(initialToken) }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.wantsLayer = false
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard token != context.coordinator.lastHandledToken else { return }
        context.coordinator.lastHandledToken = token
        guard let cleaned = term?.dsNonEmpty else { return }
        DispatchQueue.main.async { [weak nsView] in
            guard let view = nsView, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
            LocalDictionaryPopoverPresenter.shared.present(term: cleaned, relativeTo: view.bounds, of: view)
        }
    }
}
