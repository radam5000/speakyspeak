// Tape.swift: the Tape's model, shared by the Mac app and the iPhone and iPad app.
//
// Plain Swift, Foundation only, no drawing. Each app feeds it its own replies
// and player (Deck on the Mac, AppModel on the phone) through `sync`, `play`,
// `progress`, `finished` and the rest; it answers with what the player should
// do next (`Tape.Effect`), and `TapeGeometry` turns it into block positions for
// whatever draws it. The spec is docs/tape-prototype/index.html and
// docs/TAPE-BUILD.md §3 (private, kept off the public mirror); the rules here
// are numbered as there. Tests: tests/tape/main.swift (tests/run-tape-tests.sh).
//
// Two clocks, kept apart on purpose:
//  - reply time `t`: seconds into a reply's audio at 1x, what the player reports;
//  - listening time: seconds at the current speed, what the tape's widths show
//    (a reply is `duration / speed` long, rule 1, plus `Tape.gap` between).

import Foundation

/// One reply on the tape.
/// A word as the voice said it: its text and when it starts and ends (reply seconds).
struct TapeWord: Equatable { let w: String; let s: Double; let e: Double }

struct TapeReply: Equatable, Identifiable {
    let id: String
    let session: String
    let created: Date
    var duration: Double        // seconds of audio at 1x
    var heard: Bool
}

/// Where the playhead is. `index == replies.count` is the end of the tape
/// (caught up); a reply that lands while there is then exactly under it, at
/// its start. `gap` is how far through the quiet after reply `index` (0…1),
/// 0 while the reply itself plays.
struct TapePlace: Equatable {
    var index: Int
    var t: Double = 0
    var gap: Double = 0
}

struct Tape {
    /// Seconds of quiet between two replies, in listening time (rule 1).
    static let gap = 0.6
    /// Before this many seconds into a reply, Previous reply goes to the one
    /// before; after it, back to this one's start (listening time).
    static let restartAfter = 2.0

    enum Action: Equatable {
        case none
        /// Play reply `index` from `at` (reply time). After `finished()` the
        /// driver waits out the gap first (it calls `gapElapsed()`).
        case start(index: Int, at: Double)
        /// Stop the audio (a pause, or the reply playing went away).
        case stop
        /// The reply ended: stay quiet for `Tape.gap`, then call `gapElapsed()`.
        case waitGap
        /// Nothing left to play: wait at the end; a reply that lands plays.
        case caughtUp
    }

    /// What a change asks of the app: the player's next move, and the replies
    /// that became heard by it (for the app's own heard store and its sync).
    struct Effect: Equatable {
        var action: Action = .none
        var heard: [String] = []
        init(_ action: Action = .none, heard: [String] = []) { self.action = action; self.heard = heard }
    }

    private(set) var replies: [TapeReply] = []
    private(set) var place = TapePlace(index: 0)
    /// The listener's own intent: false is a pause he pressed, which holds
    /// (rule 3). True at the end means "play what lands".
    private(set) var playing = false
    private(set) var mutedSessions: Set<String> = []
    private(set) var speed: Double = 1
    /// True while a hand drags the tape (rule 7): the player follows the hand.
    private(set) var scrubbing = false
    /// Replies that landed while the playhead was away from the end (rule 4).
    private var landedAway: Set<String> = []
    private var loaded = false
    private var followed = false

    init() {}

    // MARK: reading it

    var count: Int { replies.count }
    var atEnd: Bool { place.index >= replies.count }
    /// The reply under the playhead; at the end, the last one (the tape shows
    /// it as just finished).
    var currentIndex: Int? { replies.isEmpty ? nil : min(place.index, replies.count - 1) }
    var current: TapeReply? { currentIndex.map { replies[$0] } }

    func index(of id: String) -> Int? { replies.firstIndex { $0.id == id } }
    func isMuted(_ i: Int) -> Bool { mutedSessions.contains(replies[i].session) }

