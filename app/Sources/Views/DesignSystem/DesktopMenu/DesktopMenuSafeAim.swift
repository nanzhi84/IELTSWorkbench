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
        var copy = self
        copy.anchorPoint = newPoint
        return copy
    }
}

internal enum DesktopMenuSafeAimGeometry {
    private static let margin: CGFloat = 16

    static func exceedsJitterDeadzone(from a: CGPoint, to b: CGPoint, threshold: CGFloat = 2.0) -> Bool {
        hypot(b.x - a.x, b.y - a.y) >= threshold
    }

    static func pointInTriangle(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint, epsilon: CGFloat = 1e-4) -> Bool {
        func cross(_ u: CGPoint, _ v: CGPoint, _ w: CGPoint) -> CGFloat { (u.x - w.x) * (v.y - w.y) - (v.x - w.x) * (u.y - w.y) }
        let ds = [cross(p, a, b), cross(p, b, c), cross(p, c, a)]
        return !(ds.contains { $0 < -epsilon } && ds.contains { $0 > epsilon })
    }

    private static func clampedRect(x: CGFloat, y: CGFloat, size: CGSize, in bounds: CGRect) -> CGRect {
        func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat, _ s: CGFloat) -> CGFloat {
            min(max(v, lo + margin), max(lo + margin, hi - margin - s))
        }
        return CGRect(
            x: clamp(x, bounds.minX, bounds.maxX, size.width),
            y: clamp(y, bounds.minY, bounds.maxY, size.height),
            width: size.width, height: size.height
        )
    }

    static func rootMenuFrame(
        triggerRectInScreen: CGRect, menuSize: CGSize, visibleBounds: CGRect, alignment: DesktopMenuAlignment
    ) -> CGRect {
        let desiredX = alignment == .leading ? triggerRectInScreen.minX : (triggerRectInScreen.maxX - menuSize.width)
        let belowY = triggerRectInScreen.minY - 4 - menuSize.height
        let aboveY = triggerRectInScreen.maxY + 4
        let preferBelow = belowY >= visibleBounds.minY + margin || aboveY + menuSize.height > visibleBounds.maxY - margin
        return clampedRect(x: desiredX, y: preferBelow ? belowY : aboveY, size: menuSize, in: visibleBounds)
    }

    static func submenuFrame(
        parentMenuFrame: CGRect, parentRowFrameInScreen: CGRect, submenuSize: CGSize, visibleBounds: CGRect
    ) -> CGRect {
        let rightX = parentMenuFrame.maxX + 4
        let leftX = parentMenuFrame.minX - 4 - submenuSize.width
        let preferRight = (visibleBounds.maxX - parentMenuFrame.maxX) >= (parentMenuFrame.minX - visibleBounds.minX)
        let desiredX: CGFloat = rightX + submenuSize.width <= visibleBounds.maxX - margin
            ? rightX
            : (leftX >= visibleBounds.minX + margin ? leftX : (preferRight ? rightX : leftX))
        return clampedRect(x: desiredX, y: parentRowFrameInScreen.maxY + 8 - submenuSize.height, size: submenuSize, in: visibleBounds)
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
