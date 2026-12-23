import AppKit
import CoreMedia
import DiarchyCore
import IOKit.graphics
import VideoToolbox

/// Facts about this Mac that a stream depends on.
enum MacHardware {
    /// AV1 is decoded in hardware (Apple silicon from M3 on).
    static let decodesAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    /// The screen with the keyboard focus, where the menu was just used and the stream opens; `nil` without one.
    /// The size is the panel's native mode, not the scaled desktop the user picked in Displays settings.
    @MainActor
    static func screenFacts() -> ScreenFacts? {
        guard let screen = NSScreen.main else { return nil }
        let scale = screen.backingScaleFactor
        var width = Int((screen.frame.width * scale).rounded())
        var height = Int((screen.frame.height * scale).rounded())
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        if let number,
            let modes = CGDisplayCopyAllDisplayModes(number.uint32Value, options) as? [CGDisplayMode],
            let native = modes.first(where: { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 })
        {
            (width, height) = (native.pixelWidth, native.pixelHeight)
        }
        return ScreenFacts(
            pixelWidth: width, pixelHeight: height, scale: scale, maxFPS: screen.maximumFramesPerSecond)
    }
}
