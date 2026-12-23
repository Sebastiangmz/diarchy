import CoreMedia
import DiarchyWindowsCore
import Foundation
import Testing
import VideoToolbox
import os

struct HostPictureDecoderTests {
    /// A solid red 128x128 picture and the unchanged one after it, as `hevc_vaapi` on the Host encodes them (BT.709, limited).
    private static let keyData = Data(
        base64Encoded: "AAAAAUABDAH//wFgAAADALAAAAMAAAMAHiwMAAADAAQAAAMAe6AAAAABQgEBAWAAAAMAsAAAAwAAAwAeoBAgIFiS5JG2rAWoEBAI"
            + "IAAAAwAgAAADA9r4QCCAAAAAAUQBwGIZMCJAAAAAASYBr6D2Wp5f/wZs/pkqHSSyfCteTUte+Hg3rE0g")!
    private static let nextData = Data(base64Encoded: "AAAAAQIB4AJfnbUVwA==")!

    private static func picture(_ data: Data, key: Bool) -> VideoPicture {
        VideoPicture(sequence: 1, capturedAt: 0, width: 128, height: 128, isKeyFrame: key, data: data)
    }

    private static let key = picture(keyData, key: true)
    private static let next = picture(nextData, key: false)

    private static func sample(_ result: HostPictureDecoder.Result) throws -> CMSampleBuffer {
        guard case .show(let sample) = result else {
            Issue.record("no picture to show: \(result)")
            throw CancellationError()
        }
        return sample
    }

    @Test func theSamplesDecodeToTheHostsColours() throws {
        var decoder = HostPictureDecoder()
        let first = try Self.sample(decoder.sample(for: Self.key))
        let second = try Self.sample(decoder.sample(for: Self.next))
        let format = try #require(CMSampleBufferGetFormatDescription(first))
        var session: VTDecompressionSession?
        VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session)
        let decompression = try #require(session)
        for sample in [first, second] {
            let result = OSAllocatedUnfairLock<(OSStatus, CVImageBuffer?)>(uncheckedState: (noErr, nil))
            VTDecompressionSessionDecodeFrame(decompression, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
                status, _, image, _, _ in
                result.withLockUnchecked { $0 = (status, image) }
            }
            VTDecompressionSessionWaitForAsynchronousFrames(decompression)
            let (status, decoded) = result.withLockUnchecked { $0 }
            #expect(status == noErr)
            let image = try #require(decoded)
            #expect(CVPixelBufferGetWidth(image) == 128 && CVPixelBufferGetHeight(image) == 128)
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 0)).load(as: UInt8.self)
            let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 1))
            // Red in BT.709 limited range is Y 63, Cb 102, Cr 240.
            #expect(abs(Int(luma) - 63) <= 3)
            #expect(abs(Int(chroma.load(fromByteOffset: 0, as: UInt8.self)) - 102) <= 3)
            #expect(abs(Int(chroma.load(fromByteOffset: 1, as: UInt8.self)) - 240) <= 3)
        }
    }

    /// The display layer must not wait for a time stamp, and must not guess the colours.
    @Test func samplesAreShownAtOnceAsBT709() throws {
        var decoder = HostPictureDecoder()
        let sample = try Self.sample(decoder.sample(for: Self.key))
        let attachments = try #require(
            CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])
        #expect(attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true)
        let format = try #require(CMSampleBufferGetFormatDescription(sample))
        let matrix = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix)
        #expect(matrix as? String == kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)
    }

    @Test func nothingIsShownBeforeAKeyFrameAndOneIsAskedForOnce() throws {
        var decoder = HostPictureDecoder()
        #expect(decoder.sample(for: Self.next) == .needsKeyFrame)
        #expect(decoder.sample(for: Self.next) == .skip)
        _ = try Self.sample(decoder.sample(for: Self.key))
        _ = try Self.sample(decoder.sample(for: Self.next))
    }

    @Test func afterAResetOnlyAKeyFrameShows() throws {
        var decoder = HostPictureDecoder()
        _ = try Self.sample(decoder.sample(for: Self.key))
        decoder.reset()
        #expect(decoder.sample(for: Self.next) == .needsKeyFrame)
        _ = try Self.sample(decoder.sample(for: Self.key))
    }

    @Test(arguments: [
        Data(), Data([1, 2, 3]), Data([0, 0, 0, 1]), Data([0, 0, 0, 1, 0x40, 1, 0, 0, 1, 0x42, 1, 0, 0, 1, 0x44, 1]),
    ])
    func brokenKeyFramesAskForAnother(_ data: Data) throws {
        var decoder = HostPictureDecoder()
        #expect(decoder.sample(for: Self.picture(data, key: true)) == .needsKeyFrame)
        _ = try Self.sample(decoder.sample(for: Self.key))
    }
}
