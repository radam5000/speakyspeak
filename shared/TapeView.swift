// TapeView.swift: the Tape screen, one SwiftUI view for the Mac, the iPhone and
// the iPad (docs/TAPE-BUILD.md; the spec is docs/tape-prototype/index.html).
//
// Every reply is a block on its session's track, as long as it takes to say,
// sliding under one fixed orange playhead, with the words being spoken above.
// One continuous zoom moves between Sessions, Tape and Reading.
//
// The app hands it a `TapeScreenModel` wired to its own player (the Mac's
// TapeHub over Deck; the phone's, later). Nothing here plays sound: the model
// works out what should happen with `Tape` and asks the app through `perform`.
//
// Speed (Adam, 12/6: "light and fast and responsive and efficient on all
// devices"): the strip is one Canvas, drawn only while something moves
// (playing, a drag, a zoom, a landing); the words redraw only when the word
// being said changes; nothing ticks while nothing plays.

import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - What the app tells the screen

/// One word as the voice said it, with its time in the reply (1x seconds).

/// How a reply is labelled: its session's name and colour, when it was
/// written, which Mac it came from.
struct TapeReplyInfo: Equatable {
    var title: String
    var time: String            // "2:27 PM"
    var source: String          // "on the Pro", or ""
    var tint: UInt32            // the session's colour (SessionTint on both apps)
    var preview: String         // its first words, for the block's label
    var canOpen: Bool           // Open in Claude
}

/// What the screen asks the app to do.
enum TapeCommand: Equatable {
    case start(id: String, at: Double)  // play this reply from here
    case cue(id: String, at: Double)    // put it under the playhead, paused
    case resume                         // carry on with the reply that is loaded
    case pause
    case end                            // nothing to play: rest at the end
    case hold(Bool)                     // new replies wait (true) or play as they land (false) (12/7)
    case playOne(Bool)                  // stop after each reply (true) or play on (false) (12/7)
    case rate(Double)
    case volume(Double)
    case mute(session: String, Bool)
    case heard(id: String, Bool)
    case allHeard
    case keepNewest(Int)                // every reply but the newest n goes (one undo step)
    case open(id: String)
    case route(String)
    case list                           // back to the list (Settings ▸ Look)
    case settings
}

/// Where replies can play (the route menu).
struct TapeRoute: Equatable, Identifiable { let id: String; let label: String; let on: Bool }

// MARK: - Colours: Claude's own (TAPE-BUILD §2)

struct TapePalette {
    let bg, box, box2, tx, tx2, tx3, grey, line, ink, onInk, lane, h1, h2, wbox: Color
    let dark: Bool
    static let orange = rgb(0xD97757)

    static let light = TapePalette(
        bg: rgb(0xFFFFFF), box: rgb(0xF3F3F3), box2: rgb(0xE6E6E6), tx: rgb(0x191919), tx2: rgb(0x737373),
        tx3: rgb(0xB3B3B3), grey: rgb(0xB9B9B9), line: Color.black.opacity(0.08), ink: rgb(0x191919),
        onInk: .white, lane: rgb(0xF6F6F6), h1: rgb(0xE2E2E2), h2: rgb(0xEFEFEF), wbox: rgb(0xECECEC), dark: false)
    static let darkP = TapePalette(
        bg: rgb(0x191919), box: rgb(0x252525), box2: rgb(0x333333), tx: rgb(0xEFEFEF), tx2: rgb(0x9C9C9C),
        tx3: rgb(0x5F5F5F), grey: rgb(0x6B6B6B), line: Color.white.opacity(0.08), ink: rgb(0xEFEFEF),
        onInk: rgb(0x191919), lane: rgb(0x212121), h1: rgb(0x2C2C2C), h2: rgb(0x222222), wbox: rgb(0x363636), dark: true)
    static func of(_ scheme: ColorScheme) -> TapePalette { scheme == .dark ? darkP : light }

