import CoreVideo
import DiarchyWindowsCore
import Testing

/// An NV12 picture with every visible byte 128 and every padding byte `padding`.
private func picture(width: Int = 66, height: Int = 34, padding: UInt8 = 0) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
    CVPixelBufferLockBaseAddress(buffer!, [])
    for plane in 0..<2 {
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer!, plane)
        let rows = CVPixelBufferGetHeightOfPlane(buffer!, plane)
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer!, plane)!
        memset(base, Int32(padding), row * rows)
        for y in 0..<rows { memset(base + y * row, 128, width) }
    }
    CVPixelBufferUnlockBaseAddress(buffer!, [])
    return buffer!
}

private func change(_ buffer: CVPixelBuffer, plane: Int, x: Int, y: Int) {
    CVPixelBufferLockBaseAddress(buffer, [])
    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.assumingMemoryBound(to: UInt8.self)
    base[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) + x] = 9
    CVPixelBufferUnlockBaseAddress(buffer, [])
}

struct PicturePixelsTests {
    @Test func theSamePixelsAreTheSamePictureWhateverThePaddingHolds() {
        #expect(PicturePixels.same(picture(padding: 1), picture(padding: 2)))
    }

    /// The last pixel of the brightness and the last colour of the chroma plane.
    @Test(arguments: [(0, 65, 33), (1, 65, 16), (0, 0, 0)])
    func oneChangedByteIsANewPicture(plane: Int, x: Int, y: Int) {
        let changed = picture()
        change(changed, plane: plane, x: x, y: y)
        #expect(!PicturePixels.same(picture(), changed))
    }

    @Test func anotherSizeIsANewPicture() {
        #expect(!PicturePixels.same(picture(), picture(width: 64)))
    }
}
