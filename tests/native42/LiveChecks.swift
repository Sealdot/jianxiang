import Foundation

// Optional live smoke test. No key, cookies, user links or library needed.
// Public sites may change access policy, structure or content over time.
@main enum LiveChecks {
    static func main() async {
        let samples=[
            ("WeChat","https://mp.weixin.qq.com/s/pyFzENxd7WHHcenZ3oIxrA"),
            ("Video","https://www.w3.org/WAI/perspective-videos/captions/"),
            ("Blog","https://www.swift.org/blog/announcing-swift-6/"),
            ("Blog","https://webkit.org/blog/15865/webkit-features-in-safari-18-0/"),
            ("Article","https://www.w3.org/WAI/fundamentals/accessibility-intro/"),
            ("PDF","https://www.w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf")
        ]
        for (kind,raw) in samples {
            do {
                let page=try await SourceReader().extract(.init(id:"public",url:URL(string:raw)!,kind:"Link"))
                print(kind,raw,page.kind,page.body.count,page.title.prefix(70))
            } catch { print(kind,raw,"NOT EXTRACTED",error.localizedDescription) }
        }
        for provider in ModelService.allCases where provider != .custom {
            do {
                var req=URLRequest(url:try provider.profile.endpoint("models"),timeoutInterval:12)
                req.httpMethod="GET"
                let (_,status)=try await PersonalGPT.request(req)
                print(provider.rawValue,"anonymous /models HTTP",status)
            } catch { print(provider.rawValue,PersonalGPT.networkError(error,probing:true).localizedDescription) }
        }
    }
}
