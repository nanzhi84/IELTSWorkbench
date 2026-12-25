import AppKit
import Charts
import IELTSData
import SwiftUI

public enum DashboardChartStyle {
    static func safeClampedDouble(_ value: Double, min lower: Double, max upper: Double) -> Double {
        value.isFinite ? min(max(value, lower), upper) : lower
    }

    public static func formatOneDecimal(_ value: Double) -> String {
        guard value.isFinite else { return "0.0" }
        guard abs(value) < 1e14 else { return String(format: "%.1f", value) }
        let scaled = value * 10.0
        var rounded = scaled.rounded(.toNearestOrEven)
        if abs(scaled - rounded) == 0.5 {
            let err = (-scaled).addingProduct(value, 10.0)
            if err > 0 { rounded = scaled.rounded(.up) } else if err < 0 { rounded = scaled.rounded(.down) }
        }
        let tenths = Int(rounded)
        if tenths < 0 { return "-\((-tenths) / 10).\((-tenths) % 10)" }
        if tenths == 0 && value.sign == .minus { return "-0.0" }
        return "\(tenths / 10).\(tenths % 10)"
    }

    static func safeBarWidth(fraction: Double, containerWidth: CGFloat, minimumBarWidth: CGFloat = 16) -> CGFloat {
        guard fraction.isFinite, containerWidth.isFinite, containerWidth > 0 else { return 0 }
        let clamped = min(max(fraction, 0), 1)
        return clamped > 0 ? min(containerWidth, max(min(minimumBarWidth, containerWidth), containerWidth * CGFloat(clamped))) : 0
    }
}

public struct DashboardDailyTrendPoint: Identifiable, Equatable, Sendable {
    public let id: String
    public let skill: Skill
    public let date: Date
    public let bandScore: Double
    public let shortDateLabel: String
}

public struct DashboardTrendLabelRequest: Equatable, Sendable {
    public let skill: Skill
    public let anchor: CGPoint
    public let size: CGSize
    public let isSelected: Bool
    public let isAtTrailingEdge: Bool

    public init(skill: Skill, anchor: CGPoint, size: CGSize, isSelected: Bool, isAtTrailingEdge: Bool) {
        self.skill = skill
        self.anchor = anchor
        self.size = size
        self.isSelected = isSelected
        self.isAtTrailingEdge = isAtTrailingEdge
    }
}

public struct DashboardTrendPolyline: Equatable, Sendable {
    public let skill: Skill
    public let points: [CGPoint]
    public let isSelected: Bool

    public init(skill: Skill, points: [CGPoint], isSelected: Bool) {
        self.skill = skill
        self.points = points
        self.isSelected = isSelected
    }
}

public struct DashboardTrendLabelPlacement: Equatable, Sendable {
    public let skill: Skill
    public let rect: CGRect
    public let leaderStart: CGPoint?
    public let leaderEnd: CGPoint?
    public let needsBackdrop: Bool

    public init(skill: Skill, rect: CGRect, leaderStart: CGPoint?, leaderEnd: CGPoint?, needsBackdrop: Bool) {
        self.skill = skill
        self.rect = rect
        self.leaderStart = leaderStart
        self.leaderEnd = leaderEnd
        self.needsBackdrop = needsBackdrop
    }
}

