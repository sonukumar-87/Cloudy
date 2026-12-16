import Foundation

public enum ModelAccess: Sendable, Equatable {
    case available, otherModels, invalid, restricted, limited, offline, server, invalidReply
    public var authenticated: Bool { self == .available || self == .otherModels }

    public var message: String {
        switch self {
        case .available: "Key accepted. The selected model is listed."
        case .otherModels: "Key accepted. The selected model wasn’t listed. Check model access."
        case .invalid: "The API rejected this key. Check the value and try again."
        case .restricted: "This key can’t list models. Check its project permissions."
        case .limited: "Rate limit or quota reached. Check the API account and retry later."
        case .offline: "Couldn’t connect. Check your network and try again."
        case .server: "The API is temporarily unavailable. Try again later."
        case .invalidReply: "Couldn’t confirm access from the server’s reply."
        }
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum ModelProbe {
    static let endpoint = URL(string: "https://api.openai.com/v1/models")!
    private struct List: Decodable {
        struct Entry: Decodable { let id: String }
        let data: [Entry]
    }
    static func classify(_ status: Int, body: Data, model: String) -> ModelAccess {
        switch status {
        case 200:
            guard let list = try? JSONDecoder().decode(List.self, from: body) else { return .invalidReply }
            return list.data.contains { $0.id == model } ? .available : .otherModels
        case 401: return .invalid
        case 403: return .restricted
        case 429: return .limited
        case 500...599: return .server
        default: return .invalidReply
        }
    }

    static func check(_ key: String, model: String) async throws -> ModelAccess {
        try await fetch(key, model:model).access
    }

    static func catalog(_ status:Int, body:Data, model:String) -> ModelCatalog {
        let access = classify(status,body:body,model:model)
        guard access.authenticated, let response = try? JSONDecoder().decode(List.self,from:body) else {
            return ModelCatalog(ids:[],access:access)
        }
        return ModelCatalog(ids:response.data.map(\.id),access:access)
    }

    static func fetch(_ key:String,model:String) async throws -> ModelCatalog {
        try CredentialVault.validate(key)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard response.url == endpoint, data.count <= 4_194_304, let http = response as? HTTPURLResponse else {
                return ModelCatalog(ids:[],access:.invalidReply)
            }
            return catalog(http.statusCode,body:data,model:model)
        } catch {
            try Task.checkCancellation()
            return ModelCatalog(ids:[],access:.offline)
        }
    }
}

/// Model IDs stay in memory. A returned ID is not a guarantee of endpoint support.
public struct ModelCatalog: Sendable {
    public let ids: [String]
    public let access: ModelAccess
    public init(ids:[String],access:ModelAccess) {
        self.ids = Array(Set(ids.filter { SettingsRegistry.rows["agent"]?.accepts($0) == true })).sorted()
        self.access = access
    }
    public static var presets: ModelCatalog {
        let defaults = ModelDefaults.current
        return ModelCatalog(ids:[defaults.agent,defaults.voice,defaults.transcription] + defaults.fastModels + defaults.ultraModels,
                            access:.offline)
    }
    public func choices(for role:String, search:String = "") -> [String] {
        let query = search.trimmingCharacters(in:.whitespacesAndNewlines)
        let filtered = ids.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) ||
            Self.name($0).localizedCaseInsensitiveContains(query) }
        func prefers(_ id:String) -> Bool {
            if role == "voice" { return id.contains("realtime") }
            if role == "transcribe" { return id.contains("transcrib") || id.contains("whisper") }
            return (id.hasPrefix("gpt-") || id.hasPrefix("o")) &&
                !["image","realtime","tts","transcrib","audio","embedding"].contains(where:id.contains)
        }
        return filtered.filter(prefers) + filtered.filter { !prefers($0) }
    }
    public static func name(_ id:String) -> String {
        guard id.hasPrefix("gpt-") else { return id }
        return "GPT " + id.dropFirst(4).split(separator:"-").map { part in
            part.uppercased() == "TTS" ? "TTS" : part.capitalized
        }.joined(separator:" ")
    }
}

extension CredentialVault {
    public func models() async throws -> ModelCatalog {
        try await ModelProbe.fetch(load(),model:"")
    }
}
