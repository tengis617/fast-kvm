import CoreMedia
import Foundation
import Synchronization
import VideoToolbox

public struct DecodedFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    /// Uptime in nanoseconds when the last byte of the encoded frame arrived.
    public let receivedAt: UInt64
    public let decodedAt: UInt64
}

public enum DecoderError: Error {
    case osStatus(OSStatus)
}

/// Hardware decoder. Call `decode` from one serial queue; `onFrame` fires on a VideoToolbox thread
/// as soon as the picture is ready. There is no reorder or jitter buffer.
public final class VideoDecoder: @unchecked Sendable {
    private let onFrame: @Sendable (DecodedFrame) -> Void
    private let onNeedKeyframe: @Sendable () -> Void

    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [[UInt8]] = []
    private var ranges: [Range<Int>] = []
    private let waitingForKey = Atomic<Bool>(true)

    public private(set) var codec: VideoCodec?

    public init(
        onFrame: @escaping @Sendable (DecodedFrame) -> Void,
        onNeedKeyframe: @escaping @Sendable () -> Void
    ) {
        self.onFrame = onFrame
        self.onNeedKeyframe = onNeedKeyframe
    }

    deinit { invalidate() }

    public func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        parameterSets = []
        codec = nil
        waitingForKey.store(true, ordering: .relaxed)
    }

    public func decode(_ data: UnsafeRawBufferPointer, isKey: Bool, receivedAt: UInt64) {
        if waitingForKey.load(ordering: .relaxed) && !isKey { return }
        do {
            guard let sample = try makeSample(data, isKey: isKey), let session else { return }
            if isKey { waitingForKey.store(false, ordering: .relaxed) }
            let status = VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sample,
                // Not `_1xRealTimePlayback`: that permits a slower, power-saving decode.
                flags: [._EnableAsynchronousDecompression],
                infoFlagsOut: nil
            ) { [weak self] status, _, image, _, _ in
                guard let self else { return }
                if status == noErr, let image {
                    self.onFrame(DecodedFrame(
                        pixelBuffer: image, receivedAt: receivedAt, decodedAt: Clock.now()))
                } else if status != noErr {
                    self.recover()
                }
            }
            if status == kVTInvalidSessionErr {
                invalidate()
                onNeedKeyframe()
            } else if status != noErr {
                recover()
            }
        } catch {
            recover()
        }
    }

    /// Skips undecodable deltas and asks for a fresh keyframe, once per failure.
    private func recover() {
        if !waitingForKey.exchange(true, ordering: .relaxed) { onNeedKeyframe() }
    }

    private func makeSample(_ data: UnsafeRawBufferPointer, isKey: Bool) throws -> CMSampleBuffer? {
        ranges.removeAll(keepingCapacity: true)
        AnnexB.scan(data, into: &ranges)
        if isKey, let found = ranges.lazy.compactMap({ r in
            r.count > 1 ? AnnexB.detectCodec(data[r.lowerBound], data[r.lowerBound + 1]) : nil
        }).first, found != codec {
            invalidate()
            codec = found
        }
        guard let codec else { return nil }

        var newSets: [[UInt8]] = []
        var size = 0
        for r in ranges {
            switch AnnexB.kind(data[r.lowerBound], codec) {
            case .picture: size += 4 + r.count
            case .parameterSet: newSets.append(Array(data[r]))
            case .other: break
            }
        }
        if !newSets.isEmpty && newSets != parameterSets {
            try configure(newSets, codec)
        }
        guard size > 0, let format else { return nil }

        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: size,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block))
        guard let block else { return nil }
        var raw: UnsafeMutablePointer<CChar>?
        try check(CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &raw))
        guard let raw, let base = data.baseAddress else { return nil }
        var dst = UnsafeMutableRawPointer(raw)
        for r in ranges where AnnexB.kind(data[r.lowerBound], codec) == .picture {
            dst.storeBytes(of: UInt32(r.count).bigEndian, as: UInt32.self)
            (dst + 4).copyMemory(from: base + r.lowerBound, byteCount: r.count)
            dst += 4 + r.count
        }

        var sample: CMSampleBuffer?
        var sampleSize = size
        try check(CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample))
        return sample
    }

    private func configure(_ sets: [[UInt8]], _ codec: VideoCodec) throws {
        var out: CMFormatDescription?
        let sizes = sets.map(\.count)
        let flat = sets.flatMap { $0 }
        try flat.withUnsafeBufferPointer { buffer in
            var offset = 0
            let pointers = sizes.map { size -> UnsafePointer<UInt8> in
                defer { offset += size }
                return buffer.baseAddress! + offset
            }
            switch codec {
            case .h264:
                try check(CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &out))
            case .hevc:
                try check(CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil,
                    formatDescriptionOut: &out))
            }
        }
        guard let out else { return }
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: out) {
            format = out
            parameterSets = sets
            return
        }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil

        let attributes: [CFString: Any] = [
            // Accept the decoder's native range so nothing is converted on the way out.
            kCVPixelBufferPixelFormatTypeKey: [
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ],
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: VTDecompressionSession?
        try check(VTDecompressionSessionCreate(
            allocator: nil, formatDescription: out, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &created))
        if let created {
            VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        session = created
        format = out
        parameterSets = sets
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw DecoderError.osStatus(status) }
    }
}
