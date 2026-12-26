import Foundation
import PDFKit
import Vision
import ImageIO
import UniformTypeIdentifiers
import libxml2

extension SourceCopy {
    // A matching record in the destination can carry an old failure even
    // after a merge supplies its text. Only clear failures we can attribute.
    func reconciled(with sources: [SourceFile]) -> Self {
        var result = self
        for file in sources where additions?[file.id] != nil || confirmed?.contains(file.id) == true ||
            (sources.count == 1 && !supplement.isEmpty) {
            result.errors[file.id] = nil
            result.problems?[file.id] = nil
            result.manual?.remove(file.id)
        }
        return result
    }

    mutating func setOrder(_ sources: [SourceFile]) {
        let ids = sources.map(\.id)
        // A new URL detector may no longer return a historic inline ID.
        // Keep its previously saved page searchable without fetching it.
        order = ids + order.filter { !ids.contains($0) && pages[$0] != nil }
    }

    var addedIDs: [String] {
        order + (additions?.keys.filter { !order.contains($0) }.sorted() ?? [])
    }
    var addedText: [String] {
        ([supplement] + addedIDs.compactMap { additions?[$0] }).filter { !$0.isEmpty }
    }
    var ordered: [SourcePage] { order.compactMap { pages[$0] } }
    var title: String? { ordered.first { !$0.title.isEmpty }?.title }
    var preview:String {
        if let first = addedText.first { return first }
        guard let first=ordered.first else { return "" }
        if !first.title.isEmpty && first.body.hasPrefix(first.title+"\n") { return String(first.body.dropFirst(first.title.count+1)) }
        return first.body
    }
    var text: String {
        (addedText + ordered.map(\.savedText)).filter { !$0.isEmpty }.joined(separator:"\n\n")
    }
    var warning: String? { loadIssue ?? order.compactMap { errors[$0] }.first }
}
extension SourcePage {
    var savedText: String {
        body.hasPrefix(title+"\n") ? body : [title,body].filter { !$0.isEmpty }.joined(separator:"\n")
    }
}
struct SourceFile: Sendable {
    let id:String
    let url:URL
    let kind:String
    static func files(_ record:LocalRecord,_ parts:[ItemPart],_ store:LocalStore) -> [Self] {
        let legacy = record.kind != "item"
        let list = legacy ? [ItemPart(id:"legacy",kind:record.kind,position:0,url:record.url,filename:record.filename,mime:record.mime)] : parts
        var found:[Self] = list.compactMap { part in
            if part.kind=="link",let raw=part.url,let url=URL(string:raw) {
                return Self(id:part.id,url:url,kind:"Link")
            }
            let url = store.file(record,legacy ? "original" : "parts/" + part.id)
            if part.kind=="image" { return Self(id:part.id,url:url,kind:"Image") }
            if part.kind=="pdf" || part.mime=="application/pdf" || part.filename?.lowercased().hasSuffix(".pdf")==true {
                return Self(id:part.id,url:url,kind:"PDF")
            }
            return nil
        }
        // Pre-link manifests can contain URLs only in the original text. Stable
        // derived IDs let us cache these without rewriting the saved manifest.
        var seen=Set(found.filter { $0.kind=="Link" }.map { $0.url.absoluteString })
        let texts=legacy ? [record.text ?? ""] : parts.filter { $0.kind=="text" }.compactMap(\.text)
        for (index,text) in texts.enumerated() {
            for (offset,raw) in PhoneDraft.addresses(in:text).enumerated() where seen.insert(raw).inserted {
                if let url=URL(string:raw) {
                    found.append(Self(id:"inline-\(index)-\(offset)",url:url,kind:"Link"))
                }
            }
        }
        return found
    }
}
struct MissingSourceText:LocalizedError {
    let message:String
    let problem:SourceProblem
    init(_ text:String,_ problem:SourceProblem = .noText) { message=text;self.problem=problem }
    var errorDescription:String? { message }
}
struct SourceReader {
    typealias Download = (URL) async throws -> (Data, URL, String)
    var download:Download = PublicPage.fetch
    var describe:((Data) async throws -> String)?
    func extract(_ file:SourceFile) async throws -> SourcePage {
        try Task.checkCancellation()
        switch file.kind {
        case "Image":
            var text: String
            do { text = try BookOCR.readSource(file.url).text.trimmingCharacters(in: .whitespacesAndNewlines) }
            catch is BookOCR.Unavailable where describe != nil { text = "" }
            try Task.checkCancellation()
            if let describe {
                let jpg = try Self.thumbnail(file.url)
                let caption = try await describe(jpg)
                text = [text,caption].filter { !$0.isEmpty }.joined(separator:"\n\n")
                return SourcePage("",text,"Image · AI")
            }
            guard !text.isEmpty else { throw MissingSourceText("No readable text. Add a description or use a vision model.") }
            return SourcePage("",text,"Image text")
        case "PDF":
            return try Self.pdf(PDFDocument(url:file.url))
        default:
            let (data,url,mime) = try await download(file.url)
            if WeChatPage.trusted(file.url) {
                guard WeChatPage.trusted(url),["text/html","application/xhtml+xml",""].contains(mime) else { throw WeChatPage.missing }
                if WeChatPage.isChallenge(url) { throw WeChatPage.verification }
                guard url==file.url || WeChatPage.matches(url,original:file.url) else { throw WeChatPage.missing }
                return try PageText.parse(data,url).page
            }
            if mime == "application/pdf" || data.starts(with:Data("%PDF-".utf8)) { return try Self.pdf(PDFDocument(data:data)) }
            if mime=="text/vtt" || url.pathExtension.lowercased()=="vtt" { return try PageText.captions(data,"") }
            if mime=="text/plain", let text=String(data:data,encoding:.utf8), !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                return SourcePage("",text,"Text")
            }
            guard ["text/html","application/xhtml+xml",""].contains(mime) else { throw MissingSourceText("No readable web page. Paste the text or transcript.") }
            let result = try PageText.parse(data,url)
            if let track=result.track {
                let (captions,_,_) = try await download(track)
                return try PageText.captions(captions,result.page.title)
            }
            return result.page
        }
    }
    static func thumbnail(_ url:URL) throws -> Data {
        let out = NSMutableData()
        let options:[CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:1280]
        guard let src=CGImageSourceCreateWithURL(url as CFURL,nil),
              let image=CGImageSourceCreateThumbnailAtIndex(src,0,options as CFDictionary),
              let dest=CGImageDestinationCreateWithData(out,UTType.jpeg.identifier as CFString,1,nil) else { throw ThinkingError("Could not prepare this image.") }
        CGImageDestinationAddImage(dest,image,[kCGImageDestinationLossyCompressionQuality:0.78] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ThinkingError("Could not resize this image.") }
        return out as Data
    }
    static func pdf(_ doc:PDFDocument?) throws -> SourcePage {
        guard let doc, !doc.isLocked else { throw MissingSourceText("PDF is locked or unreadable. Import an unlocked copy.") }
        var text = "", missing = false
        for n in 0..<min(40,doc.pageCount) {
            try Task.checkCancellation()
            if text.count >= SourcePage.limit { missing = true; break }
            guard let page=doc.page(at:n) else { missing=true;continue }
            let part:String = try autoreleasepool {
                let raw = (page.string ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
                if !raw.isEmpty { return raw }
                // Draw the actual page into a bounded, opaque bitmap. Thumbnail APIs
                // can return an empty placeholder for scanned documents.
                guard let pdf=page.pageRef else { return "" }
                let frame=pdf.getBoxRect(.mediaBox)
                let w=frame.width,h=frame.height
                guard w.isFinite,h.isFinite,w>0,h>0 else { return "" }
                let rotated=pdf.rotationAngle % 180 != 0
                let scale=2200/max(w,h)
                guard scale.isFinite else { return "" }
                let width=max(1,Int((rotated ? h:w)*scale)),height=max(1,Int((rotated ? w:h)*scale))
                guard let ctx=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else { return "" }
                let target=CGRect(x:0,y:0,width:width,height:height)
                ctx.setFillColor(gray:1,alpha:1);ctx.fill(target)
                ctx.concatenate(pdf.getDrawingTransform(.mediaBox,rect:target,rotate:0,preserveAspectRatio:true))
                ctx.drawPDFPage(pdf)
                guard let cg=ctx.makeImage() else { return "" }
                return try BookOCR.readImage(cg).text
            }
            if part.isEmpty { missing=true } else { text += part + "\n\n" }
        }
        guard !text.isEmpty else { throw MissingSourceText("No readable PDF pages. Add text or a clearer scan.") }
        return SourcePage(doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String ?? "",text,"PDF",clipped:missing || doc.pageCount>40)
    }
}
