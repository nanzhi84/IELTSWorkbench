import CoreGraphics
import Foundation
import IELTSData
import IELTSViews
import XCTest

final class DashboardTrendLayoutTests: XCTestCase {
    private let calendar = Calendar(identifier: .gregorian)

    private func makeDate(_ year: Int, _ month: Int, _ day: Int) -> (String, Date) {
        let iso = String(format: "%04d-%02d-%02d", year, month, day)
        let date = calendar.date(from: DateComponents(year: year, month: month, day: day))!
        return (iso, date)
    }

    private func point(_ id: Int64, _ month: Int, _ day: Int, _ skill: Skill, _ band: Double) -> SkillTrendPoint {
        let (iso, date) = makeDate(2026, month, day)
        return SkillTrendPoint(logId: id, practicedDate: iso, date: date, skill: skill, bandScore: band, testName: "T\(id)")
    }

    private func realSamplePrepared(targetBand: Double = 6.5) -> DashboardPreparedTrendData {
        DashboardPreparedTrendData(trendPoints: [
            point(1, 12, 5, .reading, 6.5),
            point(2, 12, 5, .listening, 4.5),
            point(3, 12, 7, .writing, 5.0),
            point(4, 12, 8, .reading, 7.0),
            point(5, 12, 8, .speaking, 5.0),
            point(6, 12, 14, .listening, 6.5),
            point(7, 12, 15, .writing, 5.5),
        ], targetBand: targetBand)
    }

    private func assertPairwiseXSpacing(
        _ ticks: [Date],
        prepared: DashboardPreparedTrendData,
        plotSpanWidth: CGFloat,
        minSpacing: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard ticks.count >= 2, let first = prepared.uniqueDates.first, let last = prepared.uniqueDates.last else { return }
        let span = last.timeIntervalSince(first)
        XCTAssertGreaterThan(span, 0, file: file, line: line)
        let xs = ticks.map { CGFloat($0.timeIntervalSince(first) / span) * plotSpanWidth }
        for i in 1..<xs.count {
            XCTAssertGreaterThanOrEqual(
                xs[i] - xs[i - 1],
                minSpacing - 0.001,
                "Ticks \(i - 1) and \(i) collided: \(xs[i] - xs[i - 1]) < \(minSpacing)",
                file: file,
                line: line
            )
        }
        for tick in ticks {
            XCTAssertNotNil(prepared.shortDateByTick[tick], "Missing shortDateByTick entry for \(tick)", file: file, line: line)
        }
    }

