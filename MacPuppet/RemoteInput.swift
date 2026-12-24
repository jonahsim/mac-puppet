import CoreGraphics
import RoyalVNCKit

/// Where gestures and keystrokes go: the VNC connection or the video helper.
/// Positions are in the remote screen's coordinates.
@MainActor
protocol RemoteInput: AnyObject {
    func mouseMove(x: UInt16, y: UInt16)
    func mouseButtonDown(_ button: VNCMouseButton, x: UInt16, y: UInt16)
    func mouseButtonUp(_ button: VNCMouseButton, x: UInt16, y: UInt16)
    func beginScroll()
    /// `delta` is finger movement in phone points, direction already applied.
    func scroll(by delta: CGPoint, x: UInt16, y: UInt16)
    func keyDown(_ key: VNCKeyCode)
    func keyUp(_ key: VNCKeyCode)
}
