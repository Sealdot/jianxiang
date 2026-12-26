import SwiftUI
import WebKit

struct ArticleTarget: Identifiable {
    let row: LibraryRow
    let file: SourceFile
    var id: String { row.id + "/" + file.id }
    static func waiting(_ rows:[LibraryRow]) -> [Self] {
        rows.flatMap { row in row.importLinks.map { Self(row:row,file:$0) } }
    }
}

// Render only on an explicit user action. Never share this store with URLSession,
// the analysis provider, another article, or the user's normal browser.
@MainActor final class ArticleBrowser: NSObject, ObservableObject, WKNavigationDelegate {
    let original:URL
    let web:WKWebView
    @Published var preview:SourcePage?
    @Published var status="Opening article…"
    @Published var busy=false
    private var generation=0
    private var scan:Task<Void,Never>?
    private var inspected:URL?

    init(original:URL) {
        self.original=original
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically=false
        config.mediaTypesRequiringUserActionForPlayback = .all
        web=WKWebView(frame:.zero,configuration:config)
        super.init()
        web.navigationDelegate=self
        web.allowsLinkPreview=false
    }
    func open() {
        guard WeChatPage.identity(original) != nil else { status="Open the original in WeChat instead.";return }
        reset()
        busy=true
        web.load(URLRequest(url:original,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:25))
    }
    private func reset() {
        generation+=1
        scan?.cancel()
        preview=nil
        inspected=nil
    }
    func stop() { reset();web.stopLoading() }

    func webView(_ view:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping (WKNavigationActionPolicy)->Void) {
        guard let frame=action.targetFrame,let url=action.request.url,!action.shouldPerformDownload else {
            decisionHandler(.cancel);return
        }
        // Embedded verification widgets can be cross-origin. Never read those frames.
        if !frame.isMainFrame {
            decisionHandler((url.scheme=="https" || url.absoluteString=="about:blank") ? .allow : .cancel)
            return
        }
        let allowed=WeChatPage.matches(url,original:original) || WeChatPage.isChallenge(url)
        if !allowed { status="Only the saved article can be imported.";busy=false }
        decisionHandler(allowed ? .allow : .cancel)
    }
    func webView(_ view:WKWebView,didStartProvisionalNavigation navigation:WKNavigation!) {
        reset();busy=true;status="Opening article…"
    }
    func webView(_ view:WKWebView,didFinish navigation:WKNavigation!) { inspect() }
    func webView(_ view:WKWebView,didFail navigation:WKNavigation!,withError error:Error) { failed(error) }
    func webView(_ view:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ view:WKWebView) {
        reset();busy=false;status="The page closed. Reopen the article to try again."
    }
    private func failed(_ error:Error) {
        if (error as? URLError)?.code == .cancelled { return }
        reset();busy=false;status="Couldn’t open this article. Try again or add screenshots from WeChat."
    }

