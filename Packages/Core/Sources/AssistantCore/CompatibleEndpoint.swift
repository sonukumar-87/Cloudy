import Foundation

/// An explicitly chosen Chat Completions API root, including any version prefix.
/// Creating this value never probes a host. The caller supplies only the key for
/// this origin on each request. Nothing here reads or saves credentials.
///
/// Local examples assume the user has already started the compatible server:
/// Ollama at http://127.0.0.1:11434/v1 or LM Studio at http://127.0.0.1:1234/v1.
/// Use a server configured for unauthenticated loopback. Bearer tokens are
/// rejected on both local routes, including for a signed-in Ollama server.
public struct CompatibleEndpoint: Hashable, Sendable {
    public let baseURL: String
    /// True only for the loopback connection. The server can itself forward data.
    public let isLocal: Bool
    public static let openRouterBaseURL = "https://openrouter.ai/api/v1"
    public var isOpenRouter: Bool {
        baseURL == Self.openRouterBaseURL || baseURL == "https://openrouter.ai:443/api/v1"
    }

    /// A labeling hint for Ollama's explicit :cloud and :<size>-cloud tags.
    /// Aliases and arbitrary proxies can still route an unmarked model remotely.
    /// https://docs.ollama.com/cloud/models and https://ollama.com/library/gpt-oss/tags
    public static func isExplicitOllamaCloudModel(_ model: String) -> Bool {
        guard let tag = model.split(separator: "/").last?.split(separator: ":", maxSplits: 1),
              tag.count == 2 else { return false }
        let value = tag[1].lowercased()
        return value == "cloud" || value.hasSuffix("-cloud")
    }

    /// Only fixed messages leave the transport, including for non-HTTP failures.
    /// Raw errors, server messages and URLs may contain private request details.
    public enum Failure: LocalizedError, Sendable, Equatable {
        case endpoint, request, localKey, localAccess, access, unavailable, limited, tooLarge, malformed, incomplete, noOutput

        public var errorDescription: String? {
            switch self {
            case .endpoint: "Use an HTTPS API address or a loopback HTTP address with a port."
            case .request: "Check the model, prompt and attached images."
            case .localKey: "Leave the API key empty for a loopback server."
            case .localAccess: "The local server denied access. Choose a server that accepts unauthenticated requests from this Mac."
            case .access: "Check the provider key and model access."
            case .unavailable: "Couldn’t reach the model service. Check the API address and server."
            case .limited: "The model service reached a usage limit."
            case .tooLarge: "The model request or reply was too large."
            case .malformed: "The server didn’t return a compatible reply."
            case .incomplete: "The model didn’t finish the reply."
            case .noOutput: "The model returned no text."
            }
        }
    }

    public init(baseURL: String) throws {
        guard baseURL.utf8.count <= 2048,
              baseURL.utf8.allSatisfy({ (33...126).contains($0) }),
              !baseURL.contains("%"), !baseURL.contains("\\"),
              let parts = URLComponents(string: baseURL, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(),
              let host = parts.percentEncodedHost?.lowercased(),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { throw Failure.endpoint }

        // Reconstruct and compare the authority to reject alternate address
        // spellings, empty ports and ambiguous delimiters before using the URL.
        let authority = scheme + "://" + host + (parts.port.map { ":\($0)" } ?? "")
        var path = parts.percentEncodedPath
        guard baseURL.lowercased() == authority + path.lowercased(),
              path.allSatisfy({ $0.isLetter || $0.isNumber || "/-._~".contains($0) }),
              !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw Failure.endpoint }
        if path.hasSuffix("/") { path.removeLast() }

        if scheme == "http" {
            guard (host == "127.0.0.1" || host == "[::1]"), parts.port != nil else { throw Failure.endpoint }
            isLocal = true
        } else {
            guard scheme == "https", Self.hostedName(host) else { throw Failure.endpoint }
            isLocal = false
        }
        self.baseURL = authority + path
    }

