import AppKit
import CoreGraphics
import Foundation
import IELTSData
import IELTSViews
import SwiftUI
import XCTest

private struct ProbeItemSpec: Identifiable {
    let id: Int
    let size: CGSize
    let baseline: CGFloat
}

private final class PlacedFrameRecorder {
    var frames: [Int: CGRect] = [:]
}

private struct FixedBaselineProbeLayout: Layout {
    let itemID: Int
    let fixedSize: CGSize
    let baseline: CGFloat
    let recorder: PlacedFrameRecorder

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        fixedSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        recorder.frames[itemID] = bounds
    }

    func explicitAlignment(
        of guide: VerticalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGFloat? {
        guide == .firstTextBaseline ? baseline : nil
    }
}

private struct ProbeChildView: View {
    let spec: ProbeItemSpec
    let recorder: PlacedFrameRecorder

    var body: some View {
        FixedBaselineProbeLayout(
            itemID: spec.id,
            fixedSize: spec.size,
            baseline: spec.baseline,
            recorder: recorder
        ) {
            Color.clear
        }
    }
}

private struct InlineClozeLayoutDriver: Layout {
    let onMeasure: (LayoutSubviews) -> CGSize
    let onPlace: (CGRect, ProposedViewSize, LayoutSubviews) -> Void

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        onMeasure(subviews)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        onPlace(bounds, proposal, subviews)
    }
}

private final class ClozeInputsHolder: ObservableObject {
    @Published var inputs: [Int: String]

    init(_ inputs: [Int: String]) {
        self.inputs = inputs
    }
}

private struct ClozeEditorTestHostView: View {
    let payload: ClozeDrillPayload
    @ObservedObject var holder: ClozeInputsHolder
    @FocusState private var focusedBlank: Int?

    var body: some View {
        InlineClozeEditorView(
            payload: payload,
            inputs: $holder.inputs,
            evaluation: nil,
            focusedBlankIndex: $focusedBlank
        )
        .padding(16)
        .frame(width: 360, alignment: .leading)
    }
}