    /// "1 new" (rule 4): replies that landed while away, still ahead of the playhead.
    var newAhead: Int {
        replies.indices.filter { $0 > place.index && landedAway.contains(replies[$0].id) }.count
    }

    /// One track per session, in the order each first appears on the tape.
    var lanes: [String] {
        var seen = Set<String>(), out: [String] = []
        for r in replies where seen.insert(r.session).inserted { out.append(r.session) }
        return out
    }

    /// Listening length of reply `i` at the current speed.
    func length(_ i: Int) -> Double { replies[i].duration / speed }

    /// "2 waiting · 0:19 to go": replies not heard ahead of or behind the
    /// playhead (muted sessions left out), and the listening time they and the
    /// rest of the current reply take.
    var waiting: (count: Int, seconds: Double) {
        let ci = atEnd ? -1 : place.index
        var c = 0, s = 0.0
        for i in replies.indices where i != ci && !replies[i].heard && !isMuted(i) {
            c += 1; s += length(i)
        }
        if ci >= 0, !isMuted(ci), place.gap == 0 { s += max(0, length(ci) - place.t / speed) }
        return (c, s)
    }

    enum SessionState: Equatable { case muted, playing, pausedHere, waiting(Int), allHeard }

    /// What a track's header says (rule 10, and the Sessions level).
    func state(of session: String) -> SessionState {
        if mutedSessions.contains(session) { return .muted }
        if !atEnd, replies[place.index].session == session { return playing ? .playing : .pausedHere }
        let n = replies.indices.filter { replies[$0].session == session && !replies[$0].heard && $0 != place.index }.count
        return n > 0 ? .waiting(n) : .allHeard
    }

    // MARK: listening time (the tape's own clock)

    /// Listening seconds from the tape's start to `p`.
    func tau(_ p: TapePlace) -> Double {
        var s = 0.0
        for j in 0..<min(p.index, replies.count) { s += length(j) + Tape.gap }
        guard p.index < replies.count else { return totalListening }
        return s + min(p.t, replies[p.index].duration) / speed + p.gap * Tape.gap
    }

    /// Total listening time of the tape, the last reply's end.
    var totalListening: Double {
        replies.indices.reduce(0) { $0 + length($1) } + Double(max(0, replies.count - 1)) * Tape.gap
    }

    /// The place `seconds` of listening time from the tape's start.
    func place(atTau seconds: Double) -> TapePlace {
        var t = max(0, seconds)
        for j in replies.indices {
            let L = length(j)
            if t < L { return TapePlace(index: j, t: t * speed) }
            t -= L
            if j == replies.count - 1 { break }
            if t < Tape.gap { return TapePlace(index: j, t: replies[j].duration, gap: t / Tape.gap) }
            t -= Tape.gap
        }
        return TapePlace(index: replies.count)
    }

    // MARK: what the app tells it

