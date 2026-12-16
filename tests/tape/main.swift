// Tests for shared/Tape.swift, the Tape's model. Run: tests/run-tape-tests.sh
// (verify.sh does). Plain asserts, no XCTest, so Command Line Tools run it.
// Each block names the rule of docs/TAPE-BUILD.md §3 it holds to.

import Foundation

var failures = 0
var checks = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    checks += 1
    if !ok { failures += 1; print("FAIL line \(line): \(what)") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ what: String, line: Int = #line) {
    check(a == b, "\(what): got \(a), want \(b)", line: line)
}
func starts(_ a: Tape.Action, _ i: Int, _ at: Double, _ what: String, line: Int = #line) {
    if case let .start(index, t) = a { check(index == i && abs(t - at) < 1e-9, "\(what): got \(a), want start \(i) at \(at)", line: line) }
    else { check(false, "\(what): got \(a), want start \(i) at \(at)", line: line) }
}
func near(_ a: Double, _ b: Double, _ what: String, tol: Double = 1e-6, line: Int = #line) {
    check(abs(a - b) <= tol, "\(what): got \(a), want \(b)", line: line)
}

let t0 = Date(timeIntervalSince1970: 1_800_000_000)
func r(_ id: String, _ s: String, _ minute: Double, _ dur: Double, heard: Bool = false) -> TapeReply {
    TapeReply(id: id, session: s, created: t0.addingTimeInterval(minute * 60), duration: dur, heard: heard)
}

/// The prototype's starting day: five heard, five waiting.
func day() -> [TapeReply] {
    [r("a", "website", 0, 10, heard: true), r("b", "website", 4, 6, heard: true),
     r("c", "phone-app", 9, 5, heard: true), r("d", "docs", 15, 4, heard: true),
     r("e", "newsletter", 19, 4, heard: true), r("f", "website", 22, 12),
     r("g", "phone-app", 26, 9), r("h", "newsletter", 29, 8),
     r("i", "website", 33, 5), r("j", "docs", 36, 3)]
}

func loaded(_ list: [TapeReply] = day()) -> Tape {
    var t = Tape(); t.sync(list); return t
}

// MARK: rule 2, play order: oldest not heard first

do {
    var t = Tape()
    t.sync(day().shuffled())
    eq(t.replies.map(\.id), ["a","b","c","d","e","f","g","h","i","j"], "backlog in written order")
    eq(t.place.index, 5, "playhead on the oldest not heard")
    eq(t.playing, false, "loading never starts playing")
    eq(t.lanes, ["website", "phone-app", "docs", "newsletter"], "tracks in first-appearance order")

    let all = loaded(day().map { var x = $0; x.heard = true; return x })
    check(all.atEnd, "everything heard: the playhead waits at the end")
}

// MARK: rule 1, listening time and widths

do {
    var t = loaded()
    near(t.totalListening, 66 + 9 * Tape.gap, "total listening time at 1x")
    near(t.tau(TapePlace(index: 1)), 10 + Tape.gap, "tau of the second reply's start")
    near(t.tau(TapePlace(index: 0, t: 5)), 5, "tau inside the first reply")
    near(t.tau(TapePlace(index: 0, t: 10, gap: 0.5)), 10 + Tape.gap / 2, "tau half way through a gap")
    near(t.tau(TapePlace(index: t.count)), t.totalListening, "tau of the end")
    eq(t.place(atTau: 10 + Tape.gap + 3).index, 1, "place from tau")
    near(t.place(atTau: 10 + Tape.gap + 3).t, 3, "place from tau, the time", tol: 1e-9)
    let g1 = TapeGeometry(t, k: 7)
    near(g1.blocks[0].w, 70, "a 10 s reply at 7 pt/s is 70 pt")
    t.setSpeed(2)
    let g2 = TapeGeometry(t, k: 7)
    near(g2.blocks[0].w, 35, "at 2x the same reply is half as wide")
    near(t.totalListening, 33 + 9 * Tape.gap, "at 2x the tape is half as long (gaps stay)")
    // only one block at any point along the tape
    for (a, b) in zip(g2.blocks, g2.blocks.dropFirst()) { check(a.x + a.w < b.x, "blocks never overlap") }
}

// MARK: rule 11, short replies stay tappable