    static func rgb(_ v: UInt32) -> Color {
        Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

// MARK: - Sizes per device (the prototype's CFG)

struct TapeMetrics {
    var compact: Bool          // the iPhone, or a narrow Mac or iPad window: no header column
    var padX: Double
    var headW: Double
    var laneH: Double
    var laneGap: Double
    var thinH: Double
    var headH: Double          // the "Tape · width is listening time" row
    var fontSize: Double
    var rowFont: Double
    var column: Double         // the words' column width
    var readPeek: Double
    var grabGap: Double
    var drag: Double           // points of divider drag per level

    static func mac(width: Double) -> TapeMetrics {
        if width < 560 { return phone(width: width, fontScale: 0.95) }
        return TapeMetrics(compact: false, padX: 24, headW: 150, laneH: 44, laneGap: 6, thinH: 34, headH: 30,
                           fontSize: 24, rowFont: 16.5, column: 720, readPeek: 120, grabGap: 22, drag: 240)
    }
    static func pad(width: Double) -> TapeMetrics {
        if width < 600 { return phone(width: width, fontScale: 1) }
        return TapeMetrics(compact: false, padX: 28, headW: 170, laneH: 52, laneGap: 8, thinH: 40, headH: 32,
                           fontSize: 28, rowFont: 19, column: 780, readPeek: 150, grabGap: 24, drag: 280)
    }
    static func phone(width: Double, fontScale: Double = 1) -> TapeMetrics {
        TapeMetrics(compact: true, padX: 0, headW: 0, laneH: 42, laneGap: 8, thinH: 36, headH: 0,
                    fontSize: 21 * fontScale, rowFont: 16, column: width - 44, readPeek: 90, grabGap: 26, drag: 250)
    }
}

// MARK: - The model behind the screen

final class TapeScreenModel: ObservableObject {
    /// Bumps when the replies, mutes, speed or play state change: what the
    /// screen's ordinary views watch. The playhead itself is read per frame.
    @Published private(set) var version = 0
    @Published var oneLane = false
    /// The app's own ⋯ menu, when it has one (the Mac's PlayerMenuItems, the same
    /// menu as every other window); nil: the screen's own menu below.
    var menu: (() -> AnyView)?
    @Published private(set) var toastText: String?
    @Published private(set) var moving = false     // frames wanted: a drag, zoom, landing or inertia
    @Published private(set) var hostPlaying = false
    /// The tape's view was moved off the playhead by a hand (it holds still there).
    @Published private(set) var tapeAway = false
    /// The reader's text size, times the device's own (⋯ ▸ Text size; kept between launches).
    @Published private(set) var textScale: Double = {
        let v = UserDefaults.standard.double(forKey: "tapeTextScale")
        return v > 0 ? min(max(v, TapeScreenModel.textScales.first!), TapeScreenModel.textScales.last!) : 1
    }()
    /// ⋯ ▸ Keep only the newest (Adam, 12/6: "30, 20, 10, 5 etc").
    static let keepChoices = [50, 30, 20, 10, 5]
    static let textScales: [Double] = [0.6, 0.7, 0.8, 0.9, 1, 1.15, 1.3, 1.5, 1.75]

    private(set) var tape = Tape()
    /// The zoom, 0 Sessions … 2 Reading; read per frame.
    private(set) var z: Double = 1
    /// Points per second at Tape (⌘ wheel or + −).
    private(set) var k: Double = 7
    private var oneLaneBlend: Double = 0

    // the app's side
    var clock: () -> (id: String?, t: Double, playing: Bool) = { (nil, 0, false) }
    var info: (TapeReply) -> TapeReplyInfo = { r in TapeReplyInfo(title: r.session, time: "", source: "", tint: 0x6E92BF, preview: "", canOpen: false) }
    var loadWords: (TapeReply) -> [TapeWord] = { _ in [] }
    /// The reply as Claude wrote it (markdown), when the app has it.
    var loadMarkdown: (TapeReply) -> String? = { _ in nil }
    var perform: (TapeCommand) -> Void = { _ in }
    var routes: () -> [TapeRoute] = { [] }
    var rate: () -> Double = { 1 }
    var volume: () -> Double = { 1 }

    private var wordCache: [String: [TapeWord]] = [:]
    private var docCache: [String: TapeDoc] = [:]
    private var ampCache: [String: [Float]] = [:]
    private var infoCache: [String: TapeReplyInfo] = [:]
    private var landedAt: [String: Date] = [:]
    private var zAnim: (from: Double, to: Double, start: Date, dur: Double)?
    private var laneAnim: (from: Double, to: Double, start: Date)?
    private var lastFrame: Date?
    private var toastGen = 0
    /// Where the strip sits in its window, top-left origin (for test clicks).
    var stripFrame: CGRect = .zero
    /// The last frame drawn (for test clicks).
    private(set) var lastDrawn: Frame?
    private var geomKey: [Double] = []
    private var geomCache: TapeGeometry?

    init() {}

    // MARK: the app feeds it

    /// The app's replies and mutes, every time they change.
    func update(_ replies: [TapeReply], muted: Set<String>, speed: Double, playing: Bool) {
        followClock()
        let before = Set(tape.replies.map(\.id))
        let wasEmpty = tape.replies.isEmpty
        tape.setMutedSessions(muted)
        tape.setSpeed(speed)
        tape.sync(replies)
        if !wasEmpty {
            let now = Date()
            for r in tape.replies where !before.contains(r.id) && r.created > now.addingTimeInterval(-600) {
                landedAt[r.id] = now
            }
            if landedAt.values.contains(where: { now.timeIntervalSince($0) < 2 }) { setMoving() }
        }
        for id in infoCache.keys where tape.index(of: id) == nil { infoCache[id] = nil }
        for id in docCache.keys where tape.index(of: id) == nil { docCache[id] = nil }
        hostPlaying = playing
        geomCache = nil
        version &+= 1
    }

    /// The reply's words as the voice said them (cached).
    func words(_ r: TapeReply) -> [TapeWord] {
        if let w = wordCache[r.id] { return w }
        let w = loadWords(r)
        if !w.isEmpty { wordCache[r.id] = w }
        return w
    }

    /// The reply's page: its markdown in blocks, each word timed to the voice (cached).
    func doc(_ r: TapeReply) -> TapeDoc {
        if let d = docCache[r.id] { return d }
        let ws = words(r)
        let d = TapeDoc(markdown: loadMarkdown(r), words: ws)
        if !ws.isEmpty { docCache[r.id] = d }
        return d
    }

    /// A step bigger or smaller (0 back to the device's size).
    func stepText(_ dir: Int) {
        let ss = Self.textScales
        let i = ss.firstIndex { $0 >= textScale - 0.001 } ?? ss.count - 1
        let v = dir == 0 ? 1 : ss[max(0, min(ss.count - 1, i + dir))]
        guard v != textScale else { return }
        textScale = v
        UserDefaults.standard.set(v, forKey: "tapeTextScale")
        toast("Text size \(Int((v * 100).rounded())) %")
    }

    func infoOf(_ r: TapeReply) -> TapeReplyInfo {
        if let i = infoCache[r.id] { return i }
        let i = info(r)
        infoCache[r.id] = i
        return i
    }

    // MARK: per frame

    private func followClock() {
        let c = clock()
        tape.follow(id: c.id, t: c.t, playing: c.playing)
    }

    /// Everything one frame draws.
    struct Frame {
        let now: Date
        let z: Double
        let s: Double, r: Double, q: Double
        let geom: TapeGeometry
        let x: Double            // where the playhead sits along the strip
        let vx: Double           // where the view's middle sits along it (x, unless a hand moved the view)
        let cur: Int?            // the reply under the playhead
        let place: TapePlace
        let lanes: [String]
        let lh: Double, lg: Double
        let tvH: Double, headH: Double
        let tapeTop: Double
        let wordsTop: Double, wordsH: Double
        let tvW: Double
        func laneTop(_ i: Int) -> Double { (1 - q) * Double(i) * (lh + lg) }
    }

    /// SPEAKYSPEAK_TAPE_PERF=1: every 2 s of frames, how many and how late (the host logs it).
    var log: (String) -> Void = { _ in }
    private static let perf = ProcessInfo.processInfo.environment["SPEAKYSPEAK_TAPE_PERF"] == "1"
    private var perfGaps: [Double] = []
    private var perfStart = Date()
    private var perfBuild = 0.0

    private func perfNote(_ now: Date, prev: Date?, built: Double) {
        if let l = prev, now.timeIntervalSince(l) < 1 { perfGaps.append(now.timeIntervalSince(l)) }
        perfBuild += built
        guard now.timeIntervalSince(perfStart) >= 2 else { return }
        if perfGaps.count > 4 {
            let s = perfGaps.sorted()
            let p95 = s[min(s.count - 1, Int(Double(s.count) * 0.95))]
            log(String(format: "tape perf: frames %d, p95 gap %.1f ms, max %.1f ms, over 34 ms %d, frame() %.2f ms each",
                       s.count, p95 * 1000, (s.last ?? 0) * 1000, s.filter { $0 > 0.034 }.count, perfBuild / Double(s.count) * 1000))
        }
        perfGaps.removeAll(); perfBuild = 0; perfStart = now
    }

    func frame(_ now: Date, size: CGSize, m: TapeMetrics) -> Frame {
        let t0 = Self.perf ? CACurrentMediaTime() : 0, prev = lastFrame
        defer { if Self.perf { perfNote(now, prev: prev, built: CACurrentMediaTime() - t0) } }
        let dt = lastFrame.map { min(0.064, now.timeIntervalSince($0)) } ?? 0
        lastFrame = now
        if let a = zAnim {
            let p = min(1, now.timeIntervalSince(a.start) / a.dur)
            z = a.from + (a.to - a.from) * Self.ease(p)
            if p >= 1 { zAnim = nil }
        }
        if let a = laneAnim {
            let p = min(1, now.timeIntervalSince(a.start) / 0.38)
            oneLaneBlend = a.from + (a.to - a.from) * Self.ease(p)
            if p >= 1 { laneAnim = nil }
        }
        if !tape.scrubbing { followClock() }

        let W = Double(size.width), H = Double(size.height)
        let zoom = TapeZoom(z: z)
        let s = zoom.toSessions, r = zoom.toReading
        let q = max(oneLaneBlend * TapeZoom.clamp(z), r)
        let lanes = tape.lanes
        let n = Double(max(1, lanes.count))
        let rulerH = 22.0, rowGap = lanes.count > 5 ? 4.0 : 8.0, top0 = 10.0
        let tapeBottom = H - 6
        let headH = m.headH * TapeZoom.clamp(1 - s - r)
        let availS = tapeBottom - top0 - rulerH - 6
        let rowH = max(28, (availS - (n - 1) * rowGap) / n)
        // many sessions: tighter tracks, and the tape may take more of the height
        // (the words keep at least a few lines); One lane is there for a crowd
        let crowded = n > 5
        let gap0 = crowded ? 4 : m.laneGap
        var lh0 = min(m.laneH, max(crowded ? 20 : 14, (H * (crowded ? 0.62 : 0.55) - headH - rulerH - 4 - (n - 1) * gap0) / n))
        lh0 = max(10, min(lh0, (H - 150 - headH - rulerH - (n - 1) * gap0) / n))
        var lh = TapeZoom.lerp(lh0, rowH, s)
        lh = TapeZoom.lerp(lh, m.thinH, r)
        let lg = TapeZoom.lerp(gap0, rowGap, s)
        let lanesH = (1 - q) * (n * lh + (n - 1) * lg) + q * lh
        let tvH = rulerH + lanesH + 4
        let tapeTop = tapeBottom - tvH - headH
        let wordsTop = top0
        let wordsH = max(0, tapeTop - m.grabGap - wordsTop)
        let tvW = m.compact ? W : W - 2 * m.padX - m.headW

        let kEff = zoom.timeScale(k: k, halfWidth: tvW / 2 - 18, totalListening: tape.totalListening)
        let minW = zoom.minWidth()
        let key = [Double(version), kEff, minW, tape.speed]
        let geom: TapeGeometry
        if let g = geomCache, key == geomKey { geom = g } else {
            geom = TapeGeometry(tape, k: kEff, minWidth: minW)
            geomCache = geom; geomKey = key
        }
        let x = geom.x(of: tape.place)
        let vx = viewX(now: now, dt: dt, x: x, s: s, geom: geom, tvW: tvW)

        // stop asking for frames once nothing moves
        if zAnim == nil, laneAnim == nil, panInertia == nil, panBack == nil, !panHeld, !pinching,
           !landedAt.values.contains(where: { now.timeIntervalSince($0) < 1.7 }) {
            if moving { DispatchQueue.main.async { if self.moving { self.moving = false } } }
        }
        let fr = Frame(now: now, z: z, s: s, r: r, q: q, geom: geom, x: x, vx: vx, cur: tape.currentIndex,
                       place: tape.place, lanes: lanes, lh: lh, lg: lg, tvH: tvH, headH: headH,
                       tapeTop: tapeTop, wordsTop: wordsTop, wordsH: wordsH, tvW: tvW)
        lastDrawn = fr
        return fr
    }

    func landing(_ id: String, _ now: Date) -> Double? {
        guard let t = landedAt[id] else { return nil }
        let p = now.timeIntervalSince(t)
        if p > 1.7 { return nil }
        return p
    }

    /// A reply's loudness, a bar every 1/12 s, from when its words are said.
    func amplitude(_ r: TapeReply) -> [Float] {
        if let a = ampCache[r.id] { return a }
        let ws = words(r)
        let n = max(4, Int(ceil(r.duration * 12)))
        var seed = UInt64(truncatingIfNeeded: r.id.hashValue) | 1
        func rnd() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Float(seed >> 40) / Float(1 << 24)
        }
        var a = [Float](repeating: 0.08, count: n)
        var wi = 0
        for j in 0..<n {
            let t = Double(j) / 12
            while wi < ws.count, ws[wi].e < t { wi += 1 }
            if ws.isEmpty || (wi < ws.count && ws[wi].s <= t) {
                a[j] = max(0.14, min(1, rnd() * 0.75 + 0.25))
            }
        }
        ampCache[r.id] = a
        return a
    }

    // MARK: what the listener does

    private func run(_ e: Tape.Effect) {
        let c = clock()
        switch e.action {
        case .none: break
        case .start(let i, let at):
            let id = tape.replies[i].id
            if id == c.id, !c.playing, abs(at - c.t) < 0.4 { perform(.resume) } else { perform(.start(id: id, at: at)) }
        case .stop:
            if c.playing { perform(.pause) }
            if !tape.atEnd {
                let id = tape.replies[tape.place.index].id
                if id != c.id || abs(tape.place.t - c.t) > 0.3 { perform(.cue(id: id, at: tape.place.t)) }
            } else { perform(.end) }
        case .waitGap: break
        case .caughtUp:
            perform(.end)
            toast(tape.waiting.count == 0 ? "All heard. New replies play as they land." : "End of the tape")
        }
        for id in e.heard { perform(.heard(id: id, true)) }
    }

    /// Nothing plays and the next reply plays the moment it lands: the host
    /// says (the Mac's Deck.waitingForNext), and the play button shows it (12/7)
    var hostWaiting: () -> Bool = { false }
    /// Play One (true) or Play All (false), the host's (Deck.playOne; 12/7)
    var hostPlayOne: () -> Bool = { false }
    func setPlayOne(_ on: Bool) { perform(.playOne(on)); version &+= 1 }
    var waitingForNext: Bool { !hostPlaying && hostWaiting() }

    func togglePlay() {
        followClock()
        // waiting for the next reply: the button stops the waiting, and new
        // replies wait until play is pressed again (12/7)
        if waitingForNext { perform(.hold(true)); version &+= 1; return }
        if tape.playing { perform(.pause); return }
        perform(.hold(false))
        if playheadOutOfView { backToPlayhead() }
        let wasEnd = tape.atEnd
        let e = tape.play()
        if wasEnd, case .start = e.action { toast("Going back to the first reply not heard") }
        run(e)
    }
    func next() { followClock(); backToPlayhead(); if tape.atEnd { toast("Nothing after this yet"); return }; run(tape.next()) }
    func previous() { followClock(); backToPlayhead(); run(tape.previous()) }
    func seek(by s: Double) { followClock(); backToPlayhead(); run(tape.seek(by: s)) }
    /// Play reply `i` from `t`. From the words, the tape's view comes back to
    /// the playhead; from a click on the tape (`keepView`), the view holds
    /// still and the playhead goes to the spot clicked.
    func jump(to i: Int, at t: Double = 0, keepView: Bool = false) {
        followClock()
        guard tape.replies.indices.contains(i) else { return }
        if tape.isMuted(i) { toast("\(infoOf(tape.replies[i]).title) is muted. Unmute it from its row's name."); return }
        if !keepView { backToPlayhead() }
        run(tape.jump(to: i, at: t, play: true))
    }
    func jump(id: String, at t: Double) { if let i = tape.index(of: id) { jump(to: i, at: t) } }
    func jumpToFirstNew() {
        followClock()
        backToPlayhead()
        guard let i = tape.replies.indices.first(where: { $0 > tape.place.index && !tape.replies[$0].heard && !tape.isMuted($0) }) else { return }
        run(tape.jump(to: i, play: true))
    }
    func toggleMute(_ session: String) {
        let m = !tape.mutedSessions.contains(session)
        perform(.mute(session: session, m))
        let title = tape.replies.first { $0.session == session }.map { infoOf($0).title } ?? session
        toast(m ? "\(title) muted: its replies are skipped" : "\(title) unmuted")
    }

    // MARK: looking along the tape (12/6, Adam: "scroll right and left to
    // see before and after in the timeline. But the playhead doesn't actually
    // jump to the next location until you click on it")

    /// Where the view's middle sits while a hand has moved it off the playhead; nil: on the playhead.
    private var panX: Double?
    private var panStartX = 0.0
    private var panInertia: Double?            // points per second, after a flick
    private var panHeld = false                // a hand or a wheel on it now
    private var panBack: (from: Double, start: Date)?
    private var lastEdge = 0.0                 // the playhead's place in the view last frame, from its middle
    private var wheelGen = 0

    private func viewX(now: Date, dt: Double, x: Double, s: Double, geom: TapeGeometry, tvW: Double) -> Double {
        if var v = panInertia, let p = panX {
            v *= pow(0.9, dt / 0.016)
            panX = clampPan(p + v * dt, geom, tvW)
            panInertia = abs(v) < 20 ? nil : v
        }
        // toward Sessions the whole tape fits: the view goes back to the playhead
        if s > 0.01, let p = panX, panBack == nil { panBack = (p, now) }
        if let b = panBack {
            let p = min(1, now.timeIntervalSince(b.start) / 0.45)
            if p < 1 { return b.from + (x - b.from) * Self.ease(p) }
            panBack = nil; panX = nil
            DispatchQueue.main.async { if self.panX == nil, self.tapeAway { self.tapeAway = false } }
        }
        guard let p = panX else { return x }
        // played on past the view's right edge: the view comes back to the playhead
        let e = x - p, edge = tvW / 2 - 24
        if tape.playing, !panHeld, panInertia == nil, lastEdge <= edge, e > edge {
            panBack = (p, now)
            DispatchQueue.main.async { self.setMoving() }
        }
        lastEdge = e
        return p
    }

    private func clampPan(_ v: Double, _ g: TapeGeometry, _ tvW: Double) -> Double {
        min(max(v, -tvW / 2 + 60), g.endX + tvW / 2 - 60)
    }

    /// The playhead is outside the view.
    var playheadOutOfView: Bool {
        guard let f = lastDrawn else { return false }
        return abs(f.x - f.vx) > f.tvW / 2
    }

    func beginPan() {
        let p = lastDrawn?.vx ?? panX ?? 0
        panInertia = nil; panBack = nil
        panX = p; panStartX = p; panHeld = true
        lastEdge = (lastDrawn?.x ?? p) - p
        if !tapeAway { tapeAway = true }
        setMoving()
    }
    func pan(by dx: Double) {
        guard panHeld, let f = lastDrawn else { return }
        panX = clampPan(panStartX - dx, f.geom, f.tvW)
    }
    func endPan(velocity v: Double) {
        panHeld = false
        if abs(v) > 80 { panInertia = max(-3000, min(3000, -v)); setMoving() }
    }
    /// A wheel or a trackpad: the view moves, the playhead stays.
    func panStep(_ dx: Double) {
        if panX == nil || panBack != nil { beginPan() }
        panHeld = true; panInertia = nil
        if let f = lastDrawn { panX = clampPan((panX ?? f.x) + dx, f.geom, f.tvW) }
        setMoving()
        wheelGen += 1
        let g = wheelGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [weak self] in
            if let self, self.wheelGen == g { self.panHeld = false }
        }
    }
    /// The view glides back to the playhead, which stays in the middle again.
    func backToPlayhead() {
        guard panX != nil, panBack == nil else { return }
        panInertia = nil; panHeld = false
        panBack = (lastDrawn?.vx ?? panX!, Date())
        setMoving()
    }

