import Foundation
import CryptoKit

enum ModelService:String, CaseIterable, Codable {
    case openAI="OpenAI",deepSeek="DeepSeek",qwen="Qwen · Beijing",doubao="Doubao · Ark",custom="Custom (OpenAI compatible)"
    var base:String {
        switch self {
        case .openAI: return "https://api.openai.com/v1"
        case .deepSeek: return "https://api.deepseek.com"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .doubao: return "https://ark.cn-beijing.volces.com/api/v3"
        case .custom: return ""
        }
    }
    var model:String {
        switch self {
        case .openAI:return "gpt-5.4-mini"
        case .deepSeek:return "deepseek-v4-flash"
        case .qwen:return "qwen-plus"
        default:return ""
        }
    }
    var profile:ServiceProfile {
        switch self {
        case .openAI:return .init(service:self,vision:model,embedding:SemanticStamp.model)
        case .qwen:return .init(service:self,vision:"qwen3-vl-plus",embedding:"text-embedding-v4")
        default:return .init(service:self)
        }
    }
}
struct ServiceProfile:Equatable,Codable {
    var service:ModelService
    var customBase=""
    var vision=""
    var embedding=""
    var base:String { service == .custom ? customBase : service.base }
    var scope:String {
        guard service != .openAI else { return "" } // Keep existing 4.1 keychain account.
        return "." + SHA256.hash(data:Data((service.rawValue + "|" + base).utf8)).prefix(16).map {String(format:"%02x",$0)}.joined()
    }
    var vectorSpace:String { scope + embedding }
    var label:String { service == .custom ? (URL(string:base)?.host ?? "Custom provider") : service.rawValue }
    func endpoint(_ path:String) throws -> URL {
        guard let parts=URLComponents(string:base),parts.scheme=="https",let host=parts.host,host.contains("."),
              parts.user==nil,parts.password==nil,parts.query==nil,parts.fragment==nil,
              !base.contains("\\"),!base.contains("%"),!base.contains(" "),!base.contains("/../"),
              let url=parts.url else { throw ThinkingError("Enter an HTTPS base URL without credentials, query or fragment. Include the API version.") }
        return url.appendingPathComponent(path)
    }
    func validate() throws {
        _ = try endpoint("models")
        for value in [vision,embedding] where !value.isEmpty { try PersonalGPT.validate(model:value) }
    }
}
