import Foundation

public enum VideoCodec: String, Sendable {
    case h264 = "H.264"
    case hevc = "H.265"
}

/// H.264 / H.265 byte-stream parsing. The encoder emits start-code delimited NAL units;
/// VideoToolbox wants length-prefixed ones.
public enum AnnexB {
    /// Appends the byte range of every NAL unit (without its start code) to `out`.
    public static func scan(_ p: UnsafeRawBufferPointer, into out: inout [Range<Int>]) {
        let n = p.count
        var i = 0
        var start = -1
        while i + 2 < n {
            let b = p[i + 2]
            if b > 1 {
                i += 3
            } else if b == 0 {
                i += 1
            } else {
                if p[i] == 0 && p[i + 1] == 0 {
                    if start >= 0 { append(p, start, i, &out) }
                    start = i + 3
                }
                i += 3
            }
        }
        if start >= 0 { append(p, start, n, &out) }
    }

    /// A NAL unit never ends in 0x00, so trailing zeros belong to the next start code.
    private static func append(_ p: UnsafeRawBufferPointer, _ start: Int, _ end: Int, _ out: inout [Range<Int>]) {
        var end = end
        while end > start && p[end - 1] == 0 { end -= 1 }
        if end > start { out.append(start..<end) }
    }

    /// Identifies the codec from a NAL header that can open a keyframe.
    public static func detectCodec(_ b0: UInt8, _ b1: UInt8) -> VideoCodec? {
        // HEVC VPS/SPS/PPS/AUD are types 32...35 with layer 0, temporal id 1.
        if b0 & 0x81 == 0, b1 == 1, (32...35).contains((b0 >> 1) & 0x3F) { return .hevc }
        // H.264 SPS or AUD.
        if b0 & 0x80 == 0, [7, 9].contains(b0 & 0x1F) { return .h264 }
        return nil
    }

    enum Kind { case picture, parameterSet, other }

    static func kind(_ b0: UInt8, _ codec: VideoCodec) -> Kind {
        switch codec {
        case .h264:
            switch b0 & 0x1F {
            case 1...5: .picture
            case 7, 8: .parameterSet
            default: .other
            }
        case .hevc:
            switch (b0 >> 1) & 0x3F {
            case 0...31: .picture
            case 32...34: .parameterSet
            default: .other
            }
        }
    }
}
