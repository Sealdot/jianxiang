import Foundation
import CryptoKit
import NaturalLanguage

// Search the saved text of each part separately. These fields are local only.
// Neither the analysis excerpt nor its fingerprint includes lookup metadata.
struct LocalSearchField: Equatable, Sendable {
    let label: String
    let value: String
    let partID: String?
    var matched: String? = nil

    func snippet(_ range: Range<String.Index>, limit: Int) -> Self {
        let length = min(limit, value[range].prefix(limit).count)
        let head = min(limit == 640 ? 96 : 22, limit - length)
        var start = value.index(range.lowerBound, offsetBy: -head, limitedBy: value.startIndex) ?? value.startIndex
        let breaks: Set<Character> = ["\n","。","！","？","!","?","."]
        let prefix = value[start..<range.lowerBound]
        if let boundary = prefix.lastIndex(where: { breaks.contains($0) }) {
            start = value.index(after:boundary)
        } else if start != value.startIndex, let split = prefix.firstIndex(where:\.isWhitespace) {
            start = value.index(after:split)
        }
        while start < range.lowerBound && value[start].isWhitespace { start = value.index(after:start) }
        var end = value.index(start,offsetBy:limit,limitedBy:value.endIndex) ?? value.endIndex
        if limit < 640, range.upperBound < end,
           let newline = value[range.upperBound..<end].firstIndex(where:\.isNewline) {
            end = newline
        }
        return Self(label:label, value:String(value[start..<end]), partID:partID,
                    matched:String(value[range].prefix(length)))
    }

    func evidence(in note: NoteInput) -> Evidence {
        Evidence(id:note.id, title:note.title, passage:value, date:note.date,
                 partID:partID, field:label, matched:matched)
    }
}

