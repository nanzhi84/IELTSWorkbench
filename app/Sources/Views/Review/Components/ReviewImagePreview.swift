import AppKit
import IELTSData
import SwiftUI

struct ReviewZoomedImageItem: Identifiable {
    let id = UUID()
    let image: NSImage
    let title: String
}

struct DSMediaPlaceholder: View {
    let message: String
    var onRetry: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DS.Space.s2) {
            Reicon(.image3, size: .standard, color: DS.Color.inkSecondary)
            Text(message).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                .multilineTextAlignment(.center).lineLimit(2)
            if let onRetry {
                DSTextButton("重试", muted: true, tooltip: "重新加载题图", action: onRetry)
                    .obsControlId("review_image_retry")
            }
        }
        .padding(DS.Space.s4)
        .frame(maxWidth: .infinity, minHeight: 120)
        .background { RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.surface) }
        .accessibilityElement(children: .contain).accessibilityLabel(message)
    }
}

struct ReviewImageSkeletonPlaceholder: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.fillHover)
            ProgressView().controlSize(.small)
        }
        .frame(maxWidth: .infinity).frame(height: 200).accessibilityLabel("加载图片")
    }
}

public enum ReviewImageTileLoader {
    public static let tileMaxPx: CGFloat = 1600

    public struct LoadResolution {
        public let image: NSImage?
        public let loadedPath: String?
        public let didAttemptLoad: Bool
        public let wasWarmHit: Bool
        public let didSpawnDetachedLoad: Bool
        public let loadMs: Double
    }

    public static func shouldSkipDetachedLoad(wasWarmHit: Bool, reloadNonce: Int) -> Bool {
        wasWarmHit && reloadNonce == 0
    }

    @MainActor
    public static func resolveImageLoad(
        targetPath: String,
        currentLoadedPath: String?,
        currentLoadedImage: NSImage?,
        reloadNonce: Int,
        didCheckWarmCache: Bool = false,
        onDetachedLoadAttempt: (@Sendable () -> Void)? = nil
    ) async -> LoadResolution {
        let warmImage: NSImage?
        let resolvedLoadedPath: String?
        let wasWarmHit: Bool
        if currentLoadedPath == targetPath {
            warmImage = currentLoadedImage
            resolvedLoadedPath = currentLoadedPath
            wasWarmHit = currentLoadedImage != nil
        } else if didCheckWarmCache {
            warmImage = nil
            resolvedLoadedPath = nil
            wasWarmHit = false
        } else {
            let warm = AttachmentStore.cachedImage(atPath: targetPath, maxPixelSize: Self.tileMaxPx)
            warmImage = warm
            resolvedLoadedPath = warm != nil ? targetPath : nil
            wasWarmHit = warm != nil
        }
        if shouldSkipDetachedLoad(wasWarmHit: wasWarmHit, reloadNonce: reloadNonce) {
            return LoadResolution(
                image: warmImage,
                loadedPath: resolvedLoadedPath,
                didAttemptLoad: true,
                wasWarmHit: true,
                didSpawnDetachedLoad: false,
                loadMs: 0
            )
        }
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let fresh = await Task.detached(priority: .userInitiated) { () -> UncheckedSendableBox<NSImage>? in
            onDetachedLoadAttempt?()
            return AttachmentStore.loadImage(atPath: targetPath, maxPixelSize: Self.tileMaxPx).map(UncheckedSendableBox.init)
        }.value?.value
        let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let loadMs = Double(endNs >= startNs ? (endNs - startNs) : 0) / 1_000_000.0
        return LoadResolution(
            image: fresh,
            loadedPath: fresh != nil ? targetPath : nil,
            didAttemptLoad: true,
            wasWarmHit: wasWarmHit,
            didSpawnDetachedLoad: true,
            loadMs: loadMs
        )
    }
}

