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

    private func makeHistoryPrepared(daysPerSkill: Int, targetBand: Double = 6.5) -> DashboardPreparedTrendData {
        let baseDate = calendar.date(from: DateComponents(year: 2025, month: 1, day: 1))!
        var points: [SkillTrendPoint] = []
        points.reserveCapacity(daysPerSkill * Skill.allCases.count)
        var logId: Int64 = 1
        for dayOffset in 0..<daysPerSkill {
            let date = calendar.date(byAdding: .day, value: dayOffset, to: baseDate)!
            let comps = calendar.dateComponents([.year, .month, .day], from: date)
            let iso = String(format: "%04d-%02d-%02d", comps.year ?? 2025, comps.month ?? 1, comps.day ?? 1)
            for (skillIdx, skill) in Skill.allCases.enumerated() {
                let phase = Double(dayOffset) * (0.14 + Double(skillIdx) * 0.03) + Double(skillIdx) * 1.1
                let raw = 5.5 + 1.5 * sin(phase) + 0.4 * cos(phase * 0.5)
                let band = (min(max(raw, 4.0), 8.5) * 2.0).rounded() / 2.0
                points.append(SkillTrendPoint(
                    logId: logId,
                    practicedDate: iso,
                    date: date,
                    skill: skill,
                    bandScore: band,
                    testName: "H\(logId)"
                ))
                logId += 1
            }
        }
        return DashboardPreparedTrendData(trendPoints: points, targetBand: targetBand)
    }

    private func makeLayoutInputs(
        prepared: DashboardPreparedTrendData,
        selectedSkill: Skill,
        plotWidth: CGFloat,
        plotHeight: CGFloat = 204,
        showAllActiveDots: Bool = false
    ) -> (
        requests: [DashboardTrendLabelRequest],
        polylines: [DashboardTrendPolyline],
        dots: [CGPoint],
        bounds: CGRect,
        targetLineY: CGFloat?
    ) {
        let first = prepared.uniqueDates.first!
        let last = prepared.uniqueDates.last!
        let span = max(1.0, last.timeIntervalSince(first))
        let startPad: CGFloat = 28
        let endPad: CGFloat = 52
        let usableW = plotWidth - startPad - endPad
        let yLower = prepared.yAxisScale.lower
        let yUpper = prepared.yAxisScale.upper
        let labelSize = CGSize(width: 30, height: 20)

        func mapX(_ date: Date) -> CGFloat {
            startPad + CGFloat(date.timeIntervalSince(first) / span) * usableW
        }
        func mapY(_ band: Double) -> CGFloat {
            CGFloat((yUpper - band) / (yUpper - yLower)) * plotHeight
        }

        var polylines: [DashboardTrendPolyline] = []
        var dots: [CGPoint] = []
        var requests: [DashboardTrendLabelRequest] = []
        for skill in Skill.allCases {
            let pts = (prepared.pointsBySkill[skill] ?? []).map { CGPoint(x: mapX($0.date), y: mapY($0.bandScore)) }
            guard let lastAnchor = pts.last, let lastPoint = prepared.lastPointBySkill[skill] else { continue }
            let isSelected = skill == selectedSkill
            if pts.count >= 2 {
                polylines.append(DashboardTrendPolyline(
                    skill: skill,
                    points: DashboardTrendLabelLayout.sampleMonotonePolyline(pts),
                    isSelected: isSelected
                ))
            }
            if isSelected && showAllActiveDots {
                dots.append(contentsOf: pts)
            } else {
                dots.append(lastAnchor)
            }
            let isTrailing = prepared.latestDate.map { $0 == lastPoint.date } ?? true
            requests.append(DashboardTrendLabelRequest(
                skill: skill,
                anchor: lastAnchor,
                size: labelSize,
                isSelected: isSelected,
                isAtTrailingEdge: isTrailing
            ))
        }
        let bounds = CGRect(x: 4, y: 0, width: max(0, plotWidth - 4), height: max(0, plotHeight - 2))
        return (requests, polylines, dots, bounds, mapY(prepared.clampedTargetBand))
    }

    private func referenceMakeLeaderSegment(
        anchor: CGPoint, dotRadius: CGFloat, rect: CGRect, force: Bool
    ) -> (start: CGPoint, end: CGPoint)? {
        let closestX = min(max(anchor.x, rect.minX), rect.maxX)
        let closestY = min(max(anchor.y, rect.minY), rect.maxY)
        let dist = hypot(closestX - anchor.x, closestY - anchor.y)
        guard force || dist > dotRadius + 9 else { return nil }
        let end: CGPoint
        if rect.minX > anchor.x + dotRadius {
            end = CGPoint(x: rect.minX - 3, y: rect.midY)
        } else if rect.maxX < anchor.x - dotRadius {
            end = CGPoint(x: rect.maxX + 3, y: rect.midY)
        } else {
            end = CGPoint(
                x: min(max(anchor.x, rect.minX + 4), rect.maxX - 4),
                y: rect.midY < anchor.y ? rect.maxY + 2 : rect.minY - 2
            )
        }
        let vx = end.x - anchor.x
        let vy = end.y - anchor.y
        let len = hypot(vx, vy)
        guard len > dotRadius + 4 else { return nil }
        let start = CGPoint(
            x: anchor.x + vx / len * (dotRadius + 2.5),
            y: anchor.y + vy / len * (dotRadius + 2.5)
        )
        return (start, end)
    }

    private func bruteForceResolve(
        requests: [DashboardTrendLabelRequest],
        polylines: [DashboardTrendPolyline],
        dots: [CGPoint],
        bounds: CGRect,
        targetLineY: CGFloat?
    ) -> (placements: [DashboardTrendLabelPlacement], segmentTests: Int) {
        guard !requests.isEmpty, bounds.width > 0, bounds.height > 0 else { return ([], 0) }
        let ordered = requests.sorted { lhs, rhs in
            if lhs.isSelected != rhs.isSelected { return lhs.isSelected }
            if abs(lhs.anchor.x - rhs.anchor.x) > 0.5 { return lhs.anchor.x > rhs.anchor.x }
            if abs(lhs.anchor.y - rhs.anchor.y) > 0.5 { return lhs.anchor.y < rhs.anchor.y }
            return lhs.skill.rawValue < rhs.skill.rawValue
        }
        var placedRects: [CGRect] = []
        var placements: [DashboardTrendLabelPlacement] = []
        var segmentTests = 0

        for req in ordered {
            let dotRadius: CGFloat = req.isSelected ? 3.5 : 2.5
            let gap = dotRadius + 6
            let w = max(1, req.size.width)
            let h = max(1, req.size.height)
            let ax = req.anchor.x
            let ay = req.anchor.y
            let stepY = ceil(h) + 2

            struct Candidate {
                let rect: CGRect
                let basePenalty: CGFloat
                let isTrailingGutter: Bool
                let forceLeader: Bool
            }

            var candidates: [Candidate] = []
            func appendCandidate(_ x: CGFloat, _ y: CGFloat, penalty: CGFloat, trailingGutter: Bool = false, forceLeader: Bool = false) {
                candidates.append(Candidate(
                    rect: CGRect(x: x, y: y, width: w, height: h),
                    basePenalty: penalty,
                    isTrailingGutter: trailingGutter,
                    forceLeader: forceLeader
                ))
            }

            let topPenalty: CGFloat = req.isAtTrailingEdge ? 20 : 10
            let bottomPenalty: CGFloat = req.isAtTrailingEdge ? 22 : 12
            let diagPenalty: CGFloat = req.isAtTrailingEdge ? 26 : 16
            let trailingGutterBase: CGFloat = req.isAtTrailingEdge ? 12 : 34
            let trailingGutterSlope: CGFloat = req.isAtTrailingEdge ? 0.14 : 1.1
            let hasTrailingCluster = req.isAtTrailingEdge && ordered.contains { other in
                other.skill != req.skill && other.isAtTrailingEdge
                    && abs(other.anchor.x - ax) <= 1
                    && abs(other.anchor.y - ay) < stepY
            }
            let trailingX = hasTrailingCluster ? (ax + 14) : (ax + gap)
            let stackedTrailingX = req.isAtTrailingEdge ? (ax + 14) : (ax + gap + 4)

            appendCandidate(trailingX, ay - h / 2, penalty: 0, trailingGutter: req.isAtTrailingEdge)
            appendCandidate(ax - w / 2, ay - gap - h, penalty: topPenalty)
            appendCandidate(ax - w / 2, ay + gap, penalty: bottomPenalty)
            appendCandidate(ax + gap * 0.75, ay - gap - h * 0.85, penalty: diagPenalty, trailingGutter: req.isAtTrailingEdge)
            appendCandidate(ax + gap * 0.75, ay + gap - h * 0.15, penalty: diagPenalty + 2, trailingGutter: req.isAtTrailingEdge)
            appendCandidate(ax - gap * 0.75 - w, ay - gap - h * 0.85, penalty: diagPenalty + 8)
            appendCandidate(ax - gap * 0.75 - w, ay + gap - h * 0.15, penalty: diagPenalty + 10)
            appendCandidate(ax - gap - w, ay - h / 2, penalty: diagPenalty + 16)

            for mult in [-1, 1, -2, 2, -3, 3] {
                let dy = CGFloat(mult) * stepY
                let p = trailingGutterBase + abs(dy) * trailingGutterSlope
                appendCandidate(stackedTrailingX, ay - h / 2 + dy, penalty: p, trailingGutter: req.isAtTrailingEdge, forceLeader: true)
            }
            for mult in [-1, 1, -2, 2] {
                let dy = CGFloat(mult) * stepY
                appendCandidate(ax - gap - 4 - w, ay - h / 2 + dy, penalty: 44 + abs(dy) * 0.9, forceLeader: true)
            }
            for extra in [stepY, stepY * 2] {
                appendCandidate(ax - w / 2, ay - gap - h - extra, penalty: 36 + extra * 0.8, forceLeader: true)
                appendCandidate(ax - w / 2, ay + gap + extra, penalty: 38 + extra * 0.8, forceLeader: true)
            }

            let clampedTopX = min(max(ax - w / 2, bounds.minX), max(bounds.minX, bounds.maxX - w))
            if abs(clampedTopX - (ax - w / 2)) > 0.5 {
                appendCandidate(clampedTopX, ay - gap - h, penalty: topPenalty + 4)
                appendCandidate(clampedTopX, ay + gap, penalty: bottomPenalty + 4)
                appendCandidate(clampedTopX, ay - gap - h - stepY, penalty: 40 + stepY * 0.8, forceLeader: true)
                appendCandidate(clampedTopX, ay + gap + stepY, penalty: 42 + stepY * 0.8, forceLeader: true)
            }

            var best = candidates[0]
            var bestScore = CGFloat.greatestFiniteMagnitude
            var bestNeedsBackdrop = false

            for candidate in candidates {
                let r = candidate.rect
                var score = candidate.basePenalty
                var needsBackdrop = false

                let overflow = max(0, bounds.minX - r.minX) + max(0, r.maxX - bounds.maxX)
                    + max(0, bounds.minY - r.minY) + max(0, r.maxY - bounds.maxY)
                if overflow > 0 { score += 500_000 + overflow * 2_000 }

                let paddedForLabels = r.insetBy(dx: -4, dy: -2)
                for other in placedRects {
                    let inter = paddedForLabels.intersection(other)
                    if !inter.isNull && inter.width > 0 && inter.height > 0 {
                        score += 100_000 + inter.width * inter.height * 200
                    }
                }

                let activeBox = r.insetBy(dx: -3, dy: -3)
                let activeNearBox = r.insetBy(dx: -6, dy: -6)
                let mutedBox = r.insetBy(dx: -2, dy: -2)
                let dotBox = r.insetBy(dx: -5, dy: -5)

                for dot in dots where dotBox.contains(dot) {
                    score += 12_000
                    needsBackdrop = true
                }

                for poly in polylines where poly.points.count >= 2 {
                    let hitBox = poly.isSelected ? activeBox : mutedBox
                    var hit = false
                    var nearActive = false
                    for i in 0..<(poly.points.count - 1) {
                        let p0 = poly.points[i]
                        let p1 = poly.points[i + 1]
                        segmentTests += 1
                        if segmentIntersectsRect(p0, p1, rect: hitBox) {
                            hit = true
                            break
                        }
                        if poly.isSelected && !nearActive {
                            segmentTests += 1
                            if segmentIntersectsRect(p0, p1, rect: activeNearBox) {
                                nearActive = true
                            }
                        }
                    }
                    if hit {
                        if poly.isSelected {
                            score += 20_000
                        } else if poly.skill == req.skill {
                            score += 15_000
                        } else {
                            score += 10_000
                        }
                        needsBackdrop = true
                    } else if nearActive {
                        score += 5
                    }
                }

                if let targetLineY, targetLineY >= r.minY - 2 && targetLineY <= r.maxY + 2 {
                    score += candidate.isTrailingGutter ? 4 : 4_000
                    needsBackdrop = true
                }

                if score < bestScore {
                    bestScore = score
                    best = candidate
                    bestNeedsBackdrop = needsBackdrop
                }
            }

            let chosenRect = best.rect
            let leader = referenceMakeLeaderSegment(
                anchor: req.anchor,
                dotRadius: dotRadius,
                rect: chosenRect,
                force: best.forceLeader
            )
            placedRects.append(chosenRect)
            placements.append(DashboardTrendLabelPlacement(
                skill: req.skill,
                rect: chosenRect,
                leaderStart: leader?.start,
                leaderEnd: leader?.end,
                needsBackdrop: bestNeedsBackdrop
            ))
        }
        return (placements, segmentTests)
    }

    private func countCulledSegmentTests(
        requests: [DashboardTrendLabelRequest],
        polylines: [DashboardTrendPolyline],
        bounds: CGRect
    ) -> Int {
        guard !requests.isEmpty, bounds.width > 0, bounds.height > 0 else { return 0 }
        let ordered = requests.sorted { lhs, rhs in
            if lhs.isSelected != rhs.isSelected { return lhs.isSelected }
            if abs(lhs.anchor.x - rhs.anchor.x) > 0.5 { return lhs.anchor.x > rhs.anchor.x }
            if abs(lhs.anchor.y - rhs.anchor.y) > 0.5 { return lhs.anchor.y < rhs.anchor.y }
            return lhs.skill.rawValue < rhs.skill.rawValue
        }
        var total = 0
        for req in ordered {
            let dotRadius: CGFloat = req.isSelected ? 3.5 : 2.5
            let gap = dotRadius + 6
            let w = max(1, req.size.width)
            let h = max(1, req.size.height)
            let ax = req.anchor.x
            let ay = req.anchor.y
            let stepY = ceil(h) + 2
            let hasTrailingCluster = req.isAtTrailingEdge && ordered.contains { other in
                other.skill != req.skill && other.isAtTrailingEdge
                    && abs(other.anchor.x - ax) <= 1
                    && abs(other.anchor.y - ay) < stepY
            }
            let trailingX = hasTrailingCluster ? (ax + 14) : (ax + gap)
            let stackedTrailingX = req.isAtTrailingEdge ? (ax + 14) : (ax + gap + 4)

            var rects: [CGRect] = [
                CGRect(x: trailingX, y: ay - h / 2, width: w, height: h),
                CGRect(x: ax - w / 2, y: ay - gap - h, width: w, height: h),
                CGRect(x: ax - w / 2, y: ay + gap, width: w, height: h),
                CGRect(x: ax + gap * 0.75, y: ay - gap - h * 0.85, width: w, height: h),
                CGRect(x: ax + gap * 0.75, y: ay + gap - h * 0.15, width: w, height: h),
                CGRect(x: ax - gap * 0.75 - w, y: ay - gap - h * 0.85, width: w, height: h),
                CGRect(x: ax - gap * 0.75 - w, y: ay + gap - h * 0.15, width: w, height: h),
                CGRect(x: ax - gap - w, y: ay - h / 2, width: w, height: h),
            ]
            for mult in [-1, 1, -2, 2, -3, 3] {
                rects.append(CGRect(x: stackedTrailingX, y: ay - h / 2 + CGFloat(mult) * stepY, width: w, height: h))
            }
            for mult in [-1, 1, -2, 2] {
                rects.append(CGRect(x: ax - gap - 4 - w, y: ay - h / 2 + CGFloat(mult) * stepY, width: w, height: h))
            }
            for extra in [stepY, stepY * 2] {
                rects.append(CGRect(x: ax - w / 2, y: ay - gap - h - extra, width: w, height: h))
                rects.append(CGRect(x: ax - w / 2, y: ay + gap + extra, width: w, height: h))
            }
            let clampedTopX = min(max(ax - w / 2, bounds.minX), max(bounds.minX, bounds.maxX - w))
            if abs(clampedTopX - (ax - w / 2)) > 0.5 {
                rects.append(CGRect(x: clampedTopX, y: ay - gap - h, width: w, height: h))
                rects.append(CGRect(x: clampedTopX, y: ay + gap, width: w, height: h))
                rects.append(CGRect(x: clampedTopX, y: ay - gap - h - stepY, width: w, height: h))
                rects.append(CGRect(x: clampedTopX, y: ay + gap + stepY, width: w, height: h))
            }

            for r in rects {
                let activeBox = r.insetBy(dx: -3, dy: -3)
                let activeNearBox = r.insetBy(dx: -6, dy: -6)
                let mutedBox = r.insetBy(dx: -2, dy: -2)
                for poly in polylines where poly.points.count >= 2 {
                    let pts = poly.points
                    let queryBox = poly.isSelected ? activeNearBox : mutedBox
                    let hitBox = poly.isSelected ? activeBox : mutedBox
                    let minX = pts.map(\.x).min()!
                    let maxX = pts.map(\.x).max()!
                    let minY = pts.map(\.y).min()!
                    let maxY = pts.map(\.y).max()!
                    if maxX < queryBox.minX || minX > queryBox.maxX || maxY < queryBox.minY || minY > queryBox.maxY {
                        continue
                    }
                    let segmentCount = pts.count - 1
                    var lo = 0
                    var hi = segmentCount
                    while lo < hi {
                        let mid = lo + (hi - lo) / 2
                        if pts[mid + 1].x < queryBox.minX { lo = mid + 1 } else { hi = mid }
                    }
                    let startIdx = lo
                    var lo2 = startIdx
                    var hi2 = segmentCount
                    while lo2 < hi2 {
                        let mid = lo2 + (hi2 - lo2) / 2
                        if pts[mid].x <= queryBox.maxX { lo2 = mid + 1 } else { hi2 = mid }
                    }
                    let endExclusive = lo2
                    var nearActive = false
                    if startIdx < endExclusive {
                        for i in startIdx..<endExclusive {
                            total += 1
                            if segmentIntersectsRect(pts[i], pts[i + 1], rect: hitBox) { break }
                            if poly.isSelected && !nearActive {
                                total += 1
                                if segmentIntersectsRect(pts[i], pts[i + 1], rect: activeNearBox) { nearActive = true }
                            }
                        }
                    }
                }
            }
        }
        return total
    }

    func testResolveMatchesBruteForceEquivalenceAcrossMultiMonthHistoriesAndNonMonotonicInputs() {
        for days in [50, 100, 200, 365] {
            let prepared = makeHistoryPrepared(daysPerSkill: days)
            for selectedSkill in [Skill.listening, Skill.writing] {
                for width: CGFloat in [360, 760] {
                    let inputs = makeLayoutInputs(prepared: prepared, selectedSkill: selectedSkill, plotWidth: width)
                    let optimized = DashboardTrendLabelLayout.resolve(
                        requests: inputs.requests,
                        polylines: inputs.polylines,
                        dots: inputs.dots,
                        bounds: inputs.bounds,
                        targetLineY: inputs.targetLineY
                    )
                    let expected = bruteForceResolve(
                        requests: inputs.requests,
                        polylines: inputs.polylines,
                        dots: inputs.dots,
                        bounds: inputs.bounds,
                        targetLineY: inputs.targetLineY
                    ).placements
                    XCTAssertEqual(
                        optimized,
                        expected,
                        "Mismatch for days=\(days), skill=\(selectedSkill), width=\(width)"
                    )
                }
            }
        }

        // Non-monotonic polylines (backtracking x-coordinates, vertical and reversed segments)
        let bounds = CGRect(x: 4, y: 0, width: 420, height: 202)
        let size = CGSize(width: 30, height: 20)
        let requests = [
            DashboardTrendLabelRequest(skill: .listening, anchor: CGPoint(x: 340, y: 90), size: size, isSelected: true, isAtTrailingEdge: true),
            DashboardTrendLabelRequest(skill: .reading, anchor: CGPoint(x: 310, y: 95), size: size, isSelected: false, isAtTrailingEdge: false),
            DashboardTrendLabelRequest(skill: .writing, anchor: CGPoint(x: 240, y: 120), size: size, isSelected: false, isAtTrailingEdge: false),
            DashboardTrendLabelRequest(skill: .speaking, anchor: CGPoint(x: 190, y: 60), size: size, isSelected: false, isAtTrailingEdge: false),
        ]
        let nonMonotonicPolylines = [
            DashboardTrendPolyline(
                skill: .listening,
                points: [
                    CGPoint(x: 30, y: 150),
                    CGPoint(x: 360, y: 110),
                    CGPoint(x: 200, y: 80),
                    CGPoint(x: 340, y: 90),
                ],
                isSelected: true
            ),
            DashboardTrendPolyline(
                skill: .reading,
                points: [
                    CGPoint(x: 320, y: 40),
                    CGPoint(x: 320, y: 170),
                    CGPoint(x: 260, y: 100),
                    CGPoint(x: 310, y: 95),
                ],
                isSelected: false
            ),
            DashboardTrendPolyline(
                skill: .writing,
                points: [
                    CGPoint(x: 280, y: 140),
                    CGPoint(x: 220, y: 115),
                    CGPoint(x: 260, y: 125),
                    CGPoint(x: 240, y: 120),
                ],
                isSelected: false
            ),
        ]
        let dots = requests.map(\.anchor)
        let optimizedNonMono = DashboardTrendLabelLayout.resolve(
            requests: requests,
            polylines: nonMonotonicPolylines,
            dots: dots,
            bounds: bounds,
            targetLineY: 96
        )
        let expectedNonMono = bruteForceResolve(
            requests: requests,
            polylines: nonMonotonicPolylines,
            dots: dots,
            bounds: bounds,
            targetLineY: 96
        ).placements
        XCTAssertEqual(optimizedNonMono, expectedNonMono, "Non-monotonic polyline layout must match brute-force solver")
    }

    func testLayoutCacheReusesSampledPolylinesAcrossSkillSwitchesAndMemoizesPlacements() {
        let prepared = makeHistoryPrepared(daysPerSkill: 60)
        let preparedAlt = makeHistoryPrepared(daysPerSkill: 60, targetBand: 7.0)
        let cache = DashboardTrendLabelLayoutCache()
        let plotSize = CGSize(width: 640, height: 204)

        var mapXCalls = 0
        var mapYCalls = 0
        var samplerCalls = 0
        var resolverCalls = 0

        func run(
            data: DashboardPreparedTrendData,
            skill: Skill,
            showAllDots: Bool,
            size: CGSize
        ) -> [DashboardTrendLabelPlacement] {
            let first = data.uniqueDates.first!
            let last = data.uniqueDates.last!
            let span = max(1.0, last.timeIntervalSince(first))
            let usableW = size.width - 80
            let yLower = data.yAxisScale.lower
            let yUpper = data.yAxisScale.upper

            return cache.placements(
                prepared: data,
                selectedSkill: skill,
                showAllActiveDots: showAllDots,
                plotSize: size,
                positionX: { date in
                    mapXCalls += 1
                    return 28 + CGFloat(date.timeIntervalSince(first) / span) * usableW
                },
                positionY: { band in
                    mapYCalls += 1
                    return CGFloat((yUpper - band) / (yUpper - yLower)) * size.height
                },
                measureLabel: { _, _ in CGSize(width: 30, height: 20) },
                sampler: { pts in
                    samplerCalls += 1
                    return DashboardTrendLabelLayout.sampleMonotonePolyline(pts)
                },
                resolver: { requests, polylines, dots, bounds, targetLineY in
                    resolverCalls += 1
                    return DashboardTrendLabelLayout.resolve(
                        requests: requests,
                        polylines: polylines,
                        dots: dots,
                        bounds: bounds,
                        targetLineY: targetLineY
                    )
                }
            )
        }

        // 1. Cold compute
        let firstResult = run(data: prepared, skill: .listening, showAllDots: false, size: plotSize)
        XCTAssertEqual(firstResult.count, 4)
        XCTAssertEqual(samplerCalls, 4)
        XCTAssertEqual(resolverCalls, 1)
        let mapXAfterCold = mapXCalls
        let mapYAfterCold = mapYCalls
        XCTAssertGreaterThan(mapXAfterCold, 0)
        XCTAssertGreaterThan(mapYAfterCold, 0)

        // 2. Identical (prepared, selectedSkill, showAllActiveDots, plotSize) hits placement cache
        let repeatedResult = run(data: prepared, skill: .listening, showAllDots: false, size: plotSize)
        XCTAssertEqual(repeatedResult, firstResult)
        XCTAssertEqual(mapXCalls, mapXAfterCold)
        XCTAssertEqual(mapYCalls, mapYAfterCold)
        XCTAssertEqual(samplerCalls, 4)
        XCTAssertEqual(resolverCalls, 1)

        // 3. Skill switch at unchanged plotSize reuses cached mapped points & sampled splines
        let switchedResult = run(data: prepared, skill: .writing, showAllDots: false, size: plotSize)
        XCTAssertEqual(mapXCalls, mapXAfterCold)
        XCTAssertEqual(mapYCalls, mapYAfterCold)
        XCTAssertEqual(samplerCalls, 4)
        XCTAssertEqual(resolverCalls, 2)
        let directInputs = makeLayoutInputs(prepared: prepared, selectedSkill: .writing, plotWidth: plotSize.width, plotHeight: plotSize.height)
        let expectedSwitched = DashboardTrendLabelLayout.resolve(
            requests: directInputs.requests,
            polylines: directInputs.polylines,
            dots: directInputs.dots,
            bounds: directInputs.bounds,
            targetLineY: directInputs.targetLineY
        )
        XCTAssertEqual(switchedResult, expectedSwitched)

        // 4. Toggling showAllActiveDots at unchanged plotSize also reuses geometry cache
        _ = run(data: prepared, skill: .writing, showAllDots: true, size: plotSize)
        XCTAssertEqual(mapXCalls, mapXAfterCold)
        XCTAssertEqual(mapYCalls, mapYAfterCold)
        XCTAssertEqual(samplerCalls, 4)
        XCTAssertEqual(resolverCalls, 3)

        // 5. Resizing plotSize invalidates geometry & placement caches
        _ = run(data: prepared, skill: .writing, showAllDots: true, size: CGSize(width: 720, height: 204))
        XCTAssertGreaterThan(mapXCalls, mapXAfterCold)
        XCTAssertGreaterThan(mapYCalls, mapYAfterCold)
        XCTAssertEqual(samplerCalls, 8)
        XCTAssertEqual(resolverCalls, 4)

        // 6. Changing prepared data invalidates geometry & placement caches
        _ = run(data: preparedAlt, skill: .writing, showAllDots: true, size: CGSize(width: 720, height: 204))
        XCTAssertEqual(samplerCalls, 12)
        XCTAssertEqual(resolverCalls, 5)
    }

    func testResolveBenchmarkRecordsBeforeAndAfterSegmentCountsAndWallTime() {
        for days in [50, 100, 200, 365] {
            let prepared = makeHistoryPrepared(daysPerSkill: days)
            let inputs = makeLayoutInputs(prepared: prepared, selectedSkill: .writing, plotWidth: 760)

            let bruteStart = CFAbsoluteTimeGetCurrent()
            let brute = bruteForceResolve(
                requests: inputs.requests,
                polylines: inputs.polylines,
                dots: inputs.dots,
                bounds: inputs.bounds,
                targetLineY: inputs.targetLineY
            )
            let bruteMs = (CFAbsoluteTimeGetCurrent() - bruteStart) * 1000.0

            let optIterations = 5
            let optStart = CFAbsoluteTimeGetCurrent()
            var optPlacements: [DashboardTrendLabelPlacement] = []
            for _ in 0..<optIterations {
                optPlacements = DashboardTrendLabelLayout.resolve(
                    requests: inputs.requests,
                    polylines: inputs.polylines,
                    dots: inputs.dots,
                    bounds: inputs.bounds,
                    targetLineY: inputs.targetLineY
                )
            }
            let optMs = ((CFAbsoluteTimeGetCurrent() - optStart) / Double(optIterations)) * 1000.0
            let culledSegmentTests = countCulledSegmentTests(
                requests: inputs.requests,
                polylines: inputs.polylines,
                bounds: inputs.bounds
            )

            XCTAssertEqual(optPlacements, brute.placements)
            XCTAssertLessThan(
                culledSegmentTests,
                brute.segmentTests / 4,
                "Expected >4x segment test reduction at \(days) days/skill (brute=\(brute.segmentTests), culled=\(culledSegmentTests))"
            )
            print(String(
                format: "[TrendLabelBench] days=%3d brute_tests=%7d culled_tests=%5d brute_ms=%.3f opt_ms=%.3f",
                days,
                brute.segmentTests,
                culledSegmentTests,
                bruteMs,
                optMs
            ))
        }
    }
}