final class InlineClozeFlowLayoutTests: XCTestCase {
    @MainActor
    private func hostInOffscreenWindow<V: View>(
        _ rootView: V,
        size: CGSize
    ) -> (NSWindow, NSHostingView<V>) {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(
            contentRect: NSRect(x: -2400, y: -2400, width: size.width, height: size.height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        window.layoutIfNeeded()
        return (window, hosting)
    }

    @MainActor
    private func collectTextFields(in view: NSView) -> [NSTextField] {
        var result: [NSTextField] = []
        if let tf = view as? NSTextField {
            result.append(tf)
        }
        for sub in view.subviews {
            result.append(contentsOf: collectTextFields(in: sub))
        }
        return result
    }

    @MainActor
    func testRepeatedSizeThatFitsAndPlaceSubviewsAtSameWidthReuseSingleBuildRowsPass() {
        let layout = InlineClozeFlowLayout(wordSpacing: 6, lineSpacing: 8, minRowAscent: 20, minRowDescent: 8)
        let items: [ProbeItemSpec] = [
            ProbeItemSpec(id: 0, size: CGSize(width: 80, height: 24), baseline: 18),
            ProbeItemSpec(id: 1, size: CGSize(width: 90, height: 32), baseline: 24),
            ProbeItemSpec(id: 2, size: CGSize(width: 110, height: 26), baseline: 19),
            ProbeItemSpec(id: 3, size: CGSize(width: 70, height: 22), baseline: 16),
            ProbeItemSpec(id: 4, size: CGSize(width: 95, height: 30), baseline: 22),
        ]
        let recorder = PlacedFrameRecorder()
        let probeWidth: CGFloat = 220

        var didRunAssertions = false
        var observedCountAfterProbesAndPlace = -1
        var observedCountAfterUnconstrainedProbes = -1
        var observedCountAfterNonPositiveAndInfiniteProbes = -1
        var observedCountAfterCacheHitPlace = -1
        var observedCountAfterWidthMissPlace = -1
        var observedCountAfterUpdateCache = -1
        var sizesEqual = false

        let driver = InlineClozeLayoutDriver(
            onMeasure: { subviews in
                var cache = layout.makeCache(subviews: subviews)
                return layout.sizeThatFits(proposal: ProposedViewSize(width: probeWidth, height: nil), subviews: subviews, cache: &cache)
            },
            onPlace: { bounds, _, subviews in
                guard !didRunAssertions else { return }
                didRunAssertions = true

                var cache = layout.makeCache(subviews: subviews)
                let boundedProposal = ProposedViewSize(width: probeWidth, height: nil)
                let size1 = layout.sizeThatFits(proposal: boundedProposal, subviews: subviews, cache: &cache)
                let size2 = layout.sizeThatFits(proposal: boundedProposal, subviews: subviews, cache: &cache)
                let size3 = layout.sizeThatFits(proposal: boundedProposal, subviews: subviews, cache: &cache)
                sizesEqual = (size1 == size2 && size2 == size3)

                let placeBounds = CGRect(x: bounds.minX, y: bounds.minY, width: probeWidth, height: size1.height)
                layout.placeSubviews(in: placeBounds, proposal: boundedProposal, subviews: subviews, cache: &cache)
                observedCountAfterProbesAndPlace = cache.buildRowsCount

                // Repeated nil-width proposals must reuse unconstrainedResult (only +1 buildRows).
                let unconstrained1 = layout.sizeThatFits(proposal: .unspecified, subviews: subviews, cache: &cache)
                let unconstrained2 = layout.sizeThatFits(proposal: .unspecified, subviews: subviews, cache: &cache)
                XCTAssertEqual(unconstrained1, unconstrained2)
                observedCountAfterUnconstrainedProbes = cache.buildRowsCount

                // Zero, negative, and infinite proposals must not pollute boundedWidth / boundedRows.
                let zeroSize = layout.sizeThatFits(proposal: ProposedViewSize(width: 0, height: nil), subviews: subviews, cache: &cache)
                let negSize = layout.sizeThatFits(proposal: ProposedViewSize(width: -12, height: nil), subviews: subviews, cache: &cache)
                let infSize = layout.sizeThatFits(proposal: ProposedViewSize(width: .infinity, height: nil), subviews: subviews, cache: &cache)
                XCTAssertEqual(zeroSize.width, 0, accuracy: 0.001)
                XCTAssertEqual(negSize.width, -12, accuracy: 0.001)
                XCTAssertEqual(infSize.width, unconstrained1.width, accuracy: 0.001)
                XCTAssertEqual(zeroSize.height, unconstrained1.height, accuracy: 0.001)
                XCTAssertEqual(negSize.height, unconstrained1.height, accuracy: 0.001)
                XCTAssertEqual(infSize.height, unconstrained1.height, accuracy: 0.001)
                observedCountAfterNonPositiveAndInfiniteProbes = cache.buildRowsCount

                // Bounded cache for probeWidth must still be intact after unconstrained/edge probes.
                layout.placeSubviews(in: placeBounds, proposal: boundedProposal, subviews: subviews, cache: &cache)
                observedCountAfterCacheHitPlace = cache.buildRowsCount

                // A different width in placeSubviews must miss the cache and recompute.
                let narrowerBounds = CGRect(x: bounds.minX, y: bounds.minY, width: 150, height: size1.height)
                layout.placeSubviews(in: narrowerBounds, proposal: ProposedViewSize(width: 150, height: nil), subviews: subviews, cache: &cache)
                observedCountAfterWidthMissPlace = cache.buildRowsCount

                // updateCache must reset the cache so the next layout pass rebuilds once.
                layout.updateCache(&cache, subviews: subviews)
                XCTAssertEqual(cache.buildRowsCount, 0)
                let rebuiltSize = layout.sizeThatFits(proposal: boundedProposal, subviews: subviews, cache: &cache)
                XCTAssertEqual(rebuiltSize, size1)
                layout.placeSubviews(in: placeBounds, proposal: boundedProposal, subviews: subviews, cache: &cache)
                observedCountAfterUpdateCache = cache.buildRowsCount
            }
        ) {
            ForEach(items) { spec in
                ProbeChildView(spec: spec, recorder: recorder)
            }
        }

        let (window, _) = hostInOffscreenWindow(driver, size: CGSize(width: 320, height: 300))
        withExtendedLifetime(window) {
            XCTAssertTrue(didRunAssertions, "Expected layout driver to execute during hosting")
            XCTAssertTrue(sizesEqual)
            // 3 sizeThatFits probes + 1 placeSubviews at the same width => 1 buildRows call (down from 4).
            XCTAssertEqual(observedCountAfterProbesAndPlace, 1)
            // +1 for the first nil-width probe; second nil-width probe hits unconstrainedResult.
            XCTAssertEqual(observedCountAfterUnconstrainedProbes, 2)
            // +3 for zero, negative, and infinite width probes (uncached edge cases).
            XCTAssertEqual(observedCountAfterNonPositiveAndInfiniteProbes, 5)
            // Bounded cache for probeWidth was not polluted, so placeSubviews still hits cache (+0).
            XCTAssertEqual(observedCountAfterCacheHitPlace, 5)
            // Mismatched width in placeSubviews falls back to buildRows (+1).
            XCTAssertEqual(observedCountAfterWidthMissPlace, 6)
            // After updateCache, sizeThatFits + placeSubviews runs buildRows exactly once.
            XCTAssertEqual(observedCountAfterUpdateCache, 1)
        }
    }

    @MainActor
    func testCachedPlacementMatchesUncachedFramesAndBaselineAlignmentExactly() {
        let layout = InlineClozeFlowLayout(wordSpacing: 6, lineSpacing: 10, minRowAscent: 20, minRowDescent: 8)
        let items: [ProbeItemSpec] = [
            ProbeItemSpec(id: 0, size: CGSize(width: 75, height: 22), baseline: 16),
            ProbeItemSpec(id: 1, size: CGSize(width: 110, height: 36), baseline: 26),
            ProbeItemSpec(id: 2, size: CGSize(width: 85, height: 24), baseline: 18),
            ProbeItemSpec(id: 3, size: CGSize(width: 120, height: 28), baseline: 21),
            ProbeItemSpec(id: 4, size: CGSize(width: 65, height: 34), baseline: 25),
        ]
        let probeWidth: CGFloat = 210

        let cachedRecorder = PlacedFrameRecorder()
        let uncachedRecorder = PlacedFrameRecorder()
        var cachedSize: CGSize = .zero
        var uncachedSize: CGSize = .zero
        var cachedBuildRows = -1
        var uncachedBuildRows = -1

        let cachedDriver = InlineClozeLayoutDriver(
            onMeasure: { subviews in
                var cache = layout.makeCache(subviews: subviews)
                return layout.sizeThatFits(proposal: ProposedViewSize(width: probeWidth, height: nil), subviews: subviews, cache: &cache)
            },
            onPlace: { bounds, _, subviews in
                var cache = layout.makeCache(subviews: subviews)
                let proposal = ProposedViewSize(width: probeWidth, height: nil)
                cachedSize = layout.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
                layout.placeSubviews(
                    in: CGRect(x: bounds.minX, y: bounds.minY, width: probeWidth, height: cachedSize.height),
                    proposal: proposal,
                    subviews: subviews,
                    cache: &cache
                )
                cachedBuildRows = cache.buildRowsCount
            }
        ) {
            ForEach(items) { spec in
                ProbeChildView(spec: spec, recorder: cachedRecorder)
            }
        }

        let uncachedDriver = InlineClozeLayoutDriver(
            onMeasure: { subviews in
                var cache = layout.makeCache(subviews: subviews)
                uncachedSize = layout.sizeThatFits(proposal: ProposedViewSize(width: probeWidth, height: nil), subviews: subviews, cache: &cache)
                return uncachedSize
            },
            onPlace: { bounds, _, subviews in
                // Fresh empty cache forces placeSubviews to compute rows from scratch via buildRows.
                var freshCache = layout.makeCache(subviews: subviews)
                layout.placeSubviews(
                    in: CGRect(x: bounds.minX, y: bounds.minY, width: probeWidth, height: bounds.height),
                    proposal: ProposedViewSize(width: probeWidth, height: nil),
                    subviews: subviews,
                    cache: &freshCache
                )
                uncachedBuildRows = freshCache.buildRowsCount
            }
        ) {
            ForEach(items) { spec in
                ProbeChildView(spec: spec, recorder: uncachedRecorder)
            }
        }

        let (window1, _) = hostInOffscreenWindow(cachedDriver, size: CGSize(width: 260, height: 300))
        let (window2, _) = hostInOffscreenWindow(uncachedDriver, size: CGSize(width: 260, height: 300))

        withExtendedLifetime((window1, window2)) {
            XCTAssertEqual(cachedBuildRows, 1)
            XCTAssertEqual(uncachedBuildRows, 1)
            XCTAssertEqual(cachedSize.width, uncachedSize.width, accuracy: 0.001)
            XCTAssertEqual(cachedSize.height, uncachedSize.height, accuracy: 0.001)
            XCTAssertEqual(cachedRecorder.frames.count, items.count)
            XCTAssertEqual(uncachedRecorder.frames.count, items.count)

            for spec in items {
                guard let cachedFrame = cachedRecorder.frames[spec.id],
                      let uncachedFrame = uncachedRecorder.frames[spec.id]
                else {
                    XCTFail("Missing placed frame for item \(spec.id)")
                    continue
                }
                XCTAssertEqual(cachedFrame.minX, uncachedFrame.minX, accuracy: 0.001, "minX mismatch for item \(spec.id)")
                XCTAssertEqual(cachedFrame.minY, uncachedFrame.minY, accuracy: 0.001, "minY mismatch for item \(spec.id)")
                XCTAssertEqual(cachedFrame.width, uncachedFrame.width, accuracy: 0.001, "width mismatch for item \(spec.id)")
                XCTAssertEqual(cachedFrame.height, uncachedFrame.height, accuracy: 0.001, "height mismatch for item \(spec.id)")
            }

            // Item 0 (baseline 16) and item 1 (baseline 26) share row 0; verify baseline alignment offset (26 - 16 = 10).
            if let f0 = cachedRecorder.frames[0], let f1 = cachedRecorder.frames[1] {
                XCTAssertEqual(f0.minY - f1.minY, 10, accuracy: 0.001)
                XCTAssertEqual(f1.minX - f0.maxX, 6, accuracy: 0.001)
            }
            // Item 2 must wrap onto row 1 because 75 + 6 + 110 + 6 + 85 > 210.
            if let f1 = cachedRecorder.frames[1], let f2 = cachedRecorder.frames[2] {
                XCTAssertGreaterThan(f2.minY, f1.minY + 20)
            }
        }
    }

    @MainActor
    func testInlineClozeEditorViewWrapsGluedTokensLineBreaksAndGrowingBlankText() {
        let payload = ClozeDrillPayload(
            template: "The quick brown fox jumps over ({{1}}), cleanly.\nSecond paragraph with {{2}} inside.",
            blanks: [
                ClozeBlank(index: 1, answer: "accommodation"),
                ClozeBlank(index: 2, answer: "harbor"),
            ],
            stimulus: ClozeStimulus(kind: .transferPrompt)
        )
        let holder = ClozeInputsHolder([1: "cat", 2: "dog"])
        let hostView = ClozeEditorTestHostView(payload: payload, holder: holder)
        let (window, hosting) = hostInOffscreenWindow(hostView, size: CGSize(width: 400, height: 320))

        withExtendedLifetime(window) {
            let initialFields = collectTextFields(in: hosting)
            XCTAssertEqual(initialFields.count, 2, "Expected 2 inline blank text fields")

            guard let blank1Field = initialFields.first(where: { $0.stringValue == "cat" }),
                  let blank2Field = initialFields.first(where: { $0.stringValue == "dog" })
            else {
                XCTFail("Expected text fields populated with initial blank values")
                return
            }

            let frame1 = blank1Field.convert(blank1Field.bounds, to: hosting)
            let frame2 = blank2Field.convert(blank2Field.bounds, to: hosting)
            XCTAssertGreaterThan(
                abs(frame1.minY - frame2.minY),
                10,
                "Explicit line break must place blank 2 on a separate line from blank 1"
            )
            let initialBlank1Width = frame1.width

            // Simulate typing a long word into blank 1 so InlineBlankSlot.sizerText grows.
            let longAnswer = "extraordinarilylongvocabularyword"
            holder.inputs[1] = longAnswer
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
            window.layoutIfNeeded()

            let updatedFields = collectTextFields(in: hosting)
            XCTAssertEqual(updatedFields.count, 2)
            guard let updatedBlank1Field = updatedFields.first(where: { $0.stringValue == longAnswer }) else {
                XCTFail("Expected updated text field for blank 1")
                return
            }
            let updatedBlank1Width = updatedBlank1Field.convert(updatedBlank1Field.bounds, to: hosting).width
            XCTAssertGreaterThan(
                updatedBlank1Width,
                initialBlank1Width + 40,
                "updateCache must invalidate cached rows so growing blank text expands the blank slot width"
            )
        }
    }
}