struct ReviewImageTile: View {
    let resolvedPath: String
    let title: String
    let maxImageHeight: CGFloat
    let helpText: String
    let onZoom: (NSImage) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.observabilityRecorder) private var observabilityRecorder
    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext
    @State private var loadedImage: NSImage?
    @State private var loadedPath: String?
    @State private var didAttemptLoad = false
    @State private var reloadNonce = 0
    private nonisolated static let tileMaxPx: CGFloat = ReviewImageTileLoader.tileMaxPx

    init(
        resolvedPath: String, title: String, maxImageHeight: CGFloat = 320,
        helpText: String = "放大题图", onZoom: @escaping (NSImage) -> Void
    ) {
        self.resolvedPath = resolvedPath
        self.title = title
        self.maxImageHeight = maxImageHeight
        self.helpText = helpText
        self.onZoom = onZoom
        let warm = AttachmentStore.cachedImage(atPath: resolvedPath, maxPixelSize: Self.tileMaxPx)
        self._loadedImage = State(initialValue: warm)
        self._loadedPath = State(initialValue: warm != nil ? resolvedPath : nil)
    }

    var body: some View {
        let renderState = loadedImage != nil ? 2 : (didAttemptLoad ? 1 : 0)
        let cardShape = RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
        Group {
            if let image = loadedImage {
                IntentRevealContainer(proximityOutset: 24) { isRevealed in
                    ZStack(alignment: .bottomTrailing) {
                        Button(action: {
                            let recorder = observabilityRecorder ?? ObservabilityLifecycleBridge.shared.recorder
                            let fileName = URL(filePath: resolvedPath, directoryHint: .notDirectory).lastPathComponent
                            var meta = obsEntityContext
                            meta["title"] = title
                            meta["file"] = fileName
                            meta["trigger"] = "image_tap"
                            recorder?.recordClick(
                                controlId: "review_image_tile_zoom",
                                surface: obsScreen.isEmpty ? "review.image" : obsScreen,
                                eventType: .uiClick,
                                entityType: "review_image",
                                entityId: fileName,
                                meta: meta
                            )
                            onZoom(image)
                        }) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                                .frame(maxWidth: .infinity, maxHeight: maxImageHeight, alignment: .center)
                                .padding(DS.Space.s3).background(DS.Color.mediaMat).clipShape(cardShape).contentShape(cardShape)
                        }
                        .buttonStyle(.plain).help(helpText).accessibilityLabel(title.isEmpty ? helpText : "放大 \(title)")
                        DSIconButton(.maximize4, label: helpText, tooltip: "放大", layout: .fixed, iconSize: .body) {
                            onZoom(image)
                        }
                        .obsControlId("review_image_tile_maximize")
                        .floatingSurface(cornerRadius: DS.Radius.r8).padding(DS.Space.s3).intentReveal(isVisible: isRevealed)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else if !didAttemptLoad {
                ReviewImageSkeletonPlaceholder()
            } else {
                DSMediaPlaceholder(message: "题图暂不可用") {
                    observabilityRecorder?.recordErrorAndRecovery(
                        category: .media, source: "review_image", code: "image_decode_failed",
                        message: URL(filePath: resolvedPath, directoryHint: .notDirectory).lastPathComponent, recovery: .retry
                    )
                    didAttemptLoad = false
                    reloadNonce &+= 1
                }
            }
        }
        .transition(.opacity)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: renderState)
        .task(id: "\(resolvedPath)#\(reloadNonce)") {
            let targetPath = resolvedPath
            let didPrefetchCache: Bool
            if loadedPath != targetPath {
                let warm = AttachmentStore.cachedImage(atPath: targetPath, maxPixelSize: Self.tileMaxPx)
                loadedImage = warm
                loadedPath = warm != nil ? targetPath : nil
                didAttemptLoad = false
                didPrefetchCache = true
            } else {
                didPrefetchCache = false
            }
            let resolution = await ReviewImageTileLoader.resolveImageLoad(
                targetPath: targetPath,
                currentLoadedPath: loadedPath,
                currentLoadedImage: loadedImage,
                reloadNonce: reloadNonce,
                didCheckWarmCache: didPrefetchCache
            )
            guard !Task.isCancelled, resolvedPath == targetPath else { return }
            if !resolution.didSpawnDetachedLoad {
                didAttemptLoad = true
                return
            }
            let fresh = resolution.image
            let loadMs = resolution.loadMs
            let fileName = URL(filePath: targetPath, directoryHint: .notDirectory).lastPathComponent
            if fresh == nil {
                ObsLog.ui.warning("Review image decode failed (\(fileName, privacy: .public), elapsed=\(String(format: "%.1f", loadMs), privacy: .public)ms)")
                observabilityRecorder?.recordUIEvent(
                    type: .uiError, entityType: "review_image", entityId: "image_decode_failed",
                    durationMs: Int(loadMs.rounded()),
                    meta: [
                        "source_module": "review_image", "source": "review_image",
                        "code": "image_decode_failed", "file": fileName,
                        "message": "Review image decode failed: \(fileName)",
                    ]
                )
                observabilityRecorder?.recordEdgeState(
                    kind: .mediaMissing, screen: "review.image", detail: "image_decode_failed",
                    extra: ["file": fileName]
                )
            }
            if !resolution.wasWarmHit && loadMs > 50.0 {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity, metricName: ObsPerfMetricName.imageLoadMs,
                    value: (loadMs * 1000.0).rounded() / 1000.0, unit: "ms",
                    meta: ["component": "review_image_tile", "loaded": fresh != nil ? "1" : "0", "file": fileName]
                )
            }
            didAttemptLoad = true
            loadedImage = fresh
            loadedPath = fresh != nil ? targetPath : nil
        }
    }
}