    private func segmentIntersectsRect(_ a: CGPoint, _ b: CGPoint, rect: CGRect) -> Bool {
        let dx = b.x - a.x
        let dy = b.y - a.y
        var t0: CGFloat = 0
        var t1: CGFloat = 1
        for (p, q) in [(-dx, a.x - rect.minX), (dx, rect.maxX - a.x), (-dy, a.y - rect.minY), (dy, rect.maxY - a.y)] {
            if abs(p) < 1e-9 {
                if q < 0 { return false }
            } else {
                let r = q / p
                if p < 0 {
                    if r > t1 { return false }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return false }
                    if r < t1 { t1 = r }
                }
            }
        }
        return t0 <= t1
    }

    func testVisibleXAxisTicksPreventOverlapAcrossWidths() {
        let prepared = realSamplePrepared()
        let narrow = prepared.visibleXAxisTickDates(plotSpanWidth: 280, minSpacing: 64)
        XCTAssertEqual(narrow.compactMap { prepared.shortDateByTick[$0] }, ["12/05", "12/08", "12/15"])
        assertPairwiseXSpacing(narrow, prepared: prepared, plotSpanWidth: 280, minSpacing: 64)

        let medium = prepared.visibleXAxisTickDates(plotSpanWidth: 540, minSpacing: 64)
        XCTAssertEqual(medium.compactMap { prepared.shortDateByTick[$0] }, ["12/05", "12/08", "12/15"])
        assertPairwiseXSpacing(medium, prepared: prepared, plotSpanWidth: 540, minSpacing: 64)

        let wide = prepared.visibleXAxisTickDates(plotSpanWidth: 760, minSpacing: 64)
        XCTAssertEqual(wide.compactMap { prepared.shortDateByTick[$0] }, ["12/05", "12/07", "12/08", "12/14", "12/15"])
        assertPairwiseXSpacing(wide, prepared: prepared, plotSpanWidth: 760, minSpacing: 64)

        let tiny = prepared.visibleXAxisTickDates(plotSpanWidth: 40, minSpacing: 64)
        XCTAssertEqual(tiny.compactMap { prepared.shortDateByTick[$0] }, ["12/15"])

        let zeroWidth = prepared.visibleXAxisTickDates(plotSpanWidth: 0, minSpacing: 64)
        XCTAssertEqual(zeroWidth.compactMap { prepared.shortDateByTick[$0] }, ["12/05", "12/15"])
    }

    func testVisibleXAxisTicksHandleDenseAndClusteredSpans() {
        let densePoints = (1...30).map { day in point(Int64(day), 12, day, .listening, 6.0) }
        let dense = DashboardPreparedTrendData(trendPoints: densePoints, targetBand: 6.5)
        for width: CGFloat in [220, 280, 420, 540, 800] {
            let ticks = dense.visibleXAxisTickDates(plotSpanWidth: width, minSpacing: 64, maxTicks: 5)
            XCTAssertGreaterThanOrEqual(ticks.count, 2)
            XCTAssertLessThanOrEqual(ticks.count, 5)
            XCTAssertEqual(ticks.first, dense.uniqueDates.first)
            XCTAssertEqual(ticks.last, dense.uniqueDates.last)
            assertPairwiseXSpacing(ticks, prepared: dense, plotSpanWidth: width, minSpacing: 64)
        }

        let clustered = DashboardPreparedTrendData(trendPoints: [
            point(1, 12, 5, .reading, 6.0),
            point(2, 12, 6, .reading, 6.5),
            point(3, 12, 7, .reading, 6.5),
            point(4, 12, 29, .reading, 7.0),
            point(5, 12, 30, .reading, 7.0),
        ], targetBand: 6.5)
        let clusteredTicks = clustered.visibleXAxisTickDates(plotSpanWidth: 500, minSpacing: 64)
        XCTAssertEqual(clusteredTicks.compactMap { clustered.shortDateByTick[$0] }, ["12/05", "12/30"])

        let single = DashboardPreparedTrendData(trendPoints: [point(1, 12, 8, .speaking, 5.0)], targetBand: 6.5)
        XCTAssertEqual(single.visibleXAxisTickDates(plotSpanWidth: 280).compactMap { single.shortDateByTick[$0] }, ["12/08"])
    }

    func testVisibleYAxisTicksThinWideRangesAndKeepTargetBand() {
        let normal = realSamplePrepared(targetBand: 6.5)
        XCTAssertEqual(normal.visibleYAxisTicks(plotHeight: 200, minSpacing: 24), [4.5, 5.0, 5.5, 6.0, 6.5, 7.0, 7.5])

        let wide = DashboardPreparedTrendData(trendPoints: [
            point(1, 12, 5, .listening, 0.0),
            point(2, 12, 10, .reading, 9.0),
        ], targetBand: 6.5)
        let ticks = wide.visibleYAxisTicks(plotHeight: 200, minSpacing: 24)
        XCTAssertTrue(ticks.contains { abs($0 - 6.5) < 0.001 })
        let span = wide.yAxisScale.upper - wide.yAxisScale.lower
        for i in 1..<ticks.count {
            let dy = CGFloat((ticks[i] - ticks[i - 1]) / span) * 200
            XCTAssertGreaterThanOrEqual(dy, 24 - 0.001)
        }
    }

    func testSampleMonotonePolylinePreservesMonotonicityWithoutOvershoot() {
        let step: [CGPoint] = [
            CGPoint(x: 0, y: 100),
            CGPoint(x: 50, y: 100),
            CGPoint(x: 100, y: 20),
            CGPoint(x: 150, y: 20),
        ]
        let sampled = DashboardTrendLabelLayout.sampleMonotonePolyline(step, stepsPerSegment: 8)
        XCTAssertEqual(sampled.count, 25)
        XCTAssertEqual(sampled.first, step.first)
        XCTAssertEqual(sampled.last, step.last)
        for i in 1..<sampled.count {
            XCTAssertGreaterThanOrEqual(sampled[i].x, sampled[i - 1].x - 1e-6)
            XCTAssertLessThanOrEqual(sampled[i].y, sampled[i - 1].y + 1e-5)
            XCTAssertGreaterThanOrEqual(sampled[i].y, 20 - 1e-5)
            XCTAssertLessThanOrEqual(sampled[i].y, 100 + 1e-5)
        }
    }

    func testLabelLayoutEliminatesOverlapsOnRealSampleScenario() {
        let prepared = realSamplePrepared(targetBand: 6.5)
        let first = prepared.uniqueDates.first!
        let last = prepared.uniqueDates.last!
        let span = last.timeIntervalSince(first)
        let labelSize = CGSize(width: 30, height: 20)

        for selectedSkill in [Skill.writing, Skill.speaking] {
            for plotWidth: CGFloat in [360, 760] {
                let plotHeight: CGFloat = 204
                let startPad: CGFloat = 28
                let endPad: CGFloat = 52
                let usableW = plotWidth - startPad - endPad
                let yLower = prepared.yAxisScale.lower
                let yUpper = prepared.yAxisScale.upper
                func mapX(_ date: Date) -> CGFloat { startPad + CGFloat(date.timeIntervalSince(first) / span) * usableW }
                func mapY(_ band: Double) -> CGFloat { CGFloat((yUpper - band) / (yUpper - yLower)) * plotHeight }

                var polylines: [DashboardTrendPolyline] = []
                var dots: [CGPoint] = []
                var requests: [DashboardTrendLabelRequest] = []
                var anchors: [Skill: CGPoint] = [:]

                for skill in Skill.allCases {
                    let pts = (prepared.pointsBySkill[skill] ?? []).map { CGPoint(x: mapX($0.date), y: mapY($0.bandScore)) }
                    let isSelected = skill == selectedSkill
                    if pts.count >= 2 {
                        polylines.append(DashboardTrendPolyline(
                            skill: skill,
                            points: DashboardTrendLabelLayout.sampleMonotonePolyline(pts),
                            isSelected: isSelected
                        ))
                    }
                    if isSelected { dots.append(contentsOf: pts) } else if let tail = pts.last { dots.append(tail) }
                    let anchor = pts.last!
                    anchors[skill] = anchor
                    let isTrailing = prepared.lastPointBySkill[skill]?.date == last
                    requests.append(DashboardTrendLabelRequest(
                        skill: skill,
                        anchor: anchor,
                        size: labelSize,
                        isSelected: isSelected,
                        isAtTrailingEdge: isTrailing
                    ))
                }

                let bounds = CGRect(x: 4, y: 0, width: plotWidth - 4, height: plotHeight - 2)
                let targetY = mapY(6.5)
                let placements = DashboardTrendLabelLayout.resolve(
                    requests: requests,
                    polylines: polylines,
                    dots: dots,
                    bounds: bounds,
                    targetLineY: targetY
                )
                XCTAssertEqual(placements.count, 4)
                let bySkill = Dictionary(uniqueKeysWithValues: placements.map { ($0.skill, $0) })

                for p in placements {
                    XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(p.rect), "\(p.skill) escaped bounds: \(p.rect)")
                    for dot in dots {
                        XCTAssertFalse(p.rect.insetBy(dx: -2, dy: -2).contains(dot), "\(p.skill) overlapped dot \(dot)")
                    }
                    for poly in polylines {
                        for i in 0..<(poly.points.count - 1) {
                            XCTAssertFalse(
                                segmentIntersectsRect(poly.points[i], poly.points[i + 1], rect: p.rect),
                                "\(p.skill) intersected \(poly.skill) polyline at width \(plotWidth)"
                            )
                        }
                    }
                }
                for i in 0..<placements.count {
                    for j in (i + 1)..<placements.count {
                        let inter = placements[i].rect.insetBy(dx: -4, dy: -2).intersection(placements[j].rect)
                        XCTAssertTrue(inter.isNull || inter.isEmpty, "Labels \(placements[i].skill) and \(placements[j].skill) overlapped")
                    }
                }

                let speaking = bySkill[.speaking]!
                XCTAssertGreaterThan(speaking.rect.minY, anchors[.speaking]!.y, "Speaking label should drop below its anchor")
                let listening = bySkill[.listening]!
                XCTAssertFalse(listening.needsBackdrop, "Interior listening label should avoid the 6.5 target dashed line")
                XCTAssertTrue(targetY < listening.rect.minY || targetY > listening.rect.maxY)
                let writing = bySkill[.writing]!
                XCTAssertGreaterThan(writing.rect.minX, anchors[.writing]!.x)
            }
        }
    }

    func testLabelLayoutStacksFourIdenticalTrailingEndpointsWithoutOverlap() {
        let anchor = CGPoint(x: 348, y: 100)
        let size = CGSize(width: 30, height: 20)
        let bounds = CGRect(x: 4, y: 0, width: 396, height: 202)
        let requests = Skill.allCases.map { skill in
            DashboardTrendLabelRequest(
                skill: skill,
                anchor: anchor,
                size: size,
                isSelected: skill == .writing,
                isAtTrailingEdge: true
            )
        }
        let placements = DashboardTrendLabelLayout.resolve(
            requests: requests,
            polylines: [],
            dots: [anchor],
            bounds: bounds,
            targetLineY: 100
        )
        XCTAssertEqual(placements.count, 4)
        for p in placements {
            XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(p.rect), "\(p.skill) escaped bounds: \(p.rect)")
        }
        for i in 0..<placements.count {
            for j in (i + 1)..<placements.count {
                let inter = placements[i].rect.insetBy(dx: -4, dy: -2).intersection(placements[j].rect)
                XCTAssertTrue(inter.isNull || inter.isEmpty, "Stacked labels \(placements[i].skill) and \(placements[j].skill) overlapped")
            }
        }
        let withLeaders = placements.filter { $0.leaderStart != nil && $0.leaderEnd != nil }
        XCTAssertGreaterThanOrEqual(withLeaders.count, 3)
        let minXs = placements.map(\.rect.minX)
        XCTAssertEqual(minXs.max()! - minXs.min()!, 0, accuracy: 0.01, "Stacked trailing-edge labels should stay flush-left aligned")
    }

    func testLabelLayoutSeparatesAdjacentSameBandEndpointsOnNarrowWidth() {
        let bounds = CGRect(x: 4, y: 0, width: 356, height: 202)
        let size = CGSize(width: 30, height: 20)
        let wAnchor = CGPoint(x: 308, y: 110)
        let lAnchor = CGPoint(x: 280, y: 110)
        let requests = [
            DashboardTrendLabelRequest(skill: .writing, anchor: wAnchor, size: size, isSelected: true, isAtTrailingEdge: true),
            DashboardTrendLabelRequest(skill: .listening, anchor: lAnchor, size: size, isSelected: false, isAtTrailingEdge: false),
        ]
        let polylines = [
            DashboardTrendPolyline(skill: .writing, points: [CGPoint(x: 28, y: 140), wAnchor], isSelected: true),
            DashboardTrendPolyline(skill: .listening, points: [CGPoint(x: 28, y: 160), lAnchor], isSelected: false),
        ]
        let placements = DashboardTrendLabelLayout.resolve(
            requests: requests,
            polylines: polylines,
            dots: [wAnchor, lAnchor],
            bounds: bounds,
            targetLineY: 80
        )
        XCTAssertEqual(placements.count, 2)
        let inter = placements[0].rect.insetBy(dx: -4, dy: -2).intersection(placements[1].rect)
        XCTAssertTrue(inter.isNull || inter.isEmpty)
        for p in placements {
            XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(p.rect))
            for poly in polylines {
                XCTAssertFalse(segmentIntersectsRect(poly.points[0], poly.points[1], rect: p.rect))
            }
        }
    }

    func testLabelLayoutHandlesDenseMonotonicPolylinesWithoutCollisions() {
        let bounds = CGRect(x: 4, y: 0, width: 356, height: 202)
        let size = CGSize(width: 30, height: 20)
        var polylines: [DashboardTrendPolyline] = []
        var requests: [DashboardTrendLabelRequest] = []
        var dots: [CGPoint] = []
        for (skillIdx, skill) in Skill.allCases.enumerated() {
            let raw = (0..<120).map { i in
                let x = 28 + CGFloat(i) / 119.0 * 280.0
                let y = 42 + CGFloat(skillIdx) * 34 + sin(CGFloat(i) * 0.25 + CGFloat(skillIdx)) * 14
                return CGPoint(x: x, y: y)
            }
            let sampled = DashboardTrendLabelLayout.sampleMonotonePolyline(raw)
            let anchor = raw.last!
            polylines.append(DashboardTrendPolyline(skill: skill, points: sampled, isSelected: skill == .writing))
            requests.append(DashboardTrendLabelRequest(skill: skill, anchor: anchor, size: size, isSelected: skill == .writing, isAtTrailingEdge: true))
            dots.append(anchor)
        }
        let placements = DashboardTrendLabelLayout.resolve(requests: requests, polylines: polylines, dots: dots, bounds: bounds, targetLineY: 88)
        XCTAssertEqual(placements.count, 4)
        for i in 0..<placements.count {
            XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(placements[i].rect))
            for j in (i + 1)..<placements.count {
                let inter = placements[i].rect.insetBy(dx: -4, dy: -2).intersection(placements[j].rect)
                XCTAssertTrue(inter.isNull || inter.isEmpty)
            }
            for poly in polylines {
                for seg in 0..<(poly.points.count - 1) {
                    XCTAssertFalse(segmentIntersectsRect(poly.points[seg], poly.points[seg + 1], rect: placements[i].rect))
                }
            }
        }
    }

    func testLabelLayoutFallsBackToLinearScanForNonMonotonicPolyline() {
        let bounds = CGRect(x: 4, y: 0, width: 356, height: 202)
        let anchor = CGPoint(x: 200, y: 100)
        let nonMonotonicPoints = [
            CGPoint(x: 260, y: 100),
            CGPoint(x: 215, y: 100),
            CGPoint(x: 245, y: 100),
            CGPoint(x: 170, y: 100),
            anchor,
        ]
        let polylines = [DashboardTrendPolyline(skill: .writing, points: nonMonotonicPoints, isSelected: true)]
        let requests = [
            DashboardTrendLabelRequest(skill: .writing, anchor: anchor, size: CGSize(width: 30, height: 20), isSelected: true, isAtTrailingEdge: true),
        ]
        let placements = DashboardTrendLabelLayout.resolve(requests: requests, polylines: polylines, dots: [anchor], bounds: bounds, targetLineY: nil)
        XCTAssertEqual(placements.count, 1)
        XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(placements[0].rect))
        for seg in 0..<(nonMonotonicPoints.count - 1) {
            XCTAssertFalse(segmentIntersectsRect(nonMonotonicPoints[seg], nonMonotonicPoints[seg + 1], rect: placements[0].rect))
        }
    }
}
