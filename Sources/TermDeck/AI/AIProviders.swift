import Foundation

// MARK: - Protocol

protocol AIStreamDecoder {
    /// Consumes one SSE `data:` payload (with the preceding `event:` name, if any).
    mutating func consume(event: String?, data: String) throws -> [AIStreamEvent]
}

protocol AIProvider: Sendable {
    var kind: AIProviderKind { get }
    var requiresKey: Bool { get }
    /// True when requests go to this machine or a private network (Ollama, LM Studio).
    var isLocalEndpoint: Bool { get }
    /// Pure request construction (no network); used by the self-test.
    func buildRequest(_ r: AIRequest) throws -> URLRequest
    func makeDecoder() -> AIStreamDecoder
    func modelsRequest() throws -> URLRequest
    func parseModels(_ data: Data) throws -> [String]
}

// MARK: - Shared helpers

/// Line-oriented SSE reader. Each `data:` line is dispatched on its own (all three APIs send one JSON object per data line).
struct SSEReader {
    var decoder: AIStreamDecoder
    private var event: String?
    init(decoder: AIStreamDecoder) { self.decoder = decoder }

    mutating func feed(line: String) throws -> [AIStreamEvent] {
        if line.hasPrefix("event:") {
            event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("data:") {
            let d = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            defer { event = nil }
            return try decoder.consume(event: event, data: d)
        }
        return []
    }

    static func decode(_ payload: String, with decoder: AIStreamDecoder) throws -> [AIStreamEvent] {
        var r = SSEReader(decoder: decoder)
        return try payload.components(separatedBy: "\n").flatMap { try r.feed(line: $0) }
    }
}

enum AIHTTP {
    /// Provider-neutral view of a URL: http(s) only, no trailing slash.
    static func normalize(_ base: String) -> String {
        var b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    static func url(_ s: String) throws -> URL {
        guard let u = URL(string: s), let sc = u.scheme?.lowercased(), sc == "http" || sc == "https", u.host != nil else {
            throw AIError.badURL(s)
        }
        // API keys and terminal context never travel in clear text over the internet.
        if sc == "http" && !isLocal(s) { throw AIError.badURL(s + " (use https for anything that isn't on this Mac or your local network)") }
        return u
    }

    static func isLocal(_ base: String) -> Bool {
        guard let h = URL(string: base)?.host?.lowercased() else { return false }
        if h == "localhost" || h == "::1" || h == "[::1]" || h.hasSuffix(".localhost") || h.hasSuffix(".local") { return true }
        // A real IPv4 address in a private range — not a name like 10.evil.com.
        let parts = h.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 != nil && (0...255).contains($0!) }) else { return false }
        let o = parts.map { $0! }
        return o[0] == 127 || o[0] == 10 || (o[0] == 192 && o[1] == 168) || (o[0] == 172 && (16...31).contains(o[1]))
    }

    /// Alternating user/assistant turns that start with a user turn; empties dropped, same roles merged.
    static func normalize(turns: [AIChatTurn]) -> [AIChatTurn] {
        var out: [AIChatTurn] = []
        for t in turns where !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !t.images.isEmpty {
            if let last = out.last, last.role == t.role {
                out[out.count - 1].text += "\n\n" + t.text
                out[out.count - 1].images += t.images
            } else {
                out.append(t)
            }
        }
        while let f = out.first, f.role != .user { out.removeFirst() }
        return out
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 120
        c.timeoutIntervalForResource = 900
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    static func errorMessage(from data: Data) -> String {
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let e = o["error"] as? [String: Any], let m = e["message"] as? String { return m }
            if let e = o["error"] as? String { return e }
            if let m = o["message"] as? String { return m }
        }
        if let a = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let e = a.first?["error"] as? [String: Any], let m = e["message"] as? String { return m }
        return String(decoding: data.prefix(400), as: UTF8.self)
    }