struct RecallQuery {
    let phrases: [String]
    private static let punctuation = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"?？。!！“”\"「」‘’"))
    // Prefer a verbatim match. Strip question framing only as a second choice.
    init(_ raw: String) {
        let input = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !input.isEmpty else { phrases = []; return }
        var candidates = [input]
        var subject = input.trimmingCharacters(in:Self.punctuation)
        if let quote = input.range(of: #"[“「"]([^”」"]{2,})[”」"]"#, options:.regularExpression) {
            candidates.append(String(input[quote].dropFirst().dropLast()))
        }
        for pattern in [
            #"(?i)^(?:(?:what|where|when) (?:did i (?:write|save|say|read|note|learn)|do (?:i|we) know|(?:do|did) my notes say)(?: about)?|(?:find|show|tell|remind)(?: me)?(?: my)?(?: notes?)?(?: about| on| of)?|how (?:do i|can i|to) use|what (?:is|are))\s+"#,
            #"^(?:请问|请帮我找出|帮我找找|帮我找|请找出|我之前写的|我记录的|有关|关于)"#,
            #"(?:如何使用|怎么使用|怎么用|是什么|在哪里|在哪儿|有哪些|的笔记|的记录|的原文|的资料)$"#
        ] {
            subject = subject.replacingOccurrences(of:pattern, with:"", options:.regularExpression)
        }
        subject = subject.trimmingCharacters(in:Self.punctuation)
        if subject.count >= 2 {
            candidates.append(subject)
            let noun = subject.replacingOccurrences(of:#"(?i)^(?:the|a|an)\s+"#,with:"",options:.regularExpression)
            if noun.count >= 3 && input != subject { candidates.append(noun) }
        }
        var seen = Set<String>()
        phrases = candidates.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func locate(_ term: String, in value: String) -> Range<String.Index>? {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        if let found = value.range(of:term, options:options) { return found }
        // OCR often breaks a phrase across lines. Return the original characters.
        let phrase = term.contains(" ")
        guard phrase || term.first.map({ !$0.isASCII }) == true,
              value.rangeOfCharacter(from:.newlines) != nil else { return nil }
        if !phrase {
            guard term.utf8.count <= 72, term.range(of:#"^\p{Han}{2,24}$"#,options:.regularExpression) != nil else { return nil }
            let pattern = term.map(String.init).joined(separator:#"(?:\h*\R\h*)?"#)
            return value.range(of:pattern,options:.regularExpression)
        }
        let words = term.split(whereSeparator:\.isWhitespace)
        guard (2...16).contains(words.count) else { return nil }
        let pattern = words.map { NSRegularExpression.escapedPattern(for:String($0)) }.joined(separator:#"\s+"#)
        return value.range(of:pattern, options:[.regularExpression,.caseInsensitive])
    }

    func hit(in fields: [LocalSearchField], limit: Int = 108) -> LocalSearchField? {
        for phrase in phrases {
            for field in fields {
                if let range = Self.locate(phrase, in:field.value) { return field.snippet(range, limit:limit) }
            }
        }
        return nil
    }
}

// Derived data stays outside every record and its sync manifest. Never rewrite the source.
struct NoteInput: Sendable, Identifiable, Equatable {
    let id: String
    let date: Date?
    let title: String
    let text: String
    var fields: [LocalSearchField] = []
    var passages: [LocalSearchField] {
        fields.isEmpty && !text.isEmpty ? [.init(label:"Original text", value:text, partID:nil)] : fields
    }
    var excerpt: String { String(text.prefix(12000)) }
    var fingerprint: String { SHA256.hash(data: Data(text.utf8)).compactMap { String(format:"%02x",$0) }.joined() }
}

struct Thought: Codable, Equatable {
    let title: String
    let category: String
    let takeaway: String
    let topics: [String]
    let action: String
    let due: String
    static let categories = ["Idea", "Reference", "Task", "Meeting", "Journal", "Question", "Other"]
    var proposedDate: Date? {
        guard !due.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let day = formatter.date(from: due), formatter.string(from: day) == due else { return nil }
        return day
    }
}
struct Reading: Codable {
    let fingerprint: String
    let thought: Thought
    var semantic: SemanticStamp?
    var kept = false
    var actionDate: Date?
    var dismissed = false
    var done = false
}
struct Evidence: Codable, Identifiable, Equatable {
    let id: String
    let title: String
    let passage: String
    let date: Date?
    // Optional for question history saved before 4.3.
    var partID: String? = nil
    var field: String? = nil
    var matched: String? = nil
}
struct Revision: Codable, Equatable {
    let body: String
    let change: String
    let citations: [Int]
}
struct Round: Codable, Identifiable {
    var id = UUID()
    let question: String
    var time = Date()
    let sources: [Evidence]
    var revision: Revision?
    var cited: [Evidence] = []
    var saved = false
    var answer: String {
        revision?.body ?? sources.prefix(3).map(\.passage).joined(separator: "\n\n")
    }
}
struct Inquiry: Codable, Identifiable {
    var id = UUID()
    var topic: String?
    var included: [String]?
    // Optional for older saved conversations. The pair stays private to this
    // thread until the reader deliberately broadens its search.
    var comparisonIDs: [String]?
    var comparisonTerm: String?
    var comparisonByMeaning: Bool?
    var rounds: [Round] = []
    var title: String { rounds.first?.question ?? "New question" }
    var suggestions: [String] {
        let asked = Set(rounds.map { $0.question.lowercased() })
        return ["What evidence disagrees?", "What could I try next?"].filter { !asked.contains($0.lowercased()) }
    }
}
struct TopicRule: Codable {
    var name = ""
    var pinned = false
    var hidden = false
}
// Only IDs, consent scope and hashes are stored here. No queued text or credentials.
struct HistoryBatch: Codable, Identifiable {
    enum Status: String, Codable { case queued, sending, done, failed, skipped }
    struct Entry: Codable, Identifiable {
        let id: String
        let hash: String
        let captured: Date?
        var connectionOnly: Bool?
        var status: Status = .queued
        var reason: String?
        init(_ note: NoteInput) {
            id = note.id
            hash = note.fingerprint
            captured = note.date
        }
        func matches(_ note: NoteInput) -> Bool {
            id == note.id && captured == note.date && hash == note.fingerprint
        }
    }
    var id = UUID()
    let model: String
    let keep: Bool
    var entries: [Entry]
    var serviceScope: String?
    var withConnections: Bool?
    var connectionIssue: String?
    var pauseReason: String?
    var statusTitle: String {
        if !hasWork { return "Finished" }
        if entries.contains(where:{ $0.status == .failed && ($0.reason ?? "").contains("429") }) {
            return "Paused · API limit (429)"
        }
        return remaining == 0 ? "Review failed notes" : "Paused"
    }
    func count(_ status: Status) -> Int { entries.filter { $0.status == status }.count }
    var remaining: Int { count(.queued) }
    var successes: Int { count(.done) }
    var failed: Int { count(.failed) }
    var completed: Int { entries.count - remaining - count(.sending) }
    var hasWork: Bool { remaining + failed + count(.sending) > 0 }
    mutating func recoverUnconfirmed() {
        for i in entries.indices where entries[i].status == .sending {
            entries[i].status = .failed
            entries[i].reason = "Interrupted. The previous request may have been billed. Retry only if needed."
        }
    }
}

struct ThoughtState: Codable {
    // Optional for 4.1.0 libraries, including those with existing conversations.
    var batch: HistoryBatch?
    var hiddenComparisons: Set<String>?
    var excludedFromBatch: Set<String>?
    var readings: [String: Reading] = [:]
    var tags: [String: [String]] = [:]
    var rules: [String: TopicRule] = [:]
    var threads: [Inquiry] = []
    // Legacy automatic queues were approved for just one request per note.
    var semanticPreference: Bool?
    var wantsMeaning: Bool { semanticPreference ?? !automatic }
    var automatic = false
    var pending: [String: String] = [:]
    var model = ModelService.openAI.model
    var provider: ServiceProfile?
    var profile: ServiceProfile { provider ?? ModelService.openAI.profile }
    var autoReadLinks: Bool?
    var sourceRun: SourceRun?
    var analyzeSources: Bool?

    static func url(_ root: URL) -> URL { root.appendingPathComponent(".thinking-v1.json") }
    static func read(_ root: URL) throws -> Self {
        let url = url(root)
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
    func write(_ root: URL) throws {
        let data = try JSONEncoder().encode(self)
        #if os(iOS)
        try data.write(to: Self.url(root), options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: Self.url(root), options: .atomic)
        #endif
    }
    mutating func queueNewCapture(_ note: NoteInput) {
        guard automatic, !note.text.isEmpty, readings[note.id] == nil else { return }
        pending[note.id] = note.fingerprint
    }
    mutating func setAutomatic(_ enabled: Bool) {
        if semanticPreference == nil { semanticPreference = wantsMeaning }
        automatic = enabled
        if !enabled { pending.removeAll() }
    }
}
struct LivingTopic: Identifiable {
    let id: String
    var title: String
    var members: [String]
    var rule: TopicRule
    var name: String { rule.name.isEmpty ? title : rule.name }
}
struct ThoughtIndex {
    var documents: [NoteInput] = []
    private(set) var meanings = SemanticIndex()
    private(set) var latestConnection: NoteConnection?
    private(set) var batchConnection: NoteConnection?
    private(set) var batchID: UUID?
    var topics: [LivingTopic] = []
    private var terms: [String: Set<String>] = [:]
    private static let ignore = Set("new and the for but our any how you her she his has are was had its why may via too can all not now that with this have they your from about what when where there will would could should just were been into than them want some more take next does again after before today need first also their these those over like help make work best start know notes note find show tell evidence disagrees other please here because then well much which example".split(separator:" ").map(String.init))
    private static let hanStop = CharacterSet(charactersIn: "我的了是在与上把有给这去和你他她它将为到吗也让要对就都从下个请再呢该关于")
    private static let tokens = try! NSRegularExpression(pattern: #"#([\p{L}\p{N}_-]{1,40})|[\p{Han}]+|[a-zA-Z0-9]+|[^\s]"#)
    static func key(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn:"#"))).lowercased()
    }
    static func parse(_ text: String) -> (words: Set<String>, tags: Set<String>) {
        var words = Set<String>(), tags = Set<String>(), previous = ""
        let sample = String(text.prefix(12000)).replacingOccurrences(of: #"https?://\S+"#, with: " ", options: .regularExpression)
        let ns = sample as NSString
        for match in tokens.matches(in: sample, range: NSRange(location: 0,length: ns.length)) {
            let word = ns.substring(with: match.range).lowercased()
            if match.range(at: 1).location != NSNotFound {
                tags.insert(key(word)); previous = ""; continue
            }
            if let c = word.unicodeScalars.first, c.value >= 0x3400, CharacterSet.letters.contains(c) {
                previous = ""
                let chars = Array(word)
                for i in chars.indices where chars.count - i >= 2 {
                    if words.count >= 1800 { break }
                    for length in 2...min(6, chars.count-i) {
                        let phrase = String(chars[i..<(i+length)])
                        if phrase.rangeOfCharacter(from: hanStop) != nil { break }
                        words.insert(phrase)
                    }
                }
            } else if words.count < 1800, (word.count >= 3 || word == "ai"), word.count <= 35,
                      word.first?.isLetter == true, !ignore.contains(word) {
                words.insert(word)
                if !previous.isEmpty { words.insert(previous + " " + word) }
                previous = word
            } else { previous = "" }
        }
        return (words,tags)
    }
    init(_ notes: [NoteInput] = [], state: ThoughtState = ThoughtState(), useMeaning: Bool = false) {
        documents = notes
        if useMeaning { meanings = SemanticIndex(notes,state:state) }
        var grouped: [String: LivingTopic] = [:]
        var explicit = Set<String>()
        let hidden = Set(state.rules.compactMap { $0.value.hidden ? $0.key : nil })
        var literals: [String:Set<String>] = [:]
        var hashTags: [String:Set<String>] = [:]
        for note in notes {
            if Task.isCancelled { return }
            let found = Self.parse(note.text)
            literals[note.id] = NoteConnection.candidates(words:found.words,tags:found.tags,hidden:hidden)
            hashTags[note.id] = found.tags
            let thought = state.readings[note.id]?.thought
            let manual = state.tags[note.id, default: []] + (thought?.topics ?? []) + Array(found.tags)
            var keys = found.words
            for raw in manual {
                let k = Self.key(raw)
                guard !k.isEmpty else { continue }
                explicit.insert(k); keys.insert(k)
            }
            for k in keys {
                if grouped[k] == nil {
                    let label = manual.first { Self.key($0) == k } ?? (k.prefix(1).uppercased() + k.dropFirst())
                    grouped[k] = LivingTopic(id:k, title:label, members:[], rule:state.rules[k] ?? TopicRule())
                }
                grouped[k]?.members.append(note.id)
            }
            let meta = Self.parse([note.title,thought?.title,thought?.category,thought?.takeaway].compactMap { $0 }.joined(separator:" "))
            terms[note.id] = keys.union(meta.words)
        }
        // As the library grows, a common word (including a shared hashtag)
        // stops being evidence of a specific connection. Keep it searchable.
        let textCount = notes.lazy.filter { !$0.text.isEmpty }.count
        if textCount >= 12 {
            var frequency: [String:Int] = [:]
            for words in literals.values {
                for word in words { frequency[word,default:0] += 1 }
            }
            let common=Set(frequency.compactMap { $0.value * 10 >= textCount * 3 ? $0.key : nil })
            if !common.isEmpty {
                for id in Array(literals.keys) { literals[id]?.subtract(common) }
            }
        }
        let denied=state.hiddenComparisons ?? []
        latestConnection = meanings.connection(in:notes,latestOnly:true) ?? NoteConnection.first(in:notes,terms:literals,tags:hashTags,hiddenPairs:denied,latestOnly:true)
        if let batch=state.batch {
            batchID = batch.id
            let byID=Dictionary(notes.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
            let analyzed=batch.entries.compactMap { entry -> NoteInput? in
                guard entry.status == .done, let doc=byID[entry.id],
                      state.readings[entry.id]?.fingerprint == entry.hash,
                      !((state.excludedFromBatch ?? []).contains(entry.id)),
                      entry.matches(doc) else { return nil }
                return doc
            }
            batchConnection = meanings.connection(in:analyzed,latestOnly:false) ?? NoteConnection.first(in:analyzed,terms:literals,tags:hashTags,hiddenPairs:denied,latestOnly:false)
        }
        let ranked = grouped.values.filter { $0.members.count > 1 || explicit.contains($0.id) || state.rules[$0.id] != nil }
            .sorted { a,b in
                if a.rule.pinned != b.rule.pinned { return a.rule.pinned }
                if explicit.contains(a.id) != explicit.contains(b.id) { return explicit.contains(a.id) }
                if a.members.count != b.members.count { return a.members.count > b.members.count }
                if a.id.count != b.id.count { return a.id.count > b.id.count }
                return a.id < b.id
            }
        if Task.isCancelled { return }
        var covered: [[String]: [String]] = [:]
        for topic in ranked {
            if !explicit.contains(topic.id) && state.rules[topic.id] == nil {
                let names = covered[topic.members, default: []]
                if names.count >= 3 || names.contains(where: { $0.contains(topic.id) }) { continue }
            }
            covered[topic.members, default: []].append(topic.id)
            topics.append(topic)
            if topic.rule.name != "" {
                let renamed = Self.parse(topic.rule.name)
                for id in topic.members { terms[id,default:[]].formUnion(renamed.words) }
            }
        }
    }

    func search(_ question: String, in thread: Inquiry, adding added: String? = nil,
                current: [NoteInput]? = nil) -> [Evidence] {
        let now = Self.parse(question)
        let keys = now.words.union(now.tags)
        let context = Self.parse(thread.rounds.suffix(3).map(\.question).joined(separator:" ")).words
        let comparison = thread.comparisonIDs.map { Set($0).union(thread.included ?? []) }
        let scoped = comparison ?? thread.topic.map { topic in Set(topics.first { $0.id == topic }?.members ?? []).union(thread.included ?? []) }
        let prior = Set(thread.rounds.last?.sources.map(\.id) ?? [])
        let query = RecallQuery(question)
        guard !query.phrases.isEmpty else { return [] }
        var ranked: [(Int, Int, Evidence)] = []
        for (offset,note) in (current ?? documents).enumerated() where !note.passages.isEmpty {
            guard scoped?.contains(note.id) ?? true else { continue }
            let matches = terms[note.id, default: []].intersection(keys)
            let contextual = terms[note.id, default: []].intersection(context)
            let fields = note.passages
            let direct = query.hit(in:fields,limit:640)
            // An original quote outranks topic names and previous questions.
            let score = min(matches.count * 8 + contextual.count * 3, 500) + (direct == nil ? 0 : 1000)
            guard score > 0 || scoped != nil || prior.contains(note.id) || note.id == added else { continue }
            var hit = direct
            if hit == nil {
                let candidates = (matches.isEmpty ? contextual : matches).sorted {
                    $0.count == $1.count ? $0 < $1 : $0.count > $1.count
                }
                for candidate in candidates.prefix(8) {
                    for field in fields {
                        if let range = RecallQuery.locate(candidate, in:field.value) {
                            hit = field.snippet(range,limit:640)
                            break
                        }
                    }
                    if hit != nil { break }
                }
            }
            let pinned = thread.comparisonIDs != nil ? thread.rounds.first?.sources.first(where:{ $0.id==note.id && note.text.contains($0.passage) }) : nil
            guard let first = fields.first else { continue }
            let evidence = pinned ?? hit?.evidence(in:note) ?? Evidence(id:note.id, title:note.title,
                passage:String(first.value.prefix(640)), date:note.date, partID:first.partID, field:first.label)
            ranked.append((note.id == added ? Int.max : score + (prior.contains(note.id) ? 0 : 1),offset,evidence))
        }
        return ranked.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }.prefix(5).map { $0.2 }
    }
}


// Local comparisons always quote the two originals. Generated titles, topic
// suggestions and takeaways are never used to manufacture a match.
struct NoteConnection: Equatable {
    let term: String
    let earlier: Evidence
    let later: Evidence
    var semantic = false
    var pair: [Evidence] { [earlier,later] }
    var key: String { [earlier.id,later.id].sorted().joined(separator:"/") }
    var question: String { semantic ? "How are these two notes connected, and what might I be missing?" : "What changed between these two notes about “\(term)”?" }

    func valid(in docs: [NoteInput]) -> Bool {
        pair.allSatisfy { source in
            docs.contains { $0.id == source.id && $0.date == source.date && $0.text.contains(source.passage) }
        }
    }

    // Prefer explicit tags and compound terms. Common fragments, links and
    // short incidental overlaps should not be the reason to show a card.
    private static let vague = Set("""
        really always often enough could would should something another please between
        because things around people before after latest today tomorrow yesterday every
        update meeting weekly thought personal project follow working different change
        without review during better getting important problem started morning evening
        需要 可以 可能 还是 没有 时候 感觉 这个 那个 记录 一下 如果 今天 明天 现在
        比较 之前 之后 用户 内容 想法 工作 问题 项目 计划 觉得 应该 最近 主要 方面
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))
    private static let shortTerms = Set("导入 登录 注册 同步 日程 阅读 退款 续费 复购 留存 搜索 预算 睡眠 跑步 面试 旅行 转化 账单 定价".split(separator:" ").map(String.init))
    static func candidates(words:Set<String>, tags:Set<String>, hidden:Set<String>) -> Set<String> {
        var result = Set(words.filter { term in
            guard !vague.contains(term), !hidden.contains(term) else { return false }
            if term.unicodeScalars.first.map({ $0.value >= 0x3400 }) == true {
                return term.count >= 3 || shortTerms.contains(term)
            }
            if term.contains(" ") { return term.split(separator:" ").allSatisfy { !vague.contains(String($0)) } }
            return term.count >= 6
        })
        result.formUnion(tags.subtracting(hidden))
        return result
    }

    static func normalized(_ text: String) -> String {
        String(text.prefix(12000)).lowercased().filter { $0.isLetter || $0.isNumber }
    }
    static func termRange(_ term:String, in text:String, fullText:Bool=false) -> Range<String.Index>? {
        guard !term.isEmpty, term.count <= 72 else { return nil }
        // A search for “import” must not turn “important” or a URL into evidence.
        let latin = term.unicodeScalars.allSatisfy { $0.isASCII }
        let escaped=NSRegularExpression.escapedPattern(for:term)
        let pattern = latin ? "(?<![a-zA-Z0-9_])" + escaped + "(?![a-zA-Z0-9_])" : escaped
        let fragment=fullText ? text : String(text.prefix(12000))
        guard let regex=try? NSRegularExpression(pattern:#"https?://\S+|("# + pattern + ")",options:.caseInsensitive) else { return nil }
        // “决定价格” and “引导入门” contain the characters for 定价 and 导入
        // across two different words. Check both ends even for an explicit search.
        let tokenizer: NLTokenizer?
        if term.range(of:#"\p{Han}"#,options:.regularExpression) != nil {
            let words = NLTokenizer(unit:.word)
            words.setLanguage(.simplifiedChinese)
            words.string=fragment
            tokenizer=words
        } else { tokenizer=nil }
        for match in regex.matches(in:fragment,range:NSRange(fragment.startIndex...,in:fragment)) {
            guard match.range(at:1).location != NSNotFound,
                  let hit=Range(match.range(at:1),in:fragment) else { continue }
            if let tokenizer {
                let last=fragment.index(before:hit.upperBound)
                guard tokenizer.tokenRange(at:hit.lowerBound).lowerBound==hit.lowerBound,
                      tokenizer.tokenRange(at:last).upperBound==hit.upperBound else { continue }
            }
            return Range(match.range(at:1),in:text)
        }
        return nil
    }

    static func quote(_ doc:NoteInput, _ term:String) -> Evidence? {
        let text = doc.text
        guard let hit=termRange(term,in:text) else { return nil }
        let head = text.index(hit.lowerBound,offsetBy:-52,limitedBy:text.startIndex) ?? text.startIndex
        let breaks: Set<Character> = ["\n","。","！","？","!","?","."]
        var start = text[head..<hit.lowerBound].lastIndex(where: { breaks.contains($0) }).map { text.index(after:$0) } ?? head
        while start < hit.lowerBound && text[start].isWhitespace { start = text.index(after:start) }
        let limit = text.index(start,offsetBy:145,limitedBy:text.endIndex) ?? text.endIndex
        guard hit.upperBound <= limit else { return nil }
        let end = text[hit.upperBound..<limit].firstIndex(where:{ breaks.contains($0) }).map { text.index(after:$0) } ?? limit
        let passage = String(text[start..<end]).trimmingCharacters(in:.whitespacesAndNewlines)
        guard passage.localizedCaseInsensitiveContains(term), normalized(passage).count >= 4 else { return nil }
        return Evidence(id:doc.id,title:doc.title,passage:passage,date:doc.date)
    }

    // Batch entry order is stable, even when more results arrive after Resume.
    static func first(in docs:[NoteInput], terms:[String:Set<String>], tags:[String:Set<String>],
                      hiddenPairs:Set<String>, latestOnly:Bool) -> Self? {
        guard docs.count > 1 else { return nil }
        var previous: [String:Int] = [:]
        var seen = Set<String>()
        for (offset,doc) in docs.enumerated() {
            if Task.isCancelled { return nil }
            guard seen.insert(doc.id).inserted, doc.date != nil, let keys=terms[doc.id], !keys.isEmpty else { continue }
            let matches = keys.compactMap { word -> (String,Int,Int)? in
                guard let i=previous[word] else { return nil }
                let tagged = tags[doc.id]?.contains(word) == true && tags[docs[i].id]?.contains(word) == true
                let weight = (tagged ? 100 : 0) + (word.contains(" ") ? 45 : 0) + min(word.count,40)
                return (word, i, weight)
            }.sorted { a,b in a.2 != b.2 ? a.2 > b.2 : (a.1 != b.1 ? a.1 < b.1 : a.0 < b.0) }
            for (word,i,_) in matches.prefix(10) {
                let other = docs[i]
                guard let a=other.date, let b=doc.date, a != b,
                      !hiddenPairs.contains([other.id,doc.id].sorted().joined(separator:"/")),
                      let lhs=quote(other,word), let rhs=quote(doc,word),
                      normalized(lhs.passage) != normalized(rhs.passage),
                      normalized(other.text) != normalized(doc.text) else { continue }
                return Self(term:word,earlier:a < b ? lhs : rhs,later:a < b ? rhs : lhs)
            }
            if !latestOnly || offset == 0 {
                for word in keys where previous[word] == nil { previous[word] = offset }
            }
        }
        return nil
    }
}

struct SourceRun: Codable {
    var remaining:[String]
    var analyzed:Bool
    var vision:Bool
    var keep:Bool
    var service:String
    var model:String
    var failures = [String:String]()
    var completed = 0
    var successes:[String]?
    var manual=Set<String>()
    var ready=[String:String]()
    var linksOnly:Bool?
    var localOnly:Bool?
    var analyzedIDs:Set<String>?
    var force=false
    var embedding=""
    var visionID=""
    var retryable:[String] { failures.keys.filter { !manual.contains($0) }.sorted() }
    mutating func resolved(_ id:String) {
        guard failures.removeValue(forKey:id) != nil else { return }
        completed+=1
        if successes==nil { successes=[] }
        successes?.append(id)
        ready[id]=nil
        manual.remove(id)
    }
    var reading:String?
    var total:Int { remaining.count + failures.count + completed + (reading==nil ? 0 : 1) }
    mutating func interrupt() {
        if let reading { failures[reading]="Interrupted. Review before retrying. The provider may have received a request."; self.reading=nil }
    }
}

// A draft never joins the saved index. Suggest one distinct, verifiable quote
// with an uncommon shared phrase. No AI output or network activity is involved.
struct RelatedPassage: Sendable {
    let id: String
    let term: String
    let hit: LocalSearchField

    static func find(for text:String, excluding id:String? = nil, notes:[NoteInput],
                     hidden:Set<String> = [], hiddenPairs:Set<String> = []) -> Self? {
        let excerpt = String(text.suffix(1200))
        let parsed = ThoughtIndex.parse(excerpt)
        let words = NoteConnection.candidates(words:parsed.words,tags:parsed.tags,hidden:hidden)
        func weight(_ term:String) -> Int {
            (parsed.tags.contains(term) ? 100 : 0) + (term.contains(" ") ? 45 : 0) + min(40,term.count)
        }
        let candidates = words.sorted {
            weight($0) == weight($1) ? $0 < $1 : weight($0) > weight($1)
        }
        let basis = NoteConnection.normalized(excerpt)
        guard basis.count >= 4 else { return nil }
        for word in candidates.prefix(12) {
            guard !Task.isCancelled, NoteConnection.termRange(word,in:excerpt) != nil else { continue }
            var match: Self?
            var frequency = 0
            for note in notes where note.id != id {
                if Task.isCancelled { return nil }
                if let id, hiddenPairs.contains([id,note.id].sorted().joined(separator:"/")) { continue }
                for field in note.passages {
                    guard field.value.localizedCaseInsensitiveContains(word),
                          let range = NoteConnection.termRange(word,in:field.value,fullText:true) else { continue }
                    frequency += 1
                    if match == nil && NoteConnection.normalized(field.value) != basis {
                        match = Self(id:note.id,term:String(field.value[range]),hit:field.snippet(range,limit:108))
                    }
                    break
                }
                if frequency > max(2,notes.count/4) { break }
            }
            if frequency <= max(2,notes.count/4), let match { return match }
        }
        return nil
    }
}
