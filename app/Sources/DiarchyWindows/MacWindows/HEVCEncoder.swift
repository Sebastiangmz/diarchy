import CoreMedia
import DiarchyWindowsCore
import VideoToolbox

/// The hardware HEVC encoder for one picture size: low latency, no reordering, 4:2:0 BT.709 limited range.
final class HEVCEncoder {
    struct Output: Sendable {
        var data: Data
        var keyFrame: Bool
    }

    let width: Int
    let height: Int
    private let session: VTCompressionSession

    init?(width: Int, height: Int) {
        var session: VTCompressionSession?
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { return nil }
        self.width = width
        self.height = height
        self.session = session
        // Enough for sharp text at any window size, little enough for Wi-Fi; a still window sends nothing anyway.
        let bitRate = min(max(width * height * 8, 8_000_000), 40_000_000)
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int32.max,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
            kVTCompressionPropertyKey_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
    }

    deinit {
        // Every picture handed in must be answered, or its place on the way is never free again.
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    /// `done` is called on a thread of VideoToolbox, in the order of the calls; with `nil` when there is no picture.
    func encode(_ picture: CVPixelBuffer, keyFrame: Bool, done: @escaping @Sendable (Output?) -> Void) {
        let properties = [kVTEncodeFrameOptionKey_ForceKeyFrame: keyFrame] as CFDictionary
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: picture, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            duration: .invalid, frameProperties: properties, infoFlagsOut: nil
        ) { status, _, sample in
            done(status == noErr ? sample.flatMap(Self.output) : nil)
        }
        if status != noErr { done(nil) }
    }

    private static func output(_ sample: CMSampleBuffer) -> Output? {
        guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample),
            let units = try? block.dataBytes()
        else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyFrame = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        var count = 0, lengthSize: Int32 = 0
        guard
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &lengthSize) == noErr
        else { return nil }
        var parameterSets: [Data] = []
        for index in 0..<(keyFrame ? count : 0) {
            var bytes: UnsafePointer<UInt8>?
            var size = 0
            guard
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let bytes
            else { return nil }
            parameterSets.append(Data(bytes: bytes, count: size))
        }
        return AnnexB.stream(units, lengthSize: Int(lengthSize), parameterSets: parameterSets).map {
            Output(data: $0, keyFrame: keyFrame)
        }
    }
}
