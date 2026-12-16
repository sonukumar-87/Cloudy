import Foundation

public struct VoiceSignalingFailure:LocalizedError {
    public let errorDescription:String?
    init(stage:String,status:Int,body:Data) {
        // The server may reflect request content. Return only the HTTP status,
        // a public API field and a fixed diagnosis, never the server's message.
        let json = try? JSONSerialization.jsonObject(with:body) as? [String:Any]
        let info = json?["error"] as? [String:Any]
        let message = (info?["message"] as? String ?? "").lowercased()
        let field = info?["param"] as? String ?? ""
        let code = info?["code"] as? String ?? ""
        let known = ["missing_required_parameter","unknown_parameter","invalid_value","invalid_type","model_not_found","invalid_sdp","unsupported_value","invalid_request_error","unsupported_model"]
        let fields = ["silence_duration_ms","prefix_padding_ms","threshold","turn_detection","noise_reduction","transcription.model","audio.input.format","session.type","session.audio","sdp","model","offer","opus","codec","audio","session"]
        let short = fields.first { field.contains($0) } ?? fields.first { message.contains($0) }
        let hint = ["not supported","unsupported","deprecated","not allowed","invalid","missing","expected","must be","required","not found"].first { message.contains($0) }
        errorDescription = (["Voice \(stage) HTTP \(status)",known.contains(code) ? code : nil,short,hint] as [String?]).compactMap{$0}.joined(separator:" · ")
    }
}

/// Native signaling only. The WebKit process receives SDP, never credentials.
extension CredentialVault {
    public static let rtcTranscriptionModel = "gpt-transcribe"
    public static let vadThreshold = 0.50
    public static let vadSilenceMS = 420
    static func callConfiguration() -> [String:Any] {
        ["type":"transcription","audio":["input":[
            "transcription":["model":rtcTranscriptionModel],
            "noise_reduction":["type":"near_field"],
            "turn_detection":["type":"server_vad","threshold":vadThreshold,
                              "prefix_padding_ms":300,"silence_duration_ms":vadSilenceMS] as [String:Any]
        ] as [String:Any]]]
    }
    private static let signalSession:URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.urlCredentialStorage = nil
        c.timeoutIntervalForRequest = 8
        c.timeoutIntervalForResource = 12
        return URLSession(configuration:c,delegate:NoRedirect(),delegateQueue:nil)
    }()
    public func answerRTC(_ offer:String) async throws -> String {
        guard offer.hasPrefix("v=0"), offer.contains("m=audio"),offer.contains("m=application"),offer.utf8.count <= 65000 else { throw ComposerFailure.malformed }
        func post(_ path:String,_ token:String,_ type:String,_ body:Data) async throws -> Data {
            try Task.checkCancellation()
            let url = URL(string:"https://api.openai.com/v1/realtime/"+path)!
            var request = URLRequest(url:url)
            request.httpMethod = "POST"
            request.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
            request.setValue(type,forHTTPHeaderField:"Content-Type")
            let (data,response) = try await Self.signalSession.upload(for:request,from:body)
            guard let http = response as? HTTPURLResponse, http.url == url,data.count < 256_000 else { throw ComposerFailure.malformed }
            switch http.statusCode {
            case 200...299: return data
            case 401,403: throw ComposerFailure.forbidden
            case 429: throw ComposerFailure.limited
            case 500...599: throw ComposerFailure.service
            default: throw VoiceSignalingFailure(stage:path == "calls" ? "call" : "configuration",status:http.statusCode,body:data)
            }
        }
        let json = try JSONSerialization.data(withJSONObject:["session":Self.callConfiguration()])
        let data = try await post("client_secrets",load(),"application/json",json)
        struct Grant:Decodable { let value:String }
        guard let token = try? JSONDecoder().decode(Grant.self,from:data).value, !token.isEmpty else { throw ComposerFailure.malformed }
        let bytes = try await post("calls",token,"application/sdp",Data(offer.utf8))
        guard let answer = String(data:bytes,encoding:.utf8), answer.hasPrefix("v=0"), answer.contains("m=audio"),answer.contains("m=application") else { throw ComposerFailure.malformed }
        return answer
    }
}
