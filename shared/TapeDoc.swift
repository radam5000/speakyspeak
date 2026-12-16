// The words of one reply as the Tape's reader shows them (12/6, Adam: "make
// the reader section match formatting ... more like formatting in the claude
// responses (bullets etc)"): the reply as Claude wrote it (the queue json's
// `md`), cut into blocks (paragraphs, headings, list items, quotes, code,
// tables), and each page word given the time the voice says it, by matching
// the voice's word timings to the page.
//
// Foundation only: both apps build it, and tests/run-tape-tests.sh checks it.
// The parser and the matching follow the list's read-along (MDDoc and
// ReadAlignment in main.swift, ReadAlong.swift on the phone); when the Tape
// becomes the only view (TAPE-BUILD stage 6) those copies can go.

import Foundation

struct TapeDoc {
    enum Kind: Equatable {
        case heading(Int)
        case paragraph
        case item(depth: Int, marker: String)
        case quote
        case code
        case table
        case rule
    }

    struct Block: Identifiable {
        let id: Int
        let kind: Kind
        let source: String          // inline markdown (code: the raw lines)
        let rows: [[String]]        // tables: cells as inline markdown
        /// The block's text as shown (inline markdown applied; tables: cells joined).
        let plain: String
        /// Its tokens, as a range of `tokens`.
        var tokens: Range<Int> = 0..<0
    }

    /// A word on the page.
    struct Token {
        let block: Int
        let row: Int?               // tables: the row
        let range: Range<Int>       // character offsets in the block's plain text (a table cell's for tables)
        var range16: Range<Int> = 0..<0   // the same in UTF-16 units (how a laid-out Text counts)
        let norm: String
        /// When the voice starts it (a page word the voice skips takes the time
        /// of the word before it); nil only when nothing matched at all.
        var start: Double?
        var end: Double?
        var matched = false
    }

    let blocks: [Block]
    private(set) var tokens: [Token]
    /// Whether the voice's timings matched the page at all.
    private(set) var timed = false

    /// `markdown`: the reply as written (nil: the spoken words make one paragraph).
    /// `words`: the voice's words and times, heading included ("frilms web. [12:43 am]").
    init(markdown: String?, words: [TapeWord]) {
        let spoken = Self.withoutHeading(words)
        let md: String
        if let m = markdown, !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { md = m }
        else { md = Self.joinSpoken(spoken.map(\.w)) }
        var blocks = Self.parse(md)
        var toks: [Token] = []
        for k in blocks.indices {
            let b = blocks[k]
            let lo = toks.count
            switch b.kind {
            case .code, .rule: break
            case .table:
                for (r, row) in b.rows.enumerated() {
                    for cell in row {
                        for (range, norm) in Self.words(String(Self.inline(cell).characters)) {
                            toks.append(Token(block: b.id, row: r, range: range, norm: norm))
                        }
                    }
                }
            default:
                var u16: [Int] = [0]          // UTF-16 offset of each character offset
                u16.reserveCapacity(b.plain.count + 1)
                for ch in b.plain { u16.append(u16.last! + ch.utf16.count) }
                for (range, norm) in Self.words(b.plain) {
                    var t = Token(block: b.id, row: nil, range: range, norm: norm)
                    t.range16 = u16[range.lowerBound]..<u16[range.upperBound]
                    toks.append(t)
                }
            }
            blocks[k].tokens = lo..<toks.count
        }
        self.blocks = blocks
        self.tokens = toks
        align(spoken)
    }

    // MARK: reading out