    // Read a small, visible main-frame projection in an isolated content world.
    // No raw HTML, script data, links, inputs or browser credentials cross over.
    static let projection = #"""
    (() => {
      function visible(el) {
        if (!el || !el.getClientRects().length) return false;
        for (let n=el; n; n=n.parentElement) {
          const css=getComputedStyle(n);
          if (css.display==='none' || css.visibility!=='visible' || css.opacity==='0') return false;
        }
        return true;
      }
      const get = id => document.getElementById(id);
      if (visible(get('js_verify')) || visible(document.querySelector('.weui-msg__title, #captcha, #login-form'))) return null;
      const text=get('js_text_desc'), photo=get('js_share_content_page_hd');
      const root=text || (photo ? document.querySelector('#js_base_container .share_notice_inner, #js_base_container .rich_media_content, #js_base_container .js_underline_content') : get('js_content'));
      if (!visible(root) || root.querySelector('form, input, textarea, [contenteditable=true]')) return null;
      const heading=get('activity-name') || get('js_text_title') || document.querySelector('h1');
      const title=(heading?.innerText || document.title || '').trim().slice(0,200);
      const kind=text ? 'WeChat text post' : photo ? 'WeChat photo caption' : 'WeChat article';
      return {title,kind,body:root.innerText.trim().slice(0,48001),href:location.href};
    })()
    """#

    func inspect() {
        reset()
        guard let url=web.url,WeChatPage.matches(url,original:original) else {
            busy=false;status="Complete verification above. If the article stays blocked, add screenshots from WeChat."
            return
        }
        busy=true
        let token=generation
        scan=Task { [weak self] in
            guard let self else { return }
            defer { if token==generation { busy=false } }
            for delay in [0,500,1200] {
                if delay>0 { try? await Task.sleep(for:.milliseconds(delay)) }
                guard !Task.isCancelled,token==generation else { return }
                let result=try? await web.evaluateJavaScript(Self.projection,in:nil,contentWorld:.defaultClient)
                guard !Task.isCancelled,token==generation else { return }
                if let dict=result as? [String:String],let raw=dict["href"],let actual=URL(string:raw),
                   WeChatPage.matches(actual,original:original),let current=web.url,WeChatPage.matches(current,original:original),
                   let body=dict["body"],let kind=dict["kind"],let title=dict["title"],
                   let page=try? WeChatPage.page(title:title,body:body,kind:kind) {
                    inspected=actual
                    preview=page
                    status="Check the title and excerpt before importing."
                    return
                }
            }
            status="No visible article yet. Finish verification, then check again. You can also add screenshots from WeChat."
        }
    }
    var verifiedURL:URL? {
        guard let current=web.url,WeChatPage.matches(current,original:original),!web.isLoading else { return nil }
        return inspected
    }
}
private struct ArticleWebView:UIViewRepresentable {
    let browser:ArticleBrowser
    func makeUIView(context:Context)->WKWebView { browser.web }
    func updateUIView(_ uiView:WKWebView,context:Context) {}
}

struct ArticleQueue:View {
    @Environment(\.dismiss) private var dismiss
    let targets:[ArticleTarget]
    @State private var position=0
    var body:some View {
        NavigationStack {
            if targets.indices.contains(position) {
                let target=targets[position]
                ArticleImport(target:target,more:position+1<targets.count) {
                    if position+1<targets.count { position+=1 } else { dismiss() }
                }
                .id(target.id)
                .navigationTitle(targets.count==1 ? "mp.weixin.qq.com" : "WeChat · \(position+1) of \(targets.count)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("Close") { dismiss() } }
                    if position+1<targets.count {
                        ToolbarItem(placement:.primaryAction) { Button("Skip") { position+=1 } }
                    }
                }
            } else { Text("No waiting articles.").onAppear { dismiss() } }
        }
    }
}
private struct ArticleImport:View {
    @EnvironmentObject var inbox:Inbox
    @EnvironmentObject var mind:ThinkingSession
    let target:ArticleTarget
    let more:Bool
    let next:()->Void
    @StateObject private var browser:ArticleBrowser
    @State private var error=""
    init(target:ArticleTarget,more:Bool,next:@escaping ()->Void) {
        self.target=target;self.more=more;self.next=next
        _browser=StateObject(wrappedValue:ArticleBrowser(original:target.file.url))
    }
    var body:some View {
        VStack(spacing:0) {
            ArticleWebView(browser:browser)
            Divider()
            VStack(alignment:.leading,spacing:9) {
                if let page=browser.preview {
                    Text(verbatim:page.title.isEmpty ? target.row.title : page.title).font(.headline).lineLimit(2)
                    Text(verbatim:page.body).font(.callout).lineLimit(3)
                    Text("\(page.body.count.formatted()) characters\(page.clipped ? " · truncated" : "") · Saves to this note. No AI request.").font(.footnote).foregroundStyle(.secondary)
                    if target.row.copy.pages[target.file.id] != nil {
                        Text("Replaces the previous extraction.").font(.footnote)
                    }
                    Button {
                        guard let url=browser.verifiedURL,let store=inbox.store else { browser.inspect();return }
                        do {
                            _ = try mind.importArticle(page,url:url,file:target.file,row:target.row,store:store)
                            inbox.refresh()
                            next()
                        } catch { self.error=error.localizedDescription }
                    } label:{ Text(more ? "Import & open next" : "Import text").frame(maxWidth:.infinity) }
                        .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("import-confirm")
                } else {
                    HStack {
                        if browser.busy { ProgressView() }
                        Text(browser.status).font(.callout)
                    }
                    if !browser.busy {
                        HStack {
                            Button("Check again") { browser.inspect() }.buttonStyle(.borderedProminent)
                            Button("Reload") { browser.open() }.buttonStyle(.bordered)
                        }
                    }
                }
                if !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.red) }
            }.frame(maxWidth:.infinity,alignment:.leading).padding().background(.regularMaterial)
        }.onAppear { browser.open() }.onDisappear { browser.stop() }
    }
}
