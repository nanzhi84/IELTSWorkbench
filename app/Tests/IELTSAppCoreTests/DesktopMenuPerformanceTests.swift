import AppKit
import Foundation
import SwiftUI
import XCTest
import IELTSViews

final class DesktopMenuPerformanceTests: XCTestCase {
    // MARK: - Reference Helpers

    private func linearRowIndex(
        model: DesktopMenuLevelModel,
        atScreenPoint point: CGPoint,
        in panelFrame: CGRect,
        scrollOffsetY: CGFloat = 0
    ) -> Int? {
        guard panelFrame.contains(point) else { return nil }
        let y = (panelFrame.maxY - point.y) + scrollOffsetY
        return model.rowTopOffsets.indices.first {
            y >= model.rowTopOffsets[$0] && y < model.rowTopOffsets[$0] + DesktopMenuLevelModel.rowHeight
        }
    }

    private func fullListReferenceWidth(rows: [DesktopMenuRowModel], hasCheckGutter: Bool) -> CGFloat {
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBody]
        let trailAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBody(tabular: true)]
        let chevronW = Reicon.OpticalSize.chevron.frameSize
        let leadingPad = DesktopMenuLevelModel.rowLeadingPadding(hasCheckGutter: hasCheckGutter)
        let base = DesktopMenuLevelModel.outerPadding * 2
            + leadingPad
            + DesktopMenuLevelModel.rowHorizontalPadding
            + (hasCheckGutter ? DesktopMenuLevelModel.checkGutterWidth + DS.Space.s1 : 0)
        let hasRightColumn = rows.contains { $0.hasSubmenu || ($0.trailingText?.isEmpty == false) }
        let floorWidth = hasRightColumn ? DesktopMenuLevelModel.standardMinWidth : DesktopMenuLevelModel.compactMinWidth
        let widest = rows.reduce(floorWidth) { acc, row in
            var w = base + ceil((row.title as NSString).size(withAttributes: titleAttrs).width)
            if let trailing = row.trailingText, !trailing.isEmpty {
                w += DS.Space.s4 + ceil((trailing as NSString).size(withAttributes: trailAttrs).width)
                if row.hasSubmenu { w += DS.Space.s1 + chevronW }
            } else if row.hasSubmenu {
                w += DS.Space.s3 + chevronW
            }
            return max(acc, w)
        }
        return min(DesktopMenuLevelModel.maxWidth, max(floorWidth, ceil(widest / 4.0) * 4.0))
    }

    private func makeGroupedNodes(groupSizes: [Int], titlePrefix: String = "Record") -> [DesktopMenuNode] {
        var idx = 0
        return groupSizes.enumerated().map { groupIdx, count in
            let items: [DesktopMenuNode] = (0..<count).map { _ in
                defer { idx += 1 }
                return .item(
                    id: "row-\(idx)",
                    title: "\(titlePrefix) #\(idx)",
                    trailingText: idx % 3 == 0 ? "\(idx)" : nil,
                    isSelected: idx == 0,
                    isDisabled: false,
                    action: {}
                )
            }
            return .group(id: "group-\(groupIdx)", items: items)
        }
    }

    // MARK: - Binary Search Hit Testing Parity

    @MainActor
    func testBinarySearchRowIndexMatchesLinearAcrossAllBoundariesAndGaps() {
        let model = DesktopMenuLevelModel(nodes: makeGroupedNodes(groupSizes: [1, 4, 3, 25]))
        XCTAssertTrue(model.isScrollable)
        XCTAssertEqual(model.panelHeight, 480)
        XCTAssertEqual(model.flatRows.count, 33)

        let panelFrame = CGRect(x: 100, y: 200, width: model.width, height: model.panelHeight)
        let scrollOffsets: [CGFloat] = [0, 16, 128, 320, 640]

        for scrollOffset in scrollOffsets {
            // Test every row's top, middle, and bottom-minus-epsilon, plus group gaps and outer padding.
            var testYs: [CGFloat] = [
                -10,
                0,
                DesktopMenuLevelModel.outerPadding - 0.5,
                DesktopMenuLevelModel.outerPadding,
                DesktopMenuLevelModel.outerPadding + 0.5,
            ]
            for top in model.rowTopOffsets {
                testYs.append(top - 0.5)
                testYs.append(top)
                testYs.append(top + 0.5)
                testYs.append(top + DesktopMenuLevelModel.rowHeight * 0.5)
                testYs.append(top + DesktopMenuLevelModel.rowHeight - 0.5)
                testYs.append(top + DesktopMenuLevelModel.rowHeight)
                testYs.append(top + DesktopMenuLevelModel.rowHeight + 1.0)
            }
            if let lastTop = model.rowTopOffsets.last {
                testYs.append(lastTop + DesktopMenuLevelModel.rowHeight + DesktopMenuLevelModel.outerPadding + 50)
            }

            for contentY in testYs {
                let screenY = panelFrame.maxY - (contentY - scrollOffset)
                let point = CGPoint(x: panelFrame.midX, y: screenY)
                let expected = linearRowIndex(model: model, atScreenPoint: point, in: panelFrame, scrollOffsetY: scrollOffset)
                let actual = model.rowIndex(atScreenPoint: point, in: panelFrame, scrollOffsetY: scrollOffset)
                XCTAssertEqual(
                    actual,
                    expected,
                    "Mismatch for contentY=\(contentY), scrollOffset=\(scrollOffset), screenY=\(screenY)"
                )
            }
        }

        // Explicitly verify out-of-bounds coordinates return nil.
        let outOfBoundsPoints = [
            CGPoint(x: panelFrame.minX - 1, y: panelFrame.midY),
            CGPoint(x: panelFrame.maxX + 1, y: panelFrame.midY),
            CGPoint(x: panelFrame.midX, y: panelFrame.minY - 1),
            CGPoint(x: panelFrame.midX, y: panelFrame.maxY + 1),
        ]
        for pt in outOfBoundsPoints {
            XCTAssertNil(model.rowIndex(atScreenPoint: pt, in: panelFrame, scrollOffsetY: 0))
        }

        // Explicitly verify empty and single-row menus.
        let emptyModel = DesktopMenuLevelModel(nodes: [])
        XCTAssertNil(emptyModel.rowIndex(atScreenPoint: CGPoint(x: panelFrame.midX, y: panelFrame.midY), in: panelFrame))

        let singleModel = DesktopMenuLevelModel(nodes: [.item(id: "only", title: "Only", action: {})])
        let singleFrame = CGRect(x: 0, y: 0, width: singleModel.width, height: singleModel.panelHeight)
        let singleRect = singleModel.rowScreenRect(at: 0, in: singleFrame)
        XCTAssertEqual(singleModel.rowIndex(atScreenPoint: CGPoint(x: singleRect.midX, y: singleRect.midY), in: singleFrame), 0)
        XCTAssertNil(singleModel.rowIndex(atScreenPoint: CGPoint(x: singleRect.midX, y: singleFrame.maxY - 1), in: singleFrame))
        XCTAssertNil(singleModel.rowIndex(atScreenPoint: CGPoint(x: singleRect.midX, y: singleFrame.minY + 1), in: singleFrame))
    }

    @MainActor
    func testFlattenedGroupGapGeometryMatchesRowTopOffsets() {
        let model = DesktopMenuLevelModel(nodes: makeGroupedNodes(groupSizes: [2, 3, 5]))
        var expectedY = DesktopMenuLevelModel.outerPadding

        for (index, row) in model.flatRows.enumerated() {
            let expectedGap = (index == 2 || index == 5)
            XCTAssertEqual(row.hasLeadingGroupGap, expectedGap, "Unexpected hasLeadingGroupGap at index \(index)")
            if row.hasLeadingGroupGap {
                expectedY += DesktopMenuLevelModel.groupGap
            }
            XCTAssertEqual(model.rowTopOffsets[index], expectedY, accuracy: 0.001)
            expectedY += DesktopMenuLevelModel.rowHeight
        }
    }

    // MARK: - Early-Exit Width Measurement

    @MainActor
    func testComputeWidthMatchesFullListAndShortCircuitsAtMaxWidth() {
        GeistFontRegistry.registerIfNeeded()

        let cases: [[DesktopMenuNode]] = [
            [],
            [.item(id: "a", title: "英音", isSelected: true, action: {})],
            [
                .item(id: "a", title: "Short", action: {}),
                .item(id: "b", title: "Medium title item", trailingText: "12", action: {}),
            ],
            [
                .submenu(id: "s", title: "口音", trailingText: "英音", children: [
                    .item(id: "uk", title: "英音", isSelected: true, action: {}),
                ]),
            ],
            [
                .toggle(id: "t1", title: "LongToggleRowSampleTitleForGutter", isOn: false, action: {}),
            ],
            [
                .toggle(id: "t2", title: "LongToggleRowSampleTitleForGutter", isOn: true, action: {}),
            ],
            [
                .item(id: "short", title: "Short", action: {}),
                .item(
                    id: "wide",
                    title: "Cambridge IELTS 19 Listening Test 4 Section 3 Very Long Practice Record Title That Exceeds Max Width",
                    trailingText: "2026-04-12",
                    action: {}
                ),
                .item(id: "after", title: "Another item", action: {}),
            ],
        ]

        for nodes in cases {
            let model = DesktopMenuLevelModel(nodes: nodes)
            let expected = fullListReferenceWidth(rows: model.flatRows, hasCheckGutter: model.needsCheckGutter)
            XCTAssertEqual(model.width, expected, accuracy: 0.001)
        }

        // Verify short-circuit stops measuring as soon as maxWidth (320pt) is reached.
        var manyNodes: [DesktopMenuNode] = [
            .item(id: "s0", title: "Short 0", action: {}),
            .item(id: "s1", title: "Short 1", action: {}),
            .item(
                id: "wide",
                title: "Cambridge IELTS 19 Reading Passage 3 Comprehensive Review Session Title Exceeding 320pt Width",
                action: {}
            ),
        ]
        for i in 3..<500 {
            manyNodes.append(.item(id: "r-\(i)", title: "Item \(i)", action: {}))
        }
        let manyModel = DesktopMenuLevelModel(nodes: manyNodes)
        var measuredCount = 0
        let computed = DesktopMenuLevelModel.computeWidth(
            rows: manyModel.flatRows,
            hasCheckGutter: manyModel.needsCheckGutter,
            onMeasureRow: { measuredCount += 1 }
        )
        XCTAssertEqual(computed, DesktopMenuLevelModel.maxWidth)
        XCTAssertEqual(measuredCount, 3, "computeWidth must stop measuring as soon as widest reaches maxWidth")
    }

    // MARK: - Equatable Row Isolation

    @MainActor
    func testEquatableRowIsolationInvalidatesOnlyPreviousAndNextHighlightedRows() {
        let model = DesktopMenuLevelModel(nodes: makeGroupedNodes(groupSizes: [250, 250]))
        XCTAssertEqual(model.flatRows.count, 500)
        XCTAssertTrue(model.isScrollable)

        func snapshot(highlightedId: String?, expandedId: String? = nil) -> [DesktopMenuRowView] {
            model.flatRows.map { row in
                DesktopMenuRowView(
                    id: row.id,
                    title: row.title,
                    trailingText: row.trailingText,
                    isChecked: row.isChecked,
                    isDisabled: row.isDisabled,
                    hasSubmenu: row.hasSubmenu,
                    needsCheckGutter: model.needsCheckGutter,
                    isHighlighted: highlightedId == row.id || expandedId == row.id,
                    onActivate: {}
                )
            }
        }

        let before = snapshot(highlightedId: "row-10")
        let after = snapshot(highlightedId: "row-11")
        let invalidatedIndices = zip(before, after).enumerated().compactMap { idx, pair in
            pair.0 == pair.1 ? nil : idx
        }
        XCTAssertEqual(invalidatedIndices, [10, 11], "Pointer crossing from row A to row B must invalidate only rows A and B")

        // Repeated hover within the same row invalidates 0 rows.
        let sameRow = snapshot(highlightedId: "row-11")
        let unchangedDiff = zip(after, sameRow).filter { $0 != $1 }.count
        XCTAssertEqual(unchangedDiff, 0)
    }

    // MARK: - Performance Regression Benchmarks

    @MainActor
    func testLargeMenuWidthMeasurementAndHitTestPerformanceRegressions() {
        GeistFontRegistry.registerIfNeeded()

        // 1. Width measurement benchmark on 2,000 wide Review-like rows.
        let wideNodes: [DesktopMenuNode] = (0..<2_000).map { i in
            .item(
                id: "rec-\(i)",
                title: "Cambridge IELTS 19 Listening Test \((i % 4) + 1) Full Practice Record Session #\(i)",
                trailingText: "7.5",
                isSelected: i == 0,
                action: {}
            )
        }
        let wideModel = DesktopMenuLevelModel(nodes: wideNodes)

        let clock = ContinuousClock()
        let seconds: (Duration) -> Double = {
            Double($0.components.seconds) + Double($0.components.attoseconds) * 1e-18
        }

        var measuredRows = 0
        let tOptWidthStart = clock.now
        let optWidth = DesktopMenuLevelModel.computeWidth(
            rows: wideModel.flatRows,
            hasCheckGutter: wideModel.needsCheckGutter,
            onMeasureRow: { measuredRows += 1 }
        )
        let optWidthDuration = seconds(tOptWidthStart.duration(to: clock.now))

        let tFullWidthStart = clock.now
        let fullWidth = fullListReferenceWidth(rows: wideModel.flatRows, hasCheckGutter: wideModel.needsCheckGutter)
        let fullWidthDuration = seconds(tFullWidthStart.duration(to: clock.now))

        XCTAssertEqual(optWidth, fullWidth)
        XCTAssertEqual(optWidth, DesktopMenuLevelModel.maxWidth)
        XCTAssertLessThanOrEqual(measuredRows, 1, "Early-exit width measurement must stop after first maxWidth row")
        XCTAssertLessThan(
            optWidthDuration,
            fullWidthDuration,
            "Early-exit computeWidth (\(optWidthDuration)s) should be faster than full-list measurement (\(fullWidthDuration)s)"
        )

        // 2. Hit-test benchmark on 5,000 rows querying tail coordinates.
        let largeNodes: [DesktopMenuNode] = (0..<5_000).map { i in
            .item(id: "hit-\(i)", title: "Row \(i)", action: {})
        }
        let largeModel = DesktopMenuLevelModel(nodes: largeNodes)
        let panelFrame = CGRect(x: 100, y: 100, width: largeModel.width, height: largeModel.panelHeight)
        let queryIndices = Array(4_000..<5_000)
        let queries: [(CGPoint, CGFloat)] = queryIndices.map { idx in
            let rowTop = largeModel.rowTopOffsets[idx]
            let scrollOffset = max(0, rowTop - 100)
            let screenY = panelFrame.maxY - (rowTop + DesktopMenuLevelModel.rowHeight * 0.5 - scrollOffset)
            return (CGPoint(x: panelFrame.midX, y: screenY), scrollOffset)
        }

        var binarySum = 0
        let tBinaryStart = clock.now
        for (pt, scrollY) in queries {
            if let idx = largeModel.rowIndex(atScreenPoint: pt, in: panelFrame, scrollOffsetY: scrollY) {
                binarySum += idx
            }
        }
        let binaryDuration = seconds(tBinaryStart.duration(to: clock.now))

        var linearSum = 0
        let tLinearStart = clock.now
        for (pt, scrollY) in queries {
            if let idx = linearRowIndex(model: largeModel, atScreenPoint: pt, in: panelFrame, scrollOffsetY: scrollY) {
                linearSum += idx
            }
        }
        let linearDuration = seconds(tLinearStart.duration(to: clock.now))

        XCTAssertEqual(binarySum, linearSum)
        XCTAssertLessThan(
            binaryDuration,
            linearDuration,
            "Binary search hit-test (\(binaryDuration)s) should be faster than linear scan (\(linearDuration)s)"
        )
    }
}
