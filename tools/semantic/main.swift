// jx-semantic — opt-in on-device sentence-similarity runner for Jianxiang.
//
// Reads ONE JSON job on stdin:
//   {"query":"…","candidates":[{"key":"…","text":"…"},…],"limit":30}
// Writes ONE JSON result on stdout:
//   {"status":"ok","model":"simplified_chinese-640","embedded":n,"skipped":n,
//    "results":[{"key":"…","score":0.83},…]}
// Scoring uses Apple NaturalLanguage sentence and word embeddings installed
// with macOS — no downloads, no network, no keyword matching. Scores are real
// local similarity estimates.
//
// Exit codes: 0 ok · 2 malformed job · 3 no usable on-device embedding.

import Accelerate
import Foundation
import NaturalLanguage

struct Candidate: Decodable {
    let key: String
    let text: String
}

struct Job: Decodable {
    let query: String
    let candidates: [Candidate]
    let limit: Int?
}

struct Result: Encodable {
    let key: String
    let score: Double
}

struct Reply: Encodable {
    let status: String
    let model: String?
    let embedded: Int
    let skipped: Int
    let skipped_other_language: Int
    let results: [Result]
}

func fail(_ message: String, _ code: Int32) -> Never {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
    exit(code)
}

func emit(_ reply: Reply) {
    let data = try! JSONEncoder().encode(reply)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
}

let raw = FileHandle.standardInput.readDataToEndOfFile()
guard let job = try? JSONDecoder().decode(Job.self, from: raw),
      !job.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
else {
    fail("invalid job", 2)
}

func isChinese(_ language: NLLanguage) -> Bool {
    language == .simplifiedChinese || language == .traditionalChinese
}

func dominantLanguage(_ text: String) -> NLLanguage? {
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(text)
    return recognizer.dominantLanguage
}

func hasHan(_ text: String) -> Bool {
    text.unicodeScalars.contains { $0.properties.isIdeographic }
}

func hasKanaOrHangul(_ text: String) -> Bool {
    text.range(of: #"[\p{Hiragana}\p{Katakana}\p{Hangul}]"#, options: .regularExpression) != nil
}

func pickModel(_ query: String) -> (NLEmbedding, NLLanguage)? {
    let sample = String(query.prefix(512))
    guard let detected = dominantLanguage(sample) else { return nil }
    let order: [NLLanguage]
    if isChinese(detected) || (hasHan(sample) && !hasKanaOrHangul(sample)) {
        order = detected == .traditionalChinese ? [.traditionalChinese, .simplifiedChinese] : [.simplifiedChinese, .traditionalChinese]
    } else { order = [detected] }
    for language in order {
        if let embedding = NLEmbedding.sentenceEmbedding(for: language) {
            return (embedding, language)
        }
    }
    return nil
}

// Apple's sentence embeddings are monolingual. Some still emit high-scoring
// vectors for text in a different language, including URLs and filenames.
// Retain eligible sentences of a mixed-language note and link back to its full original.
func modelText(_ text: String, language: NLLanguage) -> String? {
    let tokenizer = NLTokenizer(unit: .sentence)
    tokenizer.string = text
    var selected: [String] = []
    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
        let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
        if sentence.isEmpty || (!sentence.contains(where: { $0.isWhitespace }) &&
            ["http://", "https://", "www."].contains(where: { sentence.lowercased().hasPrefix($0) })) { return true }
        let han = hasHan(sentence)
        if isChinese(language) {
            if han && !hasKanaOrHangul(sentence) { selected.append(sentence) }
        } else if language == .english {
            // Common names can mix scripts inside a Chinese sentence. A lone Latin
            // identifier is not an English sentence to rank against a recollection.
            if !han && sentence.contains(where: { $0.isLetter }) && dominantLanguage(sentence) == .english {
                selected.append(sentence)
            }
        } else if dominantLanguage(sentence) == language { selected.append(sentence) }
        return true
    }
    return selected.isEmpty ? nil : selected.joined(separator: " ")
}

