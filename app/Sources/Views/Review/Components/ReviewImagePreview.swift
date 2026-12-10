import AppKit
import SwiftUI

public struct ReviewZoomedImageItem: Identifiable {
    public let id = UUID()
    public let image: NSImage
    public let title: String
}

public struct DSMediaPlaceholder: View {
    public var icon: ReiconName = .image3
    public let message: String
    public var minHeight: CGFloat = 120

    public var body: some View {
        VStack(spacing: DS.Space.s2) {
            Reicon(icon, size: .standard, color: DS.Color.inkSecondary)
            Text(message).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                .multilineTextAlignment(.center).lineLimit(2)
        }
        .padding(DS.Space.s4)
        .frame(maxWidth: .infinity, minHeight: minHeight)
        .background(RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.surface))
        .accessibilityElement(children: .combine).accessibilityLabel(message)
    }
}

public struct ReviewImageSkeletonPlaceholder: View {
    public var height: CGFloat = 200
    public var label = "加载图片"

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.fillHover)
            ProgressView().controlSize(.small)
        }
        .frame(maxWidth: .infinity).frame(height: height).accessibilityLabel(label)
    }
}

public struct ReviewZoomableImageCard: View {
    public let image: NSImage
    public var maxImageHeight: CGFloat = 280
    public var helpText = "放大查看"
    public var accessibilityLabel: String? = nil
    public let onTap: () -> Void

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
        IntentRevealContainer(proximityOutset: 24) { isRevealed in
            ZStack(alignment: .bottomTrailing) {
                Button(action: onTap) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: maxImageHeight, alignment: .center)
                        .padding(DS.Space.s3).background(DS.Color.mediaMat).clipShape(shape).contentShape(shape)
                }
                .buttonStyle(.plain).help(helpText).accessibilityLabel(accessibilityLabel ?? helpText)
                DSIconButton(.maximize4, label: helpText, tooltip: "放大", layout: .fixed, iconSize: .body, action: onTap)
                    .floatingSurface(cornerRadius: DS.Radius.r8).padding(DS.Space.s3).intentReveal(isVisible: isRevealed)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

public struct ReviewImageTile: View {
    public let resolvedPath: String
    public let title: String
    public let maxImageHeight: CGFloat
    public let skeletonHeight: CGFloat
    public let helpText: String
    public let onZoom: (NSImage) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: NSImage?
    @State private var loadedPath: String?
    @State private var didAttemptLoad = false
    private static let tileMaxPx: CGFloat = 1600

    init(
        resolvedPath: String, title: String, maxImageHeight: CGFloat = 320,
        skeletonHeight: CGFloat = 200, helpText: String = "放大题图", onZoom: @escaping (NSImage) -> Void
    ) {
        self.resolvedPath = resolvedPath
        self.title = title
        self.maxImageHeight = maxImageHeight
        self.skeletonHeight = skeletonHeight
        self.helpText = helpText
        self.onZoom = onZoom
        let warm = ReviewLocalImageCache.warmCachedImage(forResolvedPath: resolvedPath, maxPixelDimension: Self.tileMaxPx)
        self._loadedImage = State(initialValue: warm)
        self._loadedPath = State(initialValue: warm != nil ? resolvedPath : nil)
    }

    public var body: some View {
        let renderState = loadedImage != nil ? 2 : (didAttemptLoad ? 1 : 0)
        Group {
            if let image = loadedImage {
                ReviewZoomableImageCard(
                    image: image, maxImageHeight: maxImageHeight, helpText: helpText,
                    accessibilityLabel: title.isEmpty ? helpText : "放大 \(title)", onTap: { onZoom(image) }
                )
            } else if !didAttemptLoad {
                ReviewImageSkeletonPlaceholder(height: skeletonHeight)
            } else {
                DSMediaPlaceholder(message: "题图暂不可用", minHeight: min(skeletonHeight, 120))
            }
        }
        .transition(.opacity)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: renderState)
        .task(id: resolvedPath) {
            let targetPath = resolvedPath
            if loadedPath != targetPath {
                let warm = ReviewLocalImageCache.warmCachedImage(forResolvedPath: targetPath, maxPixelDimension: Self.tileMaxPx)
                loadedImage = warm
                loadedPath = warm != nil ? targetPath : nil
                didAttemptLoad = false
            }
            let fresh = await ReviewLocalImageCache.loadImage(fromResolvedPath: targetPath, maxPixelDimension: Self.tileMaxPx)
            guard !Task.isCancelled, resolvedPath == targetPath else { return }
            didAttemptLoad = true
            loadedImage = fresh
            loadedPath = fresh != nil ? targetPath : nil
        }
    }
}

public struct ReviewImagePreviewSheet: View {
    public let image: NSImage
    public let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var zoomScale: CGFloat = 1.0

    public var body: some View {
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
                    DSIconButton(.searchZoomOut, label: "缩小", tooltip: "缩小", layout: iconSlot, isDisabled: zoomScale <= 0.75) {
                        zoomScale = max(0.75, zoomScale - 0.25)
                    }
                    DSTextButton("\(Int(round(zoomScale * 100)))%", muted: true, tabular: true, slotHeight: DS.Font.lh24, tooltip: "实际大小") {
                        zoomScale = 1.0
                    }
                    DSIconButton(.searchZoomIn, label: "放大", tooltip: "放大", layout: iconSlot, isDisabled: zoomScale >= 2.5) {
                        zoomScale = min(2.5, zoomScale + 0.25)
                    }
                    DSIconButton(.xmark, label: "关闭", tooltip: "关闭", layout: iconSlot) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }

            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: baseW * zoomScale, height: baseH * zoomScale)
                    .padding(DS.Space.s4).background(innerShape.fill(DS.Color.mediaMat)).clipShape(innerShape)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(outerShape.fill(DS.Color.surface)).clipShape(outerShape)
        }
        .padding(DS.Space.s6).frame(minWidth: 720, minHeight: 540).background(DS.Color.canvas)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r24, style: .continuous))
        .presentationCornerRadius(DS.Radius.r24)
    }
}
