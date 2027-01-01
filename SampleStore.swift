import Foundation

/// 16 kHz mono audio waiting to be transcribed, with a loudness value per 100 ms frame.
/// Filled on the audio thread and drained by the transcriber, so speech that arrives
/// while the model is busy is kept, not lost.
final class SampleStore: @unchecked Sendable {
    static let sampleRate = 16_000
    static let frameSize = 1_600          // 100 ms

    enum Step {
        case wait
        case partial([Float])
        case line([Float], consumed: Int)
    }

    private let lock = NSLock()
    private var samples: [Float] = []
    private var voiced: [Bool] = []       // one per complete frame
    private var levels: [Float] = []
    private var noiseFloor: Float = 0.002

    private let pauseFrames = 6           // 0.6 s of quiet ends a line
    private let maxFrames = 100           // 10 s forces a cut (music never goes quiet)
    private let capFrames = 1_200         // never hold more than 2 minutes

    func append(_ new: [Float]) {
        lock.lock(); defer { lock.unlock() }
        samples.append(contentsOf: new)
        while (voiced.count + 1) * Self.frameSize <= samples.count {
            let start = voiced.count * Self.frameSize
            var sum: Float = 0
            for i in start..<(start + Self.frameSize) { sum += samples[i] * samples[i] }
            let level = (sum / Float(Self.frameSize)).squareRoot()
            // Falls immediately, rises slowly.
            noiseFloor = max(0.0005, min(level, noiseFloor * 1.005))
            voiced.append(level > min(max(noiseFloor * 2.5, 0.002), 0.02))
            levels.append(level)
        }
        if voiced.count > capFrames { drop(frames: voiced.count - capFrames) }
    }

    func next() -> Step {
        lock.lock(); defer { lock.unlock() }

        guard let first = voiced.firstIndex(of: true) else {
            // Only silence. Keep a little lead-in.
            if voiced.count > 3 { drop(frames: voiced.count - 3) }
            return .wait
        }
        if first > 3 { drop(frames: first - 3) }

        var speech = 0
        var quiet = 0
        for index in 0..<min(voiced.count, maxFrames) {
            if voiced[index] {
                speech += 1
                quiet = 0
            } else if speech > 0 {
                quiet += 1
                if quiet == pauseFrames {
                    let cut = index - pauseFrames / 2 + 1
                    if speech < 2 {        // a click, not speech
                        drop(frames: cut)
                        return .wait
                    }
                    return .line(Array(samples[0..<cut * Self.frameSize]),
                                  consumed: cut * Self.frameSize)
                }
            }
        }

        if voiced.count >= maxFrames {
            // Cut at the quietest point of the last 3 seconds to avoid splitting a word.
            let quietest = (maxFrames - 30..<maxFrames).min { levels[$0] < levels[$1] } ?? maxFrames - 1
            let cut = (quietest + 1) * Self.frameSize
            return .line(Array(samples[0..<cut]), consumed: cut)
        }
        return speech >= 2 ? .partial(samples) : .wait
    }

    func consume(_ count: Int) {
        lock.lock(); defer { lock.unlock() }
        drop(frames: count / Self.frameSize)
    }

    private func drop(frames: Int) {
        let frames = min(frames, voiced.count)
        samples.removeFirst(frames * Self.frameSize)
        voiced.removeFirst(frames)
        levels.removeFirst(frames)
    }
}
