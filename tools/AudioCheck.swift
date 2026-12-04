import COmiOpus
import Foundation

@main
struct AudioCheck {
    static func main() {
        for codec in [PendantCodec.opus10, .opus20] {
            var error: Int32 = 0
            guard let encoder = opus_encoder_create(16_000, 1, OPUS_APPLICATION_VOIP, &error), error == OPUS_OK else {
                fatalError("could not initialize test encoder")
            }
            defer { opus_encoder_destroy(encoder) }
            let signal = (0..<codec.frameSamples).map { index in Int16(sin(Double(index) * 0.21) * 12_000) }
            var encoded = [UInt8](repeating: 0, count: 1_275)
            let byteCount = opus_encode(encoder, signal, Int32(codec.frameSamples), &encoded, Int32(encoded.count))
            precondition(byteCount > 1)

            let frame = Data(encoded.prefix(Int(byteCount)))
            let split = frame.count / 2
            let clip = ClipAudio(codec: codec)!
            clip.append(packet(65_535, 0, Data(frame.prefix(split))))
            clip.append(packet(0, 1, Data(frame.dropFirst(split))))
            clip.append(packet(1, 0, frame))
            clip.flush()
            precondition(!clip.hasGaps && clip.samples.count == codec.frameSamples * 2)
            precondition(clip.samples.contains { $0 != 0 })

            let gap = ClipAudio(codec: codec)!
            gap.append(packet(1, 0, Data(frame.prefix(split))))
            gap.append(packet(3, 2, Data(frame.dropFirst(split))))
            gap.append(packet(4, 0, frame))
            gap.flush()
            precondition(gap.hasGaps && gap.samples.count == codec.frameSamples)
        }

        let pcm = ClipAudio(codec: .pcm16)!
        pcm.append(packet(1, 0, Data([0x00, 0x80, 0xff, 0x7f])))
        pcm.flush()
        precondition(pcm.samples == [Int16.min, Int16.max])

        let pcm8 = ClipAudio(codec: .pcm8)!
        pcm8.append(packet(1, 0, Data([0x80, 0x40])))
        pcm8.flush()
        precondition(pcm8.samples == [-32_768, 16_384])

        print("Omi audio checks passed for both Opus frame durations, fragment wrap and loss, and PCM.")
    }

    static func packet(_ sequence: UInt16, _ index: UInt8, _ bytes: Data) -> Data {
        Data([UInt8(truncatingIfNeeded: sequence), UInt8(sequence >> 8), index]) + bytes
    }
}