    /// The app's whole list of replies, every time it changes. The first call
    /// lays out the backlog in the order replies were written and puts the
    /// playhead on the oldest not heard (TAPE-BUILD §9). After that, a reply
    /// written before the one under the playhead takes its place in the past
    /// (a late backfill never plays again); any other new reply lands at the
    /// right-hand end (rule 2), and plays at once if the tape was caught up
    /// and playing (rule 3), never yanking a playhead that is elsewhere (rule 4).
    /// Replies the app let go of leave; heard and lengths follow the app.
    @discardableResult
    mutating func sync(_ incoming: [TapeReply]) -> Effect {
        if !loaded {
            loaded = true
            replies = incoming.sorted { $0.created < $1.created }
            place = TapePlace(index: firstPlayable(from: 0, unheardOnly: true) ?? replies.count)
            return Effect()
        }
        let byID = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let curID = atEnd ? nil : replies[place.index].id
        let wasAtEnd = atEnd
        var effect = Effect()

        // leaving: keep the playhead on its reply; if that reply left, the
        // next one still here takes its place, from its start
        var kept: [TapeReply] = []
        var newPlaceIndex: Int? = nil
        for (i, r) in replies.enumerated() {
            if let u = byID[r.id] {
                if i == place.index { newPlaceIndex = kept.count }
                kept.append(u)
            } else if i == place.index {
                newPlaceIndex = nil
            }
        }
        var lostCurrent = false
        if !wasAtEnd, newPlaceIndex == nil {
            lostCurrent = true
            // the first survivor that sat after the old current reply
            let after = replies[(place.index + 1)...].first { byID[$0.id] != nil }
            newPlaceIndex = after.flatMap { a in kept.firstIndex { $0.id == a.id } } ?? kept.count
            place.t = 0; place.gap = 0
        }
        replies = kept
        place.index = wasAtEnd ? replies.count : (newPlaceIndex ?? replies.count)
        landedAway = landedAway.filter { byID[$0] != nil }

        // arriving
        let known = Set(replies.map(\.id))
        let fresh = incoming.filter { !known.contains($0.id) }.sorted { $0.created < $1.created }
        let curCreated = curID.flatMap { id in replies.first { $0.id == id } }?.created
        var landedHere = false
        // on the last reply, a landing one is simply next: not "new" elsewhere
        var onLast = !wasAtEnd && place.index == replies.count - 1
        for r in fresh {
            if let c = curCreated, r.created < c {
                // the past: in written order before the playhead
                let at = replies.firstIndex { $0.created > r.created } ?? replies.count
                replies.insert(r, at: at)
                if at <= place.index { place.index += 1 }
            } else {
                replies.append(r)
                if wasAtEnd { landedHere = true } else if !onLast { landedAway.insert(r.id) }
                onLast = false
            }
        }

        if lostCurrent, playing {
            effect.action = startHere()
        } else if wasAtEnd, landedHere, playing, !scrubbing {
            // place.index already points at the first reply that landed
            effect.action = startHere()
        }
        return effect
    }

    /// Mute or unmute a session (rule 10). Muting the reply that plays moves on.
    @discardableResult
    mutating func setMuted(_ session: String, _ muted: Bool) -> Effect {
        if muted { mutedSessions.insert(session) } else { mutedSessions.remove(session) }
        guard muted, playing, !atEnd, place.gap == 0, replies[place.index].session == session else { return Effect() }
        return Effect(startHere())
    }

    @discardableResult
    mutating func setMutedSessions(_ s: Set<String>) -> Effect {
        let was = mutedSessions
        mutedSessions = s
        guard playing, !atEnd, place.gap == 0, s.contains(replies[place.index].session),
              !was.contains(replies[place.index].session) else { return Effect() }
        return Effect(startHere())
    }

    /// Speed changes the widths (rule 1); the reply time stays put.
    mutating func setSpeed(_ s: Double) { speed = max(0.25, s) }

    // MARK: the player's clock

    /// For an app whose own player decides what plays (the Mac's Deck): put
    /// the playhead where that player is (rule 6). `id` nil, once anything has
    /// played, is the end; a last reply played to its end is the end too, so
    /// the next one to land sits under the playhead.
    mutating func follow(id: String?, t: Double, playing: Bool) {
        guard !scrubbing else { return }
        self.playing = playing
        guard let id, let i = index(of: id) else {
            if followed { place = TapePlace(index: replies.count); landedAway.removeAll() }
            return
        }
        followed = true
        let d = replies[i].duration
        if !playing, i == replies.count - 1, t >= d - 0.05 {
            place = TapePlace(index: replies.count)
            landedAway.removeAll()
            return
        }
        place = TapePlace(index: i, t: max(0, min(t, d)))
        if i == replies.count - 1 { landedAway.removeAll() }
    }

    /// The first reply to play after `id` in tape order: the next one along
    /// whose session is not muted, heard or not (rule 5: playback carries on
    /// in order from where the listener is). With no `id`, the oldest not heard.
    func next(after id: String?) -> Int? {
        guard let id, let i = index(of: id) else { return firstPlayable(from: 0, unheardOnly: true) }
        return firstPlayable(from: i + 1)
    }

