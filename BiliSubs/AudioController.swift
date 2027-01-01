@preconcurrency import AVFoundation

enum AudioError: LocalizedError {
    case noInput
    var errorDescription: String? { "No microphone input is available." }
}

/// Captures the microphone as 16 kHz mono. While paused, silent mixable audio keeps PiP alive.
/// Not actor-isolated: the tap block runs on an audio thread.
final class AudioController {
    private var engine: AVAudioEngine?
    private var hasTap = false

    func startKeepAlive() throws {
        stop()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try session.setActive(true)
        try startEngine(store: nil)
    }

    func startMicrophone(into store: SampleStore) throws {
        stop()
        let session = AVAudioSession.sharedInstance()
        // .measurement turns off voice processing, which would suppress the iPad's own speakers.
        try session.setCategory(.playAndRecord, mode: .measurement,
                                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
        if session.isInputGainSettable { try? session.setInputGain(1) }
        try startEngine(store: store)
    }

    var isRunning: Bool { engine?.isRunning == true }

    func stop() {
        // Touching inputNode on a playback-only engine is avoided.
        if hasTap { engine?.inputNode.removeTap(onBus: 0) }
        hasTap = false
        engine?.stop()
        engine = nil
    }

    private func startEngine(store: SampleStore?) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100) else { return }
        silence.frameLength = silence.frameCapacity
        if let samples = silence.floatChannelData?[0] {
            samples.update(repeating: 0, count: Int(silence.frameLength))
        }
        engine.connect(player, to: engine.mainMixerNode, format: format)

        if let store {
            let input = engine.inputNode
            let inputFormat = input.outputFormat(forBus: 0)
            // installTap raises an exception if no input is available.
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
                  let mono = AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 1),
                  let target = AVAudioFormat(standardFormatWithSampleRate: Double(SampleStore.sampleRate),
                                             channels: 1),
                  let converter = AVAudioConverter(from: mono, to: target)
            else { throw AudioError.noInput }

            input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
                let capacity = AVAudioFrameCount(
                    Double(buffer.frameLength) * target.sampleRate / mono.sampleRate) + 32
                guard let source = buffer.floatChannelData?[0],
                      let first = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
                      let destination = first.floatChannelData?[0],
                      let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
                else { return }
                first.frameLength = buffer.frameLength
                destination.update(from: source, count: Int(buffer.frameLength))

                var supplied = false
                var error: NSError?
                converter.convert(to: output, error: &error) { _, status in
                    if supplied {
                        status.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    status.pointee = .haveData
                    return first
                }
                if error == nil, let result = output.floatChannelData?[0] {
                    store.append(Array(UnsafeBufferPointer(start: result, count: Int(output.frameLength))))
                }
            }
            hasTap = true
        }

        try engine.start()
        player.scheduleBuffer(silence, at: nil, options: .loops, completionHandler: nil)
        player.play()
        self.engine = engine
    }
}