do {
    let t = loaded([r("s", "docs", 0, 0.5), r("l", "docs", 1, 20)])
    let g = TapeGeometry(t, k: 7)
    near(g.blocks[0].w, 28, "a half-second reply is still 28 pt wide")
    eq(g.block(atX: 14), 0, "a tap in its middle hits it")
    // a place inside the short block maps by reply time, not by its padded width
    near(g.x(of: TapePlace(index: 0, t: 0.25)), 14, "half way through a short reply is half way across its block")
    eq(g.place(atX: 14).index, 0, "and back")
    near(g.place(atX: 14).t, 0.25, "and back, the time")
}

// MARK: x and place round trip, drag across replies (rule 7)

do {
    let t = loaded()
    let g = TapeGeometry(t, k: 7)
    for i in 0..<t.count {
        for f in [0.0, 0.3, 0.99] {
            let p = TapePlace(index: i, t: t.replies[i].duration * f)
            let back = g.place(atX: g.x(of: p))
            eq(back.index, i, "round trip index \(i) at \(f)")
            near(back.t, p.t, "round trip time \(i) at \(f)", tol: 1e-6)
        }
    }
    let gapP = g.place(atX: g.blocks[2].x + g.blocks[2].w + g.gapW / 2)
    eq(gapP.index, 2, "a drag into the gap sits after the reply")
    near(gapP.gap, 0.5, "half way through the gap")
    check(g.place(atX: g.endX + 50).index == t.count, "past the end is the end")
    eq(g.place(atX: -10), TapePlace(index: 0), "before the start is the start")
}

// MARK: rule 3, auto-play when caught up

do {
    var t = loaded()
    var e = t.play()
    eq(e.action, .start(index: 5, at: 0), "play starts the oldest not heard")
    // play everything out
    var heardSeen: [String] = []
    while true {
        e = t.progress(t.current!.duration * 0.6)
        heardSeen += e.heard
        e = t.finished()
        if e.action == .caughtUp { break }
        eq(e.action, .waitGap, "a reply's end waits out the gap")
        t.gapProgress(0.5)
        check(t.place.gap > 0, "the playhead is in the gap")
        e = t.gapElapsed()
        guard case .start = e.action else { check(false, "gap leads to the next reply: \(e.action)"); break }
    }
    eq(heardSeen, ["f","g","h","i","j"], "each heard once, at half way, in order")
    check(t.atEnd && t.playing, "caught up and still playing")
    eq(t.waiting.count, 0, "nothing waiting")

    // one lands: it plays at once
    e = t.sync(day() + [r("k", "docs", 40, 7)])
    eq(e.action, .start(index: 10, at: 0), "a reply that lands at the end plays at once")
    // several land together: one after another, in the order they finished
    var u = loaded(day().map { var x = $0; x.heard = true; return x })
    u.play()
    e = u.sync(day() + [r("m", "website", 41, 3), r("l", "docs", 40, 3)])
    eq(e.action, .start(index: 10, at: 0), "the first of several plays")
    eq(u.replies[10].id, "l", "the earliest finished plays first")
    u.finished()
    e = u.gapElapsed()
    eq(e.action, .start(index: 11, at: 0), "then the next, by itself")
}

// MARK: rule 3, a pause he pressed holds

do {
    var t = loaded(day().map { var x = $0; x.heard = true; return x })
    t.play(); t.pause()
    let e = t.sync(day() + [r("k", "docs", 40, 7)])
    eq(e.action, .none, "paused at the end: a landing reply waits")
    eq(t.place, TapePlace(index: 10), "and sits right under the playhead")
    eq(t.play().action, .start(index: 10, at: 0), "play then plays it")
}

// MARK: rule 4, never yank

do {
    var t = loaded()
    t.play()
    t.jump(to: 2)                     // dragged back to re-hear an old one
    t.progress(1.5)
    let e = t.sync(day() + [r("k", "docs", 40, 7)])
    eq(e.action, .none, "a reply landing while away does not move the voice")
    eq(t.place.index, 2, "the playhead stays")
    near(t.place.t, 1.5, "and so does its time")
    eq(t.newAhead, 1, "1 new")
    eq(t.replies.last?.id, "k", "it lands at the right-hand end")
    // playback carries on in order from there
    t.finished(); let g = t.gapElapsed()
    eq(g.action, .start(index: 3, at: 0), "carries on in order")
    // reaching the end clears the badge
    t.jump(to: 10)
    eq(t.newAhead, 0, "1 new clears once it is reached")
}

// MARK: a late reply from the past never plays again

do {
    var t = loaded()
    t.play()                          // on f (22 min)
    let late = r("x", "docs", 2, 4, heard: true)   // written at 2 min, arrives now
    let e = t.sync(day() + [late])
    eq(e.action, .none, "a backfill does not touch playback")
    eq(t.replies.firstIndex { $0.id == "x" }, 1, "it takes its place in the past")
    eq(t.current?.id, "f", "the playhead stays on its reply")
    eq(t.newAhead, 0, "and it is not new")
}

