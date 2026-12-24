import CoreGraphics
import Foundation

/// Backlight of the Mac's own screen (or an Apple display). Projectors and most
/// monitors can't be set this way. macOS has no public call for it, so this
/// uses the private DisplayServices framework, which an update could break.
enum DisplayBrightness {
    private typealias CanChange = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let framework = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        guard let framework, let symbol = dlsym(framework, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    /// The built-in screen if it can be set, else any other display that can.
    private static var display: CGDirectDisplayID? {
        guard let canChange = function("DisplayServicesCanChangeBrightness", as: CanChange.self) else { return nil }
        let usable = Displays.all().filter { canChange($0) }
        return usable.first { CGDisplayIsBuiltin($0) != 0 } ?? usable.first
    }

    /// 0–100, or nil if no active display has a brightness to set (say, with
    /// the lid shut).
    static func get() -> Int? {
        guard let display, let get = function("DisplayServicesGetBrightness", as: Get.self) else { return nil }
        var value = Float(0)
        guard get(display, &value) == 0 else { return nil }
        return Int((value * 100).rounded())
    }

    /// `percent` is 0–100.
    @discardableResult
    static func set(percent: Int) -> Bool {
        guard let display, let set = function("DisplayServicesSetBrightness", as: Set.self) else { return false }
        return set(display, Float(min(max(percent, 0), 100)) / 100) == 0
    }
}