    /// How many tokens the voice has started by reply time `t` (the said ones
    /// and the one being said).
    func started(by t: Double) -> Int {
        var lo = 0, hi = tokens.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if let s = tokens[mid].start, s <= t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// The token being said at `t`, if a word is being said then.
    func saying(at t: Double) -> Int? {
        let n = started(by: t)
        guard n > 0 else { return nil }
        let k = n - 1
        guard tokens[k].matched, let e = tokens[k].end, t < e + 0.12 else { return nil }
        return k
    }

    /// When the voice reaches token `k` (for a tap on a word).
    func time(of k: Int) -> Double? {
        guard tokens.indices.contains(k) else { return nil }
        if let s = tokens[k].start, tokens[k].matched { return s }
        // a word the voice skipped: the next one it says
        for j in k..<tokens.count where tokens[j].matched { return tokens[j].start }
        return tokens[k].start
    }

    /// When the voice reaches block `b`.
    func time(ofBlock b: Int) -> Double? {
        guard blocks.indices.contains(b) else { return nil }
        for j in blocks[b].tokens where tokens[j].matched { return tokens[j].start }
        return nil
    }

    /// The text of the reply as one line, for the Sessions rows.
    var plain: String {
        blocks.filter { if case .code = $0.kind { return false }; if case .rule = $0.kind { return false }; return true }
            .map(\.plain).joined(separator: " ")
    }

    // MARK: matching the voice to the page

    /// The voice opens with a heading the page doesn't show ("frilms web. [12:43 am]"):
    /// everything up to the time is left off (the list's read-along learned this on 12/1).
    static func withoutHeading(_ words: [TapeWord]) -> [TapeWord] {
        guard let open = words.prefix(10).firstIndex(where: { $0.w.hasPrefix("[") }),
              var close = words[open...].prefix(4).firstIndex(where: {
                  $0.w.hasSuffix("]") || ["am", "pm"].contains(normalize($0.w)) }) else { return words }
        if close + 1 < words.count, words[close + 1].w == "]" { close += 1 }
        return Array(words[(close + 1)...])
    }

    /// Every spoken word against every page word at once (the most matches in
    /// order): an exact match scores 4, a part-word match 2, a skip costs nothing.
    private mutating func align(_ spoken: [TapeWord]) {
        let sp = spoken.compactMap { w -> (norm: String, s: Double, e: Double)? in
            let n = Self.normalize(w.w)
            return n.isEmpty ? nil : (n, w.s, max(w.e, w.s))
        }
        let n = sp.count, m = tokens.count
        guard n > 0, m > 0 else { return }
        var pairs: [(Int, Int)] = []      // (spoken, token)
        if n * m <= 12_000_000 {
            func sim(_ a: String, _ b: String) -> Int32 {
                if a == b { return 4 }
                if a.count >= 3, b.count >= 3, a.contains(b) || b.contains(a) { return 2 }
                return 0
            }
            var back = [UInt8](repeating: 0, count: (n + 1) * (m + 1))
            var prev = [Int32](repeating: 0, count: m + 1)
            var cur = [Int32](repeating: 0, count: m + 1)
            for j in 1...m { back[j] = 3 }
            for i in 1...n {
                cur[0] = 0
                back[i * (m + 1)] = 2
                let a = sp[i - 1].norm
                for j in 1...m {
                    var best = prev[j], dir: UInt8 = 2
                    if cur[j - 1] > best { best = cur[j - 1]; dir = 3 }
                    let sc = sim(a, tokens[j - 1].norm)
                    if sc > 0, prev[j - 1] + sc >= best { best = prev[j - 1] + sc; dir = 1 }
                    cur[j] = best
                    back[i * (m + 1) + j] = dir
                }
                swap(&prev, &cur)
            }
            var i = n, j = m
            while i > 0, j > 0 {
                switch back[i * (m + 1) + j] {
                case 1: pairs.append((i - 1, j - 1)); i -= 1; j -= 1
                case 2: i -= 1
                default: j -= 1
                }
            }
            pairs.reverse()
        } else {
            // too long to align whole: each spoken word takes the next match within 40 words
            var p = 0
            for (i, w) in sp.enumerated() where p < m {
                guard let j = (p..<min(p + 40, m)).first(where: { tokens[$0].norm == w.norm }) else { continue }
                pairs.append((i, j)); p = j + 1
            }
        }
        for (i, j) in pairs {
            tokens[j].start = sp[i].s
            tokens[j].end = sp[i].e
            tokens[j].matched = true
        }
        timed = !pairs.isEmpty
        // words the voice skipped (a path, a number said differently) go with the word before
        var last: (Double, Double)?
        for j in tokens.indices {
            if tokens[j].matched { last = (tokens[j].start!, tokens[j].end!) }
            else if let l = last { tokens[j].start = l.0; tokens[j].end = l.1 }
        }
        // and the words before the first one matched, with that one
        if let first = tokens.firstIndex(where: \.matched) {
            for j in 0..<first { tokens[j].start = tokens[first].start; tokens[j].end = tokens[first].start }
        }
    }

    // MARK: the page

    static func parse(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var para: [String] = []
        var code: [String]? = nil
        var table: [[String]] = []
        func add(_ k: Kind, _ s: String, rows: [[String]] = []) {
            let plain: String
            switch k {
            case .code: plain = s
            case .rule: plain = ""
            case .table: plain = rows.map { $0.map { String(inline($0).characters) }.joined(separator: " · ") }.joined(separator: "\n")
            default: plain = String(inline(s).characters)
            }
            blocks.append(Block(id: blocks.count, kind: k, source: s, rows: rows, plain: plain))
        }
        func flushPara() { if !para.isEmpty { add(.paragraph, para.joined(separator: " ")); para = [] } }
        func flushTable() { if !table.isEmpty { add(.table, "", rows: table); table = [] } }
        for raw in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\t", with: "    ")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { add(.code, code!.joined(separator: "\n")); code = nil }
                else { code!.append(line) }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { flushPara(); flushTable(); code = []; continue }
            if trimmed.hasPrefix("|") {
                flushPara()
                let cells = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                    .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                if !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) { table.append(cells) }
                continue
            }
            flushTable()
            if trimmed.isEmpty { flushPara(); continue }
            if let m = trimmed.firstMatch(of: #/^(#{1,6})\s+(.*)$/#) { flushPara(); add(.heading(m.1.count), String(m.2)); continue }
            if trimmed.firstMatch(of: #/^([-*_])(\s*\1){2,}$/#) != nil { flushPara(); add(.rule, ""); continue }
            let indent = line.prefix { $0 == " " }.count
            if let m = trimmed.firstMatch(of: #/^[-*+]\s+(.*)$/#) { flushPara(); add(.item(depth: indent / 2, marker: "•"), String(m.1)); continue }
            if let m = trimmed.firstMatch(of: #/^(\d+)[.)]\s+(.*)$/#) { flushPara(); add(.item(depth: indent / 2, marker: "\(m.1)."), String(m.2)); continue }
            if let m = trimmed.firstMatch(of: #/^>\s?(.*)$/#) { flushPara(); add(.quote, String(m.1)); continue }
            // a wrapped line under a list item belongs to it
            if para.isEmpty, indent >= 2, let last = blocks.last, case .item = last.kind {
                let src = last.source + " " + trimmed
                blocks[blocks.count - 1] = Block(id: last.id, kind: last.kind, source: src, rows: [], plain: String(inline(src).characters))
                continue
            }
            para.append(trimmed)
        }
        if let c = code { add(.code, c.joined(separator: "\n")) }
        flushPara(); flushTable()
        return blocks
    }

    static func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }

    static func normalize<S: StringProtocol>(_ s: S) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Words (runs of non-space) as character offsets, with their normal form.
    static func words(_ plain: String) -> [(Range<Int>, String)] {
        var out: [(Range<Int>, String)] = []
        var start: Int? = nil, i = 0, buf = ""
        for ch in plain {
            if ch.isWhitespace {
                if let s = start { let n = normalize(buf); if !n.isEmpty { out.append((s..<i, n)) } }
                start = nil; buf = ""
            } else {
                if start == nil { start = i }
                buf.append(ch)
            }
            i += 1
        }
        if let s = start { let n = normalize(buf); if !n.isEmpty { out.append((s..<i, n)) } }
        return out
    }

    /// Spoken tokens back into text: "word , word ." reads "word, word."
    static func joinSpoken(_ ws: [String]) -> String {
        var out = ""
        for w in ws {
            if !out.isEmpty, !(w.count == 1 && ".,;:!?)".contains(w)) { out += " " }
            out += w
        }
        return out
    }
}
