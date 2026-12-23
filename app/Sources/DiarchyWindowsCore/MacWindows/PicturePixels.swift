import CoreVideo
import Foundation

public enum PicturePixels {
    /// Whether two NV12 pictures show the same. ScreenCaptureKit on macOS 27 hands over complete frames of a window that
    /// did not change, so this is how a still window sends nothing.
    public static func same(_ one: CVPixelBuffer, _ other: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(one), height = CVPixelBufferGetHeight(one)
        guard width == CVPixelBufferGetWidth(other), height == CVPixelBufferGetHeight(other) else { return false }
        CVPixelBufferLockBaseAddress(one, .readOnly)
        CVPixelBufferLockBaseAddress(other, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(one, .readOnly)
            CVPixelBufferUnlockBaseAddress(other, .readOnly)
        }
        for plane in 0..<2 {
            guard let first = CVPixelBufferGetBaseAddressOfPlane(one, plane),
                let second = CVPixelBufferGetBaseAddressOfPlane(other, plane)
            else { return false }
            let firstRow = CVPixelBufferGetBytesPerRowOfPlane(one, plane)
            let secondRow = CVPixelBufferGetBytesPerRowOfPlane(other, plane)
            // The chroma plane holds two bytes, blue and red, for every two pixels of a row.
            let bytes = CVPixelBufferGetWidthOfPlane(one, plane) * (plane == 0 ? 1 : 2)
            for row in 0..<CVPixelBufferGetHeightOfPlane(one, plane)
            where memcmp(first + row * firstRow, second + row * secondRow, bytes) != 0 {
                return false
            }
        }
        return true
    }
}