// MARK: replies the app lets go of

do {
    var t = loaded()
    t.play()                          // f playing
    var list = day(); list.removeAll { $0.id == "f" }
    let e = t.sync(list)
    eq(e.action, .start(index: 5, at: 0), "the reply playing was removed: the next plays")
    eq(t.current?.id, "g", "the next one")
    list.removeAll { $0.id == "a" }
    t.sync(list)
    eq(t.current?.id, "g", "a removal behind the playhead keeps it on its reply")
}

// MARK: rule 5, the tape is the catch-up

do {
    var t = loaded()
    t.pause()
    t.scrub(to: TapePlace(index: t.count))
    eq(t.endScrub().action, .stop, "dragged to the end while paused: nothing plays")
    var e = t.play()
    eq(e.action, .start(index: 5, at: 0), "play at the end goes back to the first not heard (the prototype)")

    var h = loaded(day().map { var x = $0; x.heard = true; return x })
    e = h.play()
    eq(e.action, .caughtUp, "all heard: play waits at the end")
}

// MARK: rule 7, drag to scrub, tap a block, tap a word

do {
    var t = loaded()
    t.play()
    t.beginScrub()
    eq(t.progress(3).action, .none, "the player's clock is ignored while a hand holds the tape")
    t.scrub(to: TapePlace(index: 7, t: 2))
    eq(t.place, TapePlace(index: 7, t: 2), "the playhead follows the hand")
    eq(t.endScrub().action, .start(index: 7, at: 2), "let go while playing: plays from there")
    t.scrub(to: TapePlace(index: 3, t: 4, gap: 0.4))
    eq(t.endScrub().action, .start(index: 4, at: 0), "let go in a gap: the next reply from its start")

    var u = loaded()
    eq(u.jump(to: 1).action, .start(index: 1, at: 0), "tap a block: its start, and play")
    check(u.playing, "tapping plays")
    eq(u.jump(to: 8, at: 2.4).action, .start(index: 8, at: 2.4), "tap a word: the voice jumps there")
}

// MARK: rule 9, heard

do {
    var t = loaded()
    t.play()
    eq(t.progress(5.9).heard, [], "under half: not heard")
    eq(t.progress(6.1).heard, ["f"], "past half: heard")
    eq(t.progress(9).heard, [], "heard only once")
    eq(t.next().heard, [], "Next on a reply already heard reports nothing new")
    eq(t.current?.id, "g", "next went on")
    eq(t.next().heard, ["g"], "Next reply counts the one skipped as heard")
    // dragging across a reply never marks it heard
    var u = loaded()
    u.beginScrub(); u.scrub(to: TapePlace(index: 8, t: 1)); u.endScrub()
    check(!u.replies[6].heard && !u.replies[7].heard, "dragged past: still not heard")
    u.setHeard("h", true)
    check(u.replies[7].heard, "marked heard by hand")
    u.setHeard("h", false)
    check(!u.replies[7].heard, "and not heard again")
}

// MARK: rule 10, mute a session: its blocks are skipped

do {
    var t = loaded()
    t.setMuted("phone-app", true)
    t.play()
    t.finished()
    eq(t.gapElapsed().action, .start(index: 7, at: 0), "phone-app's reply is skipped")
    eq(t.jump(to: 6).action, .none, "tapping a muted block does nothing")
    var u = loaded()
    u.play()
    eq(u.setMuted("website", true).action, .start(index: 6, at: 0), "muting the session playing moves on")
    eq(u.state(of: "website"), .muted, "its header says muted")
    eq(u.waiting.count, 2, "muted replies are not waiting (h and j; f and i are muted, g plays)")
    eq(u.setMutedSessions(["website", "docs"]).action, .none, "muting another session leaves the voice alone")
    var w = loaded()
    w.setMuted("website", true)
    eq(w.play().action, .start(index: 6, at: 0), "play on a muted reply starts the next playable one")
    var z = loaded()
    for s in ["website", "phone-app", "newsletter", "docs"] { z.setMuted(s, true) }
    eq(z.play().action, .caughtUp, "everything muted: nothing to play")
}

// MARK: rule 13, the transport