public enum DashboardTrendLabelLayout {
    public static func sampleMonotonePolyline(_ points: [CGPoint], stepsPerSegment: Int = 8) -> [CGPoint] {
        let n = points.count
        guard n > 2, stepsPerSegment >= 1 else { return points }
        var h = [CGFloat](repeating: 0, count: n - 1)
        var d = [CGFloat](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let dx = points[i + 1].x - points[i].x
            h[i] = dx
            d[i] = abs(dx) > 1e-6 ? (points[i + 1].y - points[i].y) / dx : 0
        }
        var m = [CGFloat](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        for i in 1..<(n - 1) {
            if d[i - 1] * d[i] <= 0 || h[i - 1] <= 1e-6 || h[i] <= 1e-6 {
                m[i] = 0
            } else {
                let w1 = 2 * h[i] + h[i - 1]
                let w2 = h[i] + 2 * h[i - 1]
                m[i] = (w1 + w2) / (w1 / d[i - 1] + w2 / d[i])
            }
        }
        for i in 0..<(n - 1) {
            if abs(d[i]) <= 1e-6 {
                m[i] = 0
                m[i + 1] = 0
            } else {
                let a = m[i] / d[i]
                let b = m[i + 1] / d[i]
                let sumSq = a * a + b * b
                if sumSq > 9 {
                    let tau = 3 / sqrt(sumSq)
                    m[i] = tau * a * d[i]
                    m[i + 1] = tau * b * d[i]
                }
            }
        }
        var sampled: [CGPoint] = []
        sampled.reserveCapacity((n - 1) * stepsPerSegment + 1)
        sampled.append(points[0])
        for i in 0..<(n - 1) {
            let p0 = points[i]
            let p1 = points[i + 1]
            let dx = h[i]
            if dx <= 1e-6 {
                sampled.append(p1)
                continue
            }
            for step in 1...stepsPerSegment {
                let t = CGFloat(step) / CGFloat(stepsPerSegment)
                let t2 = t * t
                let t3 = t2 * t
                let h00 = 2 * t3 - 3 * t2 + 1
                let h10 = t3 - 2 * t2 + t
                let h01 = -2 * t3 + 3 * t2
                let h11 = t3 - t2
                let x = p0.x + dx * t
                let y = h00 * p0.y + h10 * dx * m[i] + h01 * p1.y + h11 * dx * m[i + 1]
                sampled.append(CGPoint(x: x, y: y))
            }
        }
        return sampled
    }

    public static func resolve(
        requests: [DashboardTrendLabelRequest],
        polylines: [DashboardTrendPolyline],
        dots: [CGPoint],
        bounds: CGRect,
        targetLineY: CGFloat?
    ) -> [DashboardTrendLabelPlacement] {
        guard !requests.isEmpty, bounds.width > 0, bounds.height > 0 else { return [] }

        struct IndexedPolyline {
            let polyline: DashboardTrendPolyline
            let minX: CGFloat
            let maxX: CGFloat
            let minY: CGFloat
            let maxY: CGFloat
            let isMonotonicX: Bool
        }

        var indexedPolylines: [IndexedPolyline] = []
        indexedPolylines.reserveCapacity(polylines.count)
        for poly in polylines where poly.points.count >= 2 {
            let pts = poly.points
            var minX = pts[0].x
            var maxX = pts[0].x
            var minY = pts[0].y
            var maxY = pts[0].y
            var isMonotonicX = true
            var prevX = pts[0].x
            for i in 1..<pts.count {
                let pt = pts[i]
                if pt.x < minX { minX = pt.x }
                if pt.x > maxX { maxX = pt.x }
                if pt.y < minY { minY = pt.y }
                if pt.y > maxY { maxY = pt.y }
                if !(pt.x >= prevX) { isMonotonicX = false }
                prevX = pt.x
            }
            indexedPolylines.append(IndexedPolyline(
                polyline: poly,
                minX: minX,
                maxX: maxX,
                minY: minY,
                maxY: maxY,
                isMonotonicX: isMonotonicX
            ))
        }

        let ordered = requests.sorted { lhs, rhs in
            if lhs.isSelected != rhs.isSelected { return lhs.isSelected }
            if abs(lhs.anchor.x - rhs.anchor.x) > 0.5 { return lhs.anchor.x > rhs.anchor.x }
            if abs(lhs.anchor.y - rhs.anchor.y) > 0.5 { return lhs.anchor.y < rhs.anchor.y }
            return lhs.skill.rawValue < rhs.skill.rawValue
        }
        var placedRects: [CGRect] = []
        placedRects.reserveCapacity(ordered.count)
        var placements: [DashboardTrendLabelPlacement] = []
        placements.reserveCapacity(ordered.count)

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
            candidates.reserveCapacity(36)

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

                let overflowLeft = max(0, bounds.minX - r.minX)
                let overflowRight = max(0, r.maxX - bounds.maxX)
                let overflowTop = max(0, bounds.minY - r.minY)
                let overflowBottom = max(0, r.maxY - bounds.maxY)
                let overflow = overflowLeft + overflowRight + overflowTop + overflowBottom
                if overflow > 0 {
                    score += 500_000 + overflow * 2_000
                }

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

                for entry in indexedPolylines {
                    let poly = entry.polyline
                    let hitBox = poly.isSelected ? activeBox : mutedBox
                    let queryBox = poly.isSelected ? activeNearBox : mutedBox
                    if entry.maxX < queryBox.minX || entry.minX > queryBox.maxX
                        || entry.maxY < queryBox.minY || entry.minY > queryBox.maxY
                    {
                        continue
                    }

                    let pts = poly.points
                    let segmentCount = pts.count - 1
                    var hit = false
                    var nearActive = false

                    if entry.isMonotonicX {
                        var lo = 0
                        var hi = segmentCount
                        while lo < hi {
                            let mid = lo + (hi - lo) / 2
                            if pts[mid + 1].x < queryBox.minX {
                                lo = mid + 1
                            } else {
                                hi = mid
                            }
                        }
                        let startIdx = lo

                        var lo2 = startIdx
                        var hi2 = segmentCount
                        while lo2 < hi2 {
                            let mid = lo2 + (hi2 - lo2) / 2
                            if pts[mid].x <= queryBox.maxX {
                                lo2 = mid + 1
                            } else {
                                hi2 = mid
                            }
                        }
                        let endExclusive = lo2

                        if startIdx < endExclusive {
                            for i in startIdx..<endExclusive {
                                let p0 = pts[i]
                                let p1 = pts[i + 1]
                                if segmentIntersectsRect(p0, p1, rect: hitBox) {
                                    hit = true
                                    break
                                }
                                if poly.isSelected && !nearActive && segmentIntersectsRect(p0, p1, rect: activeNearBox) {
                                    nearActive = true
                                }
                            }
                        }
                    } else {
                        for i in 0..<segmentCount {
                            let p0 = pts[i]
                            let p1 = pts[i + 1]
                            if max(p0.x, p1.x) < queryBox.minX || min(p0.x, p1.x) > queryBox.maxX
                                || max(p0.y, p1.y) < queryBox.minY || min(p0.y, p1.y) > queryBox.maxY
                            {
                                continue
                            }
                            if segmentIntersectsRect(p0, p1, rect: hitBox) {
                                hit = true
                                break
                            }
                            if poly.isSelected && !nearActive && segmentIntersectsRect(p0, p1, rect: activeNearBox) {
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
            let leader = makeLeaderSegment(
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
        return placements
    }

    private static func makeLeaderSegment(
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

    @inline(__always)
    private static func clipLiangBarskyEdge(
        _ p: CGFloat,
        _ q: CGFloat,
        t0: inout CGFloat,
        t1: inout CGFloat
    ) -> Bool {
        if abs(p) < 1e-9 {
            return q >= 0
        }
        let r = q / p
        if p < 0 {
            if r > t1 { return false }
            if r > t0 { t0 = r }
        } else {
            if r < t0 { return false }
            if r < t1 { t1 = r }
        }
        return true
    }

    private static func segmentIntersectsRect(_ a: CGPoint, _ b: CGPoint, rect: CGRect) -> Bool {
        let segMinX = min(a.x, b.x)
        let segMaxX = max(a.x, b.x)
        if segMaxX < rect.minX || segMinX > rect.maxX { return false }
        let segMinY = min(a.y, b.y)
        let segMaxY = max(a.y, b.y)
        if segMaxY < rect.minY || segMinY > rect.maxY { return false }

        let dx = b.x - a.x
        let dy = b.y - a.y
        var t0: CGFloat = 0
        var t1: CGFloat = 1
        if !clipLiangBarskyEdge(-dx, a.x - rect.minX, t0: &t0, t1: &t1) { return false }
        if !clipLiangBarskyEdge(dx, rect.maxX - a.x, t0: &t0, t1: &t1) { return false }
        if !clipLiangBarskyEdge(-dy, a.y - rect.minY, t0: &t0, t1: &t1) { return false }
        if !clipLiangBarskyEdge(dy, rect.maxY - a.y, t0: &t0, t1: &t1) { return false }
        return t0 <= t1
    }
}

public final class DashboardTrendLabelLayoutCache {
    public struct GeometryKey: Equatable {
        public let prepared: DashboardPreparedTrendData
        public let plotSize: CGSize

        public init(prepared: DashboardPreparedTrendData, plotSize: CGSize) {
            self.prepared = prepared
            self.plotSize = plotSize
        }
    }

    public struct PlacementKey: Equatable {
        public let prepared: DashboardPreparedTrendData
        public let selectedSkill: Skill
        public let showAllActiveDots: Bool
        public let plotSize: CGSize

        public init(
            prepared: DashboardPreparedTrendData,
            selectedSkill: Skill,
            showAllActiveDots: Bool,
            plotSize: CGSize
        ) {
            self.prepared = prepared
            self.selectedSkill = selectedSkill
            self.showAllActiveDots = showAllActiveDots
            self.plotSize = plotSize
        }
    }

    private struct CachedSeriesGeometry {
        let skill: Skill
        let mappedPoints: [CGPoint]
        let sampledPoints: [CGPoint]
        let lastAnchor: CGPoint
        let isAtTrailingEdge: Bool
    }

    private struct CachedGeometry {
        let key: GeometryKey
        let series: [CachedSeriesGeometry]
        let targetLineY: CGFloat?
    }

    private struct CachedPlacement {
        let key: PlacementKey
        let placements: [DashboardTrendLabelPlacement]
    }

    private var cachedGeometry: CachedGeometry?
    private var cachedPlacement: CachedPlacement?

    public init() {}

    public func placements(
        prepared: DashboardPreparedTrendData,
        selectedSkill: Skill,
        showAllActiveDots: Bool,
        plotSize: CGSize,
        positionX: (Date) -> CGFloat?,
        positionY: (Double) -> CGFloat?,
        measureLabel: (Skill, Bool) -> CGSize,
        sampler: ([CGPoint]) -> [CGPoint] = { DashboardTrendLabelLayout.sampleMonotonePolyline($0) },
        resolver: (
            [DashboardTrendLabelRequest],
            [DashboardTrendPolyline],
            [CGPoint],
            CGRect,
            CGFloat?
        ) -> [DashboardTrendLabelPlacement] = { requests, polylines, dots, bounds, targetLineY in
            DashboardTrendLabelLayout.resolve(
                requests: requests,
                polylines: polylines,
                dots: dots,
                bounds: bounds,
                targetLineY: targetLineY
            )
        }
    ) -> [DashboardTrendLabelPlacement] {
        guard plotSize.width.isFinite, plotSize.height.isFinite, plotSize.width > 0, plotSize.height > 0 else {
            return []
        }

        let placementKey = PlacementKey(
            prepared: prepared,
            selectedSkill: selectedSkill,
            showAllActiveDots: showAllActiveDots,
            plotSize: plotSize
        )
        if let cachedPlacement, cachedPlacement.key == placementKey {
            return cachedPlacement.placements
        }

        let geometryKey = GeometryKey(prepared: prepared, plotSize: plotSize)
        let geometry: CachedGeometry
        if let cachedGeometry, cachedGeometry.key == geometryKey {
            geometry = cachedGeometry
        } else {
            var series: [CachedSeriesGeometry] = []
            series.reserveCapacity(Skill.allCases.count)
            for skill in Skill.allCases {
                guard let skillPoints = prepared.pointsBySkill[skill], !skillPoints.isEmpty else { continue }
                let mapped: [CGPoint] = skillPoints.compactMap { point in
                    guard let px = positionX(point.date), let py = positionY(point.bandScore) else {
                        return nil
                    }
                    return CGPoint(x: px, y: py)
                }
                guard let lastAnchor = mapped.last, let lastPoint = prepared.lastPointBySkill[skill] else { continue }
                let sampled = mapped.count >= 2 ? sampler(mapped) : []
                let isTrailing = prepared.latestDate.map { $0 == lastPoint.date } ?? true
                series.append(CachedSeriesGeometry(
                    skill: skill,
                    mappedPoints: mapped,
                    sampledPoints: sampled,
                    lastAnchor: lastAnchor,
                    isAtTrailingEdge: isTrailing
                ))
            }
            let computed = CachedGeometry(
                key: geometryKey,
                series: series,
                targetLineY: positionY(prepared.clampedTargetBand)
            )
            self.cachedGeometry = computed
            geometry = computed
        }

        var polylines: [DashboardTrendPolyline] = []
        polylines.reserveCapacity(geometry.series.count)
        var dots: [CGPoint] = []
        var requests: [DashboardTrendLabelRequest] = []
        requests.reserveCapacity(geometry.series.count)

        for entry in geometry.series {
            let isSelected = entry.skill == selectedSkill
            if !entry.sampledPoints.isEmpty {
                polylines.append(DashboardTrendPolyline(
                    skill: entry.skill,
                    points: entry.sampledPoints,
                    isSelected: isSelected
                ))
            }
            if isSelected && showAllActiveDots {
                dots.append(contentsOf: entry.mappedPoints)
            } else {
                dots.append(entry.lastAnchor)
            }
            requests.append(DashboardTrendLabelRequest(
                skill: entry.skill,
                anchor: entry.lastAnchor,
                size: measureLabel(entry.skill, isSelected),
                isSelected: isSelected,
                isAtTrailingEdge: entry.isAtTrailingEdge
            ))
        }

        let bounds = CGRect(x: 4, y: 0, width: max(0, plotSize.width - 4), height: max(0, plotSize.height - 2))
        let resolved = resolver(requests, polylines, dots, bounds, geometry.targetLineY)
        self.cachedPlacement = CachedPlacement(key: placementKey, placements: resolved)
        return resolved
    }
}

public struct DashboardPreparedTrendData: Equatable, Sendable {
    public let dailyPoints: [DashboardDailyTrendPoint]
    public let pointsBySkill: [Skill: [DashboardDailyTrendPoint]]
    public let mutedPointsBySkill: [Skill: [DashboardDailyTrendPoint]]
    public let singlePointSkills: Set<Skill>
    public let lastPointBySkill: [Skill: DashboardDailyTrendPoint]
    public let uniqueDates: [Date]
    public let pointCountByDate: [Date: Int]
    public let latestDate: Date?
    public let xAxisTickDates: [Date]
    public let shortDateByTick: [Date: String]
    public let singleDateDomain: ClosedRange<Date>?
    public let yAxisScale: TrendYAxisScale
    public let clampedTargetBand: Double

    public static let emptyYScale = BandCalculator.trendYAxisScale(for: [])

    public init(trendPoints: [SkillTrendPoint], targetBand: Double) {
        let calendar = Calendar.current
        var grouped: [String: (skill: Skill, date: Date, sum: Double, count: Int)] = [:]
        var dayCache: [String: Date] = [:]
        var dateLabels: [Date: String] = [:]
        for point in trendPoints where point.bandScore.isFinite {
            let day = dayCache[point.practicedDate] ?? {
                let d = calendar.startOfDay(for: point.date)
                dayCache[point.practicedDate] = d
                return d
            }()
            let key = "\(point.skill.rawValue)|\(point.practicedDate)"
            let prev = grouped[key]
            grouped[key] = (point.skill, day, (prev?.sum ?? 0) + min(max(point.bandScore, 0), 9), (prev?.count ?? 0) + 1)
        }
        func shortLabel(for date: Date) -> String {
            if let cached = dateLabels[date] { return cached }
            let c = calendar.dateComponents([.month, .day], from: date)
            let m = max(1, min(99, c.month ?? 1))
            let d = max(1, min(99, c.day ?? 1))
            let label = "\(m < 10 ? "0" : "")\(m)/\(d < 10 ? "0" : "")\(d)"
            dateLabels[date] = label
            return label
        }
        let points = grouped.compactMap { key, e -> DashboardDailyTrendPoint? in
            let avg = e.sum / Double(e.count)
            guard e.count > 0, avg.isFinite else { return nil }
            return .init(id: key, skill: e.skill, date: e.date, bandScore: avg, shortDateLabel: shortLabel(for: e.date))
        }
        .sorted { $0.date != $1.date ? $0.date < $1.date : $0.skill.rawValue < $1.skill.rawValue }
        var bySkill: [Skill: [DashboardDailyTrendPoint]] = [:]
        var lastBySkill: [Skill: DashboardDailyTrendPoint] = [:]
        var mutedBySkill = Dictionary(uniqueKeysWithValues: Skill.allCases.map { ($0, [DashboardDailyTrendPoint]()) })
        var uniqueDatesList: [Date] = []
        var countByDate: [Date: Int] = [:]
        for p in points {
            bySkill[p.skill, default: []].append(p)
            lastBySkill[p.skill] = p
            countByDate[p.date, default: 0] += 1
            if uniqueDatesList.last != p.date { uniqueDatesList.append(p.date) }
            for skill in Skill.allCases where skill != p.skill { mutedBySkill[skill, default: []].append(p) }
        }
        let tickDates: [Date] = uniqueDatesList.count <= 5 ? uniqueDatesList : (0..<5).reduce(into: []) { acc, idx in
            let i = min(max(Int((Double(idx) * Double(uniqueDatesList.count - 1) / 4.0).rounded()), 0), uniqueDatesList.count - 1)
            if acc.last != uniqueDatesList[i] { acc.append(uniqueDatesList[i]) }
        }
        (dailyPoints, pointsBySkill, mutedPointsBySkill, lastPointBySkill, uniqueDates, pointCountByDate, latestDate, xAxisTickDates) = (
            points, bySkill, mutedBySkill, lastBySkill, uniqueDatesList, countByDate, uniqueDatesList.last, tickDates
        )
        singlePointSkills = Set(bySkill.compactMap { $0.value.count == 1 ? $0.key : nil })
        shortDateByTick = Dictionary(uniqueKeysWithValues: uniqueDatesList.map { ($0, shortLabel(for: $0)) })
        singleDateDomain = (uniqueDatesList.count == 1 ? uniqueDatesList.first : nil).map { only in
            let lo = calendar.date(byAdding: .day, value: -1, to: only) ?? only.addingTimeInterval(-86_400)
            let hi = calendar.date(byAdding: .day, value: 1, to: only) ?? only.addingTimeInterval(86_400)
            return lo...hi
        }
        yAxisScale = BandCalculator.trendYAxisScale(for: points.map(\.bandScore) + (targetBand.isFinite ? [targetBand] : []))
        clampedTargetBand = DashboardChartStyle.safeClampedDouble(targetBand, min: 0.0, max: 9.0)
    }

    public func visibleXAxisTickDates(plotSpanWidth: CGFloat, minSpacing: CGFloat = 64, maxTicks: Int = 5) -> [Date] {
        guard maxTicks >= 1 else { return [] }
        guard uniqueDates.count > 1 else { return uniqueDates }
        guard let first = uniqueDates.first, let last = uniqueDates.last else { return [] }
        guard plotSpanWidth.isFinite, plotSpanWidth > 0, minSpacing.isFinite, minSpacing > 0 else {
            return maxTicks == 1 ? [last] : [first, last]
        }
        let totalSpan = last.timeIntervalSince(first)
        guard totalSpan > 0 else { return [first] }
        if plotSpanWidth < minSpacing || maxTicks == 1 { return [last] }
        func xPos(_ date: Date) -> CGFloat { CGFloat(date.timeIntervalSince(first) / totalSpan) * plotSpanWidth }
        let maxFit = min(maxTicks, Int(floor(plotSpanWidth / minSpacing)) + 1)
        let interiorBudget = max(0, maxFit - 2)
        if interiorBudget == 0 || uniqueDates.count <= 2 { return [first, last] }
        var chosen: [Date] = [first, last]
        var chosenX: [CGFloat] = [0, plotSpanWidth]
        let interior = Array(uniqueDates[1..<(uniqueDates.count - 1)])
        var used = Set<Int>()
        for slot in 1...interiorBudget {
            let targetX = plotSpanWidth * CGFloat(slot) / CGFloat(interiorBudget + 1)
            var bestIdx: Int?
            var bestDist = CGFloat.greatestFiniteMagnitude
            var bestCount = -1
            var bestClearance = -CGFloat.greatestFiniteMagnitude
            for (idx, date) in interior.enumerated() where !used.contains(idx) {
                let x = xPos(date)
                var clearance = CGFloat.greatestFiniteMagnitude
                for cx in chosenX { clearance = min(clearance, abs(x - cx)) }
                guard clearance >= minSpacing else { continue }
                let dist = abs(x - targetX)
                let count = pointCountByDate[date] ?? 0
                let isBetter: Bool
                if bestIdx == nil || dist + 0.5 < bestDist {
                    isBetter = true
                } else if abs(dist - bestDist) <= 0.5 {
                    isBetter = count != bestCount ? count > bestCount : clearance > bestClearance
                } else {
                    isBetter = false
                }
                if isBetter {
                    bestIdx = idx
                    bestDist = dist
                    bestCount = count
                    bestClearance = clearance
                }
            }
            if let idx = bestIdx {
                used.insert(idx)
                chosen.append(interior[idx])
                chosenX.append(xPos(interior[idx]))
            }
        }
        return chosen.sorted()
    }

    public func visibleYAxisTicks(plotHeight: CGFloat, minSpacing: CGFloat = 24) -> [Double] {
        let ticks = yAxisScale.ticks
        guard ticks.count > 2, plotHeight.isFinite, plotHeight > 0, minSpacing.isFinite, minSpacing > 0 else { return ticks }
        let span = yAxisScale.upper - yAxisScale.lower
        guard span > 0 else { return ticks }
        func yPos(_ value: Double) -> CGFloat { CGFloat((yAxisScale.upper - value) / span) * plotHeight }
        let spacingPerHalfBand = CGFloat(0.5 / span) * plotHeight
        if spacingPerHalfBand >= minSpacing { return ticks }
        let step = max(2, Int(ceil(minSpacing / max(spacingPerHalfBand, 0.001))))
        var kept: [Double] = step == 2
            ? ticks.filter { abs($0 - $0.rounded()) < 0.001 }
            : ticks.enumerated().compactMap { $0.offset % step == 0 ? $0.element : nil }
        let targetTick = ticks.first { abs($0 - clampedTargetBand) < 0.001 }
        if let targetTick {
            let ty = yPos(targetTick)
            kept.removeAll { abs(yPos($0) - ty) < minSpacing && abs($0 - targetTick) >= 0.001 }
            if !kept.contains(where: { abs($0 - targetTick) < 0.001 }) { kept.append(targetTick) }
        }
        if let first = ticks.first, !kept.contains(where: { abs(yPos($0) - yPos(first)) < minSpacing }) {
            kept.append(first)
        }
        if let last = ticks.last, !kept.contains(where: { abs(yPos($0) - yPos(last)) < minSpacing }) {
            kept.append(last)
        }
        kept.sort()
        var filtered: [Double] = []
        for tick in kept {
            if let prev = filtered.last, abs(yPos(tick) - yPos(prev)) < minSpacing {
                if let targetTick, abs(tick - targetTick) < 0.001 { filtered[filtered.count - 1] = tick }
                continue
            }
            filtered.append(tick)
        }
        return filtered
    }

    func activePoints(for skill: Skill) -> [DashboardDailyTrendPoint] { pointsBySkill[skill] ?? [] }
    func mutedPoints(for skill: Skill) -> [DashboardDailyTrendPoint] { mutedPointsBySkill[skill] ?? [] }

    func nearestPoint(to date: Date, preferredSkill: Skill) -> DashboardDailyTrendPoint? {
        let pool = activePoints(for: preferredSkill)
        let candidates = pool.isEmpty ? dailyPoints : pool
        guard !candidates.isEmpty else { return nil }
        let target = date.timeIntervalSinceReferenceDate
        let lo = candidates.partitionPoint { $0.date.timeIntervalSinceReferenceDate >= target }
        if lo == 0 { return candidates[0] }
        if lo >= candidates.count { return candidates[candidates.count - 1] }
        let (prev, next) = (candidates[lo - 1], candidates[lo])
        return abs(next.date.timeIntervalSinceReferenceDate - target)
            < abs(prev.date.timeIntervalSinceReferenceDate - target) ? next : prev
    }
}

struct DashboardPreparedBarRow: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let fullLabel: String
    let fraction: Double
    let valueText: String
    let isTopItem: Bool
}

struct DashboardPreparedBarChart: Equatable, Sendable {
    let rows: [DashboardPreparedBarRow]
    let hasData: Bool
    let labelWidth: CGFloat
    let valueWidth: CGFloat

    private typealias BarInput = (id: String, label: String, fullLabel: String, value: Double?)

    private static func build(
        _ items: [BarInput], isPercent: Bool, hasData: Bool, labelWidth: CGFloat, valueWidth: CGFloat
    ) -> DashboardPreparedBarChart {
        let maxBound: Double = isPercent ? 100 : 9
        var topIdx: Int?
        var bestRaw = -Double.infinity
        var scaleMax = 0.0
        for (idx, item) in items.enumerated() {
            guard let v = item.value, v.isFinite else { continue }
            if topIdx == nil || v > bestRaw {
                topIdx = idx
                bestRaw = v
            }
            scaleMax = max(scaleMax, DashboardChartStyle.safeClampedDouble(v, min: 0, max: maxBound))
        }
        var rows: [DashboardPreparedBarRow] = []
        rows.reserveCapacity(items.count)
        for (idx, item) in items.enumerated() {
            let safe = item.value.flatMap { $0.isFinite ? DashboardChartStyle.safeClampedDouble($0, min: 0, max: maxBound) : nil }
            let clamped = safe ?? 0
            let text = safe.map { isPercent ? "\(Int($0.rounded()))%" : DashboardChartStyle.formatOneDecimal($0) } ?? ""
            rows.append(DashboardPreparedBarRow(
                id: item.id, label: item.label, fullLabel: item.fullLabel,
                fraction: scaleMax > 0 ? (clamped / scaleMax) : 0,
                valueText: text, isTopItem: idx == topIdx && clamped > 0
            ))
        }
        return .init(rows: rows, hasData: hasData, labelWidth: labelWidth, valueWidth: valueWidth)
    }

    static func fromErrorStats(skill: Skill, stats: [ErrorTypeStat]) -> DashboardPreparedBarChart {
        let items: [BarInput] = stats.prefix(4).map { s in
            let label = (skill == .reading ? ReadingErrorType(rawValue: s.errorType)?.shortName : nil)
                ?? (skill == .listening ? ListeningErrorType(rawValue: s.errorType)?.shortName : nil)
                ?? (!s.shortName.isEmpty ? s.shortName : (s.displayName.isEmpty ? s.errorType : s.displayName))
            let full = !s.displayName.isEmpty ? s.displayName : label
            return (s.id, label, full, s.percentage)
        }
        return build(items, isPercent: true, hasData: !items.isEmpty, labelWidth: 112, valueWidth: 40)
    }

    static func fromPartAccuracies(_ stats: [PartAccuracyStat]) -> DashboardPreparedBarChart {
        let sorted = stats.sorted { $0.part < $1.part }
        return build(
            sorted.map { ("\($0.id)", $0.label, $0.label, $0.totalCount > 0 ? Optional($0.accuracyPercent) : nil) },
            isPercent: true, hasData: sorted.contains { $0.totalCount > 0 }, labelWidth: 40, valueWidth: 40
        )
    }

    static func fromCriteria(items: [CriteriaScoreItem], hasData: Bool) -> DashboardPreparedBarChart {
        build(
            items.map { ($0.id, $0.label, $0.label, $0.score) }, isPercent: false,
            hasData: hasData && !items.isEmpty, labelWidth: 40, valueWidth: 36
        )
    }

    static func fromWritingTasks(_ stats: [WritingTaskAverageStat]) -> DashboardPreparedBarChart {
        let ordered = stats.sorted { $0.taskType != $1.taskType && $0.taskType == .task1 }
        return build(
            ordered.map { ($0.id, $0.label, $0.label, $0.count > 0 ? $0.averageBand : nil) },
            isPercent: false, hasData: ordered.contains { $0.count > 0 }, labelWidth: 56, valueWidth: 36
        )
    }

    static func fromRecentSpeaking(_ points: [SpeakingScorePoint]) -> DashboardPreparedBarChart {
        let items = points.suffix(5).map { ("\($0.id)", $0.shortDateLabel, $0.shortDateLabel, Optional($0.bandOverall)) }
        return build(items, isPercent: false, hasData: !items.isEmpty, labelWidth: 48, valueWidth: 36)
    }
}

public struct DashboardPreparedModel: Equatable, Sendable {
    let trend: DashboardPreparedTrendData
    let listeningErrors, listeningParts, readingErrors, readingPassages: DashboardPreparedBarChart
    let writingCriteria, writingTasks, speakingCriteria, recentSpeaking: DashboardPreparedBarChart

    public init(snapshot: DashboardSnapshot) {
        let d = snapshot.diagnostics
        self.trend = DashboardPreparedTrendData(trendPoints: snapshot.trendPoints, targetBand: snapshot.config.currentMinTarget)
        self.listeningErrors = .fromErrorStats(skill: .listening, stats: d.listeningErrors)
        self.listeningParts = .fromPartAccuracies(d.listeningParts)
        self.readingErrors = .fromErrorStats(skill: .reading, stats: d.readingErrors)
        self.readingPassages = .fromPartAccuracies(d.readingPassages)
        self.writingCriteria = .fromCriteria(items: d.writingCriteria.items, hasData: d.writingCriteria.hasData)
        self.writingTasks = .fromWritingTasks(d.writingTasks)
        self.speakingCriteria = .fromCriteria(items: d.speakingCriteria.items, hasData: d.speakingCriteria.hasData)
        self.recentSpeaking = .fromRecentSpeaking(d.recentSpeaking)
    }
}

@MainActor
private final class TrendChartHoverState: ObservableObject {
    @Published private(set) var hoveredPoint: DashboardDailyTrendPoint?
    func setHoveredPoint(_ next: DashboardDailyTrendPoint?) { if hoveredPoint != next { hoveredPoint = next } }
}

struct DashboardTrendChartView: View, Equatable {
    let prepared: DashboardPreparedTrendData
    let selectedSkill: Skill
    var onStartPractice: (() -> Void)? = nil
    @State private var hoverBox = UnobservedBox(TrendChartHoverState())

    static func == (lhs: DashboardTrendChartView, rhs: DashboardTrendChartView) -> Bool {
        lhs.prepared == rhs.prepared && lhs.selectedSkill == rhs.selectedSkill
    }

    private var scopeSubtitle: String {
        if prepared.dailyPoints.isEmpty { return "" }
        if prepared.activePoints(for: selectedSkill).isEmpty {
            return "\(selectedSkill.displayName)待测"
        }
        return selectedSkill.displayName
    }

    var body: some View {
        let hoverState = hoverBox.value
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                Text("趋势").font(DS.Font.title).foregroundStyle(DS.Color.ink).fixedSize()
                if !scopeSubtitle.isEmpty {
                    Text(scopeSubtitle)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: DS.Space.s3)
                TrendHoverReadoutLeaf(hoverState: hoverState, targetBand: prepared.clampedTargetBand)
            }
            if prepared.dailyPoints.isEmpty {
                ZStack {
                    Chart { trendTargetRuleMark(band: prepared.clampedTargetBand) }
                        .chartYScale(domain: DashboardPreparedTrendData.emptyYScale.domain)
                        .chartXAxis(.hidden)
                        .trendBandYAxis(ticks: DashboardPreparedTrendData.emptyYScale.ticks, clampedTarget: prepared.clampedTargetBand)
                    DSEmptyState(
                        "暂无分数走势",
                        detail: "完成首套练习并存入后将自动绘制四科走势",
                        actionTitle: onStartPractice != nil ? "开始刷题" : nil,
                        layout: .compact,
                        action: onStartPractice
                    )
                    .obsControlId("dashboard_trend_start_practice")
                    .obsEntityContext(["source": "trend_empty_state", "skill": selectedSkill.rawValue])
                }
                .frame(height: 240)
            } else {
                GeometryReader { geo in
                    let chartWidth = geo.size.width.isFinite ? geo.size.width.rounded() : 0
                    DashboardStaticTrendChartCanvas(prepared: prepared, selectedSkill: selectedSkill, chartWidth: chartWidth)
                        .equatable()
                        .chartOverlay { proxy in
                            TrendHoverScrubOverlay(proxy: proxy, prepared: prepared, selectedSkill: selectedSkill, hoverState: hoverState)
                        }
                }
                .frame(height: DashboardStaticTrendChartCanvas.chartHeight)
            }
        }
        .onChange(of: selectedSkill) { _, _ in hoverState.setHoveredPoint(nil) }
        .onChange(of: prepared) { _, _ in hoverState.setHoveredPoint(nil) }
    }
}

private struct TrendHoverReadoutLeaf: View {
    @ObservedObject var hoverState: TrendChartHoverState
    let targetBand: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var restingTargetLabel: String {
        "虚线为底线 \(DashboardChartStyle.formatOneDecimal(targetBand))"
    }

    private var hoveredReadout: String? {
        guard let point = hoverState.hoveredPoint else { return nil }
        let bandText = DashboardChartStyle.formatOneDecimal(point.bandScore)
        let delta = point.bandScore - targetBand
        let gapText: String
        if delta + 1e-9 >= 0 {
            gapText = delta > 0.05 ? "+\(DashboardChartStyle.formatOneDecimal(delta))" : "已达底线"
        } else {
            gapText = "-\(DashboardChartStyle.formatOneDecimal(abs(delta)))"
        }
        return "\(point.shortDateLabel)  \(point.skill.displayName) \(bandText)（\(gapText)）"
    }

    var body: some View {
        let isHovering = hoveredReadout != nil
        ZStack(alignment: .trailing) {
            Text("00/00  听力 0.0（已达底线）")
                .font(DS.Font.bodyTabular)
                .lineLimit(1)
                .hidden()
            Text(restingTargetLabel)
                .font(DS.Font.bodyTabular)
                .foregroundStyle(DS.Color.inkSecondary)
                .lineLimit(1)
                .opacity(isHovering ? 0 : 1)
            if let hoveredReadout {
                Text(hoveredReadout)
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.ink)
                    .lineLimit(1)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: isHovering)
        .fixedSize()
    }
}

private struct TrendHoverDotLeaf: View {
    let proxy: ChartProxy
    let plotRect: CGRect
    @ObservedObject var hoverState: TrendChartHoverState

    var body: some View {
        if let point = hoverState.hoveredPoint,
           let px = proxy.position(forX: point.date), let py = proxy.position(forY: point.bandScore)
        {
            ZStack(alignment: .topLeading) {
                if plotRect.height > 0 {
                    Rectangle()
                        .fill(DS.Color.hairline)
                        .frame(width: 1, height: plotRect.height)
                        .position(x: plotRect.minX + px, y: plotRect.midY)
                }
                ZStack {
                    Circle().fill(DS.Color.canvas).frame(width: 11, height: 11)
                    Circle().fill(DS.Color.accent).frame(width: DS.Space.s2, height: DS.Space.s2)
                }
                .position(x: plotRect.minX + px, y: plotRect.minY + py)
            }
            .allowsHitTesting(false)
        }
    }
}

private struct TrendHoverScrubOverlay: View {
    let proxy: ChartProxy
    let prepared: DashboardPreparedTrendData
    let selectedSkill: Skill
    let hoverState: TrendChartHoverState

    var body: some View {
        GeometryReader { geo in
            let plotRect = proxy.plotFrame.map { geo[$0] } ?? .zero
            ZStack(alignment: .topLeading) {
                TrendHoverDotLeaf(proxy: proxy, plotRect: plotRect, hoverState: hoverState)
                Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        guard plotRect.width > 0, let date: Date = proxy.value(atX: loc.x - plotRect.origin.x) else { return }
                        hoverState.setHoveredPoint(prepared.nearestPoint(to: date, preferredSkill: selectedSkill))
                    case .ended:
                        hoverState.setHoveredPoint(nil)
                    }
                }
            }
        }
    }
}

@ChartContentBuilder
private func trendTargetRuleMark(band: Double) -> some ChartContent {
    RuleMark(y: .value("目标", band)).foregroundStyle(DS.Color.hairline).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
}

private extension View {
    func trendBandYAxis(ticks: [Double], clampedTarget: Double) -> some View {
        chartYAxis {
            AxisMarks(position: .leading, values: ticks) { value in
                AxisValueLabel {
                    if let tick = value.as(Double.self) {
                        let isTarget = abs(tick - clampedTarget) < 0.001
                        Text(DashboardChartStyle.formatOneDecimal(tick))
                            .font(isTarget ? DS.Font.bodyStrongTabular : DS.Font.bodyTabular)
                            .foregroundStyle(isTarget ? DS.Color.ink : DS.Color.inkSecondary)
                    }
                }
            }
        }
    }
}

@MainActor
private enum TrendLabelMetricsCache {
    private static var sizes: [String: CGSize] = [:]

    static func size(for skill: Skill, isSelected: Bool) -> CGSize {
        let key = "\(skill.rawValue)|\(isSelected ? 1 : 0)"
        if let cached = sizes[key] { return cached }
        let font = isSelected ? DS.Font.nsBodyStrong : DS.Font.nsBody
        let rect = (skill.displayName as NSString).boundingRect(
            with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let measured = CGSize(width: ceil(rect.width) + 2, height: max(ceil(rect.height), DS.Font.lh20))
        sizes[key] = measured
        return measured
    }
}

private struct TrendSeriesLabelsOverlay: View {
    let proxy: ChartProxy
    let prepared: DashboardPreparedTrendData
    let selectedSkill: Skill
    let showAllActiveDots: Bool
    @StateObject private var layoutCacheBox = UnobservedBox(DashboardTrendLabelLayoutCache())

    var body: some View {
        GeometryReader { geo in
            let plotRect = proxy.plotFrame.map { geo[$0] } ?? .zero
            if plotRect.width > 0 && plotRect.height > 0 {
                let placements = computePlacements(plotRect: plotRect)
                ZStack(alignment: .topLeading) {
                    ForEach(placements.reversed(), id: \.skill) { placement in
                        if let start = placement.leaderStart, let end = placement.leaderEnd {
                            let isSelected = placement.skill == selectedSkill
                            Path { path in
                                path.move(to: CGPoint(x: plotRect.minX + start.x, y: plotRect.minY + start.y))
                                path.addLine(to: CGPoint(x: plotRect.minX + end.x, y: plotRect.minY + end.y))
                            }
                            .stroke(
                                isSelected ? DS.Color.accent : DS.Color.chartMuted,
                                style: StrokeStyle(lineWidth: 1, lineCap: .round)
                            )
                        }
                    }
                    ForEach(placements.reversed(), id: \.skill) { placement in
                        let isSelected = placement.skill == selectedSkill
                        let label = Text(placement.skill.displayName)
                            .font(isSelected ? DS.Font.bodyStrong : DS.Font.body)
                            .foregroundStyle(isSelected ? DS.Color.accent : DS.Color.inkSecondary)
                            .fixedSize()
                        if placement.needsBackdrop {
                            label
                                .padding(.horizontal, DS.Space.s1)
                                .background(Capsule().fill(DS.Color.canvas))
                                .position(x: plotRect.minX + placement.rect.midX, y: plotRect.minY + placement.rect.midY)
                        } else {
                            label
                                .position(x: plotRect.minX + placement.rect.midX, y: plotRect.minY + placement.rect.midY)
                        }
                    }
                }
            }
        }
    }

    private func computePlacements(plotRect: CGRect) -> [DashboardTrendLabelPlacement] {
        layoutCacheBox.value.placements(
            prepared: prepared,
            selectedSkill: selectedSkill,
            showAllActiveDots: showAllActiveDots,
            plotSize: plotRect.size,
            positionX: { proxy.position(forX: $0) },
            positionY: { proxy.position(forY: $0) },
            measureLabel: { TrendLabelMetricsCache.size(for: $0, isSelected: $1) }
        )
    }
}

private struct DashboardStaticTrendChartCanvas: View, Equatable {
    static let chartHeight: CGFloat = 240
    private static let xStartPadding: CGFloat = 28
    private static let xEndPadding: CGFloat = 52
    private static let yAxisReservedWidth: CGFloat = 40
    private static let estimatedPlotHeight: CGFloat = 200
    private static let maxInlineActiveDots = 20

    let prepared: DashboardPreparedTrendData
    let selectedSkill: Skill
    let chartWidth: CGFloat

    private var visibleXTicks: [Date] {
        let spanWidth = max(0, chartWidth - Self.yAxisReservedWidth - Self.xStartPadding - Self.xEndPadding)
        return prepared.visibleXAxisTickDates(plotSpanWidth: spanWidth)
    }

    private var visibleYTicks: [Double] {
        prepared.visibleYAxisTicks(plotHeight: Self.estimatedPlotHeight)
    }

    var body: some View {
        let activePoints = prepared.activePoints(for: selectedSkill)
        let showAllActiveDots = activePoints.count <= Self.maxInlineActiveDots
        let activeDotPoints = showAllActiveDots ? activePoints : (activePoints.last.map { [$0] } ?? [])
        let activeLastId = activePoints.last?.id
        let mutedLastPoints = Skill.allCases.compactMap { skill -> DashboardDailyTrendPoint? in
            skill == selectedSkill ? nil : prepared.lastPointBySkill[skill]
        }

        let baseChart = Chart {
            trendTargetRuleMark(band: prepared.clampedTargetBand)
            ForEach(Skill.allCases) { skill in
                if skill != selectedSkill, let points = prepared.pointsBySkill[skill], points.count >= 2 {
                    ForEach(points) { point in
                        LineMark(
                            x: .value("日期", point.date),
                            y: .value("分数", point.bandScore),
                            series: .value("科目", point.skill.rawValue)
                        )
                        .foregroundStyle(DS.Color.chartMuted)
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    }
                }
            }
            if activePoints.count >= 2 {
                ForEach(activePoints) { point in
                    LineMark(
                        x: .value("日期", point.date),
                        y: .value("分数", point.bandScore),
                        series: .value("科目", "\(point.skill.rawValue)_halo")
                    )
                    .foregroundStyle(DS.Color.canvas)
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                }
            }
            ForEach(mutedLastPoints) { point in
                PointMark(x: .value("日期", point.date), y: .value("分数", point.bandScore))
                    .symbol {
                        ZStack {
                            Circle().fill(DS.Color.canvas).frame(width: 7, height: 7)
                            Circle().fill(DS.Color.chartMuted).frame(width: 5, height: 5)
                        }
                    }
            }
            if activePoints.count >= 2 {
                ForEach(activePoints) { point in
                    LineMark(
                        x: .value("日期", point.date),
                        y: .value("分数", point.bandScore),
                        series: .value("科目", point.skill.rawValue)
                    )
                    .foregroundStyle(DS.Color.accent)
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            ForEach(activeDotPoints) { point in
                let isSingle = prepared.singlePointSkills.contains(point.skill)
                let diameter: CGFloat = isSingle ? 7 : (point.id == activeLastId ? 6.5 : 5.5)
                PointMark(x: .value("日期", point.date), y: .value("分数", point.bandScore))
                    .symbol {
                        ZStack {
                            Circle().fill(DS.Color.canvas).frame(width: diameter + 3, height: diameter + 3)
                            Circle().fill(DS.Color.accent).frame(width: diameter, height: diameter)
                        }
                    }
            }
        }
        .chartLegend(.hidden)
        .chartYScale(domain: prepared.yAxisScale.domain)
        .trendBandYAxis(ticks: visibleYTicks, clampedTarget: prepared.clampedTargetBand)
        .chartXAxis {
            AxisMarks(values: visibleXTicks) { value in
                AxisValueLabel(anchor: .top) {
                    if let date = value.as(Date.self), let label = prepared.shortDateByTick[date] {
                        Text(label).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                            .fixedSize().padding(.top, DS.Space.s1)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            TrendSeriesLabelsOverlay(
                proxy: proxy,
                prepared: prepared,
                selectedSkill: selectedSkill,
                showAllActiveDots: showAllActiveDots
            )
            .allowsHitTesting(false)
        }
        if let domain = prepared.singleDateDomain {
            baseChart.chartXScale(domain: domain, range: .plotDimension(startPadding: Self.xStartPadding, endPadding: Self.xEndPadding))
        } else {
            baseChart.chartXScale(range: .plotDimension(startPadding: Self.xStartPadding, endPadding: Self.xEndPadding))
        }
    }
}

private struct DashboardHorizontalBarRow: View {
    let row: DashboardPreparedBarRow
    let labelWidth: CGFloat
    let valueWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tooltipText: String {
        let value = row.valueText.isEmpty ? "暂无数据" : row.valueText
        return row.isTopItem ? "\(row.fullLabel)：\(value)（当前最高）" : "\(row.fullLabel)：\(value)"
    }

    var body: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            Text(row.label).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1).truncationMode(.tail)
                .frame(width: labelWidth, alignment: .leading)
            GeometryReader { geo in
                let barWidth = DashboardChartStyle.safeBarWidth(fraction: row.fraction, containerWidth: geo.size.width)
                if barWidth > 0 {
                    RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
                        .fill(row.isTopItem ? DS.Color.accent : DS.Color.chartMuted)
                        .frame(width: barWidth, height: DS.Space.s4)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: row.fraction)
                }
            }
            .frame(height: DS.Space.s4)
            Text(row.valueText.isEmpty ? "—" : row.valueText)
                .font(DS.Font.bodyTabular)
                .foregroundStyle(DS.Color.inkSecondary)
                .frame(width: valueWidth, alignment: .trailing)
        }
        .help(tooltipText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tooltipText)
    }
}

struct DashboardPreparedBarChartView: View, Equatable {
    let title: String
    let model: DashboardPreparedBarChart
    let scopeSkill: Skill
    var emptyDetail: String = ""

    static func == (lhs: DashboardPreparedBarChartView, rhs: DashboardPreparedBarChartView) -> Bool {
        lhs.title == rhs.title && lhs.model == rhs.model && lhs.scopeSkill == rhs.scopeSkill && lhs.emptyDetail == rhs.emptyDetail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            Text(title).font(DS.Font.title).foregroundStyle(DS.Color.ink)
            if !model.hasData {
                DSEmptyState("暂无数据", detail: emptyDetail.isEmpty ? nil : emptyDetail, layout: .compact)
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s4) {
                    ForEach(model.rows) { row in
                        DashboardHorizontalBarRow(row: row, labelWidth: model.labelWidth, valueWidth: model.valueWidth)
                    }
                }
            }
        }
    }
}
