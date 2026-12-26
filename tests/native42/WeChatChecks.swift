import Foundation

// Public article index: wechat-article/wechat-article-exporter, samples/.
// The fixture folder is optional and never contains user records.
@main enum WeChatChecks {
    static let links = [
        "https://mp.weixin.qq.com/s/KDWh_qGpFN5Vu1TR9t30Mw",
        "https://mp.weixin.qq.com/s/tr38EieqyftubIx2FMWUWw",
        "https://mp.weixin.qq.com/s/o0tunrGKXwJxw4LZujRQdg",
        "https://mp.weixin.qq.com/s/WCRB9bOQkbmbOhzV_VIgTQ",
        "https://mp.weixin.qq.com/s/JJyPUpHLM2bGvfk5FNvTUA",
        "https://mp.weixin.qq.com/s/cTE_F-n1b2Vav4NdyrT3WA"
    ]
    static func main() async throws {
        if CommandLine.arguments.count>2 {
            let root=URL(fileURLWithPath:CommandLine.arguments[2])
            let sizes=["art1":2112,"art2":10796,"art3":2795,"art4":824,"text":1000,"text2":134,"text3":333,"text4":111,"photo":472,"photo2":882,"photo3":106,"photo4":329,"photo5":1594,"gone":0,"unavailable":0,"verification":0]
            for key in sizes.keys.sorted() {
                let data=try Data(contentsOf:root.appendingPathComponent(key+".html"))
                do {
                    let page=try PageText.parse(data,URL(string:links[0])!).page
                    let kind=key.hasPrefix("art") ? "WeChat article" : (key.hasPrefix("photo") ? "WeChat photo caption" : "WeChat text post")
                    guard sizes[key]==page.body.count, page.kind==kind else { throw ThinkingError("Unexpected result for \(key)") }
                    print("PASS",key,data.count,page.kind,page.body.count)
                } catch let error as MissingSourceText {
                    guard sizes[key]==0,error.problem==(key=="verification" ? .verification : .unavailable) else { throw error }
                    print("PASS",key,error.problem)
                }
            }
            return
        }
        for link in links {
            do {
                let file=SourceFile(id:"public",url:URL(string:link)!,kind:"Link")
                let page=try await SourceReader().extract(file)
                print(link,page.kind,page.body.count)
            } catch let e as MissingSourceText {
                print(link,e.problem.rawValue)
            } catch { print(link,error.localizedDescription) }
            fflush(stdout)
            try await Task.sleep(for:.seconds(2))
        }
    }
}