    // MARK: zoom levels (rule 12)

    private(set) var pinching = false
    private var pinchStart: Double = 1
    func animateZ(to target: Double, duration d: Double = 0.46) {
        let to = TapeZoom.clamp(target, 0, 2)
        zAnim = (z, to, Date(), d * max(0.4, abs(to - z)))
        setMoving()
    }
    func stepLevel(_ dir: Int) {
        let base = zAnim?.to ?? z.rounded()
        animateZ(to: base + Double(dir))
    }
    func settle() { animateZ(to: z.rounded(), duration: 0.42) }
    func beginPinch() { if !pinching { pinching = true; pinchStart = z; zAnim = nil; setMoving() } }
    func pinch(_ scale: Double) { z = TapeZoom.gesture(pinchStart + log2(max(0.01, scale)) * 1.3) }
    func pinchDelta(_ dz: Double) { beginPinch(); z = TapeZoom.gesture(z + dz) ; pinchStart = z }
    func endPinch() { pinching = false; settle() }
    func dragDivider(from z0: Double, dy: Double, drag: Double) { beginPinch(); z = TapeZoom.gesture(z0 + dy / drag) }
    func setOneLane(_ on: Bool) {
        oneLane = on
        laneAnim = (oneLaneBlend, on ? 1 : 0, Date())
        if z > 1.5, !on { animateZ(to: 1) }
        setMoving()
    }
    func zoomTime(_ f: Double) {
        let k0 = k
        k = min(60, max(1.2, k * f))
        // a view moved off the playhead keeps its distance from it, in time
        if let p = panX, let fr = lastDrawn { panX = fr.x + (p - fr.x) * k / k0 }
        geomCache = nil
        toast("Time scale \(Int((k * 10).rounded()) / 10) points a second")
        setMoving()
    }
    var currentZ: Double { z }

    /// A session's row at Sessions: zoom into Tape at its next reply.
    func goSession(_ session: String) {
        followClock()
        let ci = tape.currentIndex ?? 0
        let idx = tape.replies.indices
        let j = idx.first { $0 >= ci && tape.replies[$0].session == session && !tape.replies[$0].heard }
            ?? idx.first { tape.replies[$0].session == session && !tape.replies[$0].heard }
            ?? idx.last { tape.replies[$0].session == session }
        if let j, j != tape.place.index, !tape.isMuted(j) { run(tape.jump(to: j, play: tape.playing)) }
        animateZ(to: 1)
    }

    func setMoving() { if !moving { moving = true } }

    func toast(_ s: String) {
        toastGen += 1
        let g = toastGen
        toastText = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.9) { [weak self] in
            if self?.toastGen == g { self?.toastText = nil }
        }
    }

    /// Where block `i` shows in the window (top-left origin), if it is on screen.
    func blockPoint(_ i: Int) -> CGPoint? {
        guard let f = lastDrawn, f.geom.blocks.indices.contains(i), stripFrame.width > 0 else { return nil }
        let b = f.geom.blocks[i]
        let x = b.x + b.w / 2 + (f.tvW / 2 - f.vx)
        guard x > 0, x < f.tvW else { return nil }
        let li = f.lanes.firstIndex(of: tape.replies[i].session) ?? 0
        let y = 22 + f.laneTop(li) + f.lh / 2
        return CGPoint(x: stripFrame.minX + x, y: stripFrame.minY + y)
    }

    static func ease(_ t: Double) -> Double { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }
    static func fmt(_ s: Double) -> String {
        let v = max(0, Int(s + 1e-6))
        return "\(v / 60):" + String(format: "%02d", v % 60)
    }
}

// MARK: - The screen

struct TapeScreen<Leading: View, BarBackground: View>: View {
    @ObservedObject var model: TapeScreenModel
    var device: Device = .mac
    var leading: Leading
    var barBackground: BarBackground
    @Environment(\.colorScheme) private var scheme

    enum Device { case mac, pad, phone }

    var body: some View {
        let pal = TapePalette.of(scheme)
        GeometryReader { outer in
            let m = metrics(outer.size.width)
            VStack(spacing: 0) {
                TapeTopBar(model: model, pal: pal, m: m, leading: leading)
                    .background(barBackground)
                GeometryReader { geo in
                    // every frame the display has, playing too: at 20 a second the
                    // tape and the words stepped visibly (Adam, 12/8: "everything is
                    // super jerky and slow", on the Timeline)
                    TimelineView(.animation(minimumInterval: nil, paused: !(model.hostPlaying || model.moving))) { ctx in
                        let f = model.frame(ctx.date, size: geo.size, m: m)
                        TapeMiddle(model: model, f: f, m: m, pal: pal, size: geo.size)
                    }
                }
                TapeTransport(model: model, pal: pal, m: m)
            }
            .background(pal.bg)
            .overlay(alignment: .bottom) { toast(pal, m) }
        }
        .foregroundStyle(pal.tx)
    }

    private func metrics(_ w: CGFloat) -> TapeMetrics {
        switch device {
        case .mac: return .mac(width: Double(w))
        case .pad: return .pad(width: Double(w))
        case .phone: return .phone(width: Double(w))
        }
    }

    @ViewBuilder private func toast(_ pal: TapePalette, _ m: TapeMetrics) -> some View {
        if let t = model.toastText {
            Text(t)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(pal.onInk)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(pal.ink))
                .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
                .padding(.bottom, m.compact ? 132 : 86)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }
}

// MARK: top bar

private struct TapeTopBar<Leading: View>: View {
    @ObservedObject var model: TapeScreenModel
    let pal: TapePalette
    let m: TapeMetrics
    let leading: Leading

    var body: some View {
        let w = model.tape.waiting
        Group {
            if m.compact {
                // narrow: the level control follows the window buttons (the
                // host's title steps aside, TapeCompactKey)
                HStack(spacing: 6) {
                    leading.environment(\.tapeCompact, true)
                    TapeLevelControl(model: model, pal: pal, compact: true)
                    Spacer(minLength: 4)
                    TapeRouteButton(model: model, pal: pal, pill: false)
                    TapeMoreMenu(model: model, pal: pal)
                }
            } else {
                ZStack {
                    HStack(spacing: 6) {
                        leading
                        Spacer(minLength: 8)
                        Text(w.count > 0 ? "\(w.count) waiting" : "All heard")
                            .font(.system(size: 12)).foregroundStyle(pal.tx2).monospacedDigit()
                            .padding(.trailing, 4)
                        TapeRouteButton(model: model, pal: pal, pill: true)
                        TapeMoreMenu(model: model, pal: pal)
                    }
                    TapeLevelControl(model: model, pal: pal, compact: false)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 49)
        .overlay(alignment: .bottom) { Rectangle().fill(pal.line).frame(height: 0.5) }
    }
}

/// True in a narrow Tape: the host's own bits of the top bar keep it short.
struct TapeCompactKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var tapeCompact: Bool {
        get { self[TapeCompactKey.self] }
        set { self[TapeCompactKey.self] = newValue }
    }
}

/// "Sessions · Tape · Reading", its thumb following the zoom as it moves.
private struct TapeLevelControl: View {
    @ObservedObject var model: TapeScreenModel
    let pal: TapePalette
    var compact = false
    private let items: [(String, String)] = [("Sessions", "rectangle.grid.1x2"), ("Timeline", "line.3.horizontal.decrease"), ("Text", "text.alignleft")]

    var body: some View {
        let bw: CGFloat = compact ? 74 : 88
        TimelineView(.animation(minimumInterval: nil, paused: !model.moving)) { _ in
            let z = TapeZoom.clamp(model.currentZ, 0, 2)
            let on = Int(z.rounded())
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7)
                    .fill(pal.dark ? TapePalette.rgb(0x3A3A3A) : pal.bg)
                    .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
                    .frame(width: bw, height: 25)
                    .offset(x: CGFloat(z) * bw)
                HStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { i in
                        Button { model.animateZ(to: Double(i)) } label: {
                            HStack(spacing: 5) {
                                if !compact { Image(systemName: items[i].1).font(.system(size: 11)) }
                                Text(items[i].0).font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(i == on ? pal.tx : pal.tx2)
                            .frame(width: bw, height: 25)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(items[i].0)
                        .accessibilityAddTraits(i == on ? .isSelected : [])
                    }
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 9).fill(pal.box))
        }
    }
}

private struct TapeRouteButton: View {
    @ObservedObject var model: TapeScreenModel
    let pal: TapePalette
    let pill: Bool

