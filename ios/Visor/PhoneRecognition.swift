import AVFoundation
import Speech
import VisorCore

/// Fallback for a fulfilment with no device transcript. Audio comes from the glasses.
enum PhoneRecognition {
    static func transcribe(_ packets: [[UInt8]]) async throws -> String {
        guard !packets.isEmpty else { throw PhoneError("The glasses sent no speech.") }
        let permission = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard permission == .authorized, let recognizer = SFSpeechRecognizer(locale: Locale.current),
              recognizer.supportsOnDeviceRecognition else { throw PhoneError("On-device speech recognition is unavailable.") }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let finish = Deferred<String>()
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal { finish.complete(result.bestTranscription.formattedString) }
            else if error != nil { finish.completeExceptionally(PhoneError("Speech recognition failed.")) }
        }
        defer { task.cancel() }
        try append(packets, to: request)
        request.endAudio()
        guard let words = try await withTimeoutOrNil(10000, { try await finish.await() }), !words.isEmpty
        else { throw PhoneError("Could not recognise the question.") }
        return words
    }

    private static func append(_ packets: [[UInt8]], to request: SFSpeechAudioBufferRecognitionRequest) throws {
        guard let opus = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1]),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let decoder = AVAudioConverter(from: opus, to: pcm) else { throw PhoneError("Could not open the Opus decoder.") }
        var index = 0
        while true {
            try Task.checkCancellation()
            guard let samples = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 2048) else { throw PhoneError("Could not allocate speech samples.") }
            var error: NSError?
            let status = decoder.convert(to: samples, error: &error) { _, state in
                guard index < packets.count else { state.pointee = .endOfStream; return nil }
                let packet = packets[index]
                index += 1
                let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: packet.count)
                input.packetCount = 1
                input.byteLength = UInt32(packet.count)
                packet.withUnsafeBytes { bytes in
                    if let base = bytes.baseAddress { input.data.copyMemory(from: base, byteCount: bytes.count) }
                }
                input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
                state.pointee = .haveData
                return input
            }
            guard status != .error else { throw PhoneError("Could not decode the glasses microphone.") }
            if samples.frameLength > 0 { request.append(samples) }
            if status == .endOfStream { return }
            guard samples.frameLength > 0 else { throw PhoneError("The microphone decoder stalled.") }
        }
    }
}