    private static func hostedName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.count <= 253, labels.count >= 2, let suffix = labels.last,
              suffix.first?.isLetter == true, suffix != "localhost", suffix != "local" else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }

    private static func validModel(_ id: String) -> Bool {
        (1...512).contains(id.utf8.count) && id.utf8.allSatisfy { (33...126).contains($0) }
    }

    public struct Catalog: Sendable {
        public let text: [String]
        public let images: [String]
    }

    public func models(key: String?, requiresImages: Bool = false) async throws -> [String] {
        let choices = try await catalog(key: key)
        return requiresImages ? choices.images : choices.text
    }

    /// One public listing supports both picker modes without a second request.
    public func catalog(key: String?) async throws -> Catalog {
        try Task.checkCancellation()
        let request = try request(key: isOpenRouter ? nil : key, streaming: false)
        return try await perform(request) { bytes in
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.catalogLimit else { throw Failure.tooLarge }
                if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                data.append(byte)
            }
            guard let list = try? JSONDecoder().decode(CompatibleModels.self, from: data),
                  list.error == nil else { throw Failure.malformed }
            let valid = list.data.filter { Self.validModel($0.id) }
            guard !valid.isEmpty || list.data.isEmpty else { throw Failure.malformed }
            guard isOpenRouter else {
                let ids = Set(valid.map(\.id)).sorted()
                return Catalog(text: ids, images: ids)
            }
            var text = Set<String>(), images = Set<String>()
            for model in valid {
                // Even a visual step includes a text request and needs a text action.
                guard let spec = model.architecture, spec.input_modalities.contains("text"),
                      spec.output_modalities.contains("text") else { continue }
                text.insert(model.id)
                if spec.input_modalities.contains("image") { images.insert(model.id) }
            }
            return Catalog(text: text.sorted(), images: images.sorted())
        }
    }

    /// Pass JPEG frames oldest first, or an empty array for an ordinary text prompt.
    /// Each text delta is awaited immediately. Throwing from the consumer stops
    /// the request and propagates its error unchanged, even on the first command.
    public func stream(key: String?, model: String, instructions: String, input: String,
                       images: [Data], localThinking:Bool? = nil,
                       onDelta: @escaping @Sendable (String) async throws -> Void) async throws -> String {
        try Task.checkCancellation()
        if isOpenRouter && (key ?? "").isEmpty { throw Failure.access }
        var request = try request(key: key, streaming: true)
        guard input.utf8.count <= 128_000, instructions.utf8.count <= 128_000, images.count <= 16
        else { throw Failure.tooLarge }
        guard Self.validModel(model), !images.isEmpty || !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw Failure.request }
        var remaining = 20 * 1024 * 1024
        for image in images {
            guard image.starts(with: [0xff, 0xd8]) else { throw Failure.request }
            guard image.count <= remaining else { throw Failure.tooLarge }
            remaining -= image.count
        }
        let payload = CompatibleChat(model: model, instructions: instructions, input: input, images: images,
                                     thinking:isLocal ? localThinking:nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let body = try? encoder.encode(payload) else { throw Failure.request }
        request.httpBody = body
        return try await perform(request) { bytes in
            var stream = CompatibleStream()
            for try await byte in bytes {
                if let text = try stream.append(byte) {
                    try Task.checkCancellation()
                    do { try await onDelta(text) }
                    catch { throw ConsumerError(cause: error) }
                    try Task.checkCancellation()
                }
                if stream.done { break }
            }
            return try stream.finish()
        }
    }

    private static let catalogLimit = 8 * 1024 * 1024
    private struct ConsumerError: Error { let cause: any Error }

    private func request(key: String?, streaming: Bool) throws -> URLRequest {
        let path = streaming ? "/chat/completions" : "/models"
        guard let url = URL(string: baseURL + path, encodingInvalidCharacters: false) else { throw Failure.endpoint }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: streaming ? 120 : 15)
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue(streaming ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if let key, !key.isEmpty {
            guard !isLocal else { throw Failure.localKey }
            guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.access }
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        if streaming {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    // Scoped to the calling task so offline URLProtocol fixtures cannot affect other sessions.
    @TaskLocal static var protocolClass: URLProtocol.Type?

    /// A stalled loopback TCP handshake can take several seconds to time out.
    /// Watch the one request already in flight. A chat body is always nonempty,
    /// so once the upload starts, model loading gets the full request timeout.
    /// Catalog GETs have no upload signal, so wait for response headers instead.
    private func watchLocalConnection(_ session: URLSession, listing: Bool) -> Task<Void, Never>? {
        guard isLocal else { return nil }
        return Task {
            do { try await Task.sleep(for: listing ? .seconds(2) : .seconds(1)) }
            catch { return }
            for task in await session.allTasks {
                if task.countOfBytesSent <= 0, task.countOfBytesReceived <= 0, !Task.isCancelled {
                    task.cancel()
                }
            }
        }
    }

    private func perform<T: Sendable>(_ request: URLRequest,
                                      read: (URLSession.AsyncBytes) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForResource = request.httpMethod == "GET" ? 20 : 300
        if let fixture = Self.protocolClass { configuration.protocolClasses = [fixture] }
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        let opening = watchLocalConnection(session, listing: request.httpMethod == "GET")
        defer {
            opening?.cancel()
            session.invalidateAndCancel()
        }
        do {
            return try await withTaskCancellationHandler {
                let (bytes, response) = try await session.bytes(for: request)
                opening?.cancel()
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse, http.url == request.url else { throw Failure.unavailable }
                switch http.statusCode {
                case 200: break
                case 400, 422: throw Failure.request
                case 401, 403: throw isLocal ? Failure.localAccess : Failure.access
                case 413: throw Failure.tooLarge
                case 429: throw Failure.limited
                default: throw Failure.unavailable
                }
                let listing = request.httpMethod == "GET"
                guard http.mimeType?.lowercased() == (listing ? "application/json" : "text/event-stream")
                else { throw Failure.malformed }
                guard http.expectedContentLength <= (listing ? Self.catalogLimit : CompatibleStream.byteLimit)
                else { throw Failure.tooLarge }
                let result = try await read(bytes)
                try Task.checkCancellation()
                return result
            } onCancel: {
                session.invalidateAndCancel()
            }
        } catch let stop as ConsumerError {
            throw stop.cause
        } catch {
            try Task.checkCancellation()
            throw error as? Failure ?? Failure.unavailable
        }
    }
}

private struct CompatibleModels: Decodable {
    struct Architecture: Decodable {
        let input_modalities: [String]
        let output_modalities: [String]
    }
    struct Model: Decodable {
        let id: String
        let architecture: Architecture?
        private enum CodingKeys: CodingKey { case id, architecture }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            // Other compatible servers may use this field for unrelated metadata.
            architecture = try? values.decode(Architecture.self, forKey: .architecture)
        }
    }
    let data: [Model]
    let error: CompatibleErrorMarker?
}

