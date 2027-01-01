import Network
import ReplayKit
import SwiftUI

enum CaptureSource: String, CaseIterable, Identifiable {
    case microphone = "iPad Microphone"
    case broadcast = "App audio (broadcast)"
    var id: String { rawValue }
}

/// Receives the broadcast extension's audio on 127.0.0.1.
final class BroadcastReceiver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "bilisubs.receive")
    private var listener: NWListener?
    private var connection: NWConnection?
    private var store: SampleStore?
    private var carry = Data()

    func start(into store: SampleStore) throws {
        queue.sync { self.store = store }
        if let listener {
            if case .failed = listener.state { listener.cancel() } else { return }
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 47213)
        let new = try NWListener(using: parameters)
        new.newConnectionHandler = { [weak self] incoming in
            guard let self else { return }
            self.connection?.cancel()
            self.connection = incoming
            self.carry = Data()
            incoming.start(queue: self.queue)
            self.receive(incoming)
        }
        new.start(queue: queue)
        listener = new
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.sync { connection?.cancel(); connection = nil; store = nil }
    }

    private func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data {
                self.carry.append(data)
                let usable = self.carry.count / 4 * 4
                let samples = self.carry.prefix(usable).withUnsafeBytes { raw in
                    (0..<usable / 4).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
                }
                self.carry = Data(self.carry.dropFirst(usable))
                self.store?.append(samples)
            }
            if !done, error == nil { self.receive(connection) }
        }
    }
}

/// The system button that starts the broadcast.
struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        // Sideloading tools rename bundle IDs, so read the real one from the app.
        if let plugins = Bundle.main.builtInPlugInsURL,
           let urls = try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) {
            picker.preferredExtension = urls.compactMap { Bundle(url: $0)?.bundleIdentifier }.first
        }
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ view: RPSystemBroadcastPickerView, context: Context) {}
}