func unit(_ values: [Double]?) -> [Double]? {
    guard let values, !values.isEmpty else { return nil }
    let norm = vDSP.dot(values, values).squareRoot()
    return norm > 0 ? vDSP.divide(values, norm) : nil
}

struct WordVectors {
    let embedding: NLEmbedding
    let language: NLLanguage
    var cached: [String: [Double]] = [:]
    static let omitted: Set<String> = [
        "the","a","an","is","in","to","of","as","by","at","with","on","and","for","my","me","we","it",
        "\u{7684}","\u{4e86}","\u{662f}","\u{5728}","\u{548c}","\u{4e0e}","\u{6216}","\u{4e5f}","\u{5c31}","\u{628a}","\u{5c06}","\u{7ed9}","\u{6211}","\u{8fd9}\u{4e2a}","\u{90a3}\u{4e2a}","\u{4ee5}\u{540e}","\u{4e00}\u{4e0b}"
    ]

    mutating func tokens(_ text: String, limit: Int) -> [[Double]] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(language)
        tokenizer.string = text
        var result: [[Double]] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let key = text[range].lowercased()
            if !Self.omitted.contains(key), let vector = cached[key] ?? unit(embedding.vector(for: key)) {
                result.append(vector)
                if cached.count < 2048 { cached[key] = vector }
            }
            return result.count < limit
        }
        return result
    }
}

// Match each content word against its closest word in the other phrase in both
// directions. Sentence vectors retain word order and context, and the word model
// helps discriminate short Chinese recollections with similar sentence vectors.
func alignment(_ left: [[Double]], _ right: [[Double]]) -> Double? {
    guard !left.isEmpty, !right.isEmpty else { return nil }
    var leftBest = [Double](repeating: -1, count: left.count)
    var rightBest = [Double](repeating: -1, count: right.count)
    for (i, l) in left.enumerated() {
        for (j, r) in right.enumerated() {
            let sim = vDSP.dot(l, r)
            leftBest[i] = max(leftBest[i], sim)
            rightBest[j] = max(rightBest[j], sim)
        }
    }
    return (vDSP.mean(leftBest) + vDSP.mean(rightBest)) / 2
}

guard let (embedding, language) = pickModel(job.query),
      let queryVector = unit(embedding.vector(for: job.query))
else {
    emit(Reply(status: "unavailable", model: nil, embedded: 0,
               skipped: job.candidates.count, skipped_other_language: 0, results: []))
    exit(3)
}
var words = NLEmbedding.wordEmbedding(for: language).map { WordVectors(embedding: $0, language: language) }
let queryWords = words?.tokens(job.query, limit: 14) ?? []
let model = "\(language.rawValue) sentence vector \(embedding.dimension)" +
    (words.map { " + word vector \($0.embedding.dimension)" } ?? "")

var scored: [Result] = []
var embedded = 0, skipped = 0, otherLanguage = 0
var compatible: [String: String] = [:]
var excluded: Set<String> = []
scored.reserveCapacity(job.candidates.count)
for candidate in job.candidates {
    autoreleasepool {
        guard !excluded.contains(candidate.text),
              let sample = compatible[candidate.text] ?? modelText(candidate.text, language: language) else {
            excluded.insert(candidate.text)
            skipped += 1
            otherLanguage += 1
            return
        }
        compatible[candidate.text] = sample
        guard let vector = unit(embedding.vector(for: sample))
        else {
            skipped += 1
            return
        }
        let sentenceScore = vDSP.dot(queryVector, vector)
        let queryAlignment = alignment(queryWords, words?.tokens(sample, limit: 32) ?? [])
        if !queryWords.isEmpty && queryAlignment == nil { skipped += 1; return }
        let score = max(-1, min(1, queryAlignment.map { (sentenceScore + $0) / 2 } ?? sentenceScore))
        embedded += 1
        scored.append(Result(key: candidate.key, score: score))
    }
}
scored.sort { $0.score > $1.score }
if let limit = job.limit, scored.count > limit {
    scored = Array(scored.prefix(limit))
}
emit(Reply(status: "ok", model: model, embedded: embedded,
           skipped: skipped, skipped_other_language: otherLanguage, results: scored))
