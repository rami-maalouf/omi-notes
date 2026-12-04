#if os(iOS)
import AVFoundation
import Foundation
import Speech

final class LocalSpeech {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var task: SFSpeechRecognitionTask?

    var unavailableReason: String? {
        guard let recognizer, recognizer.supportsOnDeviceRecognition else {
            return "On-device English speech recognition is unavailable. Check the iPhone’s Speech settings."
        }
        return nil
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func transcribe(_ samples: [Int16], completion: @escaping (Result<String, Error>) -> Void) throws {
        guard let recognizer, recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw OmiError("On-device speech recognition is temporarily unavailable.")
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(ClipAudio.sampleRate),
                                         channels: 1, interleaved: false) else { throw OmiError("Couldn’t prepare the audio format.") }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async { completion(.success(text)) }
            } else if let error {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
        for start in stride(from: 0, to: samples.count, by: ClipAudio.sampleRate) {
            let end = min(start + ClipAudio.sampleRate, samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(end - start)),
                  let channel = buffer.floatChannelData?[0] else {
                cancel()
                throw OmiError("Couldn’t prepare the clip for transcription.")
            }
            buffer.frameLength = buffer.frameCapacity
            for index in start..<end { channel[index - start] = Float(samples[index]) / 32_768 }
            request.append(buffer)
        }
        request.endAudio()
    }
}
#endif
