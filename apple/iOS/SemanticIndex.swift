import Foundation
import Accelerate

// The private Reading holds only normalized vectors. The text for an index
// position always comes from the fingerprint-checked original, never a summary.
struct SemanticStamp: Codable {
    static let model = "text-embedding-3-small"
    static let dimensions = 256
    private let format: String
    private let blocks: [Data]

    static func passages(_ note: NoteInput) -> [String] {
        var rest = note.excerpt[...]
        var result: [String] = []
        while !rest.isEmpty {
            var end = rest.index(rest.startIndex, offsetBy:480, limitedBy:rest.endIndex) ?? rest.endIndex
            if end != rest.endIndex, let boundary = rest[..<end].suffix(248).lastIndex(where:{ "\n。！？.!?".contains($0) }) {
                end = rest.index(after:boundary)
            }
            let chunk = rest[..<end].trimmingCharacters(in:.whitespacesAndNewlines)
            if !chunk.isEmpty { result.append(chunk) }
            rest = rest[end...]
        }
        return result
    }

    init(_ vectors: [[Float]], space:String = SemanticStamp.model) throws {
        guard !vectors.isEmpty else { throw ThinkingError.invalid }
        format = space + ":\(Self.dimensions):passages-v1"
        blocks = try vectors.map { vector in
            guard vector.count == Self.dimensions else { throw ThinkingError.invalid }
            let norm = sqrt(vDSP.dot(vector,vector))
            guard norm.isFinite && norm > 0 else { throw ThinkingError.invalid }
            let normalized = vector.map { $0 / norm }
            return normalized.withUnsafeBytes { Data($0) }
        }
    }
    var compatible: Bool {
        matches(Self.model)
    }
    func matches(_ space:String) -> Bool {
        format == space + ":\(Self.dimensions):passages-v1" && !blocks.isEmpty && blocks.allSatisfy { $0.count == Self.dimensions * MemoryLayout<Float>.stride }
    }
    func decode(count: Int,space:String=SemanticStamp.model) -> [[Float]]? {
        guard matches(space), count == blocks.count else { return nil }
        var result: [[Float]] = []
        for block in blocks {
            var vector = [Float](repeating:0,count:Self.dimensions)
            _ = vector.withUnsafeMutableBytes { block.copyBytes(to:$0) }
            guard abs(vDSP.dot(vector,vector) - 1) < 0.001 else { return nil }
            result.append(vector)
        }
        return result
    }
}

struct SemanticIndex {
    // A conservative starting point, not a probability. Suppress uncertain
    // neighbors and let the independent exact-word matcher handle the rest.
    static let minimum: Float = 0.50
    private struct Item {
        let note: NoteInput
        let passages: [String]
        let vectors: [[Float]]
        let identity: String
        func evidence(_ p: Int) -> Evidence {
            Evidence(id:note.id,title:note.title,passage:passages[p],date:note.date)
        }
    }
    private var items: [String:Item] = [:]
    private var hidden: Set<String> = []
    var count: Int { items.count }
    func contains(_ id: String) -> Bool { items[id] != nil }
    init(_ notes:[NoteInput] = [], state:ThoughtState = ThoughtState()) {
        hidden = state.hiddenComparisons ?? []
        for note in notes {
            if Task.isCancelled { return }
            guard note.date != nil, state.excludedFromBatch?.contains(note.id) != true,
                  let reading = state.readings[note.id], let stamp = reading.semantic, stamp.matches(state.profile.vectorSpace),
                  reading.fingerprint == note.fingerprint else { continue }
            let excerpts = SemanticStamp.passages(note)
            guard let vectors = stamp.decode(count:excerpts.count,space:state.profile.vectorSpace) else { continue }
            let identity = NoteConnection.normalized(note.text)
            guard identity.count >= 4 else { continue }
            items[note.id] = Item(note:note,passages:excerpts,vectors:vectors,identity:identity)
        }
    }

    private func best(_ anchor:Item, _ other:Item, anchorPassage:String? = nil) -> (Float,NoteConnection)? {
        guard let a = anchor.note.date, let b = other.note.date, a != b,
              anchor.identity != other.identity,
              !hidden.contains([anchor.note.id,other.note.id].sorted().joined(separator:"/")) else { return nil }
        var hit: (Float,NoteConnection)?
        for i in anchor.vectors.indices where anchorPassage == nil || anchor.passages[i] == anchorPassage {
            for j in other.vectors.indices {
                let score = vDSP.dot(anchor.vectors[i],other.vectors[j])
                guard score >= Self.minimum, score > (hit?.0 ?? 0) else { continue }
                let left = NoteConnection.normalized(anchor.passages[i])
                let right = NoteConnection.normalized(other.passages[j])
                guard left.count >= 4, right.count >= 4, left != right else { continue }
                let x = anchor.evidence(i), y = other.evidence(j)
                hit = (score,NoteConnection(term:"",earlier:a < b ? x : y,later:a < b ? y : x,semantic:true))
            }
        }
        return hit
    }

    func connection(in notes:[NoteInput], latestOnly:Bool) -> NoteConnection? {
        // A new capture must be the anchor. The batch passes only its own
        // completed items, in the reviewed order. Never search outside them.
        for i in notes.indices {
            if Task.isCancelled || (latestOnly && i != notes.startIndex) { break }
            guard let anchor = items[notes[i].id] else { continue }
            var match: (Float,NoteConnection)?
            for note in notes[(i+1)...] {
                if Task.isCancelled { return nil }
                guard let item = items[note.id], let candidate = best(anchor,item),
                      candidate.0 > (match?.0 ?? 0) else { continue }
                match = candidate
            }
            if let match { return match.1 }
        }
        return nil
    }

    func more(like pair:[Evidence], excluding seen:[Evidence], in current:[NoteInput]) -> [Evidence] {
        let used = Set(seen.map(\.id))
        let anchors = pair.compactMap { source -> (Item,String)? in
            guard let item=items[source.id], current.contains(item.note), item.passages.contains(source.passage) else { return nil }
            return (item,source.passage)
        }
        guard anchors.count == 2 else { return [] }
        var ranked: [(Float,Evidence)] = []
        for note in current where !used.contains(note.id) {
            guard let target=items[note.id], target.note == note else { continue }
            let closest = anchors.compactMap { best($0.0,target,anchorPassage:$0.1) }.max { $0.0 < $1.0 }
            if let closest, let quote=closest.1.pair.first(where:{ $0.id==note.id }) { ranked.append((closest.0,quote)) }
        }
        var unique = Set(seen.map { NoteConnection.normalized($0.passage) })
        return ranked.sorted { $0.0 > $1.0 }.compactMap {
            unique.insert(NoteConnection.normalized($0.1.passage)).inserted ? $0.1 : nil
        }.prefix(3).map { $0 }
    }
}
