import Foundation
import Security

struct LLMSettings: Sendable {
    var enabled: Bool
    var baseURL: String
    var model: String
    var key: String
    var domain: String
    var glossary: String

    static let defaultDomain = "A Chinese art and drawing tutorial."

    static var current: LLMSettings {
        let d = UserDefaults.standard
        return LLMSettings(
            enabled: d.bool(forKey: "llmEnabled"),
            baseURL: d.string(forKey: "llmURL") ?? "https://api.openai.com/v1",
            model: d.string(forKey: "llmModel") ?? "",
            key: Keychain.read(),
            domain: d.string(forKey: "llmDomain") ?? defaultDomain,
            glossary: d.string(forKey: "llmGlossary") ?? "")
    }

    /// A proxy may need no key.
    var isReady: Bool { enabled && !model.isEmpty && baseURL.hasPrefix("https://") }
}

enum Keychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "BiliSubs.llm",
         kSecAttrAccount as String: "apiKey"]
    }

    static func read() -> String {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ value: String) {
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// Any OpenAI-compatible /chat/completions endpoint.
enum LLMTranslator {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private struct Reply: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
        }
        let choices: [Choice]
    }

    static func translate(_ text: String, context: [(String, String)],
                          settings: LLMSettings) async throws -> String {
        let base = settings.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: base + "/chat/completions") else {
            throw Failure(errorDescription: "The base URL is not valid.")
        }
        let target = UserDefaults.standard.string(forKey: "target") ?? "en-US"
        var system = """
        You translate live video subtitles into natural, conversational language (code: \(target)).
        Topic: \(settings.domain)
        The source is speech recognition output and may contain homophone errors; use the topic \
        and earlier lines to resolve them. The line may be unfinished: translate only what is there.
        Reply with the translation of the last message only.
        """
        if !settings.glossary.isEmpty { system += "\nGlossary:\n" + settings.glossary }
        var messages = [["role": "system", "content": system]]
        for (source, translation) in context where !translation.isEmpty {
            messages.append(["role": "user", "content": source])
            messages.append(["role": "assistant", "content": translation])
        }
        messages.append(["role": "user", "content": text])

        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !settings.key.isEmpty {
            request.setValue("Bearer \(settings.key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["model": settings.model, "messages": messages])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure(errorDescription: "Server returned \(status).") }
        let result = try JSONDecoder().decode(Reply.self, from: data).choices.first?
            .message.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !result.isEmpty else { throw Failure(errorDescription: "Empty reply.") }
        return result
    }
}