do {
    var t = loaded()
    t.play()
    t.progress(3)
    eq(t.previous().action, .start(index: 5, at: 0), "previous after 2 s: this reply's start")
    t.progress(1)
    eq(t.previous().action, .start(index: 4, at: 0), "previous right after the start: the reply before")
    var s = loaded(); s.play(); s.progress(4)
    starts(s.seek(by: 10).action, 6, 2 - Tape.gap, "forward 10 s crosses into the next reply")
    starts(s.seek(by: -10).action, 5, 4, "back 10 s comes back")
    var e = loaded(); e.play(); e.progress(11)
    eq(e.seek(by: 999).action, .caughtUp, "forward past the end: caught up")
    var p = loaded(); p.play(); p.setSpeed(2); p.progress(4)
    starts(p.seek(by: 2).action, 5, 8, "at 2x, 2 s of listening is 4 s of reply")
    // waiting and time to go
    var w = loaded(); w.play(); w.progress(2)
    eq(w.waiting.count, 4, "4 waiting besides the one playing")
    near(w.waiting.seconds, 25 + 10, "their time plus the rest of this one")
    eq(w.state(of: "website"), .playing, "its track says playing")
    w.pause()
    eq(w.state(of: "website"), .pausedHere, "paused here")
    eq(w.state(of: "newsletter"), .waiting(1), "1 waiting")
    eq(w.state(of: "docs"), .waiting(1), "docs has one waiting")
}

// MARK: rule 12, zoom levels: the anchor never moves

do {
    let t = loaded()
    var cur = t
    cur.play(); cur.progress(5)                           // f, 5 s of 12
    let half = 300.0
    var lastFrac: Double? = nil
    for step in 0...40 {
        let z = Double(step) / 20                          // 0…2
        let zoom = TapeZoom(z: z)
        let k = zoom.timeScale(k: 7, halfWidth: half, totalListening: cur.totalListening)
        let g = TapeGeometry(cur, k: k, minWidth: zoom.minWidth())
        let b = g.blocks[cur.place.index]
        let x = g.x(of: cur.place)
        check(x >= b.x && x <= b.x + b.w, "z \(z): the playhead stays inside the playing reply")
        let frac = (x - b.x) / b.w
        if let lf = lastFrac { near(frac, lf, "z \(z): the same spot within the reply", tol: 1e-9) }
        lastFrac = frac
        if z <= 0.0001 {
            check(g.endX <= 2 * half + 1, "Sessions fits the whole tape into the strip")
        }
    }
    eq(TapeZoom(z: 0.4).level, .sessions, "settles on the nearest level")
    eq(TapeZoom(z: 0.6).level, .tape, "settles on the nearest level")
    eq(TapeZoom(z: 1.7).level, .reading, "settles on the nearest level")
    near(TapeZoom.gesture(3), 2 + TapeZoom.overshoot, "a pinch overshoots only a little")
    near(TapeZoom(z: 1).stepped(1), 2, "⌘+ from Tape is Reading")
    near(TapeZoom(z: 0).stepped(-1), 0, "⌘− at Sessions stays")
    near(TapeZoom(z: 0).minWidth(), 3, "a sliver at Sessions")
    near(TapeZoom(z: 1).minWidth(), 28, "28 pt from Tape on")
    near(TapeZoom(z: 1.5).toReading, 0.5, "half way to Reading")
    near(TapeZoom(z: 0.25).toSessions, 0.75, "most of the way to Sessions")
}

// MARK: rule 6, following an app's own player (the Mac)

do {
    var t = loaded()
    t.follow(id: "g", t: 3, playing: true)
    eq(t.place, TapePlace(index: 6, t: 3), "the playhead goes where the player is")
    check(t.playing, "and plays")
    t.follow(id: "j", t: 3, playing: false)
    check(t.atEnd, "the last reply played to its end is the end")
    let e = t.sync(day() + [r("k", "docs", 40, 7)])
    eq(e.action, .none, "the app's own player decides whether it plays")
    eq(t.place, TapePlace(index: 10), "...and a landing reply is right under the playhead")
    t.follow(id: nil, t: 0, playing: false)
    check(t.atEnd, "nothing loaded after something played: the end")
    eq(t.next(after: "c"), 3, "next after c is d, heard or not")
    eq(t.next(after: nil), 5, "with nothing played, the oldest not heard")
    t.setMuted("docs", true)
    eq(t.next(after: "c"), 4, "a muted session's reply is passed over")
    eq(t.next(after: "k"), nil, "nothing after the last one")
    var u = loaded()
    u.follow(id: nil, t: 0, playing: false)
    eq(u.place.index, 5, "before anything has played, nil leaves the playhead on the oldest not heard")
}

// MARK: rule 4: a reply landing right after the one playing is just next

