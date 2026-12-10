import CoreGraphics
import Foundation

internal struct DesktopMenuSafeAimTriangle: Equatable, Sendable {
    var levelIndex: Int
    var parentRowId: String
    var anchorPoint: CGPoint
    var parentMenuFrame: CGRect
    var submenuFrame: CGRect
    var opensRight: Bool

    var submenuNearX: CGFloat { opensRight ? submenuFrame.minX : submenuFrame.maxX }
    var nearTopCorner: CGPoint { CGPoint(x: submenuNearX, y: submenuFrame.maxY + 4) }
    var nearBottomCorner: CGPoint { CGPoint(x: submenuNearX, y: submenuFrame.minY - 4) }

    func contains(_ point: CGPoint) -> Bool {
        DesktopMenuSafeAimGeometry.pointInTriangle(point, anchorPoint, nearTopCorner, nearBottomCorner)
    }

    func isMovingTowardSubmenu(_ point: CGPoint) -> Bool {
        opensRight ? (point.x >= anchorPoint.x - 0.5) : (point.x <= anchorPoint.x + 0.5)
    }

    func reanchored(to newPoint: CGPoint) -> Self {
        Self(
            levelIndex: levelIndex, parentRowId: parentRowId, anchorPoint: newPoint,
            parentMenuFrame: parentMenuFrame, submenuFrame: submenuFrame, opensRight: opensRight
        )
    }
}

internal enum DesktopMenuSafeAimGeometry {
    static func exceedsJitterDeadzone(from a: CGPoint, to b: CGPoint, threshold: CGFloat = 2.0) -> Bool {
        hypot(b.x - a.x, b.y - a.y) >= threshold
    }

    static func pointInTriangle(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint, epsilon: CGFloat = 1e-4) -> Bool {
        func cross(_ u: CGPoint, _ v: CGPoint, _ w: CGPoint) -> CGFloat { (u.x - w.x) * (v.y - w.y) - (v.x - w.x) * (u.y - w.y) }
        let ds = [cross(p, a, b), cross(p, b, c), cross(p, c, a)]
        return !(ds.contains { $0 < -epsilon } && ds.contains { $0 > epsilon })
    }

    private static func clampCoord(_ value: CGFloat, _ lo: CGFloat, _ hi: CGFloat, _ size: CGFloat, _ m: CGFloat) -> CGFloat {
        min(max(value, lo + m), max(lo + m, hi - m - size))
    }

    static func rootMenuFrame(
        triggerRectInScreen: CGRect, menuSize: CGSize, visibleBounds: CGRect, alignment: DesktopMenuAlignment
    ) -> CGRect {
        let m: CGFloat = 16
        let desiredX = alignment == .leading ? triggerRectInScreen.minX : (triggerRectInScreen.maxX - menuSize.width)
        let belowY = triggerRectInScreen.minY - 4 - menuSize.height
        let aboveY = triggerRectInScreen.maxY + 4
        let preferBelow = belowY >= visibleBounds.minY + m || aboveY + menuSize.height > visibleBounds.maxY - m
        return CGRect(
            x: clampCoord(desiredX, visibleBounds.minX, visibleBounds.maxX, menuSize.width, m),
            y: clampCoord(preferBelow ? belowY : aboveY, visibleBounds.minY, visibleBounds.maxY, menuSize.height, m),
            width: menuSize.width, height: menuSize.height
        )
    }

    static func submenuFrame(
        parentMenuFrame: CGRect, parentRowFrameInScreen: CGRect, submenuSize: CGSize, visibleBounds: CGRect
    ) -> CGRect {
        let m: CGFloat = 16
        let rightX = parentMenuFrame.maxX + 4
        let leftX = parentMenuFrame.minX - 4 - submenuSize.width
        let preferRight = (visibleBounds.maxX - parentMenuFrame.maxX) >= (parentMenuFrame.minX - visibleBounds.minX)
        let resolvedX: CGFloat = rightX + submenuSize.width <= visibleBounds.maxX - m
            ? rightX
            : (leftX >= visibleBounds.minX + m
                ? leftX : clampCoord(preferRight ? rightX : leftX, visibleBounds.minX, visibleBounds.maxX, submenuSize.width, m))
        let clampedY = clampCoord(
            parentRowFrameInScreen.maxY + 8 - submenuSize.height, visibleBounds.minY, visibleBounds.maxY, submenuSize.height, m
        )
        return CGRect(x: resolvedX, y: clampedY, width: submenuSize.width, height: submenuSize.height)
    }

    static func deepestLevelContaining(point: CGPoint, levelFrames: [CGRect]) -> Int? {
        levelFrames.indices.reversed().first { levelFrames[$0].contains(point) }
    }

    static func activeTriangleLevelForPointer(
        point: CGPoint, levelFrames: [CGRect], trianglesByLevel: [Int: DesktopMenuSafeAimTriangle]
    ) -> Int? {
        if let deepest = deepestLevelContaining(point: point, levelFrames: levelFrames) {
            return trianglesByLevel[deepest] != nil ? deepest : nil
        }
        return stride(from: levelFrames.count - 2, through: 0, by: -1).first { trianglesByLevel[$0]?.contains(point) == true }
    }
}
