import CoreMedia
import Foundation

/// Turns the pictures of one stream into samples that a display layer decodes and shows at once.
public struct HostPictureDecoder {
    public enum Result: Equatable {
        case show(CMSampleBuffer)
        /// A picture that depends on one that could not be shown.
        case skip
        /// Ask the source for a key frame; nothing can be shown until it arrives.
        case needsKeyFrame
    }

    /// The Host's encoder takes nothing narrower or lower, in pixels: a smaller window arrives magnified to it.
    public static let smallestSide = 128

    private var format: CMVideoFormatDescription?
    private var asked = false

    public init() {}

    public mutating func sample(for picture: VideoPicture) -> Result {
        if !picture.isKeyFrame, format == nil {
            if asked { return .skip }
            asked = true
            return .needsKeyFrame
        }
        let made = picture.data.withUnsafeBytes { bytes -> CMSampleBuffer? in
            let units = Self.units(bytes)
            if picture.isKeyFrame { format = Self.format(of: units, in: bytes) }
            guard let format else { return nil }
            return Self.sample(of: units, in: bytes, format: format)
        }
        guard let made else {
            format = nil
            asked = true
            return .needsKeyFrame
        }
        asked = false
        return .show(made)
    }

    /// After the display failed: only a key frame can follow.
    public mutating func reset() {
        format = nil
        asked = false
    }

    private enum Kind {
        static let videoLayer: UInt8 = 32  // below it: the picture itself
        static let parameterSets: [UInt8] = [32, 33, 34]  // VPS, SPS, PPS
        static let delimiter: UInt8 = 35
    }

    private struct Unit {
        var range: Range<Int>
        var kind: UInt8
    }

    /// The NAL units between the start codes of an Annex B stream.
    private static func units(_ bytes: UnsafeRawBufferPointer) -> [Unit] {
        var starts: [(code: Int, unit: Int)] = []
        var at = 0
        while at + 2 < bytes.count {
            if bytes[at + 2] > 1 {
                at += 3
            } else if bytes[at + 2] == 1, bytes[at] == 0, bytes[at + 1] == 0 {
                starts.append((at, at + 3))
                at += 3
            } else {
                at += 1
            }
        }
        return starts.indices.compactMap { index in
            let from = starts[index].unit
            var to = index + 1 < starts.count ? starts[index + 1].code : bytes.count
            // Zeros before the next start code belong to it: a unit never ends in zero.
            while to > from, bytes[to - 1] == 0 { to -= 1 }
            return to > from ? Unit(range: from..<to, kind: bytes[from] >> 1 & 0x3F) : nil
        }
    }

    private static func format(of units: [Unit], in bytes: UnsafeRawBufferPointer) -> CMVideoFormatDescription? {
        let sets = Kind.parameterSets.compactMap { kind in units.first { $0.kind == kind } }
        guard sets.count == Kind.parameterSets.count, let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return nil }
        let pointers = sets.map { base + $0.range.lowerBound }
        let sizes = sets.map(\.range.count)
        let colours: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
            kCMFormatDescriptionExtension_FullRangeVideo: false,
        ]
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
            nalUnitHeaderLength: 4, extensions: colours as CFDictionary, formatDescriptionOut: &format)
        return format
    }

    /// The units of the picture with their lengths in front instead of start codes, copied once.
    private static func sample(
        of units: [Unit], in bytes: UnsafeRawBufferPointer, format: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        let parts = units.filter { !Kind.parameterSets.contains($0.kind) && $0.kind != Kind.delimiter }
        guard parts.contains(where: { $0.kind < Kind.videoLayer }), let base = bytes.baseAddress else { return nil }
        var size = parts.reduce(0) { $0 + 4 + $1.range.count }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
            dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { return nil }
        var offset = 0
        for part in parts {
            var length = UInt32(part.range.count).bigEndian
            CMBlockBufferReplaceDataBytes(with: &length, blockBuffer: block, offsetIntoDestination: offset, dataLength: 4)
            CMBlockBufferReplaceDataBytes(
                with: base + part.range.lowerBound, blockBuffer: block, offsetIntoDestination: offset + 4,
                dataLength: part.range.count)
            offset += 4 + part.range.count
        }
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) else {
            return nil
        }
        // No time stamps: a remote window is live, every picture is shown when it is decoded.
        let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(
            first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return sample
    }
}