do {
    var t = loaded()
    t.follow(id: "j", t: 1, playing: true)          // the last reply plays
    t.sync(day() + [r("k", "docs", 40, 7), r("l", "web", 41, 3)])
    eq(t.newAhead, 1, "the first to land is simply next; only the one after it counts as new")
}

// MARK: the reader's page (shared/TapeDoc.swift, 12/6: formatting like Claude's replies)

func spoken(_ text: String, from: Double = 0, step: Double = 0.5) -> [TapeWord] {
    var t = from
    return text.split(separator: " ").map { w in defer { t += step }; return TapeWord(w: String(w), s: t, e: t + step * 0.8) }
}

do {
    let md = """
    The fixes are **merged**, and the run is green.

    ## Next

    - **P1, the voice:** it can't be cut short.
      It runs to the end.
    - Second point
    1. Numbered one

    ```
    ./build.sh --no-install
    ```

    > A quote here.

    | Name | Count |
    |---|---|
    | apples | 3 |
    """
    let words = spoken("speakyspeak tape . [1:54 pm] The fixes are merged , and the run is green . Next P1 , the voice : it can't be cut short . It runs to the end . Second point one Numbered one A quote here . Name Count apples three")
    let d = TapeDoc(markdown: md, words: words)
    let kinds = d.blocks.map(\.kind)
    eq(kinds.count, 8, "blocks: paragraph, heading, two items, a numbered item, code, quote, table")
    eq(kinds[0], .paragraph, "a paragraph")
    eq(kinds[1], .heading(2), "## is a heading")
    eq(kinds[2], .item(depth: 0, marker: "•"), "- is a bullet")
    eq(d.blocks[2].plain, "P1, the voice: it can't be cut short. It runs to the end.", "a wrapped line joins its item, bold marks gone")
    eq(kinds[4], .item(depth: 0, marker: "1."), "1. keeps its number")
    eq(kinds[5], .code, "a code block")
    eq(kinds[6], .quote, "a quote")
    eq(kinds[7], .table, "a table")
    eq(d.blocks[7].rows.count, 2, "the table's |---| line is dropped")
    eq(d.blocks[0].plain, "The fixes are merged, and the run is green.", "the paragraph shows without ** marks")
    check(d.timed, "the voice matched the page")
    // the spoken heading is left off: the first page word is "The", said at 2.5 s (word 5)
    near(d.tokens[0].start ?? -1, 2.5, "the first page word starts when the voice says it, after the heading")
    eq(d.started(by: 0), 0, "nothing said before the voice reaches the page")
    eq(d.started(by: 2.5), 1, "the first word is being said at its start")
    eq(d.saying(at: 2.6), 0, "...and it is the word being said")
    eq(d.started(by: 1000), d.tokens.count, "everything said by the end")
    // code is never spoken and has no tokens
    eq(d.blocks[5].tokens.count, 0, "code has no words to light")
    // "3" on the page, "three" in the voice: unmatched, it goes with the word before
    let last = d.tokens.count - 1
    check(!d.tokens[last].matched, "a word said differently is not matched")
    eq(d.tokens[last].start, d.tokens[last - 1].start, "...and lights with the word before it")
    // a tap on a word jumps to when it is said
    near(d.time(of: 1) ?? -1, 3.0, "a tap on the second word: 3.0 s")
    near(d.time(ofBlock: 1) ?? -1, d.tokens[d.blocks[1].tokens.lowerBound].start ?? -2, "a block starts at its first word")
    check(d.plain.hasPrefix("The fixes are merged, and the run is green. Next P1"), "one line for the Sessions rows: \(d.plain.prefix(50))")
    check(!d.plain.contains("build.sh"), "...without the code")

    // no markdown: the spoken words make one paragraph, punctuation set back
    let p = TapeDoc(markdown: nil, words: spoken("web . [9:01 am] Hello , world . Done"))
    eq(p.blocks.count, 1, "one paragraph from the voice")
    eq(p.blocks[0].plain, "Hello, world. Done", "spoken tokens read as text")
    eq(p.tokens.count, 3, "three words")
    near(p.tokens[0].start ?? -1, 2.0, "timed from the voice, after its heading")

    // no timings at all: shown, nothing lit
    let q = TapeDoc(markdown: "Just text.", words: [])
    eq(q.tokens.count, 2, "words on the page")
    check(!q.timed, "untimed")
    eq(q.started(by: 100), 0, "nothing said")
}

print("tape tests: \(checks - failures)/\(checks) passed")
exit(failures == 0 ? 0 : 1)