    var body: some View {
        let routes = model.routes()
        let on = routes.first { $0.on }
        if routes.count > 1 {
            Menu {
                Section("Where it plays") {
                    ForEach(routes) { r in
                        Button { model.perform(.route(r.id)) } label: {
                            if r.on { Label(r.label, systemImage: "checkmark") } else { Text(r.label) }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "airplayaudio").font(.system(size: 12)).foregroundStyle(pal.tx2)
                    if pill { Text(on?.label ?? "").font(.system(size: 12, weight: .medium)) }
                }
                .padding(.horizontal, pill ? 11 : 6).frame(height: 27)
                .background(Capsule().fill(pill ? pal.box : .clear))
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            .accessibilityLabel("Where it plays: \(on?.label ?? "")")
        }
    }
}

private struct TapeMoreMenu: View {
    @ObservedObject var model: TapeScreenModel
    let pal: TapePalette

    var body: some View {
        if let mk = model.menu {
            Menu { mk() } label: { dots }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More")
        } else {
            own
        }
    }

    private var dots: some View {
        Image(systemName: "ellipsis").font(.system(size: 15, weight: .medium))
            .foregroundStyle(pal.tx2)
            .frame(width: 30, height: 30).contentShape(Rectangle())
    }

    @ViewBuilder private var own: some View {
        let t = model.tape
        let cur = t.current
        Menu {
            if let cur {
                Button(cur.heard ? "Mark this reply not heard" : "Mark this reply heard") {
                    model.perform(.heard(id: cur.id, !cur.heard))
                }
            }
            Button("Mark all as heard") { model.perform(.allHeard) }
            if let cur, model.infoOf(cur).canOpen {
                Button("Open \(model.infoOf(cur).title) in Claude") { model.perform(.open(id: cur.id)) }
            }
            Divider()
            Section("Mute") {
                ForEach(t.lanes, id: \.self) { s in
                    let title = t.replies.first { $0.session == s }.map { model.infoOf($0).title } ?? s
                    Button { model.toggleMute(s) } label: {
                        if t.mutedSessions.contains(s) { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            }
            Menu("Keep only the newest") {
                ForEach(TapeScreenModel.keepChoices, id: \.self) { n in
                    Button("\(n) replies") { model.perform(.keepNewest(n)) }.disabled(t.count <= n)
                }
            }
            .disabled(t.count <= TapeScreenModel.keepChoices.last!)
            Divider()
            Section("Text size") {
                Button("Larger (⌥⌘+)") { model.stepText(1) }.disabled(model.textScale >= TapeScreenModel.textScales.last!)
                Button("Smaller (⌥⌘−)") { model.stepText(-1) }.disabled(model.textScale <= TapeScreenModel.textScales.first!)
                Button("Usual size (⌥⌘0)") { model.stepText(0) }.disabled(model.textScale == 1)
            }
            Divider()
            Button(model.oneLane ? "Row per session" : "One row") { model.setOneLane(!model.oneLane) }
            Button("List view") { model.perform(.list) }
            Button("Settings…") { model.perform(.settings) }
        } label: { dots }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("More")
    }
}

// MARK: the middle: words above, the tape below

private struct TapeMiddle: View {
    @ObservedObject var model: TapeScreenModel
    let f: TapeScreenModel.Frame
    let m: TapeMetrics
    let pal: TapePalette
    let size: CGSize
    @State private var dividerZ: Double?

    var body: some View {
        let W = Double(size.width)
        ZStack(alignment: .topLeading) {
            // the words (rule 8)
            let said = Self.said(model, f)
            let fs = m.fontSize * model.textScale
            TapeWords(model: model, cur: f.cur, sc: said.0, nw: said.1,
                      fontSize: fs, column: min(max(m.column, fs * 30), W - 40), width: W, height: f.wordsH,
                      anchor: (TapeZoom.lerp(6, m.readPeek, f.r) * 2).rounded() / 2, pal: pal, version: model.version)
                .equatable()
                .frame(width: W, height: max(0, f.wordsH))
                .opacity(TapeZoom.clamp(1 - f.s * 1.3))
                .offset(y: f.wordsTop)
                .allowsHitTesting(f.s < 0.5)

            // the divider: the same zoom as the pinch
            Capsule().fill(pal.box2).frame(width: 40, height: 5)
                .frame(width: 120, height: 22).contentShape(Rectangle())
                .offset(x: W / 2 - 60, y: f.tapeTop - m.grabGap / 2 - 11)
                .gesture(DragGesture(minimumDistance: 3)
                    .onChanged { g in
                        if dividerZ == nil { dividerZ = model.currentZ }
                        model.dragDivider(from: dividerZ ?? 1, dy: Double(g.translation.height), drag: m.drag)
                    }
                    .onEnded { _ in dividerZ = nil; model.endPinch() })
                .onTapGesture { model.animateZ(to: model.currentZ.rounded() == 2 ? 1 : 2) }
                .accessibilityLabel("Drag: Sessions, Timeline, Text")

            // the tape's header row (Mac and iPad)
            if !m.compact, f.headH > 1 {
                TapeHeaderRow(model: model, pal: pal)
                    .padding(.leading, m.padX + 2).padding(.trailing, m.padX)
                    .frame(width: W, height: f.headH)
                    .clipped()
                    .opacity(TapeZoom.clamp(1 - f.s * 2 - f.r * 2))
                    .offset(y: f.tapeTop)
            }

            // track names (Mac and iPad)
            if !m.compact {
                TapeHeads(model: model, f: f, pal: pal, m: m,
                          key: [Double(model.version), model.hostPlaying ? 1 : 0, (f.lh * 2).rounded(), (f.q * 50).rounded(), (f.s * 50).rounded(), (f.z * 50).rounded(), Double(f.cur ?? -1), f.place.index == model.tape.count ? 1 : 0])
                    .equatable()
                    .frame(width: m.headW, height: f.tvH, alignment: .topLeading)
                    .offset(x: m.padX, y: f.tapeTop + f.headH)
            }

            TapeStrip(model: model, f: f, m: m, pal: pal)
                .frame(width: f.tvW, height: f.tvH)
                .offset(x: m.compact ? 0 : m.padX + m.headW, y: f.tapeTop + f.headH)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .gesture(MagnifyGesture()
            .onChanged { v in model.beginPinch(); model.pinch(Double(v.magnification)) }
            .onEnded { _ in model.endPinch() })
    }
}

extension TapeMiddle {
    /// How many page words of the reply under the playhead the voice has
    /// started, and which is being said (-1: none).
    static func said(_ model: TapeScreenModel, _ f: TapeScreenModel.Frame) -> (Int, Int) {
        guard let cur = f.cur else { return (0, -1) }
        let d = model.doc(model.tape.replies[cur])
        if model.tape.atEnd { return (d.tokens.count, -1) }
        let t = f.place.t
        guard t > 0.01 || model.tape.playing else { return (0, -1) }
        return (d.started(by: t), d.saying(at: t) ?? -1)
    }
}

private struct TapeHeaderRow: View {
    @ObservedObject var model: TapeScreenModel
    let pal: TapePalette

    var body: some View {
        HStack(spacing: 10) {
            Text("Timeline").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(pal.tx2)
            Text("width is listening time").font(.system(size: 11.5)).foregroundStyle(pal.tx3)
            Spacer()
            HStack(spacing: 0) {
                seg("Row per session", on: !model.oneLane) { model.setOneLane(false) }
                seg("One row", on: model.oneLane) { model.setOneLane(true) }
            }
            .padding(2).background(RoundedRectangle(cornerRadius: 8).fill(pal.box))
            Button { model.zoomTime(1 / 1.4) } label: { icon("minus.magnifyingglass") }.buttonStyle(.plain)
                .help("Zoom out (−)").accessibilityLabel("Zoom the time out")
            Button { model.zoomTime(1.4) } label: { icon("plus.magnifyingglass") }.buttonStyle(.plain)
                .help("Zoom in (+)").accessibilityLabel("Zoom the time in")
        }
    }
    private func seg(_ t: String, on: Bool, _ a: @escaping () -> Void) -> some View {
        Button(action: a) {
            Text(t).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(on ? pal.tx : pal.tx2)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? (pal.dark ? TapePalette.rgb(0x3A3A3A) : pal.bg) : .clear))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private func icon(_ s: String) -> some View {
        Image(systemName: s).font(.system(size: 14)).foregroundStyle(pal.tx2).frame(width: 26, height: 26).contentShape(Rectangle())
    }
}

/// The track names at the left: name, mute bell, and what the track is doing.
private struct TapeHeads: View, Equatable {
    let model: TapeScreenModel
    let f: TapeScreenModel.Frame
    let pal: TapePalette
    let m: TapeMetrics
    let key: [Double]     // what it draws: redrawn only when this changes, not every frame
    static func == (a: TapeHeads, b: TapeHeads) -> Bool { a.key == b.key && a.pal.dark == b.pal.dark }

    var body: some View {
        let t = model.tape
        ZStack(alignment: .topLeading) {
            ForEach(Array(f.lanes.enumerated()), id: \.element) { i, s in
                let first = t.replies.first { $0.session == s }
                let inf = first.map { model.infoOf($0) }
                let st = t.state(of: s)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Circle().fill(TapePalette.rgb(inf?.tint ?? 0x888888)).frame(width: 8, height: 8)
                        Text(inf?.title ?? s).font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(st == .muted ? pal.tx2 : pal.tx).lineLimit(1)
                        // the bells in one column at the right edge of the names
                        // (Adam, 12/8: "I would adjust so those bell icons are all
                        // right justified")
                        Spacer(minLength: 0)
                        Button { model.toggleMute(s) } label: {
                            Image(systemName: st == .muted ? "bell.slash" : "bell")
                                .font(.system(size: 11)).foregroundStyle(st == .muted ? pal.tx2 : pal.tx3)
                                .frame(width: 22, height: 22).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(st == .muted ? "Unmute \(inf?.title ?? s)" : "Mute \(inf?.title ?? s)")
                        .accessibilityLabel(st == .muted ? "Unmute \(inf?.title ?? s)" : "Mute \(inf?.title ?? s)")
                    }
                    if f.lh > 30 {
                        Text(Self.say(st)).font(.system(size: 11, weight: st == .playing ? .medium : .regular))
                            .foregroundStyle(st == .playing ? TapePalette.orange : pal.tx2)
                            .padding(.leading, 15).lineLimit(1)
                    }
                }
                .padding(.top, TapeZoom.lerp(max(0, (f.lh - 34) / 2), 10, f.s))
                .frame(width: m.headW - 8, height: f.lh, alignment: .topLeading)
                .contentShape(Rectangle())
                .onTapGesture { if f.z < 0.6 { model.goSession(s) } }
                .offset(y: 22 + f.laneTop(i))
                .opacity(TapeZoom.clamp(1 - f.q * 2.4))
                .allowsHitTesting(f.q < 0.5)
            }
            // one lane: one name for all of it
            VStack(alignment: .leading, spacing: 2) {
                Text("All sessions").font(.system(size: 12.5, weight: .semibold))
                let w = t.waiting.count
                Text(w > 0 ? "\(w) waiting" : "all heard").font(.system(size: 11)).foregroundStyle(pal.tx2)
            }
            .frame(height: f.lh)
            .offset(y: 22)
            .opacity(TapeZoom.clamp(f.q * 2.4 - 1.4))
            .allowsHitTesting(false)
        }
    }

    static func say(_ s: Tape.SessionState) -> String {
        switch s {
        case .muted: return "muted"
        case .playing: return "playing"
        case .pausedHere: return "paused here"
        case .waiting(let n): return "\(n) waiting"
        case .allHeard: return "all heard"
        }
    }
}

// MARK: the strip: lanes, blocks, ruler, playhead (one Canvas)

private struct TapeStrip: View {
    @ObservedObject var model: TapeScreenModel
    let f: TapeScreenModel.Frame
    let m: TapeMetrics
    let pal: TapePalette
    @State private var dragging = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas(rendersAsynchronously: false) { ctx, size in draw(ctx, size) }
            // Sessions: one row per session, its latest line (rule 12)
            if f.s > 0.6 { rows }
            // phone: a name chip on each lane
            if m.compact { tags }
            // the view moved off the playhead and it is out of sight: a way back
            let px = f.tvW / 2 + f.x - f.vx
            if model.tapeAway, px < -1 || px > f.tvW + 1, f.s < 0.5 {
                Button { model.backToPlayhead() } label: {
                    HStack(spacing: 3) {
                        if px < 0 { Image(systemName: "arrow.left") }
                        Text("Back to what's playing")
                        if px > 0 { Image(systemName: "arrow.right") }
                    }
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(TapePalette.orange))
                }
                .buttonStyle(.plain)
                .help("Back to what's playing")
                .accessibilityLabel("Back to what's playing")
                .frame(maxWidth: .infinity, alignment: px < 0 ? .leading : .trailing)
                .padding(.horizontal, 4)
                .frame(height: 20)
            }
            // "1 new" (rule 4)
            let n = model.tape.newAhead
            if n > 0 {
                Button { model.jumpToFirstNew() } label: {
                    Text("\(n) new →").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(TapePalette.orange))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(n) new: go to the first")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .padding(.trailing, 6)
            }
        }
        .contentShape(Rectangle())
        .background(GeometryReader { g in
            Color.clear.onAppear { model.stripFrame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, v in model.stripFrame = v }
        })
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in
                // a drag moves the view along the tape; the playhead stays (a click moves it)
                if !dragging, abs(g.translation.width) > 4 { dragging = true; model.beginPan() }
                if dragging { model.pan(by: Double(g.translation.width)) }
            }
            .onEnded { g in
                if dragging {
                    dragging = false
                    let v = Double(g.predictedEndTranslation.width - g.translation.width) * 2
                    model.endPan(velocity: v)
                } else {
                    tap(g.location)
                }
            })
        #if os(macOS)
        .background(WheelCatcher(onScroll: { dx, dy in model.panStep(abs(dx) > abs(dy) ? dx : dy) }, onZoom: { dz in model.pinchDelta(dz) }, onZoomEnd: { model.endPinch() }))
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityLabel("The timeline: drag to look along it, click to play from a spot")
    }

