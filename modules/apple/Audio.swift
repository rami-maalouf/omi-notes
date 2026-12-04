#if os(iOS) || OMI_CODEC_TEST
import COmiOpus
import Foundation

enum PendantCodec: UInt8 {
    case pcm16 = 0, pcm8 = 1, opus10 = 20, opus20 = 21

    var label: String {
        switch self {
        case .pcm16: return "PCM 16-bit"
        case .pcm8: return "PCM 8-bit"
        case .opus10: return "Opus · 10 ms · DevKit codec"
        case .opus20: return "Opus · 20 ms · CV1 codec"
        }
    }

    var frameSamples: Int {
        switch self {
        case .opus10: return 160
        case .opus20: return 320
        default: return 0
        }
    }
}

final class ClipAudio {
    static let sampleRate = 16_000
    static let limit = sampleRate * 30
    private let codec: PendantCodec
    private let decoder: OpaquePointer?
    private var packet = Data()
    private var sequence: UInt16?
    private var fragment: UInt8?
    private(set) var samples = [Int16]()
    private(set) var hasGaps = false

    init?(codec: PendantCodec) {
        self.codec = codec
        if codec.frameSamples > 0 {
            var error: Int32 = 0
            guard let decoder = opus_decoder_create(Int32(Self.sampleRate), 1, &error), error == OPUS_OK else { return nil }
            self.decoder = decoder
        } else {
            decoder = nil
        }
        samples.reserveCapacity(Self.limit)
    }

    deinit {
        if let decoder { opus_decoder_destroy(decoder) }
    }

    func append(_ bytes: Data) {
        guard bytes.count > 3, samples.count < Self.limit else { return }
        let header = Array(bytes.prefix(3))
        let counter = UInt16(header[0]) | UInt16(header[1]) << 8
        let index = header[2]
        let continuous = sequence.map { $0 &+ 1 == counter } ?? true
        sequence = counter
        if index == 0 {
            if continuous { flush() }
            else { hasGaps = true; packet.removeAll(keepingCapacity: true) }
            fragment = 0
        } else if !continuous || fragment.map({ $0 &+ 1 != index }) != false {
            hasGaps = true
            fragment = nil
            packet.removeAll(keepingCapacity: true)
            return
        } else {
            fragment = index
        }
        guard packet.count + bytes.count - 3 <= 4_096 else {
            hasGaps = true
            fragment = nil
            packet.removeAll(keepingCapacity: true)
            return
        }
        packet.append(contentsOf: bytes.dropFirst(3))
    }

    func flush() {
        guard !packet.isEmpty else { return }
        defer { packet.removeAll(keepingCapacity: true) }
        let remaining = Self.limit - samples.count
        if let decoder {
            var pcm = [Int16](repeating: 0, count: 960)
            let count = packet.withUnsafeBytes { payload in
                opus_decode(decoder, payload.bindMemory(to: UInt8.self).baseAddress, Int32(payload.count), &pcm, 960, 0)
            }
            guard count == codec.frameSamples else { hasGaps = true; return }
            samples.append(contentsOf: pcm.prefix(min(Int(count), remaining)))
        } else if codec == .pcm16 {
            guard packet.count.isMultiple(of: 2) else { hasGaps = true; return }
            packet.withUnsafeBytes { payload in
                for offset in stride(from: 0, to: min(payload.count, remaining * 2), by: 2) {
                    samples.append(Int16(bitPattern: UInt16(payload[offset]) | UInt16(payload[offset + 1]) << 8))
                }
            }
        } else {
            samples.append(contentsOf: packet.prefix(remaining).map { Int16(Int8(bitPattern: $0)) << 8 })
        }
    }
}

#endif