    /// The oldest reply not heard, muted sessions left out.
    var firstNotHeard: Int? { firstPlayable(from: 0, unheardOnly: true) }


    /// The player's own clock while a reply plays (rule 6). Past half, the
    /// reply is heard (rule 9).
    @discardableResult
    mutating func progress(_ t: Double) -> Effect {
        guard !atEnd, !scrubbing else { return Effect() }
        place.t = max(0, min(t, replies[place.index].duration))
        place.gap = 0
        return Effect(heard: markHeard(place.index, if: place.t > replies[place.index].duration / 2))
    }

    /// The reply played to its end: heard, then the gap (rule 1).
    @discardableResult
    mutating func finished() -> Effect {
        guard !atEnd else { return Effect(.caughtUp) }
        let i = place.index
        let h = markHeard(i)
        place.t = replies[i].duration
        if i == replies.count - 1 || firstPlayable(from: i + 1) == nil {
            place = TapePlace(index: replies.count)
            landedAway.removeAll()
            return Effect(.caughtUp, heard: h)
        }
        place.gap = 0.0001
        return Effect(.waitGap, heard: h)
    }

    /// How far through the gap (0…1), for drawing the playhead crossing it.
    mutating func gapProgress(_ f: Double) {
        guard place.gap > 0 else { return }
        place.gap = max(0.0001, min(1, f))
    }

    /// The gap is over: on to the next reply (muted sessions skipped).
    @discardableResult
    mutating func gapElapsed() -> Effect {
        guard !atEnd, place.gap > 0 else { return Effect() }
        place = TapePlace(index: place.index + 1)
        guard playing else { return Effect(.stop) }
        return Effect(startHere())
    }

    // MARK: what the listener does

    /// Play (rule 3, 5). At the end with replies not heard earlier on the
    /// tape, goes back to the first of them, as the prototype does; with none,
    /// waits there and plays what lands.
    @discardableResult
    mutating func play() -> Effect {
        playing = true
        scrubbing = false
        if atEnd {
            guard let j = firstPlayable(from: 0, unheardOnly: true) else { return Effect(.caughtUp) }
            place = TapePlace(index: j)
            landedAway.removeAll()
            return Effect(.start(index: j, at: 0))
        }
        if place.gap > 0 { return Effect(.waitGap) }
        return Effect(startHere())
    }

    @discardableResult
    mutating func pause() -> Effect {
        playing = false
        return Effect(.stop)
    }

    @discardableResult
    mutating func toggle() -> Effect { playing ? pause() : play() }

    /// Tap or click a block: its start, and play (rule 7). A muted session's
    /// block does nothing (the app says how to unmute).
    @discardableResult
    mutating func jump(to i: Int, at t: Double = 0, play: Bool = true) -> Effect {
        guard replies.indices.contains(i), !isMuted(i) else { return Effect() }
        place = TapePlace(index: i, t: max(0, min(t, replies[i].duration)))
        if play { playing = true }
        if place.index == replies.count - 1 { landedAway.removeAll() }
        return Effect(playing ? .start(index: i, at: place.t) : .stop)
    }

    /// Next reply (rule 13): the one playing counts as heard (skipped, rule 9).
    @discardableResult
    mutating func next() -> Effect {
        guard !atEnd else { return Effect() }
        let h = markHeard(place.index)
        if let j = firstPlayable(from: place.index + 1) {
            place = TapePlace(index: j)
            return Effect(playing ? .start(index: j, at: 0) : .stop, heard: h)
        }
        place = TapePlace(index: replies.count)
        landedAway.removeAll()
        return Effect(playing ? .caughtUp : .stop, heard: h)
    }

    /// Previous reply (rule 13): back to this one's start once it has played
    /// a little, else the one before.
    @discardableResult
    mutating func previous() -> Effect {
        guard !replies.isEmpty else { return Effect() }
        if !atEnd, (place.gap > 0 || place.t / speed > Tape.restartAfter), !isMuted(place.index) {
            return jump(to: place.index, play: playing)
        }
        let from = atEnd ? replies.count - 1 : place.index - 1
        guard from >= 0, let j = lastPlayable(through: from) else {
            return jump(to: firstPlayable(from: 0) ?? 0, play: playing)
        }
        return jump(to: j, play: playing)
    }

