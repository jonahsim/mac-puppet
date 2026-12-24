import UIKit
import RoyalVNCKit

/// Shows the Mac's screen. Its bounds are in framebuffer pixels (1 point =
/// 1 Mac pixel); the enclosing scroll view does all scaling, so a touch
/// location in this view is directly a Mac screen coordinate.
final class FramebufferView: UIView {
    private let cursorLayer = CALayer()
    private var cursorSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        layer.contentsGravity = .resize
        layer.magnificationFilter = .linear
        layer.minificationFilter = .linear

        cursorLayer.contentsGravity = .resize
        cursorLayer.zPosition = 10
        cursorLayer.isHidden = true
        layer.addSublayer(cursorLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setImage(_ image: CGImage?) {
        withoutAnimation { layer.contents = image }
    }

    func setCursor(_ cursor: VNCCursor) {
        withoutAnimation {
            guard !cursor.isEmpty, let image = cursor.cgImage else {
                cursorLayer.contents = nil
                cursorLayer.isHidden = true
                return
            }
            let size = cursor.cgSize
            let hotspot = cursor.cgHotspot
            cursorSize = size
            cursorLayer.contents = image
            cursorLayer.bounds = CGRect(origin: .zero, size: size)
            cursorLayer.anchorPoint = CGPoint(
                x: size.width > 0 ? hotspot.x / size.width : 0,
                y: size.height > 0 ? hotspot.y / size.height : 0
            )
            cursorLayer.isHidden = false
        }
    }

    func moveCursor(to point: CGPoint) {
        withoutAnimation { cursorLayer.position = point }
    }

    /// Keeps the cursor at least ~20pt tall on the phone even when the
    /// whole Mac screen is shrunk to fit.
    func updateCursorScale(forZoom zoom: CGFloat) {
        guard cursorSize.height > 0, zoom > 0 else { return }
        let onScreenHeight = cursorSize.height * zoom
        let scale = max(1, 20 / onScreenHeight)
        withoutAnimation { cursorLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale)) }
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}