    private func tap(_ p: CGPoint) {
        let lx = Double(p.x), ly = Double(p.y) - 22
        if f.s > 0.5 {
            let i = Int(floor(ly / (f.lh + f.lg)))
            if f.lanes.indices.contains(i) { model.goSession(f.lanes[i]) }
            return
        }
        let xs = f.vx + (lx - f.tvW / 2)
        guard let i = f.geom.block(atX: xs) else { return }
        let r = model.tape.replies[i]
        let li = f.lanes.firstIndex(of: r.session) ?? 0
        let top = f.laneTop(li)
        if f.q < 0.5, ly < top - 3 || ly > top + f.lh + 3 { return }
        // the very spot clicked (12/6, Adam: "it jumps to that precise location")
        let b = f.geom.blocks[i]
        let t = min(max(0, (xs - b.x) / max(1, b.w) * b.duration), max(0, b.duration - 0.05))
        model.jump(to: i, at: t, keepView: true)
    }

    private var rows: some View {
        let t = model.tape
        return ZStack(alignment: .topLeading) {
            ForEach(Array(f.lanes.enumerated()), id: \.element) { i, s in
                let own = t.replies.filter { $0.session == s }
                let last = own.last
                let isCur = t.current?.session == s && !t.atEnd && !t.mutedSessions.contains(s)
                let st = t.state(of: s)
                let timeText = Text(isCur ? (t.current.map { model.infoOf($0).time } ?? "") : (last.map { model.infoOf($0).time } ?? ""))
                    .font(.system(size: 11)).foregroundColor(pal.tx2).monospacedDigit()
                Group {
                    if f.lh < 56, !m.compact {
                        // a crowd of sessions: one line each, its time at the end
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            rowText(isCur: isCur, last: last, muted: st == .muted)
                                .font(.system(size: m.rowFont * 0.85, design: .serif)).lineLimit(1)
                            Spacer(minLength: 0)
                            timeText
                        }
                        .padding(.top, 3)
                    } else {
                        let lines = max(1, min(3, Int((f.lh - 26) / (m.rowFont * 1.35))))
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 7) {
                                if m.compact {
                                    Circle().fill(TapePalette.rgb(last.map { model.infoOf($0).tint } ?? 0x888888)).frame(width: 8, height: 8)
                                    Text(last.map { model.infoOf($0).title } ?? s).font(.system(size: 12.5, weight: .semibold))
                                    Text(TapeHeads.say(st)).font(.system(size: 11.5)).foregroundStyle(isCur ? TapePalette.orange : pal.tx2)
                                }
                                Spacer(minLength: 0)
                                timeText
                            }
                            rowText(isCur: isCur, last: last, muted: st == .muted)
                                .font(.system(size: m.rowFont, design: .serif))
                                .lineLimit(lines)
                        }
                        .padding(.top, m.compact ? 9 : 10)
                    }
                }
                .padding(.horizontal, m.compact ? 12 : 14)
                .frame(width: f.tvW, height: max(0, f.lh - (f.lh < 56 ? 8 : 18)), alignment: .topLeading)
                .clipped()
                .offset(y: 22 + f.laneTop(i))
            }
        }
        .opacity(TapeZoom.clamp(f.s * 2.5 - 1.5))
        .allowsHitTesting(false)
    }

    private func rowText(isCur: Bool, last: TapeReply?, muted: Bool) -> Text {
        let t = model.tape
        if isCur, let cur = t.current {
            // the sentence being spoken, said words dark
            let d = model.doc(cur)
            let n = d.started(by: f.place.t)
            let k = max(0, min(d.tokens.count - 1, n - 1))
            guard d.tokens.indices.contains(k) else { return Text(d.plain) }
            let tk = d.tokens[k]
            let b = d.blocks[tk.block]
            if case .table = b.kind { return Text(b.plain).foregroundColor(pal.tx) }
            let chars = Array(b.plain)
            var a = min(tk.range.lowerBound, chars.count)
            while a > 0, !(".!?".contains(chars[a - 1]) && (a >= chars.count || chars[a].isWhitespace)) { a -= 1 }
            while a < chars.count, chars[a].isWhitespace { a += 1 }
            let cut = n > 0 ? min(chars.count, max(a, tk.range.upperBound)) : a
            return Text("\(Text(String(chars[a..<cut])).foregroundColor(pal.tx))\(Text(String(chars[cut...])).foregroundColor(pal.grey))")
        }
        guard let last else { return Text("") }
        let d = model.doc(last)
        let txt = d.tokens.isEmpty ? model.infoOf(last).preview : d.plain
        return Text(txt).foregroundColor(muted ? pal.tx3 : pal.tx2)
    }

    private var tags: some View {
        let t = model.tape
        return ZStack(alignment: .topLeading) {
            ForEach(Array(f.lanes.enumerated()), id: \.element) { i, s in
                let r = t.replies.first { $0.session == s }
                let inf = r.map { model.infoOf($0) }
                Button { model.toggleMute(s) } label: {
                    HStack(spacing: 4) {
                        Circle().fill(TapePalette.rgb(inf?.tint ?? 0x888888)).frame(width: 6, height: 6)
                        Text(inf?.title ?? s).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(pal.tx2)
                        if t.mutedSessions.contains(s) { Image(systemName: "bell.slash").font(.system(size: 9)) }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 6).fill(pal.bg).shadow(color: pal.lane, radius: 6, x: 6))
                }
                .buttonStyle(.plain)
                .offset(x: 8, y: 22 + f.laneTop(i) + f.lh / 2 - 10)
                .opacity(TapeZoom.clamp(f.z) * TapeZoom.clamp(1 - f.q * 1.6) * (f.s > 0.5 ? 0 : 1))
                .allowsHitTesting(f.z > 0.6 && f.q < 0.4)
            }
        }
    }

    // MARK: drawing

    private func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        let W = f.tvW, cx = W / 2
        let off = cx - f.vx           // the strip slides under the playhead (rule 6), or holds where a hand moved it
        let px = cx + f.x - f.vx      // the playhead: the middle, unless the view was moved
        let t = model.tape
        let lanesTop = 22.0
        let lanesH = Double(size.height) - lanesTop
        let laneIndex = Dictionary(uniqueKeysWithValues: f.lanes.enumerated().map { ($1, $0) })

        // lanes
        for (i, s) in f.lanes.enumerated() {
            let top = lanesTop + f.laneTop(i)
            let rect = CGRect(x: 0, y: top, width: W, height: f.lh)
            let op = i == 0 ? 1 : TapeZoom.clamp(1 - f.q * 1.2)
            guard op > 0.01 else { continue }
            var c = ctx
            c.opacity = op
            let path = Path(roundedRect: rect, cornerRadius: 8)
            c.fill(path, with: .color(pal.lane))
            if t.mutedSessions.contains(s) { hatch(c, path, rect, pal.h2, step: 8) }
        }
        _ = lanesH

        // blocks: only those on screen
        let bt = TapeZoom.lerp(TapeZoom.lerp(4, f.lh - 14, f.s), 3, f.r)
        let bh = max(4, TapeZoom.lerp(TapeZoom.lerp(f.lh - 8, 10, f.s), f.lh - 6, f.r))
        let labOp = TapeZoom.clamp(f.z * 1.5 - 0.5)
        let wh = min(22, max(8, (f.lh - 8) * 0.38))
        let lo = f.vx - cx - 40, hi = f.vx + cx + 40
        for b in f.geom.blocks where b.x + b.w >= lo && b.x <= hi {
            let r = t.replies[b.index]
            let inf = model.infoOf(r)
            let muted = t.mutedSessions.contains(r.session)
            let isCur = b.index == f.cur && !t.atEnd
            let lane = laneIndex[r.session] ?? 0
            var rect = CGRect(x: b.x + off, y: lanesTop + f.laneTop(lane) + bt, width: b.w, height: bh)
            var c = ctx
            if let p = model.landing(r.id, f.now) {
                let e = min(1, p / 0.9)
                let k = 1 - pow(1 - e, 3)
                c.opacity = min(1, p / 0.5)
                rect = rect.offsetBy(dx: 0, dy: -34 * (1 - k))
                let sc = 0.6 + 0.4 * k
                rect = rect.insetBy(dx: rect.width * (1 - sc) / 2, dy: rect.height * (1 - sc) / 2)
            }
            let path = Path(roundedRect: rect, cornerRadius: 6)
            let tint = TapePalette.rgb(inf.tint)
            if muted {
                c.fill(path, with: .color(pal.h2))
                hatch(c, path, rect, pal.h1, step: 7)
            } else if r.heard && !isCur {
                c.fill(path, with: .color(tint.opacity(pal.dark ? 0.26 : 0.18)))
            } else {
                c.fill(path, with: .color(tint))
            }
            // waveform, and the spoken part darker (the fill)
            if !muted, f.z > 0.5, rect.width > 10, rect.height >= 26 {
                let amp = model.amplitude(r)
                let wave = wavePath(amp, rect, wh)
                let light = r.heard && !isCur
                c.stroke(wave, with: .color(light ? tint.opacity(0.55) : .white.opacity(0.42)), lineWidth: 1.6)
                if isCur {
                    let fx = rect.width * min(1, max(0, f.place.gap > 0 ? 1 : f.place.t / max(0.0001, r.duration)))
                    var fc = c
                    fc.clip(to: Path(CGRect(x: rect.minX, y: rect.minY, width: fx, height: rect.height)))
                    fc.fill(path, with: .color(.black.opacity(0.26)))
                    fc.stroke(wave, with: .color(.white.opacity(0.95)), lineWidth: 1.6)
                }
            }
            // its label: the time and first words, or a dot when narrow (rule 11)
            if labOp > 0.02 {
                // the label sits at the top of a tall block, in the middle of a thin one
                let ly = rect.height < 30 ? rect.minY + max(1, (rect.height - 14) / 2) : rect.minY + 5
                var lc = c
                lc.opacity *= labOp
                lc.clip(to: path)
                let color: Color = muted ? pal.tx3 : (r.heard && !isCur ? pal.tx2 : .white)
                if muted {
                    if rect.width > 60 {
                        lc.draw(Text("muted").font(.system(size: 11, weight: .semibold)).foregroundColor(color),
                                at: CGPoint(x: rect.minX + 7, y: ly), anchor: .topLeading)
                    }
                } else if rect.width < 38 {
                    lc.fill(Path(ellipseIn: CGRect(x: rect.midX - 3, y: ly + 4, width: 6, height: 6)), with: .color(color))
                } else {
                    var label = Text("")
                    if rect.width > 120 { label = Text(inf.time.replacingOccurrences(of: " PM", with: "").replacingOccurrences(of: " AM", with: "") + "  ").fontWeight(.medium) }
                    label = label + Text(inf.preview)
                    lc.draw(label.font(.system(size: m.compact ? 11 : 11)).fontWeight(.semibold).foregroundColor(color),
                            in: CGRect(x: rect.minX + 7, y: ly, width: rect.width - 12, height: 14))
                }
            }
            if let p = model.landing(r.id, f.now) {
                ctx.stroke(Path(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 6),
                           with: .color(TapePalette.orange.opacity(max(0, 1 - p / 1.6))), lineWidth: 2)
            }
        }

        // "new replies land here"
        let landOp = TapeZoom.clamp(f.z * 2 - 1) * (f.r > 0.5 ? 0 : 1)
        if landOp > 0.02 {
            var c = ctx
            c.opacity = landOp
            let lx = f.geom.endX + off + 8, ly = lanesTop + f.laneTop(0) + f.lh / 2
            c.stroke(Path(ellipseIn: CGRect(x: lx, y: ly - 3, width: 6, height: 6)), with: .color(pal.tx3), lineWidth: 1.5)
            c.draw(Text("new replies land here").font(.system(size: 10.5)).foregroundColor(pal.tx3),
                   at: CGPoint(x: lx + 12, y: ly), anchor: .leading)
        }

        // ruler: listening time from the playhead
        let k = f.geom.k
        let cands: [Double] = [5, 10, 15, 30, 60, 120, 300, 600, 1200, 3600]
        let iv = cands.first { $0 * k >= 88 } ?? 3600
        let minor = iv >= 60 ? iv / 4 : iv / 5
        var tick = Path(), major = Path()
        var tm = floor((-px) / k / minor) * minor
        let tEnd = (W - px) / k
        while tm <= tEnd + 1e-6 {
            let x = px + tm * k
            if x >= 0, x <= W {
                let isMajor = abs(tm / iv - (tm / iv).rounded()) < 1e-6
                if isMajor { major.addRect(CGRect(x: x, y: 13, width: 1, height: 9)) } else { tick.addRect(CGRect(x: x, y: 17, width: 1, height: 5)) }
                if isMajor, abs(tm) > 1e-6, x > 14, x < W - 14 {
                    ctx.draw(Text((tm < 0 ? "−" : "+") + TapeScreenModel.fmt(abs(tm))).font(.system(size: 10)).monospacedDigit().foregroundColor(pal.tx2),
                             at: CGPoint(x: x, y: 6), anchor: .center)
                }
            }
            tm += minor
        }
        ctx.fill(tick, with: .color(pal.tx3))
        ctx.fill(major, with: .color(pal.tx2))

        // the playhead, in the middle (rule 6) unless a hand moved the view
        guard px > -8, px < W + 8 else { return }
        let ph = Path(roundedRect: CGRect(x: px - 1, y: 0, width: 2, height: Double(size.height) + 2), cornerRadius: 1)
        ctx.fill(ph, with: .color(TapePalette.orange))
        var tri = Path()
        tri.move(to: CGPoint(x: px - 6, y: 0)); tri.addLine(to: CGPoint(x: px + 6, y: 0)); tri.addLine(to: CGPoint(x: px, y: 8)); tri.closeSubpath()
        ctx.fill(tri, with: .color(TapePalette.orange))
    }

    private func wavePath(_ amp: [Float], _ rect: CGRect, _ h: Double) -> Path {
        var p = Path()
        let step = 3.0
        let n = max(1, Int((rect.width - 6) / step))
        let base = rect.maxY - 4 - h / 2
        for j in 0..<n {
            let a = Double(amp[min(amp.count - 1, j * amp.count / n)])
            let bh = max(2, a * h)
            let x = rect.minX + 3 + Double(j) * step + 1
            p.move(to: CGPoint(x: x, y: base - bh / 2))
            p.addLine(to: CGPoint(x: x, y: base + bh / 2))
        }
        return p
    }

    private func hatch(_ ctx: GraphicsContext, _ clip: Path, _ rect: CGRect, _ color: Color, step: Double) {
        var c = ctx
        c.clip(to: clip)
        var p = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            p.move(to: CGPoint(x: x, y: rect.maxY)); p.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += step
        }
        c.stroke(p, with: .color(color), lineWidth: step / 2)
    }
}