/// Detect provider errors without retaining arbitrary diagnostic fields.
struct CompatibleErrorMarker: Decodable {}

private struct CompatibleChat: Encodable {
    let chat_template_kwargs:[String:Bool]?
    let temperature:Double?
    let model: String
    let stream = true
    let messages: [Message]

    struct Message: Encodable {
        let role: String
        let content: Content
    }

    enum Content: Encodable {
        case text(String)
        case parts([Part])

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let text): try container.encode(text)
            case .parts(let parts): try container.encode(parts)
            }
        }
    }

    struct Part: Encodable {
        struct Image: Encodable { let url: String }
        let type: String
        var text: String?
        var image_url: Image?
    }

    init(model: String, instructions: String, input: String, images: [Data],thinking:Bool?=nil) {
        chat_template_kwargs=thinking.map{["enable_thinking":$0]}
        // A managed planner chooses indexed controls. Sampling can yield
        // different decisions for the same verified state across retries.
        temperature=thinking == nil ? nil:0
        self.model = model
        var messages = [Message]()
        if !instructions.isEmpty { messages.append(Message(role: "system", content: .text(instructions))) }
        if images.isEmpty {
            messages.append(Message(role: "user", content: .text(input)))
        } else {
            var parts = [Part(type: "text", text: input)]
            for image in images {
                let url = "data:image/jpeg;base64," + image.base64EncodedString()
                parts.append(Part(type: "image_url", image_url: .init(url: url)))
            }
            messages.append(Message(role: "user", content: .parts(parts)))
        }
        self.messages = messages
    }
}