    /// Back or forward 10 s (rule 13), across replies, in listening time.
    @discardableResult
    mutating func seek(by seconds: Double) -> Effect {
        guard !replies.isEmpty else { return Effect() }
        let target = tau(place) + seconds
        if target >= totalListening {
            place = TapePlace(index: replies.count)
            landedAway.removeAll()
            return Effect(playing ? .caughtUp : .stop)
        }
        place = self.place(atTau: target)
        if place.gap > 0 { place = TapePlace(index: place.index + 1) }
        guard playing else { return Effect(.stop) }
        return Effect(startHere())
    }

    /// A hand takes the tape (rule 7). The driver stops the reply's steady
    /// play and follows `scrub(to:)` with short bursts of audio if it likes.
    mutating func beginScrub() { scrubbing = true }

    /// Where the hand has the tape now (from `TapeGeometry.place(atX:)`).
    mutating func scrub(to p: TapePlace) {
        let i = min(max(0, p.index), replies.count)
        place = i >= replies.count ? TapePlace(index: replies.count)
            : TapePlace(index: i, t: max(0, min(p.t, replies[i].duration)), gap: p.gap)
    }

    /// The hand lets go: carries on from there if it was playing (rule 5).
    @discardableResult
    mutating func endScrub() -> Effect {
        scrubbing = false
        if atEnd { landedAway.removeAll(); return Effect(playing ? .caughtUp : .stop) }
        if place.gap > 0 { place = TapePlace(index: place.index + 1) }
        if place.index == replies.count - 1 { landedAway.removeAll() }
        guard playing else { return Effect(.stop) }
        return Effect(startHere())
    }

    /// Mark as heard or not heard by hand (rule 9, 14).
    mutating func setHeard(_ id: String, _ heard: Bool) {
        if let i = index(of: id) { replies[i].heard = heard }
    }

    // MARK: inside

    /// Start the reply under the playhead, or the next one a muted session
    /// does not hold; caught up when none is left.
    private mutating func startHere() -> Action {
        if !atEnd, !isMuted(place.index) { return .start(index: place.index, at: place.t) }
        guard let j = firstPlayable(from: place.index) else {
            place = TapePlace(index: replies.count)
            landedAway.removeAll()
            return .caughtUp
        }
        place = TapePlace(index: j)
        return .start(index: j, at: 0)
    }

    private func firstPlayable(from i: Int, unheardOnly: Bool = false) -> Int? {
        guard i < replies.count else { return nil }
        return (max(0, i)..<replies.count).first { !isMuted($0) && (!unheardOnly || !replies[$0].heard) }
    }

    private func lastPlayable(through i: Int) -> Int? {
        guard i >= 0 else { return nil }
        return stride(from: min(i, replies.count - 1), through: 0, by: -1).first { !isMuted($0) }
    }

    private mutating func markHeard(_ i: Int, if cond: Bool = true) -> [String] {
        guard cond, !replies[i].heard else { return [] }
        replies[i].heard = true
        return [replies[i].id]
    }
}

// MARK: - Geometry

/// The blocks laid out at one time scale: where each reply sits along the
/// tape, how wide, on which track. Width is listening time (rule 1), never
/// narrower than `minWidth` so a short reply stays tappable (rule 11).
struct TapeGeometry {
    struct Block: Equatable {
        let index: Int
        let x: Double
        let w: Double
        let lane: Int
        let duration: Double    // reply time, so a place maps into the block however wide
    }

    let blocks: [Block]
    /// Where the tape ends (and the next reply will land).
    let endX: Double
    /// Points per second of listening time.
    let k: Double
    let gapW: Double