#if os(macOS)
/// Trackpad and mouse wheel on the tape: sideways (or the wheel) moves the view along it, a
/// pinch zooms between the levels. A monitor, so clicks and drags still go
/// to SwiftUI.
private struct WheelCatcher: NSViewRepresentable {
    let onScroll: (Double, Double) -> Void   // sideways, down: in points, positive moves on
    let onZoom: (Double) -> Void
    let onZoomEnd: () -> Void

    final class V: NSView {
        var onScroll: ((Double, Double) -> Void)?
        var onZoom: ((Double) -> Void)?
        var onZoomEnd: (() -> Void)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] e in
                guard let self, let w = self.window, e.window === w else { return e }
                let p = self.convert(e.locationInWindow, from: nil)
                guard self.bounds.contains(p) else { return e }
                if e.type == .magnify {
                    self.onZoom?(Double(e.magnification) * 1.6)
                    if e.phase == .ended || e.phase == .cancelled { self.onZoomEnd?() }
                    return nil
                }
                let scale = e.hasPreciseScrollingDeltas ? 1.0 : 8.0
                let dx = -Double(e.scrollingDeltaX) * scale, dy = -Double(e.scrollingDeltaY) * scale
                if dx != 0 || dy != 0 { self.onScroll?(dx, dy) }
                return nil
            }
        }
        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
    func makeNSView(context: Context) -> V { let v = V(); update(v); return v }
    func updateNSView(_ v: V, context: Context) { update(v) }
    private func update(_ v: V) { v.onScroll = onScroll; v.onZoom = onZoom; v.onZoomEnd = onZoomEnd }
}
#endif

// MARK: the words (rule 8)

/// Every reply, one after another, as one page: the reply playing lit as the
/// voice says it (said words dark, the word being said in a light box, the
/// rest grey), the others plain. The page follows the voice; a wheel or a
/// drag moves it and it holds there until "Back to the voice"; a click on any
/// word, in any reply, plays from that word (12/6, Adam: "all future and
/// previous replies listed in there too, so you can scroll up or down. And
/// tap on anything to jump the playhead to that position").
///
/// Placed by hand, not in a ScrollView. The page's origin is one reply's top
/// (the pivot): the replies before it hang above it, the rest run below. When
/// the voice moves on to the next reply the origin stays put, so the page
/// glides on to it instead of jumping; once settled, the origin moves to the
/// reply playing with no visible change. Only the replies near the voice and
/// the hand are drawn; more come in as a hand nears either end. Redraws only
/// when the word being said changes, or a hand moves the page.
private struct TapeWords: View, Equatable {
    let model: TapeScreenModel
    let cur: Int?
    let sc: Int                 // tokens of the reply playing that the voice has started
    let nw: Int                 // the token being said, or -1
    let fontSize: Double        // the Text size already applied
    let column: Double
    let width: Double
    let height: Double
    let anchor: Double          // where the reply playing starts, from the top
    let pal: TapePalette
    let version: Int
    @State private var held: Double?        // where a hand left the page (its origin); nil: following the voice
    @State private var dragLast: Double?
    @State private var back = 3             // replies drawn before the first one needed
    @State private var ahead = 4            // and after the last
    @State private var snap = false         // the origin moves this once: no glide
    @State private var lay = TapeWordsLayout()

    static func == (a: TapeWords, b: TapeWords) -> Bool {
        a.cur == b.cur && a.sc == b.sc && a.nw == b.nw && a.fontSize == b.fontSize
            && a.column == b.column && a.width == b.width && a.height == b.height && a.anchor == b.anchor
            && a.version == b.version && a.pal.dark == b.pal.dark
    }

    private struct Window { let p: Int; let lo: Int; let hi: Int }
    private struct Row: Identifiable { let i: Int; let id: String }

    /// The replies drawn, `lo..<hi`, and the pivot among them.
    private func window() -> Window? {
        let t = model.tape
        guard let cur, t.replies.indices.contains(cur) else { return nil }
        let p = lay.pivot.flatMap { t.index(of: $0) } ?? cur
        return Window(p: p, lo: max(0, min(cur, p) - back), hi: min(t.count, max(cur, p) + 1 + ahead))
    }
    private func rows(_ a: Int, _ b: Int) -> [Row] {
        a < b ? (a..<b).map { Row(i: $0, id: model.tape.replies[$0].id) } : []
    }

