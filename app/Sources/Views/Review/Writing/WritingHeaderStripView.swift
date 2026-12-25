import AppKit
import IELTSData
import SwiftUI

struct WritingPromptPopoverView: View {
    let submission: WritingSubmission
    let clipContext: ClippableTextContext
    let resolvedChartPaths: [String]
    let isResolvingCharts: Bool
    var viewportSize: CGSize?
    let onDismiss: () -> Void
    let onZoomImage: (NSImage, String) -> Void
    let onScrollDismissOverlay: () -> Void

    @StateObject private var scrollFocusCoordinatorBox = UnobservedBox(ScrollReadingFocusCoordinator())
    private static let scrollViewportSpace = "writingPromptScrollViewport"

    private var scrollFocusCoordinator: ScrollReadingFocusCoordinator { scrollFocusCoordinatorBox.value }

    private var hasCharts: Bool { !resolvedChartPaths.isEmpty || isResolvingCharts || !submission.imagePaths.isEmpty }

    private func clampedDim(_ actual: CGFloat?, target: CGFloat, floor: CGFloat, inset: CGFloat) -> CGFloat {
        guard let v = actual, v.isFinite, v > floor else { return target }
        return max(floor, min(target, v - inset))
    }

    var body: some View {
        let headerTitle = ReviewRecordHierarchy.writingDisplayTitle(for: submission)
        let trimmedPrompt = submission.promptText.dsTrimmed
        let width = clampedDim(viewportSize?.width, target: hasCharts ? 560 : 440, floor: 240, inset: 72)
        let maxHeight = clampedDim(viewportSize?.height, target: hasCharts ? 420 : 320, floor: 200, inset: 200)
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            HStack(alignment: .center, spacing: DS.Space.s3) {
                Text("原题").font(DS.Font.title).foregroundStyle(DS.Color.ink)
                Spacer(minLength: DS.Space.s2)
                DSIconButton(
                    .xmark, label: "关闭", tooltip: "关闭 (Esc)",
                    layout: .slot(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh24),
                    iconSize: .body, action: onDismiss
                )
                .keyboardShortcut(.cancelAction)
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ReviewScrollActivitySentinel(
                        coordinateSpaceName: Self.scrollViewportSpace, coordinator: scrollFocusCoordinator,
                        onScrollActivity: onScrollDismissOverlay
                    )
                    VStack(alignment: .leading, spacing: DS.Space.s4) {
                        if !trimmedPrompt.isEmpty { ClippableText(trimmedPrompt, style: .reading, clip: clipContext) }
                        if !resolvedChartPaths.isEmpty {
                            ForEach(Array(resolvedChartPaths.enumerated()), id: \.element) { idx, path in
                                let title = resolvedChartPaths.count > 1 ? "\(headerTitle) \(idx + 1)" : headerTitle
                                ReviewImageTile(resolvedPath: path, title: title) { image in
                                    onDismiss()
                                    onZoomImage(image, title)
                                }
                                .id(path)
                            }
                        } else if isResolvingCharts {
                            ReviewImageSkeletonPlaceholder()
                        } else if !submission.imagePaths.isEmpty {
                            DSMediaPlaceholder(message: "本地图表暂不可用")
                        } else if trimmedPrompt.isEmpty {
                            DSEmptyState("暂无原题内容", layout: .compact)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
            .coordinateSpace(name: Self.scrollViewportSpace)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: maxHeight)
        }
        .padding(DS.Space.s6).frame(width: width)
        .background {
            Color.clear.contentShape(RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous))
                .onTapGesture(perform: clipContext.clearSelectionAndOverlay)
        }
        .floatingSurface(cornerRadius: DS.Radius.r12)
    }
}