struct ReviewImagePreviewSheet: View {
    let image: NSImage
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var zoomScale: CGFloat = 1.0

    var body: some View {
        let iconSlot = DSIconButton.LayoutMode.slot(
            width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh24, hitSize: DS.Space.compactHitSize
        )
        let innerShape = RoundedRectangle(cornerRadius: DS.Radius.concentric(outer: DS.Radius.r16, inset: DS.Space.s4), style: .continuous)
        let outerShape = RoundedRectangle(cornerRadius: DS.Radius.r16, style: .continuous)
        let baseW = min(max(image.size.width.isFinite ? image.size.width : 640, 520), 920)
        let baseH = min(max(image.size.height.isFinite ? image.size.height : 480, 360), 680)

        VStack(alignment: .leading, spacing: DS.Space.s6) {
            HStack(alignment: .center, spacing: DS.Space.s3) {
                Text(title.isEmpty ? "题图预览" : title)
                    .font(DS.Font.title).foregroundStyle(DS.Color.ink).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: DS.Space.s4)
                HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
                    DSIconButton(.searchZoomOut, label: "缩小", tooltip: "缩小 (-)", layout: iconSlot, isDisabled: zoomScale <= 0.75) {
                        zoomScale = max(0.75, zoomScale - 0.25)
                    }
                    .obsControlId("image_preview_zoom_out")
                    .keyboardShortcut("-", modifiers: [])
                    DSTextButton("\(Int(round(zoomScale * 100)))%", muted: true, tabular: true, slotHeight: DS.Font.lh24, tooltip: "实际大小 (0)") {
                        zoomScale = 1.0
                    }
                    .obsControlId("image_preview_zoom_reset")
                    .keyboardShortcut("0", modifiers: [])
                    DSIconButton(.searchZoomIn, label: "放大", tooltip: "放大 (+)", layout: iconSlot, isDisabled: zoomScale >= 2.5) {
                        zoomScale = min(2.5, zoomScale + 0.25)
                    }
                    .obsControlId("image_preview_zoom_in")
                    .keyboardShortcut("=", modifiers: [])
                    DSIconButton(.xmark, label: "关闭", tooltip: "关闭 (Esc)", layout: iconSlot) { dismiss() }
                        .obsControlId("image_preview_close")
                        .keyboardShortcut(.cancelAction)
                }
            }

            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: baseW * zoomScale, height: baseH * zoomScale)
                    .padding(DS.Space.s4).background { innerShape.fill(DS.Color.mediaMat) }.clipShape(innerShape)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { outerShape.fill(DS.Color.surface) }.clipShape(outerShape)
        }
        .padding(DS.Space.s6).frame(minWidth: 720, minHeight: 540).background(DS.Color.canvas)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r24, style: .continuous))
        .presentationCornerRadius(DS.Radius.r24)
        .obsScreen("review.image_preview")
        .obsEntityContext([
            "title": title.isEmpty ? "题图预览" : title,
            "zoom_pct": "\(Int(round(zoomScale * 100)))",
        ])
    }
}