    var body: some View {
        let _ = cur.map { lay.keepPivot(model.tape, cur: $0) }
        let w = window()
        let y = held ?? follow()
        // a level change or a resized window moves the page at once: a glide
        // started on every frame of it would pile up (12/6)
        let still = lay.sameSize(anchor, height, column, fontSize)
        ZStack(alignment: .topLeading) {
            if let w {
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows(w.lo, w.p)) { page($0.i) }
                    }
                    .frame(width: column, alignment: .leading)
                    .onGeometryChange(for: Double.self) { Double($0.size.height) } action: { lay.beforeH = $0 }
                    .frame(width: column, height: 0, alignment: .bottom)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows(w.p, w.hi)) { page($0.i) }
                    }
                    .frame(width: column, alignment: .leading)
                    .onGeometryChange(for: Double.self) { Double($0.size.height) } action: { lay.afterH = $0 }
                }
                .coordinateSpace(.named(TapeWordsLayout.space))
                .animation(held == nil && !snap && still ? .easeOut(duration: 0.35) : nil) { $0.offset(x: (width - column) / 2, y: y) }
            }
        }
        .frame(width: width, height: max(0, height), alignment: .topLeading)
        .clipped()
        .contentShape(Rectangle())
        .onChange(of: cur) { _, _ in
            if lay.releaseOnCur { lay.releaseOnCur = false; withAnimation(.easeOut(duration: 0.35)) { held = nil } }
            if held == nil { settleSoon() }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 8)
            .onChanged { g in
                let ty = Double(g.translation.height)
                scroll(by: (dragLast ?? 0) - ty)
                dragLast = ty
            }
            .onEnded { _ in dragLast = nil })
        #if os(macOS)
        .background(WheelCatcher(onScroll: { _, dy in scroll(by: dy) }, onZoom: { _ in }, onZoomEnd: {}))
        #endif
        .overlay(alignment: .top) {
            LinearGradient(colors: [pal.bg, pal.bg.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: 28).allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [pal.bg.opacity(0), pal.bg], startPoint: .top, endPoint: .bottom)
                .frame(height: 28).allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            if held != nil {
                Button { backToVoice() } label: {
                    Text("Back to what's playing").font(.system(size: 12, weight: .semibold)).foregroundStyle(pal.onInk)
                        .padding(.horizontal, 12).padding(.vertical, 6).background(Capsule().fill(pal.ink))
                }
                .buttonStyle(.plain).padding(.bottom, 12)
            }
        }
    }

    /// The page's origin on screen while it follows the voice: the reply
    /// playing's top at `anchor`, or in a long reply the line being said just
    /// above the foot.
    private func follow() -> Double {
        let t = model.tape
        guard let cur, t.replies.indices.contains(cur) else { return anchor }
        let rep = t.replies[cur]
        let top = lay.top(of: rep.id) ?? 0
        let k = nw >= 0 ? nw : sc - 1
        let said = k >= 0 ? max(0, lay.wordBottom(k, model.doc(rep), rep.id) - top) : 0
        let lim = height - min(40, height * 0.35)
        let y = anchor - max(0, anchor + said - lim) - top
        lay.lastFollow = y
        return y
    }

    /// A wheel or a drag: the page moves and holds; more replies come in near either end.
    private func scroll(by dy: Double) {
        guard dy != 0, let w = window() else { return }
        let n = model.tape.count
        var y = (held ?? lay.lastFollow) - dy
        let top = 24 + lay.beforeH                    // the first reply's top a little below the top edge
        let bottom = height * 0.4 - lay.afterH        // the last reply's end no higher than this
        if w.hi == n { y = max(y, min(bottom, top)) }
        if w.lo == 0 { y = min(y, top) }
        held = y
        if w.lo > 0, y - lay.beforeH > -height { back += 4 }
        if w.hi < n, y + lay.afterH < height * 2 { ahead += 4 }
    }

    private func backToVoice() {
        guard held != nil else { return }
        withAnimation(.easeOut(duration: 0.35)) { held = nil }
        settleSoon()
    }

    /// A click on a word: play from it, and the page follows the voice again.
    private func play(_ id: String, _ doc: TapeDoc, _ block: Int, _ k: Int?) {
        let at = k.flatMap { doc.time(of: $0) } ?? doc.time(ofBlock: block) ?? 0
        if held != nil {
            if id == model.tape.current?.id { backToVoice() } else { lay.releaseOnCur = true }
        }
        model.jump(id: id, at: at + 0.001)
    }

    private func settleSoon() {
        lay.settleGen += 1
        let g = lay.settleGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if lay.settleGen == g { settle() } }
    }

    /// Once the glide is over: the origin moves to the reply playing (the page
    /// does not move on screen), and only the replies near it stay drawn.
    private func settle() {
        let t = model.tape
        guard held == nil, let ci = t.currentIndex else { return }
        let id = t.replies[ci].id
        snap = true
        if id != lay.pivot, let top = lay.replies[id]?.minY { lay.move(pivot: id, by: Double(top)) }
        back = 3; ahead = 4
        let p = lay.pivot.flatMap { t.index(of: $0) } ?? ci
        let keep = Set(t.replies[max(0, min(ci, p) - 3)..<min(t.count, max(ci, p) + 5)].map(\.id))
        lay.prune(keep: keep)
        DispatchQueue.main.async { snap = false }
    }

    /// The reply's name, time and length, and Open in Claude on the one playing.
    private func header(_ i: Int, isCur: Bool) -> some View {
        let rep = model.tape.replies[i]
        let inf = model.infoOf(rep)
        let muted = model.tape.mutedSessions.contains(rep.session)
        return HStack(spacing: 8) {
            Circle().fill(TapePalette.rgb(inf.tint)).frame(width: 8, height: 8)
            Text(inf.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(pal.tx)
            Text([inf.time, TapeScreenModel.fmt(rep.duration / model.tape.speed), inf.source].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.system(size: 12)).foregroundStyle(pal.tx2).lineLimit(1)
            if muted { Text("muted").font(.system(size: 11)).foregroundStyle(pal.tx3) }
            Spacer(minLength: 0)
            if isCur, inf.canOpen {
                Button { model.perform(.open(id: rep.id)) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.forward.square").font(.system(size: 12)).foregroundStyle(pal.tx2)
                        if column > 420 { Text("Open in Claude").font(.system(size: 12, weight: .medium)) }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(inf.title) in Claude")
            }
        }
        .padding(.bottom, fontSize * 0.45)
    }

    /// How a block of the reply playing is lit.
    private func lit(_ b: TapeDoc.Block) -> TapeBlockView.Lit {
        b.tokens.isEmpty ? (b.tokens.lowerBound < sc ? .said : .unsaid)
            : sc >= b.tokens.upperBound ? (nw >= b.tokens.lowerBound && nw < b.tokens.upperBound ? .partial(sc, nw) : .said)
            : sc <= b.tokens.lowerBound ? .unsaid : .partial(sc, nw)
    }

    /// One reply on the page: its header and blocks; a click on a word plays
    /// from it (rule 7).
    private func page(_ i: Int) -> some View {
        let t = model.tape
        let rep = t.replies[i]
        let id = rep.id
        let doc = model.doc(rep)
        let isCur = i == cur
        let plain = TapeBlockView.Lit.plain(t.mutedSessions.contains(rep.session) ? 3 : rep.heard ? 2 : 1)
        let lay = self.lay
        return VStack(alignment: .leading, spacing: fontSize * 0.55) {
            header(i, isCur: isCur)
            ForEach(doc.blocks) { b in
                TapeBlockView(doc: doc, reply: id, block: b, lit: isCur ? lit(b) : plain, fontSize: fontSize, pal: pal,
                              box: lay.box(id, b.id), onTap: { k in play(id, doc, b.id, k) })
                    .equatable()
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TapeWordsLayout.space)) } action: {
                        lay.blocks[TapeWordsLayout.key(id, b.id)] = $0
                    }
            }
        }
        .padding(.bottom, fontSize * 1.1)
        .overlay(alignment: .bottom) { Rectangle().fill(pal.line).frame(height: 1).padding(.bottom, fontSize * 0.5) }
        .padding(.bottom, fontSize * 0.5)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TapeWordsLayout.space)) } action: { lay.replies[id] = $0 }
        // what you can do to this one reply, the same as a right-click on a
        // row in the list (Adam, 12/8)
        .contextMenu {
            Button("Play now") { model.perform(.start(id: id, at: 0)) }
            let inf = model.infoOf(rep)
            if inf.canOpen { Button("Open in Claude") { model.perform(.open(id: id)) } }
            Button(rep.heard ? "Mark as not heard" : "Mark as heard") { model.perform(.heard(id: id, !rep.heard)) }
        }
    }
}

/// Where the replies on the page, their blocks and words sit, from the last
/// layout and draw, in the page's space (origin: the pivot's top): what the
/// page needs to follow the voice and to know a clicked word.
private final class TapeWordsLayout {
    static let space = "tapeWords"
    static func key(_ reply: String, _ block: Int) -> String { "\(reply)#\(block)" }
    private static func reply(of key: String) -> String { key.lastIndex(of: "#").map { String(key[..<$0]) } ?? key }

    private(set) var pivot: String?
    var replies: [String: CGRect] = [:]
    var blocks: [String: CGRect] = [:]
    private var boxes: [String: TapeWordBox] = [:]
    var beforeH = 0.0, afterH = 0.0
    var lastFollow = 0.0
    var settleGen = 0
    var releaseOnCur = false
    private var size: [Double] = []

    /// True when the page's size and place are as last drawn (and keeps the new ones).
    func sameSize(_ v: Double...) -> Bool {
        defer { size = v }
        return v == size
    }

    /// The pivot stays while the reply playing is drawn; else (the first
    /// time, its reply gone, a jump far off) the page starts again from it.
    func keepPivot(_ t: Tape, cur: Int) {
        let id = t.replies[cur].id
        if let p = pivot, t.index(of: p) != nil, p == id || replies[id] != nil { return }
        pivot = id; replies = [:]; blocks = [:]
    }
    func move(pivot id: String, by dy: Double) {
        pivot = id
        replies = replies.mapValues { $0.offsetBy(dx: 0, dy: -dy) }
        blocks = blocks.mapValues { $0.offsetBy(dx: 0, dy: -dy) }
    }
    func prune(keep: Set<String>) {
        replies = replies.filter { keep.contains($0.key) }
        blocks = blocks.filter { keep.contains(Self.reply(of: $0.key)) }
        boxes = boxes.filter { keep.contains(Self.reply(of: $0.key)) }
    }
    func box(_ reply: String, _ block: Int) -> TapeWordBox {
        let k = Self.key(reply, block)
        if let b = boxes[k] { return b }
        let b = TapeWordBox(); boxes[k] = b; return b
    }
    func top(of id: String) -> Double? { id == pivot ? 0 : replies[id].map { Double($0.minY) } }
    /// The bottom of token `k` of reply `id`, in the page.
    func wordBottom(_ k: Int, _ doc: TapeDoc, _ id: String) -> Double {
        let top = self.top(of: id) ?? 0
        guard doc.tokens.indices.contains(k) else { return top }
        let b = doc.tokens[k].block
        let key = Self.key(id, b)
        if let f = blocks[key] {
            if let w = boxes[key]?.frames[k] { return Double(f.minY + w.maxY) }
            // not drawn yet: as far down the block as the word is along it
            let range = doc.blocks[b].tokens
            let p = range.count > 1 ? Double(k - range.lowerBound + 1) / Double(range.count) : 1
            return Double(f.minY) + Double(f.height) * p
        }
        if let r = replies[id] { return Double(r.minY) + Double(r.height) * Double(k + 1) / Double(max(1, doc.tokens.count)) }
        return top
    }
}

/// Each word's frame in one block's text, as last drawn.
final class TapeWordBox {
    var frames: [Int: CGRect] = [:]
    func token(at p: CGPoint) -> Int? {
        if let hit = frames.first(where: { $0.value.insetBy(dx: -4, dy: -3).contains(p) }) { return hit.key }
        // between words: the nearest on the same line
        return frames.filter { p.y >= $0.value.minY - 3 && p.y <= $0.value.maxY + 3 }
            .min { abs($0.value.midX - p.x) < abs($1.value.midX - p.x) }?.key
    }
}

private struct TapeWordTag: TextAttribute { let k: Int }

/// Draws a block's text, the word being said on its box, and keeps where
/// each word landed.
private struct TapeWordsRenderer: TextRenderer {
    let box: TapeWordBox
    let now: Int
    let fill: Color
    /// The block's words: token and UTF-16 span, in order.
    let spans: [(k: Int, r: Range<Int>)]

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        // each glyph's character, counted from the first: which word it is part of
        var ref: Text.Layout.CharacterIndex?
        var minOff = Int.max
        for line in layout {
            for run in line {
                for c in run.characterIndices {
                    if ref == nil { ref = c }
                    minOff = min(minOff, ref!.distance(to: c))
                }
            }
        }
        var fr: [Int: CGRect] = [:]
        var j = 0
        for line in layout {
            for run in line {
                let tagged = run[TapeWordTag.self]
                if let tagged, tagged.k == now {
                    ctx.fill(Path(roundedRect: run.typographicBounds.rect.insetBy(dx: -3, dy: -1), cornerRadius: 5), with: .color(fill))
                }
                if let ref, !spans.isEmpty {
                    let ci = run.characterIndices
                    for g in 0..<min(run.count, ci.count) {
                        let off = ref.distance(to: ci[g]) - minOff
                        if j >= spans.count || off < spans[j].r.lowerBound { j = 0 }
                        while j < spans.count, off >= spans[j].r.upperBound { j += 1 }
                        guard j < spans.count, spans[j].r.contains(off) else { continue }
                        let rect = run[g].typographicBounds.rect
                        fr[spans[j].k] = fr[spans[j].k].map { $0.union(rect) } ?? rect
                    }
                }
                if let tagged { fr[tagged.k] = run.typographicBounds.rect }
                ctx.draw(run)
            }
        }
        box.frames = fr
    }
}

/// The renderer where the system has it (macOS 15, iOS 18); before that the
/// word being said has no box, and a click plays from its block's start.
private struct TapeWordsDrawing: ViewModifier {
    let box: TapeWordBox
    let now: Int
    let fill: Color
    let spans: [(k: Int, r: Range<Int>)]
    func body(content: Content) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            content.textRenderer(TapeWordsRenderer(box: box, now: now, fill: fill, spans: spans))
        } else {
            content
        }
    }
}

/// One block of a reply: a paragraph, a heading, a list item, a quote, code
/// or a table, set like Claude sets it, in the reader's serif.
private struct TapeBlockView: View, Equatable {
    enum Lit: Equatable {
        case said, unsaid
        case partial(Int, Int)      // tokens started, the token being said (or -1)
        case plain(Int)             // another reply: 1 not heard, 2 heard, 3 muted
    }
    let doc: TapeDoc
    let reply: String
    let block: TapeDoc.Block
    let lit: Lit
    let fontSize: Double
    let pal: TapePalette
    let box: TapeWordBox?
    let onTap: (Int?) -> Void

