import CoreMedia
import Network
import ReplayKit

/// Sends app audio as 16 kHz mono Float32 to the main app over loopback.
/// No App Group is needed. Keep it small: extensions have about 50 MB of memory.
class SampleHandler: RPBroadcastSampleHandler {
    private let queue = DispatchQueue(label: "bilisubs.send")
    private var connection: NWConnection?
    private var ready = false
    private var inFlight = 0
    private var stopped = false
    private var lastConnected = Date()
    private var phase = 0.0
    private var sum: Float = 0
    private var count = 0

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        queue.async { self.lastConnected = Date(); self.connect() }
    }

    override func broadcastFinished() {
        queue.async { self.stopped = true; self.connection?.cancel() }
    }

    private func connect() {
        guard !stopped else { return }
        let new = NWConnection(host: "127.0.0.1", port: 47213, using: .tcp)
        new.stateUpdateHandler = { [weak self, weak new] state in
            guard let self, let new, self.connection === new else { return }
            switch state {
            case .ready: self.ready = true
            case .waiting, .failed: self.retry()
            default: break
            }
        }
        connection = new
        new.start(queue: queue)
    }

    private func retry() {
        ready = false
        inFlight = 0
        connection?.cancel()
        connection = nil
        queue.asyncAfter(deadline: .now() + 1) {
            if self.connection == nil { self.connect() }
        }
    }

    override func processSampleBuffer(_ buffer: CMSampleBuffer, with type: RPSampleBufferType) {
        guard type == .audioApp else { return }
        queue.sync {
            guard !stopped else { return }
            if ready {
                lastConnected = Date()
            } else if Date().timeIntervalSince(lastConnected) > 20 {
                stopped = true
                finishBroadcastWithError(NSError(domain: "BiliSubs", code: 1, userInfo: [
                    NSLocalizedFailureReasonErrorKey:
                        "Open BiliSubs, choose App audio, tap Resume, then start again."]))
                return
            }
            let data = convert(buffer)
            // Drop audio rather than grow without limit.
            guard ready, !data.isEmpty, inFlight < 500_000 else { return }
            inFlight += data.count
            connection?.send(content: data, completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                self.inFlight = max(0, self.inFlight - data.count)
            })
        }
    }

    /// App audio is usually 44.1 kHz stereo Int16, often big-endian.
    private func convert(_ buffer: CMSampleBuffer) -> Data {
        guard let description = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              let block = CMSampleBufferGetDataBuffer(buffer) else { return Data() }
        var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        guard !bytes.isEmpty,
              CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count,
                                         destination: &bytes) == noErr else { return Data() }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = Int(asbd.mChannelsPerFrame)
        let width = Int(asbd.mBitsPerChannel / 8)
        guard channels > 0, width == (isFloat ? 4 : 2), asbd.mSampleRate >= 16_000 else { return Data() }
        let frames = bytes.count / (width * channels)
        let ratio = asbd.mSampleRate / 16_000
        var output: [Float] = []

        bytes.withUnsafeBytes { raw in
            for frame in 0..<frames {
                var mixed: Float = 0
                for channel in 0..<channels {
                    let index = planar ? channel * frames + frame : frame * channels + channel
                    if isFloat {
                        var bits = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
                        if bigEndian { bits = bits.byteSwapped }
                        mixed += Float(bitPattern: bits)
                    } else {
                        var bits = raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                        if bigEndian { bits = bits.byteSwapped }
                        mixed += Float(bits) / 32768
                    }
                }
                sum += mixed / Float(channels)
                count += 1
                phase += 1
                if phase >= ratio {
                    phase -= ratio
                    output.append(sum / Float(count))
                    sum = 0
                    count = 0
                }
            }
        }
        return output.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
