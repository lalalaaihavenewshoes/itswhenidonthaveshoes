import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: CaptionCoordinator
    @Environment(\.dismiss) private var dismiss
    @AppStorage("gain") private var gain = 2.0
    @AppStorage("sensitivity") private var sensitivity = 0.6
    @AppStorage("llmEnabled") private var enabled = false
    @AppStorage("llmURL") private var baseURL = "https://api.openai.com/v1"
    @AppStorage("llmModel") private var modelName = ""
    @AppStorage("llmDomain") private var domain = LLMSettings.defaultDomain
    @AppStorage("llmGlossary") private var glossary = ""
    @State private var key = Keychain.read()

    var body: some View {
        NavigationStack {
            Form {
                Section("Audio") {
                    Picker("Source", selection: $model.captureSource) {
                        ForEach(CaptureSource.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if model.captureSource == .microphone {
                        Text("Input gain \(gain, specifier: "%.1f")×")
                        Slider(value: $gain, in: 1...10)
                    }
                    Text("Voice sensitivity")
                    Slider(value: $sensitivity, in: 0...1)
                    TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                        let meter = model.meter
                        ProgressView(value: Double(min(sqrt(meter.level) * 3, 1))) {
                            Text(meter.level > meter.threshold ? "Speech detected" : "Quiet")
                        }
                    }
                }
                Section {
                    Toggle("Use LLM translation", isOn: $enabled)
                    TextField("Base URL (https)", text: $baseURL)
                        .keyboardType(.URL)
                    TextField("Model name", text: $modelName)
                    SecureField("API key", text: $key)
                    TextField("Topic", text: $domain, axis: .vertical)
                    TextField("Glossary, one “中文 = English” per line", text: $glossary, axis: .vertical)
                        .lineLimit(4...12)
                } header: {
                    Text("Translation")
                } footer: {
                    Text("When on, transcribed text is sent to this server. Apple translation is used if a request fails.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .onChange(of: key) { _, value in Keychain.save(value) }
            .onChange(of: gain) { _, _ in model.applyTuning() }
            .onChange(of: sensitivity) { _, _ in model.applyTuning() }
        }
    }
}