    static func == (a: TapeBlockView, b: TapeBlockView) -> Bool {
        a.reply == b.reply && a.block.id == b.block.id && a.lit == b.lit && a.fontSize == b.fontSize
            && a.pal.dark == b.pal.dark && (a.box == nil) == (b.box == nil)
    }

    private var plainColor: Color {
        switch lit {
        case .plain(2): return pal.tx2
        case .plain(3): return pal.tx3
        case .plain: return pal.grey
        case .said: return pal.tx
        default: return pal.grey
        }
    }

    var body: some View {
        switch block.kind {
        case .heading(let level):
            words(size: fontSize * (level <= 2 ? 1.12 : 1.0), weight: .bold)
                .padding(.top, fontSize * 0.25)
        case .paragraph:
            words(size: fontSize, weight: .regular)
        case .item(let depth, let marker):
            HStack(alignment: .firstTextBaseline, spacing: fontSize * 0.4) {
                Text(marker)
                    .font(.system(size: fontSize * (marker == "•" ? 1 : 0.9), design: .serif))
                    .foregroundStyle(pal.tx2)
                    .frame(minWidth: fontSize * 0.7, alignment: .trailing)
                words(size: fontSize, weight: .regular)
            }
            .padding(.leading, Double(depth) * fontSize * 1.1)
        case .quote:
            HStack(alignment: .top, spacing: fontSize * 0.5) {
                RoundedRectangle(cornerRadius: 1.5).fill(pal.box2).frame(width: 3)
                words(size: fontSize, weight: .regular)
            }
        case .code:
            ScrollView(.horizontal, showsIndicators: false) {
                Text(block.source)
                    .font(.system(size: fontSize * 0.62, design: .monospaced))
                    .foregroundStyle(pal.tx2)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(pal.box))
        case .table:
            table
        case .rule:
            Rectangle().fill(pal.line).frame(height: 1).padding(.vertical, 4)
        }
    }

    /// The block's text: one Text, so a paragraph is laid out once, not word by word.
    @ViewBuilder private func words(size: Double, weight: Font.Weight) -> some View {
        let font = Font.system(size: size, weight: weight, design: .serif)
        let line = size * 0.32
        if let box, case .partial = lit {
            tagged(color: { $0 }).font(font).lineSpacing(line)
                .fixedSize(horizontal: false, vertical: true)
                .modifier(TapeWordsDrawing(box: box, now: nowToken, fill: pal.wbox, spans: spans))
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { p in onTap(box.token(at: p)) }
        } else if let box {
            // said or not yet: one colour, the words still tagged for a click
            tagged(color: { _ in plainColor }).font(font).lineSpacing(line)
                .fixedSize(horizontal: false, vertical: true)
                .modifier(TapeWordsDrawing(box: box, now: -1, fill: .clear, spans: spans))
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { p in onTap(box.token(at: p)) }
        } else {
            Text(Self.styled(block.plain, source: block.source, color: plainColor)).font(font).lineSpacing(line)
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(Rectangle())
                .onTapGesture { onTap(nil) }
        }
    }

    private var nowToken: Int { if case .partial(_, let n) = lit { return n }; return -1 }

    /// The block as one Text of pieces: each word tagged with its token, the
    /// spaces and marks between them; said words dark, the rest grey.
    private var spans: [(k: Int, r: Range<Int>)] { block.tokens.map { ($0, doc.tokens[$0].range16) } }

    /// The block as one Text in three pieces: what is said (dark), the word the
    /// voice is on (tagged, for its box and for the words to follow it), and
    /// the rest (grey). Three pieces, not one per word: SwiftUI reads a Text
    /// of hundreds of pieces back slowly (12/6, measured); the renderer finds
    /// each word from its glyphs instead.
    private func tagged(color: (Color) -> Color) -> Text {
        let base = TapeDoc.inline(block.source)
        let range = block.tokens
        var anchor = -1
        switch lit {
        case .partial(let s, let n): anchor = n >= 0 ? n : s - 1
        case .said: anchor = range.isEmpty ? -1 : range.upperBound - 1
        default: break
        }
        guard range.contains(anchor) else {
            var a = base
            a.foregroundColor = color(anchor >= range.upperBound - 1 && !range.isEmpty ? pal.tx : pal.grey)
            if case .said = lit { a.foregroundColor = color(pal.tx) }
            return Text(a)
        }
        let r = doc.tokens[anchor].range
        let chars = base.characters
        let i0 = chars.index(base.startIndex, offsetBy: min(r.lowerBound, chars.count))
        let i1 = chars.index(base.startIndex, offsetBy: min(r.upperBound, chars.count))
        var before = AttributedString(base[base.startIndex..<i0]); before.foregroundColor = color(pal.tx)
        var word = AttributedString(base[i0..<i1]); word.foregroundColor = color(pal.tx)
        var after = AttributedString(base[i1..<base.endIndex]); after.foregroundColor = color(pal.grey)
        return Text("\(Text(before))\(Text(word).customAttribute(TapeWordTag(k: anchor)))\(Text(after))")
    }

    static func styled(_ plain: String, source: String, color: Color) -> AttributedString {
        var a = TapeDoc.inline(source)
        a.foregroundColor = color
        return a
    }

    private var table: some View {
        let rowStarted: (Int) -> Bool = { r in
            guard let k = block.tokens.first(where: { doc.tokens[$0].row == r }) else { return false }
            switch lit {
            case .said: return true
            case .partial(let s, _): return k < s
            default: return false
            }
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: fontSize * 0.7, verticalSpacing: fontSize * 0.3) {
                ForEach(Array(block.rows.enumerated()), id: \.offset) { r, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(Self.styled(cell, source: cell, color: box == nil ? plainColor : (rowStarted(r) ? pal.tx : pal.grey)))
                                .font(.system(size: fontSize * 0.75, weight: r == 0 ? .semibold : .regular, design: .serif))
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { onTap(block.tokens.first { doc.tokens[$0].row == r }) }
                    if r == 0 { Rectangle().fill(pal.line).frame(height: 1).gridCellUnsizedAxes(.horizontal) }
                }
            }
            .padding(fontSize * 0.45)
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(pal.box2))
    }
}

// MARK: the transport (rule 13)

private struct TapeTransport: View {
    @ObservedObject var model: TapeScreenModel
    let pal: TapePalette
    let m: TapeMetrics

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: !(model.hostPlaying || model.moving))) { _ in content }
    }

    @ViewBuilder private var content: some View {
        let t = model.tape
        let cur = t.current
        let tc = t.atEnd ? (cur.map { $0.duration / t.speed } ?? 0) : t.place.t / t.speed
        let tt = cur.map { $0.duration / t.speed } ?? 0
        let w = t.waiting
        let tw = t.atEnd ? (w.count > 0 ? "End of the tape · \(w.count) not heard earlier"
                             : (model.waitingForNext ? "All heard · waiting for the next reply" : "All heard · paused: new replies wait"))
            : (w.count > 0 ? "\(w.count) waiting · \(TapeScreenModel.fmt(w.seconds)) to go" : "Nothing waiting · \(TapeScreenModel.fmt(w.seconds)) to go")
        if m.compact {
            VStack(spacing: 0) {
                HStack {
                    (Text(TapeScreenModel.fmt(tc)).fontWeight(.semibold).foregroundColor(pal.tx) + Text(" / " + TapeScreenModel.fmt(tt)))
                    Spacer()
                    Text(tw)
                }
                .font(.system(size: 12)).foregroundStyle(pal.tx2).monospacedDigit()
                controls(gap: 30, big: 46).padding(.vertical, 8)
                HStack(spacing: 12) { playMode; speed; volume }
            }
            .padding(.horizontal, 18).padding(.bottom, 10)
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    (Text(TapeScreenModel.fmt(tc)).fontWeight(.semibold).foregroundColor(pal.tx) + Text(" / " + TapeScreenModel.fmt(tt)))
                    Text(tw).lineLimit(1)
                }
                .font(.system(size: 12)).foregroundStyle(pal.tx2).monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
                controls(gap: 20, big: 42)
                HStack(spacing: 14) { playMode; speed; volume.frame(width: 110) }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 24).frame(height: 64).padding(.bottom, 8)
        }
    }

    private func controls(gap: CGFloat, big: CGFloat) -> some View {
        HStack(spacing: gap) {
            small("backward.end.fill", "Previous reply (⇧←)") { model.previous() }
            mid("gobackward.10", "Back 10 seconds (←)") { model.seek(by: -10) }
            let waiting = model.waitingForNext
            Button { model.togglePlay() } label: {
                Image(systemName: model.hostPlaying || waiting ? "pause.fill" : "play.fill")
                    .font(.system(size: 17)).foregroundStyle(pal.onInk)
                    .frame(width: big, height: big).background(Circle().fill(pal.ink))
                    .overlay { Circle().strokeBorder(pal.ink.opacity(waiting ? 0.6 : 0), lineWidth: 1.5).padding(-5) }
            }
            .buttonStyle(.plain)
            .help(model.hostPlaying ? "Pause (space)" : waiting ? "Waiting for the next reply: it plays when it lands. Pause (space), and new replies wait" : "Play (space)")
            .accessibilityLabel(model.hostPlaying ? "Pause" : waiting ? "Waiting for the next reply. Pause" : "Play")
            mid("goforward.10", "Forward 10 seconds (→)") { model.seek(by: 10) }
            small("forward.end.fill", "Next reply (⇧→)") { model.next() }
        }
    }
    private func small(_ s: String, _ h: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Image(systemName: s).font(.system(size: 15)).foregroundStyle(pal.tx2).frame(width: 30, height: 30).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(h).accessibilityLabel(String(h.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces))
    }
    private func mid(_ s: String, _ h: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Image(systemName: s).font(.system(size: 19)).foregroundStyle(pal.tx).frame(width: 32, height: 32).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(h).accessibilityLabel(String(h.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces))
    }
    private var speed: some View {
        let speeds: [Double] = [1, 1.25, 1.5, 2]
        let r = model.rate()
        return Button {
            let i = speeds.firstIndex { abs($0 - r) < 0.01 } ?? -1
            model.perform(.rate(speeds[(i + 1) % speeds.count]))
        } label: {
            Text(Self.rateText(r)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                .frame(minWidth: 46).padding(.vertical, 4)
                .background(Capsule().fill(pal.box))
        }
        .buttonStyle(.plain).help("Speed").accessibilityLabel("Speed \(Self.rateText(r))")
    }
    // Play One or Play All, as on the list's bar (Adam's idea board, 12/7)
    private var playMode: some View {
        let one = model.hostPlayOne()
        return Button {
            model.setPlayOne(!one)
        } label: {
            Text(one ? "Play one" : "Play all").font(.system(size: 12, weight: .semibold))
                .frame(minWidth: 66).padding(.vertical, 4)
                .background(Capsule().fill(pal.box))
        }
        .buttonStyle(.plain)
        .help(one ? "Play one: it stops after each reply. Click for Play all" : "Play all: it plays on, and waits for new replies. Click for Play one")
        .accessibilityLabel("After a reply").accessibilityValue(one ? "Play one" : "Play all")
    }
    private var volume: some View {
        HStack(spacing: 7) {
            Image(systemName: "speaker.fill").font(.system(size: 11)).foregroundStyle(pal.tx2)
            Slider(value: Binding(get: { model.volume() }, set: { model.perform(.volume($0)) }), in: 0...1)
                .controlSize(.mini).tint(pal.tx2)
                .accessibilityLabel("Volume")
        }
    }
    static func rateText(_ r: Double) -> String {
        r == r.rounded() ? "\(Int(r))x" : (String(format: "%g", r) + "x")
    }
}