    init(_ tape: Tape, k: Double, minWidth: Double = 28) {
        self.k = k
        let gapW = max(2, Tape.gap * k)
        self.gapW = gapW
        let lane = Dictionary(uniqueKeysWithValues: tape.lanes.enumerated().map { ($1, $0) })
        var x = 0.0, out: [Block] = []
        out.reserveCapacity(tape.count)
        for (i, r) in tape.replies.enumerated() {
            let w = max(minWidth, tape.length(i) * k)
            out.append(Block(index: i, x: x, w: w, lane: lane[r.session] ?? 0, duration: r.duration))
            x += w + gapW
        }
        blocks = out
        endX = out.last.map { $0.x + $0.w } ?? 0
    }

    /// Where `p` sits along the tape. The playhead is fixed; the strip slides
    /// by `playheadX - x(of: place)` (rule 6).
    func x(of p: TapePlace) -> Double {
        guard p.index < blocks.count else { return endX }
        let b = blocks[p.index]
        if p.gap > 0 { return b.x + b.w + p.gap * gapW }
        return b.x + b.w * min(1, max(0, p.t / max(0.0001, b.duration)))
    }

    /// The place under `x` (dragging, rule 7).
    func place(atX x: Double) -> TapePlace {
        guard !blocks.isEmpty, x < endX else { return TapePlace(index: blocks.count) }
        if x <= 0 { return TapePlace(index: 0) }
        // blocks are in x order: the last one starting at or before x
        var lo = 0, hi = blocks.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if blocks[mid].x <= x { lo = mid } else { hi = mid - 1 }
        }
        let b = blocks[lo]
        if x <= b.x + b.w { return TapePlace(index: lo, t: (x - b.x) / b.w * b.duration) }
        return TapePlace(index: lo, t: b.duration, gap: min(1, (x - b.x - b.w) / gapW))
    }

    /// The block a tap at `x` hits, with a little slack either side (rule 7).
    func block(atX x: Double, slack: Double = 2) -> Int? {
        blocks.first { x >= $0.x - slack && x <= $0.x + $0.w + slack }?.index
    }
}

// MARK: - Zoom levels

/// The three levels and the blend between them (rule 12). `z` is continuous:
/// 0 Sessions, 1 Tape, 2 Reading, a little past either end while a pinch
/// overshoots; let go, it settles on the nearest level.
enum TapeLevel: Int, CaseIterable { case sessions = 0, tape = 1, reading = 2 }

struct TapeZoom: Equatable {
    var z: Double = 1

    static let overshoot = 0.12

    /// How far toward Sessions (1 at Sessions, 0 from Tape on).
    var toSessions: Double { Self.clamp(1 - z) }
    /// How far toward Reading (0 up to Tape, 1 at Reading).
    var toReading: Double { Self.clamp(z - 1) }
    var level: TapeLevel { TapeLevel(rawValue: Int(Self.clamp(z, 0, 2).rounded()))! }

    /// A gesture's raw value, kept within the overshoot.
    static func gesture(_ z: Double) -> Double { clamp(z, -overshoot, 2 + overshoot) }

    /// One step in or out (⌘+ ⌘−, rule 12), from the level it is heading to.
    func stepped(_ dir: Int) -> Double { Self.clamp(Double(level.rawValue + dir), 0, 2) }

    /// Points per second at this blend: Sessions fits the whole tape into
    /// each half of the strip, so the playhead never moves (the prototype's
    /// rule); a log blend toward the full scale `k` by Tape.
    func timeScale(k: Double, halfWidth: Double, totalListening: Double) -> Double {
        let fit = min(k, max(0.01, halfWidth) / max(1, totalListening + 2))
        if z >= 1 { return k }
        return exp(Self.lerp(log(fit), log(k), Self.clamp(z)))
    }

    /// The narrowest a block may be: a sliver at Sessions, 28 pt by Tape (rule 11).
    func minWidth(full: Double = 28) -> Double { Self.lerp(3, full, Self.clamp(z)) }

    static func clamp(_ x: Double, _ a: Double = 0, _ b: Double = 1) -> Double { min(b, max(a, x)) }
    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
}
