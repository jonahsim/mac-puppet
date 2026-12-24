import CoreGraphics

/// The Mac's displays, in the global coordinates the pointer moves in.
enum Displays {
    /// Left to right, then top to bottom. A mirrored set appears once.
    static func all() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).sorted {
            let a = CGDisplayBounds($0).origin, b = CGDisplayBounds($1).origin
            return (a.x, a.y) < (b.x, b.y)
        }
    }

    static func containing(_ point: CGPoint) -> CGDirectDisplayID? {
        all().first { CGDisplayBounds($0).contains(point) }
    }

    /// Where a pointer at `point` ends up after moving by `delta`. It crosses
    /// onto a neighbouring display where their edges meet, and otherwise stops
    /// at the edge of the one it is on.
    static func move(_ point: CGPoint, by delta: CGVector, within screens: [CGRect]) -> CGPoint {
        let target = CGPoint(x: point.x + delta.dx, y: point.y + delta.dy)
        func isOnScreen(_ point: CGPoint) -> Bool { screens.contains { $0.contains(point) } }
        if isOnScreen(target) { return target }

        func clamp(_ point: CGPoint, to screen: CGRect) -> CGPoint {
            CGPoint(x: min(max(point.x, screen.minX), screen.maxX - 1),
                    y: min(max(point.y, screen.minY), screen.maxY - 1))
        }
        func distance(from screen: CGRect) -> CGFloat {
            let nearest = clamp(point, to: screen)
            return hypot(nearest.x - point.x, nearest.y - point.y)
        }
        // The display it is on, or the nearest if that one has just gone.
        guard let current = screens.min(by: { distance(from: $0) < distance(from: $1) }) else { return point }
        let stopped = clamp(target, to: current)

        // A diagonal push can leave one edge while pressing against another.
        let across = CGPoint(x: target.x, y: stopped.y)
        if isOnScreen(across) { return across }
        let down = CGPoint(x: stopped.x, y: target.y)
        if isOnScreen(down) { return down }
        return stopped
    }
}