    /// Line-oriented SSE reader. Each `data:` line is dispatched on its own (all three APIs send one JSON object per data line).
    static func stream(_ provider: AIProvider, _ r: AIRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        if let cli = provider as? AntigravityProvider { return cli.stream(r) }
        return AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let req = try provider.buildRequest(r)
                    let (bytes, resp) = try await session.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse else { throw AIError.decode("no HTTP response") }
                    if !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await b in bytes { body.append(b); if body.count > 8000 { break } }
                        throw AIError.http(http.statusCode, errorMessage(from: body))
                    }
                    var reader = SSEReader(decoder: provider.makeDecoder())
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        for ev in try reader.feed(line: line) { cont.yield(ev) }
                    }
                    cont.finish()
                } catch is CancellationError {
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// Runs a request to completion and returns the whole text (used for map/reduce and the connection test).
    static func complete(_ provider: AIProvider, _ r: AIRequest) async throws -> (text: String, stop: AIStop?) {
        var text = ""
        var stop: AIStop?
        for try await ev in stream(provider, r) {
            switch ev {
            case .text(let t): text += t
            case .stop(let s): stop = s
            case .info: break
            }
        }
        return (text, stop)
    }

    static func listModels(_ provider: AIProvider) async throws -> [String] {
        if let cli = provider as? AntigravityProvider { return try await cli.listModels() }
        let (data, resp) = try await session.data(for: provider.modelsRequest())
        guard let http = resp as? HTTPURLResponse else { throw AIError.decode("no HTTP response") }
        guard (200..<300).contains(http.statusCode) else { throw AIError.http(http.statusCode, errorMessage(from: data)) }
        return try provider.parseModels(data)
    }

    static func json(_ o: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func object(_ s: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
    }
}

// MARK: - Anthropic (raw HTTPS, Messages API + SSE)

struct AnthropicProvider: AIProvider {
    static let apiVersion = "2026-10-21"
    static let fallbackBeta = "server-side-fallback-2026-07-01"

    let apiKey: String
    let baseURL: String
    var kind: AIProviderKind { .anthropic }
    var requiresKey: Bool { true }
    var isLocalEndpoint: Bool { AIHTTP.isLocal(baseURL) }

    /// Models that take `thinking: {type: "adaptive"}` and `output_config.effort`.
    static func supportsAdaptive(_ model: String) -> Bool {
        ["claude-opus-5", "claude-sonnet-5", "claude-haiku-5", "claude-fable-5", "claude-mythos-5",
         "claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8", "claude-sonnet-4-6"].contains { model.hasPrefix($0) }
    }
    /// Models for which the server-side refusal fallback (`fallbacks: "default"`) is requested.
    static func supportsFallback(_ model: String) -> Bool {
        ["claude-opus-5", "claude-sonnet-5-5", "claude-fable-5", "claude-mythos-5"].contains { model.hasPrefix($0) }
    }

    func requestBody(_ r: AIRequest) throws -> [String: Any] {
        var body: [String: Any] = [
            "model": r.model,
            "max_tokens": r.maxTokens,
            "stream": true,
            // Cache the (large, stable) system prompt.
            "system": [["type": "text", "text": r.system, "cache_control": ["type": "ephemeral"]]],
            "messages": AIHTTP.normalize(turns: r.turns).map { t -> [String: Any] in
                guard !t.images.isEmpty else { return ["role": t.role.rawValue, "content": t.text] }
                var blocks: [[String: Any]] = t.images.map {
                    ["type": "image", "source": ["type": "base64", "media_type": $0.mediaType, "data": $0.data.base64EncodedString()]]
                }
                blocks.append(["type": "text", "text": t.text.isEmpty ? "(see the attached image)" : t.text])
                return ["role": t.role.rawValue, "content": blocks]
            },
        ]
        if Self.supportsAdaptive(r.model) {
            body["thinking"] = ["type": "adaptive"]
            if r.model.contains("-5") { body["output_config"] = ["effort": "medium"] }
        }
        if Self.supportsFallback(r.model) { body["fallbacks"] = "default" }
        return body   // never temperature / top_p / top_k
    }

    func buildRequest(_ r: AIRequest) throws -> URLRequest {
        var req = URLRequest(url: try AIHTTP.url(AIHTTP.normalize(baseURL) + "/v1/messages"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        if Self.supportsFallback(r.model) { req.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta") }
        req.setValue("text/event-stream", forHTTPHeaderField: "accept")
        req.httpBody = try AIHTTP.json(requestBody(r))
        return req
    }

    func makeDecoder() -> AIStreamDecoder { AnthropicDecoder() }

    func modelsRequest() throws -> URLRequest {
        var req = URLRequest(url: try AIHTTP.url(AIHTTP.normalize(baseURL) + "/v1/models?limit=100"))
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        return req
    }

    func parseModels(_ data: Data) throws -> [String] {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let arr = o["data"] as? [[String: Any]] else {
            throw AIError.decode("model list")
        }
        return arr.compactMap { $0["id"] as? String }
    }
}

struct AnthropicDecoder: AIStreamDecoder {
    mutating func consume(event: String?, data: String) throws -> [AIStreamEvent] {
        guard let o = AIHTTP.object(data), let type = o["type"] as? String else { return [] }
        switch type {
        case "content_block_start":
            guard let b = o["content_block"] as? [String: Any], let bt = b["type"] as? String else { return [] }
            if bt == "text", let t = b["text"] as? String, !t.isEmpty { return [.text(t)] }
            if bt == "fallback" {
                let to = (b["to"] as? [String: Any])?["model"] as? String ?? "fallback model"
                let from = (b["from"] as? [String: Any])?["model"] as? String ?? "the requested model"
                return [.info("\(from) declined this request; \(to) answered instead (server-side fallback).")]
            }
            return []
        case "content_block_delta":
            if let d = o["delta"] as? [String: Any], d["type"] as? String == "text_delta", let t = d["text"] as? String { return [.text(t)] }
            return []   // thinking_delta / signature_delta / input_json_delta are not shown
        case "message_delta":
            guard let d = o["delta"] as? [String: Any], let sr = d["stop_reason"] as? String else { return [] }
            switch sr {
            case "end_turn", "stop_sequence": return [.stop(.endTurn)]
            case "max_tokens": return [.stop(.maxTokens)]
            case "refusal":
                let sd = (d["stop_details"] as? [String: Any]) ?? (o["stop_details"] as? [String: Any])
                let msg = [sd?["category"] as? String, sd?["explanation"] as? String].compactMap { $0 }.joined(separator: ": ")
                return [.stop(.refusal(msg.isEmpty ? nil : msg))]
            default: return [.stop(.other(sr))]
            }
        case "error":
            let e = o["error"] as? [String: Any]
            throw AIError.remote("\(e?["type"] as? String ?? "error"): \(e?["message"] as? String ?? data)")
        default:
            return []   // message_start, ping, content_block_stop, message_stop
        }
    }
}

// MARK: - OpenAI-compatible (/v1/chat/completions)

struct OpenAICompatProvider: AIProvider {
    let apiKey: String
    let baseURL: String
    var kind: AIProviderKind { .openai }
    var requiresKey: Bool { !isLocalEndpoint }
    var isLocalEndpoint: Bool { AIHTTP.isLocal(baseURL) }

    func requestBody(_ r: AIRequest) -> [String: Any] {
        var msgs: [[String: Any]] = [["role": "system", "content": r.system]]
        msgs += AIHTTP.normalize(turns: r.turns).map { t -> [String: Any] in
            guard !t.images.isEmpty else { return ["role": t.role.rawValue, "content": t.text] }
            var parts: [[String: Any]] = [["type": "text", "text": t.text.isEmpty ? "(see the attached image)" : t.text]]
            parts += t.images.map { ["type": "image_url", "image_url": ["url": "data:\($0.mediaType);base64,\($0.data.base64EncodedString())"]] }
            return ["role": t.role.rawValue, "content": parts]
        }
        return ["model": r.model, "stream": true, "messages": msgs]
    }

    func buildRequest(_ r: AIRequest) throws -> URLRequest {
        var req = URLRequest(url: try AIHTTP.url(AIHTTP.normalize(baseURL) + "/chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization") }
        req.httpBody = try AIHTTP.json(requestBody(r))
        return req
    }

    func makeDecoder() -> AIStreamDecoder { OpenAIDecoder() }

    func modelsRequest() throws -> URLRequest {
        var req = URLRequest(url: try AIHTTP.url(AIHTTP.normalize(baseURL) + "/models"))
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization") }
        return req
    }

    func parseModels(_ data: Data) throws -> [String] {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let arr = o["data"] as? [[String: Any]] else {
            throw AIError.decode("model list")
        }
        return arr.compactMap { $0["id"] as? String }.sorted()
    }
}

struct OpenAIDecoder: AIStreamDecoder {
    mutating func consume(event: String?, data: String) throws -> [AIStreamEvent] {
        if data == "[DONE]" { return [] }
        guard let o = AIHTTP.object(data) else { return [] }
        if let e = o["error"] as? [String: Any] { throw AIError.remote(e["message"] as? String ?? data) }
        if let e = o["error"] as? String { throw AIError.remote(e) }
        guard let choice = (o["choices"] as? [[String: Any]])?.first else { return [] }
        var out: [AIStreamEvent] = []
        if let d = choice["delta"] as? [String: Any] {
            if let t = d["content"] as? String, !t.isEmpty { out.append(.text(t)) }
            if let r = d["refusal"] as? String, !r.isEmpty { out.append(.stop(.refusal(r))) }
        }
        if let f = choice["finish_reason"] as? String {
            switch f {
            case "stop": out.append(.stop(.endTurn))
            case "length": out.append(.stop(.maxTokens))
            case "content_filter": out.append(.stop(.refusal("content filter")))
            default: out.append(.stop(.other(f)))
            }
        }
        return out
    }
}

// MARK: - Google Gemini (beta: endpoint verified in Google's docs; alt=sse + x-goog-api-key not exercised live)

struct GeminiProvider: AIProvider {
    let apiKey: String
    let baseURL: String
    var kind: AIProviderKind { .gemini }
    var requiresKey: Bool { true }
    var isLocalEndpoint: Bool { AIHTTP.isLocal(baseURL) }

    func requestBody(_ r: AIRequest) -> [String: Any] {
        [
            "systemInstruction": ["parts": [["text": r.system]]],
            "contents": AIHTTP.normalize(turns: r.turns).map {
                ["role": $0.role == .user ? "user" : "model",
                 "parts": $0.images.map { ["inline_data": ["mime_type": $0.mediaType, "data": $0.data.base64EncodedString()]] } + [["text": $0.text]]] as [String: Any]
            },
            "generationConfig": ["maxOutputTokens": min(r.maxTokens, 8192)],
        ]
    }

    func buildRequest(_ r: AIRequest) throws -> URLRequest {
        let model = r.model.hasPrefix("models/") ? String(r.model.dropFirst(7)) : r.model
        var req = URLRequest(url: try AIHTTP.url(AIHTTP.normalize(baseURL) + "/v1beta/models/\(model):streamGenerateContent?alt=sse"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try AIHTTP.json(requestBody(r))
        return req
    }

    func makeDecoder() -> AIStreamDecoder { GeminiDecoder() }

    func modelsRequest() throws -> URLRequest {
        var req = URLRequest(url: try AIHTTP.url(AIHTTP.normalize(baseURL) + "/v1beta/models?pageSize=200"))
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return req
    }

    func parseModels(_ data: Data) throws -> [String] {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let arr = o["models"] as? [[String: Any]] else {
            throw AIError.decode("model list")
        }
        return arr.compactMap { m -> String? in
            guard let n = m["name"] as? String else { return nil }
            if let methods = m["supportedGenerationMethods"] as? [String], !methods.contains("generateContent") { return nil }
            return n.hasPrefix("models/") ? String(n.dropFirst(7)) : n
        }
    }
}

struct GeminiDecoder: AIStreamDecoder {
    mutating func consume(event: String?, data: String) throws -> [AIStreamEvent] {
        guard let o = AIHTTP.object(data) else { return [] }
        if let e = o["error"] as? [String: Any] { throw AIError.remote(e["message"] as? String ?? data) }
        var out: [AIStreamEvent] = []
        if let pf = o["promptFeedback"] as? [String: Any], let br = pf["blockReason"] as? String {
            return [.stop(.refusal("prompt blocked: \(br)"))]
        }
        guard let cand = (o["candidates"] as? [[String: Any]])?.first else { return [] }
        if let parts = (cand["content"] as? [String: Any])?["parts"] as? [[String: Any]] {
            for p in parts where p["thought"] as? Bool != true {
                if let t = p["text"] as? String, !t.isEmpty { out.append(.text(t)) }
            }
        }
        if let f = cand["finishReason"] as? String, f != "FINISH_REASON_UNSPECIFIED" {
            switch f {
            case "STOP": out.append(.stop(.endTurn))
            case "MAX_TOKENS": out.append(.stop(.maxTokens))
            case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII": out.append(.stop(.refusal(f)))
            default: out.append(.stop(.other(f)))
            }
        }
        return out
    }
}
