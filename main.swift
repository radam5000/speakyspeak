// SpeakySpeak — a menu-bar app that queues and plays Claude Code's
// spoken replies, one at a time. Each session's replies play oldest-first as
// one run, so a session's story is heard in order; the liveliest session's
// run plays first. See Deck.resort() for the whole ordering rule.
//
// The speak-reply.sh Stop hook renders each reply to audio and drops
//   /tmp/claude-speech/queue/<epoch>-<sid>.m4a   (audio, written first)
//   /tmp/claude-speech/queue/<epoch>-<sid>.json  (manifest: session/project/title/preview/text/created)
// The session-end.sh SessionEnd hook drops <epoch>-<sid>.end to remove that
// session's items. SpeakySpeak watches the directory and owns all playback,
// so two sessions finishing together can never talk over each other.
// .done markers persist played state across app restarts.

import AppKit
import SwiftUI
import Observation
import AVFoundation
import MediaPlayer   // Now Playing + AirPods stem clicks / media keys
import Network       // peer gate: two Macs taking turns on one pair of AirPods
import Combine
import CoreText
import CoreImage
import CloudKit   // the reply feed in the user's own iCloud (CloudSync)
import CryptoKit  // signing the same Wi-Fi link's requests (LanSecret)
import Carbon.HIToolbox   // global "quiet" hotkey (RegisterEventHotKey — no Accessibility prompt)

// SPEAKYSPEAK_SPEECH_ROOT relocates all runtime state, mirroring the hook's
// test-isolation seam, so a second instance can run without touching the live
// deck. SPEAKYSPEAK_DEMO stages canned queue content for pixel-true website /
// README screenshots (see Deck.seedDemo); its value picks the scene:
//   "deck" / "popout" = the full deck's window · "hud" = mini player up · "grow" = the mini player growing into it · anything = staged data.
// Both are unset in normal use and change nothing.
let speechRoot = ProcessInfo.processInfo.environment["SPEAKYSPEAK_SPEECH_ROOT"] ?? "/tmp/claude-speech"
let queueDir = URL(fileURLWithPath: speechRoot + "/queue", isDirectory: true)
// where removed replies wait for ⌘Z (Deck.removeByHand); wiped at launch
let undoDir = queueDir.appendingPathComponent(".undo", isDirectory: true)
let logPath = speechRoot + "/deck.log"
let demoScene: String? = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO"]
// SPEAKYSPEAK_DEMO_CHIN=1: a demo instance shows the Claude strip and chin too
// (live numbers from your own sign-in), for testing their drawers. Never for
// screenshots meant for the site.
let demoChin = demoScene != nil && ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_CHIN"] == "1"

extension Notification.Name {
    static let testOpenRead = Notification.Name("SpeakySpeakTestOpenRead")
    // tests and stills: the list or the page scrolled to its top or foot ("top", "bottom")
    static let testListAt = Notification.Name("SpeakySpeakTestListAt")
    static let testPageAt = Notification.Name("SpeakySpeakTestPageAt")
    // a row clicked while nothing plays: the page shows that reply (12/7)
    static let showRead = Notification.Name("SpeakySpeakShowRead")
}

// SPEAKYSPEAK_FOLLOW_PROBE=1: how the read-along page moves while it follows
// the voice (12/6, Adam's video: "weird and slow and jerky and it keeps moving
// to the wrong spots"). Watches the page's scroll position 120 times a second
// and logs each move: how long, how many frames it changed on (a smooth glide
// changes every frame), its biggest single step, and whether it turned back;
// and every change of the reply the page holds, so a flip back to the reply
// just finished shows (tests/run-follow-test.sh reads the lines).
final class FollowProbe {
    static let on = ProcessInfo.processInfo.environment["SPEAKYSPEAK_FOLLOW_PROBE"] == "1"
    static let shared = FollowProbe()
    private weak var sv: NSScrollView?
    private var timer: Timer?
    private var hereLog: [(id: String, at: Double)] = []
    // the page moved with its content (a reply landed above, FeedFollower.place):
    // nothing on screen moved, so it is not a move
    private var kept: CGFloat = 0
    func keptStill(_ d: CGFloat) { kept += d }

    func watch(_ s: NSScrollView) {
        guard FollowProbe.on, sv !== s else { return }
        sv = s
        timer?.invalidate()
        var lastY = s.contentView.bounds.origin.y - kept
        var lastT = CACurrentMediaTime()
        var still = 0.0           // how long the page has not moved
        var move: (start: Double, from: CGFloat, frames: Int, biggest: CGFloat, dir: CGFloat, turns: Int, gaps: Double)?
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            guard let self, let sv = self.sv else { return }
            let now = CACurrentMediaTime(), y = sv.contentView.bounds.origin.y - self.kept
            let dy = y - lastY, dt = now - lastT
            lastT = now
            if abs(dy) > 0.05 {
                if move == nil { move = (now - dt, lastY, 0, 0, 0, 0, 0); still = 0 }
                move!.frames += 1
                move!.biggest = max(move!.biggest, abs(dy))
                // a still stretch inside a move longer than two frames is a stutter
                if still > 0.034 { move!.gaps += still }
                if move!.dir != 0, (dy > 0) != (move!.dir > 0) { move!.turns += 1 }
                move!.dir = dy
                still = 0
            } else {
                still += dt
                if let m = move, still > 0.2 {
                    let secs = now - still - m.start
                    dlog(String(format: "follow probe: move %.0f pt in %.2f s, %d frames (%.0f a second), biggest step %.0f pt, turns %d, stalls %.2f s",
                                y - m.from, secs, m.frames, Double(m.frames) / max(secs, 0.001), m.biggest, m.turns, m.gaps))
                    move = nil
                }
            }
            lastY = y
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // the reply the page holds changed: a return to one it left under 4 s ago is a flip
    func here(_ id: String) {
        guard FollowProbe.on else { return }
        let now = CACurrentMediaTime()
        hereLog.removeAll { now - $0.at > 4 }
        let flip = hereLog.dropLast().contains { $0.id == id } && hereLog.last?.id != id
        hereLog.append((id, now))
        dlog("follow probe: page on \(id)\(flip ? " (flip back)" : "")")
    }

    // when the voice stops and starts, to the millisecond (the log has seconds)
    func mark(_ what: String) {
        guard FollowProbe.on else { return }
        dlog(String(format: "follow probe: voice %@ at %.3f", what, CACurrentMediaTime()))
    }

    // where the lit passage sits once a glide is done, as a share of the page's height
    func landed(_ what: String, _ share: CGFloat) {
        guard FollowProbe.on else { return }
        dlog(String(format: "follow probe: %@ at %.2f of the page", what, share))
    }
}

func dlog(_ s: String) {
    let line = "\(Date()) \(s)\n"
    if let h = FileHandle(forWritingAtPath: logPath) {
        h.seekToEndOfFile()
        if let d = line.data(using: .utf8) { h.write(d) }
        h.closeFile()
    } else {
        try? line.write(toFile: logPath, atomically: false, encoding: .utf8)
    }
}

// Quit means quit until the user opens the app again (Adam, 2026-11-10). The
// hook opens the app before every reply, so a plain terminate came straight
// back on the next one. Only the two Quit commands leave the marker; an update
// relaunch, a crash or a logout terminate without it, so none of them can
// leave the app silently off. Launching the app clears it (see
// applicationDidFinishLaunching). A demo instance never touches it.
let speakQuitURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/speak-quit")

func quitForGood() {
    if demoScene == nil {
        FileManager.default.createFile(atPath: speakQuitURL.path, contents: nil)
        dlog("quit by the user: replies stay silent until the app is opened again")
    }
    NSApp.terminate(nil)
}

// MARK: - Anthropic-flavored palette

extension Notification.Name {
    static let speakyHUDPreview = Notification.Name("speakyHUDPreview")
    static let speakyOpenDeck = Notification.Name("speakyOpenDeck")
    static let speakyPopOut = Notification.Name("speakyPopOut")   // object: the NSRect (as NSValue) to open near
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

struct Theme: Equatable {
    let bg, card, cardStroke, text, secondary, track, hover: Color
    var dark = false
    // The list and the read-along (Adam's halo settings, 12/5, word for word in
    // dark mode: {"bg":"#101010","title":"#e1e1e1","rtext":"#b9b9b9",
    // "sec":"#8c8c8c","hair":"#191919","playBg":"#101010","playTitle":"#f5f5f5",
    // "playText":"#e1e1e1","readBg":"#101010","boxBg":"#191919",
    // "readPlayBg":"#191919","readText":"#e1e1e1","litBg":"#8b4c37",
    // "litText":"#ffffff","halo":"#D97757","haloW":2,"glow":10,"glowA":0.55,
    // "rad":12,"heardOp":0.2,"fsScale":0.9}). `text` is his title and `secondary`
    // his sec; the playing row's ground is the ground (no tint). Light mode
    // keeps the colours it had.
    var rtext: Color = .clear        // a row's line of text
    var hair: Color = .clear         // the hairline under the header
    var playTitle: Color = .clear    // the playing row's name
    var playText: Color = .clear     // the playing row's words
    var readBg: Color = .clear       // the read-along's ground
    var boxBg: Color = .clear        // each reply's box on the read-along
    var readPlayBg: Color = .clear   // the playing reply's box
    var readText: Color = .clear     // the read-along's words
    var litBg: Color = .clear        // the sentence being spoken, behind
    var litText: Color = .clear      // the sentence being spoken, its words
    var heardOp: Double = 0.42       // heard rows and replies
    // the ground's own hex, for the line between a session's replies
    var bgHex: UInt32 { dark ? 0x101010 : 0xFFFFFF }
    // text sizes in the list and the read-along, times Adam's fsScale (12/5)
    static let fsScale: CGFloat = 0.9
    static func fs(_ size: CGFloat) -> CGFloat { size * fsScale }

    // One accent, the Claude terracotta the app shipped with: #D97757, and
    // #BC5F3D for the deep end of a gradient. The accent slider and its
    // notification are gone (Adam, 2026-11-29: "I don't know if we should have
    // the color augmentation thing. I think that's pointless").
    static let accent = Color(hex: 0xD97757)
    static let accentDeep = Color(hex: 0xBC5F3D)
    // for AppKit surfaces (the menu-bar icon), which cannot take a SwiftUI Color
    static let accentNS = NSColor(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0, alpha: 1)
    // Nearly black and white, the accent kept for the light and the controls
    // (Adam, 12/4, round 3: "maybe take the brown tint out of this whole thing
    // out a little bit. So it's a little more black and white"); dark mode is
    // his halo settings of 12/5 (above). The iPhone's Palette has the same values.
    static let darkTheme = Theme(
        bg: Color(hex: 0x101010), card: Color(hex: 0x252525),
        cardStroke: Color.white.opacity(0.07), text: Color(hex: 0xE1E1E1),
        secondary: Color(hex: 0x8C8C8C), track: Color.white.opacity(0.13),
        hover: Color.white.opacity(0.05), dark: true,
        rtext: Color(hex: 0xB9B9B9), hair: Color(hex: 0x191919),
        playTitle: Color(hex: 0xF5F5F5), playText: Color(hex: 0xE1E1E1),
        readBg: Color(hex: 0x101010), boxBg: Color(hex: 0x191919), readPlayBg: Color(hex: 0x191919),
        readText: Color(hex: 0xE1E1E1), litBg: Color(hex: 0x8B4C37), litText: Color(hex: 0xFFFFFF),
        // 0.2 until 12/7 (Adam: "stop dimming the played text so deeply. It's so
        // dark that it's hard to read")
        heardOp: 0.5)
    static let lightTheme = Theme(
        bg: Color(hex: 0xFFFFFF), card: Color(hex: 0xF3F3F3),
        cardStroke: Color.black.opacity(0.06), text: Color(hex: 0x191919),
        secondary: Color(hex: 0x737373), track: Color.black.opacity(0.08),
        hover: Color.black.opacity(0.04), dark: false,
        rtext: Color(hex: 0x191919).opacity(0.7), hair: Color.black.opacity(0.12),
        playTitle: Color(hex: 0x191919), playText: Color(hex: 0x191919).opacity(0.78),
        readBg: Color(hex: 0xFFFFFF), boxBg: Color(hex: 0xF3F3F3), readPlayBg: Color(hex: 0xF3F3F3),
        readText: Color(hex: 0x191919), litBg: Theme.accent.opacity(0.22), litText: Color(hex: 0x191919),
        heardOp: 0.6)
    static func of(_ scheme: ColorScheme) -> Theme { scheme == .dark ? darkTheme : lightTheme }
}

// The halo round what plays (Adam, 12/5: "just do a thin orange glowing halo
// around whatever is playing and otherwise keep all the background dark and
// readable"): a rounded outline in the accent with a soft glow, round the
// playing row in the list and round the playing reply's box on the read-along.
// It replaced the lifted card and the warm tint. The iPhone's Halo
// (phone/SpeakyPhone/Halo.swift) is the same recipe: HaloOutline's two strokes
// on Halo.box's path, every corner a quad curve.
enum Halo {
    static let width: CGFloat = 2          // haloW
    static let glow: CGFloat = 10          // glow
    static let glowStrength = 0.55         // glowA
    static let radius: CGFloat = 12        // rad

    // How tall an end stays as it leaves its column: a shelf on the column's
    // edge, filled with the ground so no words run through it, with an arrow
    // in it that scrolls the column back (Adam, 12/6: "Anytime there's an empty
    // neon box ... there should always be some kind of subtle arrow. So when
    // you tap it, it uses nice inertia to take you back to whatever is
    // highlighted. This should be true of each of the two sides
    // independently"). Tall enough to hold "76 newer above" at the list's top.
    static let shelf: CGFloat = 46
    static let glide = Animation.smooth(duration: 0.6)

    // An end cut to its column (the iPhone's Halo.cut). Running past an edge it
    // keeps what still shows, never less than a shelf; `shelf` says it is down
    // to one (filled, with the arrow), `edge` which edge cut it (nil: whole).
    static func cut(_ r: CGRect, to pane: CGRect) -> (rect: CGRect, shelf: Bool, edge: VerticalEdge?) {
        // 8 pt at the foot: room for the glow above the player bar (12/6, the iPad:
        // "the glow is cut off on the bottom")
        let top = pane.minY + 2, bottom = pane.maxY - 8
        guard bottom - top > shelf else { return (r, false, nil) }
        if r.minY < top {
            let shown = min(r.maxY, bottom) - top
            return (CGRect(x: r.minX, y: top, width: r.width, height: max(shown, shelf)), shown < shelf, .top)
        }
        if r.maxY > bottom {
            let shown = bottom - max(r.minY, top)
            let h = max(shown, shelf)
            return (CGRect(x: r.minX, y: bottom - h, width: r.width, height: h), shown < shelf, .bottom)
        }
        return (r, false, nil)
    }

    // a closed path through the points, every corner rounded (the iPhone's Halo.rounded)
    static func rounded(_ pts: [CGPoint], _ r: CGFloat) -> Path {
        var path = Path()
        let n = pts.count
        guard n > 1 else { return path }
        for i in 0..<n {
            let p0 = pts[(i - 1 + n) % n], p1 = pts[i], p2 = pts[(i + 1) % n]
            let v1 = CGPoint(x: p0.x - p1.x, y: p0.y - p1.y), v2 = CGPoint(x: p2.x - p1.x, y: p2.y - p1.y)
            let l1 = max(hypot(v1.x, v1.y), 0.001), l2 = max(hypot(v2.x, v2.y), 0.001)
            let k = min(r, l1 / 2, l2 / 2)
            let a = CGPoint(x: p1.x + v1.x / l1 * k, y: p1.y + v1.y / l1 * k)
            let b = CGPoint(x: p1.x + v2.x / l2 * k, y: p1.y + v2.y / l2 * k)
            if i == 0 { path.move(to: a) } else { path.addLine(to: a) }
            path.addQuadCurve(to: b, control: p1)
        }
        path.closeSubpath()
        return path
    }

    // an open line through the points, its bends rounded
    static func line(_ pts: [CGPoint], _ r: CGFloat) -> Path {
        var path = Path()
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count > 2 {
            for i in 1..<(pts.count - 1) {
                let p0 = pts[i - 1], p1 = pts[i], p2 = pts[i + 1]
                let l1 = max(hypot(p0.x - p1.x, p0.y - p1.y), 0.001), l2 = max(hypot(p2.x - p1.x, p2.y - p1.y), 0.001)
                let k = min(r, l1 / 2, l2 / 2)
                path.addLine(to: CGPoint(x: p1.x + (p0.x - p1.x) / l1 * k, y: p1.y + (p0.y - p1.y) / l1 * k))
                path.addQuadCurve(to: CGPoint(x: p1.x + (p2.x - p1.x) / l2 * k, y: p1.y + (p2.y - p1.y) / l2 * k), control: p1)
            }
        }
        if let last = pts.last, pts.count > 1 { path.addLine(to: last) }
        return path
    }

    static func box(_ r: CGRect) -> Path {
        rounded([CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                 CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)], radius)
    }
}

// The halo's box, as a shape a view can fill (a reply's box on the read-along)
struct HaloBoxShape: Shape {
    func path(in rect: CGRect) -> Path { Halo.box(rect) }
}

// The outline itself, laid on a view's frame: a wide soft stroke under a thin
// sharp one. It takes no clicks.
struct HaloRing: View {
    var body: some View {
        GeometryReader { g in HaloStroke(path: Halo.box(CGRect(origin: .zero, size: g.size))) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// The halo's line on any path: one look wherever it is drawn
struct HaloStroke: View {
    let path: Path
    // The glow is four soft strokes, each wider and fainter, not a blur. A
    // blur filter covers the whole view it sits on, here both columns, and
    // the window server ran it again on every frame anything moved: the page
    // stepped and the whole Mac slowed while a reply played (Adam, 12/8, a
    // recording: "when I play, it gets jerky and it slows down the whole
    // computer"; a sample showed the app waiting on the window server).
    static let glow: [(width: CGFloat, alpha: Double)] = [(13, 0.10), (9, 0.17), (6, 0.28), (4, 0.45)]
    var body: some View {
        ZStack {
            ForEach(Self.glow.indices, id: \.self) { i in
                path.stroke(Theme.accent.opacity(Halo.glowStrength * Self.glow[i].alpha),
                            style: StrokeStyle(lineWidth: Self.glow[i].width, lineCap: .round, lineJoin: .round))
            }
            path.stroke(Theme.accent, style: StrokeStyle(lineWidth: Halo.width, lineCap: .round, lineJoin: .round))
        }
    }
}

// Where the halo's two ends are, and the two columns they sit in, all in the
// "halo" space of the area that holds both columns. Written by the views as
// they move, read only by the small views that draw the halo, so a scroll
// redraws those and nothing else (the iPhone's HaloSpots).
@Observable final class HaloSpots {
    static let shared = HaloSpots()
    // the open row's halo box in the list (nil while the lazy list has not
    // built it: then `rowSide` says on which side of the rows on screen it is)
    private(set) var row: (id: String, frame: CGRect)?
    private(set) var rowSide: (id: String, edge: VerticalEdge)?
    private(set) var reply: (id: String, frame: CGRect)?   // the playing reply's box on the page
    // the page is lazy too (12/6): a reply it has not built lies past this edge
    private(set) var replySide: (id: String, edge: VerticalEdge)?
    private(set) var list: CGRect = .zero
    private(set) var read: CGRect = .zero
    // the list and the page side by side: one outline over both (HaloJoined)
    private(set) var joined = false
    // an end that its column's edge cuts: its in-place ring steps aside and the
    // column's HaloEnd draws it (changes only as an end crosses an edge)
    private(set) var rowCut = false
    private(set) var replyCut = false
    // what a shelf's arrow does: its column glides back to its end
    @ObservationIgnored var goRow: () -> Void = {}
    @ObservationIgnored var goReply: () -> Void = {}
    // the centre line's arrow: both columns back to the reply playing
    func goBoth() { goRow(); goReply() }

    func setRow(_ id: String, _ f: CGRect) { if row?.id != id || row?.frame != f { row = (id, f); weigh() } }
    func dropRow(_ id: String) { if row?.id == id { row = nil; weigh() } }
    func setRowSide(_ id: String?, _ e: VerticalEdge?) {
        let new = id.flatMap { i in e.map { (i, $0) } }
        if rowSide?.id != new?.0 || rowSide?.edge != new?.1 { rowSide = new; weigh() }
    }
    func setReply(_ id: String, _ f: CGRect) { if reply?.id != id || reply?.frame != f { reply = (id, f); weigh() } }
    func dropReply(_ id: String) { if reply?.id == id { reply = nil; weigh() } }
    func setReplySide(_ id: String?, _ e: VerticalEdge?) {
        let new = id.flatMap { i in e.map { (i, $0) } }
        if replySide?.id != new?.0 || replySide?.edge != new?.1 { replySide = new; weigh() }
    }
    func setList(_ f: CGRect) { if list != f { list = f; weigh() } }
    func setRead(_ f: CGRect) { if read != f { read = f; weigh() } }
    func setJoined(_ j: Bool) { if joined != j { joined = j } }

    // The open row's halo box, built or not: one not built lies past the edge
    // its side names, as wide as a row's halo (the list's 14 pt margin less
    // the halo's 4 pt), so it is cut to a shelf there.
    func rowFrame(_ id: String) -> CGRect? {
        if let r = row, r.id == id { return r.frame }
        guard let side = rowSide, side.id == id, list.height > 0 else { return nil }
        let inset = 14 - OpenRow.haloOut
        return CGRect(x: list.minX + inset, y: side.edge == .top ? list.minY - 400 : list.maxY + 340,
                      width: list.width - 2 * inset, height: 60)
    }
    // the playing reply's box, built or not: one the lazy page has not built
    // lies past the edge its side names, as wide as the page's boxes (22 pt in)
    func replyFrame(_ id: String) -> CGRect? {
        if let r = reply, r.id == id { return r.frame }
        guard let side = replySide, side.id == id, read.height > 0 else { return nil }
        return CGRect(x: read.minX + 22, y: side.edge == .top ? read.minY - 400 : read.maxY + 340,
                      width: read.width - 44, height: 60)
    }

    // Both ends cut to their columns. Two columns: a shelf beside the other
    // end's box, within a corner of lining up with it, grows to line up, so
    // the one outline runs straight there instead of a small step (a row's
    // halo is 52 pt, a shelf 46: side by side they made a 6 pt wobble).
    typealias Cut = (rect: CGRect, shelf: Bool, edge: VerticalEdge?)
    func ends(_ id: String?) -> (row: Cut?, reply: Cut?) {
        guard let id else { return (nil, nil) }
        let a = list.height > 0 ? rowFrame(id).map { Halo.cut($0, to: list) } : nil
        let b = read.height > 0 ? replyFrame(id).map { Halo.cut($0, to: read) } : nil
        guard joined, var x = a, var y = b else { return (a, b) }
        Self.lineUp(&x, to: y.rect)
        Self.lineUp(&y, to: x.rect)
        return (x, y)
    }
    private static func lineUp(_ c: inout Cut, to o: CGRect) {
        guard c.shelf else { return }
        if c.edge == .top, o.maxY > c.rect.maxY, o.maxY - c.rect.maxY < Halo.radius {
            c.rect.size.height = o.maxY - c.rect.minY
        } else if c.edge == .bottom, o.minY < c.rect.minY, c.rect.minY - o.minY < Halo.radius {
            c.rect = CGRect(x: c.rect.minX, y: o.minY, width: c.rect.width, height: c.rect.maxY - o.minY)
        }
    }

    private func weigh() {
        let r = row.map { Halo.cut($0.frame, to: list).edge != nil } ?? (rowSide != nil)
        let p = reply.map { Halo.cut($0.frame, to: read).edge != nil } ?? (replySide != nil)
        if r != rowCut { rowCut = r }
        if p != replyCut { replyCut = p }
    }
}

// The halo drawn in place on its row or reply while the whole box is in its
// column, so it moves with the words and never lags a scroll; it steps aside
// when the column's edge cuts it (HaloEnd draws it then) and when the two
// columns share one outline (HaloJoined).
struct HaloInPlace: View {
    let end: HaloEnd.End
    var spots = HaloSpots.shared
    var body: some View {
        let _ = PerfCount.hit("HaloInPlace")
        if !spots.joined, !(end == .row ? spots.rowCut : spots.replyCut) { HaloRing() }
    }
}

// One column's end of the halo once that column's edge cuts it, laid over
// the column: the part still showing in the outline (one column), and, down
// to a shelf, the ground over it and an arrow; a click on the shelf scrolls
// the column back to it with a glide. Two columns: HaloJoined draws the line
// and this only fills the shelf and holds the arrow, under that line.
struct HaloEnd: View {
    enum End { case row, reply }
    let end: End
    let id: String?
    let fill: Color
    var spots = HaloSpots.shared

    var body: some View {
        let _ = PerfCount.hit("HaloEnd")
        let pane = end == .row ? spots.list : spots.read
        let ends = spots.ends(id)
        ZStack(alignment: .topLeading) {
            if let c = end == .row ? ends.row : ends.reply {
                if let edge = c.edge {
                    let r = c.rect.offsetBy(dx: -pane.minX, dy: -pane.minY)
                    if c.shelf, !spots.joined {
                        // at the list's top the "n newer above" note sits in the shelf's
                        // middle, so the arrow goes to its trailing end (as on the iPhone);
                        // at a column's foot Return to spoken reply floats in the middle
                        // (it is offered whenever an end is away), so there too
                        let trailing = (end == .row && edge == .top) || edge == .bottom
                        Button(action: { end == .row ? spots.goRow() : spots.goReply() }) {
                            ZStack(alignment: trailing ? .trailing : .center) {
                                RoundedRectangle(cornerRadius: Halo.radius, style: .continuous).fill(fill)
                                Image(systemName: edge == .top ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Theme.accent.opacity(0.85))
                                    .padding(.horizontal, trailing ? 18 : 0)
                            }
                            .frame(width: r.width, height: r.height)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(end == .row ? "Back to the reply playing in the list" : "Back to the reply playing on the page")
                        .accessibilityLabel(end == .row ? "Back to the reply playing in the list" : "Back to the reply playing on the page")
                        .offset(x: r.minX, y: r.minY)
                    }
                    if !spots.joined {
                        HaloStroke(path: Halo.box(r)).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// Two columns (12/7, Adam: "just make it the old simple H2 and when one is
// out of sight there's just one arrow that the remaining single line connects
// to and it brings both back into view smoothly without overshooting and
// bouncing back"): a ring round the row, a ring round the reply's box, and one
// thin line between them across the middle, stepping along the centre line
// where the two are not level. An end out of sight leaves its ring off; the
// line then runs from the ring that shows, along the centre line, to one arrow
// at the edge the other end went past. Both out of sight: an arrow at each
// edge they went past (one, or one at the top and one at the foot when the
// list has it above and the page below). Every arrow brings both back.
struct HaloMiddle {
    var rings: [CGRect] = []
    var line: [CGPoint] = []
    var arrows: [(edge: VerticalEdge, at: CGPoint)] = []
    static let arrowR: CGFloat = 12

    init(_ spots: HaloSpots, _ id: String?) {
        let ends = spots.ends(id)
        let a = ends.row.flatMap { $0.shelf ? nil : $0.rect }
        let b = ends.reply.flatMap { $0.shelf ? nil : $0.rect }
        rings = [a, b].compactMap { $0 }
        let mid = ((spots.list.maxX - 10) + (spots.read.minX + 18)) / 2
        let r = HaloMiddle.arrowR
        func edgeY(_ e: VerticalEdge) -> CGFloat { e == .top ? spots.read.minY + 18 : spots.read.maxY - 24 }
        // where the line meets a ring's side: level with the other end where it
        // can be, else as near it as the ring allows
        func side(_ box: CGRect, toward y: CGFloat) -> CGFloat {
            let lo = box.minY + Halo.radius + 4, hi = box.maxY - Halo.radius - 4
            return lo < hi ? min(max(y, lo), hi) : box.midY
        }
        switch (a, b) {
        case let (a?, b?):
            let ya = a.midY, yb = side(b, toward: ya)
            line = abs(ya - yb) < 1
                ? [CGPoint(x: a.maxX, y: ya), CGPoint(x: b.minX, y: ya)]
                : [CGPoint(x: a.maxX, y: ya), CGPoint(x: mid, y: ya), CGPoint(x: mid, y: yb), CGPoint(x: b.minX, y: yb)]
        case let (a?, nil):
            if let e = ends.reply?.edge { self.toArrow(from: CGPoint(x: a.maxX, y: a.midY), mid, e, edgeY(e), r) }
        case let (nil, b?):
            if let e = ends.row?.edge {
                let y = side(b, toward: edgeY(e))
                self.toArrow(from: CGPoint(x: b.minX, y: y), mid, e, edgeY(e), r)
            }
        case (nil, nil):
            let edges = Set([ends.row?.edge, ends.reply?.edge].compactMap { $0 })
            arrows = [VerticalEdge.top, .bottom].filter(edges.contains).map { ($0, CGPoint(x: mid, y: edgeY($0))) }
        }
    }

    // the line from a ring's side to the centre line, then along it to the arrow;
    // a ring already near that edge meets the arrow from the side instead
    private mutating func toArrow(from p: CGPoint, _ mid: CGFloat, _ e: VerticalEdge, _ y: CGFloat, _ r: CGFloat) {
        let run = e == .top ? p.y - (y + r) : (y - r) - p.y
        if run < 12 {
            let x = p.x < mid ? mid - r : mid + r
            line = [p, CGPoint(x: x, y: p.y)]
            arrows = [(e, CGPoint(x: mid, y: p.y))]
        } else {
            line = [p, CGPoint(x: mid, y: p.y), CGPoint(x: mid, y: e == .top ? y + r : y - r)]
            arrows = [(e, CGPoint(x: mid, y: y))]
        }
    }
}

// The middle's arrows: each brings both columns back to the reply playing, in
// one glide each (ScrollGlide)
struct HaloArrows: View {
    let id: String?
    var spots = HaloSpots.shared
    var body: some View {
        let _ = PerfCount.hit("HaloArrows")
        let arrows = HaloMiddle(spots, id).arrows
        ZStack(alignment: .topLeading) {
            ForEach(arrows, id: \.edge) { a in
                arrow(a.edge == .top)
                    .position(a.at)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.easeOut(duration: 0.2), value: arrows.map(\.edge))
    }

    private func arrow(_ up: Bool) -> some View {
        let help = "Back to the reply playing, in the list and on the page"
        // a ring with a chevron in it, see-through inside so light mode shows
        // no dark disc (Adam, 12/8: "just turn it into a circle with a little
        // chevron in it. but just make sure the inside of the circle is
        // transparent instead of black on light mode like it was before")
        let d = HaloMiddle.arrowR * 2
        return Button(action: { spots.goBoth() }) {
            Image(systemName: up ? "chevron.up" : "chevron.down")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.accent)
                .frame(width: d, height: d)
                .overlay(Circle().strokeBorder(Theme.accent, lineWidth: Halo.width))
                .background(HaloStroke(path: Circle().path(in: CGRect(x: 0, y: 0, width: d, height: d).insetBy(dx: Halo.width / 2, dy: Halo.width / 2))).opacity(0.7))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .noWindowDrag()
        .help(help)
        .accessibilityLabel(help)
        .hoverHint(help)
    }
}

// A reply's Open in Claude, at the bottom right of the part of the reply on
// screen (FeedReply). Only this small view follows the scroll; the reply's
// words are not drawn again.
struct StickyOpen: View {
    let url: URL
    let theme: Theme
    let fill: Color
    var spots = HaloSpots.shared
    @State private var box: CGRect = .zero
    var body: some View {
        let h: CGFloat = 20, foot: CGFloat = 4, top: CGFloat = 30
        let view = spots.read.height
        // the page's bottom edge, in the box's own space, less a margin
        let want = (view > 0 ? view - box.minY : box.height) - h - 12
        let y = max(top, min(box.height - h - foot, want))
        Color.clear
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("readFeed")) } action: { box = $0 }
            .overlay(alignment: .topTrailing) {
                Button(action: { NSWorkspace.shared.open(url) }) {
                    HStack(spacing: 2) {
                        Text("Open in Claude")
                        Image(systemName: "arrow.up.right").imageScale(.small)
                    }
                    .font(.system(size: Theme.fs(9.5), weight: .medium))
                    .foregroundStyle(theme.secondary)
                    .padding(.horizontal, 7)
                    .frame(height: h)
                    .background(Capsule().fill(fill))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Open this session in Claude")
                .padding(.trailing, 6)
                .offset(y: y)
                .opacity(box.height > top + h + foot ? 1 : 0)
            }
    }
}

// The two columns' halo (HaloMiddle), laid over both columns in the "halo"
// space. It takes no clicks.
struct HaloJoined: View {
    let id: String?
    // under the words: the inside of each ring in the reply box's grey, so the
    // row and the reply read as one piece (12/7, Adam: "make the light grey
    // background carry on into the left side list so the part in the neon is
    // all uniform")
    var fill: Color? = nil
    var spots = HaloSpots.shared
    var body: some View {
        let _ = PerfCount.hit("HaloJoined")
        let m = HaloMiddle(spots, id)
        Group {
            if let fill {
                Path { p in for r in m.rings { p.addPath(Halo.box(r)) } }.fill(fill)
            } else {
                HaloStroke(path: Path { p in
                    for r in m.rings { p.addPath(Halo.box(r)) }
                    if m.line.count > 1 { p.addPath(Halo.line(m.line, 8)) }
                })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// Each session's own colour for its dots and the line that joins its replies
// (Adam, 12/4, round 3: "slightly different colors for each of them ...
// ever-main would have its color. ProDev would have its color"). Picked by a
// hash of the session's id, the same function on the Mac and the iPhone, so a
// session has one colour on both.
enum SessionTint {
    static let shades: [UInt32] = [
        // soft colours that sit with the orange and say nothing about urgency:
        // no green, yellow or red (Adam, 12/4: "change the color so they don't
        // echo priority", then "If you want to use non-automnale colors, that's
        // totally fine. Actually, just make them look good.")
        0x6E92BF,   // dusty blue
        0x9D8FD0,   // lavender
        0xB97FA8,   // mauve
        0xB8916A,   // sand
        0x5E9FB5,   // sea blue
        0x958A82,   // warm grey
    ]
    static func of(_ session: String) -> Color { Color(hex: shades[index(session)]) }
    static func hex(_ session: String) -> UInt32 { shades[index(session)] }
    // the line between a session's replies: its shade half way to the ground,
    // drawn solid, so where two rows' pieces of line meet in a gap they never
    // show darker (a see-through line doubled there)
    static func line(_ hex: UInt32, bg: UInt32) -> Color {
        func c(_ v: UInt32, _ shift: UInt32) -> Double { Double((v >> shift) & 0xFF) / 255 }
        func mix(_ s: UInt32) -> Double { (c(hex, s) + c(bg, s)) / 2 }
        return Color(red: mix(16), green: mix(8), blue: mix(0))
    }
    static func index(_ session: String) -> Int {
        var h: UInt32 = 2_166_136_261                       // FNV-1a, 32 bit
        for b in session.utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        return Int(h % UInt32(shades.count))
    }
}

// A reply's time is said aloud at its start ("[12:04 pm] ..."), and the row
// shows it already: the copy on screen leaves it out (Adam, 12/4, round 3:
// "the time is written here, and then the time is written there again, which
// is very confusing"). Replies made before 1.2.32 still carry it.
func unstamp(_ s: String) -> String {
    guard let m = s.firstMatch(of: #/^\s*\[\d{1,2}:\d{2}\s*[ap]\.?m\.?\]\s*/#.ignoresCase()) else { return s }
    return String(s[m.range.upperBound...])
}

// How long each reply plays, read once from its audio file's header and kept
// (the row shows it, and the phone gets it in /state)
enum AudioLength {
    private static var cache: [String: Double] = [:]
    static func of(_ item: SpeechItem) -> Double? {
        if let d = cache[item.id] { return d }
        if demoScene != nil {   // the staged deck has no audio: a length from the words
            return Double(item.text.split(separator: " ").count) * 0.4 + 1
        }
        guard let f = try? AVAudioFile(forReading: item.audioURL), f.fileFormat.sampleRate > 0 else { return nil }
        let d = Double(f.length) / f.fileFormat.sampleRate
        cache[item.id] = d
        return d
    }
}

// "12:05 PM · 2:31": when a reply was written, and how long it plays
func whenAndLength(_ d: Date, _ length: Double?) -> String {
    let t = d.formatted(date: .omitted, time: .shortened)
    guard let length, length > 0 else { return t }
    let s = Int(length.rounded())
    return t + " · " + String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - Sort options
//
// These three are the user's control over PLAY ORDER, not just how the list
// looks: the deck speaks the list top to bottom, so sorting the list is
// sorting the queue. Set from the footer's sort menu, persisted in
// UserDefaults, applied by Deck.resort().

enum GroupBy: String, CaseIterable, Identifiable {
    case none, session
    var id: String { rawValue }
    var label: String { self == .none ? "None" : "Session" }
}

// One direction for everything: it orders the replies inside a group AND the
// groups themselves (by their newest reply going one way, their oldest going
// the other). Adam cut a separate group-order control on 2026-08-23 as too
// complicated, and he was right — two order controls made you reason about
// an interaction to predict what plays next.
enum ReplyOrder: String, CaseIterable, Identifiable {
    case newest, oldest
    var id: String { rawValue }
    var label: String { self == .oldest ? "Oldest first" : "Newest first" }
}

// When a reply ends (12/10, Adam: "in addition to 'play all' and 'play one'
// you should be able to select 'repeat all' or 'repeat one'"). The raw values
// travel to the iPhone and iPad in /state ("afterReply"); "playOne" stays
// there too, true only for .one, for phones built before 12/10.
// New only (12/10, Adam: "we also need a play 'only new as they arrive'
// option"): a reply that lands from now on plays as it lands; replies older
// than that wait in the list for a tap or play, and when one of those ends
// nothing older follows it.
enum AfterReply: String, CaseIterable, Identifiable {
    case all, newOnly, one, repeatOne, repeatAll
    var id: String { rawValue }
    // the bar's two lines: "Play / All", "Play / New", "Repeat / One"
    var top: String { self == .repeatOne || self == .repeatAll ? "Repeat" : "Play" }
    var value: String {
        switch self {
        case .newOnly: return "New"
        case .one, .repeatOne: return "One"
        default: return "All"
        }
    }
    var label: String { self == .newOnly ? "Play only new" : top + " " + value.lowercased() }
    var what: String {
        switch self {
        case .newOnly: return "plays each new reply as it arrives; older ones wait"
        case .all: return "plays on, and waits for new replies"
        case .one: return "stops after each reply"
        case .repeatOne: return "plays the same reply again"
        case .repeatAll: return "plays on, and starts again from the top at the end"
        }
    }
}

// MARK: - Model

struct SpeechItem: Identifiable, Equatable {
    enum State { case queued, playing, done }
    let id: String
    let sessionId: String
    let project: String
    let title: String      // session title (/rename); falls back to project
    let preview: String
    let text: String       // full cleaned reply — "" in pre-text manifests
    let created: Date
    let audioURL: URL
    var state: State = .queued
    // the claude.ai link to this reply's session (Remote Control on), so the
    // iPhone can offer "Open in Claude"; nil for older replies and others
    var link: String? = nil
}

// MARK: - Playback + queue state

// The hint line under the list (see Deck.hint): only the bar watches it.
final class HintText: ObservableObject {
    static let shared = HintText()
    @Published var text = ""
}

// The two values that tick at 30 Hz during playback. See the note on
// Deck.progress for why they are not on Deck.
final class PlayMeter: ObservableObject {
    static let shared = PlayMeter()
    // every write moves the progress lines directly (ProgressLineNote)
    @Published var progress: Double = 0 { didSet { ProgressLineView.pushAll() } }
    @Published var level: Double = 0
    // a copy of Deck.duration, so the lines never read Deck.shared from here
    // (a read during Deck's own init traps; see the note on Deck.rate)
    var duration: Double = 0 { didSet { ProgressLineView.pushAll() } }
}

// The only views that re-render on every meter tick: wrap the few pixels that
// draw progress or loudness, so the view around them stays still.
//
// ProgressLineNote (2026-10-07): put the MeterReader INSIDE any GeometryReader,
// never around one, and draw from the `m` it hands you. Wrapped the other way
// round, MeterReader's body re-ran 30 times a second but SwiftUI did not re-run
// the GeometryReader's closure (it read the meter through Deck, which SwiftUI
// cannot see), so both progress lines froze until a hover redrew the panel.
// Measured with a probe build: 30 ticks and 60 reader bodies a second, 0 to 1
// GeometryReader passes, and the line's pixels unchanged for 12 s.
// That fix (1.2.23) passed every probe but Adam still saw the line stall in
// real use, on both Macs, until a hover. So since 1.2.24 the two progress
// lines are not SwiftUI drawing at all: ProgressLineView is three Core
// Animation layers that every meter write moves directly (PlayMeter.progress
// didSet → pushAll). Nothing waits for SwiftUI to notice a change or for
// AppKit to run a display pass, which is the step a hover was kicking.
struct MeterReader<Content: View>: View {
    @ObservedObject private var meter = PlayMeter.shared
    @ViewBuilder var content: (PlayMeter) -> Content
    var body: some View { content(meter) }
}

// The progress line as plain layers (see ProgressLineNote). It never takes
// the mouse: the SwiftUI around it keeps the hover, the drag and VoiceOver.
final class ProgressLineView: NSView {
    struct Style: Equatable {
        var track: CGColor
        var lineHeight: CGFloat
        var thumb: CGFloat
        var thumbVisible: Bool
        var minFill: CGFloat     // the deck's line never draws shorter than 4pt
        var glow: Bool           // the mini player's line glows
        var clampThumb: Bool     // the mini player keeps the thumb inside the line
    }
    private static let live = NSHashTable<ProgressLineView>.weakObjects()
    static func pushAll() {
        for v in live.allObjects { v.place() }
    }

    private let trackLayer = CALayer()
    private let fillLayer = CAGradientLayer()
    private let thumbLayer = CALayer()
    private var style: Style?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        fillLayer.startPoint = CGPoint(x: 0, y: 0.5)
        fillLayer.endPoint = CGPoint(x: 1, y: 0.5)
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowRadius = 2
        thumbLayer.shadowOffset = CGSize(width: 0, height: -1)
        for l in [trackLayer, fillLayer, thumbLayer] { layer?.addSublayer(l) }
        Self.live.add(self)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); place() }

    func apply(_ s: Style, animated: Bool) {
        CATransaction.begin()
        if animated { CATransaction.setAnimationDuration(0.12) } else { CATransaction.setDisableActions(true) }
        let accent = NSColor(Theme.accent).cgColor
        trackLayer.backgroundColor = s.track
        fillLayer.colors = [accent, NSColor(Theme.accentDeep).cgColor]
        fillLayer.shadowColor = accent
        fillLayer.shadowOpacity = s.glow ? 0.8 : 0
        fillLayer.shadowRadius = 4
        fillLayer.shadowOffset = .zero
        thumbLayer.backgroundColor = accent
        thumbLayer.shadowOpacity = 0.28
        thumbLayer.opacity = s.thumbVisible ? 1 : 0
        style = s
        place(animated: animated)
        CATransaction.commit()
    }

    private func place(animated: Bool = false) {
        guard let s = style else { return }
        let m = PlayMeter.shared
        let frac = m.duration > 0 ? CGFloat(min(1, max(0, m.progress / m.duration))) : 0
        let w = bounds.width, mid = bounds.midY, h = s.lineHeight
        if !animated { CATransaction.begin(); CATransaction.setDisableActions(true) }
        trackLayer.frame = CGRect(x: 0, y: mid - h / 2, width: w, height: h)
        trackLayer.cornerRadius = h / 2
        fillLayer.frame = CGRect(x: 0, y: mid - h / 2, width: max(s.minFill, w * frac), height: h)
        fillLayer.cornerRadius = h / 2
        let x = s.clampThumb ? min(max(0, w * frac - s.thumb / 2), w - s.thumb) : w * frac - s.thumb / 2
        thumbLayer.frame = CGRect(x: x, y: mid - s.thumb / 2, width: s.thumb, height: s.thumb)
        thumbLayer.cornerRadius = s.thumb / 2
        if !animated { CATransaction.commit() }
    }
}

struct ProgressLine: NSViewRepresentable {
    let style: ProgressLineView.Style
    func makeNSView(context: Context) -> ProgressLineView { ProgressLineView() }
    func updateNSView(_ v: ProgressLineView, context: Context) {
        v.apply(style, animated: context.transaction.animation != nil)
    }
}

struct LevelScale: ViewModifier {
    @ObservedObject private var meter = PlayMeter.shared
    var active = true
    func body(content: Content) -> some View {
        content.scaleEffect(1 + 0.06 * (active ? meter.level : 0))
    }
}

final class Deck: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = Deck()

    @Published var items: [SpeechItem] = [] { didSet { itemsVersion &+= 1 } }
    // bumps with every change to items, so the Tape re-syncs only when they moved
    private(set) var itemsVersion = 0
    @Published var currentID: String? {
        didSet { if let c = currentID { lastCurrentID = c } }
    }
    // the reply that played last, kept when playback stops, so the deck's
    // "You are here" line still has a place to sit (12/3)
    private(set) var lastCurrentID: String?
    @Published var isPlaying = false
    // progress and level change 30 times a second while a reply plays, so
    // they live on PlayMeter, not here: as @Published members of Deck every
    // tick re-ran every view that observes the deck (each row, the closed
    // popover, the never-shown Settings window), and on the macOS 27 SDK each
    // of those passes leaked SwiftUI observation records inside Settings'
    // Form + Picker (~5 MB a minute of speech, 46-86% CPU; found 2026-09-24).
    // Reads and writes here still work; views that draw them observe
    // PlayMeter.shared (MeterReader, LevelScale) so only they redraw per tick.
    var progress: Double {
        get { PlayMeter.shared.progress }
        set { PlayMeter.shared.progress = newValue }
    }
    @Published var duration: Double = 0 { didSet { PlayMeter.shared.duration = duration } }
    // the player's own clock, not the last 30 Hz meter tick: what the iPhone is told
    var exactProgress: Double {
        guard let p = player else { return progress }
        // played to its end: AVAudioPlayer rewinds itself to 0 then, but the
        // reply is at its end (12/6: the Tape showed its start for a beat
        // before the next reply, Adam: "jumps back to the beginning")
        if !p.isPlaying, p.currentTime < 0.05, duration > 0, progress >= duration - 0.15 { return progress }
        return p.currentTime
    }
    var level: Double {   // smoothed 0…1 speech loudness, drives the swirl
        get { PlayMeter.shared.level }
        set { PlayMeter.shared.level = newValue }
    }
    // NEVER touch NowPlayingBridge (or anything reading Deck.shared) from a
    // didSet that fires during init — update() reads Deck.shared while its
    // dispatch_once lock is still held and traps (crashed at launch 2026-08-15,
    // same recursion class as the SettingsStore say-voices crash of 2026-07-20).
    private var initDone = false
    @Published var rate: Double = 1.0 {
        didSet {
            player?.rate = Float(rate)
            // a demo shares the live app's defaults: a test click on the
            // speed button once left the real speed at 2x (11/22)
            if demoScene == nil { UserDefaults.standard.set(rate, forKey: "rate") }
            if initDone { NowPlayingBridge.shared.update() }
        }
    }
    @Published var muted = false {
        didSet { if demoScene == nil { UserDefaults.standard.set(muted, forKey: "muted") } }
    }
    // Per-session mute (playback-only): replies from a muted session keep
    // queueing and rendering, they just never autoplay — every "pick the next
    // reply" site goes through nextPlayable / hasQueued, which skip them.
    // Unmuting brings the whole backlog back. Persists across relaunches;
    // entries are pruned in rescan() once a session has no items left.
    @Published var mutedSessions: Set<String> = [] {
        // demo staging must not leak its fake session ids into real defaults
        didSet { if demoScene == nil { UserDefaults.standard.set(Array(mutedSessions), forKey: "mutedSessions") } }
    }
    // AVAudioPlayer volume is attenuate-only (0…1); the hook loudness-normalizes
    // renders so 1.0 here matches normal speech level
    @Published var volume: Double = 1.0 {
        didSet { player?.volume = Float(volume); UserDefaults.standard.set(volume, forKey: "volume") }
    }
    // mirrors the absence of ~/.claude/speak-off — the same kill switch the
    // Stop hook honors, so one button turns the whole pipeline on and off
    @Published var enabled = true
    // "Play on iPhone" (PhoneLink): this Mac stays quiet but keeps queueing,
    // and the iPhone app downloads each reply and plays it. Like muted it
    // blocks every autoplay; unlike muted it is not "speaker off", and any
    // manual play on the Mac (play(), so also the deck and AirPods) takes
    // playback back. Persists, so a relaunch mid-walk doesn't start talking
    // to an empty room.
    @Published private(set) var onPhone = false {
        didSet {
            if demoScene == nil { UserDefaults.standard.set(onPhone, forKey: "onPhone") }
            if !onPhone && oldValue { forgetPhonePlace() }
        }
    }
    // Play pressed on this Mac while the phone plays (12/3, Adam's pick A:
    // "whichever device you press play on gets the sound, and the other goes
    // quiet and keeps your place"). The phone sees it in /state, hands back
    // what it was playing and where (toMac), and the Mac plays on from there.
    @Published private(set) var phoneClaim = false
    // Which device the sound went to (12/7). The iPhone and the iPad both follow
    // this Mac, and both played whenever it said "on the phone" (Adam, 12/7: "the
    // iPhone will start playing all of a sudden, or the iPad ... or maybe both of
    // them"). Only the device named here plays; the other shows where it is.
    @Published private(set) var phoneDevice: String? {
        didSet { if demoScene == nil { UserDefaults.standard.set(phoneDevice, forKey: "phoneDevice") } }
    }
    @Published private(set) var phoneDeviceName: String? {
        didSet { if demoScene == nil { UserDefaults.standard.set(phoneDeviceName, forKey: "phoneDeviceName") } }
    }
    var phoneLabel: String { phoneDeviceName ?? "iPhone" }
    // Paused with nothing open (12/7): new replies wait, as they wait behind a
    // paused reply. Without it, the only way to stop a reply from starting by
    // itself was Mute. Kept across launches, like a pause.
    @Published private(set) var holding = false {
        didSet { if demoScene == nil { UserDefaults.standard.set(holding, forKey: "holdingNew") } }
    }
    // Play One or Play All (12/7, Adam's idea board: "Play / All" at the bar's
    // left where the speed was, "Speed / 1.25" at its right, the volume button
    // gone; "maybe there are some users that don't want it to autoplay all the
    // time to the next track"). One: a reply that ends holds the rest, as a
    // pause does, so play plays the next. All: it plays on, and waits for new
    // replies, as before. The phone mirrors it from /state.
    // Since 12/10 one of four (AfterReply): Repeat one plays the reply that
    // ended again; Repeat all plays on, and when nothing waits goes on to the
    // reply after the one that ended in the list's order, heard or not, and
    // from the top again at the end. Both go through the usual breath and
    // autoplay gate (the mic, the other Mac), by `repeatPickID`.
    @Published private(set) var afterReply: AfterReply = .all {
        didSet {
            if demoScene == nil {
                UserDefaults.standard.set(afterReply.rawValue, forKey: "afterReply")
                UserDefaults.standard.set(afterReply == .one, forKey: "playOne")
            }
        }
    }
    var playOne: Bool { afterReply == .one }
    func setPlayOne(_ on: Bool) { setAfterReply(on ? .one : .all) }
    func setAfterReply(_ m: AfterReply) {
        guard afterReply != m else { return }
        afterReply = m
        repeatPickID = nil
        newSince = Date()
        switch m {
        case .newOnly: dlog("play only new: each new reply as it arrives")
        case .one: dlog("play one: stops after each reply")
        case .all: dlog("play all: plays on")
        case .repeatOne: dlog("repeat one: plays the same reply again")
        case .repeatAll: dlog("repeat all: plays on, from the top again at the end")
        }
        flashHint(m.label + ": it " + m.what)
    }
    // the reply a Repeat plays next (set when a reply ends, cleared by any play)
    private var repeatPickID: String?
    // Play only new: what landed before this (the launch, or the pick) waits
    private var newSince = Date()
    // What starts by itself next: the queue, or what a Repeat picked. Repeat
    // one wins over new replies (it is what Repeat one means); Repeat all
    // lets a reply not heard go first. nextPlayable stays the queue, so the
    // Next button still skips to a new reply.
    var autoNext: SpeechItem? {
        let pick = repeatPickID.flatMap { id in items.first { $0.id == id && !isSessionMuted($0) } }
        if afterReply == .repeatOne, let pick { return pick }
        if afterReply == .newOnly, !TapeHub.on {
            let since = newSince.addingTimeInterval(-2)
            return items.first { $0.state == .queued && !isSessionMuted($0) && $0.created >= since }
        }
        return nextPlayable ?? (afterReply == .repeatAll ? pick : nil)
    }
    // Repeat all, nothing waiting: the reply after `id` in the list's order
    // (played ones sit in that order too), the first again after the last
    private func loopNext(after id: String) -> SpeechItem? {
        let ring = items.filter { !isSessionMuted($0) }
        guard !ring.isEmpty else { return nil }
        guard let i = ring.firstIndex(where: { $0.id == id }) else { return ring.first }
        return ring[(i + 1) % ring.count]
    }
    // Nothing plays and nothing waits: the next reply plays the moment it lands.
    // Every play button shows it (a ring, and the pause bars that stop it), with
    // "Waiting for the next reply" in words (Adam, 12/7: "It should be made clear
    // that the play button or whatever is waiting for the next reply").
    var waitingForNext: Bool {
        enabled && !muted && !onPhone && !holding && !isPlaying && !isPausedMidItem
            && (TapeHub.on ? (TapeHub.shared.model.tape.atEnd && TapeHub.shared.model.tape.firstNotHeard == nil) : !hasQueued)
    }
    // where the Mac was in a reply when it handed over, so the phone carries on
    // from that word instead of the top
    private(set) var phoneResume: (id: String, position: Double)?
    // .help() tooltips are flaky in a non-activating accessory panel, so
    // hovered controls also describe themselves in the footer hint line.
    // It lives on HintText, not here: as a Deck value every hover over a row's
    // speaker redrew the whole list, which made scrolling stutter (12/3).
    var hint: String {
        get { HintText.shared.text }
        set { if HintText.shared.text != newValue { HintText.shared.text = newValue } }
    }
    // drives the "back one track" button's enabled state (published so the
    // transport updates); the ids themselves live in `history` below
    @Published private(set) var historyCount = 0

    // A reply is queued but held behind a paused one — the HUD ripples rainbow
    // until any interaction (hover counts) or until playback resumes.
    @Published private(set) var attentionWanted = false
    func clearAttention() { if attentionWanted { attentionWanted = false } }
    var scrubbing = false

    private let speakOffURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/speak-off")
    private var claudeDirSource: DispatchSourceFileSystemObject?

    private override init() {
        super.init()
        muted = UserDefaults.standard.bool(forKey: "muted")
        onPhone = UserDefaults.standard.bool(forKey: "onPhone")
        phoneDevice = UserDefaults.standard.string(forKey: "phoneDevice")
        phoneDeviceName = UserDefaults.standard.string(forKey: "phoneDeviceName")
        holding = UserDefaults.standard.bool(forKey: "holdingNew")
        afterReply = UserDefaults.standard.string(forKey: "afterReply").flatMap(AfterReply.init(rawValue:))
            ?? (UserDefaults.standard.bool(forKey: "playOne") ? .one : .all)
        mutedSessions = Set(UserDefaults.standard.stringArray(forKey: "mutedSessions") ?? [])
        let r = UserDefaults.standard.double(forKey: "rate")
        if rateSteps.contains(r) { rate = r }
        if UserDefaults.standard.object(forKey: "volume") != nil {
            volume = min(max(UserDefaults.standard.double(forKey: "volume"), 0), 1)
        }
        // sort choices persist; the didSet resort() they each fire is a no-op
        // here because items is still empty (the first rescan does the sorting)
        if let g = UserDefaults.standard.string(forKey: "groupBy"),
           let v = GroupBy(rawValue: g) { groupBy = v }
        if let o = UserDefaults.standard.string(forKey: "replyOrder"),
           let v = ReplyOrder(rawValue: o) { replyOrder = v }
        if UserDefaults.standard.object(forKey: "playedInPlace") != nil {
            playedInPlace = UserDefaults.standard.bool(forKey: "playedInPlace")
        }
        enabled = !FileManager.default.fileExists(atPath: speakOffURL.path)
        initDone = true
    }

    private func refreshEnabled() {
        let on = !FileManager.default.fileExists(atPath: speakOffURL.path)
        guard on != enabled else { return }
        enabled = on
        dlog(on ? "speech on" : "speech off")
        if !on {
            advanceGen += 1
            if isPlaying { player?.pause(); isPlaying = false; stopMeter(); dlog("paused (speech off)") }
        }
    }

    // speak-off can also be toggled from the shell; keep the button honest
    private func watchClaudeDir() {
        let fd = open(speakOffURL.deletingLastPathComponent().path, O_EVTONLY)
        guard fd >= 0 else { dlog("watch failed: cannot open ~/.claude"); return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in self?.refreshEnabled() }
        src.setCancelHandler { close(fd) }
        src.resume()
        claudeDirSource = src
    }

    private var player: AVAudioPlayer?
    private var meterTimer: Timer?
    private var fsSource: DispatchSourceFileSystemObject?
    private var advanceGen = 0 { // invalidates a pending chime-gap advance if anything else happens
        didSet { advancePending = false }
    }
    static let betweenReplies = 0.9   // the chime and a breath between two replies
    // True only during the chime gap between one reply and the next. The
    // mini player ("Only while speaking") stays up through this gap and no
    // other: it used to stay up whenever anything at all was queued, so a
    // reply held behind a pause, or left after a stall (which never
    // auto-advances), pinned it on screen indefinitely (Adam, 2026-09-24).
    @Published private(set) var advancePending = false
    // ids in the order they started playing, most recent last, excluding the
    // current one — the "back one track" stack. Grows on each new play, pops on
    // playPrevious. Small and pruned when items are removed.
    private var history: [String] = [] { didSet { historyCount = history.count } }

    var current: SpeechItem? { items.first { $0.id == currentID } }
    // "Queued" for playback purposes excludes muted sessions everywhere: the
    // skip button's label, the chime-then-advance, and the Now Playing claim
    // must all agree with what autoplay will actually pick.
    var hasQueued: Bool { items.contains { $0.state == .queued && !isSessionMuted($0) } }
    // physical order IS play order (see resort()), minus muted sessions.
    // With the Tape (Settings ▸ Player ▸ Look, 12/6) the tape's order rules
    // instead: the next reply along after the one playing, heard or not
    // (docs/TAPE-BUILD.md §3 rules 2-5; TapeHub).
    var nextPlayable: SpeechItem? {
        if TapeHub.on { return TapeHub.shared.nextPlayable(self) }
        return items.first { $0.state == .queued && !isSessionMuted($0) }
    }
    func isSessionMuted(_ item: SpeechItem) -> Bool { mutedSessions.contains(item.sessionId) }

    func toggleSessionMute(_ item: SpeechItem) {
        let sid = item.sessionId
        guard !sid.isEmpty else { return }
        if mutedSessions.contains(sid) {
            mutedSessions.remove(sid)
            dlog("session \(sid) unmuted")
            maybeAutoplay()   // its backlog is playable again
        } else {
            mutedSessions.insert(sid)
            dlog("session \(sid) muted")
            // muting the session that's speaking means "stop hearing it now" —
            // same move as skip. A reply merely paused mid-item is left alone;
            // resuming it by hand is explicit enough to override the mute.
            if let cur = current, cur.sessionId == sid, isPlaying { playNext(byHand: false) }
        }
    }
    // paused partway through a reply — autoplay must not steal playback
    var isPausedMidItem: Bool {
        player != nil && !isPlaying && currentID != nil && progress < max(duration - 0.3, 0)
    }

    // A pause outlives the app (2026-10-31). An update or a reinstall
    // relaunches the deck, the pause lived only in the player, and a reply
    // that had just arrived then played by itself (twice on 10/20; Sasha's
    // note in F-0008). The paused reply and its spot are kept here and
    // restored, still paused, by the first scan; playing anything forgets it.
    private let pausedKey = "pausedReply"
    private func rememberPause() {
        guard demoScene == nil, let id = currentID else { return }
        UserDefaults.standard.set(["id": id, "at": progress], forKey: pausedKey)
    }
    private func forgetPause() {
        UserDefaults.standard.removeObject(forKey: pausedKey)
    }
    private func restorePause() {
        guard demoScene == nil, let saved = UserDefaults.standard.dictionary(forKey: pausedKey) else { return }
        let at = saved["at"] as? Double ?? 0
        guard let id = saved["id"] as? String,
              let item = items.first(where: { $0.id == id && $0.state != .done }),
              let p = try? AVAudioPlayer(contentsOf: item.audioURL),
              at < p.duration - 0.3
        else { forgetPause(); dlog("saved pause no longer applies, forgotten"); return }
        p.delegate = self
        p.enableRate = true
        p.isMeteringEnabled = true
        p.rate = Float(rate)
        p.volume = Float(volume)
        p.prepareToPlay()
        p.currentTime = at
        player = p
        currentID = id
        setState(id, .playing)   // what a pause leaves it as
        resort()
        duration = p.duration
        progress = at
        NowPlayingBridge.shared.update()
        dlog(String(format: "restored %@ paused at %.0fs of %.0fs (paused before the relaunch)", id, at, p.duration))
    }

    func start() {
        try? FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        dlog("deck started (muted: \(muted), rate: \(rate), enabled: \(enabled))")
        if demoScene != nil { seedDemo(); return }   // staged content, no watching, no audio
        try? FileManager.default.removeItem(at: undoDir)   // ⌘Z doesn't reach across a relaunch
        rescan(initial: true)
        trimPlayed()
        watch()
        watchClaudeDir()
    }

    // Screenshot staging (SPEAKYSPEAK_DEMO): a believable in-memory queue with
    // every state the site needs to show — playing, next up, queued, a muted
    // session, played history — and one row pinned "hovered" so its action
    // buttons are visible without a mouse. Nothing here touches disk or
    // defaults, and no player is created, so it can never make a sound.
    // SPEAKYSPEAK_DEMO_HOVER=0 disables the pinned hover, for shots (like the
    // flat-vs-grouped ordering comparison) where action buttons would distract
    static let demoHoverID: String? =
        (demoScene != nil && ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_HOVER"] != "0")
        ? "d2" : nil

    private func seedDemo() {
        let now = Date()
        func mk(_ id: String, _ sid: String, _ title: String, _ preview: String,
                _ age: TimeInterval, _ state: SpeechItem.State, text: String? = nil) -> SpeechItem {
            var it = SpeechItem(id: id, sessionId: sid, project: title, title: title,
                                preview: preview, text: text ?? preview,
                                created: now.addingTimeInterval(-age),
                                audioURL: queueDir.appendingPathComponent(id + ".m4a"))
            it.state = state
            return it
        }
        // plain session names anyone gets at a glance (Adam 12/5: "things
        // that sound really easy to understand and not confusing"); ids chosen
        // so each session gets its own SessionTint shade (website mauve,
        // newsletter sea blue, phone-app sand, docs lavender). Nothing here
        // may reference a real project's private content
        items = [
            mk("d0", "s-website", "website", "Search rebuilt. Now wiring up the results page, starting with the search bar…", 41, .playing,
               text: "Search rebuilt. Now wiring up the results page, starting with the search bar. Two tests fail, and I know why: they still read the old field. Fixing those next, then the whole suite runs again."
                + (ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_LONG"] == "1"
                   ? " The search bar reads the new field already, so the old one can go once the suite is green. After that the lookups for tags and dates move over, one at a time. Each of them has its own test, so a break shows up at once. I will write again when the last one is in." : "")),
            mk("d1", "s-website", "website", "Now the results page:", 95, .queued),
            mk("d2", "s-website", "website", "Two files change for the new search:", 150, .queued),
            mk("d3", "s-mail", "newsletter", "This week's issue is built; 14 stories made the cut.", 230, .queued),
            mk("d4", "s-mail", "newsletter", "Sending waits for the images to load:", 320, .queued),
            mk("d5", "s-phone", "phone-app", "Found the leak: the photo preview.", 410, .queued),
            mk("d6", "s-website", "website", "Search rebuild planned, three steps.", 700, .done),
            mk("d7", "s-phone", "phone-app", "Build is green; the photo preview is fixed.", 820, .done),
        ]
        // SPEAKYSPEAK_DEMO_MANY=<n>: n more replies, each a long formatted one, to
        // measure scrolling with a full page (12/5)
        if let n = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_MANY"].flatMap(Int.init) {
            let casts = [("s-website", "website"), ("s-phone", "phone-app"), ("s-guide", "docs")]
            for i in 0..<n {
                let (sid, title) = casts[i % casts.count]
                var md = "Two things are new this hour, and nothing is stuck. The job is reading its second folder.\n\n## Drives\n\n"
                for j in 0..<6 {
                    md += "- **Drive \(j + 1):** busy, read only. It is at \(100 + i * 7 + j) of 492 GB with no failures, and the rest is mostly small files that go slower than the big ones.\n"
                }
                md += "\n## Since the last update\n\nThe second folder went from 21 to 34,242 files this hour. Nothing else changed, and the next update comes at the top of the hour."
                items.append(mk("m\(i)", sid, title, "Two things are new this hour…", 900 + Double(i) * 600,
                                i % 3 == 0 ? .queued : .done, text: md))
            }
        }
        mutedSessions = ["s-mail"]
        currentID = "d0"
        duration = 34
        progress = 13
        isPlaying = true   // visual only: no AVAudioPlayer exists in demo
        // SPEAKYSPEAK_DEMO_PLAYING=<id>: another reply plays (d0 is then heard), to
        // stage the playing card in the list's middle or at its foot
        if let id = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_PLAYING"],
           let i = items.firstIndex(where: { $0.id == id }) {
            items[0].state = .done
            items[i].state = .playing
            currentID = id
        }
        if ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_IDLE"] == "1" {
            isPlaying = false; currentID = nil; progress = 0   // nothing playing, nothing paused
        }
        // SPEAKYSPEAK_DEMO_LONG=1: a longer playing reply, so the open row's
        // window has to move; SPEAKYSPEAK_DEMO_POS=<seconds>: where the voice
        // is; SPEAKYSPEAK_DEMO_TICK=1: it moves on in real time (and round
        // again), to watch the light go through the text (12/3)
        let env = ProcessInfo.processInfo.environment
        if env["SPEAKYSPEAK_DEMO_LONG"] == "1" { duration = 60 }
        if currentID != nil, let pos = env["SPEAKYSPEAK_DEMO_POS"].flatMap(Double.init) { progress = pos }
        if currentID != nil, env["SPEAKYSPEAK_DEMO_TICK"] == "1" {
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.progress = self.progress + 0.1 >= self.duration ? 0 : self.progress + 0.1
            }
        }
        // SPEAKYSPEAK_DEMO_PLAYED=move: the Up next / Played layout
        if ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_PLAYED"] == "move" { playedInPlace = false }
        // the sort didSets skip persistence in demo, so this never leaks
        switch ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_SORT"] {
        case "flat":    groupBy = .none;    replyOrder = .newest
        case "grouped": groupBy = .session; replyOrder = .oldest
        default: break
        }
        resort()
        dlog("demo scene \(demoScene ?? "?") staged")
    }

    private func watch() {
        let fd = open(queueDir.path, O_EVTONLY)
        guard fd >= 0 else { dlog("watch failed: cannot open queue dir"); return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in self?.rescan() }
        src.setCancelHandler { close(fd) }
        src.resume()
        fsSource = src
    }

    func rescan(initial: Bool = false) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: queueDir.path) else { return }

        for name in names where name.hasSuffix(".end") && !name.hasPrefix(".") {
            let stem = String(name.dropLast(4))
            let sid = stem.split(separator: "-").dropFirst().joined(separator: "-")
            if !sid.isEmpty {
                removeAll(sessionId: String(sid))
                // the session is authoritatively over, so its mute is done too
                mutedSessions.remove(String(sid))
            }
            try? fm.removeItem(at: queueDir.appendingPathComponent(name))
        }

        // drop items whose files were cleaned up externally (2-day sweep, manual rm)
        let nameSet = Set(names)
        items.removeAll { item in
            guard item.id != currentID, !nameSet.contains(item.id + ".json") else { return false }
            dlog("pruned \(item.id) (files removed externally)")
            return true
        }

        // A mute is only pruned when its session authoritatively ends (the
        // .end marker above). Pruning on "no items right now" — the pre-1.2.7
        // rule — meant Delete all, Clear played, or the hook's 2-day file
        // sweep silently unmuted every muted session, and its next reply
        // played aloud with nothing that read as "unmute" (2026-08-25 audit).

        let known = Set(items.map(\.id))
        var added = false
        for name in names.sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let id = String(name.dropLast(5))
            guard !known.contains(id) else { continue }
            let audioURL = queueDir.appendingPathComponent(id + ".m4a")
            guard fm.fileExists(atPath: audioURL.path),
                  let data = try? Data(contentsOf: queueDir.appendingPathComponent(name)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            var item = SpeechItem(
                id: id,
                sessionId: obj["session"] as? String ?? "",
                project: obj["project"] as? String ?? "?",
                title: { let t = obj["title"] as? String ?? ""
                         return t.isEmpty ? (obj["project"] as? String ?? "?") : t }(),
                preview: unstamp(obj["preview"] as? String ?? ""),
                text: obj["text"] as? String ?? "",
                created: Date(timeIntervalSince1970: (obj["created"] as? Double) ?? 0),
                audioURL: audioURL)
            item.link = obj["link"] as? String
            // played state survives app restarts via a .done marker
            if fm.fileExists(atPath: queueDir.appendingPathComponent(id + ".done").path) {
                item.state = .done
            }
            // position is decided by resort() below, not here — a new arrival
            // extends its own session's run rather than jumping the queue
            items.append(item)
            dlog("queued \(id)")
            added = true
        }
        if added {
            resort()
            // No window is forced forward on arrival — the menu-bar icon's
            // waiting dot signals the new reply instead.
            if initial && !onPhone { restorePause() }
            if !enabled {
                dlog("arrival while speech off — queued silently")
            } else if initial && isPausedMidItem {
                // held; only a reply that just arrived ripples the HUD, not an old backlog
                if items.contains(where: { $0.state == .queued && !isSessionMuted($0)
                                           && Date().timeIntervalSince($0.created) < 120 }) {
                    maybeAutoplay()
                } else {
                    dlog("initial scan: \(items.count) item(s) restored, held behind the pause")
                }
            } else if initial {
                // relaunching must not blast a stale backlog — on the first
                // scan, only a reply that just arrived (the hook may have
                // cold-started us to play it) starts playback by itself.
                // What then PLAYS is the head of the play order, i.e. that
                // live session's oldest unheard reply, because the earlier
                // ones are the context that makes the fresh one make sense.
                if !muted, !onPhone, !holding, !isPlaying,
                   items.contains(where: { $0.state == .queued && !isSessionMuted($0)
                                           && Date().timeIntervalSince($0.created) < 120 }),
                   let head = nextPlayable {
                    autoplayGated(head)   // cold-start autoplay also yields to the peer
                } else {
                    dlog("initial scan: \(items.count) item(s) restored, autoplay held")
                }
            } else {
                maybeAutoplay()
            }
        }
    }

    private var peerWaitPending = false   // one re-poll in flight at a time

    // One flash per waiting reply, not per poll — the held branch runs again on
    // every queue event while the same reply is still waiting.
    private var flashedHoldID: String?

    // Fresh mic flags first (MicWatch.fresh: at once while a reply plays, else
    // after one scan off the main thread); `waitingForMic` holds the next reply
    // on show meanwhile, as `claiming` does for the other Mac.
    private var waitingForMic = false
    private func maybeAutoplay() {
        guard !muted, !onPhone, !holding, !isPlaying, !waitingForMic else {
            if holding, !isPlaying, let waiting = nextPlayable, waiting.id != flashedHoldID {
                // held with nothing open: the HUD ripples, as behind a paused reply
                dlog("autoplay held: paused, new replies wait")
                flashedHoldID = waiting.id
                attentionWanted = true
                MiniHUDController.shared.summonForAttention()
            }
            return
        }
        waitingForMic = true
        MicWatch.shared.fresh { [weak self] in
            guard let self else { return }
            self.waitingForMic = false
            self.autoplayDecide()
            self.endBreathIfHeld()
        }
    }

    // The breath between replies ends with the next one playing (play()
    // clears advancePending) or held: not while the start is still being
    // decided (the mic flags, the other Mac).
    private func endBreathIfHeld() {
        if !isPlaying, !claiming, !waitingForMic { advancePending = false }
    }

    private func autoplayDecide() {
        guard !muted, !onPhone, !holding, !isPlaying else { return }
        if micBusy, !micOverride {
            dlog("autoplay held: the microphone is on")
            // a reply paused by hand isn't waiting for the mic
            if pausedForMic || !isPausedMidItem, hasQueued { micWaiting = true; micHeldAutoplay = true }
            return
        }
        if isPausedMidItem {
            dlog("autoplay held: \(currentID ?? "?") paused mid-reply")
            // Adam chose a visual cue over auto-resume (2026-08-16): a reply
            // waiting behind a paused one ripples the HUD instead of playing.
            if let waiting = nextPlayable, waiting.id != flashedHoldID {
                flashedHoldID = waiting.id
                attentionWanted = true
                MiniHUDController.shared.summonForAttention()
            }
            return
        }
        if let next = autoNext { autoplayGated(next) }
    }

    // True while this deck is asking the peer whether it may start. A peer
    // asking at the same moment is about to start too, so PeerGate settles
    // the tie instead of both decks hearing "idle" and talking at once.
    private(set) var claiming = false

    // Automatic starts wait for the peer Mac's deck to go quiet (PeerGate);
    // manual plays call play() directly and never wait. The peer check is
    // async, so every deck condition is re-checked when the answer lands.
    private func autoplayGated(_ item: SpeechItem) {
        claiming = true
        PeerGate.shared.peerBusy { [weak self] busy in
            guard let self else { return }
            self.claiming = false
            // the breath between replies ends here: with a start (play() clears
            // it) or with a hold
            defer { self.endBreathIfHeld() }
            guard !self.muted, !self.onPhone, !self.holding, !self.isPlaying, !self.isPausedMidItem else { return }
            guard self.items.contains(where: { $0.id == item.id && ($0.state == .queued || TapeHub.on || $0.id == self.repeatPickID) }),
                  !self.isSessionMuted(item) else {
                self.maybeAutoplay()   // played/removed/muted meanwhile — re-pick
                return
            }
            // the mic came on while the other Mac was asked: held, as before asking
            if self.micBusy, !self.micOverride { self.maybeAutoplay(); return }
            guard busy else {
                // the ask can take over a second: the mic flags once more, fresh
                self.waitingForMic = true
                MicWatch.shared.fresh { [weak self] in
                    guard let self else { return }
                    self.waitingForMic = false
                    guard !self.muted, !self.onPhone, !self.holding, !self.isPlaying, !self.isPausedMidItem else { self.endBreathIfHeld(); return }
                    if self.micBusy, !self.micOverride { self.maybeAutoplay(); return }
                    self.play(item, byHand: false)
                }
                return
            }
            dlog("peer deck speaking — holding autoplay")
            guard !self.peerWaitPending else { return }
            self.peerWaitPending = true
            // jittered re-poll so two decks released together don't collide
            DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 1.5...2.5)) {
                self.peerWaitPending = false
                self.maybeAutoplay()
            }
        }
    }

    func toggleMute() {
        muted.toggle()
        if muted {
            advanceGen += 1 // cancel any pending chime-gap advance
            if isPlaying { player?.pause(); isPlaying = false; stopMeter(); rememberPause() }
            dlog("muted")
        } else {
            dlog("unmuted")
            if let p = player, currentID != nil, !isPlaying, progress < max(duration - 0.3, 0) {
                resumeCurrent(p)
                dlog("resumed after unmute")
            } else {
                maybeAutoplay()
            }
        }
    }

    func play(_ item: SpeechItem, recordHistory: Bool = true, byHand: Bool = true) {
        if byHand { overrideMicByHand(item.id) }
        clearAttention()   // audio is flowing again — stop the ripple
        forgetPause()
        muted = false   // explicitly playing something means "I want sound"
        holding = false
        if onPhone {    // ...here, on this Mac
            onPhone = false
            phoneResume = nil
            dlog("playback taken back from the \(phoneLabel)")
        }
        advanceGen += 1 // cancel any pending chime-gap advance
        repeatPickID = nil
        // remember what we're leaving so "back one track" can return to it
        // (playPrevious replays with recordHistory:false so it doesn't re-push)
        if recordHistory, let cid = currentID, cid != item.id { history.append(cid) }
        // the reply being left: heard or not by the one rule (Deck.heardShare),
        // never stuck in .playing limbo
        if let cid = currentID, cid != item.id { leave(cid) }
        if item.state == .done { heardBefore.insert(item.id) }
        stopPlayer()
        guard let p = try? AVAudioPlayer(contentsOf: item.audioURL) else {
            dlog("cannot open \(item.id), skipping")
            setState(item.id, .done)
            maybeAutoplay()
            return
        }
        p.delegate = self
        p.enableRate = true
        p.isMeteringEnabled = true
        p.rate = Float(rate)
        p.volume = Float(volume)
        p.prepareToPlay()
        player = p
        currentID = item.id
        setState(item.id, .playing)
        resort()   // the "current session finishes its run" pin just moved
        duration = p.duration
        progress = 0
        startPlayer(p)
        isPlaying = true
        startMeter()
        dlog("playing \(item.id) (\(item.project))")
        FollowProbe.shared.mark("started")
        holdIfMicOn()
    }

    // The Tape's paused drag (12/6): the reply under the playhead is loaded at
    // `at`, paused, so play carries on from there and a reply that lands holds
    // (isPausedMidItem: never yank, TAPE-BUILD §3 rule 4).
    func cue(_ item: SpeechItem, at: Double) {
        if onPhone { return }
        advanceGen += 1
        if let cid = currentID, cid != item.id { leave(cid); history.append(cid) }
        if item.state == .done { heardBefore.insert(item.id) }
        stopPlayer()
        guard let p = try? AVAudioPlayer(contentsOf: item.audioURL) else { dlog("cannot open \(item.id) to cue it"); return }
        p.delegate = self
        p.enableRate = true
        p.isMeteringEnabled = true
        p.rate = Float(rate)
        p.volume = Float(volume)
        p.prepareToPlay()
        p.currentTime = max(0, min(at, p.duration))
        player = p
        currentID = item.id
        if item.state != .done { setState(item.id, .playing) }
        duration = p.duration
        progress = p.currentTime
        rememberPause()
        NowPlayingBridge.shared.update()
        dlog(String(format: "tape: cued %@ at %.1fs", item.id, at))
    }

    // The Tape's end (12/6): nothing loaded, so a reply that lands plays.
    func rest() {
        advanceGen += 1
        if let cid = currentID { leave(cid) }
        stopPlayer()
        currentID = nil
        progress = 0
        duration = 0
        forgetPause()
    }

    private func startMeter() {
        meterTimer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        meterTimer = t
    }

    private func stopMeter() {
        meterTimer?.invalidate()
        meterTimer = nil
        level = 0
    }

    // System sleep or a vanished output device can freeze AVAudioPlayer
    // mid-reply with no delegate callback. The deck then says "playing" for
    // ever, and a peer deck (PeerGate) holds every autoplay on that word:
    // 2026-09-05 the Air's lid closed 28s into a reply and the Pro held all
    // its replies for 70 minutes. Progress that stops moving for stallSeconds,
    // confirmed by a second look 1.5s later, counts as an interrupted finish.
    private var lastProgressValue: TimeInterval = -1
    private var stallSuspectAt: Date?
    private let stallSeconds: Double = 8   // above the 5s maximum lead-in
    private(set) var lastProgressAt: Date = .distantPast

    // What the peer gate answers with: sound is actually moving, not just
    // the flag. A stalled player stops counting within 10s even before the
    // watchdog below has cleared it.
    var audioFlowing: Bool {
        isPlaying && Date().timeIntervalSince(lastProgressAt) < 10
    }

    private func tick() {
        guard let p = player else { return }
        if p.isPlaying { lastAudioAt = Date() }   // the route is ours while sound is flowing
        if !scrubbing { progress = p.currentTime }
        let now = Date()
        if p.currentTime != lastProgressValue {
            lastProgressValue = p.currentTime
            lastProgressAt = now
            stallSuspectAt = nil
        } else if isPlaying, now.timeIntervalSince(lastProgressAt) > stallSeconds {
            // two looks: a player resuming right after wake shows the same
            // position with a big wall-clock gap and must not be declared dead
            if let suspect = stallSuspectAt {
                if now.timeIntervalSince(suspect) > 1.5 { handleStall(p); return }
            } else {
                stallSuspectAt = now
            }
        }
        p.updateMeters()
        let db = Double(p.averagePower(forChannel: 0))
        let norm = min(1, max(0, (db + 50) / 50))
        // fast attack, slow release — reads as the voice "breathing"
        level = norm > level ? norm : level * 0.90 + norm * 0.10
    }

    // The stalled reply is filed as played (replay it from its row); nothing
    // auto-advances from here, so a Mac in dark wake cannot chew through its
    // queue in silence. The next arrival's maybeAutoplay picks the run back up.
    private func handleStall(_ p: AVAudioPlayer) {
        stallSuspectAt = nil
        let id = currentID ?? "?"
        dlog(String(format: "stalled at %.0fs of %.0fs (sleep or lost output route), marking %@ finished",
                    p.currentTime, p.duration, id))
        stopMeter()
        p.stop()
        if let cid = currentID { setState(cid, .done) }
        isPlaying = false
        progress = duration
        NowPlayingBridge.shared.update()
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            // a replaced player finishing late must not mark the NEW current
            // item done (and then advance over it while it's still speaking)
            guard p === self.player else { dlog("ignored finish from replaced player"); return }
            if let id = self.currentID { self.setState(id, .done); dlog("finished \(id)") }
            FollowProbe.shared.mark("ended")
            self.micStickyID = nil
            self.isPlaying = false
            self.progress = self.duration
            self.stopMeter()
            // Play One: the reply that ended holds the rest; play plays the next
            if self.playOne {
                self.holding = true
                dlog("played one: new replies wait for play")
                NowPlayingBridge.shared.update()
                return
            }
            // Repeat one: this reply again; Repeat all: when nothing waits, the
            // next one along in the list, heard or not (12/10)
            if let id = self.currentID {
                if self.afterReply == .repeatOne { self.repeatPickID = id; dlog("repeat one: \(id) again") }
                else if self.afterReply == .repeatAll, self.nextPlayable == nil, let n = self.loopNext(after: id) {
                    self.repeatPickID = n.id; dlog("repeat all: on to \(n.id)")
                }
            }
            // moving on to a queued reply: soft chime, a breath, then the next voice.
            // 0.9 s in all, down from 2 s (Adam, 12/3: "They should have a slight
            // pause, but not really much at all"); the iPhone's gap is the same.
            if !self.muted, self.autoNext != nil {   // the same as hasQueued, but the Tape's order when it is on, and a Repeat's pick
                self.advanceGen += 1
                let gen = self.advanceGen
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    guard gen == self.advanceGen, !self.isPlaying else { return }
                    let chime = NSSound(named: "Tink")
                    chime?.volume = Float(0.45 * self.volume)
                    chime?.play()
                }
                self.advancePending = true
                // ask the other Mac now, during the breath, not after it: an Air
                // that is asleep or away took its full 1.2 s to not answer, on top
                // of the 0.9 s (Adam's video, 12/6: two seconds of nothing between
                // replies); the ask after the breath joins this one
                PeerGate.shared.ask()
                DispatchQueue.main.asyncAfter(deadline: .now() + Deck.betweenReplies) {
                    guard gen == self.advanceGen, !self.isPlaying else { return }
                    // the next reply stays the one on show until it starts: dropping
                    // this here sent the page and the halo back to the reply just
                    // finished while the other Mac was asked, then forward again
                    // (Adam's video, 12/6: "it keeps moving to the wrong spots").
                    // play() clears it; so does anything that holds the start.
                    self.maybeAutoplay()
                    self.endBreathIfHeld()
                }
            } else {
                self.maybeAutoplay()
            }
        }
    }

    // A row clicked in the list (12/7, Adam: "when the user has consciously
    // paused the app, and then they tap on one of the replies in the list, it
    // should actually not start auto playing. It should simply move to the read
    // aloud text ... somebody might want to use this as a singular feed to read
    // through, without having audio blasting at them"). Playing: that reply
    // plays, as always. Not playing: it is put under the play button, paused at
    // its start, and the read-along page goes to it; play then plays it, and
    // nothing new starts by itself meanwhile (a reply paused holds them).
    func tapRow(_ item: SpeechItem) {
        if shownPlaying || TapeHub.on { play(item); return }
        cueByHand(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            NotificationCenter.default.post(name: .showRead, object: nil)
        }
    }

    // put a reply under the play button, paused at its start (a row tapped on
    // the phone while nothing plays comes here too)
    func cueByHand(_ item: SpeechItem) {
        if onPhone { takeBackFromPhone(id: nil, position: 0, play: false) }
        clearAttention()
        holding = false   // the cued reply, paused, holds new ones itself
        cue(item, at: 0)
        dlog("cued \(item.id): shown, not played")
    }

    // the Tape's play button at the end of the tape: hold new replies, or wait for them
    func hold(_ on: Bool) {
        guard holding != on else { return }
        holding = on
        dlog(on ? "paused: new replies wait" : "waiting for the next reply again")
    }

    func togglePlay(byHand: Bool = true) {
        clearAttention()   // any transport touch counts as "seen"
        pausedForMic = false   // a hand on play or pause outranks the dictation pause
        micWaiting = false
        // pick A (12/3): play pressed here while the phone plays moves the sound here,
        // carrying on from the phone's place
        // ...and pause pressed here while the phone plays pauses the phone, as
        // the phone's pause pauses the Mac (12/4)
        if byHand, followingPhone, phonePlace?.playing == true { askPhone("pause"); return }
        if byHand, onPhone, !isPlaying { claimFromPhone(); return }
        // waiting for the next reply: the button stops the waiting, and new
        // replies wait until play is pressed again (12/7)
        if !isPlaying, waitingForNext, !TapeHub.on {
            holding = true
            dlog("paused: new replies wait")
            return
        }
        if holding, !isPlaying {
            holding = false
            if !isPausedMidItem, !TapeHub.on {
                // the replies that waited, in play order; none: waiting again
                if let n = nextPlayable { overrideMicByHand(n.id); play(n) } else { dlog("waiting for the next reply again") }
                return
            }
        }
        if byHand { isPlaying ? (micStickyID = nil) : overrideMicByHand(currentID) }
        if isPlaying {
            player?.pause()
            isPlaying = false
            stopMeter()
            rememberPause()
            dlog("paused \(currentID ?? "?")")
            return
        }
        muted = false
        // the Tape at its end (12/6): play goes on to what is next along, or
        // back to the first reply not heard; with none, it rests there
        if TapeHub.on, player == nil || currentID == nil || progress >= max(duration - 0.3, 0) {
            if let n = nextPlayable ?? TapeHub.shared.firstNotHeard(self) { play(n) }
            else { flashHint("All heard. New replies play as they land.") }
            return
        }
        if let p = player, currentID != nil {
            if progress >= max(duration - 0.3, 0) { p.currentTime = 0; progress = 0 }
            resumeCurrent(p)
            dlog("resume/replay \(currentID ?? "?")")
        } else if let cur = current {
            play(cur)   // player gone (playNext into empty queue, load failure) — reload it
        } else if let next = nextPlayable {
            play(next)
        }
    }

    func seek(to t: Double) {
        if followingPhone { askPhone("seek", max(0, min(t, duration))); return }
        progress = max(0, min(t, duration))
        player?.currentTime = progress
        if isPausedMidItem { rememberPause() }   // a relaunch comes back to the new spot
        NowPlayingBridge.shared.update()   // keep Control Center's elapsed honest
    }

    func skip(_ delta: Double) {
        if followingPhone { askPhone("skip", delta); return }
        seek(to: progress + delta)
    }

    // The global "quiet" hotkey routes here: only skip when something is
    // actually sounding (or paused mid-reply), so the key can never cold-start
    // audio from a silent, idle deck — it's "make this stop," never "start."
    func quietSkip() {
        guard isPlaying || isPausedMidItem else { dlog("quiet hotkey: idle, ignored"); return }
        playNext(byHand: false)   // "make this stop" is not a press of play: mid-dictation the next one waits
    }

    // "Skip" = stop hearing the current reply. If something's queued it plays
    // next (the deck is serial); if nothing is, it goes quiet and resets to
    // idle. Works even with an empty queue, so the skip button / global hotkey
    // double as a "make this stop" with no pause/mute side effects.
    func playNext(byHand: Bool = true) {
        if byHand, followingPhone { askPhone("next"); return }
        if let id = currentID { setState(id, .done) }
        // While muted, skip must stay "make this stop": play() clears the
        // global mute, so starting the next reply here would unmute the app
        // out loud from a skip meant to silence it.
        if let next = nextPlayable, !muted {
            play(next, byHand: byHand)
        } else {
            stopPlayer()
            currentID = nil
            progress = 0
            duration = 0
            dlog(muted ? "skip while muted — staying quiet" : "skip into empty queue — quiet")
        }
    }

    // "Back one track" = replay the reply that played before this one. Pops the
    // history stack and replays without re-recording (so pressing it repeatedly
    // walks back through the played replies). The current reply is requeued by
    // play(), so letting the earlier one finish resumes forward through the queue.
    @discardableResult
    func playPrevious() -> Bool {
        while let prevID = history.popLast() {
            if let item = items.first(where: { $0.id == prevID }) {
                dlog("back one track → \(prevID)")
                play(item, recordHistory: false)
                return true
            }
            // that reply was cleared; keep popping to the next real one
        }
        dlog("back one track: no history")
        return false
    }

    // The ⏮ button, music-player style: more than a few seconds into the current
    // reply → restart it; only when already near the start does it jump to the
    // previously-played reply (and if there's none earlier, it just restarts).
    func backTrack() {
        if followingPhone { askPhone("back"); return }
        if currentID != nil, progress > 3 { seek(to: 0); return }
        if !playPrevious(), currentID != nil { seek(to: 0) }
    }

    // MARK: - Keys in the player (Adam, 12/5: "when you're actively in the app
    // and you tap spacebar it should pause and right left arrows should move
    // forward/back a sentence at a time and up down should go to next/previous
    // reply")

    // Where each sentence of the reply on show starts, from the read-along's
    // timings (the same light the page shows), ascending.
    private func sentenceStarts() -> [Double] {
        guard let item = shown else { return [] }
        let page = ReadPage.of(item, duration: duration)
        guard let a = page.align else { return [] }
        var out: [Double] = []
        var last: (Int, Int)? = nil
        for (k, ti) in a.tokenIndex.enumerated() {
            let t = page.doc.tokens[ti]
            let key = (t.block, t.sentence.lowerBound)
            if last.map({ $0 != key }) ?? true { out.append(a.starts[k]); last = key }
        }
        return out
    }

    // → the next sentence (past the last one, the next reply); ← this
    // sentence's start, or the one before when it has only just begun, so
    // pressing ← again keeps walking back
    func stepSentence(_ dir: Int) {
        guard shown != nil else { return }
        let at = PlayMeter.shared.progress
        let starts = sentenceStarts()
        guard !starts.isEmpty else { skip(dir > 0 ? 5 : -5); return }   // no timings: five seconds
        if dir > 0 {
            if let next = starts.first(where: { $0 > at + 0.05 }) { seek(to: next) } else { playNext() }
        } else {
            let i = starts.lastIndex(where: { $0 <= at + 0.05 }) ?? 0
            let target = at - starts[i] > 1.2 ? starts[i] : (i > 0 ? starts[i - 1] : 0)
            seek(to: max(0, target - 0.05))
        }
        dlog("key: sentence \(dir > 0 ? "forward" : "back")")
    }

    // ↑ the reply in the row above, ↓ the row below, as the player shows them
    // (Adam, 12/5: the down arrow "took me from the 9:22 reply down to the
    // 9:14 reply which didn't make sense as i was expecting it to go to the
    // 9:19 reply"; it had walked the play history)
    var shownOrder: [String] = []   // the rows' ids top to bottom, written by the deck as it draws
    func stepRow(_ delta: Int) {
        let ids = shownOrder.filter { id in items.contains { $0.id == id } }
        guard !ids.isEmpty else { return }
        let here = (advancePending ? nextPlayable?.id : nil) ?? shownID ?? lastCurrentID
        let target: String
        if let h = here, let i = ids.firstIndex(of: h) {
            let j = i + delta
            guard ids.indices.contains(j) else { NSSound.beep(); return }
            target = ids[j]
        } else {
            target = ids[0]
        }
        guard let item = items.first(where: { $0.id == target }) else { return }
        play(item)
        dlog("key: row \(delta < 0 ? "above" : "below") → \(target)")
    }

    // MARK: - Quiet while you dictate (Adam, 2026-11-22: "When I start
    // dictating with Mac Whisper, is it possible to temporarily pause?")
    //
    // MicWatch reports when another app turns the microphone on (MacWhisper,
    // Apple's dictation, a call). A reply that is speaking pauses at once;
    // nothing new starts while the mic is on; when it goes off, the paused
    // reply carries on from two seconds before where it stopped, so the
    // sentence you talked over comes back. Only a pause made here resumes by
    // itself: one you made by hand stays paused.
    @Published private(set) var micBusy = false
    private var pausedForMic = false
    // A play you press yourself wins (Adam, 11/23, after Apple's speech
    // service held the mic for 12 minutes and every press of play was paused
    // again: "A"). From that press until the mic goes off, nothing here
    // pauses or holds; the next time the mic comes on, the pause works again.
    private var micOverride = false
    // ...and the reply it was pressed for plays to its end, however often the
    // mic comes and goes (11/24: a recorder's mic flickered on every 16 s and
    // re-paused it each time). A pause by hand, or its end, clears it.
    private var micStickyID: String?
    private var micAllowed: Bool { micOverride || (micStickyID != nil && micStickyID == currentID) }
    // Something is waiting for the mic right now (a reply paused for it, or
    // one that would have started), and the apps holding it, for micWaitLine.
    @Published private(set) var micWaiting = false {
        didSet {
            guard micWaiting != oldValue else { return }
            micWaitGen += 1
            guard micWaiting else { micWaitShown = false; return }
            // A dictation lasts seconds; a wait longer than this needs saying
            // out loud on screen, or an app that keeps the microphone on all
            // day looks like SpeakySpeak broke (Adam, 11/23).
            let gen = micWaitGen
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.micWaitGen == gen, let line = self.micWaitLine else { return }
                dlog("long wait, showing the mini player: \(line)")
                MiniHUDController.shared.undismiss()
                self.micWaitShown = true
            }
        }
    }
    /// The wait has gone on long enough to bring the mini player up with the reason.
    @Published private(set) var micWaitShown = false
    private var micWaitGen = 0
    // An automatic start was held. Without this every mic-off ran autoplay,
    // so the end of a call started an old backlog (or replies ⌘Z put back)
    // that nothing had been about to play.
    private var micHeldAutoplay = false
    @Published private(set) var micHolders: [String] = []

    /// "MacWhisper", when a reply is waiting for it to let the microphone go.
    /// Derived, not stored in `hint`: a hover there replaces the text and
    /// clears it on the way out.
    var micWaitName: String? {
        guard micWaiting, !isPlaying, !muted, !onPhone, enabled, isPausedMidItem || hasQueued else { return nil }
        return micHolders.isEmpty ? "another app" : ListFormatter.localizedString(byJoining: micHolders)
    }
    var micWaitLine: String? {
        micWaitName.map { "Waiting: \($0) \(micHolders.count > 1 ? "are" : "is") using the microphone" }
    }

    func micHoldersChanged(_ names: [String]) { if micHolders != names { micHolders = names } }

    // A press of play wins over the mic. The flags are read again as it is
    // pressed (off the main thread since 12/7, so the answer can come a moment
    // after the press): an answer of "on" within a few seconds of a press
    // counts as on at the press (micChanged).
    private var handPress: (id: String?, scan: Int)?
    private func overrideMicByHand(_ id: String?) {
        handPress = (id, MicWatch.shared.checkNow())
        guard micBusy else { return }
        micStickyID = id
        guard !micOverride else { return }
        micOverride = true
        pausedForMic = false
        micWaiting = false
        dlog("play pressed while the microphone is on: playing anyway")
    }

    // Nothing starts by itself while the mic is on: MacWhisper silences the
    // Mac's audio while it records ("Pause audio during dictation"), so a
    // reply started then ran its playhead to the end with no sound (Adam,
    // 11/22: "while the sound ... the playhead is still moving"). It waits
    // instead, and starts when the mic goes off.
    private func holdIfMicOn() {
        MicWatch.shared.checkNow()   // idle, the flags weren't being read
        guard micBusy, !micAllowed, isPlaying, SettingsStore.shared.pauseForMic else { return }
        player?.pause()
        isPlaying = false
        stopMeter()
        rememberPause()
        pausedForMic = true
        micWaiting = true
        dlog("held for the microphone: \(currentID ?? "?")")
    }

    func micChanged(_ busy: Bool, scan: Int? = nil) {
        micBusy = busy
        if busy {
            // a scan that started by the time play was pressed found the mic
            // on: it was on at the press, and the press wins (a scan started
            // later saw a mic that came on after it, which pauses as ever)
            if let h = handPress, let scan, scan <= h.scan, !micOverride {
                handPress = nil
                micStickyID = h.id
                micOverride = true
                pausedForMic = false
                micWaiting = false
                dlog("play pressed while the microphone is on: playing anyway")
                return
            }
            guard isPlaying, !micAllowed, SettingsStore.shared.pauseForMic else { return }
            togglePlay(byHand: false)
            pausedForMic = true
            micWaiting = true
            dlog("paused for the microphone: \(currentID ?? "?")")
            return
        }
        micOverride = false
        micWaiting = false
        let held = micHeldAutoplay
        micHeldAutoplay = false
        guard pausedForMic else {
            if held, enabled { maybeAutoplay() }
            return
        }
        let id = currentID
        // a beat after the mic goes, so the last word isn't talked over
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.pausedForMic else { return }
            guard !self.micBusy else { self.micWaiting = true; return }   // back on already
            self.pausedForMic = false
            guard self.enabled else { return }   // speech was turned off meanwhile
            guard self.currentID == id, self.isPausedMidItem, !self.muted, !self.onPhone else { self.maybeAutoplay(); return }
            self.seek(to: self.progress - 2)
            self.togglePlay(byHand: false)
            dlog("microphone off: carrying on with \(id ?? "?")")
        }
    }

    // SPEAKYSPEAK_DEMO_MIC=MacWhisper: stage the wait, for stills
    func demoMicWait(_ name: String) {
        isPlaying = false
        micHolders = [name]
        micWaiting = true
    }

    // MARK: - Handoff to the iPhone (PhoneLink)

    // device: the device that asked (its own id and name); from the Mac's own
    // pill, none: the device that had the sound last, else the one heard from last
    func handToPhone(device: String? = nil, name: String? = nil) {
        if onPhone {
            // the sound moves from one device to the other, from where the first was
            guard let device, device != phoneDevice else { return }
            if let p = phonePlace { phoneResume = (p.id, p.position(at: Date())) }
            phoneDevice = device
            if let name { phoneDeviceName = name }
            forgetPhonePlace()
            dlog("playing on the \(phoneLabel) now\(phoneResume.map { String(format: " (from %@ at %.0fs)", $0.id, $0.position) } ?? "")")
            return
        }
        if let device {
            phoneDevice = device
            if let name { phoneDeviceName = name }
        } else if phoneDevice == nil, let last = PhoneLink.shared.lastDevice {
            phoneDevice = last.id
            phoneDeviceName = last.name
        }
        advanceGen += 1   // cancel any pending chime-gap advance
        phoneResume = nil
        if let cid = currentID, let i = items.firstIndex(where: { $0.id == cid }), items[i].state != .done {
            phoneResume = (cid, progress)
            items[i].state = .queued
        }
        stopPlayer()
        forgetPause()   // the phone carries on from phoneResume; a relaunch must not pin it here
        currentID = nil
        progress = 0
        duration = 0
        onPhone = true
        dlog("playing on the \(phoneLabel)\(phoneResume.map { String(format: " (from %@ at %.0fs)", $0.id, $0.position) } ?? "")")
    }

    // From the phone's "Play on Mac": carry on with what the phone was
    // playing, from where it was, or (phone paused) just stand by.
    func takeBackFromPhone(id: String?, position: Double, play resume: Bool) {
        guard onPhone else { return }
        phoneClaim = false
        onPhone = false
        phoneResume = nil
        dlog("playback back on the Mac")
        if resume, let id, let item = items.first(where: { $0.id == id }) {
            play(item)
            seek(to: position)
        }
    }

    // Play pressed here while the phone plays: ask the phone for its place.
    // A phone that does not answer in 3 s (asleep, out of reach) loses the
    // sound anyway: the Mac plays on from where it handed over, or the next.
    func claimFromPhone() {
        guard onPhone, !phoneClaim else { return }
        phoneClaim = true
        dlog("play pressed on the Mac: asking the \(phoneLabel) for its place")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.onPhone, self.phoneClaim else { return }
            dlog("the \(self.phoneLabel) did not answer: playing on the Mac")
            // from where the phone last said it was, else from the handover
            let r = self.phonePlace.map { ($0.id, $0.position(at: Date())) } ?? self.phoneResume.map { ($0.id, $0.position) }
            self.takeBackFromPhone(id: r?.0, position: r?.1 ?? 0, play: true)
            if !self.isPlaying, let n = self.nextPlayable { self.play(n) }
        }
    }

    // MARK: The iPhone's place (12/4)
    //
    // While the phone plays, this deck follows it: the phone says which reply
    // and where on every play, pause, seek, speed change and new reply
    // (`phoneAt`), and the deck shows that reply open with its light and the
    // scrubber moving, run forward here between reports. The deck's own
    // back, back 10, forward 10, next and scrubber then move the phone's voice
    // (`ask` in /state), as the phone's buttons move the Mac's. Play stays
    // "the sound comes here" (pick A, 12/3). Adam, 12/4: "get the iphone and
    // desktop versions synced better when playing".
    struct PhonePlace: Equatable {
        var id: String
        var position: Double
        var duration: Double
        var playing: Bool
        var rate: Double
        var at: Date
        func position(at now: Date) -> Double {
            let p = playing ? position + now.timeIntervalSince(at) * rate : position
            return min(max(0, p), duration)
        }
    }
    @Published private(set) var phonePlace: PhonePlace?
    private var phoneTicker: Timer?
    // what the deck asks of the phone's voice, numbered so each is done once
    private(set) var phoneAsk: (n: Int, op: String, value: Double, at: Date)?

    // the reply that is playing, here or on the phone
    var shownID: String? { currentID ?? (onPhone ? phonePlace?.id : nil) }
    var shown: SpeechItem? { shownID.flatMap { id in items.first { $0.id == id } } }
    var shownPlaying: Bool { isPlaying || (onPhone && currentID == nil && phonePlace?.playing == true) }
    // the deck's buttons drive the phone's voice
    var followingPhone: Bool { onPhone && currentID == nil && phonePlace != nil }

    func phoneSaid(id: String?, position: Double, duration: Double, playing: Bool, rate: Double, device: String? = nil) {
        guard onPhone, currentID == nil else { return }
        // a device that no longer has the sound (it may not know yet)
        if let device, let owner = phoneDevice, device != owner { return }
        guard let id, items.contains(where: { $0.id == id }) else {
            // nothing playing there (between replies, or the queue ran out):
            // keep the last reply open, stopped
            if var p = phonePlace, p.playing {
                p.position = p.position(at: Date()); p.playing = false; p.at = Date()
                phonePlace = p
                runPhoneTicker()
            }
            return
        }
        let next = PhonePlace(id: id, position: position, duration: duration, playing: playing,
                              rate: rate, at: Date())
        if let p = phonePlace, p.id == next.id, p.playing == next.playing, p.rate == next.rate,
           p.duration == next.duration, abs(p.position(at: next.at) - position) < 0.15 {
            return   // what the deck already shows
        }
        phonePlace = next
        if self.duration != duration { self.duration = duration }
        runPhoneTicker()
    }

    private func runPhoneTicker() {
        phoneTicker?.invalidate(); phoneTicker = nil
        guard let p = phonePlace else { return }
        progress = p.position(at: Date())
        guard p.playing else { return }
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, let p = self.phonePlace, self.currentID == nil, !self.scrubbing else { return }
            self.progress = p.position(at: Date())
        }
        RunLoop.main.add(t, forMode: .common)
        phoneTicker = t
    }

    func resumePhone() { if followingPhone { askPhone("play") } }

    private func forgetPhonePlace() {
        phoneTicker?.invalidate(); phoneTicker = nil
        phoneAsk = nil
        guard phonePlace != nil else { return }
        phonePlace = nil
        if currentID == nil { progress = 0; duration = 0 }   // play() sets its own
    }

    // one of the deck's buttons, for the phone's voice; the deck moves at once
    // and the phone's report confirms it
    private func askPhone(_ op: String, _ value: Double = 0) {
        phoneAsk = ((phoneAsk?.n ?? 0) + 1, op, value, Date())
        dlog("asking the \(phoneLabel): \(op)\(op == "seek" || op == "skip" ? String(format: " %.1f", value) : "")")
        if var p = phonePlace, op == "seek" || op == "skip" {
            let now = Date()
            p.position = min(max(0, op == "seek" ? value : p.position(at: now) + value), p.duration)
            p.at = now
            phonePlace = p
            runPhoneTicker()
        }
        objectWillChange.send()   // PhoneLink answers the phone's waiting poll
    }

    // The phone finished a reply: file it as played here too, so the Mac never
    // reads it again when the walk is over.
    // Heard, by one rule (Adam, 12/5: walking the list with the arrow keys
    // "was marking things as unplayed, even though I was cycling through things
    // that had already been played ... if something has been played more than
    // half of the duration of it, it can be marked as played"): a reply is heard
    // once it plays to its end or past half its length, or when Skip sends it
    // away (skip says "done with this one"; a skipped reply put back in line
    // would come round again). Left for another reply before half, it is not
    // heard yet; a heard reply played again stays heard. Only Mark as not heard
    // undoes it. The iPhone plays by the same rule (PhonePlayer.play, next).
    static let heardShare = 0.5
    private var heardBefore = Set<String>()   // replies that were heard when they started playing again

    private func leave(_ cid: String) {
        guard let i = items.firstIndex(where: { $0.id == cid }), items[i].state == .playing else { return }
        let share = duration > 0 ? progress / duration : 0
        if heardBefore.contains(cid) || share >= Deck.heardShare {
            setState(cid, .done)
            dlog("left \(cid) at \(Int(share * 100))%: heard")
        } else {
            setState(cid, .queued)
            dlog("left \(cid) at \(Int(share * 100))%: not heard yet")
        }
        heardBefore.remove(cid)
    }

    func markPlayed(_ item: SpeechItem) {
        if phoneResume?.id == item.id { phoneResume = nil }
        guard item.state != .done else { return }
        setState(item.id, .done)
        resort()
    }

    // Mark heard or not heard by hand (the deck's right-click on a row, or the
    // phone). Not heard puts a reply back in the queue, where it plays in its
    // turn; marking never starts anything playing by itself.
    func markHeard(_ item: SpeechItem) {
        guard item.id != currentID else { return }
        markPlayed(item)
    }

    func markUnheard(_ item: SpeechItem) {
        guard item.state == .done else { return }
        setState(item.id, .queued)
        resort()
        dlog("\(item.id) marked not heard")
    }

    // MARK: - Play order (session runs)
    //
    // Several Claude Code sessions talk at once, and each one's replies are a
    // SEQUENCE: agent 1 lands, then agent 2, and reply 8 only makes sense after
    // reply 1. So `items` is kept sorted into per-session blocks — chronological
    // inside a block, liveliest block first — and physical order IS play order,
    // which is why every consumer can keep doing `nextPlayable` (the first
    // queued item whose session isn't muted).
    //
    // Block order, first match wins:
    //   1. a session the user tapped "Play this session next" on (newest tap first)
    //   2. the session of the reply currently playing (its run finishes intact)
    //   3. everything else by its newest queued arrival, newest first
    //
    // Rule 3 is where e92f1b2's "a fresh arrival must not sit behind stale
    // backlog" survives: freshness now picks WHICH SESSION plays, chronology
    // orders within it. What's knowingly given up is a fresh single reply
    // preempting the playing session mid-story — that was the bug, wearing
    // its other face. "Play now" on a row is the escape hatch.
    //
    // All three axes are user-settable from the footer's sort menu and persist.
    // Never sort `items` by hand anywhere else; call resort().
    @Published var groupBy: GroupBy = .none {
        didSet { if demoScene == nil { UserDefaults.standard.set(groupBy.rawValue, forKey: "groupBy") }; resort() }
    }
    @Published var replyOrder: ReplyOrder = .newest {
        didSet { if demoScene == nil { UserDefaults.standard.set(replyOrder.rawValue, forKey: "replyOrder") }; resort() }
    }
    // How the deck SHOWS the list, never the play order (12/3, Adam: "the
    // ability to not move the played sessions down to the bottom so that you
    // can always see what the newest session is"). true: every reply in time
    // order, newest on top, played ones staying where they are, with a
    // "You are here" line; false: Up next, then Played below.
    @Published var playedInPlace = true {
        didSet { if demoScene == nil { UserDefaults.standard.set(playedInPlace, forKey: "playedInPlace") } }
    }

    private var groupBoost: [String: Date] = [:]   // "Play this session next" taps

    func groupKey(_ item: SpeechItem) -> String {
        groupBy == .session ? item.sessionId : ""
    }

    func groupTitle(_ item: SpeechItem) -> String { item.title }

    func resort() {
        let gb = groupBy, ro = replyOrder
        let curKey = current.map { groupKey($0) }
        // a boost dies with its group's last queued reply (and when a mode
        // change makes its key meaningless, which is the same test)
        groupBoost = groupBoost.filter { key, _ in
            items.contains { groupKey($0) == key && $0.state == .queued } }
        // Per-group span is computed UP FRONT, and the sort runs on a local
        // copy. The comparator must never read self.items: sort() holds
        // exclusive access to the array, so a read from inside the closure is
        // a "Simultaneous accesses" trap that kills the app on first rescan.
        // (Caught 2026-08-23 by running the comparator against the real queue;
        // it compiles fine and verify.sh passes, so only a run finds it.)
        // Live and played are spanned separately so each section's groups sort
        // by their own contents.
        var liveNewest: [String: Date] = [:], liveOldest: [String: Date] = [:]
        var doneNewest: [String: Date] = [:], doneOldest: [String: Date] = [:]
        var keys: [String: String] = [:]     // item id -> group key
        var titles: [String: String] = [:]   // group key -> display title
        for item in items {
            let k = groupKey(item)
            keys[item.id] = k
            if titles[k] == nil { titles[k] = groupTitle(item) }
            if item.state == .done {
                doneNewest[k] = max(doneNewest[k] ?? .distantPast, item.created)
                doneOldest[k] = min(doneOldest[k] ?? .distantFuture, item.created)
            } else {
                liveNewest[k] = max(liveNewest[k] ?? .distantPast, item.created)
                liveOldest[k] = min(liveOldest[k] ?? .distantFuture, item.created)
            }
        }
        let boost = groupBoost
        var sorted = items
        // every branch tie-breaks, so this is a total order (sort() isn't stable)
        sorted.sort { a, b in
            let ad = a.state == .done, bd = b.state == .done
            if ad != bd { return bd }                       // live before played
            let ak = keys[a.id] ?? "", bk = keys[b.id] ?? ""
            if gb != .none, ak != bk {
                // boost and the "current group finishes its run" pin apply to
                // the live section only — the played list is a history, not a queue
                if !ad {
                    let aBoost = boost[ak], bBoost = boost[bk]
                    if (aBoost != nil) != (bBoost != nil) { return aBoost != nil }
                    if let x = aBoost, let y = bBoost, x != y { return x > y }
                    let aCur = ak == curKey, bCur = bk == curKey
                    if aCur != bCur { return aCur }
                }
                // groups follow the same direction as the replies: newest
                // first compares each group's newest reply, oldest first
                // compares each group's oldest, so the whole list reads one way
                if ro == .newest {
                    let aA = (ad ? doneNewest[ak] : liveNewest[ak]) ?? .distantPast
                    let bA = (ad ? doneNewest[bk] : liveNewest[bk]) ?? .distantPast
                    if aA != bA { return aA > bA }
                } else {
                    let aA = (ad ? doneOldest[ak] : liveOldest[ak]) ?? .distantFuture
                    let bA = (ad ? doneOldest[bk] : liveOldest[bk]) ?? .distantFuture
                    if aA != bA { return aA < bA }
                }
                return ak < bk
            }
            if a.created != b.created {
                return ro == .oldest ? a.created < b.created : a.created > b.created
            }
            return ro == .oldest ? a.id < b.id : a.id > b.id
        }
        guard sorted.map(\.id) != items.map(\.id) else { return }   // no needless publish
        items = sorted
    }

    // Ordering intent only — like remove(), this never starts audio.
    func playGroupNext(_ key: String) {
        groupBoost[key] = Date()
        resort()
        dlog("group \(key) boosted to play next")
    }

    func removeQueued(groupKey key: String, byHand: Bool = false) {
        let victims = items.filter { groupKey($0) == key && $0.state == .queued }
        guard !victims.isEmpty else { return }
        dlog("removing \(victims.count) queued item(s) from group \(key)")
        // a speaking reply is never touched
        if byHand { removeByHand(victims, "Remove Session") } else { for item in victims { remove(item) } }
    }

    // The phone's "Clear" on Up next: exactly the replies it showed, so one
    // that arrived after the tap stays. Played and speaking replies are kept.
    func removeQueued(ids: Set<String>) {
        let victims = items.filter { ids.contains($0.id) && $0.state == .queued && $0.id != currentID }
        guard !victims.isEmpty else { return }
        dlog("removing \(victims.count) queued item(s) (cleared on the phone)")
        for item in victims { remove(item) }
    }

    // "2 of 6" — where this reply sits in its group's unplayed run. Meaningless
    // when nothing is grouped, so it reports nothing there.
    func runPosition(of item: SpeechItem) -> (index: Int, count: Int)? {
        guard groupBy != .none else { return nil }
        let key = groupKey(item)
        let run = items.filter { groupKey($0) == key && $0.state != .done }
                       .sorted { $0.created == $1.created ? $0.id < $1.id : $0.created < $1.created }
        guard run.count > 1, let i = run.firstIndex(where: { $0.id == item.id }) else { return nil }
        return (i + 1, run.count)
    }

    private let rateSteps: [Double] = [1.0, 1.25, 1.5, 2.0, 0.8]
    // the speed chooser's list, slowest first (Adam, 12/3: "a little chooser that pops up.
    // So you can pick the one you want ... without having to cycle through the other speeds")
    static let speeds: [Double] = [0.8, 1.0, 1.25, 1.5, 2.0]
    func setRate(_ r: Double) { if Deck.speeds.contains(r) { rate = r } }

    func cycleRate() {
        let i = rateSteps.firstIndex(of: rate) ?? 0
        rate = rateSteps[(i + 1) % rateSteps.count]
    }

    // `keep`: park the files in undoDir instead of deleting them, so ⌘Z can
    // bring the reply back. Only the user's own clicks keep; a session ending
    // and the phone's removals delete for real.
    func remove(_ item: SpeechItem, keep: Bool = false) {
        let wasCurrentlyPlaying = item.id == currentID && isPlaying
        if item.id == currentID {
            stopPlayer()
            currentID = nil
            progress = 0
            duration = 0
        }
        items.removeAll { $0.id == item.id }
        history.removeAll { $0 == item.id }
        let fm = FileManager.default
        if keep { try? fm.createDirectory(at: undoDir, withIntermediateDirectories: true) }
        for ext in ["m4a", "json", "done"] {
            let file = queueDir.appendingPathComponent(item.id + "." + ext)
            if keep {
                let parked = undoDir.appendingPathComponent(item.id + "." + ext)
                try? fm.removeItem(at: parked)
                try? fm.moveItem(at: file, to: parked)
            } else {
                try? fm.removeItem(at: file)
            }
        }
        // only removing the reply that was speaking advances the queue —
        // deleting an old played row must never start playback
        if wasCurrentlyPlaying { maybeAutoplay() }
    }

    // MARK: - Undo (Adam, 2026-11-22: "hit Command Z for undo")
    //
    // Every removal the user clicks on the Mac (a row's X, a session's X,
    // Clear played, Delete all) is one undo step; ⌘Z puts those replies back
    // and ⇧⌘Z removes them again. The removed files wait in queue/.undo
    // (hidden, so rescan never reads them as arrivals); they are wiped at
    // launch, and the hook's 2-day sweep reaches them too. Undo never starts
    // playback: the replies come back to their places in the list, played
    // ones still played, and the one that was speaking comes back unplayed.
    let undoer: UndoManager = {
        let u = UndoManager()
        u.levelsOfUndo = 50
        // Each removal is its own step, whatever the run loop does: grouped by
        // event, two removals with no event between them came back on one ⌘Z.
        u.groupsByEvent = false
        return u
    }()

    private func undoStep(_ what: String, _ f: @escaping (Deck) -> Void) {
        undoer.beginUndoGrouping()
        undoer.registerUndo(withTarget: self, handler: f)
        undoer.setActionName(what)
        undoer.endUndoGrouping()
    }

    // Replies removed by hand (a row's X, Clear played, Delete all, here or
    // from the phone), newest last: the iPhone keeps 7 days of replies of its
    // own and drops these too, so a removal on one device is a removal on
    // both. A session ending or the 2-day sweep is not a removal by hand, and
    // the phone keeps those. Undo takes them off the list again.
    @Published private(set) var removedByHand: [String] = []

    func removeByHand(_ victims: [SpeechItem], _ what: String) {
        guard !victims.isEmpty else { return }
        removedByHand = Array((removedByHand + victims.map(\.id)).suffix(500))
        for item in victims { remove(item, keep: true) }
        undoStep(what) { $0.putBack(victims, what) }
        let n = victims.count
        flashHint("\(n == 1 ? "1 reply" : "\(n) replies") removed · ⌘Z brings \(n == 1 ? "it" : "them") back")
    }

    private func putBack(_ saved: [SpeechItem], _ what: String) {
        let fm = FileManager.default
        var back: [SpeechItem] = []
        for var item in saved where !items.contains(where: { $0.id == item.id }) {
            for ext in ["m4a", "json", "done"] {
                let parked = undoDir.appendingPathComponent(item.id + "." + ext)
                guard fm.fileExists(atPath: parked.path) else { continue }
                try? fm.moveItem(at: parked, to: queueDir.appendingPathComponent(item.id + "." + ext))
            }
            // swept meanwhile (the 2-day sweep): nothing to play, leave it gone
            guard fm.fileExists(atPath: item.audioURL.path) else { continue }
            if item.state == .playing { item.state = .queued }
            back.append(item)
        }
        let backIDs = Set(back.map(\.id))
        removedByHand.removeAll { backIDs.contains($0) }
        undoStep(what) { $0.removeByHand(back, what) }
        guard !back.isEmpty else { return }
        items.append(contentsOf: back)
        resort()
        dlog("undo: \(back.count) item(s) back (\(what))")
        let n = back.count
        flashHint("\(n == 1 ? "1 reply" : "\(n) replies") back")
    }

    func undo() { if undoer.canUndo { undoer.undo() } }
    func redo() { if undoer.canRedo { undoer.redo() } }

    // A short-lived line where the hover hints go (the row above the list).
    private var hintGen = 0
    func flashHint(_ text: String) {
        hint = text
        hintGen += 1
        let gen = hintGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.hintGen == gen, self.hint == text else { return }
            self.hint = ""
        }
    }

    // At most 99 played replies (Adam, 12/3: "99 played replies is the limit"; replies
    // not heard yet are never capped). The oldest played go first, deleted like a
    // session ending: not by hand, so no undo and the phone does not read it as a
    // removal (it trims its own list the same way). The reply playing or last played
    // always stays.
    static let keepPlayed = 99
    func trimPlayed() {
        guard demoScene == nil else { return }
        let keep: Set<String> = Set([currentID, lastCurrentID].compactMap { $0 })
        let played = items.filter { $0.state == .done }.sorted { $0.created > $1.created }
        let victims = played.dropFirst(Deck.keepPlayed).filter { !keep.contains($0.id) }
        guard !victims.isEmpty else { return }
        dlog("over \(Deck.keepPlayed) played: trimming the oldest \(victims.count)")
        for item in victims { remove(item) }
    }

    func removeAll(sessionId: String) {
        // a session ending clears its already-played replies; queued ones
        // stay — they're content the user hasn't heard yet (muted/away),
        // and deleting them was how replies silently vanished
        let victims = items.filter { $0.sessionId == sessionId && $0.state == .done }
        guard !victims.isEmpty else { return }
        dlog("session \(sessionId) ended, clearing \(victims.count) played item(s)")
        for item in victims { remove(item) }
    }

    // The deck's ⋯ menu: every reply waiting counts as heard (the one playing
    // finishes as it is). Like markHeard, nothing starts or stops.
    func markAllHeard() {
        let ids = items.filter { $0.state == .queued }.map(\.id)
        guard !ids.isEmpty else { return }
        for id in ids { setState(id, .done) }
        resort()
        dlog("marked \(ids.count) reply(s) heard by hand")
    }

    // ⋯ ▸ Keep only the newest (Adam, 12/6: "add a keep the newest 'X' option
    // somewhere ... 30, 20, 10, 5 etc"): every older reply goes, heard or not,
    // as one ⌘Z step. The reply playing stays, however old.
    func keepNewest(_ n: Int) {
        let keep = Set(items.sorted { ($0.created, $0.id) > ($1.created, $1.id) }.prefix(n).map(\.id))
        let victims = items.filter { !keep.contains($0.id) && !($0.id == currentID && isPlaying) }
        dlog("keep the newest \(n): \(victims.count) reply(s) go")
        removeByHand(victims, "Keep the Newest \(n)")
    }

    func clearDone(byHand: Bool = false) {
        let victims = items.filter { $0.state == .done }
        if byHand { removeByHand(victims, "Clear Played") } else { for item in victims { remove(item) } }
    }

    func clearAll() {
        dlog("clear all (\(items.count) item(s))")
        stopPlayer()
        currentID = nil
        progress = 0
        duration = 0
        history.removeAll()
        removeByHand(Array(items), "Delete All")
    }

    // Re-speak the not-yet-played queue in a newly chosen voice. Warm daemon
    // ONLY — if it's down, items just keep their old audio (never a ~3s-per-item
    // cold render). Items keep their ids and queue slots; only the audio file is
    // swapped, atomically, so losing a race with play() merely means that one
    // reply speaks in the old voice.
    func reRenderQueued(voice: String) {
        let victims = items.filter { $0.state == .queued && $0.id != currentID && !$0.text.isEmpty }
        guard !victims.isEmpty else { return }
        dlog("re-rendering \(victims.count) queued item(s) in \(voice)")
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            for item in victims {
                let wav = queueDir.appendingPathComponent(".rerender-\(item.id).wav")
                let m4a = queueDir.appendingPathComponent(".rerender-\(item.id).m4a")
                defer { try? fm.removeItem(at: wav); try? fm.removeItem(at: m4a) }
                guard kokoroDaemonRender(text: item.text, voice: voice, out: wav),
                      convertWavToM4a(wav, out: m4a) else {
                    dlog("re-render failed for \(item.id) — keeping old audio")
                    continue
                }
                _ = try? fm.replaceItemAt(item.audioURL, withItemAt: m4a)
                dlog("re-rendered \(item.id) in \(voice)")
            }
        }
    }

    // Two Macs sharing one pair of AirPods: the headphones only move to this
    // Mac once it actually starts producing audio, and that handoff costs
    // roughly a second — which swallowed the opening words of every reply that
    // followed the other Mac (Adam, 2026-08-23). Waiting longer before playing
    // does not help, because nothing is asking for the route until we play.
    //
    // So when the deck has been silent long enough that the route has probably
    // moved away, playback is SCHEDULED a beat into the future rather than
    // started now: the audio device engages immediately and runs through the
    // gap, and the speech begins once the headphones are here to hear it.
    // Chained replies never pay the delay — the gap between them is ~2s, well
    // under the idle threshold.
    private var lastAudioAt: Date = .distantPast
    private let routeIdleThreshold: Double = 6

    // ~/.claude/speak-lead-in, seconds; 0 disables, clamped to 5
    private var leadInSeconds: Double {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/speak-lead-in").path
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8),
              let v = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return 1.2 }
        return min(max(0, v), 5)
    }

    private func startPlayer(_ p: AVAudioPlayer) {
        let idle = Date().timeIntervalSince(lastAudioAt)
        let lead = idle > routeIdleThreshold ? leadInSeconds : 0
        // a failed schedule must never mean silence — fall back to playing now
        if lead > 0, p.play(atTime: p.deviceCurrentTime + lead) {
            // lastAudioAt starts at distantPast: the first reply since launch
            // logs "first since launch" rather than a 63-billion-second gap.
            let silent = lastAudioAt == .distantPast ? "first since launch" : String(format: "silent %.0fs", idle)
            dlog(String(format: "lead-in %.2fs before audio (%@, route may have moved)", lead, silent))
        } else {
            p.play()
        }
        lastAudioAt = Date()
        lastProgressAt = Date()   // fresh start for the stall watchdog
        lastProgressValue = -1
        stallSuspectAt = nil
    }

    // Resume (or replay) the existing player for the current item — the shared
    // tail of "unpause" from toggleMute and togglePlay.
    private func resumeCurrent(_ p: AVAudioPlayer) {
        forgetPause()
        if let id = currentID { setState(id, .playing) }
        p.rate = Float(rate)
        startPlayer(p)
        isPlaying = true
        startMeter()
        holdIfMicOn()
    }

    private func stopPlayer() {
        stopMeter()
        player?.stop()
        player = nil
        isPlaying = false
    }

    private func setState(_ id: String, _ s: SpeechItem.State) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].state = s }
        let marker = queueDir.appendingPathComponent(id + ".done")
        if s == .done {
            FileManager.default.createFile(atPath: marker.path, contents: nil)
            DispatchQueue.main.async { [weak self] in self?.trimPlayed() }
        } else if s == .queued {
            try? FileManager.default.removeItem(at: marker)
        }
    }
}

// MARK: - MicWatch: is another app listening to the microphone?
//
// Core Audio lists every process that has audio running, and each says
// whether it is taking input (kAudioProcessPropertyIsRunningInput, macOS 14
// and later). MacWhisper holds the mic only while it records (watched on the
// Pro, 11/22: on while Adam dictated, off within 2 s of stopping), so "some
// other app is taking input" is the dictation signal; it covers Claude Code's
// own voice input, Apple's dictation and calls too. Reading the flag needs no
// microphone permission.
//
// Polled, not only listened to. The first version trusted listeners on the
// process list and on each process's input flag; they caught MacWhisper in
// one run and missed every dictation after the next relaunch (11/22, deck.log
// silent while Adam tested twice): the input flag changes without a callback
// when the process's audio object already exists. So the flags are read twice
// a second while a reply speaks or waits for the mic, and every two seconds
// otherwise. The listeners stay as a faster path when they do fire.
//
// Never on the main thread (12/7). Each flag is a round trip to coreaudiod,
// one per process with audio (51 on the Pro), and with coreaudiod busy a scan
// took 326 ms on average and up to 1.6 s of waiting (0.4 ms of CPU, as noted
// in November, but the wait is what counts). It ran on the main thread four
// times a second while a reply played, and once more on every press of play
// and every start: the deck froze for most of each second, worse as the day
// went on and more apps held audio (Adam, 12/7: "so painfully slow now ...
// even slow and laggy when I start using it, but especially when I've been
// using it for a long time"). Scans now run one at a time on their own queue;
// the deck acts on the newest answer, and a press of play made just before
// the answer comes still wins, as before.
final class MicWatch {
    static let shared = MicWatch()
    private(set) var busy = false
    private let me = getpid()
    private var timer: Timer?
    private init() {}
    // Takes input for a moment whenever this app claims Now Playing, so it
    // paused every reply the instant it started (caught by the pause-relaunch
    // test, 11/22; it is also the blip seen while watching MacWhisper).
    // corespeechd is Apple's speech service (Siri, Apple dictation). It took
    // the mic for 12 minutes on 11/23 with nobody dictating, and every reply
    // waited (Adam picked "A": ignore it, at the cost of Apple dictation).
    private static let ignored: Set<String> = ["com.apple.MediaRemoteUIService", "MediaRemoteUIService", "corespeechd"]
    private var started = false
    private let queue = DispatchQueue(label: "SpeakySpeak.micwatch", qos: .userInitiated)
    private var scanning = false               // main thread only, as is all below
    private var lastScan = Date.distantPast    // when the last scan started
    private var lastAnswer = Date.distantPast  // when the last answer came
    private var again = false                  // a scan was asked for while one ran
    private var nextSeq = 0                    // each scan's number, in order
    private var waiters: [() -> Void] = []     // called with the next answer
    private var watchedOnQueue: Set<AudioObjectID> = []   // the queue only

    private static func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    func start() {
        started = true
        var a = Self.addr(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue) { [weak self] _, _ in
            self?.refreshOnQueue()
        }
        queue.async { [weak self] in self?.refreshOnQueue() }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            let d = Deck.shared
            let every: TimeInterval = d.isPlaying || self.busy ? 0.5 : 2
            if Date().timeIntervalSince(self.lastScan) >= every { self.scan() }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // test seam (tests/run-mic-test.sh): the file appearing is a press of play
        if let f = ProcessInfo.processInfo.environment["SPEAKYSPEAK_TEST_PRESS"] {
            let press = Timer(timeInterval: 0.1, repeats: true) { _ in
                guard (try? FileManager.default.removeItem(atPath: f)) != nil else { return }
                dlog("test: play pressed")
                Deck.shared.togglePlay()
            }
            RunLoop.main.add(press, forMode: .common)
        }
    }

    /// Read the flags again (something is about to sound). Never waits: the
    /// answer reaches the deck on the main thread when the scan is done. The
    /// number is that of the first scan to start from now on, whose answer
    /// says how the mic was at this moment.
    @discardableResult
    func checkNow() -> Int {
        let seq = nextSeq
        guard started else { return seq }
        if scanning { again = true } else { scan() }
        return seq
    }

    /// `then` once the flags are fresh: at once if an answer came in the last
    /// half second (twice a second while a reply plays), else after the next.
    func fresh(_ then: @escaping () -> Void) {
        guard started, Date().timeIntervalSince(lastAnswer) > 0.5 else { then(); return }
        waiters.append(then)
        checkNow()
    }

    // one scan at a time, off the main thread; its answer applied on main
    private func scan() {
        guard !scanning else { again = true; return }
        scanning = true
        lastScan = Date()
        let seq = nextSeq
        nextSeq += 1
        queue.async { [weak self] in
            guard let self else { return }
            let found = self.listeners()
            DispatchQueue.main.async {
                self.scanning = false
                self.lastAnswer = Date()
                self.apply(found, seq: seq)
                let w = self.waiters
                self.waiters = []
                w.forEach { $0() }
                if self.again { self.again = false; self.scan() }
            }
        }
    }

    private func processes() -> [AudioObjectID] {
        var a = Self.addr(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    // on the queue: a listener on each new process's input flag, then a scan
    private func refreshOnQueue() {
        let procs = Set(processes())
        for p in procs.subtracting(watchedOnQueue) {
            var a = Self.addr(kAudioProcessPropertyIsRunningInput)
            if AudioObjectAddPropertyListenerBlock(p, &a, queue, { [weak self] _, _ in
                DispatchQueue.main.async { self?.scan() }
            }) == noErr {
                watchedOnQueue.insert(p)
            }
        }
        watchedOnQueue.formIntersection(procs)   // a gone process took its listener with it
        DispatchQueue.main.async { [weak self] in self?.scan() }
    }

    // What a person would call it. Claude Code's own voice input runs as
    // ~/.local/share/claude/versions/2.1.330, so the bare executable name read
    // "2.1.330 is using the microphone"; a browser's mic belongs to a
    // "Google Chrome Helper".
    static func displayName(app: String?, path: String) -> String {
        if path.contains("/claude/versions/") { return "Claude Code" }
        let exe = (path as NSString).lastPathComponent
        if exe == "replayd" { return "a screen recording" }   // macOS's recorder, whichever app asked it
        let n = app ?? (exe == "claude" ? "Claude Code" : exe)
        if let r = n.range(of: " Helper"), r.lowerBound > n.startIndex { return String(n[..<r.lowerBound]) }
        return n.isEmpty ? "another app" : n
    }

    // who, other than this app, is taking input right now
    private func listeners() -> [(id: String, name: String)] {
        var who: [(id: String, name: String)] = []
        // test seam (tests/run-mic-test.sh): the file's presence is a mic in
        // use, and the real microphone is not read at all, so a recording on
        // the Mac can't fail a test (it failed the 1.2.30 gate, 11/24)
        if let f = ProcessInfo.processInfo.environment["SPEAKYSPEAK_TEST_MIC"] {
            guard let held = try? String(contentsOfFile: f, encoding: .utf8) else { return [] }
            // a path inside the file stands for the program holding the mic
            let path = held.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.isEmpty { who.append(("test-mic", "test-mic")) }
            else if !Self.ignored.contains((path as NSString).lastPathComponent) {
                who.append((path, Self.displayName(app: nil, path: path)))
            }
            return who
        }
        // the cheap gate first (12/8): with no input device running anywhere,
        // nobody has the mic, and the 51 round trips below are skipped. They
        // ran twice a second while a reply played and kept coreaudiod at about
        // 60% of a core (Adam, 12/8: "it slows down the whole computer"). A
        // device that also plays (AirPods, a display's speakers) can be
        // running for its output alone; then the full scan runs, as before.
        guard anyInputRunning() else { return who }
        for p in processes() {
            var input: UInt32 = 0, pid: pid_t = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var a = Self.addr(kAudioProcessPropertyIsRunningInput)
            guard AudioObjectGetPropertyData(p, &a, 0, nil, &size, &input) == noErr, input != 0 else { continue }
            size = UInt32(MemoryLayout<pid_t>.size)
            a = Self.addr(kAudioProcessPropertyPID)
            _ = AudioObjectGetPropertyData(p, &a, 0, nil, &size, &pid)
            guard pid != me else { continue }
            let app = NSRunningApplication(processIdentifier: pid)
            var path = [CChar](repeating: 0, count: 4096)
            let full = proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? String(cString: path) : ""
            let exe = (full as NSString).lastPathComponent
            guard !Self.ignored.contains(app?.bundleIdentifier ?? ""), !Self.ignored.contains(exe) else { continue }
            let id = app?.bundleIdentifier ?? (exe.isEmpty ? "pid \(pid)" : "\(exe) (pid \(pid))")
            let name = Self.displayName(app: app?.localizedName, path: full)
            if !who.contains(where: { $0.name == name }) { who.append((id, name)) }
        }
        return who
    }

    // the input devices, read again when the device list changes (the queue only)
    private var inputDevices: [AudioObjectID]?
    private var devicesListened = false

    private func anyInputRunning() -> Bool {
        if !devicesListened {
            devicesListened = true
            var a = Self.addr(kAudioHardwarePropertyDevices)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue) { [weak self] _, _ in
                self?.inputDevices = nil
            }
        }
        if inputDevices == nil {
            var a = Self.addr(kAudioHardwarePropertyDevices)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr, size > 0
            else { return true }   // can't tell: scan
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr
            else { return true }
            inputDevices = ids.filter { d in
                var s = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                                   mElement: kAudioObjectPropertyElementMain)
                var n: UInt32 = 0
                return AudioObjectGetPropertyDataSize(d, &s, 0, nil, &n) == noErr && n > 0
            }
        }
        for d in inputDevices ?? [] {
            var on: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var a = Self.addr(kAudioDevicePropertyDeviceIsRunningSomewhere)
            if AudioObjectGetPropertyData(d, &a, 0, nil, &size, &on) != noErr || on != 0 { return true }
        }
        return false
    }

    private func apply(_ found: [(id: String, name: String)], seq: Int) {
        let on = !found.isEmpty
        Deck.shared.micHoldersChanged(found.map { $0.name })
        guard on != busy else { return }
        busy = on
        dlog(on ? "microphone on: \(found.map { $0.id }.joined(separator: ", "))" : "microphone off")
        if SettingsStore.shared.pauseForMic || !on { Deck.shared.micChanged(on, scan: seq) }
    }
}

// MARK: - Now Playing / remote controls (AirPods stem clicks, media keys)
//
// Publishes the current reply to MPNowPlayingInfoCenter and handles
// MPRemoteCommandCenter commands, which is how headphone controls route on
// macOS: single stem click = play/pause, double = next reply, triple =
// previous reply. The deck only claims Now Playing while a reply is speaking,
// paused mid-reply, or more are queued — when idle it releases the claim
// (clears the info + .stopped) so the clicks go back to Music/Spotify/etc.
// skipForward/Backward stay disabled: if they're enabled, macOS prefers them
// over next/previousTrack and double/triple clicks turn into ±15s hops.
final class NowPlayingBridge {
    static let shared = NowPlayingBridge()
    private init() {}

    func setup() {
        let c = MPRemoteCommandCenter.shared()
        c.togglePlayPauseCommand.addTarget { _ in
            dlog("remote: toggle play/pause")
            Deck.shared.togglePlay()
            return .success
        }
        c.playCommand.addTarget { _ in
            if !Deck.shared.isPlaying { dlog("remote: play"); Deck.shared.togglePlay() }
            return .success
        }
        c.pauseCommand.addTarget { _ in
            if Deck.shared.isPlaying { dlog("remote: pause"); Deck.shared.togglePlay() }
            return .success
        }
        c.nextTrackCommand.addTarget { _ in
            dlog("remote: next reply")
            Deck.shared.playNext()
            return .success
        }
        c.previousTrackCommand.addTarget { _ in
            dlog("remote: previous reply")
            Deck.shared.backTrack()
            return .success
        }
        // Control Center's scrubber
        c.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Deck.shared.seek(to: e.positionTime)
            return .success
        }
        c.skipForwardCommand.isEnabled = false
        c.skipBackwardCommand.isEnabled = false
        update()
    }

    // Discrete-state updates only (play/pause/seek/rate/track change) — the
    // system extrapolates elapsed time from elapsed + rate, so no per-tick calls.
    func update() {
        let d = Deck.shared
        let center = MPNowPlayingInfoCenter.default()
        // hasQueued keeps the claim alive across the chime gap between
        // replies, so a stem click there doesn't fall through to Music
        guard let cur = d.current, d.isPlaying || d.isPausedMidItem || d.hasQueued else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        center.nowPlayingInfo = [
            MPMediaItemPropertyTitle: cur.title,
            MPMediaItemPropertyArtist: "Claude · SpeakySpeak",
            MPMediaItemPropertyPlaybackDuration: d.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: d.progress,
            MPNowPlayingInfoPropertyPlaybackRate: d.isPlaying ? d.rate : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: d.rate,
        ]
        center.playbackState = d.isPlaying ? .playing : .paused
    }
}

// MARK: - Peer gate (two Macs, one pair of AirPods)
//
// When two machines both run SpeakySpeak and the user wears one pair of
// AirPods, macOS automatic switching yanks the AirPods to whichever Mac just
// started playing — simultaneous replies turn into a tug-of-war. The gate
// makes automatic starts polite: before AUTOplaying, a deck asks the peer
// deck (over Tailscale) whether it's speaking, and if so holds and re-polls
// until the peer goes quiet. Manual plays never wait — user intent wins.
//
// Wire-up: ~/.claude/speak-peer holds the peer Mac's IP (Tailscale IP; no
// file = no gating). Each deck also listens on TCP 48765 and answers any
// connection with "playing\n" or "idle\n", then hangs up. Every check FAILS
// OPEN — peer off, unreachable, or slow (>1.2s) counts as idle, so a solo or
// offline machine never silences its own deck. "playing" means sound is
// actually moving (Deck.audioFlowing), not the flag: a peer frozen mid-reply
// by lid-close sleep answered "playing" for 70 minutes on 2026-09-05.
//
// The listener never sits on the Wi-Fi. With no peer it binds 127.0.0.1;
// with one it binds the local address the kernel routes to the peer (the
// Tailscale one) and answers only the peer and loopback. Until 2026-10-01 it
// bound every interface, so anyone on the same Wi-Fi could ask. Rechecked
// every 30 s, since Tailscale comes and goes and the dotfile can change.
final class PeerGate {
    static let shared = PeerGate()
    private let port: NWEndpoint.Port = 48765
    private let peerPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/speak-peer").path
    private static let loopback = Data([127, 0, 0, 1])
    private var listener: NWListener?
    private var boundAddress = Data()   // raw IP the listener is on now
    private var peerAddress: Data?      // raw IP of the peer, the only remote let in
    private var timer: Timer?
    private init() {}

    // re-read per check so editing the dotfile needs no app restart
    private var peerHost: String? {
        guard let s = try? String(contentsOfFile: peerPath, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    func start() {
        reconcile()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.reconcile()
        }
    }

    // The route lookup runs off main (a hostname in speak-peer means DNS);
    // the rebind happens on main with everything else.
    private func reconcile() {
        let host = peerHost
        DispatchQueue.global(qos: .utility).async {
            let route = host.flatMap(Self.route(to:))
            DispatchQueue.main.async { self.bind(route) }
        }
    }

    private func bind(_ route: (local: Data, peer: Data)?) {
        peerAddress = route?.peer
        let want = route?.local ?? Self.loopback
        if listener != nil && want == boundAddress { return }
        listener?.cancel(); listener = nil
        let host: NWEndpoint.Host = want.count == 4
            ? .ipv4(IPv4Address(want)!) : .ipv6(IPv6Address(want)!)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: host, port: port)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else {
            dlog("peer gate: listener failed to start on \(host)"); return
        }
        // everything runs on main so reading Deck state is race-free; the
        // exchange is a handful of bytes, nothing here blocks
        l.newConnectionHandler = { [weak self] conn in
            guard let self, self.allowed(conn.endpoint) else { conn.cancel(); return }
            conn.start(queue: .main)
            let state = (self.busyAnswer() ? "playing" : "idle") + "\n"
            conn.send(content: state.data(using: .utf8),
                      completion: .contentProcessed { _ in conn.cancel() })
        }
        // a vanished address (Tailscale quit) fails the listener; the next
        // reconcile starts a fresh one
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard case .failed(let err) = state, let self, let l, self.listener === l else { return }
            dlog("peer gate: listener on \(host) failed: \(err)")
            self.listener = nil
        }
        listener = l
        boundAddress = want
        l.start(queue: .main)
        dlog("peer gate: listening on \(host):\(port), peer \(peerHost ?? "none configured")")
    }

    // What we tell the peer. Sound moving is "playing". So is the moment we
    // are ourselves asking to start, if we win the tie: a question from the
    // peer means it wants to start too, and before 1.2.24 both decks then
    // heard "idle" and both spoke. The lower Tailscale address wins, so the
    // two Macs always agree on who goes first; the other holds and re-asks.
    private func busyAnswer() -> Bool {
        let deck = Deck.shared
        if deck.audioFlowing { return true }
        guard deck.claiming, let peer = peerAddress else { return false }
        let wins = boundAddress.lexicographicallyPrecedes(peer)
        dlog("peer gate: both decks starting at once, \(wins ? "this one goes first" : "the peer goes first")")
        return wins
    }

    private func allowed(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback || a.rawValue == peerAddress
        case .ipv6(let a): return a.isLoopback || a.rawValue == peerAddress
        default: return false
        }
    }

    // The local address the kernel would use to reach `host`, and the peer's
    // own raw IP. Connecting a UDP socket sends nothing; it only picks a
    // route. nil when the peer doesn't resolve or has no route, and when a
    // Tailscale peer's route leaves Tailscale: with Tailscale off, 100.x goes
    // out the default route and we would land back on the Wi-Fi.
    static func route(to host: String) -> (local: Data, peer: Data)? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        // An IPv4 address asks for IPv4 only: on an IPv6-only network
        // getaddrinfo otherwise makes up a NAT64 address for it (64:ff9b::…),
        // which is not Tailscale, so the check below let it through and the
        // phone link listened on the public IPv6 address (10/20, 3:01 am).
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { hints.ai_family = AF_INET }
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "48765", &hints, &res) == 0, let ai = res?.pointee else { return nil }
        defer { freeaddrinfo(res) }
        let fd = socket(ai.ai_family, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard connect(fd, ai.ai_addr, ai.ai_addrlen) == 0 else { return nil }
        var local = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let got = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard got == 0,
              let peer = rawIP(ai.ai_addr),
              let mine = withUnsafePointer(to: &local, {
                  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { rawIP($0) } })
        else { return nil }
        if isTailscale(peer) && !isTailscale(mine) { return nil }
        return (mine, peer)
    }

    private static func rawIP(_ sa: UnsafePointer<sockaddr>) -> Data? {
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) } }
        case AF_INET6:
            return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) } }
        default: return nil
        }
    }

    // 100.64.0.0/10 and fd7a:115c:a1e0::/48
    private static func isTailscale(_ ip: Data) -> Bool {
        let b = [UInt8](ip)
        if b.count == 4 { return b[0] == 100 && b[1] & 0xC0 == 64 }
        return b.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
    }

    // Is the peer deck speaking right now? Completion always fires, on main.
    // The wait is 1.2 s, not the 0.5 s it was until 1.2.24: when Tailscale
    // has no direct path the Macs talk through a relay (the Air and the Pro
    // went through "nyc" on 2026-10-07), a first connection there can take
    // most of a second, and a check that gives up early answers "idle" and
    // both Macs speak at once.
    private var lastOutcome = ""
    // An ask already on its way: a second one joins it instead of starting
    // its own (the deck asks at the start of the breath between replies, and
    // again as the breath ends)
    private var waiting: [(Bool) -> Void]?
    // when the peer last failed to answer at all: asked again within a few
    // seconds, that answer stands (an asleep or offline Mac does not wake up
    // between two replies; a Mac that answers is always asked afresh)
    private var silentAt: Date?

    /// Ask afresh now, for an ask that is coming: it joins this one, or uses
    /// what this one found.
    func ask() { peerBusy(fresh: true) { _ in } }

    func peerBusy(fresh: Bool = false, _ completion: @escaping (Bool) -> Void) {
        guard let host = peerHost else { completion(false); return }
        // silent a minute ago: still taken as silent, while a fresh ask (made at
        // the start of every breath between replies) keeps that up to date. A
        // Mac that is off or away never answers, and waiting out its 1.2 s on
        // every reply was the gap Adam saw (12/6). A peer that comes back is
        // heard from again on the next breath; until then it holds itself
        // whenever this Mac is speaking, since it asks this one too.
        if !fresh, let t = silentAt, Date().timeIntervalSince(t) < 60 { completion(false); return }
        if waiting != nil { waiting!.append(completion); return }
        waiting = [completion]
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let asked = Date()
        var finished = false   // main-queue only — connection + timeout both land there
        func finish(_ busy: Bool, _ outcome: String, answered: Bool = true) {
            guard !finished else { return }
            finished = true
            conn.cancel()
            silentAt = answered ? nil : Date()
            // one line whenever the answer changes kind, so an overlap can be
            // traced to an unreachable peer instead of leaving no trace
            if outcome != lastOutcome {
                lastOutcome = outcome
                dlog(String(format: "peer check: %@ (%.0f ms)", outcome, Date().timeIntervalSince(asked) * 1000))
            }
            let all = waiting ?? []
            waiting = nil
            all.forEach { $0(busy) }
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16) { data, _, _, error in
            let s = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if s.hasPrefix("playing") { finish(true, "peer speaking") }
            else if s.hasPrefix("idle") { finish(false, "peer quiet") }
            else { finish(false, "peer unreachable\(error.map { ", \($0)" } ?? ""), speaking anyway", answered: false) }
        }
        conn.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            finish(false, "peer did not answer in time, speaking anyway", answered: false)
        }
    }
}

// MARK: - The link key (same Wi-Fi, 12/6)
//
// One per Mac, made once: an id the Mac announces on the network (not
// secret) and a 32-byte key that signs every same Wi-Fi request (secret: kept
// only in this file, mode 600, and in the user's private iCloud for their own
// devices; never logged). Delete the file and relaunch for a new key; each
// device fetches the new one from iCloud when the old one is refused.
struct LanSecret {
    let id: String
    let key: Data

    static var url: URL {
        // a demo copy keeps its own under its speech root, never the live one's
        if demoScene != nil { return URL(fileURLWithPath: speechRoot + "/lan-link.json") }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeakySpeak/lan-link.json")
    }

    static func loadOrMake() -> LanSecret? {
        if let d = try? Data(contentsOf: url),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: String],
           let id = o["id"], let k = o["key"], let key = Data(hexString: k), key.count == 32 {
            return LanSecret(id: id, key: key)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let s = LanSecret(id: UUID().uuidString.lowercased(), key: Data(bytes))
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let body = try? JSONSerialization.data(withJSONObject: ["id": s.id, "key": s.hex]),
              fm.createFile(atPath: url.path, contents: body, attributes: [.posixPermissions: 0o600]) else {
            dlog("phone link: could not keep the same Wi-Fi key"); return nil
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        dlog("phone link: made a new same Wi-Fi key (id \(s.id))")
        return s
    }

    var hex: String { key.map { String(format: "%02x", $0) }.joined() }

    func sign(_ message: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in x.indices { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}

extension Data {
    init?(hexString s: String) {
        let c = Array(s.utf8)
        guard c.count % 2 == 0 else { return nil }
        var out = Data(capacity: c.count / 2)
        var i = 0
        while i < c.count {
            guard let b = UInt8(String(decoding: c[i..<i + 2], as: UTF8.self), radix: 16) else { return nil }
            out.append(b); i += 2
        }
        self = out
    }
}

// MARK: - Phone link (the iPhone app, over Tailscale)
//
// The SpeakySpeak iPhone app (phone/ in this repo; not public, Adam's own for
// now, 2026-10-19) is a remote for this deck and, with "Play on iPhone", the
// speaker itself: the Mac goes quiet but keeps queueing (Deck.onPhone), and the
// phone downloads each reply and plays it with the screen locked.
//
// Wire-up: ~/.claude/speak-phone holds the phone's Tailscale IP. No file means
// no listener and nothing else changes. Like PeerGate, it binds only the local
// address that routes to the phone (the Tailscale one, never the Wi-Fi),
// rechecks every 30 s, and answers only the phone, loopback and this Mac's own
// address. Plain HTTP/1.1, one request per connection, so a dropped cell
// signal costs one request and nothing else:
//   GET  /state            the deck as JSON (items in play order)
//   GET  /state?rev=N      the same, but if N is still current it waits up to
//                          25 s for a change: the phone's live feed (long poll)
//   GET  /audio/<id>       one reply's m4a
//   POST /cmd {"op":...}   a deck action; answers with the new state
//
// Keeping the two in step (12/4): /state carries `at`, this Mac's clock when
// the place was read, so the phone runs the place forward from then, not from
// when the answer reached it; and the deck's place is watched four times a
// second, so a jump the deck's own changes never announce (a seek, back 10, a
// click on a passage, the scrubber, Control Center, a stall) answers the
// phone's waiting poll at once instead of up to 25 s later.
//
// Same Wi-Fi (12/6, Adam: "Same Wi-Fi, found by name ... the way AirPlay
// does, with no address to set up"): a second listener on any free port,
// every interface, announced with Bonjour as _speakyspeak._tcp under this
// Mac's name, with this Mac's link id in its TXT record. The iPhone and iPad
// find it by name and use the same requests as above. Anyone on the network
// can reach that port, so every request there must be signed with this Mac's
// link key (LanSecret): X-Speaky-Time and X-Speaky-Auth, an HMAC of the
// request line and the time, so the key itself never crosses the Wi-Fi. The
// key reaches the user's own devices through their private iCloud (a "Link"
// record, CloudSync). It runs only in a build that has iCloud (the team's
// signed build), since without iCloud no device could ever learn the key.
// The Tailscale listener and its address check above are unchanged. Over the
// Wi-Fi it also passes the phone's Reply requests (/talk/...) on to the reply
// helper on this Mac, which otherwise answers only Tailscale.
final class PhoneLink {
    static let shared = PhoneLink()
    static let serviceType = "_speakyspeak._tcp"
    private let port: NWEndpoint.Port = 48766
    private let phonePath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/speak-phone").path
    private var listener: NWListener?
    private var lanListener: NWListener?
    private var lan: LanSecret?
    private var boundAddress = Data()
    private var phoneAddress: Data?
    private var phonePeers = Set<Data>()   // every device in ~/.claude/speak-phone with a route (12/5)
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()
    private var macName = "Mac"

    // Every deck change bumps rev; a long poll holding an older rev is answered
    // at once, one holding the current rev waits for the next bump.
    private var rev = 1
    private var bumpPending = false
    private var waiting: [Int: NWConnection] = [:]
    private var nextWaitID = 0
    // the place the phone was last told, to notice when the deck's place leaves it
    private var told: (id: String?, playing: Bool, position: Double, rate: Double, at: Date)?
    private var watch: Timer?
    private var lastWatchBump = Date.distantPast

    // when the phone last asked anything: the deck's "Playing on iPhone" line
    // says how long ago, so a phone that died on the walk is visible at home
    private(set) var lastSeen: Date?
    // the device that sent the last command (12/7): where the Mac's own "play on
    // the iPhone" sends the sound when no device has had it yet
    private(set) var lastDevice: (id: String, name: String)?

    private init() {}

    // One address per line: the iPhone, and since 12/5 an iPad too (each
    // device that may follow this Mac)
    private var phoneHosts: [String] {
        guard let s = try? String(contentsOfFile: phonePath, encoding: .utf8) else { return [] }
        return s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    private var phoneHost: String? { phoneHosts.isEmpty ? nil : phoneHosts.joined(separator: ", ") }

    /// tailscale: the listener for the devices in ~/.claude/speak-phone.
    /// local: the same Wi-Fi listener, announced by name (needs `lan`, the key).
    func start(tailscale: Bool = true, local: LanSecret? = nil) {
        Deck.shared.objectWillChange
            .sink { [weak self] _ in self?.scheduleBump() }
            .store(in: &bag)
        // a setting changed on the Mac reaches the phone at once too
        SettingsStore.shared.objectWillChange
            .sink { [weak self] _ in self?.scheduleBump() }
            .store(in: &bag)
        // and the Claude usage the phone's strip shows (12/8)
        ClaudeWatch.shared.objectWillChange
            .sink { [weak self] _ in self?.scheduleBump() }
            .store(in: &bag)
        lan = local
        // Host.current() can wait on name lookups; never on main
        DispatchQueue.global(qos: .utility).async {
            let name = Host.current().localizedName ?? "Mac"
            DispatchQueue.main.async {
                self.macName = name
                if self.lan != nil { self.startLocal() }
            }
        }
        if tailscale {
            reconcile()
            timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                self?.reconcile()
            }
        }
        watch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.watchPlace()
        }
    }

    // MARK: Same Wi-Fi

    private func startLocal() {
        guard lan != nil, lanListener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else {
            dlog("phone link: same Wi-Fi listener failed to start"); return
        }
        // a demo copy beside the live deck announces itself under its own name
        let name = demoScene == nil ? macName : macName + " (demo)"
        l.service = NWListener.Service(name: name, type: Self.serviceType, domain: nil,
                                       txtRecord: NWTXTRecord(["id": lan!.id, "v": "1"]))
        l.newConnectionHandler = { [weak self] conn in self?.acceptLocal(conn) }
        l.serviceRegistrationUpdateHandler = { change in
            if case .add(let ep) = change { dlog("phone link: announced on the Wi-Fi as \(ep)") }
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l, self.lanListener === l else { return }
            switch state {
            case .ready:
                dlog("phone link: same Wi-Fi listener on port \(l.port.map { "\($0.rawValue)" } ?? "?")")
            case .waiting(let err):
                // most often Local Network turned off for SpeakySpeak in System Settings
                dlog("phone link: same Wi-Fi listener waiting: \(err)")
            case .failed(let err):
                dlog("phone link: same Wi-Fi listener failed: \(err); trying again in 30 s")
                l.cancel()
                self.lanListener = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.startLocal() }
            default: break
            }
        }
        lanListener = l
        l.start(queue: .main)
    }

    // Anyone on the network may connect; what they send is checked in handle().
    private func acceptLocal(_ conn: NWConnection) {
        conn.start(queue: .main)
        read(conn, Data(), local: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { conn.cancel() }
    }

    // X-Speaky-Time: the sender's clock (Unix seconds); X-Speaky-Auth: hex
    // HMAC-SHA256 of "<METHOD> <target> <time>" under the link key. Two minutes
    // either way of this Mac's clock.
    private func signed(_ r: Request) -> Bool {
        guard let lan, let t = r.headers["x-speaky-time"], let at = Double(t),
              abs(Date().timeIntervalSince1970 - at) < 120,
              let mac = r.headers["x-speaky-auth"] else { return false }
        return LanSecret.constantTimeEqual(mac.lowercased(), lan.sign("\(r.method) \(r.target) \(t)"))
    }

    // A jump the phone was not told about: answer its waiting poll now. Only
    // while the Mac itself plays (in Play on iPhone the phone is the clock).
    private func watchPlace() {
        guard !waiting.isEmpty, let t = told, !bumpPending else { return }
        let d = Deck.shared
        guard !d.onPhone else { return }
        let now = d.exactProgress
        let expected = t.playing ? min(t.position + Date().timeIntervalSince(t.at) * t.rate, d.duration) : t.position
        guard Date().timeIntervalSince(lastWatchBump) > 1 else { return }   // a stuck clock never floods the phone
        if t.id != d.currentID || t.playing != d.isPlaying || abs(now - expected) > 0.3 {
            lastWatchBump = Date()
            scheduleBump()
        }
    }

    private func reconcile() {
        let hosts = phoneHosts
        DispatchQueue.global(qos: .utility).async {
            let routes = hosts.compactMap(PeerGate.route(to:))
            DispatchQueue.main.async {
                self.phonePeers = Set(routes.map(\.peer))
                self.bind(routes.first, configured: !hosts.isEmpty)
            }
        }
    }

    private func bind(_ route: (local: Data, peer: Data)?, configured: Bool) {
        phoneAddress = route?.peer   // the first; every device is in phonePeers
        guard let want = route?.local else {
            // no phone configured, or no Tailscale route to it: no listener
            if listener != nil {
                listener?.cancel(); listener = nil; boundAddress = Data()
                dlog("phone link: stopped (\(configured ? "no Tailscale route to the phone" : "no ~/.claude/speak-phone"))")
            }
            return
        }
        if listener != nil && want == boundAddress { return }
        listener?.cancel(); listener = nil
        let host: NWEndpoint.Host = want.count == 4
            ? .ipv4(IPv4Address(want)!) : .ipv6(IPv6Address(want)!)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: host, port: port)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else {
            dlog("phone link: listener failed to start on \(host)"); return
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard case .failed(let err) = state, let self, let l, self.listener === l else { return }
            dlog("phone link: listener on \(host) failed: \(err)")
            self.listener = nil
        }
        listener = l
        boundAddress = want
        l.start(queue: .main)
        dlog("phone link: listening on \(host):\(port) for \(phoneHost ?? "?")")
    }

    private func rawAddress(_ endpoint: NWEndpoint) -> (raw: Data, loopback: Bool)? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return (a.rawValue, a.isLoopback)
        case .ipv6(let a): return (a.rawValue, a.isLoopback)
        default: return nil
        }
    }

    // MARK: HTTP

    private struct Request {
        let method: String, path: String, query: [String: String], body: Data
        let target: String                 // the path and query exactly as sent
        let headers: [String: String]      // names in lower case
        // nil until the whole request (headers and Content-Length body) is in
        init?(_ buf: Data) {
            guard let end = buf.range(of: Data("\r\n\r\n".utf8)),
                  let head = String(data: buf[..<end.lowerBound], encoding: .utf8) else { return nil }
            let lines = head.components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            guard first.count >= 2 else { return nil }
            var length = 0
            var h: [String: String] = [:]
            for line in lines.dropFirst() {
                let kv = line.split(separator: ":", maxSplits: 1)
                guard kv.count == 2 else { continue }
                h[kv[0].lowercased()] = kv[1].trimmingCharacters(in: .whitespaces)
            }
            length = Int(h["content-length"] ?? "") ?? 0
            let bodyStart = end.upperBound
            guard buf.count - bodyStart >= length else { return nil }
            method = String(first[0])
            let target = String(first[1])
            self.target = target
            headers = h
            let parts = target.split(separator: "?", maxSplits: 1)
            path = parts.first.map(String.init)?.removingPercentEncoding ?? "/"
            var q: [String: String] = [:]
            if parts.count == 2 {
                for pair in parts[1].split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 { q[String(kv[0])] = String(kv[1]) }
                }
            }
            query = q
            body = buf.subdata(in: bodyStart..<(bodyStart + length))
        }
    }

    private func accept(_ conn: NWConnection) {
        // The phone and nothing else. This also let in the Mac itself, and on
        // 11/30 an iPhone simulator on the Pro connected that way, saw Play on
        // iPhone and played old replies through the Mac's speakers while the
        // real phone played too (Adam: "some phantom reply on the computer").
        guard let from = rawAddress(conn.endpoint), from.raw == phoneAddress || phonePeers.contains(from.raw) else {
            conn.cancel(); return
        }
        lastSeen = Date()
        conn.start(queue: .main)
        read(conn, Data())
        // nothing legitimate takes this long (a long poll answers within 25 s)
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { conn.cancel() }
    }

    private func read(_ conn: NWConnection, _ buffer: Data, local: Bool = false) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Request(buf) { self.handle(req, conn, local: local); return }
            if done || error != nil || buf.count > 1 << 20 { conn.cancel(); return }
            self.read(conn, buf, local: local)
        }
    }

    private func handle(_ r: Request, _ conn: NWConnection, local: Bool = false) {
        if local {
            // the same Wi-Fi: signed with the link key, or nothing
            guard signed(r) else {
                respond(conn, status: "403 Forbidden", type: "text/plain", body: Data("not signed\n".utf8))
                return
            }
            lastSeen = Date()
            if r.path.hasPrefix("/talk/") { talk(r, conn); return }
        }
        switch (r.method, r.path) {
        case ("GET", "/state"):
            if let since = r.query["rev"].flatMap(Int.init), since == rev {
                let id = nextWaitID; nextWaitID += 1
                waiting[id] = conn
                DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
                    guard let self, let c = self.waiting.removeValue(forKey: id) else { return }
                    self.respond(c, body: self.stateJSON())
                }
            } else {
                respond(conn, body: stateJSON())
            }
        case ("GET", let p) where p.hasPrefix("/audio/"):
            let id = String(p.dropFirst("/audio/".count))
            // only ids the deck knows, so the path can never leave the queue
            guard let item = Deck.shared.items.first(where: { $0.id == id }),
                  let data = try? Data(contentsOf: item.audioURL) else {
                respond(conn, status: "404 Not Found", type: "text/plain", body: Data("no such reply\n".utf8))
                return
            }
            respond(conn, type: "audio/mp4", body: data)
        case ("GET", let p) where p.hasPrefix("/read/"):
            // The read-along for one reply: the markdown Claude wrote and when
            // each spoken word starts, straight from its manifest (the hook
            // writes `md` and `words`; older replies have neither, and answer
            // with an empty object so the phone shows plain text).
            let id = String(p.dropFirst("/read/".count))
            guard let item = Deck.shared.items.first(where: { $0.id == id }) else {
                respond(conn, status: "404 Not Found", type: "text/plain", body: Data("no such reply\n".utf8))
                return
            }
            var out: [String: Any] = [:]
            let manifest = item.audioURL.deletingPathExtension().appendingPathExtension("json")
            if let d = try? Data(contentsOf: manifest),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                if let md = o["md"] as? String { out["md"] = md }
                if let w = o["words"] as? [Any] { out["words"] = w }
            }
            respond(conn, body: (try? JSONSerialization.data(withJSONObject: out)) ?? Data("{}".utf8))
        case ("POST", "/cmd"):
            guard let o = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any],
                  let op = o["op"] as? String else {
                respond(conn, status: "400 Bad Request", type: "text/plain", body: Data("bad command\n".utf8))
                return
            }
            let ok = run(op, o)
            flushBump()   // the answer carries the state this command made
            respond(conn, status: ok ? "200 OK" : "400 Bad Request", body: stateJSON())
        default:
            respond(conn, status: "404 Not Found", type: "text/plain", body: Data("not here\n".utf8))
        }
    }

    private func respond(_ conn: NWConnection, status: String = "200 OK",
                         type: String = "application/json", body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
                 + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    // Reply over the same Wi-Fi: the reply helper (port 48767, not part of
    // this app) answers only Tailscale and this Mac itself, so a signed request
    // for /talk/<path> goes on to it from here, with the helper's own X-Token
    // as the device sent it (the helper still checks that).
    private func talk(_ r: Request, _ conn: NWConnection) {
        let rest = String(r.target.dropFirst("/talk".count))
        guard let url = URL(string: "http://127.0.0.1:48767" + rest) else {
            respond(conn, status: "400 Bad Request", type: "text/plain", body: Data("bad path\n".utf8)); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = r.method
        req.timeoutInterval = 6
        if let t = r.headers["x-token"] { req.setValue(t, forHTTPHeaderField: "X-Token") }
        if let c = r.headers["content-type"] { req.setValue(c, forHTTPHeaderField: "Content-Type") }
        if r.method == "POST" { req.httpBody = r.body }
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            DispatchQueue.main.async {
                guard let self else { conn.cancel(); return }
                guard let h = resp as? HTTPURLResponse else {
                    // the helper isn't running on this Mac
                    self.respond(conn, status: "502 Bad Gateway", type: "text/plain", body: Data("no reply helper\n".utf8)); return
                }
                let reason = HTTPURLResponse.localizedString(forStatusCode: h.statusCode).capitalized
                self.respond(conn, status: "\(h.statusCode) \(reason)",
                             type: h.value(forHTTPHeaderField: "Content-Type") ?? "text/plain", body: data ?? Data())
            }
        }.resume()
    }

    // objectWillChange fires before the change lands; the bump runs a turn
    // later, once it has, and one bump covers a burst of changes
    private func scheduleBump() {
        guard !bumpPending else { return }
        bumpPending = true
        DispatchQueue.main.async { self.flushBump() }
    }

    private func flushBump() {
        guard bumpPending else { return }
        bumpPending = false
        rev += 1
        guard !waiting.isEmpty else { return }
        let ready = waiting
        waiting.removeAll()
        let body = stateJSON()
        for c in ready.values { respond(c, body: body) }
    }

    // MARK: State and commands

    private func stateJSON() -> Data {
        let d = Deck.shared
        let items: [[String: Any]] = d.items.map { it in
            var o: [String: Any] = [
                "id": it.id, "session": it.sessionId, "title": it.title, "project": it.project,
                "preview": it.preview, "text": it.text, "created": it.created.timeIntervalSince1970,
                "state": it.state == .done ? "done" : (it.state == .playing ? "playing" : "queued"),
                "sessionMuted": d.isSessionMuted(it), "group": d.groupKey(it),
            ]
            if let r = d.runPosition(of: it) { o["run"] = [r.index, r.count] }
            if let l = it.link { o["link"] = l }
            if let len = AudioLength.of(it) { o["duration"] = len }
            return o
        }
        var o: [String: Any] = [
            "rev": rev, "mac": macName, "version": Updater.shared.localVersion,
            "onPhone": d.onPhone, "isPlaying": d.isPlaying, "muted": d.muted, "enabled": d.enabled,
            "volume": d.volume, "rate": d.rate, "progress": d.exactProgress, "duration": d.duration,
            "at": Date().timeIntervalSince1970,
            "groupBy": d.groupBy.rawValue, "order": d.replyOrder.rawValue,
            "pauseForMic": SettingsStore.shared.pauseForMic, "playedInPlace": d.playedInPlace,
            "removed": Array(d.removedByHand.suffix(200)), "items": items,
        ]
        if let c = d.currentID { o["currentID"] = c }
        // which Mac this is, the id it announces on the Wi-Fi: a device that also
        // reaches it over Tailscale then keeps one link for it, not two
        if let lan { o["macID"] = lan.id }
        if let r = d.phoneResume { o["resume"] = ["id": r.id, "position": r.position] }
        if d.phoneClaim { o["claim"] = true }
        if d.onPhone, let p = d.phonePlace { o["follows"] = p.id }
        // which device has the sound (12/7): only that one plays
        if let dev = d.phoneDevice { o["phoneDevice"] = dev }
        if let n = d.phoneDeviceName { o["phoneDeviceName"] = n }
        // the Mac's voice waits for the next reply, or holds new ones (12/7)
        o["waiting"] = d.waitingForNext
        o["holding"] = d.holding
        o["playOne"] = d.playOne
        o["afterReply"] = d.afterReply.rawValue   // 12/10: all, one, repeatOne, repeatAll
        // Settings ▸ Speech, the same rows on the iPhone and iPad (Adam, 12/8:
        // "if you're going to be able to switch voices on the iPhone or the
        // iPad, it's important to know where that spot is")
        let st = SettingsStore.shared
        o["voice"] = st.voiceID
        o["voices"] = st.voiceChoices.map { [$0.id, $0.label] }
        o["speakWhen"] = st.speakWhen.rawValue
        o["speakWhens"] = SpeakWhen.allCases.map { [$0.rawValue, $0.label] }
        o["nameFirst"] = st.nameFirst
        // the Claude strip, for the iPhone's and iPad's own (Adam, 12/8)
        let w = ClaudeWatch.shared
        if w.enabled {
            var c: [String: Any] = [
                "limits": w.limits.map { l -> [String: Any] in
                    var m: [String: Any] = ["short": l.short, "full": l.full, "percent": l.percent]
                    if let r = l.resetsAt { m["resets"] = r.timeIntervalSince1970 }
                    return m
                },
                "services": w.services.map { ["name": $0.name, "status": $0.status] },
            ]
            if let v = w.installed { c["version"] = v }
            if let n = w.usageNote { c["note"] = n }
            o["claude"] = c
        }
        if let a = d.phoneAsk {
            o["ask"] = ["n": a.n, "op": a.op, "value": a.value, "age": Date().timeIntervalSince(a.at)]
        }
        told = (d.currentID, d.isPlaying, d.exactProgress, d.rate, Date())
        return (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8)
    }

    private func run(_ op: String, _ o: [String: Any]) -> Bool {
        let d = Deck.shared
        let id = o["id"] as? String
        let item = id.flatMap { id in d.items.first { $0.id == id } }
        let value = (o["value"] as? NSNumber)?.doubleValue
        if op != "phoneAt" { dlog("phone link: \(op)\(id.map { " \($0)" } ?? "")\((o["deviceName"] as? String).map { " from the \($0)" } ?? "")") }
        let device = o["device"] as? String
        if let device { lastDevice = (device, o["deviceName"] as? String ?? "iPhone") }
        switch op {
        case "toggle": d.togglePlay()
        case "next": d.playNext()
        case "back": d.backTrack()
        case "seek": guard let v = value else { return false }; d.seek(to: v)
        case "skip": guard let v = value else { return false }; d.skip(v)
        case "play": guard let item else { return false }; d.play(item)
        case "cue": guard let item else { return false }; d.cueByHand(item)
        case "remove": if let item { d.remove(item) }   // already gone is fine
        case "muteSession": guard let item else { return false }; d.toggleSessionMute(item)
        case "groupNext": guard let item else { return false }; d.playGroupNext(d.groupKey(item))
        case "removeGroup": guard let item else { return false }; d.removeQueued(groupKey: d.groupKey(item))
        case "clearPlayed": d.clearDone()
        case "clearQueued": guard let ids = o["ids"] as? [String] else { return false }; d.removeQueued(ids: Set(ids))
        // a setting from the phone carries its value, so the two never toggle
        // against each other (12/5: settings changed on one apply on the other)
        case "mute": if let b = o["value"] as? Bool { if b != d.muted { d.toggleMute() } } else { d.toggleMute() }
        case "rate": if let v = value { d.setRate(v) } else { d.cycleRate() }   // the phone's chooser sends the speed
        case "volume": guard let v = value else { return false }; d.volume = min(max(v, 0), 1)
        case "playOne": guard let b = o["value"] as? Bool else { return false }; d.setPlayOne(b)
        case "afterReply": guard let m = (o["value"] as? String).flatMap(AfterReply.init(rawValue:)) else { return false }; d.setAfterReply(m)
        case "toPhone": d.handToPhone(device: device, name: o["deviceName"] as? String)
        case "toMac": d.takeBackFromPhone(id: id, position: value ?? 0, play: o["play"] as? Bool ?? false)
        case "played": if let item { d.markPlayed(item) }
        case "heard": if let item { d.markHeard(item) }
        case "unheard": if let item { d.markUnheard(item) }   // gone is fine: the phone keeps its own copy
        case "groupBy": guard let v = o["value"] as? String, let g = GroupBy(rawValue: v) else { return false }; d.groupBy = g
        case "order": guard let v = o["value"] as? String, let r = ReplyOrder(rawValue: v) else { return false }; d.replyOrder = r
        case "clearAll": d.clearAll()
        case "clearPlayedByHand": d.clearDone(byHand: true)
        // ⋯ ▸ Keep only the newest on the iPhone or iPad (12/7): the phone counts
        // across every Mac it follows and names what goes here, one ⌘Z step
        case "keepNewest":
            guard let ids = o["ids"] as? [String] else { return false }
            let gone = Set(ids)
            d.removeByHand(d.items.filter { gone.contains($0.id) && !($0.id == d.currentID && d.isPlaying) },
                           "Keep the Newest \(Int(value ?? 0))")
        case "removeByHand": if let item { d.removeByHand([item], "Remove Reply") }
        case "pauseForMic":
            if let b = o["value"] as? Bool { SettingsStore.shared.pauseForMic = b } else { SettingsStore.shared.pauseForMic.toggle() }
        case "playedInPlace": guard let b = o["value"] as? Bool else { return false }; d.playedInPlace = b
        case "enabled": guard let b = o["value"] as? Bool else { return false }; SettingsStore.shared.enabled = b
        // Settings ▸ Speech from the iPhone or iPad (12/8)
        case "voice":
            guard let v = o["value"] as? String else { return false }
            let st = SettingsStore.shared, was = st.voiceID
            st.setVoice(v)
            // what's still queued is said again in the new voice, as when the
            // Settings window closes after a change (it does that itself if open)
            if st.usingKokoro, st.voiceID != was, !SettingsWindowController.shared.isOpen { d.reRenderQueued(voice: st.voiceID) }
        case "speakWhen": guard let v = o["value"] as? String, let w = SpeakWhen(rawValue: v) else { return false }; SettingsStore.shared.speakWhen = w
        case "nameFirst": guard let b = o["value"] as? Bool else { return false }; SettingsStore.shared.nameFirst = b
        // where the phone's voice is (Play on iPhone), on every change there
        case "phoneAt":
            d.phoneSaid(id: id, position: value ?? 0, duration: (o["duration"] as? NSNumber)?.doubleValue ?? 0,
                        playing: o["play"] as? Bool ?? false, rate: (o["rate"] as? NSNumber)?.doubleValue ?? 1, device: device)
        default: return false
        }
        return true
    }
}

// MARK: - Hover hints

struct HoverHint: ViewModifier {
    let text: String
    func body(content: Content) -> some View {
        content.onHover { inside in
            if inside { Deck.shared.hint = text }
            else if Deck.shared.hint == text { Deck.shared.hint = "" }
        }
    }
}

extension View {
    func hoverHint(_ text: String) -> some View { modifier(HoverHint(text: text)) }
    // Waiting for the next reply (12/7): a thin ring round the play button, which
    // shows the pause bars that stop the waiting
    func waitingRing(_ on: Bool) -> some View {
        overlay {
            Circle().strokeBorder(Theme.accent.opacity(on ? 0.75 : 0), lineWidth: 1.5)
                .padding(-5)
                .animation(.easeInOut(duration: 0.25), value: on)
                .allowsHitTesting(false)
        }
    }
}

extension Deck {
    static func playHelp(_ d: Deck) -> String {
        if d.shownPlaying { return "Pause" }
        if d.waitingForNext { return "Waiting for the next reply: it plays when it lands. Click to pause, and new replies wait" }
        if d.holding { return "Paused: new replies wait. Click to play" }
        return "Play"
    }
    static func playLabel(_ d: Deck) -> String {
        if d.shownPlaying { return "Pause" }
        if d.waitingForNext { return "Waiting for the next reply. Pause" }
        return "Play"
    }
}

// MARK: - SpeakySpeak mark (speech bubble, waveform bars cut out of the fill)

struct BubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: h * 0.80),
                     cornerRadius: h * 0.28)
        p.move(to: CGPoint(x: w * 0.20, y: h * 0.72))
        p.addLine(to: CGPoint(x: w * 0.14, y: h))
        p.addLine(to: CGPoint(x: w * 0.46, y: h * 0.78))
        p.closeSubpath()
        return p
    }
}

struct Spark: View {
    var size: CGFloat
    var color: Color = Theme.accent
    var pulse: Double = 0   // 0…1, the waveform bars dance with the voice
    private let base: [Double] = [0.20, 0.36, 0.26]
    private let gain: [Double] = [0.14, 0.20, 0.22]
    var body: some View {
        ZStack {
            BubbleShape().fill(color)
            HStack(spacing: size * 0.10) {
                ForEach(0..<3, id: \.self) { i in
                    Capsule()
                        .frame(width: size * 0.11,
                               height: size * (base[i] + gain[i] * pulse))
                }
            }
            .offset(y: -size * 0.10)
            .blendMode(.destinationOut)
        }
        .compositingGroup()
        .frame(width: size, height: size)
        .scaleEffect(1 + 0.12 * pulse)
    }
}

// MARK: - Scrubber

// "This is a control, not panel background." A drag that starts on a marked
// view scrubs or presses; it never moves the mini player. Two readers, because
// which one is live depends on the macOS:
//   • up to macOS 26, AppKit ran the panel drag itself and honored the leaf
//     view's mouseDownCanMoveWindow
//   • on macOS 27 AppKit no longer starts that drag at all, so
//     ClickThroughHostingView runs it and reads these markers itself
//     (vetoesDrag, which walks the subtree — see its note)
final class NoWindowDragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
}
struct NoWindowDrag: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NoWindowDragNSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
extension View {
    func noWindowDrag() -> some View { background(NoWindowDrag()) }
    func fadeInOnAppear() -> some View { modifier(FadeInOnAppear()) }
}

struct Scrubber: View {
    @ObservedObject var deck = Deck.shared
    let theme: Theme
    @State private var dragging = false
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let big = dragging || hovering
            // layers moved by the meter, not SwiftUI: see ProgressLineNote
            ProgressLine(style: .init(track: NSColor(theme.track).cgColor, lineHeight: 4,
                                      thumb: big ? 13 : 9, thumbVisible: true,
                                      minFill: 4, glow: false, clampThumb: false))
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        dragging = true
                        deck.scrubbing = true
                        deck.progress = Double(min(max(0, v.location.x / w), 1)) * deck.duration
                    }
                    .onEnded { _ in
                        deck.seek(to: deck.progress)
                        deck.scrubbing = false
                        dragging = false
                    })
            .onHover { hovering = $0 }
        }
        .frame(height: 16)
        .noWindowDrag()
        // Shapes plus a DragGesture are not an accessibility element, so
        // VoiceOver had no stop here at all: no position, no way to seek.
        // The adjustable action makes VO up/down seek in 10s steps, matching
        // the skip buttons.
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(fmtTime(deck.progress)) of \(fmtTime(deck.duration))")
        .accessibilityAdjustableAction { direction in
            let step: Double = direction == .increment ? 10 : -10
            deck.seek(to: max(0, min(deck.duration, deck.progress + step)))
        }
        .animation(.easeOut(duration: 0.12), value: dragging || hovering)
    }
}

// grey, not the accent (Adam, 12/3: "let the volume slider be gray scale"): orange
// is for what plays
struct VolumeSlider: View {
    @ObservedObject var deck = Deck.shared
    let theme: Theme
    // the Now playing card's slider takes the row (12/3); elsewhere 52pt
    var maxWidth: CGFloat = 52
    @State private var dragging = false
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let frac = min(1, max(0, deck.volume))
            ZStack(alignment: .leading) {
                Capsule().fill(theme.track).frame(height: 3)
                Capsule()
                    .fill(LinearGradient(colors: [theme.secondary, theme.secondary],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(3, w * frac), height: 3)
                Circle()
                    .fill(theme.secondary)
                    .frame(width: dragging || hovering ? 11 : 7, height: dragging || hovering ? 11 : 7)
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                    .offset(x: w * frac - (dragging || hovering ? 5.5 : 3.5))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        dragging = true
                        deck.volume = Double(min(max(0, v.location.x / w), 1))
                        deck.hint = "Volume \(Int((deck.volume * 100).rounded()))%"
                    }
                    .onEnded { _ in dragging = false })
            .onHover { hovering = $0 }
        }
        .frame(minWidth: 34, idealWidth: 52, maxWidth: maxWidth, minHeight: 16, maxHeight: 16)
        .noWindowDrag()
        .help("Volume")
        // labeled but previously inert to VoiceOver: no value, no way to
        // change it. VO up/down now steps 5% at a time.
        .accessibilityElement()
        .accessibilityLabel("Volume")
        .accessibilityValue("\(Int((deck.volume * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            let step: Double = direction == .increment ? 0.05 : -0.05
            deck.volume = max(0, min(1, deck.volume + step))
        }
        .hoverHint("Volume, drag to adjust")
        .animation(.easeOut(duration: 0.12), value: dragging || hovering)
    }
}

// Opacity only: the layout around it changes at once (a window or panel has
// already made room), and only the new content fades in.
struct FadeInOnAppear: ViewModifier {
    @State private var shown = false
    func body(content: Content) -> some View {
        content.opacity(shown ? 1 : 0)
            .onAppear { withAnimation(.easeOut(duration: 0.18)) { shown = true } }
    }
}

// MARK: - Main view

func fmtTime(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "0:00" }
    let t = Int(s.rounded())
    return String(format: "%d:%02d", t / 60, t % 60)
}

func fmtRate(_ r: Double) -> String {
    r == 1.0 ? "1×" : String(format: "%g×", r)
}

// The speed on the bar: the × only where it fits, so 1.25 and 1.5× take about
// the same room (Adam, 12/7: "longer digits not having the 'x' so the length
// tends to be similar")
func barRate(_ r: Double) -> String {
    let n = String(format: "%g", r)
    return n.count >= 4 ? n : n + "×"
}

// A small word over a value: "Play" over "All", "Speed" over "1.25", the two
// ends of the bar (Adam's idea board, 12/7). One width for both, so the bar
// stays even around the play button.
struct BarPair: View {
    let top: String
    let value: String
    let theme: Theme
    var body: some View {
        VStack(spacing: -1) {
            Text(top)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(theme.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(theme.text.opacity(0.85))
        }
        .lineLimit(1)
        .frame(width: 40, height: 28)
        .contentShape(Rectangle())
    }
}

// Drag to move the window, for a window with no title bar (the full deck,
// 11/22). The drag is handed to the window server (performDrag), the way a
// title bar's is: it moves as smoothly as any Mac window and has the system's
// own feel, the slight resistance at a screen edge or another window's edge
// that helps you line it up (Adam, 12/3: "kind of jerky just moving the window
// around" and "that natural physics thing ... it kind of gives some
// resistance"). Until 12/3 the drag was ours, the pointer minus where it
// grabbed, moved with setFrameOrigin on the main thread, so a busy list made
// it stutter and nothing snapped. Tests cannot drive a window-server drag
// without taking the real mouse; the mini player keeps its own drag
// (ClickThroughHostingView), which tests/run-panel-drag-test.sh covers.
struct WindowDragArea: NSViewRepresentable {
    final class Handle: NSView {
        // Ours alone: a clear NSView answers true by default, and the top of
        // this row is the hidden title bar, where the window server could
        // start a drag of its own.
        override var mouseDownCanMoveWindow: Bool { false }
        private var watching: NSObjectProtocol?
        override func mouseDown(with e: NSEvent) {
            guard let w = window else { return }
            // the window server's drag returns at once and may send no
            // mouseUp: a move while the button is down is the user's choice
            // of place (PlacementMemory)
            if watching == nil {
                watching = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification, object: w, queue: .main) { _ in
                    if NSEvent.pressedMouseButtons & 1 != 0 { PopOutController.shared.userPlaced() }
                }
            }
            w.performDrag(with: e)
        }
        deinit { if let watching { NotificationCenter.default.removeObserver(watching) } }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ v: Handle, context: Context) {}
}

// The two window buttons, the same pair at the top left of the full deck and
// of the mini player (Adam, 12/3: "swap those two gray dots with the little X
// and the little expansion button with the two arrows", and the mini player's
// expand button "following whatever we decide in the main player"): hide until
// the next reply, then change size (outward arrows on the mini player, inward
// on the full deck). The same glyphs as before, grey, no colour. On both
// players their centres sit 20 and 43 points in from the left edge, so
// PopOutController.anchorShift lays one size button exactly on the other and
// the pointer stays on it as the player grows and shrinks.
struct WindowPair: View {
    let theme: Theme
    let full: Bool

    var body: some View {
        let side: CGFloat = full ? 24 : 16
        HStack(spacing: full ? 3 : 7) {
            Button(action: { PlayerVisibility.hideUntilNextReply() }) {
                Image(systemName: "xmark")
                    .font(.system(size: full ? 13 : 9, weight: full ? .medium : .bold))   // Claude's toolbar icons, in the deck (12/5)
                    .foregroundStyle(full ? theme.text.opacity(0.72) : theme.secondary)
                    .frame(width: side, height: side)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .noWindowDrag()
            .help("Hide until the next reply. Right-click for more")
            .accessibilityLabel(full ? "Hide the player until the next reply" : "Hide the mini player until the next reply")
            .modifier(HintIf(on: full, text: "Hide until the next reply"))
            Button(action: {
                if full {
                    PopOutController.shared.collapseToMini()
                } else {
                    // grow into the full deck: a window you drag, resize and keep open
                    NotificationCenter.default.post(name: .speakyPopOut,
                                                    object: MiniHUDController.shared.frameValue)
                }
            }) {
                Image(systemName: full ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: full ? 13 : 9, weight: full ? .medium : .bold))
                    .foregroundStyle(full ? theme.text.opacity(0.72) : theme.secondary)
                    .frame(width: side, height: side)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .noWindowDrag()
            .help(full ? "Back to the mini player" : "Open the full player: the list, and a window you can move and resize")
            .accessibilityLabel(full ? "Close the full player, back to the mini player" : "Open the full player")
            .modifier(HintIf(on: full, text: "Back to the mini player"))
        }
        .padding(.leading, -4)   // the glyph's edge, not its frame, lines up with the text below
    }

    // the hint line lives on the full deck's bar; the mini player has none
    private struct HintIf: ViewModifier {
        let on: Bool
        let text: String
        func body(content: Content) -> some View {
            if on { content.hoverHint(text) } else { content }
        }
    }
}

// What the list knows about the window, kept outside SwiftUI's state so a
// scroll redraws nothing (the iPhone's Sight, Screen.swift): only a change in
// what the two notes say touches state.
final class Sight {
    var ids: Set<String> = []                       // rows on screen
    var hereID: String?
    var order: [(id: String, counts: Bool)] = []    // the rows top to bottom; counts: not heard, would play
    var row: (id: String, frame: CGRect)?           // the open row, in the window's space
    var area: CGRect = .zero                        // the list's own frame
}

// One session's replies under its header (By session).
struct SessionGroup: Identifiable {
    let id: String
    let key: String          // the session
    let title: String
    let items: [SpeechItem]
}

// The full deck: the list is the player (concept A, Adam's pick, 12/3:
// "version A made by Fable is the way to go ... clean up the code and make
// everything as simple and clean and universal as possible"). The iPhone's
// one screen (phone/SpeakyPhone/Screen.swift) is built the same way, with
// the same names.
//
// - the header: hide and back to the mini player at the top left, the name
//   in the middle, where replies play (a small pill) and the ⋯ menu that
//   holds every option at the right (round 2, 12/3);
// - the list, one column, newest on top, never reordered. A filled dot is
//   not heard, a hollow dot is heard. The reply being spoken is open in place
//   (OpenRow): its words, with the sentence being spoken lit. With nothing
//   playing, the last reply played stays open, so your place stays put;
// - read along: a click on that row grows it over the list while the other
//   rows fade away, and Back to the list brings it home;
// - the bar at the bottom (PlayerBar): what plays next and how many wait,
//   the scrubber, then speed, the five buttons and volume in one row.
// Click a row to play it; click the open row to read along; right-click a
// row or a session's header for the rest. Mute is the ⋯ menu's Read aloud
// list and right-click (M1, 12/3).
struct DeckView: View {
    @ObservedObject var deck = Deck.shared
    @ObservedObject private var updater = Updater.shared
    // observed for the Claude strip's switch
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var popOut = PopOutController.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Always true since the menu-bar popover went (11/22): the deck is a window
    // you resize, so the list takes the room.
    let poppedOut: Bool
    @State private var sight = Sight()
    @State private var hereVisible = true
    // when a hand last scrolled the list: away from the open row, the list comes
    // back by itself with the next reply (3 s or more after the hand) or after
    // ten seconds with no hand (12/7, from Adam's iPad screenshots: "when the
    // user is not directly manipulating the screen, it should jump to the spoken
    // reply")
    @State private var listHandAt = Date.distantPast
    @State private var listBar = FeedBar()   // the list's scroll bar (not observed here)
    @State private var listGlide = ScrollGlide()   // the list's way back to the open row
    @State private var feedReady = false
    @State private var newerAbove = 0
    // sessions folded to their header (Grouped by session): ListFold
    @ObservedObject private var fold = ListFold.shared
    private var collapsed: Set<String> { fold.sessions }
    // Read along slides in from the right, the same as on the iPhone (Adam's
    // recording of 12/4): the list and the page sit side by side, opening moves
    // both left so the list leaves a strip at the left edge with a tall arrow
    // in the playing row's line, and back moves both right, "as if this had
    // been open the whole time". A two-finger swipe follows the fingers both
    // ways: right to left on the list brings the page in, left to right on the
    // page takes it back. `readID` is set while the page is out, `slid` runs 0
    // (the list) to 1 (the page), `drag` is where the fingers hold it meanwhile.
    @State private var readID: String?
    @State private var slid: CGFloat = 0
    @State private var drag: CGFloat?
    @State private var channelSpan: ClosedRange<CGFloat>?   // the playing row's card, in the list's space
    @State private var glider = Glider()
    final class Glider { var timer: Timer? }
    private var readingOut: Bool { readID != nil && slid == 1 && drag == nil }
    // Two columns when the window is wide: the list at the left (38%, the halo
    // tool's split, as on the iPad) and the read-along at the right, both at
    // once, no slide, the halo one outline over both (Adam, 12/6: "on the Mac,
    // I think when you stretch it wide, it should be able to go two columns
    // wide, just like on the ipad"). Narrower, one column as before.
    @State private var wide = false
    static let twoColumns: CGFloat = 900     // the list's area, wide enough for two columns
    static let listShare: CGFloat = 0.38
    static let slide = Animation.spring(response: 0.42, dampingFraction: 0.9)
    // the page runs to the window's left edge, and the card it grows from goes
    // under it as it lands (Adam's drawing, 12/5: no strip, no nub; until then
    // a 10 pt strip with the card a thin nub in it, round 3)
    static let strip: CGFloat = 0
    // where the arrow back sits: in the page's left margin at the card's height,
    // or at the page's middle: the middle since Adam's drawing of 12/5
    // (SPEAKYSPEAK_ARROW=card puts it back at the card, to compare)
    static let arrowAtCard = ProcessInfo.processInfo.environment["SPEAKYSPEAK_ARROW"] == "card"
    // the header's widths, so the centred name shows only where it fits
    @State private var headerWidth: CGFloat = 0
    @State private var headerLeft: CGFloat = 0
    @State private var headerRight: CGFloat = 0

    static let readGlide = Animation.smooth(duration: 0.5)
    static let wordsOut = Animation.easeOut(duration: 0.15)
    static let fade = Animation.easeInOut(duration: 0.25)

    init(poppedOut: Bool = true) { self.poppedOut = poppedOut }

    var body: some View {
        let _ = PerfCount.hit("DeckView")
        let theme = Theme.of(scheme)
        // the open row: the reply playing, or the last one played. In the
        // pause between replies (the chime) it is already the one coming, so
        // the list and the read-along move as soon as a reply ends (Adam, 12/3:
        // "when one track switches to the next, it should show the next track
        // right away").
        // Two columns, before anything has played: the one play would start, or
        // the newest, so the halo is always on while anything is cued (the
        // iPad's rule; Adam, 12/6: "there should never be a moment where the
        // left side and the right side are not both highlighted ... other than
        // when there's absolutely nothing cued up at all").
        let here = (deck.advancePending ? deck.autoNext : nil)
            ?? deck.shown ?? deck.lastCurrentID.flatMap { id in deck.items.first { $0.id == id } }
            ?? (wide ? deck.nextPlayable ?? deck.items.max { $0.created < $1.created } : nil)
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                header(theme, here)
                replies(theme, here)
                    // Return to spoken reply: centred just over the player, where Clear
                    // played sits at the list's foot, and gone while that is there (Adam,
                    // 12/5); the same on the iPhone and iPad
                    .overlay(alignment: .bottom) { ReturnPill(theme: theme, onPage: readID != nil) }
                PlayerBar(theme: theme, reading: readingOut || wide)
                if updater.availableVersion != nil { footer(theme) }
            }
            .padding(.horizontal, 14)
            // the usage strip is off by default (Adam, 12/5: "most will not use the
            // usage indicator"): without it the player ends the window, with room
            // under it as above the header; with it, the strip closes the window
            .padding(.bottom, settings.claudeChin && (demoScene == nil || demoChin) ? 10 : 16)
            .padding(.top, 12)   // the header sits at the very top: no title bar row (11/22)
            .frame(maxHeight: poppedOut ? .infinity : nil, alignment: .top)
            // Claude Check, folded in (Settings ▸ Claude); never in the staged screenshots
            if settings.claudeChin && (demoScene == nil || demoChin) {
                ClaudeChin(theme: theme, open: $popOut.drawerOpen,
                           onDrawerHeight: { popOut.drawerHeight = $0 })
            }
        }
        // No minHeight of its own: the window's minimum is then what the deck
        // really needs (header, 120pt of list, the bar, the chin), so a resize
        // can't squeeze it (Adam, 11/22).
        .frame(minWidth: 340, idealWidth: 360, maxWidth: poppedOut ? .infinity : 500,
               maxHeight: poppedOut ? .infinity : nil)
        .ignoresSafeArea(.container, edges: .top)   // up into the (hidden) title bar
        .background(theme.bg.ignoresSafeArea())
        .contextMenu { PlayerMenuItems() }
        .onChange(of: here == nil) { _, gone in if gone { closeRead() } }
    }

    // MARK: Header

    // × and the size arrows at the top left · SpeakySpeak in the middle · where
    // it plays · ⋯. Adam, 12/3: "keep everything else about the proposed Mac
    // full deck and just swap those two gray dots with the little X and the
    // little expansion button with the two arrows". The mini player has the
    // same pair in the same spot (WindowPair), so the pointer stays on the size
    // button as the player grows and shrinks.
    private func header(_ theme: Theme, _ here: SpeechItem? = nil) -> some View {
        HStack(spacing: 9) {
            WindowPair(theme: theme, full: true)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("deckHeader")).maxX } action: { headerLeft = $0 }
            Spacer(minLength: 0)
            HStack(spacing: 9) {
                wherePill(theme)
                PlayerMenuButton(theme: theme)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerRight = $0 }
        }
        .frame(height: 20)
        // the name, small and centred like a Mac window's title (H2, 12/3); it
        // steps aside when the window is too narrow to hold it clear of the
        // buttons on either side, instead of sliding under them
        // The title is what plays (Adam, 12/5: "where it says SpeakySpeak, I
        // think that should be changing to whatever is currently playing"): the
        // session of the reply being spoken, or the last one played; the app's
        // name only with nothing to show.
        .overlay {
            let name = here?.title ?? "SpeakySpeak"
            let half = headerWidth / 2, title = CGFloat(name.count) * 8.2 + 4
            // Claude's own window title, side by side with it (Adam, 12/5: "make
            // sure visual elements like the top bar etc look nice side by side
            // with the claude desktop app"): plain, 14 pt, the text colour
            Text(name)
                .font(.system(size: 14))
                .foregroundStyle(theme.text.opacity(0.92))
                .lineLimit(1)
                .fixedSize()
                .opacity(half - title / 2 > max(headerLeft, headerRight) + 8 ? 1 : 0)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: name)
                .allowsHitTesting(false)   // the drag area below takes it
                .accessibilityHidden(true)
        }
        .coordinateSpace(name: "deckHeader")
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerWidth = $0 }
        // the window's handle now there's no title bar: the title and the gap
        // (and the margin above them) drag it; the buttons sit on top
        // a bar as tall as Claude's toolbar, closed by the same hairline (12/5)
        .padding(.top, 2)
        .padding(.bottom, 15.5)   // the hairline 48.5 pt from the window's top, as Claude's (measured 12/5)
        // the whole bar drags, from the window's top edge down to the hairline
        // (Adam, 12/5, a recording: "the bottom of the top of the window is not
        // grabbable"; the area sat inside these paddings, so the 15.5 pt above
        // the hairline did nothing)
        .background { WindowDragArea().padding(.top, -12).padding(.horizontal, -14) }
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.hair)
                .frame(height: 1)
                .padding(.horizontal, -14)
        }
    }

    // Where replies play, as on the iPhone's header. Shown only when a phone is
    // in the picture: while it plays there ("On the iPhone", a click takes it
    // back), or while the phone app has checked in within two minutes ("On the
    // Mac", a click hands it over, the same handover the phone's own switch
    // makes). With no phone app awake the Mac never hands over by itself to a
    // phone nobody is holding.
    @ViewBuilder private func wherePill(_ theme: Theme) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let seen = PhoneLink.shared.lastSeen
            let awake = seen.map { ctx.date.timeIntervalSince($0) < 120 } ?? false
            if deck.onPhone {
                pill(deck.phoneLabel == "iPad" ? "ipad" : "iphone", phonePillText(at: ctx.date), theme, on: true) {
                    deck.takeBackFromPhone(id: nil, position: 0, play: false)
                }
                .help("\(phoneSeenText(at: ctx.date)). Click to play replies on this Mac again")
                .accessibilityLabel("\(phoneSeenText(at: ctx.date)). Play on this Mac instead")
                .hoverHint("Play replies on this Mac again")
            } else if awake {
                pill("laptopcomputer", "On the Mac", theme, on: false) { deck.handToPhone() }
                    .help("Replies play on this Mac. Click to play them on the iPhone")
                    .accessibilityLabel("Playing on the Mac. Play on the iPhone instead")
                    .hoverHint("Play replies on the iPhone")
            }
        }
    }

    private func pill(_ symbol: String, _ text: String, _ theme: Theme, on: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(on ? Theme.accent : theme.secondary)
                Text(text)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .contentShape(Rectangle())   // no capsule: a quiet line, as on the iPhone (12/4)
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func phonePillText(at now: Date) -> String {
        let d = deck.phoneLabel
        guard let seen = PhoneLink.shared.lastSeen else { return "On the \(d)" }
        let mins = Int(now.timeIntervalSince(seen) / 60)
        return mins < 2 ? "On the \(d)" : "\(d) · \(mins) min ago"
    }

    private func phoneSeenText(at now: Date) -> String {
        let d = deck.phoneLabel
        guard let seen = PhoneLink.shared.lastSeen else { return "Playing on the \(d)" }
        let mins = Int(now.timeIntervalSince(seen) / 60)
        return mins < 2 ? "Playing on the \(d)" : "Playing on the \(d), last heard from \(mins) min ago"
    }

    // Only the update cue is down here, and the whole row is dropped when
    // there is no update. Bottom-left is where Adam looks for the update.
    private func footer(_ theme: Theme) -> some View {
        HStack(spacing: 12) {
            if let v = updater.availableVersion {
                let busy: Bool = {
                    switch updater.phase {
                    case .running, .relaunching: return true
                    default: return false
                    }
                }()
                Button(action: { SettingsWindowController.shared.show() }) {
                    Label(busy ? "Updating…" : "Update \(v) available",
                          systemImage: "arrow.up.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .help(busy ? "Update in progress. Progress is in Settings."
                           : "Update \(v) is available. Click to open Settings and install it.")
                .accessibilityLabel(busy ? "Update in progress" : "Update \(v) available, open Settings")
            }
            Spacer()
        }
        .frame(height: 18)
    }

    // MARK: The list, and the open row grown over it

    private func replies(_ theme: Theme, _ here: SpeechItem?) -> some View {
        let hereID = here?.id
        let grouped = deck.groupBy != .none
        let nextID = deck.nextPlayable?.id
        let newestFirst = deck.items.sorted { a, b in
            a.created != b.created ? a.created > b.created : a.id > b.id
        }
        // what the arrow keys walk, top to bottom: the page's replies while it
        // is out, else the list's rows (a folded or muted session's hidden ones skipped)
        let base = deck.playedInPlace ? newestFirst
            : deck.items.filter { $0.state != .done } + deck.items.filter { $0.state == .done }
        let unmuted = base.filter { !deck.isSessionMuted($0) || $0.id == hereID }
        if readID != nil || !grouped {
            deck.shownOrder = unmuted.map(\.id)
        } else {
            deck.shownOrder = sessionGroups(base, contiguous: !deck.playedInPlace).flatMap { g in
                deck.mutedSessions.contains(g.key) || collapsed.contains(g.key)
                    ? g.items.filter { $0.id == hereID } : g.items
            }.map(\.id)
        }
        // what the notes count from: plain values, so writing them redraws nothing
        sight.hereID = hereID
        sight.order = deck.playedInPlace && !grouped
            ? newestFirst.map { ($0.id, $0.state == .queued && !deck.isSessionMuted($0)) } : []
        return ScrollViewReader { proxy in
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    if deck.items.isEmpty {
                        VStack(spacing: 8) {
                            Spark(size: 26, color: deck.enabled ? Theme.accent.opacity(0.55) : theme.secondary.opacity(0.5))
                            Text(deck.enabled ? "Waiting for replies…" : "Speech is off. New replies won't be spoken.")
                                .font(.system(size: 11).italic())
                                .foregroundStyle(theme.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    let travel = geo.size.width - DeckView.strip
                    let t = drag ?? slid
                    let edge = DeckView.strip + (1 - t) * travel   // the page's left edge
                    let pageTop: CGFloat = 2, pageBottom = geo.size.height - 14
                    // two columns: the list's width; the page fills the rest, full height
                    let listW = (geo.size.width * DeckView.listShare).rounded()
                    // The page is the plain ground, flat, no shadow: what plays is
                    // marked by the halo alone (Adam, 12/5: "just do a thin orange
                    // glowing halo around whatever is playing and otherwise keep all
                    // the background dark and readable"). Until then the page and the
                    // playing row's card were one lifted shape (PageShape, 12/4).
                    if wide {
                        Rectangle().fill(theme.readBg)
                            .frame(width: geo.size.width - listW, height: geo.size.height)
                            .offset(x: listW)
                            .allowsHitTesting(false)
                    } else if readID != nil {
                        Rectangle().fill(theme.readBg)
                            .frame(width: travel + 40, height: geo.size.height)
                            .offset(x: edge)
                            .allowsHitTesting(false)
                    }
                    // two columns: the inside of the halo in the reply box's grey,
                    // under the row and the page (12/7)
                    if wide {
                        HaloJoined(id: hereID, fill: theme.readPlayBg)
                            .frame(width: geo.size.width, height: geo.size.height)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            if deck.playedInPlace {
                                rows(newestFirst, theme, hereID, nextID, grouped: grouped, contiguous: false)
                            } else {
                                // Up next in true play order (top = next), then Played, newest first
                                let live = deck.items.filter { $0.state != .done }
                                let played = deck.items.filter { $0.state == .done }
                                rows(live, theme, hereID, nextID, grouped: grouped, contiguous: true)
                                if !played.isEmpty {
                                    Text("PLAYED · \(played.count)")
                                        .font(.system(size: 9, weight: .bold))
                                        .kerning(0.8)
                                        .foregroundStyle(theme.secondary)
                                        .padding(.leading, 26)
                                        .padding(.top, 10)
                                        .padding(.bottom, 2)
                                    rows(played, theme, hereID, nil, grouped: grouped, contiguous: true)
                                }
                            }
                            // at the very bottom, whenever there are heard replies: tidy them
                            // away in one click, ⌘Z brings them back (Adam, 12/3: "a little
                            // cleanup button ... always be at the bottom of the list whenever
                            // you scroll all the way down"); the iPhone's list ends the same way
                            let heard = deck.items.filter { $0.state == .done }.count
                            if heard > 0 {
                                Button(action: { deck.clearDone(byHand: true) }) {
                                    Label(heard == 1 ? "Clear 1 played reply" : "Clear \(heard) played replies", systemImage: "wind")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Theme.accentDeep)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 4)
                                        .overlay(Capsule().strokeBorder(theme.secondary.opacity(0.35), lineWidth: 1))
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 12)
                                .help("Remove every heard reply. ⌘Z brings them back")
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deckList")) } action: { SpokenReturn.shared.clear(at: $0) }
                                .onDisappear { SpokenReturn.shared.clear(at: nil) }
                            }
                        }
                        .padding(.bottom, 22)   // the last row can scroll clear of the fade
                        .padding(.horizontal, 14)
                        // where the list is, for its scroll bar; the reply playing's mark
                        // by its row's number, since rows out of sight have no place yet
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deckList")) } action: { f in
                            listBar.top = -f.minY; listBar.content = max(1, f.height)
                            let order = deck.shownOrder
                            if let id = hereID, let i = order.firstIndex(of: id), !order.isEmpty {
                                let k = listBar.content / CGFloat(order.count)
                                listBar.here = (CGFloat(i) * k + k / 2 - 3)...(CGFloat(i) * k + k / 2 + 3)
                            } else {
                                listBar.here = nil
                            }
                        }
                        .background(ScrollFinder { listBar.scroller = $0 })
                    }
                    .coordinateSpace(name: "deckList")
                    // a hand on the list (wheel or trackpad), for coming back by itself
                    .background(ScrollWatch { listHandAt = Date(); listGlide.stop() })
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listBar.view = $0; SpokenReturn.shared.zone(bottom: $0) }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("halo")) } action: { HaloSpots.shared.setList($0) }
                    .scrollIndicators(.hidden)
                    // The list fades out at its bottom edge instead of slicing a row
                    // in half above the bar (Adam, 11/22).
                    .mask {
                        VStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                                .frame(height: 22)
                        }
                    }
                    // the open row out of sight: its halo a shelf on the list's edge,
                    // with the arrow back to it (over the fade, so the shelf is whole)
                    .overlay { HaloEnd(end: .row, id: hereID, fill: theme.bg) }
                    // the list's scroll bar, the read-along's own, with the reply
                    // playing marked; a click on the mark goes back to it (the Fable
                    // design, 12/5: the list had none)
                    .overlay(alignment: .trailing) {
                        // two columns: no scroll bars (12/7, Adam's pick M4)
                        if readID == nil, !wide {
                            FeedScrollBar(bar: listBar, theme: theme, onDrag: { listHandAt = Date() },
                                          help: "Where you are in the list. The orange mark is the reply playing.")
                                .padding(.trailing, 2)
                                .padding(.top, 6)
                                .padding(.bottom, 22)
                        }
                    }
                    .animation(.easeOut(duration: 0.25), value: deck.items.map(\.id))
                    // the list fades as it slides away, its halo with it; never quite
                    // nothing, so the list still tells where its rows are
                    .mask { Color.black.opacity(max(1 - t, 0.004)) }
                    .frame(width: wide ? listW : geo.size.width, height: geo.size.height)
                    .offset(x: -t * travel)
                    .allowsHitTesting(readID == nil)
                    .accessibilityHidden(readID != nil)
                    .onAppear {
                        if let hereID { proxy.scrollTo(hereID, anchor: .center) }
                        HaloSpots.shared.goRow = { goToRow(proxy) }
                        demoHaloScroll(proxy)
                        // build the read-along page while nothing moves, so its first slide is smooth
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { feedReady = true }
                        // SPEAKYSPEAK_DEMO_READ=1 opens the read-along, for stills
                        if demoScene != nil, ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_READ"] == "1" {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { openRead() }
                        }
                        // SPEAKYSPEAK_DEMO_SLIDE=<0...1>: the page held part way out, for stills of the join
                        if demoScene != nil, let at = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_SLIDE"].flatMap(Double.init) {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                guard let id = sight.hereID else { return }
                                place(id); readID = id; slid = CGFloat(at)
                            }
                        }
                    }
                    // Your place moves down as newer replies land on top: the list goes
                    // with it, gently, unless you have scrolled away from it yourself.
                    .onChange(of: deck.items.map(\.id)) { _, _ in follow(proxy, hereID) }
                    .onChange(of: hereID) { _, id in
                        // the next reply: its row into sight, even if a hand had
                        // scrolled the list away, unless that hand was just now
                        if !hereVisible, id != nil, Date().timeIntervalSince(listHandAt) >= 3 { goToRow(proxy) }
                        else { follow(proxy, id) }
                        // the page went on to the next reply: the card and arrow follow its row
                        if readID != nil, let id { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { place(id) } }
                    }
                    // tests/run-follow-test.sh: the page slides out in a test copy
                    .onReceive(NotificationCenter.default.publisher(for: .testOpenRead)) { _ in openRead() }
                    .onReceive(NotificationCenter.default.publisher(for: .testListAt)) { n in
                        let order = deck.shownOrder
                        listHandAt = Date()
                        if let id = (n.object as? String) == "bottom" ? order.last : order.first {
                            proxy.scrollTo(id, anchor: (n.object as? String) == "bottom" ? .bottom : .top)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { syncSight() }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .showRead)) { _ in openRead() }
                    // SPEAKYSPEAK_DEMO_READ=toggle: open and close the read-along by itself, to film the move
                    .task {
                        guard demoScene != nil, ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_READ"] == "toggle" else { return }
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(3))
                            if readID == nil { openRead() } else { closeRead() }
                        }
                    }

                    // The page stays built once it has been built (and is built a few
                    // seconds after the deck opens): building every reply's words as
                    // the page slid in held the slide for 0.4 s each time (Adam, 12/5:
                    // "that transition is still not very smooth at all and often
                    // pauses"; measured in a demo with 130 replies). Closed, it waits
                    // off the window's right edge, unseen and untouchable.
                    if feedReady || wide, let here {
                        // every reply on the page, in the list's order, a muted session's left out
                        let feed = (deck.playedInPlace ? newestFirst
                                    : deck.items.filter { $0.state != .done } + deck.items.filter { $0.state == .done })
                            .filter { !deck.isSessionMuted($0) || $0.id == here.id }
                        let out = readID != nil || wide
                        ReadFeed(theme: theme, here: here, items: feed, open: out, bars: !wide)
                            .frame(width: wide ? geo.size.width - listW : travel,
                                   height: wide ? geo.size.height : pageBottom - pageTop, alignment: .top)
                            // two columns: placed by layout, not moved by an offset: the
                            // page's scroll view kept clipping to where it was before the offset
                            .padding(.leading, wide ? listW : 0)
                            .offset(x: wide ? 0 : edge, y: wide ? 0 : pageTop)
                            .opacity(out ? 1 : 0)
                            .allowsHitTesting(out)
                            .accessibilityHidden(!out)
                    }
                    if readID != nil, here != nil, !wide {
                        // the way back: an arrow in the page's left margin, at the card's
                        // height or at the page's middle (DeckView.arrowAtCard)
                        Button(action: { closeRead() }) {
                            Image(systemName: "chevron.compact.left")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(Theme.accentDeep)
                                .frame(width: 20, height: 80)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Back to the list")
                        .accessibilityLabel("Back to the list")
                        .hoverHint("Back to the list")
                        .offset(x: edge, y: arrowY(top: pageTop, bottom: pageBottom) - 40)
                        // the strip at the left takes a click too
                        Color.clear
                            .frame(width: DeckView.strip, height: geo.size.height)
                            .contentShape(Rectangle())
                            .onTapGesture { closeRead() }
                            .allowsHitTesting(t > 0.99)
                    }
                }
                .coordinateSpace(name: "halo")
                .clipped()
                // two columns: the halo one outline over both, over the clip so its
                // glow is never cut at the columns' outer edges
                .overlay { if wide { HaloJoined(id: hereID); HaloArrows(id: hereID) } }
                // two fingers sideways, either screen (Adam, 12/4: "on the Mac, you
                // should be able to use two fingers on the scroll pad to do the same
                // thing—to go right and left")
                .background(SwipeBack(open: readID != nil && slid == 1, canOpen: here != nil && !wide, onBegin: {
                    guard !wide else { return false }
                    guard readID == nil, let id = sight.hereID else { return slid == 1 }
                    feedReady = true
                    place(id)
                    readID = id
                    return true
                }, onMove: { dx in
                    let travel = max(geo.size.width - DeckView.strip, 1)
                    drag = min(1, max(0, (slid == 1 ? 1 : 0) - dx / travel))
                }, onEnd: { flick in
                    let d = drag ?? slid
                    let opening = slid == 0
                    let out = opening ? (d > 1 / 3 || flick) : !((1 - d) > 1 / 3 || flick)
                    slid = d
                    drag = nil
                    if out {
                        glide(to: 1)
                    } else {
                        glide(to: 0) { if slid == 0 { readID = nil } }
                    }
                }))
                .overlay(alignment: .topLeading) {
                    // replies not heard that have landed out of sight above (over
                    // the list's own column when there are two)
                    if newerAbove > 0, readID == nil {
                        note("\(newerAbove) newer above", "arrow.up", dark: true) {
                            if let top = sight.order.first { withAnimation(.easeInOut(duration: 0.6)) { proxy.scrollTo(top.id, anchor: .top) } }
                        }
                        .padding(.top, 4)
                        .frame(width: wide ? (geo.size.width * DeckView.listShare).rounded() : geo.size.width)
                        .transition(.opacity)
                    }
                }
                // the open row scrolled out of sight: Return to spoken reply, in the
                // line above the player's buttons (opening its session first when
                // it is folded away)
                .onChange(of: !hereVisible && readID == nil && here != nil, initial: true) { _, away in
                    listBar.away = away
                    SpokenReturn.shared.offer(away, from: "list") { goToRow(proxy) }
                }
                // two columns: Return to spoken reply sets the list right too
                .onChange(of: wide, initial: true) { _, w in
                    SpokenReturn.shared.twoColumns = w
                    SpokenReturn.shared.alongside["list"] = w ? { goToRow(proxy) } : nil
                }
                // away from the open row with no hand on the list: back after a while
                .task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard !hereVisible, readID == nil || wide, here != nil, deck.shownPlaying,
                              Date().timeIntervalSince(listHandAt) >= FeedFollower.comeBackAfter else { continue }
                        dlog("list: no hand for \(Int(FeedFollower.comeBackAfter)) s, back to the open row")
                        goToRow(proxy)
                        listHandAt = .distantPast
                    }
                }
                // wide enough for two columns: the page leaves its slide and stands
                // at the right; narrower again, the list alone, as before
                .onChange(of: geo.size.width >= DeckView.twoColumns, initial: true) { _, two in
                    if two, readID != nil {
                        glider.timer?.invalidate()
                        drag = nil; slid = 0; readID = nil
                    }
                    if wide != two { wide = two }
                    HaloSpots.shared.setJoined(two)
                }
                .animation(DeckView.fade, value: newerAbove > 0)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { sight.area = $0 }
            }
        }
        // the list runs to the window's edges (its rows keep their margin inside),
        // so the open row's card can run off the right edge
        .padding(.horizontal, -14)
        .frame(minHeight: 120, maxHeight: .infinity)
    }

    private func note(_ text: String, _ symbol: String, dark: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(dark ? Color(hex: 0x1F1E1D) : Theme.accentDeep))
                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
    }

    private func follow(_ proxy: ScrollViewProxy, _ id: String?) {
        // while the page is out too, so the card it runs from follows the voice
        if hereVisible, let id {
            withAnimation(.easeInOut(duration: 0.6)) { proxy.scrollTo(id) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { syncSight() }
    }

    // Back to the open row, the list's shelf and Return to spoken reply: its
    // session opened first if it is folded away, then one glide to it, centred.
    // Where it lands is found first (landing), so a row the lazy list has not
    // built is not glided to a guess and moved again (12/7, Adam: "without
    // overshooting and bouncing back").
    private func goToRow(_ proxy: ScrollViewProxy) {
        guard let here = sight.hereID.flatMap({ id in deck.items.first { $0.id == id } }) else { return }
        if deck.groupBy != .none, collapsed.contains(here.sessionId) { setCollapsed(collapsed.subtracting([here.sessionId])) }
        guard let sv = listBar.scroller else {
            withAnimation(Halo.glide) { proxy.scrollTo(here.id, anchor: .center) }
            return
        }
        landing(of: sv, { proxy.scrollTo(here.id, anchor: .center) }) { y in listGlide.go(sv, to: y) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { syncSight() }
    }

    // SPEAKYSPEAK_DEMO_LISTAT=top|bottom: the list scrolled to its first or last
    // row after it opens, so a still shows the open row's shelf (12/6)
    private func demoHaloScroll(_ proxy: ScrollViewProxy) {
        guard demoScene != nil, let at = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_LISTAT"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            let order = deck.shownOrder
            if let id = at == "top" ? order.first : order.last { proxy.scrollTo(id, anchor: at == "top" ? .top : .bottom) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { syncSight() }
        }
    }

    // what the two notes say, from the rows on screen
    private func syncSight() {
        let visible = sight.hereID.map { sight.ids.contains($0) } ?? true
        if visible != hereVisible { hereVisible = visible }
        // the open row not on screen: which side of the rows on screen it is
        // on, by its place in the list's order, for its shelf
        var side: VerticalEdge?
        if let id = sight.hereID, !sight.ids.contains(id), let i = deck.shownOrder.firstIndex(of: id) {
            let shown = sight.ids.compactMap { deck.shownOrder.firstIndex(of: $0) }
            if let first = shown.min() { side = i < first ? .top : .bottom }
        }
        HaloSpots.shared.setRowSide(sight.hereID, side)
        var n = 0
        if !sight.ids.isEmpty {
            for r in sight.order {
                if sight.ids.contains(r.id) { break }
                if r.counts { n += 1 }
            }
        }
        if n != newerAbove { newerAbove = n }
    }

    // MARK: Read along and back

    private func openRead() {
        // two columns: the page is already beside the list, nothing slides (a
        // slide there left the list column blank; seen in the demo, 12/6)
        if wide { HaloSpots.shared.goReply(); return }
        guard readID == nil, let id = sight.hereID else { return }
        feedReady = true
        place(id)
        drag = nil
        readID = id
        if reduceMotion { slid = 1 } else { glide(to: 1) }
    }

    private func closeRead() {
        guard readID != nil else { return }
        drag = nil
        if reduceMotion { slid = 0; readID = nil; return }
        glide(to: 0) { if slid == 0 { readID = nil } }
    }

    // The slide is stepped by hand, a frame at a time, never by a SwiftUI
    // animation: the page's text is drawn by AppKit, which jumps straight to
    // where an animation ends, so it sat cut off inside the moving card (12/4).
    private func glide(to target: CGFloat, then: (() -> Void)? = nil) {
        glider.timer?.invalidate()
        let from = slid, start = CACurrentMediaTime(), length = 0.34
        glider.timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { timer in
            MainActor.assumeIsolated {
                let k = min(1, (CACurrentMediaTime() - start) / length)
                let eased = 1 - pow(1 - k, 3)
                if k >= 1 {
                    timer.invalidate()
                    slid = target
                    then?()
                } else {
                    slid = from + (target - from) * eased
                }
            }
        }
    }

    // where the playing row's card is, in the list's space
    private func place(_ id: String) {
        let c = sight.row.flatMap { $0.id == id ? ($0.frame.minY - sight.area.minY)...($0.frame.maxY - sight.area.minY) : nil }
        if c != channelSpan { channelSpan = c }
    }

    // the arrow's middle: at the card's middle when the card is on the page's
    // edge, kept clear of the page's ends; else the page's middle
    private func arrowY(top: CGFloat, bottom: CGFloat) -> CGFloat {
        let middle = (top + bottom) / 2
        guard DeckView.arrowAtCard, let c = channelSpan, c.upperBound > top + 16, c.lowerBound < bottom - 16 else { return middle }
        return min(max((max(c.lowerBound, top) + min(c.upperBound, bottom)) / 2, top + 40), bottom - 40)
    }

    // MARK: Rows

    // One list, or each session's replies under its name (By session).
    @ViewBuilder
    private func rows(_ items: [SpeechItem], _ theme: Theme, _ hereID: String?, _ nextID: String?,
                      grouped: Bool, contiguous: Bool) -> some View {
        if grouped {
            let groups = sessionGroups(items, contiguous: contiguous)
            ForEach(groups) { g in
                let muted = deck.mutedSessions.contains(g.key)
                let folded = collapsed.contains(g.key)
                // a folded or muted session shows only its header, and the open row
                // if it is in there, so you always see where the voice is
                let shown = muted || folded ? g.items.filter { $0.id == hereID } : g.items
                let thread = Thread.of(shown.map { ($0.id, $0.sessionId, $0.sessionId) })
                Section {
                    ForEach(shown) { item in
                        row(item, theme, hereID, nextID, grouped: true, thread: thread[item.id] ?? Thread())
                    }
                } header: {
                    SessionHeader(theme: theme, group: g, folded: folded || muted, muted: muted, hereID: hereID,
                                  onToggle: { alone in
                                      // one session open at a time (N1, 12/3): opening one folds
                                      // the rest; folding one folds only it; Option-click is alone
                                      if !folded || alone {
                                          setCollapsed(collapsed.symmetricDifference([g.key]))
                                      } else {
                                          setCollapsed(Set(deck.items.map(\.sessionId)).subtracting([g.key]))
                                      }
                                  })
                }
            }
        } else {
            // One list: a muted session is one line where its newest reply was, "markemark ·
            // muted · 6 replies · Unmute" (Adam, 12/3); the open row always shows
            let muted = items.filter { deck.isSessionMuted($0) && $0.id != hereID }
            let lead = Dictionary(muted.map { ($0.sessionId, $0.id) }, uniquingKeysWith: { a, _ in a })
            // a muted line stands alone: it joins no thread
            let thread = Thread.of(items.compactMap { item in
                !deck.isSessionMuted(item) || item.id == hereID ? (item.id, item.sessionId, item.sessionId)
                    : lead[item.sessionId] == item.id ? (item.id, "muted " + item.id, item.sessionId) : nil
            })
            ForEach(items) { item in
                if !deck.isSessionMuted(item) || item.id == hereID {
                    row(item, theme, hereID, nextID, grouped: false, thread: thread[item.id] ?? Thread())
                } else if lead[item.sessionId] == item.id {
                    MutedLine(theme: theme, item: item, count: muted.filter { $0.sessionId == item.sessionId }.count)
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ item: SpeechItem, _ theme: Theme, _ hereID: String?, _ nextID: String?, grouped: Bool,
                     thread: Thread) -> some View {
        Group {
            if item.id == hereID {
                // two columns: the page is already beside it, so a click takes the
                // page to this reply instead of sliding it in
                OpenRow(theme: theme, item: item, grouped: grouped, thread: thread,
                        bare: readID != nil || wide, onSwitch: { if wide { HaloSpots.shared.goReply() } else { openRead() } })
                    // the halo's box (a few points outside the row), for the halo's ends
                    .onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named("halo")).insetBy(dx: -OpenRow.haloOut, dy: -1)
                    } action: { HaloSpots.shared.setRow(item.id, $0) }
                    .padding(.vertical, 3)
                    // where the page's card runs from: the row's place, kept up to date
                    // while the page is out, so the card follows the row
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { f in
                        sight.row = (item.id, f)
                        if readID != nil { place(item.id) }
                    }
            } else {
                ReplyRow(item: item, isNext: item.id == nextID, sessionMuted: deck.isSessionMuted(item),
                         grouped: grouped, theme: theme, thread: thread)
                    .equatable()
            }
        }
        .id(item.id)
        // the open row above its neighbours, so its halo lies over the line
        // that joins a session's dots; one list only, where no header is pinned
        // that the row could then pass over
        .zIndex(item.id == hereID && !grouped ? 1 : 0)
        .onAppear { sight.ids.insert(item.id); syncSight() }
        .onDisappear {
            sight.ids.remove(item.id)
            if sight.row?.id == item.id { sight.row = nil }
            HaloSpots.shared.dropRow(item.id)
            syncSight()
        }
    }

    private func setCollapsed(_ c: Set<String>) { fold.set(c) }

    // Sessions in the order of their first row here. `contiguous`: only rows
    // next to each other join (the Up next list is in play order, where a
    // session can come round again); otherwise every reply of a session.
    private func sessionGroups(_ rows: [SpeechItem], contiguous: Bool) -> [SessionGroup] {
        var out: [SessionGroup] = []
        var index: [String: Int] = [:]
        for item in rows {
            let k = item.sessionId
            if let i = contiguous ? (out.last?.key == k ? out.count - 1 : nil) : index[k] {
                out[i] = SessionGroup(id: out[i].id, key: k, title: out[i].title, items: out[i].items + [item])
            } else {
                index[k] = out.count
                out.append(SessionGroup(id: item.id, key: k, title: item.title, items: [item]))
            }
        }
        return out
    }
}

// MARK: - Session header (By session)

// Sticky above its session's replies: a chevron, the name, "2 not heard · 5
// replies"; a click folds the session to this header, and opening one folds
// the others (N1, 12/3), so the folded headers are the list of sessions and
// one click moves between them. Right-click holds the rest (M1, 12/3). A
// muted session is only its header, with Muted and Unmute (Adam, 12/3: "a way
// to collapse the sessions ... I'd like to just focus on one session at a
// time"; "when a session is muted, they should disappear from the tracks
// list, other than the one section title").
struct SessionHeader: View {
    @ObservedObject var deck = Deck.shared
    let theme: Theme
    let group: SessionGroup
    let folded: Bool
    let muted: Bool
    let hereID: String?
    // true: this session alone (Option-click), the others stay as they are
    let onToggle: (_ alone: Bool) -> Void

    var body: some View {
        let _ = PerfCount.hit("SessionHeader")
        let first = group.items.first
        HStack(spacing: 6) {
            Image(systemName: muted ? "speaker.slash.fill" : "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(theme.secondary)
                .rotationEffect(.degrees(folded ? 0 : 90))
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(group.title)
                        .font(.system(size: Theme.fs(12.5), weight: .semibold))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                    Text(status)
                        .font(.system(size: Theme.fs(10)).monospacedDigit())
                        .foregroundStyle(notHeard > 0 && !muted ? Theme.accentDeep : theme.secondary)
                        .lineLimit(1)
                }
                // folded: what it said last, so a folded session still tells you what is new
                if folded, !muted, let first {
                    Text(first.preview)
                        .font(.system(size: Theme.fs(10.5)))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if muted, let first {
                Button(action: { deck.toggleSessionMute(first) }) {
                    Text("Unmute")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.accentDeep)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Unmute \(group.title)")
            }
        }
        .padding(.vertical, 5)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.bg)
        .contentShape(Rectangle())
        // Option-click opens or folds this one alone and leaves the others be
        .onTapGesture { if !muted { onToggle(NSEvent.modifierFlags.contains(.option)) } }
        // what the header's own ⋯ held until 12/3 (M1: a header is the fold
        // arrow, the name and the counts)
        .contextMenu {
            if !muted {
                Button(folded ? "Expand" : "Collapse") { onToggle(false) }
            }
            if let first {
                Button("Play this session next") { deck.playGroupNext(group.key) }
                    .disabled(muted || !group.items.contains { $0.state == .queued })
                Button(muted ? "Unmute this session" : "Mute this session") { deck.toggleSessionMute(first) }
            }
            Divider()
            Button("Remove this session's waiting replies") { deck.removeQueued(groupKey: group.key, byHand: true) }
                .disabled(!group.items.contains { $0.state == .queued })
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(group.title), \(status)\(muted ? "" : folded ? ", collapsed" : ", expanded")")
        .accessibilityAction(named: folded ? "Expand" : "Collapse") { if !muted { onToggle(false) } }
    }

    private var notHeard: Int { group.items.filter { $0.state == .queued && $0.id != hereID }.count }

    private var status: String {
        if muted { return "Muted" }
        let n = group.items.count
        let replies = n == 1 ? "1 reply" : "\(n) replies"
        return notHeard > 0 ? "\(notHeard) not heard · \(replies)" : "all heard · \(replies)"
    }
}

// MARK: - A row

// The dot, and the line that joins it to the replies of the same session
// just above and below: filled is not heard, hollow is heard, each session in
// its own colour (Adam, 12/4, round 3: "when it's, like, two that are
// identical, they should have a connection line. But then they're not
// identical, they should be on their own"). The iPhone's RowDot is the same.
struct RowDot: View {
    enum Kind { case notHeard, heard, muted, here }
    let theme: Theme
    let kind: Kind
    var thread = Thread()
    var live = false   // the open row while its reply sounds: the halo breathes with the voice
    static let mid: CGFloat = 14.5   // the dot's middle, from the row's top

    var body: some View {
        let _ = PerfCount.hit("RowDot")
        let tint = thread.tint
        ZStack(alignment: .top) {
            // through the rows' gaps too, so a line never breaks between two replies
            if thread.up { line(tint).frame(height: RowDot.mid + 4).offset(y: -4) }
            if thread.down { line(tint).frame(maxHeight: .infinity).padding(.top, RowDot.mid).padding(.bottom, -4) }
            Group {
                switch kind {
                case .notHeard: Circle().fill(tint).frame(width: 7, height: 7)
                // a tick in the session's colour: played at a glance, without
                // telling colours apart (Adam's pick A, 12/5; a hollow dot until then)
                case .heard: Image(systemName: "checkmark").font(.system(size: 8, weight: .heavy)).foregroundStyle(tint)
                    .frame(width: 11, height: 11).background(theme.bg)
                case .muted: Image(systemName: "speaker.slash.fill").font(.system(size: 7.5)).foregroundStyle(theme.secondary)
                    .frame(width: 11, height: 11).background(theme.bg)
                case .here: Circle().fill(tint).frame(width: 7, height: 7)
                    .background(MeterReader { m in
                        Circle().fill(tint.opacity(0.28)).frame(width: 14, height: 14)
                            .scaleEffect(1 + 0.55 * (live ? m.level : 0))
                    })
                }
            }
            .padding(.top, RowDot.mid - (kind == .muted || kind == .heard ? 5.5 : 3.5))
        }
        .frame(width: 26)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityHidden(true)
    }

    private func line(_ tint: Color) -> some View {
        Rectangle().fill(SessionTint.line(thread.hex, bg: theme.bgHex)).frame(width: 1.2)
    }
}

// Where a row stands among its neighbours: its session's colour, and whether
// the rows above and below are the same session.
struct Thread: Equatable {
    var tint: Color = Theme.accent
    var hex: UInt32 = 0xD97757
    var up = false
    var down = false

    // from the rows in the order they show (id, session key to join on, session id for the colour)
    static func of(_ shown: [(id: String, key: String, session: String)]) -> [String: Thread] {
        var out: [String: Thread] = [:]
        for (i, r) in shown.enumerated() {
            out[r.id] = Thread(tint: SessionTint.of(r.session), hex: SessionTint.hex(r.session),
                               up: i > 0 && shown[i - 1].key == r.key,
                               down: i + 1 < shown.count && shown[i + 1].key == r.key)
        }
        return out
    }
}

// "12:05 PM · 2:31" in light grey at a row's right: when it was written, and
// how long it plays (Adam, 12/4, round 3: "It should say the time and then the
// duration ... if it's right justified, it would look better")
struct RowTime: View {
    let item: SpeechItem
    let theme: Theme
    var body: some View {
        let _ = PerfCount.hit("RowTime")
        Text(whenAndLength(item.created, AudioLength.of(item)))
            .font(.system(size: Theme.fs(9.5)).monospacedDigit())
            .foregroundStyle(theme.secondary)
            .lineLimit(1)
            .fixedSize()
    }
}

struct NextTag: View {
    var body: some View {
        Text("NEXT")
            .font(.system(size: 7.5, weight: .bold))
            .kerning(0.5)
            .foregroundStyle(Theme.accentDeep)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.6), lineWidth: 1))
            .fixedSize()
            .accessibilityLabel("Plays next")
    }
}

func openInClaude(_ item: SpeechItem) -> URL? {
    // a link with a real session id (a hook of 11/30 could write a bare one)
    guard let link = item.link, link.count > 40, link.hasPrefix("https://claude.ai/code/session_") else { return nil }
    return URL(string: link)
}

// Holds no observed model and compares equal on what it draws, so a change
// elsewhere in the deck redraws no row (the iPhone's ReplyRow does the same).
struct ReplyRow: View, Equatable {
    private var deck: Deck { Deck.shared }
    let item: SpeechItem
    let isNext: Bool
    let sessionMuted: Bool
    // grouped rows sit under a session header that already carries the title
    let grouped: Bool
    let theme: Theme
    var thread = Thread()
    @State private var hover = false
    // demo staging pins one row's hover state so screenshots show the actions
    private var effHover: Bool { hover || item.id == Deck.demoHoverID }

    var body: some View {
        let _ = PerfCount.hit("ReplyRow")
        let heard = item.state == .done
        let muted = sessionMuted && !heard
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !grouped {
                        Text(item.title)
                            .font(.system(size: Theme.fs(12.5), weight: .semibold))
                            .foregroundStyle(theme.text)
                            .lineLimit(1)
                    }
                    if isNext && !muted && !heard { NextTag() }
                    Spacer(minLength: 4)
                    // one time, at the right, and how long it plays; the remove
                    // button takes its place while the pointer is on the row
                    RowTime(item: item, theme: theme).opacity(effHover ? 0 : 1)
                }
                Text(item.preview)
                    .font(.system(size: Theme.fs(11)))
                    .foregroundStyle(theme.rtext)
                    .lineLimit(1)
            }
            // played fades well back, so what is still to come stands out (pick A,
            // 12/5; Adam's heardOp since the halo, 12/5)
            .opacity(heard ? theme.heardOp : muted ? 0.5 : 1)
            // One VoiceOver stop per row, and the hover-revealed buttons, which do
            // not exist until a pointer arrives, as custom actions.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(axRowLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { deck.tapRow(item) }
            .accessibilityAction(named: sessionMuted ? "Unmute this session" : "Mute this session") { deck.toggleSessionMute(item) }
            .accessibilityAction(named: "Remove from the queue") { deck.removeByHand([item], "Remove Reply") }
            .accessibilityAction(named: heard ? "Mark as not heard" : "Mark as heard") {
                if heard { deck.markUnheard(item) } else { deck.markHeard(item) }
            }
        }
        .overlay(alignment: .topTrailing) {
            if effHover {
                Button(action: { deck.removeByHand([item], "Remove Reply") }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove")
                .hoverHint("Remove")
                .accessibilityLabel("Remove \(item.title) from the queue")
            }
        }
        .padding(.vertical, 6)
        .padding(.leading, 26)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .leading) { RowDot(theme: theme, kind: muted ? .muted : heard ? .heard : .notHeard, thread: thread) }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(effHover ? theme.hover : .clear))
        .contentShape(Rectangle())
        .onTapGesture { deck.tapRow(item) }
        .help(deck.shownPlaying ? "Click to play it now" : "Click to read it; press play to hear it")
        .onHover { inside in
            hover = inside
            // the hover buttons vanish with the row highlight, so their
            // hint can be left stranded: clear it on the way out
            if !inside, deck.hint == "Remove" {
                deck.hint = ""
            }
        }
        // the same row actions as the iPhone's hold menu
        .contextMenu {
            Button("Play now") { deck.play(item) }
            if let url = openInClaude(item) {
                Button("Open in Claude") { NSWorkspace.shared.open(url) }
            }
            Divider()
            if heard {
                Button("Mark as not heard") { deck.markUnheard(item) }
            } else {
                Button("Mark as heard") { deck.markHeard(item) }
            }
            Button("Play this session next") { deck.playGroupNext(deck.groupKey(item)) }
                .disabled(deck.groupBy == .none)
            Button(sessionMuted ? "Unmute this session" : "Mute this session") { deck.toggleSessionMute(item) }
            Divider()
            Button("Remove") { deck.removeByHand([item], "Remove Reply") }
        }
    }

    static func == (a: ReplyRow, b: ReplyRow) -> Bool {
        a.item == b.item && a.isNext == b.isNext && a.sessionMuted == b.sessionMuted
            && a.grouped == b.grouped && a.theme == b.theme && a.thread == b.thread
    }

    // spoken row summary: state first, then what it is
    private var axRowLabel: String {
        let state: String
        switch item.state {
        case .playing: state = "Now playing"
        case .done:    state = "Heard"
        case .queued:  state = sessionMuted ? "Muted session, will not play" : isNext ? "Plays next" : "Not heard"
        }
        return "\(state). \(item.title). \(item.preview)"
    }
}

// One list: a muted session's replies, folded to one line.
struct MutedLine: View {
    let theme: Theme
    let item: SpeechItem     // the session's newest reply
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(item.title)
                .font(.system(size: Theme.fs(12.5), weight: .semibold))
                .foregroundStyle(theme.text.opacity(0.6))
                .lineLimit(1)
            Text("· muted · \(count == 1 ? "1 reply" : "\(count) replies")")
                .font(.system(size: Theme.fs(10)).monospacedDigit())
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(action: { Deck.shared.toggleSessionMute(item) }) {
                Text("Unmute")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.accentDeep)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.6), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Unmute \(item.title)")
        }
        .padding(.vertical, 6)
        .padding(.leading, 26)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .leading) { RowDot(theme: theme, kind: .muted, thread: Thread(tint: SessionTint.of(item.sessionId))) }
    }
}

// MARK: - The open row

// The reply being spoken (or the last one played), open in place: its name
// and time, then its words with the sentence being spoken lit (O1, Adam's
// pick, 12/3). Nothing else sits on it: the YOU ARE HERE pill, the Read along
// button and the speaker went (Y1, R1, M1, 12/3), since the tint, the dot and
// the lit sentence already mark the row, and a click on it reads along. By
// session its name is the header right above, so the row shows only the time.
// The read-along it opens is ReadFeed, every reply on one page (12/5).
struct OpenRow: View {
    @ObservedObject var deck = Deck.shared
    let theme: Theme
    let item: SpeechItem
    let grouped: Bool
    var thread = Thread()
    // the read-along is out: the arrow that opens it is hidden
    var bare = false
    static let haloOut: CGFloat = 4
    let onSwitch: () -> Void

    var body: some View {
        let _ = PerfCount.hit("OpenRow")
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !grouped {
                    Text(item.title)
                        .font(.system(size: Theme.fs(12.5), weight: .semibold))
                        .foregroundStyle(theme.playTitle)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                RowTime(item: item, theme: theme)
            }
            // the pill is gone, the words stay for VoiceOver: a jumpable heading
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("You are here. \(item.title)")
            .accessibilityAddTraits(.isHeader)
            HStack(spacing: 2) {
                SpokenTicker(item: item, theme: theme)
                // an arrow at its right says it opens (Adam's drawing, 12/5), the twin
                // of the arrow that leads back from the page; inside the halo now
                Image(systemName: "chevron.compact.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.accentDeep)
                    .frame(width: 10)
                    .opacity(bare ? 0 : 1)
                    .accessibilityHidden(true)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 8)
        .padding(.leading, 26)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(alignment: .leading) {
            RowDot(theme: theme, kind: .here, thread: thread,
                   live: deck.shownPlaying && item.id == deck.shownID)
        }
        // the halo, on the plain ground: no tint, no lifted card (Adam, 12/5).
        // A few points outside the row, so the dot and the words have air in it;
        // on top of the row, as the halo tool draws it, so the session's line
        // stops at the outline instead of running across it.
        // HaloInPlace: it steps aside when the list's edge cuts the row (the
        // list's HaloEnd draws it then) and when two columns share one outline
        .overlay { HaloInPlace(end: .row).padding(.horizontal, -OpenRow.haloOut).padding(.vertical, -1) }
        .contentShape(Rectangle())
        .onTapGesture { onSwitch() }
        // the pointer hint stands in for the old button's words (R1, 12/3)
        .help("Click to read along: every reply on one page, the spoken sentence lit")
        .onHover { inside in
            if inside { deck.hint = "Show the text" }
            else if deck.hint == "Show the text" { deck.hint = "" }
        }
        .accessibilityAction(named: "Show the text") { onSwitch() }
        .contextMenu {
            if item.state == .done {
                Button("Play now") { deck.play(item) }
                Button("Mark as not heard") { deck.markUnheard(item) }
            }
            Button("Show the text") { onSwitch() }
            if let url = openInClaude(item) {
                Button("Open in Claude") { NSWorkspace.shared.open(url) }
            }
            Divider()
            Button("Play this session next") { deck.playGroupNext(deck.groupKey(item)) }
                .disabled(deck.groupBy == .none || !deck.items.contains { $0.sessionId == item.sessionId && $0.state == .queued })
            Button(deck.isSessionMuted(item) ? "Unmute this session" : "Mute this session") { deck.toggleSessionMute(item) }
            Divider()
            Button("Remove") { deck.removeByHand([item], "Remove Reply") }
        }
    }
}

// A two-finger sideways swipe on the trackpad: on the list, right to left
// brings the read-along in; on the page, left to right takes it back. Reported
// as it moves (dx: how far the fingers went, right is positive), so the page
// follows the fingers, and swallowed, so the scroll views never see it. Up and
// down passes through.
struct SwipeBack: NSViewRepresentable {
    let open: Bool                 // the page is out
    let canOpen: Bool              // there is a playing row to open
    let onBegin: () -> Bool        // a swipe the right way started: false refuses it
    let onMove: (CGFloat) -> Void
    let onEnd: (Bool) -> Void      // flicked

    func makeNSView(context: Context) -> SwipeView { SwipeView() }
    func updateNSView(_ v: SwipeView, context: Context) {
        v.open = open; v.canOpen = canOpen; v.onBegin = onBegin; v.onMove = onMove; v.onEnd = onEnd
    }

    final class SwipeView: NSView {
        var open = false
        var canOpen = false
        var onBegin: () -> Bool = { false }
        var onMove: (CGFloat) -> Void = { _ in }
        var onEnd: (Bool) -> Void = { _ in }
        private var monitor: Any?
        private var dx: CGFloat = 0
        private var last: CGFloat = 0
        private var decided = false
        private var tracking = false
        private var opening = false
        private var ours = false      // the swipe just taken: its momentum is swallowed too

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                self?.handle(e) ?? e
            }
        }

        private func handle(_ e: NSEvent) -> NSEvent? {
            guard e.window === window, e.hasPreciseScrollingDeltas else { return e }
            // the momentum after a swipe we took is ours too
            if e.momentumPhase != [] { return ours ? nil : e }
            if e.phase == .began || e.phase == .mayBegin {
                dx = 0; last = 0; decided = false; tracking = false; ours = false
                if !(open || canOpen) || !bounds.contains(convert(e.locationInWindow, from: nil)) { decided = true }
            }
            if e.phase == .ended || e.phase == .cancelled {
                guard tracking else { return e }
                tracking = false
                ours = true
                onEnd(opening ? last < -5 : last > 5)
                return nil
            }
            guard !(decided && !tracking) else { return e }
            // which way the fingers went, whichever way scrolling is set
            let fx = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
            let fy = e.scrollingDeltaY
            if !decided {
                if abs(fx) + abs(fy) < 1.5 { return e }
                decided = true
                guard abs(fx) > abs(fy) * 1.4 else { return e }
                opening = !open
                guard opening ? fx < 0 : fx > 0 else { return e }
                guard onBegin() else { return e }
                tracking = true
            }
            dx = opening ? min(0, dx + fx) : max(0, dx + fx)
            last = fx
            onMove(dx)
            return nil
        }

        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
}

// MARK: - The bar at the bottom

// What plays next and how many wait, centred in one quiet line; the five
// buttons, centred, the play button highest; then the scrubber with its times,
// between Play One or All at the left and the speed at the right (Adam's idea
// board, 12/7; before, speed at the left and volume at the right). The same on the iPhone
// (Adam's recording of 12/4: "the pause button is nice when it's higher" and
// "this volume and 1.25 button could get moved down here"). Speed and volume
// are the same width, so the bar is symmetric around the play button (12/3).
struct PlayerBar: View {
    @ObservedObject var deck = Deck.shared
    @ObservedObject private var hintText = HintText.shared
    @ObservedObject private var spoken = SpokenReturn.shared
    let theme: Theme
    var reading = false   // the read-along is out: the next line says what comes next

    var body: some View {
        let _ = PerfCount.hit("PlayerBar")
        VStack(spacing: 4) {
            // centred in the grey band between the page's edge and the buttons
            // (Adam, 12/5: "should be centered more nicely in that gray space
            // between the play button and the edge of the viewer"); it sat 23 pt
            // under the edge and 6 pt over the play button
            nextLine
                .offset(y: reading ? -8 : 0)   // in the list there is no page edge to centre against
            HStack(spacing: 12) {
                transportButton("backward.end.fill") { deck.backTrack() }
                    .accessibilityLabel("Restart this reply, or go back one")
                    .hoverHint("Restart · back one reply")
                transportButton("gobackward.10") { deck.skip(-10) }
                    .accessibilityLabel("Back 10 seconds")
                    .hoverHint("Back 10 seconds")
                playButton
                transportButton("goforward.10") { deck.skip(10) }
                    .accessibilityLabel("Forward 10 seconds")
                    .hoverHint("Forward 10 seconds")
                transportButton("forward.end.fill") { deck.playNext() }
                    .accessibilityLabel(deck.hasQueued ? "Play next" : "Skip")
                    .hoverHint(deck.hasQueued ? "Skip to the next reply" : "Skip: stop this reply")
                    .disabled(!deck.shownPlaying && !deck.hasQueued)
                    .opacity(!deck.shownPlaying && !deck.hasQueued ? 0.35 : 1)
            }
            .frame(maxWidth: .infinity)
            // speed, the line and volume with the same gap between each, whatever
            // the speed's width (Adam, 12/5: "these things should all have equal
            // distance from each other whenever they're at different widths")
            HStack(alignment: .top, spacing: 12) {
                playModeButton
                VStack(spacing: 0) {
                    Scrubber(theme: theme)
                    HStack {
                        MeterReader { m in
                            Text(fmtTime(m.progress))
                        }
                        Spacer()
                        MeterReader { m in
                            Text("-" + fmtTime(max(0, deck.duration - m.progress)))
                        }
                    }
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(theme.secondary)
                    .padding(.top, -4)
                }
                speedMenu
            }
        }
    }

    // "Next: everething 11:53 AM", centred over the buttons, only while the
    // read-along is out: in the list the next row says it (Adam, 12/4). A
    // hovered control's hint, the microphone wait, speech off or mute take its
    // place in either. The line keeps its height, so nothing jumps.
    private var nextLine: some View {
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Group {
                if !hintText.text.isEmpty {
                    Text(hintText.text).font(.system(size: 10.5).italic())
                } else if let wait = deck.micWaitLine {
                    Text(wait).font(.system(size: 10.5).italic()).help(wait)
                } else if !deck.enabled {
                    Text("Speech is off. New replies won't be spoken.")
                } else if deck.muted {
                    Text("Muted. New replies wait here.")
                } else if deck.waitingForNext {
                    Text("Waiting for the next reply. It plays when it lands.").foregroundColor(Theme.accentDeep)
                } else if deck.holding, !deck.isPlaying, !deck.isPausedMidItem {
                    if deck.playOne {
                        Text(deck.hasQueued ? "Played one. Press play for the next." : "Played one. New replies wait here.")
                    } else {
                        Text(deck.hasQueued ? "Paused. New replies wait until you press play." : "Paused. New replies wait here.")
                    }
                } else if !reading {
                    Text(" ")
                } else if let next = deck.autoNext {
                    Text("Next: ") + Text(next.title).font(.system(size: 11, weight: .semibold)).foregroundColor(theme.text.opacity(0.8))
                        + Text("  ") + Text(next.created, style: .time)
                } else {
                    Text("Nothing waiting. A new reply starts by itself.")
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        }
        .font(.system(size: 10.5))
        .foregroundStyle(theme.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: 16)
        // how many wait, at the list's bottom right, in the line the list leaves
        // empty (Adam, 12/4: "in the bottom right hand corner of the list")
        // (Return to spoken reply floats centred over the list's foot: ReturnPill)
        .overlay(alignment: .trailing) {
            let waiting = deck.items.filter { $0.state == .queued && !deck.isSessionMuted($0) }.count
            if !reading, hintText.text.isEmpty, deck.micWaitLine == nil, deck.enabled, !deck.muted, waiting > 0 {
                Text("\(waiting) waiting")
                    .font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(theme.secondary)
            }
        }
    }

    // a chooser, not a cycle (Adam, 12/3: "a little chooser that pops up");
    // "Speed" over the speed, as Adam laid it out on the idea board (12/7)
    private var speedMenu: some View {
        Menu {
            ForEach(Deck.speeds, id: \.self) { r in
                Button { deck.setRate(r) } label: {
                    if r == deck.rate { Label(fmtRate(r), systemImage: "checkmark") } else { Text(fmtRate(r)) }
                }
            }
        } label: {
            // never accent-tinted: a second orange element competed with
            // the play button for attention (Adam, 2026-08-24)
            BarPair(top: "Speed", value: barRate(deck.rate), theme: theme)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .noWindowDrag()
        .help("Playback speed: click to choose")
        .accessibilityLabel("Playback speed")
        .accessibilityValue(fmtRate(deck.rate))
        .hoverHint("Speed: click to choose")
    }

    // Play One or Play All, where the speed was (Adam's idea board, 12/7);
    // since 12/10 a chooser of four, like the speed's: Play all, Play one,
    // Repeat one, Repeat all ("Repeat / One" on the bar)
    private var playModeButton: some View {
        let m = deck.afterReply
        return Menu {
            Section("When a reply ends") {
                ForEach(AfterReply.allCases) { c in
                    Button { deck.setAfterReply(c) } label: {
                        if c == m { Label(c.label + ": " + c.what, systemImage: "checkmark") } else { Text(c.label + ": " + c.what) }
                    }
                }
            }
        } label: {
            BarPair(top: m.top, value: m.value, theme: theme)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .noWindowDrag()
        .help(m.label + ": it " + m.what + ". Click to choose")
        .accessibilityLabel("When a reply ends")
        .accessibilityValue(m.label)
        .hoverHint(m.label + ": " + m.what + " · click to choose")
    }

    private var playButton: some View {
        let waiting = deck.waitingForNext
        let bars = deck.shownPlaying || waiting
        return Button(action: { deck.togglePlay() }) {
            ZStack {
                Circle().fill(LinearGradient(colors: [Theme.accent, Theme.accentDeep],
                                             startPoint: .top, endPoint: .bottom))
                Image(systemName: bars ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(x: bars ? 0 : 1)
            }
            .frame(width: 36, height: 36)
            .modifier(LevelScale())
            .shadow(color: Theme.accent.opacity(0.35), radius: 5, y: 2)
            .waitingRing(waiting)
        }
        .buttonStyle(.plain)
        .help(Deck.playHelp(deck))
        .accessibilityLabel(Deck.playLabel(deck))
        .hoverHint(Deck.playHelp(deck))
    }

    private func transportButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.text.opacity(0.75))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - The spoken text (12/3)
//
// The reply cut into sentences, each with when the voice says it. The times
// come from the manifest's `words` (the warm voice daemon's word timings, the
// same ones the iPhone's read-along uses); a reply without them gets times
// shared out by length over its duration, which is close enough to light the
// right sentence. Read once per reply and kept.
struct ReadSentence: Equatable {
    let text: String
    let start: Double
    let end: Double
}

enum ReadText {
    private static var cache: [String: [ReadSentence]] = [:]

    static func sentences(_ item: SpeechItem, duration: Double) -> [ReadSentence] {
        if let c = cache[item.id] { return c }
        if cache.count > 60 { cache.removeAll() }
        let manifest = item.audioURL.deletingPathExtension().appendingPathExtension("json")
        if let d = try? Data(contentsOf: manifest),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let ws = o["words"] as? [[String: Any]], !ws.isEmpty {
            let out = fromWords(ws)
            if !out.isEmpty { cache[item.id] = out; return out }
        }
        let src = withoutHeading(item.text.isEmpty ? item.preview : item.text)
        var parts: [String] = []
        let ns = src as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .bySentences) { sub, _, _, _ in
            if let t = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { parts.append(t) }
        }
        if parts.isEmpty { parts = [src] }
        guard duration > 0 else {
            // no length yet: shown unlit, and worked out again once it is known
            return parts.map { ReadSentence(text: $0, start: .infinity, end: .infinity) }
        }
        let total = Double(max(1, parts.reduce(0) { $0 + $1.count }))
        var t = 0.0
        let out = parts.map { p -> ReadSentence in
            let d = duration * Double(p.count) / total
            defer { t += d }
            return ReadSentence(text: p, start: t, end: t + d)
        }
        cache[item.id] = out
        return out
    }

    // Tokens come one word or one mark at a time ("speakyspeak", ".",
    // "[11:43", "am", "]"): marks join the word before, and a sentence ends
    // at a full stop, question or exclamation mark.
    // The voice opens with a heading the row already shows: "everething.
    // [10:43 pm]". It is left out of the words (Adam, 12/3: the read-along
    // began "everething. [10:43 pm] The A9+ double lid is printing").
    static func withoutHeading(_ s: String) -> String {
        guard let m = s.firstMatch(of: #/^[^\[\n]{0,80}\[\d{1,2}:\d{2}\s*[ap]\.?m\.?\]\s*/#.ignoresCase()) else { return s }
        return String(s[m.range.upperBound...])
    }

    private static func fromWords(_ all: [[String: Any]]) -> [ReadSentence] {
        // the same heading in the timings: through the time ("[10:43", "pm", "]")
        var ws = all[...]
        let tok = { (w: [String: Any]) in (w["w"] as? String) ?? "" }
        if let open = all.prefix(10).firstIndex(where: { tok($0).hasPrefix("[") }),
           var close = all[open...].prefix(4).firstIndex(where: {
               tok($0).hasSuffix("]") || ["am", "pm"].contains(tok($0).lowercased()) }) {
            if close + 1 < all.count, tok(all[close + 1]) == "]" { close += 1 }
            ws = all[(close + 1)...]
        }
        var out: [ReadSentence] = []
        var buf = ""
        var start: Double?
        var end = 0.0
        func flush() {
            let t = buf.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty, let s = start { out.append(ReadSentence(text: t, start: s, end: end)) }
            buf = ""; start = nil
        }
        for w in ws {
            guard let tok = w["w"] as? String, !tok.isEmpty else { continue }
            let s = (w["s"] as? Double) ?? end
            let e = (w["e"] as? Double) ?? s
            let joins = tok.first.map { ".,;:!?)]}%".contains($0) || $0 == "'" || $0 == "\u{2019}" } ?? false
            if buf.isEmpty || joins || buf.hasSuffix("(") || buf.hasSuffix("[") || buf.hasSuffix("\u{201C}") {
                buf += tok
            } else {
                buf += " " + tok
            }
            if start == nil { start = s }
            end = e
            // a list number ("5.") is not the end of a sentence
            let listNumber = tok == "." && (buf.dropLast().split(separator: " ").last.map { $0.count <= 2 && $0.allSatisfy(\.isNumber) } ?? false)
            if (tok == "." && !listNumber) || tok == "!" || tok == "?" { flush() }
        }
        flush()
        return out
    }

    // the sentence being said at `t`, or nil after the last
    static func index(in sentences: [ReadSentence], at t: Double) -> Int? {
        // between two sentences (a pause), the next one is lit already
        guard let i = sentences.firstIndex(where: { t < $0.end }) else { return nil }
        return sentences[i].start.isFinite ? i : nil
    }
}

// The open row's words (O1, Adam's pick, 12/3): the reply stays still and the
// light moves through it, sentence by sentence, with the sentences around the
// lit one dim. The row is only as tall as the text, up to three lines, and
// keeps that height while the reply plays. The window over the text stays put
// while the lit sentence fits in it; when the voice moves past it, the text
// slides up so the lit sentence starts on the top line. It is one text moving,
// never two crossing: until 12/3 the lit sentence was put first and the old
// and new sentence cross-faded at different places, so they overlapped, and
// three lines were kept free even for a one-line sentence (an empty band). A
// reply that is not playing (the last one played) shows its opening words
// unlit.
struct SpokenLine: View {
    @ObservedObject var deck = Deck.shared
    let item: SpeechItem
    let theme: Theme
    // the width the lines are broken at. A new copy of the row (the read-along's,
    // laid over the row as it grows) starts from the row's last width, so its
    // words are there from its first frame instead of one frame later
    @State private var width: CGFloat
    private static var lastWidth: [String: CGFloat] = [:]

    init(item: SpeechItem, theme: Theme) {
        self.item = item
        self.theme = theme
        _width = State(initialValue: SpokenLine.lastWidth[item.id] ?? 0)
    }

    var body: some View {
        MeterReader { m in
            let live = item.id == deck.shownID
            let all = ReadText.sentences(item, duration: live ? deck.duration : 0)
            let lines = SpokenLines.lines(all, width: width, key: item.id)
            let lit = live ? ReadText.index(in: all, at: m.progress) : nil
            // where the voice is inside the lit sentence, for one too long for the window
            let within: Double = lit.map { i in
                let s = all[i]
                return s.end > s.start ? min(1, max(0, (m.progress - s.start) / (s.end - s.start))) : 0
            } ?? 0
            let past = live && lit == nil && m.progress > 0.1   // after the last sentence
            // equatable: the meter ticks 30 times a second, the words redraw only
            // when the light or the window moves
            SpokenLines(lines: lines, lit: lit,
                        top: SpokenLines.top(lines, lit: lit, within: within, past: past),
                        theme: theme)
                .equatable()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
            width = $0
            if SpokenLine.lastWidth.count > 40 { SpokenLine.lastWidth.removeAll() }
            SpokenLine.lastWidth[item.id] = $0
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.preview)
    }
}

// The open row's words on one line, like every other row, running by with the
// voice: the sentence being said is lit, and the line slides along so the word
// being said stays about a third of the way in (Adam, 12/5: "only show spoken
// text for one single line at a time (like the rest of the list), and the text
// can simply be scrolling by"). It replaced three lines that turned over.
struct SpokenTicker: View {
    @ObservedObject var deck = Deck.shared
    let item: SpeechItem
    let theme: Theme
    @State private var width: CGFloat = 0
    static let font = NSFont.systemFont(ofSize: Theme.fs(12))
    private static var memo: [String: [CGFloat]] = [:]

    // where each sentence starts on the line, and where the line ends
    static func starts(_ all: [ReadSentence], key: String) -> [CGFloat] {
        if let m = memo[key], m.count == all.count + 1 { return m }
        var xs: [CGFloat] = [0]
        var x: CGFloat = 0
        for s in all {
            x += ((s.text + " ") as NSString).size(withAttributes: [.font: font]).width
            xs.append(x)
        }
        if memo.count > 40 { memo.removeAll() }
        memo[key] = xs
        return xs
    }

    var body: some View {
        // The sentence being said, on one line, still; the next one fades in as
        // the voice reaches it, and a sentence too long for the line shows its
        // second half once the voice is past the middle (Adam, 12/5: the running
        // line still looked choppy, "if we can't get it smooth ... we need to
        // simply keep it static or just change to the spoken sentence"). It
        // keeps pace at any speed because it follows the voice's own place.
        MeterReader { m in
            let live = item.id == deck.shownID
            let all = ReadText.sentences(item, duration: live ? deck.duration : 0)
            let lit = live ? ReadText.index(in: all, at: m.progress) : nil
            let i = lit ?? (live && m.progress > 0.1 ? all.count - 1 : 0)
            let late: Bool = lit.map { i in
                let s = all[i]
                return s.end > s.start && (m.progress - s.start) / (s.end - s.start) > 0.5
            } ?? false
            SpokenSentence(text: all.isEmpty ? item.preview : all[i].text, late: late, lit: lit != nil, theme: theme)
                .equatable()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 17)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.preview)
    }
}

// one sentence on one line; drawn again only when the sentence or its half changes
struct SpokenSentence: View, Equatable {
    let text: String
    let late: Bool
    let lit: Bool
    let theme: Theme
    var body: some View {
        let key = text + (late ? "#2" : "")
        ZStack(alignment: .leading) {
            Text(text)
                .font(.system(size: Theme.fs(12)))
                // the playing row's words while it is said (Adam's playText, 12/5)
                .foregroundStyle(lit ? theme.playText : theme.secondary)
                .lineLimit(1)
                .truncationMode(late ? .head : .tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(key)
                .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.35), value: key)
    }
}

// the whole reply on one line, the sentence being said lit; drawn again only
// when the light moves
struct TickerWords: View, Equatable {
    let all: [ReadSentence]
    let lit: Int?
    let theme: Theme
    var body: some View {
        all.enumerated().reduce(Text("")) { t, e in
            // the sentence being said a soft white, not the full text colour (Adam,
            // 12/5: "not so white, it's too bright, it's too distracting to have
            // playing all the time"); the card's tint already says which reply
            t + Text(e.element.text + " ").foregroundColor(e.offset == lit ? theme.playText : theme.secondary)
        }
        .font(.system(size: Theme.fs(12)))
        .lineLimit(1)
    }
}

struct SpokenLines: View, Equatable {
    // one piece of a line: which sentence it belongs to, and its words
    struct Run: Equatable { let sentence: Int; let text: String }
    typealias Line = [Run]

    let lines: [Line]
    let lit: Int?
    let top: Int
    let theme: Theme

    static let shown = 3
    static let lineHeight: CGFloat = 17
    private static let font = NSFont.systemFont(ofSize: Theme.fs(12))

    static func == (a: SpokenLines, b: SpokenLines) -> Bool {
        a.lit == b.lit && a.top == b.top && a.theme == b.theme && a.lines == b.lines
    }

    var body: some View {
        let n = min(Self.shown, lines.count)
        // The box is as wide as the row gives and as tall as the lines shown;
        // the lines lie over it, so their own widths never widen the row (a
        // narrower window then lays them out again at its width).
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: CGFloat(n) * Self.lineHeight)
            .overlay(alignment: .topLeading) { column }
            .clipped()
            // the light fades from sentence to sentence (Adam, 12/3: "fades across
            // instead of jumping"), and one curve moves the light and the window,
            // so a move of both stays one move
            .animation(.easeInOut(duration: 0.6), value: [lit ?? -1, top])
    }

    private var column: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { i in
                // Each sentence's piece of a line is drawn once dim and once lit,
                // and the light is only the lit copy's opacity and its wash's, so no
                // text is ever re-made while the window moves. Re-made text (one
                // attributed text per line, or a piece whose colour changed) is
                // animated by SwiftUI on its own: the wash slid across the line out
                // of step with the words, and lines drifted over each other in the
                // slide (all three seen in recordings, 12/3).
                HStack(spacing: 0) {
                    ForEach(lines[i].indices, id: \.self) { j in
                        let r = lines[i][j]
                        let on = r.sentence == lit
                        Text(r.text)
                            .foregroundStyle(lit == nil ? theme.secondary : theme.secondary.opacity(0.85))
                            .opacity(on ? 0 : 1)
                            .overlay(alignment: .leading) {
                                Text(r.text).foregroundStyle(theme.litText).opacity(on ? 1 : 0)
                            }
                            .font(.system(size: Theme.fs(12)))
                            .lineLimit(1)
                            .fixedSize()
                            .background(theme.litBg.opacity(on ? 1 : 0))
                    }
                }
                .frame(height: Self.lineHeight, alignment: .leading)
            }
        }
        .offset(y: -CGFloat(top) * Self.lineHeight)
    }

    // The reply's lines at this width, broken by Core Text with the font the
    // row draws in, so each line is known and the window can move by whole
    // lines. Kept per reply and width.
    private static var cache: [String: [Line]] = [:]

    static func lines(_ sentences: [ReadSentence], width: CGFloat, key: String) -> [Line] {
        guard width > 20, !sentences.isEmpty else { return [] }
        let k = "\(key)|\(Int(width))|\(sentences.count)|\(sentences.first?.text.count ?? 0)"
        if let c = cache[k] { return c }
        if cache.count > 40 { cache.removeAll() }
        // where each sentence starts in the joined text (UTF-16, as Core Text counts)
        var starts: [Int] = []
        var joined = ""
        for s in sentences {
            starts.append((joined as NSString).length)
            joined += s.text + " "
        }
        let ns = joined as NSString
        let attr = NSAttributedString(string: joined, attributes: [.font: font])
        let ts = CTTypesetterCreateWithAttributedString(attr)
        var out: [Line] = []
        var at = 0
        // a hair narrower than the row, so SwiftUI never needs to wrap or cut a line
        let w = Double(width) - 2
        while at < ns.length {
            var n = CTTypesetterSuggestLineBreak(ts, at, w)
            if n <= 0 { n = ns.length - at }
            var line: Line = []
            var i = at
            while i < at + n {
                let si = (starts.lastIndex { $0 <= i }) ?? 0
                let next = si + 1 < starts.count ? starts[si + 1] : ns.length
                let end = min(next, at + n)
                line.append(Run(sentence: si, text: ns.substring(with: NSRange(location: i, length: end - i))))
                i = end
            }
            out.append(line)
            at += n
        }
        cache[k] = out
        return out
    }

    // The first line the window shows. It moves only when the lit sentence
    // runs past the window, then to the line the sentence starts on, so the
    // text sits still for as long as it can; a sentence longer than the window
    // moves on by a line as the voice gets through it. Never past the last
    // full window, so there is no empty line under the text.
    static func top(_ lines: [Line], lit: Int?, within: Double, past: Bool) -> Int {
        let last = max(0, lines.count - shown)
        guard let lit else { return past ? last : 0 }
        var first: [Int: Int] = [:], final: [Int: Int] = [:]
        for (li, line) in lines.enumerated() {
            for r in line {
                if first[r.sentence] == nil { first[r.sentence] = li }
                final[r.sentence] = li
            }
        }
        var top = 0
        for s in 0...lit {
            guard let a = first[s], let b = final[s] else { continue }
            if b > top + shown - 1 {
                top = a
                if s == lit, b - a + 1 > shown {
                    top = a + min(b - a + 1 - shown, max(0, Int(within * Double(b - a + 1)) - 1))
                }
            }
            // a long sentence the voice has finished leaves the window at its end
            if s < lit, b - a + 1 > shown { top = b - shown + 1 }
        }
        return min(top, last)
    }
}

extension SpokenLine {
    // the lit sentence on an accent wash, earlier ones faded, the rest in `plain`
    static func styled(_ s: [ReadSentence], lit: Int?, theme: Theme,
                       fadedBefore: Int = 0, plain: Color) -> AttributedString {
        var out = AttributedString()
        for (i, x) in s.enumerated() {
            var a = AttributedString(x.text + " ")
            if i == lit {
                a.foregroundColor = theme.litText
                a.backgroundColor = theme.litBg
            } else if i < fadedBefore || (lit.map { i < $0 } ?? false) {
                a.foregroundColor = theme.secondary.opacity(0.75)
            } else {
                a.foregroundColor = plain
            }
            out += a
        }
        return out
    }
}

// Read along on the Mac: the reply as Claude wrote it (paragraphs, numbered
// and bulleted lists, headings, code, tables), the sentence being said lit,
// the text before it dim, the page following the voice. A click on a passage
// moves the voice there. Until 12/3 the page was the spoken copy cut into
// threes, so it opened with "everething. [10:43 pm]", list numbers ran into
// the sentences ("and When it's done: 1. Let the bed cool"), "5." ended a
// sentence, quoted words came out as " WEDGE ", and a click did nothing
// (Adam, 12/3: "formatting is weird and clicking text to move playhead to
// previous point doesn't work"). The parser and the matching of spoken words
// to the page are the iPhone's own (phone/SpeakyPhone/ReadAlong.swift), so
// both read along the same way.
struct ReadWord { let w: String; let s: Double; let e: Double }

// One reply's page and its voice's timings on it, worked out once.
final class ReadPage {
    let doc: MDDoc
    let align: ReadAlignment?
    init(doc: MDDoc, align: ReadAlignment?) { self.doc = doc; self.align = align }

    private static var cache: [String: ReadPage] = [:]

    static func of(_ item: SpeechItem, duration: Double) -> ReadPage {
        if let c = cache[item.id] { return c }
        if cache.count > 300 { cache.removeAll() }   // the feed shows every reply (12/5)
        var md: String?
        var words: [ReadWord] = []
        let manifest = item.audioURL.deletingPathExtension().appendingPathExtension("json")
        if let d = try? Data(contentsOf: manifest),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let m = o["md"] as? String, !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { md = m }
            for w in (o["words"] as? [[String: Any]]) ?? [] {
                guard let t = w["w"] as? String, let s = w["s"] as? Double else { continue }
                words.append(ReadWord(w: t, s: s, e: (w["e"] as? Double) ?? s))
            }
        }
        let spoken = item.text.isEmpty ? item.preview : item.text
        let doc = MDDoc(markdown: md ?? ReadText.withoutHeading(spoken))
        if words.isEmpty {
            // a reply rendered without the warm voice (or before 11/30) has no
            // timings: its spoken words get times shared out by length
            guard duration > 0 else { return ReadPage(doc: doc, align: nil) }   // worked out again once the length is known
            let parts = spoken.split(whereSeparator: \.isWhitespace).map(String.init)
            let total = Double(max(1, parts.reduce(0) { $0 + $1.count + 1 }))
            var t = 0.0
            for p in parts {
                let d = duration * Double(p.count + 1) / total
                words.append(ReadWord(w: p, s: t, e: t + d))
                t += d
            }
        }
        let page = ReadPage(doc: doc, align: words.isEmpty ? nil : ReadAlignment(doc: doc, words: words))
        cache[item.id] = page
        return page
    }
}

// The read-along page is every reply in one feed, in the list's order (newest
// on top), each in its own box: the one playing tinted and lit sentence by
// sentence, the rest plain, all of it to scroll and click (Adam, 12/5: "the
// text from each session in the playlist has its text in here too so you can
// actually basically read all the replies from all the sessions from newest
// to oldest ... in one big scrollable, tappable feed"). The page follows the
// voice, into the next reply when it starts, until you scroll it yourself;
// then "Follow the voice" brings it back.
// How the read-along page follows the voice (12/6, after Adam's video of build
// 631: "weird and slow and jerky and it keeps moving to the wrong spots ...
// should be smooth and intuitive and easy and natural"). Until then each new
// passage started a SwiftUI scroll animation: a reply's top went near the
// page's top but its passages a third of the way down, so the second passage
// of every reply threw the page down by a third of the window; a lazy page
// drew those animations at 35 to 45 frames a second with stalls; and a glide
// under way when the next one started was cut off and restarted.
//
// Since 12/7 (Adam's iPad screenshots, the same rules as the iPad): a reply
// that starts is set with its own line at the page's top; the page then stays
// still while the lit passage is in the top three quarters, and when it runs
// lower glides it back up to a third of the way down. A hand on the page lets
// it go; the next reply (3 s or more after the hand) or ten seconds with no
// hand bring it back. The page is moved by this follower, one step
// every frame of the display, on a spring: a new target mid-glide bends the
// motion instead of restarting it, nothing overshoots, and it settles in about
// half a second. A passage taller than a third of the page moves on sentence
// by sentence so the lit sentence never runs off the bottom.
//
// Places come from the passages themselves (their frames on the page, kept
// here as they are laid out), so a page whose replies above are still being
// drawn is caught up with as it changes, frame by frame, instead of landing
// on a guess. A hand on the page, or on its scroll bar, stops it at once.
// Where a scroll would leave a lazy scroll view, found without showing it:
// the scroll is made and laid out at once, read, and undone in the same pass,
// before anything is drawn. The lazy stack builds what is there while it looks,
// so the place is the real one, not a guess from rows it has not built.
private var landingNow = false
func landing(of sv: NSScrollView, _ scroll: @escaping () -> Void, steady: ((NSScrollView) -> Void)? = nil, then: @escaping (CGFloat) -> Void) {
    // at the start of the next pass, never inside one SwiftUI is drawing: there
    // its own scroll could be made after the put-back below and be shown
    DispatchQueue.main.async {
        // a look asked for while another is under way (the page built there
        // asked for its own) waits for it
        guard !landingNow else { landing(of: sv, scroll, steady: steady, then: then); return }
        landingNow = true
        defer { landingNow = false }
        let o = sv.contentView.bounds.origin
        scroll()
        sv.window?.layoutIfNeeded()
        let y = sv.contentView.bounds.origin.y
        putBack(sv, o)
        // SwiftUI keeps a scrollTo and makes it again as the pass ends, so it is
        // undone once more just before the screen is drawn (Core Animation draws
        // at order 2,000,000; SwiftUI has made it again by 1,999,000), and only
        // then does the glide start
        let ob = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 1_999_000) { _, _ in
            putBack(sv, o)
            // the look drew rows there, and the lazy stack now guesses the rows it
            // has not drawn at another height: what is on show may have moved
            if let steady { sv.window?.layoutIfNeeded(); steady(sv) }
            then(y)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), ob, .commonModes)
    }
}
func putBack(_ sv: NSScrollView, _ o: NSPoint) {
    guard abs(sv.contentView.bounds.origin.y - o.y) > 0.5 else { return }
    sv.contentView.scroll(to: o)
    sv.reflectScrolledClipView(sv.contentView)
}

// A glide of a scroll view to a place, frame by frame on the display's clock:
// a spring that starts from rest and settles without passing the place (12/7,
// Adam: "brings both back into view smoothly without overshooting and bouncing
// back"; until then a far glide landed on SwiftUI's guess and a second move
// set it right). A hand on the scroll view stops it.
final class ScrollGlide {
    private weak var sv: NSScrollView?
    private var link: CADisplayLink?
    private var goal: CGFloat = 0, y: CGFloat = 0, v: CGFloat = 0
    private var lastTime: CFTimeInterval = 0
    private var lastSet: CGFloat?

    func go(_ sv: NSScrollView, to g: CGFloat) {
        if self.sv !== sv { link?.invalidate(); link = nil; self.sv = sv }
        let insets = sv.contentView.contentInsets
        let lo = -insets.top
        let hi = max(lo, (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.height + insets.bottom)
        goal = min(max(g, lo), hi)
        y = sv.contentView.bounds.origin.y; v = 0; lastSet = y; lastTime = 0
        if link == nil {
            let l = sv.displayLink(target: Tick(self), selector: #selector(Tick.step(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        }
        link?.isPaused = false
    }
    func stop() { link?.isPaused = true; v = 0 }

    private final class Tick: NSObject {
        weak var owner: ScrollGlide?
        init(_ o: ScrollGlide) { owner = o }
        @objc func step(_ l: CADisplayLink) { if let owner { owner.step(l) } else { l.invalidate() } }
    }

    private func step(_ l: CADisplayLink) {
        guard let sv else { l.isPaused = true; return }
        let actual = sv.contentView.bounds.origin.y
        // the lazy stack built rows of another height above the ones on show and
        // moved the scroll to keep them still: go on from there, at the same speed
        // (a hand stops the glide: the list's ScrollWatch)
        if let s = lastSet, abs(s - actual) > 1 { y = actual }
        let dt = lastTime == 0 ? 1.0 / 60 : min(1.0 / 30, max(1.0 / 240, l.timestamp - lastTime))
        lastTime = l.timestamp
        let w = FeedFollower.omega
        v += CGFloat(w * w * Double(goal - y) - 2 * w * Double(v)) * CGFloat(dt)
        y += v * CGFloat(dt)
        let done = abs(goal - y) < 0.5 && abs(v) < 6
        if done { y = goal }
        sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.origin.x, y: y))
        sv.reflectScrolledClipView(sv.contentView)
        lastSet = y
        if done { stop() }
    }
}

final class FeedFollower {
    static let line: CGFloat = 0.33          // where a passage that ran low is brought back to, as a share of the page
    static let headLine: CGFloat = 0.02      // a reply that starts: its own line at the page's top
    static let lowest: CGFloat = 0.75        // the passage being read may run down to here before the page moves
    static let comeBackAfter: TimeInterval = 10   // seconds with no hand before the page goes back to the voice
    static let head = -1                     // the reply's own line, kept with its passages
    static let omega: Double = 9             // the spring: settles in about 0.5 s, never overshoots

    weak var scroller: NSScrollView? { didSet { if scroller !== oldValue { link?.invalidate(); link = nil } } }
    // each passage's top and height in the page's own coordinates (y from the
    // feed's top), for the replies that can be followed: the one on show and the one sounding
    private var places: [String: [Int: (top: CGFloat, height: CGFloat)]] = [:]
    private var target: (reply: String, block: Int?, share: CGFloat)?
    // where the target's place was found (landing) while the page has not drawn
    // it here: the page glides toward this until the passage is drawn again
    private var estimate: CGFloat?
    // not animated: the page is put on the line each frame until then, so it
    // keeps up with passages still being laid out (a reply landing above)
    private var jumpUntil: CFTimeInterval = 0
    private var y: CGFloat = 0, v: CGFloat = 0
    private var lastSet: CGFloat?
    private var lastTime: CFTimeInterval = 0
    private var link: CADisplayLink?
    private var ticks = 0, wokeAt: CFTimeInterval = 0   // for the probe

    // A passage was laid out: `frame` is in the page's own space ("readDoc"),
    // so its place holds while the page scrolls (12/7: it was in the scroll
    // view's space plus the scroll, and during a fast glide the two were read a
    // frame apart, so the page settled a passage's height off)
    func place(_ reply: String, _ block: Int, _ frame: CGRect) {
        guard let sv = scroller else { return }
        let top = frame.minY
        // A reply landed above (newest on top) and pushed this one down the page
        // with a jerk, and the follower then glided it back (Adam's iPad, 12/7:
        // "when new replies come in, they shouldn't cause anything to jerkily
        // move"). Its own line moved in the page by d: the page moves by d too,
        // in the same pass, so nothing on screen moves. Only while following:
        // a hand scrolling up through replies not drawn yet must not be fought.
        // (not during a glide to a found place: there the page builds the replies
        // it passes, and the reply's line moves because they did, not one landing)
        if block == FeedFollower.head, reply == target?.reply, estimate == nil, let old = places[reply]?[block]?.top, abs(top - old) > 0.5 {
            // everything from this line down moved with it: its passages say so
            // one by one, a moment later, and the page must not chase the old ones
            let d = top - old
            for (r, blocks) in places {
                for (b, p) in blocks where p.top >= old - 1 { places[r]?[b] = (p.top + d, p.height) }
            }
            let o = sv.contentView.bounds.origin
            let insets = sv.contentView.contentInsets
            let lo = -insets.top
            let hi = max(lo, (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.height + insets.bottom)
            let ny = min(max(o.y + (top - old), lo), hi)
            if abs(ny - o.y) > 0.5 {
                sv.contentView.scroll(to: NSPoint(x: o.x, y: ny))
                sv.reflectScrolledClipView(sv.contentView)
                if let l = lastSet { lastSet = l + (ny - o.y); y += ny - o.y }
                if FollowProbe.on {
                    FollowProbe.shared.keptStill(ny - o.y)
                    dlog(String(format: "follow probe: kept still, a reply landed above (%.0f pt)", ny - o.y))
                }
            }
        }
        if places[reply] == nil, places.count > 6 { places.removeAll() }   // only the few near the voice
        places[reply, default: [:]][block] = (top, frame.height)
        if target?.reply == reply { wake() }
    }
    func forget(_ reply: String) { places[reply] = nil }
    func knows(_ reply: String) -> Bool { !(places[reply]?.isEmpty ?? true) }
    func following(_ reply: String) -> Bool { target?.reply == reply }

    // The passage being read is in the top three quarters, the page holding
    // still: nothing to do.
    func comfortable(_ reply: String, block: Int, share: CGFloat) -> Bool {
        guard let sv = scroller, let b = places[reply]?[block] else { return false }
        let viewH = sv.contentView.bounds.height
        let top = b.top - sv.contentView.bounds.origin.y
        let tall = b.height > viewH * (FeedFollower.lowest - FeedFollower.line)
        let reach = tall ? top + max(0, min(1, share)) * b.height + 24 : top + b.height
        return top >= -2 && reach <= viewH * FeedFollower.lowest
    }

    // Follow this passage (block nil: the reply's first); `share` is how far
    // through the passage the voice is, used only for a tall passage.
    func aim(_ reply: String, block: Int?, share: CGFloat = 0, jump: Bool = false, estimate: CGFloat? = nil) {
        target = (reply, block, share)
        self.estimate = estimate
        if jump { jumpUntil = CACurrentMediaTime() + 0.3 }
        wake()
    }

    func stop() {
        target = nil
        v = 0
        link?.isPaused = true
    }

    // where the page should be for the target, or nil while its passage is not drawn
    func goal(_ sv: NSScrollView) -> CGFloat? {
        guard let t = target else { return nil }
        guard let blocks = places[t.reply], !blocks.isEmpty, t.block.map({ blocks[$0] != nil }) ?? true else {
            guard let e = estimate else { return nil }
            let insets = sv.contentView.contentInsets
            let lo = -insets.top
            return min(max(e, lo), max(lo, (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.height + insets.bottom))
        }
        let viewH = sv.contentView.bounds.height
        let want: CGFloat
        if t.block == nil {
            // the reply's own line at the top (its first passage, if the line is not laid out)
            guard let b = blocks[FeedFollower.head] ?? blocks.filter({ $0.key >= 0 }).min(by: { $0.key < $1.key })?.value else { return nil }
            want = b.top - viewH * FeedFollower.headLine
        } else {
            guard let b = t.block.flatMap({ blocks[$0] }) else { return nil }
            // a tall passage: the lit sentence's line, not the passage's top
            let into = b.height > viewH * (FeedFollower.lowest - FeedFollower.line) ? max(0, min(1, t.share)) * b.height - 24 : 0
            want = b.top + max(0, into) - viewH * FeedFollower.line
        }
        let insets = sv.contentView.contentInsets
        let lo = -insets.top
        let hi = max(lo, (sv.documentView?.frame.height ?? 0) - viewH + insets.bottom)
        return min(max(want, lo), hi)
    }

    private func wake() {
        guard let sv = scroller, target != nil else { return }
        if link == nil {
            // through a weak hop: a display link holds its target, and the page's
            // follower must go when the page does
            let l = sv.displayLink(target: Tick(self), selector: #selector(Tick.step(_:)))
            l.add(to: .main, forMode: .common)
            l.isPaused = true
            link = l
        }
        if link?.isPaused == true { lastTime = 0; ticks = 0; wokeAt = CACurrentMediaTime() }
        link?.isPaused = false
    }

    private final class Tick: NSObject {
        weak var owner: FeedFollower?
        init(_ o: FeedFollower) { owner = o }
        @objc func step(_ l: CADisplayLink) {
            if let owner { owner.step(l) } else { l.invalidate() }
        }
    }

    fileprivate func step(_ l: CADisplayLink) {
        guard let sv = scroller, let g = goal(sv) else { l.isPaused = target == nil; return }
        let now = l.timestamp
        ticks += 1
        let dt = lastTime == 0 ? 1.0 / 60 : min(1.0 / 30, max(1.0 / 240, now - lastTime))
        lastTime = now
        let actual = sv.contentView.bounds.origin.y
        // moved by something else (a hand, a jump to a far reply, a reply landing
        // above): carry on from where the page really is
        // (a glide to a place found by landing keeps its speed: there the move is
        // the lazy page keeping the passages on show still as it builds others)
        if lastSet.map({ abs($0 - actual) > 1 }) ?? true { y = actual; if estimate == nil { v = 0 } }
        let jumping = CACurrentMediaTime() < jumpUntil
        if jumping { y = g; v = 0 }
        // a glide to a found place whose passage, drawn now, turns out a little
        // behind where the page already is: it stops there rather than come back
        // (Adam, 12/7: "without overshooting and bouncing back")
        if estimate != nil, abs(v) > 0.5, (g - y) * v < 0, abs(g - y) < 40 {
            v = 0; estimate = nil; lastSet = y; l.isPaused = true
            return
        }
        let w = FeedFollower.omega
        let a = w * w * Double(g - y) - 2 * w * Double(v)
        v += CGFloat(a * dt)
        y += v * CGFloat(dt)
        let done = !jumping && abs(g - y) < 0.5 && abs(v) < 6
        if done { y = g; v = 0; estimate = nil }
        if abs(y - actual) >= 0.01 {
            sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.origin.x, y: y))
            sv.reflectScrolledClipView(sv.contentView)
        }
        lastSet = y
        if done {
            l.isPaused = true
            if let t = target, FollowProbe.on {
                let viewH = sv.contentView.bounds.height
                let insets = sv.contentView.contentInsets
                let clamped = y <= -insets.top + 0.5 || y >= (sv.documentView?.frame.height ?? 0) - viewH + insets.bottom - 0.5
                if let b = t.block == nil ? places[t.reply]?[FeedFollower.head] : t.block.flatMap({ places[t.reply]?[$0] }),
                   b.height <= viewH * (FeedFollower.lowest - FeedFollower.line) {
                    let what = t.block == nil ? "head" : "passage"
                    FollowProbe.shared.landed(clamped ? "\(what) (page at its end)" : what, (b.top - y) / viewH)
                    dlog(String(format: "follow probe: follower drew %d frames in %.2f s", ticks, CACurrentMediaTime() - wokeAt))
                }
            }
        }
    }
}

struct ReadFeed: View {
    let theme: Theme
    let here: SpeechItem
    let items: [SpeechItem]
    var open = true          // out on screen; closed it stays built, out of sight
    var bars = true          // its scroll bar (none with two columns: Adam's pick M4, 12/7)
    @ObservedObject private var deck = Deck.shared
    @State private var following = true
    @State private var handAt = Date.distantPast   // a hand last scrolled the page (FeedFollower's note)
    @State private var litKey: String?    // where the voice is: a block's id in the feed
    @State private var atTop = true
    // just after the voice moves to another reply the meter can still hold the
    // last reply's place for a moment, which lit a sentence near the new reply's
    // end and sent the page there and back (Adam, 12/5: "sometimes jump to
    // weird places"); for a breath after a switch the light only goes to the top
    @State private var settleUntil = Date.distantPast
    // where the page is, for its scroll bar: a plain object the bar watches, so a
    // scroll redraws the bar and nothing else
    @State private var bar = FeedBar()
    // the replies the lazy page has built, kept out of SwiftUI's state: they
    // change as the page scrolls, and only the halo and the jumps read them
    @State private var seen = FeedSeen()
    final class FeedSeen { var built: Set<String> = []; var tops: [String: CGFloat] = [:] }
    // moves the page with the voice, frame by frame (12/6)
    @State private var follower = FeedFollower()
    // The page holds the reply playing and the 25 on either side, more on a
    // click (Adam's pick B, 12/6, from the iPad: with 330 replies far jumps
    // landed on guesses and raced through dozens of replies to correct). The
    // window is centred on `anchor`, which moves only when the voice nears its
    // edge, so a reply landing on top never shifts the page.
    static let around = 25
    @State private var anchor: String?
    @State private var extraNewer = 0
    @State private var extraOlder = 0

    private var window: (items: [SpeechItem], newer: Bool, older: Bool, centre: Int) {
        let hi = items.firstIndex { $0.id == here.id } ?? 0
        let ai = anchor.flatMap { a in items.firstIndex { $0.id == a } }
        let centre = ai.map { abs($0 - hi) < ReadFeed.around - 5 ? $0 : hi } ?? hi
        let lo = max(0, centre - ReadFeed.around - extraNewer)
        let up = min(items.count, centre + ReadFeed.around + 1 + extraOlder)
        return (Array(items[lo..<max(lo, up)]), lo > 0, up < items.count, centre)
    }

    private func more(_ title: String, _ symbol: String, _ go: @escaping () -> Void) -> some View {
        Button(action: go) {
            Label(title, systemImage: symbol)
                .font(.system(size: Theme.fs(11.5), weight: .semibold))
                .foregroundStyle(theme.secondary)
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        let _ = PerfCount.hit("ReadFeed")
        ScrollViewReader { proxy in
            ScrollView {
                // A lazy stack, as on the iPad (12/6, Adam: "the ipad app seems work
                // pretty well in terms of scrolling ... esp for dragging to resize"):
                // a plain one kept every reply's words in the window, and with 150
                // replies a scroll of either column or a drag of the window's edge
                // laid all of them out again, a whole core of the Mac (measured in
                // the demo copy: 4.9 s of 5 s scrolling the list, 1.2 s once the
                // page's replies were not there). A lazy stack only guesses the
                // heights of replies it has not drawn, so a jump to a far one goes
                // in two steps, the reply first and then its place in it (go(),
                // the iPad's glideHome); a plain stack was chosen on 12/5 because a
                // one-step jump landed on blank page.
                let win = window
                LazyVStack(alignment: .leading, spacing: 12) {
                    let shownID = deck.shownID
                    if win.newer { more("Show newer replies", "chevron.up") { extraNewer += 50 } }
                    ForEach(win.items) { item in
                        let live = item.id == shownID
                        // plain values in, compared before drawing: a change in the deck
                        // redraws only the replies it touches, never every box (12/5:
                        // "the frame rate also feels like really low frame rate")
                        let followed = item.id == here.id || live
                        FeedReply(theme: theme, item: item, isHere: item.id == here.id, live: live,
                                  duration: live ? deck.duration : 0, sounding: live && deck.shownPlaying,
                                  onLit: { key, first, share in
                                      // the reply just finished, still lit at its end while the
                                      // next one is on show: the page has moved on (12/6)
                                      guard item.id == here.id else { return }
                                      litKey = key
                                      guard following else { return }
                                      if Date() < settleUntil, !first { return }
                                      go(proxy, first ? item.id : key, first: first, animated: true, share: share)
                                  },
                                  onPlace: followed ? { block, frame in follower.place(item.id, block, frame) } : nil)
                            .equatable()
                            .id(item.id)
                            .onAppear { seen.built.insert(item.id); placeHere() }
                            // where each reply drawn is on the page, so a glide that looks
                            // ahead first can keep the replies on show still (go())
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("readDoc")).minY } action: { seen.tops[item.id] = $0 }
                            .onDisappear {
                                seen.built.remove(item.id)
                                seen.tops[item.id] = nil
                                follower.forget(item.id)
                                if item.id == here.id { HaloSpots.shared.dropReply(item.id) }
                                placeHere()
                            }
                            .background {
                                // where the reply playing sits, for its mark on the scroll bar
                                if item.id == here.id {
                                    Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("readFeed")) } action: { f in
                                        bar.here = (f.minY + bar.top)...(f.maxY + bar.top)
                                    }
                                    // and for the halo's ends
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("halo")) } action: { f in
                                        HaloSpots.shared.setReply(item.id, f)
                                    }
                                }
                            }
                    }
                    if win.older { more("Show older replies", "chevron.down") { extraOlder += 50 } }
                }
                .onAppear { if anchor == nil { anchor = here.id } }
                .onChange(of: win.centre) { _, c in
                    if c < items.count, items[c].id != anchor { anchor = items[c].id; extraNewer = 0; extraOlder = 0 }
                }
                .padding(.top, 8)
                .padding(.bottom, 40)   // the last reply scrolls clear of the fade and the note
                // the same margin both sides, the arrow back in the left one (12/5)
                .padding(.leading, 22)
                .padding(.trailing, 22)
                // the page's own space, its top at the page's top: where a passage
                // is in it does not change as the page scrolls (FeedFollower.place)
                .coordinateSpace(name: "readDoc")
                .onGeometryChange(for: Bool.self) { $0.frame(in: .named("readFeed")).minY > -2 } action: { atTop = $0 }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("readFeed")) } action: { f in
                    bar.top = -f.minY; bar.content = f.height
                }
                .background(ScrollFinder { bar.scroller = $0; follower.scroller = $0; FollowProbe.shared.watch($0) })
            }
            .coordinateSpace(name: "readFeed")
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bar.view = $0 }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("halo")) } action: { HaloSpots.shared.setRead($0) }
            .scrollIndicators(.hidden)
            // a hand on the scroll lets the page go its own way
            .background(ScrollWatch {
                follower.stop()
                handAt = Date()
                if open, following { following = false; dlog("read-along: a hand scrolled, the page stays") }
            })
            // away from the voice with no hand on the page: back by itself after a while
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !following, open, deck.shownPlaying,
                          Date().timeIntervalSince(handAt) >= FeedFollower.comeBackAfter else { continue }
                    dlog("read-along: no hand for \(Int(FeedFollower.comeBackAfter)) s, back to the voice")
                    follow(proxy)
                }
            }
            // the text fades out at the top and bottom edges instead of a sharp cut
            // (Adam, 12/3: "It'd be great if that was just a gentle fade")
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(atTop ? 1 : 0), .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 24)
                    Rectangle()
                    LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 30)
                }
                .animation(.easeInOut(duration: 0.25), value: atTop)
            }
            // the reply playing out of sight: its halo a shelf on the page's edge,
            // with the arrow back to it (over the fades, so the shelf is whole)
            .overlay { HaloEnd(end: .reply, id: here.id, fill: theme.readBg) }
            // a scroll bar that stays, with the reply playing marked on it, so you
            // can tell where you are in the feed (Adam, 12/5: "a relatively
            // prominent scroll bar on the right side of the read-along section")
            .overlay(alignment: .trailing) {
                if bars {
                    FeedScrollBar(bar: bar, theme: theme, onDrag: { follower.stop(); handAt = Date(); if following { following = false } })
                        .padding(.trailing, 5)
                        .padding(.vertical, 6)
                }
            }
            // scrolled away from the voice: Return to spoken reply, in the line
            // above the player's buttons (it was a "Follow the voice" pill here)
            .onChange(of: following, initial: true) { _, f in
                bar.away = !f
                SpokenReturn.shared.offer(!f, from: "page") { follow(proxy) }
            }
            .onDisappear { SpokenReturn.shared.offer(false, from: "page") {} }
            .onReceive(NotificationCenter.default.publisher(for: .testPageAt)) { n in
                guard let sv = bar.scroller, let doc = sv.documentView else { return }
                follower.stop(); handAt = Date(); following = false
                let y = (n.object as? String) == "bottom" ? max(0, doc.frame.height - sv.contentView.bounds.height) : 0
                sv.contentView.scroll(to: NSPoint(x: 0, y: y)); sv.reflectScrolledClipView(sv.contentView)
            }
            // the page's shelf (and, two columns, a click on the open row) goes back
            // to the voice; set again as the reply changes, so it never holds an old one
            .onChange(of: here.id, initial: true) { _, id in
                HaloSpots.shared.goReply = { follow(proxy) }
                FollowProbe.shared.here(id)
            }
            // kept built while closed: opening goes straight to the voice, closing
            // lets go of the hand's place and takes back its Return
            .onChange(of: open) { _, o in
                following = true
                if o {
                    settleUntil = Date().addingTimeInterval(0.8)
                    go(proxy, litKey ?? here.id, first: litKey == nil, animated: false)
                } else {
                    bar.away = false
                    SpokenReturn.shared.offer(false, from: "page") {}
                }
            }
            .onAppear {
                dlog("read-along: page built on \(here.id)")
                go(proxy, here.id, first: true, animated: false)
                // SPEAKYSPEAK_DEMO_FOLLOW=away: scrolled to the foot by hand, for a still;
                // =back: then Follow the voice clicked; =top: scrolled to the head
                if demoScene != nil, let f = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_FOLLOW"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        following = false
                        if f == "top", let first = items.first { proxy.scrollTo(first.id, anchor: .top) }
                        else if let last = items.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                    if f == "back" { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { follow(proxy) } }
                }
            }
            // the next reply starts: the page goes on to it
            .onChange(of: here.id) { _, id in
                placeHere()
                settleUntil = Date().addingTimeInterval(0.8)
                litKey = nil
                // the next reply brings the page back from a hand's scroll, unless
                // the hand was just now
                if !following, open, Date().timeIntervalSince(handAt) >= 3 {
                    following = true
                    dlog("read-along: the next reply started, back to the voice")
                }
                if following { go(proxy, id, first: true, animated: true) }
            }
            // a new reply landed on top and pushed the page down: back to the voice at once
            // (since 12/7 the follower keeps the page still as it lands, FeedFollower.place,
            // when it knows where the reply sits; this is for when it does not: a jump
            // to the line here moved a passage resting low in the page)
            .onChange(of: items.map(\.id)) { old, new in
                guard following, old.first != new.first, !follower.knows(here.id) else { return }
                if let k = litKey { go(proxy, k, first: false, animated: false) }
                else { go(proxy, here.id, first: true, animated: false) }
            }
        }
    }

    // The reply playing, when the lazy page has not built it: which side of the
    // replies on screen it lies, for its halo's shelf, and its mark on the
    // scroll bar by its number, as the list's is placed
    private func placeHere() {
        let list = window.items
        guard !seen.built.contains(here.id), let i = list.firstIndex(where: { $0.id == here.id }) else {
            HaloSpots.shared.setReplySide(nil, nil)
            return
        }
        let shown = list.indices.filter { seen.built.contains(list[$0].id) }
        HaloSpots.shared.setReplySide(here.id, (shown.min().map { i < $0 } ?? true) ? .top : .bottom)
        let k = bar.content / CGFloat(max(1, list.count))
        bar.here = (CGFloat(i) * k)...(CGFloat(i + 1) * k)
    }

    // back to the voice: its sentence, else the reply on show, in a glide
    private func follow(_ proxy: ScrollViewProxy) {
        following = true
        go(proxy, litKey ?? here.id, first: litKey == nil, animated: true)
    }

    // To the passage the voice is on (`id` "<reply>#<block>"), or with `first`
    // to a reply's first passage, on the reading line (FeedFollower). A reply
    // the lazy page has not drawn is stepped to at once, near the line, so its
    // passages are drawn and the follower takes it the rest of the way; a far
    // glide across replies the page has to guess at raced and landed wrong
    // (Adam's iPad video, 12/6). Not animated (the page opening, a reply
    // landing above): the page is put there at once.
    private func go(_ proxy: ScrollViewProxy, _ id: String, first: Bool, animated: Bool, share: CGFloat = 0) {
        let parts = id.split(separator: "#")
        let reply = String(parts.first ?? Substring(id))
        let block = first ? nil : parts.dropFirst().first.flatMap { Int($0) }
        // the passage is in the top three quarters of the page: it holds still
        if animated, let block, follower.following(reply), follower.comfortable(reply, block: block, share: share) { return }
        if !seen.built.contains(reply) {
            if animated {
                // one glide, never a jump (12/7, Adam: "the right panel jerks quickly
                // into position"), and never past the place and back ("smoothly
                // without overshooting and bouncing back"): SwiftUI's own glide
                // landed on its guess at the heights above, and the follower then
                // moved it again
                follower.stop()
                if let sv = bar.scroller {
                    // where it lands, found with the page drawn there for a moment
                    // unseen, then the follower's one glide toward it
                    var est: CGFloat?
                    // a reply on show before the look, and where it is in the page
                    var o: CGFloat = 0
                    var held: (key: String, value: CGFloat)?
                    landing(of: sv, {
                        o = sv.contentView.bounds.origin.y
                        let h = sv.contentView.bounds.height
                        held = seen.tops.filter { $0.value >= o - 1 && $0.value < o + h }.min { $0.value < $1.value }
                        proxy.scrollTo(reply, anchor: UnitPoint(x: 0, y: FeedFollower.headLine))
                        sv.window?.layoutIfNeeded()
                        follower.aim(reply, block: block, share: share)
                        est = follower.goal(sv)
                        follower.stop()
                    }, steady: { sv in
                        // the same reply at the same place on screen
                        guard let held, let now = seen.tops[held.key], abs(now - held.value) > 0.5 else { return }
                        putBack(sv, NSPoint(x: sv.contentView.bounds.origin.x, y: o + now - held.value))
                    }) { y in
                        follower.aim(reply, block: block, share: share, estimate: est ?? y)
                    }
                } else {
                    follower.aim(reply, block: block, share: share)
                }
                return
            }
            proxy.scrollTo(reply, anchor: UnitPoint(x: 0, y: FeedFollower.line - 0.04))
        }
        follower.aim(reply, block: block, share: share, jump: !animated)
    }
}

// One reply in the feed: its session's dot, name and time, its words, and
// Open in Claude at its foot. A click on its name plays it from the start, a
// click on a passage plays from there.
struct FeedReply: View, Equatable {
    private var deck: Deck { Deck.shared }
    let theme: Theme
    let item: SpeechItem
    let isHere: Bool
    let live: Bool            // the voice is on it (here, or on the iPhone)
    let duration: Double      // its length while live
    let sounding: Bool        // live and playing: the dot's halo breathes
    let onLit: (String, Bool, CGFloat) -> Void   // the voice moved: its block's id, whether it is the reply's first, how far into the block
    var onPlace: ((Int, CGRect) -> Void)? = nil  // where each block is laid out, for the page's follower
    @State private var hoverHead = false
    @State private var hoverBox = false

    static func == (a: FeedReply, b: FeedReply) -> Bool {
        a.item == b.item && a.isHere == b.isHere && a.live == b.live && a.duration == b.duration
            && a.sounding == b.sounding && a.theme == b.theme
    }

    // each reply in its box, the one playing in the halo, the played ones'
    // words faded back (Adam's halo settings, 12/5)
    private var played: Bool { item.state == .done && !isHere }

    private func boxHover(_ inside: Bool) {
        guard !live else { return }
        hoverBox = inside
        if inside { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
    }

    var body: some View {
        let _ = PerfCount.hit("FeedReply")
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                dot()
                // the name stays at full strength on a played reply, its words fade
                // (the halo tool: only a reply's text takes heardOp)
                Text(item.title)
                    .font(.system(size: Theme.fs(12.5), weight: .semibold))
                    .foregroundStyle(isHere ? theme.playTitle : theme.text)
                    .lineLimit(1)
                    .underline(hoverHead && !live, color: theme.secondary.opacity(0.5))
                Spacer(minLength: 4)
                RowTime(item: item, theme: theme)
            }
            .modifier(BlockPlace(id: FeedFollower.head, place: onPlace))   // the follower sets a starting reply by this line
            .id("\(item.id)#head")
            .contentShape(Rectangle())
            // a reply's name: from its start, on a double click, or a click while
            // the voice goes (12/7, as the words)
            .onTapGesture(count: 2) { if !live || !deck.shownPlaying { deck.play(item) } }
            .onTapGesture { if !live, deck.shownPlaying { deck.play(item) } }
            .onHover { hoverHead = $0 }
            .help(live ? "" : deck.shownPlaying ? "Click to play this reply" : "Double-click to play this reply")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isHere ? "You are here. \(item.title)" : item.title)
            .accessibilityAddTraits(.isHeader)
            .accessibilityAction(named: "Play") { deck.play(item) }

            if live {
                MeterReader { m in
                    let page = ReadPage.of(item, duration: duration)
                    // a place past this reply's end is the last reply's, not yet reset
                    let tok = m.progress <= duration + 0.3 ? page.align?.token(at: m.progress) : nil
                    let lit = tok.map { ReadBlocks.Lit(page.doc.tokens[$0]) }
                    // equatable, keyed by the lit sentence: the meter ticks 30 times a
                    // second, the words redraw only when the light moves (12/3)
                    ReadBlocks(page: page, lit: lit, theme: theme, key: item.id, hoverable: true, onTap: { tapped(page, $0, char: $1, twice: $2) },
                               place: onPlace)
                        .equatable()
                        // every sentence, so a tall block can move on sentence by sentence
                        .onChange(of: lit) { _, l in if let l { report(page, l) } }
                        .onAppear { if let l = lit { report(page, l) } }
                }
            } else {
                let page = ReadPage.of(item, duration: AudioLength.of(item) ?? 0)
                ReadBlocks(page: page, lit: nil, theme: theme, key: item.id, hoverable: false, onTap: { tapped(page, $0, char: $1, twice: $2) },
                           place: onPlace)
                    .equatable()
                    .opacity(played ? theme.heardOp : 1)
            }

            // room at the foot for Open in Claude when it rests there (StickyOpen)
            if openInClaude(item) != nil { Color.clear.frame(height: 14) }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, openInClaude(item) == nil ? 12 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        // every reply in its own box on the plain page, the one playing in the
        // halo (Adam, 12/5: "just do a thin orange glowing halo around whatever
        // is playing and otherwise keep all the background dark and readable");
        // the warm tint it had until then is gone
        .background(HaloBoxShape().fill(isHere ? theme.readPlayBg : theme.boxBg))
        // on top, as the halo tool draws it: under the box's fill its inner half was lost
        // (stepping aside when the page's edge cuts the box, or two columns share one outline)
        .overlay { if isHere { HaloInPlace(end: .reply).transition(.opacity) } }
        // Open in Claude floats at the bottom right of the part of the reply
        // on screen, so it is always there to click (Adam, 12/8: "I'd like that
        // to always hover so you can always tap it anytime you want, rather
        // than it always just being at the very bottom"); it rests at the
        // reply's foot once that is in view
        .overlay { if let url = openInClaude(item) { StickyOpen(url: url, theme: theme, fill: isHere ? theme.readPlayBg : theme.boxBg) } }
        .animation(DeckView.fade, value: isHere)
        // one pointer area per reply, not one per passage: a thousand passages
        // each tracking the pointer made scrolling stutter (12/5)
        .onHover(perform: boxHover)
        .contextMenu {
            if !live { Button("Play now") { deck.play(item) } }
            if item.state == .done { Button("Mark as not heard") { deck.markUnheard(item) } }
            if let url = openInClaude(item) {
                Button("Open in Claude") { NSWorkspace.shared.open(url) }
            }
            Divider()
            Button(deck.isSessionMuted(item) ? "Unmute this session" : "Mute this session") { deck.toggleSessionMute(item) }
            Button("Remove") { deck.removeByHand([item], "Remove Reply") }
        }
    }

    // the session's colour, filled when not heard yet, hollow when heard, as in the list
    @ViewBuilder private func dot() -> some View {
        let tint = SessionTint.of(item.sessionId)
        Group {
            if played {
                Image(systemName: "checkmark").font(.system(size: 8, weight: .heavy)).foregroundStyle(tint)
            } else {
                Circle().fill(tint)
            }
        }
        .frame(width: 7, height: 7)
        .background {
            if isHere {
                MeterReader { m in
                    Circle().fill(tint.opacity(0.28)).frame(width: 14, height: 14)
                        .scaleEffect(1 + 0.55 * (sounding ? m.level : 0))
                }
            }
        }
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 0.5 }
    }

    private func report(_ page: ReadPage, _ lit: ReadBlocks.Lit) {
        let first = page.doc.blocks.first?.id == lit.block
        let length = page.doc.blocks.first { $0.id == lit.block }.map { MDDoc.inline($0.source).characters.count } ?? 0
        let share = length > 0 ? CGFloat(lit.sentence.lowerBound) / CGFloat(length) : 0
        onLit("\(item.id)#\(lit.block)", first, share)
    }

    // A click on a sentence while the voice goes jumps there; while nothing
    // plays it does nothing (the page is for reading), and a double click plays
    // from that sentence (12/7, Adam: "if you double tap any text inside of read
    // aloud, when nothing is playing, it should start playing from that
    // sentence ... when something is playing and you single tap a sentence, it
    // will jump to that sentence"). Exactly at its first word: any earlier and
    // the sentence before it is lit until the word comes.
    private func tapped(_ page: ReadPage, _ block: Int, char: Int?, twice: Bool) {
        guard twice || deck.shownPlaying else { return }
        guard let t = char.flatMap({ page.align?.start(ofSentenceAt: $0, block: block, in: page.doc) })
                ?? page.align?.start(ofBlock: block, in: page.doc) else { return }
        dlog("read-along: \(twice ? "double click" : "click") plays \(item.id) from \(Int(t)) s")
        // the reply the iPhone is playing: its voice moves there, as a tap on
        // the phone's page moves the Mac's (12/4)
        if deck.followingPhone, item.id == deck.shownID {
            deck.seek(to: max(0, t))
            if !deck.shownPlaying { deck.resumePhone() }
            return
        }
        if item.id != deck.currentID { deck.play(item) }
        deck.seek(to: max(0, t))
        if !deck.isPlaying { deck.togglePlay() }
    }
}

// "Return to spoken reply" (Adam, 12/5: the pill "should actually say ...
// return to spoken reply ... maybe be down here so it feels connected to this
// line"): one link in the line above the player's buttons, offered by the list
// when the open row is out of sight and by the page when a hand has scrolled it
// away from the voice. It replaced the "You are here" pill, which sat on the
// Clear played button, and the page's "Follow the voice" (the Fable design, 12/5).
// Return to spoken reply, floating centred just over the player in Clear
// played's style; it fades while Clear played is on screen there (Adam, 12/5)
struct ReturnPill: View {
    let theme: Theme
    let onPage: Bool
    @ObservedObject private var spoken = SpokenReturn.shared

    var body: some View {
        // two columns: the arrows on the centre line do it (Adam's pick A2, 12/7)
        let show = spoken.shown && !spoken.twoColumns && (onPage || !spoken.clearNear)
        Button(action: { spoken.run() }) {
            Label("Back to what's playing", systemImage: "arrow.uturn.backward")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.accentDeep)
                .padding(.horizontal, 11)
                .padding(.vertical, 4)
                .background(Capsule().fill(theme.bg))
                .overlay(Capsule().strokeBorder(theme.secondary.opacity(0.35), lineWidth: 1))
                .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Go back to the reply being spoken")
        // inside the list or the page, clear of its edge: the middle of the
        // halo's bottom shelf in either (the page ends 14 pt above the list)
        .padding(.bottom, onPage ? 26 : 12)
        .opacity(show ? 1 : 0)
        .allowsHitTesting(show)
        .accessibilityHidden(!show)
        .animation(.easeInOut(duration: 0.25), value: show)
    }
}

final class SpokenReturn: ObservableObject {
    static let shared = SpokenReturn()
    @Published private(set) var shown = false
    // Clear played is at the list's foot, where Return floats: when it is on
    // screen there, it wins and Return fades (Adam, 12/5: "if the clear played
    // button is there it takes precedent"). Both in the list's own space.
    @Published private(set) var clearNear = false
    @Published var twoColumns = false
    private var clearFrame: CGRect?
    private var bottom: CGFloat = 0
    func clear(at f: CGRect?) { clearFrame = f; weigh() }
    func zone(bottom b: CGFloat) { bottom = b; weigh() }
    private func weigh() {
        let near = clearFrame.map { $0.maxY > bottom - 60 && $0.minY < bottom } ?? false
        if near != clearNear { clearNear = near }
    }
    // one offer per place the voice has left ("list", "page"); with the two
    // columns side by side both can be away at once, and one click brings both
    // back (the iPhone's, Adam 12/5: "the return to spoken reply should
    // probably apply to both sides simultaneously")
    private var offers: [String: () -> Void] = [:]
    func offer(_ on: Bool, from: String, _ action: @escaping () -> Void) {
        offers[from] = on ? action : nil
        let any = !offers.isEmpty
        if shown != any { shown = any }
    }
    // and what always comes back with it, away or not: in two columns the
    // list's open row too (12/7, Adam on the iPad: Return "returns both of them
    // simultaneously to a nice, clean default position")
    var alongside: [String: () -> Void] = [:]
    func run() {
        for go in offers.values { go() }
        for (k, go) in alongside where offers[k] == nil { go() }
    }
}

// Where the read-along page is scrolled to, written as it scrolls and read
// only by its scroll bar.
final class FeedBar: ObservableObject {
    @Published var top: CGFloat = 0          // how far down the page is scrolled
    @Published var content: CGFloat = 1      // the whole feed's height
    @Published var view: CGFloat = 1        // the window onto it
    @Published var here: ClosedRange<CGFloat>?   // the reply playing, in the feed
    @Published var away = false                  // scrolled away from the voice: the mark is a button
    weak var scroller: NSScrollView?
}

// The read-along page's scroll bar: always there while the feed is longer than
// the window, a thumb as tall as the share on screen, an orange mark where the
// reply playing is. Drag it, or click the track, to move the page.
//
// It fades away two seconds after the page stops moving (Adam, 12/5: "They
// should fade away after a few seconds if the user isn't doing anything"), and
// comes back on any scroll or when the pointer reaches it. The list has one too,
// whose mark is placed by the row's number; a click on the mark goes there.
struct FeedScrollBar: View {
    @ObservedObject var bar: FeedBar
    let theme: Theme
    let onDrag: () -> Void
    var help = "Where you are in the feed; the orange mark is the reply playing"
    @State private var hover = false
    @State private var grab: CGFloat?
    @State private var awake = false
    @State private var lastMove = Date.distantPast
    @State private var sleeper: Task<Void, Never>?

    var body: some View {
        let _ = PerfCount.hit("FeedScrollBar")
        GeometryReader { g in
            let h = g.size.height
            let range = max(1, bar.content - bar.view)
            let thumb = max(28, h * min(1, bar.view / max(bar.content, 1)))
            let y = (h - thumb) * min(1, max(0, bar.top / range))
            if bar.content > bar.view + 4 {
                ZStack(alignment: .top) {
                    Capsule().fill(theme.track).frame(width: hover ? 7 : 5)
                    if let r = bar.here {
                        Capsule().fill(Theme.accent)
                            .frame(width: hover ? 7 : 5, height: max(4, h * (r.upperBound - r.lowerBound) / bar.content))
                            .offset(y: h * r.lowerBound / bar.content)
                            .opacity(0.85)
                    }
                    Capsule().fill(theme.secondary.opacity(hover || grab != nil ? 0.75 : 0.55))
                        .frame(width: hover ? 7 : 5, height: thumb)
                        .offset(y: y)
                }
                .frame(width: 14, height: h, alignment: .top)
                .opacity(awake || hover || grab != nil ? 1 : 0.001)   // never quite 0, so the pointer still finds it
                .animation(.easeOut(duration: awake ? 0.15 : 0.4), value: awake)
                .contentShape(Rectangle())
                .onHover { hover = $0; if !$0 { wake() } }
                .onChange(of: bar.top) { _, _ in wake() }
                .onAppear { wake() }
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    onDrag()
                    // grabbed on the thumb: it keeps its place under the pointer;
                    // on the track: the thumb's middle jumps there
                    if grab == nil {
                        let on = v.startLocation.y >= y && v.startLocation.y <= y + thumb
                        grab = on ? v.startLocation.y - y : thumb / 2
                    }
                    let k = (v.location.y - (grab ?? 0)) / max(1, h - thumb)
                    scroll(to: min(1, max(0, k)) * range)
                }.onEnded { _ in grab = nil })
                .help(help)
                .animation(.easeOut(duration: 0.15), value: hover)
            }
        }
        .frame(width: 14)
    }

    // shown now, and gone two seconds after the last move
    private func wake() {
        lastMove = Date()
        if !awake { awake = true }
        guard sleeper == nil else { return }
        sleeper = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                if Date().timeIntervalSince(lastMove) > 2, !hover, grab == nil { awake = false; break }
            }
            sleeper = nil
        }
    }

    private func scroll(to y: CGFloat) {
        guard let sv = bar.scroller else { return }
        sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.origin.x, y: y))
        sv.reflectScrolledClipView(sv.contentView)
    }
}

// Finds the NSScrollView a SwiftUI ScrollView is drawn in, from inside its content.
struct ScrollFinder: NSViewRepresentable {
    let found: (NSScrollView) -> Void
    func makeNSView(context: Context) -> Probe { Probe(found: found) }
    func updateNSView(_ v: Probe, context: Context) {}
    final class Probe: NSView {
        let found: (NSScrollView) -> Void
        init(found: @escaping (NSScrollView) -> Void) { self.found = found; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let sv = enclosingScrollView { found(sv) }
        }
    }
}

// A block's frame on the read-along page, for its follower; nothing at all
// for a block nobody follows
struct BlockPlace: ViewModifier {
    let id: Int
    let place: ((Int, CGRect) -> Void)?
    func body(content: Content) -> some View {
        if let place {
            // told as the page scrolls too (the first part changes then), so a
            // passage built again is placed again; the place is the second part
            content.onGeometryChange(for: [CGRect].self) { [$0.frame(in: .named("readFeed")), $0.frame(in: .named("readDoc"))] } action: { place(id, $0[1]) }
        } else {
            content
        }
    }
}

// The pointer over one passage of the reply playing: it lights, and says a
// click plays from there. Off, the passage tracks nothing at all.
struct PassageHover: ViewModifier {
    let on: Bool
    let changed: (Bool) -> Void
    func body(content: Content) -> some View {
        if on {
            content
                .onHover { inside in
                    changed(inside)
                    if inside { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                }
                .help("Click to hear this from here")
        } else {
            content
        }
    }
}

// Notices a hand scrolling the view it sits behind (a trackpad or a wheel, up
// or down), so a page that follows the voice can stop following. It takes no
// clicks and swallows nothing.
struct ScrollWatch: NSViewRepresentable {
    let onScroll: () -> Void
    func makeNSView(context: Context) -> WatchView { WatchView() }
    func updateNSView(_ v: WatchView, context: Context) { v.onScroll = onScroll }

    final class WatchView: NSView {
        var onScroll: () -> Void = {}
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                guard let self, e.window === self.window, e.momentumPhase == [],
                      abs(e.scrollingDeltaY) > max(0.5, abs(e.scrollingDeltaX)),
                      self.bounds.contains(self.convert(e.locationInWindow, from: nil)) else { return e }
                self.onScroll()
                return e
            }
        }
        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
}

// One reply's words, formatted like the Claude app: the spoken sentence lit,
// what was said before it dim, and a click on a passage plays from there.
// Each block's id is "<reply id>#<block>", so the feed can scroll to it.
struct ReadBlocks: View, Equatable {
    // where the light is: its block, and the sentence (or table row) in it
    struct Lit: Equatable {
        let block: Int
        let sentence: Range<Int>
        let row: Int?
        init(_ t: MDDoc.Token) { block = t.block; sentence = t.sentence; row = t.row }
    }

    let page: ReadPage
    let lit: Lit?
    let theme: Theme
    let key: String
    var hoverable = true      // each passage lights under the pointer (the reply playing only)
    let onTap: (Int, Int?, Bool) -> Void   // the block, the character clicked, twice
    var place: ((Int, CGRect) -> Void)? = nil   // each block's frame on the read-along page, as laid out
    @State private var hovered: Int?

    static func == (a: ReadBlocks, b: ReadBlocks) -> Bool {
        a.page === b.page && a.lit == b.lit && a.theme == b.theme && a.key == b.key && a.hoverable == b.hoverable
            && (a.place == nil) == (b.place == nil)
    }

    var body: some View {
        let _ = PerfCount.hit("ReadBlocks")
        VStack(alignment: .leading, spacing: 10) {
            ForEach(page.doc.blocks) { b in
                block(b)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // the lit sentence fades in and the last one out (Adam, 12/3)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.5), value: lit?.block == b.id ? lit : nil)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hovered == b.id && tappable(b) ? theme.hover : .clear)
                        .padding(-4))
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { if tappable(b) { onTap(b.id, nil, true) } }
                    .onTapGesture { if tappable(b) { onTap(b.id, nil, false) } }
                    .modifier(PassageHover(on: hoverable && tappable(b)) { inside in
                        hovered = inside ? b.id : (hovered == b.id ? nil : hovered)
                    })
                    // the same for VoiceOver: each passage is a button that plays from there
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(tappable(b) ? .isButton : [])
                    .accessibilityHint(tappable(b) ? "Plays from here" : "")
                    .accessibilityAction { if tappable(b) { onTap(b.id, nil, true) } }
                    .modifier(BlockPlace(id: b.id, place: place))
                    .id("\(key)#\(b.id)")
            }
        }
    }

    // code and rules are never spoken, so a click there has nowhere to go
    private func tappable(_ b: MDDoc.Block) -> Bool {
        switch b.kind { case .code, .rule: return false; default: return page.align != nil }
    }

    // the block's words: the lit sentence on the accent, what was said before it dim
    private func styled(_ b: MDDoc.Block) -> AttributedString {
        var a = MDDoc.inline(b.source)
        let n = a.characters.count
        func span(_ r: Range<Int>) -> Range<AttributedString.Index>? {
            let lo = min(max(0, r.lowerBound), n), hi = min(max(lo, r.upperBound), n)
            guard hi > lo else { return nil }
            return a.characters.index(a.startIndex, offsetBy: lo)..<a.characters.index(a.startIndex, offsetBy: hi)
        }
        guard let lit else { return a }
        if b.id < lit.block {
            a.foregroundColor = theme.secondary
        } else if b.id == lit.block {
            if let r = span(0..<lit.sentence.lowerBound) { a[r].foregroundColor = theme.secondary }
            // from the sentence's first letter, not the space before it
            let chars = Array(a.characters)
            var lo = lit.sentence.lowerBound
            while lo < min(lit.sentence.upperBound, chars.count), chars[lo].isWhitespace { lo += 1 }
            if let r = span(lo..<lit.sentence.upperBound) {
                a[r].foregroundColor = theme.litText
                a[r].backgroundColor = theme.litBg
            }
        }
        return a
    }

    @ViewBuilder
    private func block(_ b: MDDoc.Block) -> some View {
        switch b.kind {
        case .heading(let level):
            Text(styled(b))
                .font(.system(size: Theme.fs(level <= 1 ? 17 : level == 2 ? 15.5 : 14), weight: level <= 1 ? .bold : .semibold))
                .foregroundStyle(theme.readText)
                .padding(.top, 4)
        case .paragraph:
            Text(styled(b))
                .font(.system(size: Theme.fs(14)))
                .foregroundStyle(theme.readText)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .modifier(SentenceClick(text: b.source, size: Theme.fs(14)) { c, twice in if tappable(b) { onTap(b.id, c, twice) } })
        case .item(let depth, let marker):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker)
                    .font(marker == "•" ? .system(size: Theme.fs(14), weight: .bold) : .system(size: Theme.fs(14)).monospacedDigit())
                    .foregroundStyle(theme.secondary)
                    .frame(minWidth: 16, alignment: .trailing)
                Text(styled(b))
                    .font(.system(size: Theme.fs(14)))
                    .foregroundStyle(theme.readText)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(SentenceClick(text: b.source, size: Theme.fs(14)) { c, twice in if tappable(b) { onTap(b.id, c, twice) } })
            }
            .padding(.leading, CGFloat(depth) * 20)
        case .quote:
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(theme.track).frame(width: 3)
                Text(styled(b))
                    .font(.system(size: Theme.fs(14)))
                    .foregroundStyle(theme.secondary)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(SentenceClick(text: b.source, size: Theme.fs(14)) { c, twice in if tappable(b) { onTap(b.id, c, twice) } })
            }
        case .code:
            ScrollView(.horizontal, showsIndicators: false) {
                Text(b.source)
                    .font(.system(size: Theme.fs(11.5), design: .monospaced))
                    .foregroundStyle(theme.readText)
                    .padding(10)
            }
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.card))
        case .table:
            let litRow: Int? = lit?.block == b.id ? lit?.row : nil
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    ForEach(Array(b.rows.enumerated()), id: \.offset) { r, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(MDDoc.inline(cell))
                                    .font(.system(size: Theme.fs(12.5), weight: r == 0 ? .semibold : .regular))
                                    .foregroundStyle(theme.readText)
                            }
                        }
                        .padding(.vertical, 2)
                        .background(r == litRow ? theme.litBg : .clear)
                        if r == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }
                .padding(10)
            }
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(theme.track))
        case .rule:
            Divider().padding(.vertical, 4)
        }
    }
}

// MARK: - The page, parsed

struct MDDoc {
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
        let rows: [[String]]        // tables only: cells as inline markdown
    }

    // A word on the page that the voice can say: where it sits in its block's
    // plain text, and which sentence it belongs to.
    struct Token {
        let block: Int
        let row: Int?               // tables: the row (the "sentence")
        let range: Range<Int>       // character offsets in the plain text (of the cell for tables)
        let cell: Int?
        let norm: String
        var sentence: Range<Int> = 0..<0
    }

    let blocks: [Block]
    let tokens: [Token]

    init(markdown: String) {
        var blocks: [Block] = []
        var para: [String] = []
        var code: [String]? = nil
        var table: [[String]] = []
        func add(_ k: Kind, _ s: String, rows: [[String]] = []) {
            blocks.append(Block(id: blocks.count, kind: k, source: s, rows: rows))
        }
        func flushPara() {
            if !para.isEmpty { add(.paragraph, para.joined(separator: " ")); para = [] }
        }
        func flushTable() {
            if !table.isEmpty { add(.table, "", rows: table); table = [] }
        }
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
                // the |---|:--:| line under the header row
                if !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) { table.append(cells) }
                continue
            }
            flushTable()
            if trimmed.isEmpty { flushPara(); continue }
            if let m = trimmed.firstMatch(of: #/^(#{1,6})\s+(.*)$/#) {
                flushPara(); add(.heading(m.1.count), String(m.2)); continue
            }
            if trimmed.firstMatch(of: #/^([-*_])(\s*\1){2,}$/#) != nil { flushPara(); add(.rule, ""); continue }
            let indent = line.prefix { $0 == " " }.count
            if let m = trimmed.firstMatch(of: #/^[-*+]\s+(.*)$/#) {
                flushPara(); add(.item(depth: indent / 2, marker: "•"), String(m.1)); continue
            }
            if let m = trimmed.firstMatch(of: #/^(\d+)[.)]\s+(.*)$/#) {
                flushPara(); add(.item(depth: indent / 2, marker: "\(m.1)."), String(m.2)); continue
            }
            if let m = trimmed.firstMatch(of: #/^>\s?(.*)$/#) {
                flushPara(); add(.quote, String(m.1)); continue
            }
            // a wrapped line under a list item belongs to it
            if para.isEmpty, indent >= 2, let last = blocks.last, case .item = last.kind {
                blocks[blocks.count - 1] = Block(id: last.id, kind: last.kind, source: last.source + " " + trimmed, rows: [])
                continue
            }
            para.append(trimmed)
        }
        if let c = code { add(.code, c.joined(separator: "\n")) }
        flushPara(); flushTable()
        self.blocks = blocks

        var toks: [Token] = []
        for b in blocks {
            switch b.kind {
            case .code, .rule: continue
            case .table:
                for (r, row) in b.rows.enumerated() {
                    for (c, cell) in row.enumerated() {
                        let plain = String(MDDoc.inline(cell).characters)
                        for (range, norm) in MDDoc.words(plain) {
                            toks.append(Token(block: b.id, row: r, range: range, cell: c, norm: norm))
                        }
                    }
                }
            default:
                let plain = String(MDDoc.inline(b.source).characters)
                let sentences = MDDoc.sentences(plain)
                for (range, norm) in MDDoc.words(plain) {
                    var t = Token(block: b.id, row: nil, range: range, cell: nil, norm: norm)
                    t.sentence = sentences.first { $0.contains(range.lowerBound) } ?? 0..<plain.count
                    toks.append(t)
                }
            }
        }
        tokens = toks
    }

    static func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }

    static func normalize<S: StringProtocol>(_ s: S) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    // words (runs of non-space) as character offsets, with their normal form
    static func words(_ plain: String) -> [(Range<Int>, String)] {
        var out: [(Range<Int>, String)] = []
        var start: Int? = nil
        var i = 0
        var buf = ""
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

    // sentence spans: up to and including . ! ? (and the space after)
    static func sentences(_ plain: String) -> [Range<Int>] {
        var out: [Range<Int>] = []
        let chars = Array(plain)
        var start = 0
        var i = 0
        while i < chars.count {
            if ".!?".contains(chars[i]), i + 1 == chars.count || chars[i + 1].isWhitespace {
                out.append(start..<(i + 1))
                start = i + 1
            }
            i += 1
        }
        if start < chars.count { out.append(start..<chars.count) }
        return out
    }
}

// MARK: - Spoken words matched to the page

struct ReadAlignment {
    let starts: [Double]        // each matched spoken word's start, ascending
    let tokenIndex: [Int]       // the page token it lit
    let headingEnd: Double      // the spoken heading (title and time) lasts until here; 0 when none

    init(doc: MDDoc, words: [ReadWord]) {
        var starts: [Double] = []
        var idx: [Int] = []
        var p = 0
        let toks = doc.tokens
        // The voice opens with a heading the page doesn't show: "frilms web. [12:43 am]".
        // Left in, its words matched the page further on ("Frilms" in "Me and My Frilms"), and
        // every later word could only match after that, so the light ran a paragraph or more
        // ahead of the voice: on 12/1, 13 of the last 40 replies matched under a tenth of their
        // words. Start after the time ("[12:50", "am", and a "]" when the timings keep one).
        var spoken = words[...]
        if let open = words.prefix(10).firstIndex(where: { $0.w.hasPrefix("[") }),
           var close = words[open...].prefix(4).firstIndex(where: {
               $0.w.hasSuffix("]") || ["am", "pm"].contains(MDDoc.normalize($0.w)) }) {
            if close + 1 < words.count, words[close + 1].w == "]" { close += 1 }
            spoken = words[(close + 1)...]
            headingEnd = spoken.first?.s ?? words[close].e
        } else {
            headingEnd = 0
        }
        // Every spoken word against every page word at once (a sequence alignment, the
        // most matches in order), instead of each word grabbing the next match up to 40
        // words ahead: on 12/3 a list number ("2.") matched the "2" in "7 x 2 in" further
        // on, every later word could only match after it, and the light ran a paragraph
        // ahead of the voice (Adam: "they start jumping way ahead of time. That needs to be
        // super solid"). An exact match scores 4, a part-word match 2 (top-left / left),
        // and skipping a word on either side costs nothing, so a spoken word that is not
        // on the page (a list number, a time) is skipped instead of pulling the light on.
        let sp = spoken.compactMap { w -> (norm: String, s: Double)? in
            let n = MDDoc.normalize(w.w)
            return n.isEmpty ? nil : (n, w.s)
        }
        let n = sp.count, m = toks.count
        if n > 0, m > 0, n * m <= 12_000_000 {
            func sim(_ a: String, _ b: String) -> Int32 {
                if a == b { return 4 }
                if a.count >= 3, b.count >= 3, a.contains(b) || b.contains(a) { return 2 }
                return 0
            }
            // back: 1 diagonal (matched), 2 up (spoken word skipped), 3 left (page word skipped)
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
                    let sc = sim(a, toks[j - 1].norm)
                    if sc > 0, prev[j - 1] + sc >= best { best = prev[j - 1] + sc; dir = 1 }
                    cur[j] = best
                    back[i * (m + 1) + j] = dir
                }
                swap(&prev, &cur)
            }
            var i = n, j = m
            var pairs: [(Double, Int)] = []
            while i > 0, j > 0 {
                switch back[i * (m + 1) + j] {
                case 1: pairs.append((sp[i - 1].s, j - 1)); i -= 1; j -= 1
                case 2: i -= 1
                default: j -= 1
                }
            }
            for (t, k) in pairs.reversed() { starts.append(t); idx.append(k) }
        } else {
            // a reply too long to align whole (over 12 million pairs): the old forward match
            for w in spoken {
                let sw = MDDoc.normalize(w.w)
                guard !sw.isEmpty, p < toks.count else { continue }
                let end = min(p + 40, toks.count)
                var hit: Int? = nil
                for j in p..<end where toks[j].norm == sw { hit = j; break }
                guard let j = hit else { continue }
                starts.append(w.s)
                idx.append(j)
                p = j + 1
            }
        }
        self.starts = starts
        tokenIndex = idx
    }

    // the page token being spoken at time t, if any
    func token(at t: Double) -> Int? {
        var lo = 0, hi = starts.count - 1, ans: Int? = nil
        while lo <= hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= t { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return ans.map { tokenIndex[$0] }
    }

    // the time the first matched word of a block is spoken
    func start(ofBlock b: Int, in doc: MDDoc) -> Double? {
        for (k, ti) in tokenIndex.enumerated() where doc.tokens[ti].block == b { return starts[k] }
        return nil
    }

    // the time the sentence holding character c of block b starts (12/7, Adam:
    // a tap "will jump to that sentence"); the block's start when no word of it
    // was matched (the iPhone's ReadAlignment has the same)
    func start(ofSentenceAt c: Int, block b: Int, in doc: MDDoc) -> Double? {
        let mine = doc.tokens.filter { $0.block == b && $0.row == nil }
        guard let tok = mine.last(where: { $0.range.lowerBound <= c }) ?? mine.first else { return start(ofBlock: b, in: doc) }
        for (k, ti) in tokenIndex.enumerated() where doc.tokens[ti].block == b && doc.tokens[ti].sentence == tok.sentence {
            return starts[k]
        }
        return start(ofBlock: b, in: doc)
    }
}

// Which character of a passage the pointer landed on, so a click can go to its
// sentence (12/7). SwiftUI's Text does not say; the passage is laid out again
// with TextKit at the same width, font and line spacing (bold and code left
// out: a click near a sentence's edge may land one off).
struct SentenceClick: ViewModifier {
    let text: String                        // the block's inline markdown
    let size: CGFloat
    let onTap: (Int?, Bool) -> Void         // the character, twice
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .contentShape(Rectangle())
            .onTapGesture(count: 2, coordinateSpace: .local) { at in onTap(index(at), true) }
            .onTapGesture(count: 1, coordinateSpace: .local) { at in onTap(index(at), false) }
    }

    private func index(_ at: CGPoint) -> Int? {
        guard width > 0 else { return nil }
        let plain = String(MDDoc.inline(text).characters)
        guard !plain.isEmpty else { return nil }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        let storage = NSTextStorage(string: plain, attributes: [.font: NSFont.systemFont(ofSize: size), .paragraphStyle: style])
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let box = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        box.lineFragmentPadding = 0
        layout.addTextContainer(box)
        let glyph = layout.glyphIndex(for: at, in: box)
        let u = min(layout.characterIndexForGlyph(at: glyph), plain.utf16.count)
        return plain[..<String.Index(utf16Offset: u, in: plain)].count
    }
}


// MARK: - Updater (public-mirror release channel)
//
// Same model as MarkeMark: a version file the app polls, an "Update to X"
// menu item when it's newer. Here the channel is the public GitHub mirror
// (radam5000/speakyspeak): raw VERSION on main is the truth, the local
// version is a VERSION file build.sh copies into Resources, and updating =
// `git pull --ff-only && ./install.sh` in the clone install.sh recorded via
// the srcPath default. No clone recorded (or gone) → open the repo page
// instead of failing silently.
final class Updater: ObservableObject {
    static let shared = Updater()
    @Published private(set) var availableVersion: String?
    // Set when this launch is the first run of a new version (the previous
    // run's version is remembered in UserDefaults). Drives the menu's
    // "just updated ✓" line — the update itself is otherwise invisible.
    private(set) var justUpdatedFrom: String?

    static let repoPage = "https://github.com/radam5000/speakyspeak"
    private let versionURL = URL(string: "https://raw.githubusercontent.com/radam5000/speakyspeak/main/VERSION")!

    // read once: Settings' version label asks for it on every redraw
    lazy var localVersion: String = {
        guard let u = Bundle.main.url(forResource: "VERSION", withExtension: nil),
              let s = try? String(contentsOf: u, encoding: .utf8) else { return "0" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }()
    // the build number, its own counter (12/5): "Version 2 (build 586)"
    lazy var localBuild: String = {
        guard let u = Bundle.main.url(forResource: "BUILD", withExtension: nil),
              let s = try? String(contentsOf: u, encoding: .utf8) else { return "" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }()
    var versionLabel: String { localBuild.isEmpty ? "Version \(localVersion)" : "Version \(localVersion) (build \(localBuild))" }

    func start() {
        let d = UserDefaults.standard
        if let prev = d.string(forKey: "lastRunVersion"), prev != localVersion {
            justUpdatedFrom = prev
            // Explicit post-update confirmation: without this, the first
            // Settings visit after a relaunch showed only the idle "Checked
            // automatically once a day" caption and the update read as
            // unconfirmed (Adam, 2026-08-18). The silent startup check below
            // leaves checkResult alone unless it finds something newer.
            checkResult = "Updated from \(prev) ✓ You're on the latest version."
            // Spoken confirmation, once, on the first launch after an update —
            // the app's own voice IS the "it worked" signal (and proof the
            // pipeline survived the update). Never on normal launches; silent
            // when speech is off, muted, or something is already playing
            // (Settings keeps the visual record either way). Delayed a beat so
            // launch work settles and the deck's state is real.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [self] in
                let deck = Deck.shared
                guard deck.enabled, !deck.muted, !deck.isPlaying,
                      VoicePreviewer.shared.state == .idle else { return }
                let spoken = localVersion.replacingOccurrences(of: ".", with: " point ")
                VoicePreviewer.shared.announce("SpeakySpeak updated to \(spoken).")
            }
        }
        d.set(localVersion, forKey: "lastRunVersion")
        check()
        Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in self?.check() }
    }

    // Manual checks (the Settings button) also report "up to date" / failure;
    // the silent daily check leaves checkResult alone unless it finds one.
    @Published private(set) var checking = false
    @Published private(set) var checkResult: String?

    func checkNow() {
        guard !checking else { return }
        checking = true
        checkResult = nil
        check(manual: true)
    }

    // API first: raw.githubusercontent.com sits behind a ~5-minute CDN cache,
    // which told a user "You're on the latest version" one minute after a
    // release shipped (2026-08-18). The contents API is uncached; the
    // unauthenticated rate limit (60/hour/IP) is ample for a daily poll plus
    // manual clicks. The raw URL stays as the fallback for rate-limit or API
    // outage — a slightly stale answer beats no answer.
    private let apiVersionURL = URL(string: "https://api.github.com/repos/radam5000/speakyspeak/contents/VERSION?ref=main")!

    private func check(manual: Bool = false) {
        var req = URLRequest(url: apiVersionURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/vnd.github.raw", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            guard let self else { return }
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            let remote = ok ? data.flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines) : nil
            if let remote, !remote.isEmpty, remote.count < 32 {
                self.applyCheck(remote: remote, manual: manual)
            } else {
                self.checkRawFallback(manual: manual)
            }
        }.resume()
    }

    private func checkRawFallback(manual: Bool) {
        var req = URLRequest(url: versionURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self else { return }
            let remote = data.flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let remote, !remote.isEmpty, remote.count < 32 {
                self.applyCheck(remote: remote, manual: manual)
            } else {
                DispatchQueue.main.async {
                    self.checking = false
                    if manual { self.checkResult = "Couldn't reach the update server." }
                }
            }
        }.resume()
    }

    private func applyCheck(remote: String, manual: Bool) {
        DispatchQueue.main.async {
            self.checking = false
            self.availableVersion = Self.newer(remote, than: self.localVersion) ? remote : nil
            if self.availableVersion != nil {
                dlog("update available: \(remote) (local \(self.localVersion))")
            } else if manual {
                self.checkResult = "You're on the latest version."
            }
        }
    }

    static func newer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // Update progress, surfaced in Settings. Rewritten 2026-08-18 after a
    // real field failure: the old one-shot chain ended in
    // `... && pkill -x SpeakySpeak; open -g ...`, and on the 1.0.8->1.0.9
    // update the pkill silently did nothing from the app-spawned shell (the
    // same command worked instantly from a terminal; cause never isolated).
    // install.sh had already succeeded, so the user saw a working button,
    // no feedback, and no relaunch — the worst combination. The redesign
    // removes the external kill entirely: the child script only pulls,
    // builds, and writes a marker; the APP notices the marker, shows state,
    // and terminates itself while a waiter process relaunches it.
    enum UpdatePhase {
        case idle
        case running
        case relaunching
        case failed(String)
        // The user's own edits in the clone clash with the update; the clone
        // was put back as it was (scripts/update.sh exit 3).
        case localChanges
    }
    @Published var phase: UpdatePhase = .idle

    private static let installedMarker = speechRoot + "/.update-installed"
    private static let failedMarker = speechRoot + "/.update-failed"

    func performUpdate() {
        if case .running = phase { return }
        if case .relaunching = phase { return }
        let src = UserDefaults.standard.string(forKey: "srcPath") ?? ""
        guard !src.isEmpty, FileManager.default.isExecutableFile(atPath: src + "/install.sh") else {
            NSWorkspace.shared.open(URL(string: Self.repoPage)!)
            return
        }
        dlog("updating from \(src)")
        phase = .running

        // Every step's output lands in update.log — the old chain logged only
        // install.sh, which made its one field failure undiagnosable from logs.
        // scripts/update.sh (1.2.19) carries the user's own edits across the
        // update instead of failing on them; a clone older than that script
        // still gets the plain pull. Its exit codes pick the message.
        let script = """
        LOG=\(speechRoot)/update.log
        mkdir -p /tmp/claude-speech
        rm -f \(Self.installedMarker) \(Self.failedMarker)
        {
          echo "=== update started $(date) ==="
          cd \"\(src)\" || exit 4
          if [ -f scripts/update.sh ]; then bash scripts/update.sh; else git pull --ff-only && ./install.sh; fi
        } >> "$LOG" 2>&1
        rc=$?
        if [ $rc -eq 0 ]; then
          echo "=== update install ok $(date) ===" >> "$LOG"
          touch \(Self.installedMarker)
        else
          echo "=== update FAILED rc=$rc $(date) ===" >> "$LOG"
          case $rc in
            2) msg="could not reach GitHub; check the connection and try again" ;;
            3) msg="LOCAL-CHANGES" ;;
            4) msg="this copy cannot update itself; details in $LOG" ;;
            *) msg="a step failed (rc=$rc); log: $LOG" ;;
          esac
          echo "$msg" > \(Self.failedMarker)
        fi
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script]
        do { try p.run() } catch {
            phase = .failed("could not start the updater: \(error.localizedDescription)")
            return
        }

        let deadline = Date().addingTimeInterval(300)
        // .common, not .default: while a menu is open or a window is dragged
        // the run loop sits in tracking mode and a .default timer stops
        // firing, so the marker went unnoticed and "Updating…" hung there.
        let poll = Timer(timeInterval: 0.5, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let fm = FileManager.default
            if fm.fileExists(atPath: Self.installedMarker) {
                t.invalidate()
                dlog("update installed; relaunching")
                self.phase = .relaunching
                self.relaunch()
            } else if let msg = try? String(contentsOfFile: Self.failedMarker, encoding: .utf8) {
                t.invalidate()
                let reason = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                dlog("update failed: \(reason)")
                self.phase = reason == "LOCAL-CHANGES" ? .localChanges : .failed(reason)
            } else if Date() > deadline {
                t.invalidate()
                dlog("update timed out")
                self.phase = .failed("timed out after 5 minutes; log: \(speechRoot)/update.log")
            }
        }
        RunLoop.main.add(poll, forMode: .common)
    }

    func stageDemoClash() { availableVersion = "1.2.20"; phase = .localChanges }

    /// For a clone whose own edits clash with an update: the user's Claude
    /// does the merge, since only it (with them) can say which side to keep.
    static func mergePrompt(version: String) -> String {
        let src = UserDefaults.standard.string(forKey: "srcPath") ?? "~/speakyspeak"
        return """
        SpeakySpeak (the Mac app that reads Claude Code replies aloud) could not update itself to \(version): my copy at \(src) has changes of its own that clash with the update. The updater put everything back as it was.

        1. Read the end of \(speechRoot)/update.log, then `cd \(src)` and run `git status` and `git log --oneline -5`.
        2. Commit any uncommitted edits, `git fetch`, then rebase them onto the update: `git rebase @{u}`.
        3. For each conflict, keep what my change was for and take the update everywhere else. If a conflict is a real either-or, ask me.
        4. Run ./install.sh, then tell me in two lines what you kept of mine.
        """
    }

    // Quit ourselves and let a detached waiter reopen the new bundle. The
    // waiter keys off our pid actually exiting, so there is no kill race and
    // no reliance on signalling a GUI app from a child shell.
    private func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c",
            "while /bin/kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; " +
            "open -g \"$HOME/Applications/SpeakySpeak.app\""]
        try? p.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
    }
}

// MARK: - Feedback
//
// Two ways to report a problem, both reachable from Settings ▸ About & support
// (they used to live in the status-item menu; that menu got too tall to fit on
// short screens, 2026-08-17). openMailReport() is the one-click path; the
// clipboard prompt is for people who'd rather have their own Claude Code
// gather the logs and write the mail for them.
enum Feedback {
    static let address = "hi@speakyspeak.com"

    // Opens the user's mail client addressed to hi@speakyspeak.com with the
    // diagnostic context pre-filled (version, macOS, resolved engine, hook.log
    // tail), so a report arrives debuggable without a follow-up round trip.
    // The reporter never has to know the address or what to include.
    static func openMailReport() {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var engine = SettingsStore.shared.engine.rawValue
        if engine.isEmpty {   // .auto — resolve the same way the hook does
            let kokoro = NSHomeDirectory() + "/.local/bin/mlx_audio.tts.generate"
            engine = FileManager.default.isExecutableFile(atPath: kokoro) ? "kokoro" : "say"
        }
        var logTail = ""
        if let log = try? String(contentsOfFile: speechRoot + "/hook.log", encoding: .utf8) {
            logTail = log.split(separator: "\n").suffix(6).joined(separator: "\n")
        }
        let body = """


        ---
        SpeakySpeak \(Updater.shared.versionLabel) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · engine: \(engine)
        hook.log tail:
        \(logTail)
        """
        var comps = URLComponents()
        comps.scheme = "mailto"
        comps.path = address
        comps.queryItems = [URLQueryItem(name: "subject", value: "SpeakySpeak feedback"),
                            URLQueryItem(name: "body", value: body)]
        if let url = comps.url { NSWorkspace.shared.open(url) }
    }

    // Pasted into the user's own Claude Code session. The VERSION path is the
    // one build.sh installs (Contents/Resources/VERSION) — keep them in step.
    static let claudePrompt = """
    SpeakySpeak, the macOS menu-bar app that reads Claude Code replies aloud, is misbehaving and I want to send a bug report.

    1. Run scripts/doctor.sh in the folder SpeakySpeak was installed from, and read the last 40 lines of /tmp/claude-speech/hook.log.
    2. Read ~/Library/Logs/speakyspeak-tts.err.log if it exists.
    3. Read the installed version in ~/Applications/SpeakySpeak.app/Contents/Resources/VERSION.
    4. Ask me to describe the problem in a sentence or two, then write a short plain report: my description, the version, my macOS version, and the log lines that look relevant.
    5. Open a pre-filled draft with: open "mailto:hi@speakyspeak.com?subject=SpeakySpeak%20report&body=<the url-encoded report>"

    Do not send anything yourself. I will read the draft and send it.
    """

    static func copyClaudePrompt() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(claudePrompt, forType: .string)
    }
}

// MARK: - Rainbow ripple (audio is waiting behind a paused reply)
//
// Adam's design (2026-08-16, after a 3-pulse white flash proved too easy to
// miss): while a queued reply is held because the current one is paused, the
// HUD washes rainbow, continuously, until any interaction — a hover counts —
// or until playback resumes. Persistent beats bright: you can't walk past it.
//
// Revised 2026-08-16 (aurora pass): six drifting blobs over a turning conic
// ground. Revised again 2026-08-16 after a live screenshot — three faults, all
// fixed here:
//   1. flat salmon tint. The conic ground plus solid single-hue blobs meant a
//      frozen frame showed whatever hues had drifted together. Now the ground
//      is a LINEAR spectrum tiling a full 12-hue wheel across ~1.15 card
//      widths, so every instant shows the whole rainbow across the card. This
//      is guaranteed geometrically, not statistically.
//   2. ugly orange rim. The angular rainbow rim is gone. The outline is white:
//      a crisp hairline plus a soft double white bloom, breathing.
//   3. vertical line artifact on the left. That was the conic gradient's seam,
//      where its first and last stop met at 180°. No conic remains, so there
//      is no seam to hide.
// The blobs survive, as rainbow patches rather than colour blobs: each fills
// with the same spectrum at its own phase / angle / wavelength, masked by a
// radial falloff (.destinationIn inside a nested layer), so they displace hue
// locally for swirl without ever being one colour and without a hard edge.
//
// Motion is derived ENTIRELY from tl.date.timeIntervalSinceReferenceDate with
// fixed per-blob constants: no per-frame randomness, deterministic, and the
// incommensurate frequencies mean the composite takes many minutes to repeat.
//
// Two clocks, deliberately separate:
//   • motion  — absolute time, so it never opens on the same frame twice
//   • opacity — a fade envelope off `onAt`/`offAt` (2.0s in, 0.5s out)
// `running` (not `active`) gates the TimelineView: it stays true through the
// fade-out and only then flips false, at which point nothing is drawn and the
// timeline is paused — zero CPU while idle.
struct RainbowRipple: View {
    var active: Bool
    var corner: CGFloat = 15
    @Environment(\.colorScheme) private var scheme

    @State private var onAt: Date?      // activation — fade-in origin
    @State private var offAt: Date?     // dismissal — fade-out origin
    @State private var running = false  // the only thing that unpauses the timeline
    @State private var stopToken = 0    // cancels a pending stop if we re-activate
    // After five minutes the ripple stops moving and holds its last frame
    // until the user touches the panel (Adam, 2026-09-24): it once ran 19
    // hours straight overnight at ~8% of a core. Still visible, costs nothing.
    @State private var frozen = false
    private let moveFor: Double = 5 * 60

    private let fadeIn = 2.0
    private let fadeOut = 0.5

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !running || frozen)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            let env = envelope(at: tl.date)
            let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
            ZStack {
                if env > 0.002 {
                    // a barely-there breath on top of the envelope so a
                    // long-held ripple never sits perfectly still
                    let breath = 0.90 + 0.10 * sin(t * 1.1)
                    aurora(t: t)
                        .clipShape(shape)
                        .opacity(washOpacity * env * breath)

                    // Outline: white only. A crisp hairline for definition over
                    // any desktop, then the same edge again wider and dimmer
                    // with two stacked white shadows — tight halo plus wide
                    // bloom into the panel's transparent margin. The glow
                    // breathes on a slower sine than the wash, so the border
                    // and the interior never pulse in lockstep.
                    let glow = 0.80 + 0.20 * sin(t * 1.3)
                    shape.strokeBorder(Color.white.opacity(0.92 * env), lineWidth: 1.2)
                    shape.strokeBorder(Color.white.opacity(0.45 * env * glow), lineWidth: 2.4)
                        .shadow(color: Color.white.opacity(0.42 * env * glow), radius: 4)
                        .shadow(color: Color.white.opacity(0.26 * env * glow), radius: 11)
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            // the HUD can be built with attention already wanted
            if active { onAt = Date(); offAt = nil; running = true; freezeLater() }
        }
        .onChange(of: active) { _, now in
            stopToken &+= 1
            if now {
                // Re-activation, possibly mid-fade-out: instead of snapping
                // back to full (the "jerk at the very end" Adam saw), back-date
                // the rise so the envelope CONTINUES from its current value —
                // the end fades into the beginning.
                let cur = envelope(at: Date())
                offAt = nil
                onAt = Date().addingTimeInterval(-unsmooth(cur) * fadeIn)
                running = true
                frozen = false
                freezeLater()
            } else if running {
                frozen = false   // let the fade-out play
                let token = stopToken
                offAt = Date()
                DispatchQueue.main.asyncAfter(deadline: .now() + fadeOut + 0.05) {
                    guard stopToken == token else { return }   // re-activated
                    running = false; onAt = nil; offAt = nil
                }
            }
        }
    }

    private func freezeLater() {
        let token = stopToken
        DispatchQueue.main.asyncAfter(deadline: .now() + moveFor) {
            guard stopToken == token, running, offAt == nil else { return }
            frozen = true
        }
    }

    // MARK: fade envelope

    // 0 → 1 over fadeIn, then 1 → 0 over fadeOut once dismissed. The rise is
    // frozen at the dismissal instant so a ripple killed early fades from
    // wherever it got to, instead of still climbing while it leaves.
    private func envelope(at now: Date) -> Double {
        guard running, let on = onAt else { return 0 }
        let cut = min(now, offAt ?? now)
        let rise = smooth(cut.timeIntervalSince(on) / fadeIn)
        guard let off = offAt else { return rise }
        return rise * (1 - smooth(now.timeIntervalSince(off) / fadeOut))
    }

    private func smooth(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c * c * (3 - 2 * c)   // smoothstep — no hard corners at either end
    }

    // inverse of smooth(): what rise-progress produces this envelope value —
    // used to restart a fade-in from mid-air without a brightness jump
    private func unsmooth(_ e: Double) -> Double {
        var lo = 0.0, hi = 1.0
        for _ in 0..<24 {
            let m = (lo + hi) / 2
            if smooth(m) < e { lo = m } else { hi = m }
        }
        return (lo + hi) / 2
    }

    // MARK: palette (light needs more saturation and less brightness — a pale
    // card washes out long before a dark one does)

    private var sat: Double { scheme == .dark ? 0.88 : 0.95 }
    private var bright: Double { scheme == .dark ? 1.00 : 0.82 }
    private var washOpacity: Double { scheme == .dark ? 0.62 : 0.55 }

    // 12 steps, not 6: SwiftUI interpolates gradients in RGB, and a 6-step
    // wheel interpolated that way muddies the cyan/magenta halves. 12 keeps
    // every band recognisably its own colour.
    private static let steps = 12
    private var spectrum: [Color] {
        (0..<Self.steps).map {
            Color(hue: Double($0) / Double(Self.steps), saturation: sat, brightness: bright)
        }
    }

    // MARK: the spectrum shading
    //
    // A linear gradient along `angle`, carrying `cycles` complete hue wheels
    // across the box's extent along that axis — cycles ≈ 1 means the whole
    // rainbow is visible across the card AT EVERY INSTANT, which is the whole
    // point of this rewrite. Extra wheels are tiled past both ends so the
    // gradient never runs out and clamps to a flat end colour.
    //
    // `phase` slides the whole thing along the axis by exactly one wheel per
    // unit, so it loops seamlessly: there is no start/end meeting point on
    // screen at any time. (That meeting point, in the old conic ground, was
    // the vertical line on the left.)
    private func spectrumShading(size: CGSize, phase: Double,
                                 angle: Double, cycles: Double) -> GraphicsContext.Shading {
        let w = size.width, h = size.height
        let dx = cos(angle), dy = sin(angle)
        let extent = abs(dx) * w + abs(dy) * h        // box extent along the axis
        let wheelLen = max(extent / max(cycles, 0.05), 1)
        let reps = Int(cycles.rounded(.up)) + 3       // margin at both ends
        let total = wheelLen * Double(reps)
        let shift = (phase - phase.rounded(.down)) * wheelLen
        let cx = w / 2, cy = h / 2
        let start = CGPoint(x: cx - dx * (total / 2 + shift),
                            y: cy - dy * (total / 2 + shift))
        let end = CGPoint(x: start.x + dx * total, y: start.y + dy * total)
        var colors: [Color] = []
        colors.reserveCapacity(reps * Self.steps + 1)
        let wheel = spectrum
        for _ in 0..<reps { colors.append(contentsOf: wheel) }
        colors.append(wheel[0])                       // close the last wheel
        return .linearGradient(Gradient(colors: colors), startPoint: start, endPoint: end)
    }

    // MARK: the aurora

    private func aurora(t: Double) -> some View {
        // plusLighter glows on a dark card; on a light one it clips to white
        // almost immediately, so light mode screens instead
        let blend: GraphicsContext.BlendMode = scheme == .dark ? .plusLighter : .screen
        return Canvas(opaque: false, rendersAsynchronously: false) { ctx, size in
            let w = size.width, h = size.height
            let base = min(w, h)
            let full = Path(CGRect(origin: .zero, size: size))

            // GROUND — the guaranteed rainbow. Slides left-to-right at roughly
            // one card width every 12s (brisk enough to read as alive without
            // strobing), on an axis that rocks a few degrees either side of
            // horizontal so the bands lean and sway rather than marching.
            ctx.opacity = 0.80
            ctx.fill(full, with: spectrumShading(size: size,
                                                 phase: t * 0.085,
                                                 angle: 0.30 * sin(t * 0.13),
                                                 cycles: 1.15))
            ctx.opacity = 1

            // BLOBS — organic swirl. Each is the same spectrum at its own
            // phase offset, angle and wavelength, so it displaces hue locally
            // instead of tinting; masked by a radial falloff so it has no edge.
            for blob in Self.blobs {
                let cx = w * (0.5 + blob.ax * sin(t * blob.fx * Self.speed + blob.px))
                let cy = h * (0.5 + blob.ay * cos(t * blob.fy * Self.speed + blob.py))
                let r = base * blob.r * (1 + 0.20 * sin(t * blob.fr * Self.speed + blob.pr))

                ctx.drawLayer { layer in
                    layer.blendMode = blend
                    layer.opacity = blob.alpha
                    layer.addFilter(.blur(radius: base * 0.06))
                    // scale the context rather than the rect, so the radial
                    // falloff stretches with the ellipse instead of leaving
                    // transparent caps on the long axis
                    layer.translateBy(x: cx, y: cy)
                    layer.scaleBy(x: blob.aspect, y: 1)
                    layer.translateBy(x: -cx / blob.aspect, y: -cy)

                    let rect = CGRect(x: cx / blob.aspect - r, y: cy - r,
                                      width: r * 2, height: r * 2)
                    layer.drawLayer { patch in
                        // the patch's own rainbow: offset by at most ±0.16 of a
                        // wheel from the ground, so where it lands additively
                        // it lands on a NEIGHBOURING hue. Bigger offsets sum to
                        // complementaries, which is exactly how an additive
                        // rainbow turns into grey.
                        let ph = t * 0.085 + blob.hueOffset + 0.05 * sin(t * blob.fh + blob.ph)
                        let ang = blob.angle + 0.45 * sin(t * blob.fa + blob.pa)
                        patch.fill(Path(rect.insetBy(dx: -r, dy: -r)),
                                   with: spectrumShading(size: size, phase: ph,
                                                         angle: ang, cycles: blob.cycles))
                        patch.blendMode = .destinationIn
                        patch.fill(Path(ellipseIn: rect),
                                   with: .radialGradient(
                                       Gradient(stops: [
                                           .init(color: .white, location: 0),
                                           .init(color: Color.white.opacity(0.80), location: 0.38),
                                           .init(color: Color.white.opacity(0.34), location: 0.68),
                                           .init(color: Color.white.opacity(0), location: 1)]),
                                       center: CGPoint(x: rect.midX, y: rect.midY),
                                       startRadius: 0, endRadius: max(r, 1)))
                    }
                }
            }
        }
        // a slow global hue drift on top of everything — a rotation preserves
        // full-spectrum coverage (it just relabels which band is where), so the
        // cast keeps changing without any frame losing hues. Two incommensurate
        // rates mean it never settles into a loop.
        .hueRotation(.degrees(t * 9 + sin(t * 0.037) * 34))
    }

    // MARK: blob constants (fixed — this is the whole "randomness")

    private static let speed = 1.1   // radians/sec base — brisk enough that the swirl visibly never stops

    private struct Blob {
        let hueOffset, ax, ay, fx, fy, px, py, r, fr, pr: Double
        let aspect, alpha, cycles, angle, fh, ph, fa, pa: Double
    }

    // Frequencies are drawn from an incommensurate set (1, 0.61803, 0.35867,
    // 0.24219, 0.78615, 0.47128) and paired differently per axis per blob, so
    // no two blobs share a period and the composite doesn't visibly cycle.
    // hueOffset stays inside ±0.16 of a wheel — see the note in aurora().
    private static let blobs: [Blob] = [
        Blob(hueOffset:  0.14, ax: 0.34, ay: 0.30, fx: 1.00000, fy: 0.61803,
             px: 0.00, py: 1.10, r: 0.62, fr: 0.35867, pr: 0.40,
             aspect: 1.5, alpha: 0.30, cycles: 0.85, angle:  0.35,
             fh: 0.211, ph: 0.00, fa: 0.127, pa: 1.30),
        Blob(hueOffset: -0.11, ax: 0.30, ay: 0.34, fx: 0.61803, fy: 0.35867,
             px: 2.10, py: 0.30, r: 0.55, fr: 0.78615, pr: 1.90,
             aspect: 1.3, alpha: 0.28, cycles: 1.20, angle: -0.42,
             fh: 0.163, ph: 2.40, fa: 0.191, pa: 4.10),
        Blob(hueOffset:  0.08, ax: 0.38, ay: 0.26, fx: 0.35867, fy: 0.78615,
             px: 4.05, py: 3.30, r: 0.58, fr: 0.47128, pr: 3.10,
             aspect: 1.7, alpha: 0.27, cycles: 0.95, angle:  0.78,
             fh: 0.239, ph: 5.00, fa: 0.109, pa: 2.20),
        Blob(hueOffset: -0.16, ax: 0.28, ay: 0.36, fx: 0.78615, fy: 0.24219,
             px: 1.55, py: 5.05, r: 0.50, fr: 0.61803, pr: 0.90,
             aspect: 1.2, alpha: 0.29, cycles: 1.35, angle: -0.90,
             fh: 0.148, ph: 1.15, fa: 0.223, pa: 0.55),
        Blob(hueOffset:  0.05, ax: 0.36, ay: 0.28, fx: 0.24219, fy: 1.00000,
             px: 3.60, py: 2.45, r: 0.60, fr: 0.35867, pr: 5.20,
             aspect: 1.6, alpha: 0.26, cycles: 0.75, angle:  0.12,
             fh: 0.197, ph: 3.75, fa: 0.151, pa: 5.60),
    ]
}
extension View {
    // The mini player's surface: an opaque card, so its contrast never depends
    // on the wallpaper behind it. The Glassy and Glassier looks are gone
    // (Adam, 2026-11-29: "fix all the visual problems with the glassy versions,
    // or maybe we should just get rid of the glassy versions to simplify").
    //
    // No SwiftUI shadow here: the panel sets hasShadow = true, and the opaque
    // card gives the window shadow a crisp shape to trace. A soft shadow inside
    // a clear, non-opaque window draws a grainy halo instead (Adam, 2026-08-24).
    func hudSurface(cornerRadius r: CGFloat, fill: Color, stroke: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: r, style: .continuous)
        return self.background(shape.fill(fill).overlay(shape.strokeBorder(stroke)))
    }
}

// MARK: - Compact HUD (auto-shows under the menu-bar icon while speaking)
//
// A tiny floating panel that drops under the icon whenever a reply starts and
// fades out shortly after it goes quiet. It can be dragged anywhere and carries
// a full transport — back-track / back-10 / play-pause / forward-10 / skip — so
// a single click controls what you're hearing without opening the full deck and
// without the mute/pause "stop everything" side effects. Its surface is an
// opaque card (hudSurface).

struct MiniDeckView: View {
    @ObservedObject var deck = Deck.shared
    @ObservedObject var settings = SettingsStore.shared
    @ObservedObject var mini = MiniHUDController.shared
    @Environment(\.colorScheme) private var scheme
    var onHover: (Bool) -> Void = { _ in }
    @State private var scrubHover = false     // pointer over the progress line
    @State private var scrubbing = false      // drag in progress

    var body: some View {
        let theme = Theme.of(scheme)
        let cardW: CGFloat = 264
        VStack(spacing: 8) {
            HStack(spacing: 7) {
                // hide until the next reply, then expand, side by side at the
                // top left: the full deck's pair in the same spot (Adam, 12/3).
                // No pin (Adam picked option A, 11/22): a mini player you open
                // stays up anyway, and Always is in the right-click menu.
                WindowPair(theme: theme, full: false)
                MeterReader { m in Spark(size: 12, pulse: deck.isPlaying ? m.level : 0) }
                Text(deck.shown?.title ?? "SpeakySpeak")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .layoutPriority(1)   // the name never gets squeezed by the preview
                // The opening words of what's being read, running across the
                // rest of the bar. This replaced a "1 of 13" run counter
                // (Adam, 2026-08-23): on a panel with no other text, knowing
                // WHAT is being read beats knowing where it sits in a queue.
                // The counter still lives on the popover's now-playing card.
                let waiting = deck.micWaitName.map { "Mic: \($0)" }
                if let line = waiting ?? deck.shown?.preview, !line.isEmpty {
                    Text("· \(line)")
                        .font(.system(size: 10))
                        // Deliberately stronger than the palette's secondary,
                        // which measures 3.28:1 on the light card — under the
                        // 4.5:1 AA floor and unreadable at 10pt once anything
                        // dims it. Dialling the primary text back to 70% gives
                        // 5.74:1 light / 6.24:1 dark and still reads as
                        // subordinate to the session name. (Adam reported this
                        // twice, 2026-08-24; the card's translucency was the
                        // other half.)
                        .foregroundStyle(theme.text.opacity(0.70))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(deck.micWaitLine ?? "")
                        .accessibilityLabel(deck.micWaitLine ?? "Now reading: \(line)")
                } else {
                    Spacer(minLength: 0)
                }
                // the same ⋯ as every window, at the right end (Adam, 12/8)
                PlayerMenuButton(theme: theme, size: 13)
                    .frame(width: 18)
            }
            HStack(spacing: 0) {
                // far left: restart this reply, then step back to the previous one
                let noBack = deck.currentID == nil && deck.historyCount == 0
                miniButton("backward.end.fill", theme) { deck.backTrack() }
                    .disabled(noBack)
                    .opacity(noBack ? 0.3 : 1)
                Spacer(minLength: 4)
                // center cluster: nudge back / play-pause / nudge forward
                HStack(spacing: 14) {
                    miniButton("gobackward.10", theme) { deck.skip(-10) }
                    Button(action: { deck.togglePlay() }) {
                        let bars = deck.shownPlaying || deck.waitingForNext
                        ZStack {
                            Circle().fill(LinearGradient(colors: [Theme.accent, Theme.accentDeep],
                                                         startPoint: .top, endPoint: .bottom))
                            Image(systemName: bars ? "pause.fill" : "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: bars ? 0 : 1)
                        }
                        .frame(width: 32, height: 32)
                        .modifier(LevelScale())
                        .shadow(color: Theme.accent.opacity(0.35), radius: 4, y: 1)
                        .waitingRing(deck.waitingForNext)
                    }
                    .buttonStyle(.plain)
                    .noWindowDrag()
                    .help(Deck.playHelp(deck))
                    .accessibilityLabel(Deck.playLabel(deck))
                    miniButton("goforward.10", theme) { deck.skip(10) }
                }
                Spacer(minLength: 4)
                // far right: skip to the next reply (stop this one)
                miniButton("forward.end.fill", theme) { deck.playNext() }
                    .disabled(!deck.shownPlaying && !deck.hasQueued)
                    .opacity(!deck.shownPlaying && !deck.hasQueued ? 0.35 : 1)
            }
            .padding(.horizontal, 2)
            miniProgress(theme)
            if settings.claudeChin && (demoScene == nil || demoChin) {
                ClaudeStrip(theme: theme).padding(.top, 6)
                    // the drawer's height, measured unseen (see ClaudeChin)
                    .background(alignment: .top) {
                        ClaudeDetails(theme: theme, rolled: true)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {
                                mini.drawerHeight = $0 + 8 + 4   // + the stack's spacing + top padding
                            }
                    }
                if mini.drawerOpen {
                    ClaudeDetails(theme: theme, rolled: true)
                        .padding(.top, 4)
                        .noWindowDrag()   // its refresh button and link are controls
                        .fadeInOnAppear()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(width: cardW)
        .hudSurface(cornerRadius: 15, fill: theme.card, stroke: theme.cardStroke)
        .overlay(RainbowRipple(active: deck.attentionWanted))
        .contextMenu { PlayerMenuItems() }
        // transparent margin so the white flash can bloom past the card edge
        // instead of being hard-clipped at the panel's rectangular bounds
        .padding(18)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { deck.clearAttention() }   // a simple touch ends the ripple
            onHover(inside)
        }
    }

    // A thin glowing progress line at the bottom — how far into the reply you
    // are, and a scrubber: drag anywhere along it to seek. Three details make
    // it work in a floating panel:
    //   • .noWindowDrag() marks the line as a control, so a drag here seeks
    //     instead of moving the panel (same marker as the full deck's Scrubber;
    //     ClickThroughHostingView reads it)
    //   • the hit target is 14pt tall against a 3–4pt line, pulled back to the
    //     original layout height with negative padding so the card doesn't grow
    //   • seek() fires on END, not per frame — writing AVAudioPlayer.currentTime
    //     every frame stutters the audio. During the drag we push deck.progress
    //     (with deck.scrubbing suppressing the meter's writeback) so the line
    //     tracks the pointer, then commit once on release.
    //   • the line itself is ProgressLineView, moved by the meter (ProgressLineNote)
    private func miniProgress(_ theme: Theme) -> some View {
        let live = scrubHover || scrubbing
        let lineH: CGFloat = live ? 4 : 3
        let thumb: CGFloat = scrubbing ? 11 : 8
        return GeometryReader { geo in
            let w = max(geo.size.width, 1)
            // layers moved by the meter, not SwiftUI: see ProgressLineNote.
            // During a drag deck.progress is the pointer (scrubbing stops the
            // meter writing it back), so one source draws both cases.
            ProgressLine(style: .init(track: NSColor(theme.track).cgColor, lineHeight: lineH,
                                      thumb: thumb, thumbVisible: live,
                                      minFill: 0, glow: true, clampThumb: true))
            .frame(maxHeight: .infinity)          // 3–4pt line, 14pt grab area
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if !scrubbing { scrubbing = true; deck.scrubbing = true }
                        deck.progress = Double(min(max(0, v.location.x / w), 1)) * deck.duration
                    }
                    .onEnded { v in
                        let f = Double(min(max(0, v.location.x / w), 1))
                        deck.seek(to: f * deck.duration)
                        deck.scrubbing = false
                        scrubbing = false
                    })
            .onHover { scrubHover = $0 }
        }
        .frame(height: 14)
        // the row still DRAWS and HIT-TESTS 14pt tall; negative padding reports
        // 4pt to the VStack so the panel's fittingSize (and the ~84pt card)
        // is unchanged. Drop this line if the card should just get taller.
        .padding(.vertical, -5)
        .noWindowDrag()
        // same story as the full deck's Scrubber: shapes + gesture were no
        // accessibility element at all — VO could neither hear the position
        // nor seek. VO up/down seeks in 10s steps.
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(fmtTime(deck.progress)) of \(fmtTime(deck.duration))")
        .accessibilityAdjustableAction { direction in
            let step: Double = direction == .increment ? 10 : -10
            deck.seek(to: max(0, min(deck.duration, deck.progress + step)))
        }
        .animation(.easeOut(duration: 0.12), value: live)
    }

    // Bare glyphs, no key behind them (Adam preferred flat icons, 2026-08-25).
    private func miniButton(_ symbol: String, _ theme: Theme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.text.opacity(0.75))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // a drag that starts on a key presses the key; only the card's own
        // background moves the panel
        .noWindowDrag()
        .help(Self.hint(for: symbol))
        // .help() is only the VO hint; without a label these were bare
        // unnamed buttons to VoiceOver
        .accessibilityLabel(Self.axLabel(for: symbol))
    }

    private static func hint(for symbol: String) -> String {
        switch symbol {
        case "backward.end.fill": return "Restart · back one reply"
        case "gobackward.10":     return "Back 10 seconds"
        case "goforward.10":      return "Forward 10 seconds"
        case "forward.end.fill":  return "Skip: stop this reply"
        default:                  return ""
        }
    }

    private static func axLabel(for symbol: String) -> String {
        switch symbol {
        case "backward.end.fill": return "Restart this reply, or go back one"
        case "gobackward.10":     return "Back 10 seconds"
        case "goforward.10":      return "Forward 10 seconds"
        case "forward.end.fill":  return "Skip this reply"
        default:                  return ""
        }
    }
}

// A nonactivating panel won't make its buttons clickable on first hit unless the
// hosting view accepts the first mouse — without this you'd have to click twice.
//
// It also MOVES THE PANEL. macOS 27 took the AppKit freebie away: setting
// isMovableByWindowBackground used to mean a press on the card's background was
// swallowed by AppKit and dragged the window, and on 27 that never fires — the
// hosting view gets the mouse-down instead, so the mini player sat frozen
// wherever it last was (Adam, 2026-09-14, first day on macOS 27). Probe
// evidence behind this fix (scratch probes, same day):
//   • NSHostingView hit-tests as ONE view — its hitTest answers "me" at every
//     point of the card, even directly over a NoWindowDrag marker
//   • a mouse-down dispatched at the card background is DELIVERED to it rather
//     than being taken for a window drag
// So the view starts the drag itself (below). isMovableByWindowBackground stays on — where AppKit
// does run the drag it never delivers the mouse-down, so the two can never both
// move the panel.
// Covered by tests/run-panel-drag-test.sh, which extracts the block below.
// Scrolls the full deck's biggest scroll view by itself and reports the gaps
// between frames on the main thread (demo instances only; SPEAKYSPEAK_DEMO_PERF).
enum PerfCount {
    static let on = demoScene != nil && ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_PERF"] != nil
    nonisolated(unsafe) static var counts: [String: Int] = [:]
    static func hit(_ k: String) -> Bool { if on { counts[k, default: 0] += 1 }; return true }
    static func report() -> String { counts.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") }
}

enum PerfProbe {
    static func run(seconds: Double) {
        guard let root = PopOutController.shared.window?.contentView else { print("perf: no window"); exit(1) }
        var all: [NSScrollView] = []
        func walk(_ v: NSView) { if let s = v as? NSScrollView { all.append(s) }; v.subviews.forEach(walk) }
        walk(root)
        // SPEAKYSPEAK_DEMO_PERF_PANE=list: the list (the leftmost scroll view) instead
        // of the biggest; SPEAKYSPEAK_DEMO_PERF_RESIZE=1: no scroll, the window's
        // width swung between 700 and 1300 pt instead, as a hand drags it (12/6)
        let env = ProcessInfo.processInfo.environment
        let tall = all.filter { $0.frame.height > 200 }
        let pick = env["SPEAKYSPEAK_DEMO_PERF_PANE"] == "list"
            ? tall.min(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX })
            : all.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        guard let sv = pick, let doc = sv.documentView else { print("perf: no scroll view"); exit(1) }
        let resize = env["SPEAKYSPEAK_DEMO_PERF_RESIZE"] == "1"
        let win = PopOutController.shared.window
        let frame0 = win?.frame ?? .zero
        let range = max(0, doc.frame.height - sv.contentView.bounds.height)
        print("perf: \(all.count) scroll views, document \(Int(doc.frame.height)) pt, range \(Int(range)) pt" + (resize ? ", resizing" : ""))
        func cpu() -> Double {
            var u = rusage(); getrusage(RUSAGE_SELF, &u)
            return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
        }
        var gaps: [Double] = []
        let start = CACurrentMediaTime()
        let cpu0 = cpu()
        PerfCount.counts = [:]
        var last = start
        Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { t in
            let now = CACurrentMediaTime()
            gaps.append((now - last) * 1000)
            last = now
            // SPEAKYSPEAK_DEMO_PERF_SPEED=<pt/s>: one steady glide down instead, to film
            let speed = env["SPEAKYSPEAK_DEMO_PERF_SPEED"].flatMap(Double.init)
            let k = (now - start) / 2.5
            let wave = (1 - cos(k * 2 * .pi)) / 2
            if env["SPEAKYSPEAK_DEMO_PERF_STILL"] == "1" {
                // no scroll at all: what the window costs standing still
            } else if resize, let win {
                var f = frame0
                f.size.width = 700 + 600 * wave
                win.setFrame(f, display: true)
            } else {
                let y = speed.map { min(range, $0 * (now - start)) } ?? range * wave
                sv.contentView.scroll(to: NSPoint(x: 0, y: y))
                sv.reflectScrolledClipView(sv.contentView)
            }
            if now - start > seconds {
                t.invalidate()
                let g = gaps.dropFirst().sorted()
                func pct(_ p: Double) -> Double { g[min(g.count - 1, Int(Double(g.count) * p))] }
                print(String(format: "perf: %d frames, p50 %.1f ms, p95 %.1f ms, max %.1f ms, over 25 ms: %d, over 50 ms: %d, cpu %.2f s",
                             g.count, pct(0.5), pct(0.95), g.last ?? 0, g.filter { $0 > 25 }.count, g.filter { $0 > 50 }.count, cpu() - cpu0))
                print("perf: bodies " + PerfCount.report())
                exit(0)
            }
        }
    }
}

// The full deck's window: a click from another app acts at once instead of
// only bringing the window forward (Adam, 12/5: "you shouldn't have to click
// ... twice when you are coming from another app"). The window becomes key
// before AppKit looks at the click, so the click goes on to what it landed
// on. A first try that only let the host view take the first mouse did not
// reach the list and the page, which sit in scroll views of their own.
//
// That was not enough (Adam's video, 12/5 11:15: "I'm going to click that and
// see how nothing happened"), and neither was teaching the view under the click
// to take a first click: AppKit then asked and was told yes, but SwiftUI still
// let the click go while the window was not yet key (12/5, logged in a demo
// copy). So a press from another app is held back: the window asks to come
// forward, and when the press ends, the whole click is handed on once the app
// is in front, as an ordinary click. A press that moves first (a drag of the
// window) goes on at once, as before.
final class FirstClickWindow: NSWindow {
    private var held: NSEvent?

    override func sendEvent(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown where !(isKeyWindow && NSApp.isActive):
            held = e
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
        case .leftMouseDragged where held != nil:
            let down = held!
            held = nil
            super.sendEvent(down)
            super.sendEvent(e)
        case .leftMouseUp where held != nil:
            let down = held!
            held = nil
            replay(down, e, tries: 0)
        default:
            super.sendEvent(e)
        }
    }

    private func pass(_ e: NSEvent) { super.sendEvent(e) }

    // once the app is in front (a few tries, then anyway)
    private func replay(_ down: NSEvent, _ up: NSEvent, tries: Int) {
        if (NSApp.isActive && isKeyWindow) || tries >= 12 {
            pass(down)
            pass(up)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            self?.replay(down, up, tries: tries + 1)
        }
    }
}

// <<<panel-drag
// Once the pointer has moved past a click's shiver, the drag is handed to the
// window server (performDrag), as the full deck's is: smooth however busy the
// app is, with the system's own resistance at screen and window edges (Adam,
// 12/3: "It's better for the big window ... apply it to the mini window").
// Until then the press is SwiftUI's, so every click still lands. Before 12/3
// the drag was ours, setFrameOrigin per mouse move (it fixed the 11/30 jitter
// but stuttered when the app was busy and never snapped).
// A var only so tests/run-panel-drag-test.sh can see the hand-off: a synthetic
// event cannot drive a window-server drag.
var panelWindowDrag: (NSWindow, NSEvent) -> Void = { w, e in w.performDrag(with: e) }

final class ClickThroughHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    required init(rootView: V) { super.init(rootView: rootView) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var grabScreen: NSPoint?     // cursor in screen coords at mouse-down
    private var handedOff = false

    override func mouseDown(with event: NSEvent) {
        handedOff = false
        grabScreen = nil
        if let w = window, w.isMovableByWindowBackground,
           !vetoesDrag(at: convert(event.locationInWindow, from: nil)) {
            grabScreen = w.convertPoint(toScreen: event.locationInWindow)
        }
        super.mouseDown(with: event)   // SwiftUI still gets every click
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab = grabScreen, let w = window, !handedOff else {
            super.mouseDragged(with: event)
            return
        }
        let now = w.convertPoint(toScreen: event.locationInWindow)   // the window has not moved yet
        let dx = now.x - grab.x, dy = now.y - grab.y
        // a click with a shiver in it stays a click
        if (dx * dx + dy * dy) < 9 { super.mouseDragged(with: event); return }
        handedOff = true
        grabScreen = nil
        panelWindowDrag(w, event)
    }

    override func mouseUp(with event: NSEvent) {
        grabScreen = nil
        handedOff = false
        super.mouseUp(with: event)
    }

    // Is this point on a control that opted out with .noWindowDrag()?
    // AppKit can't answer that for us: it asks the HIT view, and the hit view
    // is always this one (see the note above), so walk the subtree and look for
    // our own marker. Deliberately OUR type and not any view answering false to
    // mouseDownCanMoveWindow: SwiftUI's private scaffolding is free to answer
    // however it likes, and one internal view spanning the card would otherwise
    // veto every drag. Containment is tested on the marker alone — SwiftUI hangs
    // these off zero-sized container views, so an ancestor-by-ancestor walk
    // would miss every one of them.
    private func vetoesDrag(at point: NSPoint) -> Bool {
        func walk(_ v: NSView) -> Bool {
            for sub in v.subviews where !sub.isHidden {
                if sub is NoWindowDragNSView,
                   sub.bounds.contains(sub.convert(point, from: self)) { return true }
                if walk(sub) { return true }
            }
            return false
        }
        return walk(self)
    }
}
// panel-drag>>>

// Owns the floating HUD panel: positions it under the status button, fades it in
// while speaking and out when quiet. It never activates the app or steals focus
// (.nonactivatingPanel + becomesKeyOnlyIfNeeded), so it can't interrupt typing.
extension NSStatusBarButton {
    // Where the icon is actually drawn inside the status item, which is NOT
    // the item's centre once a badge is present. Everything that points at the
    // icon (the popover's arrow, the mini HUD) aims here, so a badge appearing
    // or clearing can never leave them pointing at a number or at bare menu
    // bar. AppKit knows the answer exactly; don't estimate it — a hand-rolled
    // "square at the trailing edge" guess measured 5 to 7pt off.
    var glyphRect: NSRect {
        guard let cell = cell as? NSButtonCell else { return bounds }
        let r = cell.imageRect(forBounds: bounds)
        return r.isEmpty || r.isInfinite ? bounds : r
    }
}

// MARK: - Where each player was put, per arrangement of displays
//
// Adam, 11/28: "When my computer goes to sleep, and then my external display
// goes to sleep, and then it comes back up, the window always shows up on the
// built-in display, and it often changes size and position". A display that
// sleeps can leave the arrangement altogether; AppKit then moves every window
// off it, and both players took that forced move for the user's own choice
// (the mini player's didMove handler, the deck's frame autosave), so nothing
// put them back when the display woke. Now each player keeps the place the
// user gave it for each arrangement of displays (the set of screen frames),
// ignores moves while displays are coming and going, and goes back to its
// place when an arrangement it knows comes back. deck.log has a "displays"
// line for each change.
final class PlacementMemory {
    private let key: String
    private var spots: [String: String]
    private static var settlingUntil = Date.distantPast
    private static var observers: [NSObjectProtocol] = []

    init(key: String) {
        self.key = key
        spots = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
    }

    /// This arrangement of displays, as text: every screen's frame, sorted.
    static var arrangement: String {
        NSScreen.screens.map { NSStringFromRect($0.frame) }.sorted().joined(separator: " | ")
    }

    /// Displays came or went in the last few seconds: a move now is AppKit's, not the user's.
    static var settling: Bool { Date() < settlingUntil }

    var isEmpty: Bool { spots.isEmpty }

    /// The user put the player here, in this arrangement.
    func remember(_ r: NSRect) {
        guard !Self.settling, demoScene == nil else { return }
        let a = Self.arrangement
        guard spots[a] != NSStringFromRect(r) else { return }
        spots[a] = NSStringFromRect(r)
        UserDefaults.standard.set(spots, forKey: key)
    }

    /// Where the user put it last time this arrangement was up.
    func spot() -> NSRect? { spots[Self.arrangement].map(NSRectFromString) }

    /// Once, at launch: displays changing, a display waking, the Mac waking.
    static func startWatching() {
        guard observers.isEmpty else { return }
        let changed: (Notification) -> Void = { n in displaysChanged(n.name.rawValue) }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: changed))
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main, using: changed))
        }
    }

    // AppKit can tell us before the new arrangement has settled, and a waking
    // display can come back a second or two after the Mac does: put the
    // players back in three passes, all inside the settling time.
    private static func displaysChanged(_ why: String) {
        settlingUntil = max(settlingUntil, Date().addingTimeInterval(4))
        dlog("displays: \(why): \(arrangement)")
        for delay in [0.4, 1.5, 3.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MiniHUDController.shared.displaysChanged()
                PopOutController.shared.displaysChanged()
            }
        }
    }
}

final class MiniHUDController: ObservableObject {
    static let shared = MiniHUDController()

    // The Claude drawer under the strip: a click on the strip opens it and the
    // panel grows DOWN by its height at once, top edge fixed (Adam, 11/22: the
    // usage click used to open the menu-bar popover). It folds when the mini
    // player goes away.
    @Published var drawerOpen = false {
        didSet {
            guard drawerOpen != oldValue, let p = panel, isVisible, drawerHeight > 0 else { return }
            let dh = drawerOpen ? drawerHeight : -drawerHeight
            let f = p.frame
            programmaticMove = true
            // parked low on the screen there is no room below: move up by what
            // is missing, and back down when it folds (18pt of the panel is
            // transparent margin, which may hang over the edge)
            var y = f.minY - dh
            if drawerOpen {
                let floor = ((p.screen ?? NSScreen.main)?.visibleFrame.minY ?? y) - 18
                drawerLift = max(0, floor - y)
                y += drawerLift
            } else {
                y -= drawerLift
                drawerLift = 0
            }
            p.setFrame(NSRect(x: f.minX, y: y, width: f.width, height: f.height + dh), display: true)
            DispatchQueue.main.async { [weak self] in
                self?.programmaticMove = false
                self?.refit()   // true up to the laid-out height, still top-anchored
            }
        }
    }
    var drawerHeight: CGFloat = 0
    private var drawerLift: CGFloat = 0

    private var panel: NSPanel?
    private var host: ClickThroughHostingView<MiniDeckView>?
    private(set) var isVisible = false
    private var showGen = 0   // bumped by every show(), so a fade-out under way can't hide it
    private var hovering = false
    private var lastDesired = false
    private var hideWork: DispatchWorkItem?
    private var userDismissed = false   // X clicked — suppress until the next reply
    private var dismissedID: String?    // which currentID the dismiss applies to
    // once dragged, the HUD stays where the user put it (persisted across
    // launches) instead of snapping back under the menu-bar icon
    private var userOrigin: CGPoint?
    // ...and per arrangement of displays, so a display that sleeps and wakes
    // gets its player back (PlacementMemory)
    private let memory = PlacementMemory(key: "hudSpots")
    private var programmaticMove = false   // ignore our own setFrame in windowMoved
    private var moveObserver: NSObjectProtocol?
    // last anchor seen from the refresh loop, so flashAttention() can position
    // the panel when the Deck (which has no status-item reference) triggers it
    private weak var lastAnchor: NSStatusBarButton?

    private init() {
        if let s = UserDefaults.standard.string(forKey: "hudUserOrigin") {
            let p = NSPointFromString(s)
            if p != .zero { userOrigin = p }   // (0,0) == never saved
        }
        // the first launch that has the memory: today's spot is this arrangement's
        if let o = userOrigin, memory.isEmpty, NSScreen.screens.contains(where: { $0.frame.contains(o) }) {
            memory.remember(NSRect(origin: o, size: .zero))
        }
        // a demo can park its mini player somewhere else, in memory only
        if demoScene != nil, let at = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_AT"] {
            userOrigin = NSPointFromString("{\(at)}")
        }
    }

    private func build() {
        let view = MiniDeckView(onHover: { [weak self] inside in self?.handleHover(inside) })
        let h = ClickThroughHostingView(rootView: view)
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 264, height: 84),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.hidesOnDeactivate = false
        // a titleless borderless panel is anonymous in VoiceOver's window
        // list; the label names it there without drawing anything
        p.setAccessibilityLabel("The mini player")
        // draggable anywhere: grab the background (the transport keys and the
        // progress line opt out with .noWindowDrag(), so they still press and
        // scrub — only a click-and-move on the card itself moves the panel).
        // The drag is run by ClickThroughHostingView; this flag is what tells it
        // (and, up to macOS 26, AppKit) that this window may be moved that way.
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = h
        p.alphaValue = 0
        panel = p
        host = h
        // remember where the user drags it (ignoring our own repositioning)
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: p, queue: .main) { [weak self] _ in
            self?.windowMoved()
        }
        // Displays changing (unplugged, docked, asleep, resolution) are
        // PlacementMemory's: it calls displaysChanged() below.
    }

    // Displays changed (external monitor unplugged or asleep, docked,
    // resolution or arrangement change). position() only runs in show() when
    // the panel appears from hidden, so in "always visible" mode the frame
    // keeps coordinates belonging to a screen that no longer exists and the
    // panel is simply gone — it flickers back during a Mission Control
    // transition and vanishes again. Take the spot the user gave it in this
    // arrangement, if there is one, then re-run position() to clamp it onto a
    // live screen.
    func displaysChanged() {
        if let s = memory.spot() { userOrigin = s.origin }
        rehomeOntoVisibleScreen()
    }

    /// Once after launch, when the menu-bar icon has its real place.
    func settle() {
        guard userOrigin == nil else { return }
        rehomeOntoVisibleScreen()
    }

    // Put the panel back on a screen that exists. userOrigin is deliberately
    // left untouched, so it stays the user's chosen spot: plug the external
    // display back in and position() restores the panel to it.
    private func rehomeOntoVisibleScreen() {
        guard let p = panel, isVisible else { return }
        let before = p.frame
        position(p, size: before.size, anchor: lastAnchor)
        if p.frame != before { p.orderFrontRegardless() }
    }

    private func windowMoved() {
        // a move while displays come and go is AppKit's, not the user's: it
        // used to overwrite the spot on the external display with one on the
        // built-in, for good (Adam, 11/28)
        guard !programmaticMove, !PlacementMemory.settling, let p = panel, isVisible else { return }
        let o = p.frame.origin
        userOrigin = o
        UserDefaults.standard.set(NSStringFromPoint(o), forKey: "hudUserOrigin")
        memory.remember(NSRect(origin: o, size: .zero))
    }


    /// The card's frame on screen (the panel minus its 18pt bloom margin), so
    /// the full deck can grow out of it.
    var frameValue: NSValue? {
        guard let p = panel, isVisible else { return nil }
        return NSValue(rect: p.frame.insetBy(dx: 18, dy: 18))
    }

    /// Put the card's top-centre at `p` (the full deck's, as it closes), and
    /// keep that as the user's spot. Returns where the card will be.
    /// The same with the card's top-left corner at `p` (the full deck's
    /// collapse button, as it shrinks back: PopOutController.anchorShift).
    func moveCard(topLeft p: NSPoint, near: NSRect) -> NSRect? {
        guard let size = cardPanelSize() else { return nil }
        // the panel's corner is the card's less the 18pt bloom margin
        return moveCard(topCentre: NSPoint(x: p.x - 18 + size.width / 2, y: p.y), near: near)
    }

    private func cardPanelSize() -> NSSize? {
        if panel == nil { build() }
        guard let pn = panel, let h = host else { return nil }
        let fit = h.fittingSize
        return isVisible ? pn.frame.size : NSSize(width: max(240, fit.width), height: max(60, fit.height))
    }

    func moveCard(topCentre p: NSPoint, near: NSRect) -> NSRect? {
        guard let size = cardPanelSize(), let pn = panel else { return nil }
        // the panel's top is the card's top plus the 18pt bloom margin
        let o = PopOutController.origin(topCentre: NSPoint(x: p.x, y: p.y + 18), size: size, near: near)
        userOrigin = o
        if demoScene == nil { UserDefaults.standard.set(NSStringFromPoint(o), forKey: "hudUserOrigin") }
        memory.remember(NSRect(origin: o, size: .zero))
        if isVisible {
            programmaticMove = true
            pn.setFrameOrigin(o)
            DispatchQueue.main.async { [weak self] in self?.programmaticMove = false }
        }
        return NSRect(origin: o, size: size).insetBy(dx: 18, dy: 18)
    }

    /// The full deck took over: fade out now, even under the pointer (the
    /// click that opened it is still hovering here). Not a dismiss, so the
    /// mini player comes back when the big one closes.
    func standDown() {
        hovering = false
        lastDesired = false
        fadeOut(force: true)
    }

    func setDesiredVisible(_ visible: Bool, always: Bool = false, currentID: String?, anchor: NSStatusBarButton?) {
        // a new reply starting clears a manual dismiss — the HUD pops back up
        // (pinned "Always" too: the X there hides it until the next reply,
        // then it stays up again; until 11/22 a pinned panel had no X at all)
        if let id = currentID, id != dismissedID { userDismissed = false }
        if let a = anchor { lastAnchor = a }
        lastDesired = visible
        if visible && !userDismissed {
            cancelHide()
            show(anchor: anchor)
        } else if !hovering {
            scheduleHide()
        }
    }

    // A new reply is queued but held behind a paused one. Make sure the panel
    // is on screen (overriding a per-reply X dismiss) — the rainbow ripple
    // itself is SwiftUI, driven by Deck.attentionWanted inside MiniDeckView.
    func summonForAttention() {
        guard SettingsStore.shared.hudVisibility != .never,
              !PopOutController.shared.isOpen else { return }   // one player at a time
        userDismissed = false
        cancelHide()
        show(anchor: lastAnchor)
    }

    /// Hidden by the X or "Hide until the next reply", and no reply since.
    var isDismissed: Bool { userDismissed }

    /// Opened by hand (the menu-bar icon, or the full deck's inward arrows):
    /// it stays up, playing or not, until the X or the icon puts it away.
    /// Kept across a relaunch.
    private(set) var opened = UserDefaults.standard.bool(forKey: "miniOpened") && demoScene == nil {
        didSet { if demoScene == nil { UserDefaults.standard.set(opened, forKey: "miniOpened") } }
    }

    func openByHand() { opened = true; userDismissed = false }

    /// Bring it back early: a mode was picked. The next updateHUD shows it if
    /// it's wanted.
    func undismiss() { userDismissed = false }

    // X button: put it away until the next reply. The next reply to start
    // playing clears this (see setDesiredVisible), so it comes back on its own
    // (unless the mode is "Only when I open it").
    func dismiss() {
        opened = false
        userDismissed = true
        dismissedID = Deck.shared.currentID
        lastDesired = false
        hovering = false
        fadeOut(force: true)
    }

    private func handleHover(_ inside: Bool) {
        hovering = inside
        if inside { cancelHide() }
        else if !lastDesired { scheduleHide() }
    }

    private func show(anchor: NSStatusBarButton?) {
        if panel == nil { build() }
        guard let p = panel, let h = host else { return }
        // Only (re)position when appearing from hidden — once shown, leave it put
        // so a drag isn't undone by the next reply (and the 30fps refresh while
        // playing doesn't fight the user's chosen spot).
        if !isVisible {
            let fit = h.fittingSize
            let size = NSSize(width: max(240, fit.width), height: max(60, fit.height))
            position(p, size: size, anchor: anchor)
            p.alphaValue = 0
        }
        p.orderFrontRegardless()
        isVisible = true
        showGen += 1
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            p.animator().alphaValue = 1
        }
    }

    /// Content changed height while on screen: fit it, keeping the top edge put.
    func refit() {
        guard let p = panel, let h = host, isVisible else { return }
        let fit = h.fittingSize
        let size = NSSize(width: max(240, fit.width), height: max(60, fit.height))
        guard size != p.frame.size else { return }
        programmaticMove = true
        defer { DispatchQueue.main.async { [weak self] in self?.programmaticMove = false } }
        let f = p.frame
        p.setFrame(NSRect(x: f.minX, y: f.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    /// Where the card is, or would be if it came up now: the full deck opens there.
    func homeCardRect(anchor: NSStatusBarButton?) -> NSRect? {
        if panel == nil { build() }
        guard let p = panel, let h = host else { return nil }
        if isVisible { return p.frame.insetBy(dx: 18, dy: 18) }
        let fit = h.fittingSize
        let size = NSSize(width: max(240, fit.width), height: max(60, fit.height))
        return frameFor(size: size, anchor: anchor, current: p.frame).insetBy(dx: 18, dy: 18)
    }

    private func position(_ p: NSPanel, size: NSSize, anchor: NSStatusBarButton?) {
        programmaticMove = true
        defer { DispatchQueue.main.async { [weak self] in self?.programmaticMove = false } }
        p.setFrame(frameFor(size: size, anchor: anchor, current: p.frame), display: true)
    }

    private func frameFor(size: NSSize, anchor: NSStatusBarButton?, current: NSRect) -> NSRect {
        // dragged before → restore that spot, clamped onto a visible screen
        if let o = userOrigin {
            let screen = NSScreen.screens.first { $0.frame.contains(o) } ?? NSScreen.main
            let vf = screen?.visibleFrame ?? NSRect(origin: o, size: size)
            let x = min(max(vf.minX + 6, o.x), vf.maxX - size.width - 6)
            let y = min(max(vf.minY + 6, o.y), vf.maxY - size.height - 6)
            return NSRect(x: x, y: y, width: size.width, height: size.height)
        }
        // default: centered under the menu-bar icon
        guard let button = anchor, let bwin = button.window else {
            return NSRect(origin: current.origin, size: size)
        }
        // centre on the ICON, not the status item: with a queue badge the
        // item's centre sits between the number and the glyph, and it moves
        // whenever the count changes
        let glyph = button.glyphRect
        let bf = bwin.convertToScreen(button.convert(glyph, to: nil))
        let screen = bwin.screen ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
        // Just after launch the icon isn't in the menu bar yet and its window
        // sits at the bottom left, which put a player that comes up at launch
        // (Always) below the screen, for good: top right until it has settled.
        guard NSScreen.screens.contains(where: { $0.frame.contains(NSPoint(x: bf.midX, y: bf.midY)) && bf.midY > $0.frame.midY })
        else {
            let v = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame ?? vf
            return NSRect(x: v.maxX - size.width - 6, y: v.maxY - size.height - 6, width: size.width, height: size.height)
        }
        var x = bf.midX - size.width / 2
        x = min(max(vf.minX + 6, x), vf.maxX - size.width - 6)
        let y = bf.minY - size.height - 4   // just under the menu bar
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func scheduleHide() {
        cancelHide()
        let w = DispatchWorkItem { [weak self] in self?.fadeOut() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: w)
    }

    private func cancelHide() { hideWork?.cancel(); hideWork = nil }

    private func fadeOut(force: Bool = false) {
        guard let p = panel, isVisible else { return }
        if !force, hovering || lastDesired { return }
        let gen = showGen
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = force ? 0.14 : 0.25
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // a reply that started while it faded brought it back: leave it up
            guard let self, self.showGen == gen else { return }
            if force || (!self.hovering && !self.lastDesired) {
                p.orderOut(nil)
                self.isVisible = false
                self.drawerOpen = false
            }
        })
    }
}

// MARK: - Claude chin (Claude Check, folded into the full deck)
//
// Three things about Claude worth a glance, along the bottom of the full deck:
// plan usage as three dials (session, the week, the week's per-model limit),
// status.claude.com as three dots, and whether the installed Claude Code is
// the newest. It replaces Adam's separate Claude Check panel
// (~/Development/bin/claude-check, whose endpoints and parsing this follows),
// which took too much room on screen (2026-09-24, his pick of the prototypes:
// dial style A, menu-bar option A).
//
// Off by default: usage is fetched with the user's own Claude Code sign-in,
// which a stranger's install should opt into (Settings ▸ Claude).
//
// Its signal is its own. An outage or a new Claude Code release lights a dot
// on the menu-bar mark, separate from the reply count. Hovering the chin or
// the mini player's strip counts as seeing it: the dot stops blinking, but
// holds steady while the problem lasts. High usage only colours its dial;
// there is nothing to do about it, so it never flashes. Until 1.2.24 a
// pulsing box also framed the chin and the strip; Adam found it ugly and
// unexplained (2026-10-07), and the NEW badge and the coloured status dots
// already say what changed, so the box is gone.

final class ClaudeWatch: ObservableObject {
    static let shared = ClaudeWatch()

    struct Limit: Identifiable, Equatable {
        let id: String
        let short: String      // under the dial
        let full: String       // in the details and the tooltip
        let percent: Int
        let severity: String?
        let resetsAt: Date?
    }

    struct Service: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let status: String     // statuspage: operational, degraded_performance, partial_outage, major_outage, under_maintenance
        var ok: Bool { status == "operational" }
        var words: String { status.replacingOccurrences(of: "_", with: " ") }
    }

    enum Flag { case update, trouble }

    @Published private(set) var enabled = false
    @Published private(set) var limits: [Limit] = []
    @Published private(set) var usageNote: String?
    @Published private(set) var services: [Service] = []
    @Published private(set) var incidents: [String] = []
    @Published private(set) var statusNote: String?
    @Published private(set) var installed: String?
    @Published private(set) var latest: String?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var flag: Flag?
    @Published private(set) var attention = false
    /// The Claude Code version that arrived since the deck was last opened.
    /// Claude Code updates itself within a minute of a release, so on most
    /// Macs "is out" never shows; this says "it came" instead.
    @Published private(set) var freshVersion = UserDefaults.standard.string(forKey: "claudeFreshVersion")

    static let changelogPage = URL(string: "https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md")!
    private let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private let changelogURL = URL(string: "https://raw.githubusercontent.com/anthropics/claude-code/main/CHANGELOG.md")!
    // the API reads the repo itself; raw.githubusercontent's CDN keeps a copy
    // for 5 minutes and ignores query strings, so a cache-buster does nothing.
    // 60 unauthenticated calls an hour, so only a press of Check now uses it.
    private let changelogAPI = URL(string: "https://api.github.com/repos/anthropics/claude-code/contents/CHANGELOG.md")!
    private let statusURL = URL(string: "https://status.claude.com/api/v2/summary.json")!
    // matched by substring, so a renamed component still lands
    private let wanted = ["Claude Code", "claude.ai", "Claude API"]

    private var timer: Timer?
    private var busy = false
    private var forceQueued = false
    private var usageAt: Date?
    private var usageRetryAt: Date?
    private var versionAt: Date?
    private let seenKey = "claudeSeenSignals"
    private let lastInstalledKey = "claudeLastInstalled"

    var updateOut: Bool {
        guard let i = installed, let l = latest else { return false }
        return Updater.newer(l, than: i)
    }

    /// Installed and new since the deck was last opened (cleared on close).
    var justUpdated: Bool { !updateOut && freshVersion != nil && freshVersion == installed }

    /// What the version badge means, in words, for tooltips and VoiceOver.
    var versionWords: String {
        let v = installed ?? latest ?? ""
        if updateOut { return "Claude Code \(latest ?? "") is out. You have \(installed ?? "an older one")." }
        if justUpdated { return "Claude Code updated itself to \(v). What's new has the details." }
        return "Claude Code \(v), the newest."
    }

    /// A newer `claude --version` than last time marks it fresh; the very
    /// first reading only records, since nothing is news yet.
    private func noteInstalled(_ v: String) {
        let d = UserDefaults.standard
        let last = d.string(forKey: lastInstalledKey)
        d.set(v, forKey: lastInstalledKey)
        if let last, Updater.newer(v, than: last) {
            freshVersion = v
            d.set(v, forKey: "claudeFreshVersion")
        }
    }

    /// The deck closed after showing the fresh version: it has been seen.
    func freshSeen() {
        guard freshVersion != nil else { return }
        freshVersion = nil
        UserDefaults.standard.removeObject(forKey: "claudeFreshVersion")
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        timer?.invalidate(); timer = nil
        if on {
            refresh()
            let t = Timer(timeInterval: 5 * 60, repeats: true) { [weak self] _ in self?.refresh() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            limits = []; services = []; incidents = []; installed = nil; latest = nil
            usageNote = nil; statusNote = nil; checkedAt = nil
            usageAt = nil; versionAt = nil
            recompute()
        }
    }

    /// Opening the deck on figures older than a minute fetches fresh ones.
    func refreshIfStale() {
        guard enabled else { return }
        if let at = checkedAt, Date().timeIntervalSince(at) < 60 { return }
        refresh()
    }

    /// `force` is Check now: the versions are read again from GitHub itself,
    /// whatever the 30-minute clock says, and a press during a running check
    /// queues one more instead of being dropped.
    func refresh(force: Bool = false) {
        guard enabled else { return }
        if busy { if force { forceQueued = true }; return }
        busy = true
        let group = DispatchGroup()
        let now = Date()

        // Each source fails on its own: a broken one leaves a note, the others still land.
        let wantUsage = (usageRetryAt.map { now >= $0 } ?? true)
            && (usageAt.map { now.timeIntervalSince($0) >= 60 } ?? true)
        if wantUsage {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let r = Result { try self.loadUsage() }
                DispatchQueue.main.async {
                    switch r {
                    case .success(let rows):
                        self.limits = rows; self.usageNote = nil
                        self.usageAt = Date(); self.usageRetryAt = nil
                    case .failure(let e):
                        self.usageNote = Self.describe(e)
                        // the usage endpoint rate-limits; back off instead of retrying each tick
                        if let h = e as? HTTPFailure, h.code == 429 {
                            self.usageRetryAt = Date().addingTimeInterval(max(h.retryAfter ?? 0, 120))
                        }
                    }
                    group.leave()
                }
            }
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let r = Result { try self.loadStatus() }
            DispatchQueue.main.async {
                switch r {
                case .success(let s):
                    self.services = s.services; self.incidents = s.incidents; self.statusNote = nil
                case .failure(let e):
                    self.statusNote = Self.describe(e)
                }
                group.leave()
            }
        }

        // the changelog and `claude --version` move slowly: every 30 minutes
        if force || versionAt.map({ now.timeIntervalSince($0) >= 30 * 60 }) ?? true {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let latest = try? self.loadLatest(fresh: force)
                let installed = Self.installedVersion()
                DispatchQueue.main.async {
                    if let latest { self.latest = latest; self.versionAt = Date() }
                    if let installed { self.installed = installed; self.noteInstalled(installed) }
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) {
            self.busy = false
            self.checkedAt = Date()
            self.recompute()
            if self.forceQueued { self.forceQueued = false; self.refresh(force: true) }
        }
    }

    // MARK: attention

    /// What is wrong right now, as strings: "update 2.1.282", "claude.ai partial_outage".
    private var signals: Set<String> {
        var s = Set<String>()
        if updateOut, let l = latest { s.insert("update \(l)") }
        if justUpdated, let f = freshVersion { s.insert("updated \(f)") }
        for svc in services where !svc.ok { s.insert("\(svc.name) \(svc.status)") }
        return s
    }

    private func recompute() {
        let now = signals
        flag = services.contains { !$0.ok } ? .trouble : (updateOut ? .update : nil)
        let d = UserDefaults.standard
        guard let seen = d.array(forKey: seenKey) as? [String] else {
            // first run records what is true now and stays quiet: nothing
            // here is news to someone who has never looked
            if enabled, checkedAt != nil { d.set(Array(now), forKey: seenKey) }
            attention = false
            return
        }
        attention = !now.subtracting(seen).isEmpty
    }

    /// Hovering the chin counts as having seen what it shows.
    func acknowledge() {
        guard attention else { return }
        UserDefaults.standard.set(Array(signals), forKey: seenKey)
        attention = false
    }

    // MARK: fetching (always on a background queue)

    private func loadUsage() throws -> [Limit] {
        let token = try Self.readToken()
        let data = try Self.fetch(usageURL, headers: [
            "Authorization": "Bearer " + token,
            "anthropic-beta": "oauth-2025-04-20",
        ])
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Plain("The usage reply was not JSON.")
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        func date(_ v: Any?) -> Date? {
            guard let s = v as? String else { return nil }
            return iso.date(from: s) ?? isoPlain.date(from: s)
        }
        func pct(_ v: Any?) -> Int { Int(((v as? NSNumber)?.doubleValue ?? 0).rounded()) }

        var rows: [Limit] = []
        for case let lim as [String: Any] in (root["limits"] as? [Any] ?? []) {
            let kind = lim["kind"] as? String ?? "limit"
            let model = ((lim["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
            let short: String, full: String
            switch kind {
            case "session":    short = "session"; full = "Session"
            case "weekly_all": short = "week";    full = "Week, all models"
            default:
                short = model ?? kind.replacingOccurrences(of: "_", with: " ")
                full = model.map { "Week, \($0)" } ?? short
            }
            rows.append(Limit(id: kind + (model ?? ""), short: short, full: full,
                              percent: pct(lim["percent"]), severity: lim["severity"] as? String,
                              resetsAt: date(lim["resets_at"])))
        }
        // the older top-level windows, if `limits` is ever missing
        if rows.isEmpty {
            for (key, short, full) in [("five_hour", "session", "Session"), ("seven_day", "week", "Week, all models")] {
                guard let o = root[key] as? [String: Any], o["utilization"] != nil else { continue }
                rows.append(Limit(id: key, short: short, full: full, percent: pct(o["utilization"]),
                                  severity: nil, resetsAt: date(o["resets_at"])))
            }
        }
        if rows.isEmpty { throw Plain("The usage reply had no limits in it.") }
        return Array(rows.prefix(3))
    }

    private func loadStatus() throws -> (services: [Service], incidents: [String]) {
        let data = try Self.fetch(statusURL)
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Plain("status.claude.com did not send JSON.")
        }
        let comps = root["components"] as? [Any] ?? []
        var out: [Service] = []
        for want in wanted {
            for case let c as [String: Any] in comps {
                if (c["group"] as? Bool) == true { continue }
                guard let name = c["name"] as? String,
                      name.range(of: want, options: .caseInsensitive) != nil else { continue }
                out.append(Service(name: want, status: c["status"] as? String ?? "unknown"))
                break
            }
        }
        var incidents: [String] = []
        for key in ["incidents", "scheduled_maintenances"] {
            for case let i as [String: Any] in (root[key] as? [Any] ?? []) {
                guard let name = i["name"] as? String else { continue }
                let state = (i["status"] as? String ?? "").replacingOccurrences(of: "_", with: " ")
                incidents.append(state.isEmpty ? name : "\(name) (\(state))")
            }
        }
        return (out, incidents)
    }

    private func loadLatest(fresh: Bool = false) throws -> String {
        // Claude Code's stable channel installs a release a week or so after
        // the changelog names it (npm "stable" was 2.1.285 against 2.1.288 on
        // 10/2), so on that channel "is out" must mean npm's stable version.
        if ClaudeChannel.current() == "stable" {
            guard let v = ClaudeChannel.stableVersion(from: try Self.fetch(ClaudeChannel.distTags)) else {
                throw Plain("npm named no stable Claude Code version.")
            }
            return v
        }
        // fresh falls back to the CDN copy when the API refuses (rate limit)
        let data = fresh
            ? try (try? Self.fetch(changelogAPI, headers: ["Accept": "application/vnd.github.raw"])) ?? Self.fetch(changelogURL)
            : try Self.fetch(changelogURL)
        guard let text = String(data: data, encoding: .utf8) else { throw Plain("The changelog was not text.") }
        for line in text.components(separatedBy: .newlines) where line.hasPrefix("## ") {
            if let v = Self.firstVersion(in: line) { return v }
        }
        throw Plain("No version heading in the changelog.")
    }

    // MARK: helpers

    // <<<claude-channel (tests/run-channel-test.sh compiles this block alone)
    /// Claude Code's release channel, from its user settings (autoUpdatesChannel:
    /// "latest", the default, "stable" or "rc").
    enum ClaudeChannel {
        static let distTags = URL(string: "https://registry.npmjs.org/-/package/@anthropic-ai/claude-code/dist-tags")!

        static func current(configDir: String? = nil) -> String {
            let dir = configDir ?? ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
                ?? (NSHomeDirectory() + "/.claude")
            guard let d = FileManager.default.contents(atPath: dir + "/settings.json"),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let c = j["autoUpdatesChannel"] as? String, !c.isEmpty else { return "latest" }
            return c
        }

        /// npm's dist-tags answer, e.g. {"stable":"2.1.309","latest":"2.1.316"}.
        static func stableVersion(from data: Data) -> String? {
            guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let v = j["stable"] as? String,
                  let r = v.range(of: #"^\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
            return String(v[r])
        }
    }
    // claude-channel>>>

    struct Plain: LocalizedError {
        let msg: String
        init(_ m: String) { msg = m }
        var errorDescription: String? { msg }
    }
    struct HTTPFailure: Error { let code: Int; let retryAfter: TimeInterval? }

    static func describe(_ e: Error) -> String {
        if let h = e as? HTTPFailure {
            return h.code == 429 ? "Usage is rate limited; trying again in a few minutes."
                 : h.code == 401 ? "Claude Code's sign-in was refused. Run claude once to refresh it."
                 : "The server answered \(h.code)."
        }
        if let p = e as? Plain { return p.msg }
        let ns = e as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorNotConnectedToInternet { return "No internet connection." }
        return ns.localizedDescription
    }

    /// Blocking GET with a 10s timeout; background queues only.
    static func fetch(_ url: URL, headers: [String: String] = [:]) throws -> Data {
        // never answer from URLSession's own disk cache, which honors max-age
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("SpeakySpeak", forHTTPHeaderField: "User-Agent")
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let sem = DispatchSemaphore(value: 0)
        var out: Data?, err: Error?, resp: HTTPURLResponse?
        let task = URLSession.shared.dataTask(with: req) { d, r, e in
            out = d; err = e; resp = r as? HTTPURLResponse
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 15) == .timedOut { task.cancel(); throw Plain("The request timed out.") }
        if let err { throw err }
        let code = resp?.statusCode ?? 0
        if code >= 400 {
            throw HTTPFailure(code: code, retryAfter: resp?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        }
        guard let out else { throw Plain("The server sent nothing back.") }
        return out
    }

    /// The OAuth token Claude Code already holds. Read at fetch time, kept in
    /// a local, never logged or written anywhere.
    static func readToken() throws -> String {
        var json: [String: Any]?
        let path = NSHomeDirectory() + "/.claude/.credentials.json"
        if let d = FileManager.default.contents(atPath: path) {
            json = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }
        if json == nil {
            let (status, out) = run("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"])
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard status == 0, !trimmed.isEmpty else {
                throw Plain("No Claude Code sign-in found. If macOS asked for permission, choose Always Allow.")
            }
            json = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
        }
        guard let token = (json?["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String,
              !token.isEmpty else {
            throw Plain("Claude Code's sign-in has no access token in it.")
        }
        return token
    }

    static func installedVersion() -> String? {
        // an app launched from Finder has almost no PATH
        let home = NSHomeDirectory()
        var env = ProcessInfo.processInfo.environment
        let extras = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let current = env["PATH"].map { $0.split(separator: ":").map(String.init) } ?? []
        env["PATH"] = (current + extras.filter { !current.contains($0) }).joined(separator: ":")
        let (status, out) = run("/usr/bin/env", ["claude", "--version"], env: env)
        return status == 0 ? firstVersion(in: out) : nil
    }

    /// The first x.y.z in a string.
    static func firstVersion(in s: String) -> String? {
        guard let r = s.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
        return String(s[r])
    }

    @discardableResult
    static func run(_ path: String, _ args: [String], env: [String: String]? = nil) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let env { p.environment = env }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        // read before waiting, so a chatty command cannot fill the pipe and hang
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let deadline = Date().addingTimeInterval(10)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); return (-1, "") }
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}

/// Colours for the chin's states, readable on both deck themes.
struct ChinPalette {
    let ok, warn, crit, update: Color
    static func of(_ scheme: ColorScheme) -> ChinPalette {
        scheme == .dark
            ? ChinPalette(ok: Color(hex: 0x8DB47B), warn: Color(hex: 0xE0A94A),
                          crit: Color(hex: 0xEE7A64), update: Color(hex: 0x4F8FE0))
            : ChinPalette(ok: Color(hex: 0x5A8A4A), warn: Color(hex: 0xB7791F),
                          crit: Color(hex: 0xC0412F), update: Color(hex: 0x2F6FC4))
    }
    // the API's own severity when it sends one, else 70/90
    func usage(_ l: ClaudeWatch.Limit) -> Color {
        switch l.severity {
        case "critical": return crit
        case "warning": return warn
        case "normal": return l.percent >= 90 ? crit : ok
        default: return l.percent >= 90 ? crit : l.percent >= 70 ? warn : ok
        }
    }
    func service(_ s: ClaudeWatch.Service) -> Color {
        switch s.status {
        case "operational": return ok
        case "degraded_performance": return warn
        case "under_maintenance": return update
        default: return crit
        }
    }
}

func resetsText(_ d: Date?) -> String {
    guard let d else { return "" }
    let s = max(0, Int(d.timeIntervalSinceNow))
    let days = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    let span = days > 0 ? "\(days)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    return "Resets in \(span)"
}

struct UsageDial: View {
    let limit: ClaudeWatch.Limit
    let rolled: Bool
    let ink: AnyShapeStyle      // the number, always: the ring carries the warning color
    let faint: AnyShapeStyle    // the label
    let track: Color
    let palette: ChinPalette
    var size: CGFloat = 32      // 32 in the deck's chin, 24 in the mini player

    var body: some View {
        let shown = rolled ? limit.percent : 0
        let color = palette.usage(limit)
        let line: CGFloat = size >= 30 ? 3 : 2.4
        VStack(spacing: 1) {
            ZStack {
                Circle().trim(from: 0, to: 0.75)
                    .stroke(track, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(135))
                Circle().trim(from: 0, to: 0.75 * CGFloat(shown) / 100)
                    .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(135))
                // the digits roll like an odometer when the deck opens. Always
                // ink, never the warning color: orange digits on the grey glass
                // were unreadable (Adam, 2026-10-01)
                Text("\(shown)")
                    .font(.system(size: size >= 30 ? 11.5 : 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(ink)
                    .contentTransition(.numericText(value: Double(shown)))
            }
            .frame(width: size, height: size)
            Text(limit.short)
                .font(.system(size: size >= 30 ? 9 : 8))
                .foregroundStyle(faint)
                .lineLimit(1)
        }
        .frame(minWidth: size + 6)
    }
}

struct ClaudeChin: View {
    @ObservedObject private var watch = ClaudeWatch.shared
    let theme: Theme
    // The drawer's state lives with the window (PopOutController.drawerOpen),
    // which grows DOWN by the drawer's height the moment it opens, so nothing
    // above it moves. onDrawerHeight reports that height before it's needed.
    @Binding var open: Bool
    var onDrawerHeight: (CGFloat) -> Void = { _ in }
    @Environment(\.colorScheme) private var scheme
    @State private var rolled = false

    var body: some View {
        let pal = ChinPalette.of(scheme)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                dials(pal)
                divider
                HStack(spacing: 0) {
                    ForEach(watch.services) { s in
                        Button(action: toggle) {
                            Circle().fill(pal.service(s))
                                .frame(width: 7, height: 7)
                                .frame(width: 16, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(s.name): \(s.words)")
                        .accessibilityLabel("\(s.name): \(s.words)")
                    }
                    if watch.services.isEmpty {
                        Text("–").font(.system(size: 11)).foregroundStyle(theme.secondary)
                            .help(watch.statusNote ?? "Checking status.claude.com")
                    }
                }
                divider
                version(pal)
                Spacer(minLength: 0)
                Button(action: toggle) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.secondary)
                        .rotationEffect(.degrees(open ? 180 : 0))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(open ? "Hide the Claude details" : "Show the Claude details")
                .accessibilityLabel(open ? "Hide Claude details" : "Show Claude details")
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .padding(.vertical, 7)
            // anywhere on the row opens the drawer, not just the dials and dots
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)

            if open {
                ClaudeDetails(theme: theme, rolled: rolled)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .fadeInOnAppear()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // the drawer's height, measured unseen, so the window can make room first
        .background(alignment: .top) {
            ClaudeDetails(theme: theme, rolled: true)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { onDrawerHeight($0) }
        }
        .background(theme.card)
        .overlay(alignment: .top) { Rectangle().fill(theme.cardStroke).frame(height: 1) }
        .onHover { if $0 { watch.acknowledge() } }
        .onAppear {
            rolled = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                withAnimation(.spring(duration: 1.0)) { rolled = true }
            }
        }
        .onDisappear { rolled = false; open = false }
    }

    private func toggle() {
        watch.acknowledge()
        open.toggle()
    }

    private var divider: some View {
        Rectangle().fill(theme.cardStroke).frame(width: 1, height: 26)
    }

    @ViewBuilder private func dials(_ pal: ChinPalette) -> some View {
        HStack(alignment: .bottom, spacing: 5) {
            ForEach(watch.limits) { l in
                Button(action: toggle) {
                    UsageDial(limit: l, rolled: rolled, ink: AnyShapeStyle(theme.text),
                              faint: AnyShapeStyle(theme.secondary), track: theme.track, palette: pal)
                }
                    .buttonStyle(.plain)
                    .help("\(l.full): \(l.percent)%. \(resetsText(l.resetsAt)).")
                    .accessibilityLabel("\(l.full) usage \(l.percent) percent. \(resetsText(l.resetsAt)).")
            }
            if watch.limits.isEmpty {
                Text(watch.usageNote == nil ? "usage…" : "usage –")
                    .font(.system(size: 10))
                    .foregroundStyle(theme.secondary)
                    .frame(height: 28)
                    .help(watch.usageNote ?? "Fetching your plan usage")
            }
        }
    }

    @ViewBuilder private func version(_ pal: ChinPalette) -> some View {
        if let v = watch.installed ?? watch.latest {
            Button(action: toggle) {
                HStack(spacing: 4) {
                    Text(watch.updateOut ? (watch.latest ?? v) : v)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(theme.text)
                    if watch.updateOut || watch.justUpdated {
                        Text("NEW")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1.5)
                            .background(RoundedRectangle(cornerRadius: 4).fill(pal.update))
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(pal.ok)
                    }
                }
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(watch.versionWords)
            .accessibilityLabel(watch.versionWords)
        }
    }

}

// The drawer under the Claude numbers: usage with reset times, each service's
// status, the Claude Code version and a check-now button. The full deck's
// chin and the mini player's strip open the same one.
struct ClaudeDetails: View {
    @ObservedObject private var watch = ClaudeWatch.shared
    let theme: Theme
    let rolled: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View { details(ChinPalette.of(scheme)) }

    private func sectionLabel(_ s: String) -> some View {
        Text(s.uppercased())
            .font(.system(size: 9, weight: .bold))
            .kerning(0.8)
            .foregroundStyle(theme.secondary)
    }

    @ViewBuilder private func details(_ pal: ChinPalette) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Rectangle().fill(theme.cardStroke).frame(height: 1)
            VStack(alignment: .leading, spacing: 5) {
                sectionLabel("Usage")
                ForEach(watch.limits) { l in
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 8) {
                            Text(l.full).font(.system(size: 11)).foregroundStyle(theme.text)
                                .frame(width: 104, alignment: .leading)
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(theme.track)
                                    Capsule().fill(pal.usage(l))
                                        .frame(width: g.size.width * CGFloat(rolled ? l.percent : 0) / 100)
                                }
                            }
                            .frame(height: 4)
                            Text("\(l.percent)%")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(theme.text)
                                .frame(width: 34, alignment: .trailing)
                        }
                        Text(resetsText(l.resetsAt)).font(.system(size: 9.5)).foregroundStyle(theme.secondary)
                    }
                }
                if let n = watch.usageNote {
                    Text(n).font(.system(size: 10)).foregroundStyle(theme.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                sectionLabel("Status")
                ForEach(watch.services) { s in
                    HStack(spacing: 7) {
                        Circle().fill(pal.service(s)).frame(width: 6, height: 6)
                        Text(s.name).font(.system(size: 11)).foregroundStyle(theme.text)
                        Spacer()
                        Text(s.words).font(.system(size: 10.5))
                            .foregroundStyle(s.ok ? theme.secondary : pal.service(s))
                    }
                }
                ForEach(watch.incidents, id: \.self) { i in
                    Text(i).font(.system(size: 10)).foregroundStyle(theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let n = watch.statusNote {
                    Text(n).font(.system(size: 10)).foregroundStyle(theme.secondary)
                }
            }
            // a heading above, like Usage and Status: beside the line, the
            // label and the version both wrapped in the mini player (11/29)
            VStack(alignment: .leading, spacing: 4) {
                sectionLabel("Claude Code")
                HStack(spacing: 8) {
                    Text(watch.updateOut
                         ? "\(watch.installed ?? "?") installed, \(watch.latest ?? "?") out"
                         : watch.justUpdated ? "\(watch.installed ?? "?"), just arrived"
                         : "\(watch.installed ?? watch.latest ?? "?"), the newest")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Link("What's new", destination: ClaudeWatch.changelogPage)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.accent)
                }
            }
            HStack {
                Text(watch.checkedAt.map { "Checked \($0.formatted(date: .omitted, time: .shortened)), every 5 minutes" } ?? "Checking…")
                    .font(.system(size: 9.5))
                    .foregroundStyle(theme.secondary)
                Spacer()
                Button(action: { watch.refresh(force: true) }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Check now")
                .accessibilityLabel("Check Claude usage and status now")
            }
        }
    }
}

// The same three things on one line along the bottom of the mini player
// (Adam, 2026-09-24: "on the bottom of the floating window as well"). No
// drop-down here, the panel stays small: a click opens the full deck, whose
// chin has the details. A hover acknowledges, exactly like the chin.
struct ClaudeStrip: View {
    @ObservedObject private var watch = ClaudeWatch.shared
    let theme: Theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let pal = ChinPalette.of(scheme)
        let ink = AnyShapeStyle(theme.text)
        let faint = AnyShapeStyle(theme.secondary)
        let track = theme.track
        HStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(watch.limits) { l in
                    UsageDial(limit: l, rolled: true, ink: ink, faint: faint, track: track,
                              palette: pal, size: 24)
                        .help("\(l.full): \(l.percent)%. \(resetsText(l.resetsAt)).")
                }
                if watch.limits.isEmpty {
                    Text(watch.usageNote == nil ? "usage…" : "usage –")
                        .font(.system(size: 10)).foregroundStyle(faint)
                        .help(watch.usageNote ?? "Fetching your plan usage")
                }
            }
            Spacer(minLength: 6)
            HStack(spacing: 5) {
                ForEach(watch.services) { s in
                    Circle().fill(pal.service(s)).frame(width: 6, height: 6)
                        .help("\(s.name): \(s.words)")
                }
            }
            Spacer(minLength: 6)
            if let v = watch.installed ?? watch.latest {
                HStack(spacing: 3) {
                    Text(watch.updateOut ? (watch.latest ?? v) : v)
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(ink)
                    if watch.updateOut || watch.justUpdated {
                        Text("NEW")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 3).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(pal.update))
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(pal.ok)
                    }
                }
                .help(watch.versionWords)
            }
        }
        .frame(height: 36)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
        .onHover { if $0 { watch.acknowledge() } }
        .onTapGesture {
            watch.acknowledge()
            MiniHUDController.shared.drawerOpen.toggle()
        }
        // a press here is a click, never the start of a panel drag (a drag
        // would otherwise end in a tap and pop the deck open)
        .noWindowDrag()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stripSummary)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the Claude details below")
    }

    private var stripSummary: String {
        var parts = watch.limits.map { "\($0.full) \($0.percent) percent" }
        let down = watch.services.filter { !$0.ok }
        parts.append(down.isEmpty ? "Claude services operational"
                                  : down.map { "\($0.name) \($0.words)" }.joined(separator: ", "))
        if watch.updateOut || watch.justUpdated { parts.append(watch.versionWords) }
        return "Claude: " + parts.joined(separator: ". ")
    }
}

// MARK: - Settings (mirrors the dotfiles speak-reply.sh reads, plus app prefs)


// Curated English Kokoro-82M voices (the model card lists ~54; any id still
// works if typed into ~/.claude/speak-voice-kokoro by hand).
let kokoroVoiceChoices: [(id: String, label: String)] = [
    ("af_heart", "Heart · US ♀"), ("af_bella", "Bella · US ♀"), ("af_nicole", "Nicole · US ♀"),
    ("af_sarah", "Sarah · US ♀"), ("af_sky", "Sky · US ♀"), ("af_nova", "Nova · US ♀"),
    ("af_aoede", "Aoede · US ♀"), ("af_kore", "Kore · US ♀"), ("af_river", "River · US ♀"),
    ("af_alloy", "Alloy · US ♀"), ("af_jessica", "Jessica · US ♀"),
    ("am_adam", "Adam · US ♂"), ("am_michael", "Michael · US ♂"), ("am_echo", "Echo · US ♂"),
    ("am_eric", "Eric · US ♂"), ("am_fenrir", "Fenrir · US ♂"), ("am_liam", "Liam · US ♂"),
    ("am_onyx", "Onyx · US ♂"), ("am_puck", "Puck · US ♂"),
    ("bf_emma", "Emma · UK ♀"), ("bf_alice", "Alice · UK ♀"), ("bf_isabella", "Isabella · UK ♀"),
    ("bf_lily", "Lily · UK ♀"),
    ("bm_george", "George · UK ♂"), ("bm_daniel", "Daniel · UK ♂"), ("bm_fable", "Fable · UK ♂"),
    ("bm_lewis", "Lewis · UK ♂"),
]

// "Heart · US ♀" → "Heart"; a hand-typed id falls back to its name part.
func kokoroDisplayName(_ id: String) -> String {
    if let label = kokoroVoiceChoices.first(where: { $0.id == id })?.label,
       let name = label.split(separator: "·").first {
        return name.trimmingCharacters(in: .whitespaces)
    }
    return id.split(separator: "_").last.map { String($0).capitalized } ?? id
}

enum SpeechEngine: String, CaseIterable, Identifiable {
    case auto = "", kokoro = "kokoro", say = "say"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Automatic"
        case .kokoro: return "Kokoro (neural)"
        case .say: return "System voice"
        }
    }
}

// When the mini player comes up ON ITS OWN: with each reply (fades after,
// the default), always, or only when you open it. Opening it by hand (the
// menu-bar icon, or the full deck's inward arrows) works in every mode and
// keeps it up until you put it away (see the model below).
enum HUDVisibility: String, CaseIterable, Identifiable {
    case whileSpeaking, always, never   // raw values are stored prefs: keep them
    var id: String { rawValue }
    var label: String {
        switch self {
        case .whileSpeaking: return "With each reply"
        case .always: return "Always"
        case .never: return "Only when I open it"
        }
    }
}

// Showing and hiding the players (Adam, 11/22: "a simple way to hide and
// bring back the controls at any point"; then "when I hit the minimize ...
// the thing just disappears. You need to think through all these different
// buttons"). One player, two sizes, and every control means one thing:
//
//   menu-bar icon      show or hide the player, at the size you last used
//   expand arrows      mini player -> full deck
//   inward arrows      full deck -> mini player, always (it stays up)
//   X / red button     put the player away until the next reply
//   right-click        the same menu on the mini player, the full deck and
//                      the icon: Hide until the next reply, and when the mini
//                      player comes up on its own (With each reply / Always /
//                      Only when I open it)
//
// A mini player you opened yourself (the icon or the inward arrows) stays up,
// playing or not, until you put it away. One that came up with a reply leaves
// when the reading's done, unless the mode is Always.
enum PlayerVisibility {
    static func hideUntilNextReply() {
        MiniHUDController.shared.dismiss()
        PopOutController.shared.fadeAndClose()   // no shrink: the mini player is hidden
    }

    static func set(_ mode: HUDVisibility) {
        MiniHUDController.shared.undismiss()
        SettingsStore.shared.hudVisibility = mode   // its sink redraws the mini player
    }

    /// The last size the player was used at: the menu-bar icon reopens it so.
    static var lastWasFull: Bool = UserDefaults.standard.string(forKey: "lastPlayer") == "full" {
        didSet { if demoScene == nil { UserDefaults.standard.set(lastWasFull ? "full" : "mini", forKey: "lastPlayer") } }
    }
}

// The ⋯ menu: one menu, the same on the full player (List and Timeline), the
// mini player, a right-click on any player window's background, and the
// iPhone's and iPad's ⋯ (Adam, 12/8: "every bit of the menu that is important
// is in the three dots on the top right of every window on every device, so
// that it's consistent and universal"). How the list looks, then sound, then
// clearing up, then the player and Settings. An item that can't apply is left
// out. Names are plain words (Adam: "Don't use strange metaphorical words").
struct PlayerMenuItems: View {
    @ObservedObject private var deck = Deck.shared
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var fold = ListFold.shared

    var body: some View {
        let timeline = settings.deckLook == .tape
        let tape = TapeHub.shared.model
        let hasDone = deck.items.contains { $0.state == .done }
        let hasQueued = deck.items.contains { $0.state == .queued }
        Menu("View") {
            Toggle("List", isOn: Binding(get: { !timeline }, set: { if $0 { settings.deckLook = .list } }))
            Toggle("Timeline", isOn: Binding(get: { timeline }, set: { if $0 { settings.deckLook = .tape } }))
            if timeline {
                Divider()
                Toggle("Row per session", isOn: Binding(get: { !tape.oneLane }, set: { if $0 { tape.setOneLane(false) } }))
                Toggle("One row", isOn: Binding(get: { tape.oneLane }, set: { if $0 { tape.setOneLane(true) } }))
            }
        }
        // where replies play, only while there's a choice (a phone checked in
        // within two minutes, or it plays there now)
        if deck.onPhone || (PhoneLink.shared.lastSeen.map { Date().timeIntervalSince($0) < 120 } ?? false) {
            Menu("Play on") {
                Toggle("This Mac", isOn: Binding(get: { !deck.onPhone }, set: { if $0 { deck.takeBackFromPhone(id: nil, position: 0, play: false) } }))
                Toggle(deck.phoneLabel, isOn: Binding(get: { deck.onPhone }, set: { if $0 { deck.handToPhone() } }))
            }
        }
        // the bar's left button, here too (12/10)
        Menu("When a reply ends") {
            ForEach(AfterReply.allCases) { c in
                Toggle(c.label, isOn: Binding(get: { deck.afterReply == c }, set: { if $0 { deck.setAfterReply(c) } }))
            }
        }
        if !timeline {
            Menu("Play order") {
                Toggle("Newest first", isOn: Binding(get: { deck.replyOrder == .newest }, set: { if $0 { deck.replyOrder = .newest } }))
                Toggle("Oldest first", isOn: Binding(get: { deck.replyOrder == .oldest }, set: { if $0 { deck.replyOrder = .oldest } }))
            }
            Menu("Played replies") {
                Toggle("Stay in place", isOn: Binding(get: { deck.playedInPlace }, set: { if $0 { deck.playedInPlace = true } }))
                Toggle("Move to the bottom", isOn: Binding(get: { !deck.playedInPlace }, set: { if $0 { deck.playedInPlace = false } }))
            }
            // Adam, 12/8: "sessions should probably just be called grouping"
            Menu("Grouping") {
                Toggle("All in one list", isOn: Binding(get: { deck.groupBy == .none }, set: { if $0 { deck.groupBy = .none } }))
                Toggle("Grouped by session", isOn: Binding(get: { deck.groupBy == .session }, set: { if $0 { deck.groupBy = .session } }))
                if deck.groupBy == .session {
                    Divider()
                    Button("Collapse all sessions") { fold.set(Set(deck.items.map(\.sessionId))) }
                    Button("Expand all sessions") { fold.set([]) }
                }
            }
        } else {
            Menu("Text size") {
                Button("Larger (⌥⌘+)") { tape.stepText(1) }.disabled(tape.textScale >= TapeScreenModel.textScales.last!)
                Button("Smaller (⌥⌘−)") { tape.stepText(-1) }.disabled(tape.textScale <= TapeScreenModel.textScales.first!)
                Button("Usual size (⌥⌘0)") { tape.stepText(0) }.disabled(tape.textScale == 1)
            }
        }
        Divider()
        // a submenu of the sessions, ticked while muted, as on the iPhone (Adam,
        // 12/8: "I thought there would be a little secondary menu where you can
        // choose which sessions to mute"); the panel of ticks it replaces was
        // a surprise. One click a session: a Mac menu closes on each.
        let sessions = deck.muteBySessionList()
        if !sessions.isEmpty {
            Menu("Mute by session") {
                ForEach(sessions, id: \.item.sessionId) { s in
                    Toggle(s.label, isOn: Binding(get: { deck.isSessionMuted(s.item) }, set: { _ in deck.toggleSessionMute(s.item) }))
                }
            }
        }
        Button(deck.muted ? "Unmute all sessions" : "Mute all sessions") { deck.toggleMute() }
        Menu("Volume") {
            ForEach([1.0, 0.75, 0.5, 0.25], id: \.self) { v in
                Toggle("\(Int(v * 100))%", isOn: Binding(get: { abs(deck.volume - v) < 0.01 }, set: { if $0 { deck.volume = v } }))
            }
        }
        Divider()
        Button("Mark all as heard") { deck.markAllHeard() }
            .disabled(!hasQueued)
        Button("Clear played replies") { deck.clearDone(byHand: true) }
            .disabled(!hasDone)
        Menu("Keep only the newest") {
            ForEach(TapeScreenModel.keepChoices, id: \.self) { n in
                Button("\(n) replies") { deck.keepNewest(n) }.disabled(deck.items.count <= n)
            }
        }
        .disabled(deck.items.count <= TapeScreenModel.keepChoices.last!)
        // no "…": nothing more to answer, and ⌘Z brings them back
        Button("Delete all replies") { deck.clearAll() }
            .disabled(deck.items.isEmpty)
        Divider()
        Button("Hide the player until the next reply") { PlayerVisibility.hideUntilNextReply() }
        Button("Settings…") { SettingsWindowController.shared.show() }
    }
}

// Sessions folded to their header (Grouped by session): this Mac's own view,
// shared so the ⋯ menu on any window can collapse or expand them all. A staged
// demo starts with none folded (SPEAKYSPEAK_DEMO_FOLD=1: all) and saves nothing.
final class ListFold: ObservableObject {
    static let shared = ListFold()
    @Published private(set) var sessions: Set<String> = demoScene == nil
        ? Set(UserDefaults.standard.stringArray(forKey: "collapsedSessions") ?? [])
        : (ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_FOLD"] == "1" ? ["s-website", "s-mail", "s-phone"] : [])
    func set(_ c: Set<String>) {
        withAnimation(DeckView.fade) { sessions = c }
        if demoScene == nil { UserDefaults.standard.set(c.sorted(), forKey: "collapsedSessions") }
    }
}

extension Deck {
    // Each session in the list once, newest first, by its newest reply. Two
    // sessions with one name (two windows in one repo) are told apart by the
    // time of their newest reply.
    func muteBySessionList() -> [(item: SpeechItem, label: String)] {
        var seen = Set<String>()
        let newest = items.sorted { $0.created > $1.created }
            .filter { !$0.sessionId.isEmpty && seen.insert($0.sessionId).inserted }
        let counts = Dictionary(newest.map { ($0.title, 1) }, uniquingKeysWith: +)
        let time = DateFormatter()
        time.timeStyle = .short
        time.dateStyle = .none
        return newest.map { it in
            (it, counts[it.title, default: 0] > 1 ? "\(it.title), \(time.string(from: it.created))" : it.title)
        }
    }
}

// The ⋯ button itself: three dots, no circle, plain to see (Adam, 12/4).
struct PlayerMenuButton: View {
    let theme: Theme
    var size: CGFloat = 15
    var body: some View {
        Menu { PlayerMenuItems() } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(theme.text.opacity(0.72))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 24, height: 20)
        .noWindowDrag()
        .help("More: view, play order, grouping, mute, volume, clear, settings")
        .accessibilityLabel("More")
        .hoverHint("View, play order, grouping, mute, clear, settings")
    }
}

// When speech happens. Until 2026-08-22 the only trigger was the Stop hook, so
// a long agentic run (tool call, tool call, tool call...) stayed completely
// silent until it finished - Adam lost three "press the power button now"
// instructions inside one 20-minute everething run. A PostToolUse hook can
// speak mid-run; this picks whether it does.
//
// `end` is the default and reproduces the old behaviour exactly, so the
// PostToolUse registration ships wired but inert for everyone who doesn't
// choose otherwise. Threshold for `substantial` is ~/.claude/speak-min-words
// (15), deliberately left out of this window rather than becoming a second
// control that most people would never touch.
enum SpeakWhen: String, CaseIterable, Identifiable {
    case end, substantial, all
    var id: String { rawValue }
    var label: String {
        switch self {
        case .end:         return "When Claude finishes"
        case .substantial: return "As it works, skipping short lines"
        case .all:         return "As it works, every line"
        }
    }
    var help: String {
        switch self {
        case .end:         return "Nothing is read aloud until Claude stops and is waiting for you."
        case .substantial: return "Reads each step of a long run as it happens, but stays quiet for short connecting lines like \u{201C}Let me check that.\u{201D}"
        case .all:         return "Reads every line as it appears, including the short ones."
        }
    }
}

// Writes the same ~/.claude knobs the Stop hook honors, so the settings panel
// drives rendering without the user editing dotfiles. Re-read from disk each
// time the window opens (the shell may have changed them out from under us).
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    private let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    private var loading = false

    @Published var enabled: Bool = true            { didSet { guard !loading else { return }; setFlag("speak-off", present: !enabled) } }
    @Published var engine: SpeechEngine = .auto    { didSet { guard !loading else { return }; writeOrRemove("speak-engine", engine.rawValue) } }
    // bf_lily = the project default voice; must match speak-reply.sh's fallback
    // (five sync points — grep bf_lily). Was af_heart: Settings showed Heart
    // while the hook rendered Lily (Sasha's install report, Defect 2).
    @Published var kokoroVoice: String = "bf_lily"{ didSet { guard !loading else { return }; writeOrRemove("speak-voice-kokoro", kokoroVoice) } }
    @Published var sayVoice: String = ""           { didSet { guard !loading else { return }; writeOrRemove("speak-voice", sayVoice) } }
    @Published var sayRate: String = ""            { didSet { guard !loading else { return }; writeOrRemove("speak-rate", sayRate) } }
    // "end" is the hook's default too, so write nothing for it — an absent file
    // and the string "end" must stay interchangeable (speak-reply.sh line ~79).
    @Published var speakWhen: SpeakWhen = .end     { didSet { guard !loading else { return }; writeOrRemove("speak-when", speakWhen == .end ? "" : speakWhen.rawValue) } }
    // Every track opens with its session name (Adam, 2026-09-12: several
    // sessions in a row and no way to tell which is talking). Flag file read
    // by the hook at render time, so it applies from the next reply on.
    @Published var nameFirst: Bool = false          { didSet { guard !loading else { return }; setFlag("speak-name-first", present: nameFirst) } }
    @Published var hudVisibility: HUDVisibility = .whileSpeaking { didSet { guard !loading, demoScene == nil else { return }; UserDefaults.standard.set(hudVisibility.rawValue, forKey: "hudVisibility") } }
    // The full deck floats above other windows unless this is off (Adam, 12/3:
    // "it starts by default keeping on top of other windows, but maybe we
    // should make it so you can uncheck that"). The mini player always floats.
    // The full deck's look (12/6): today's list, or the Tape (docs/TAPE-BUILD.md),
    // built beside the list until Adam makes it the default.
    @Published var deckLook: DeckLook = .list {
        didSet {
            guard !loading else { return }
            if demoScene == nil { UserDefaults.standard.set(deckLook.rawValue, forKey: "deckLook") }
            TapeHub.shared.lookChanged()
        }
    }
    @Published var keepOnTop: Bool = true {
        didSet {
            guard !loading, demoScene == nil else { return }
            UserDefaults.standard.set(keepOnTop, forKey: "keepOnTop")
            PopOutController.shared.applyLevel()
        }
    }
    // Claude usage, status and version along the bottom of the deck. Off by
    // default: it reads the user's Claude Code sign-in (see ClaudeWatch).
    @Published var claudeChin: Bool = false {
        didSet {
            guard !loading else { return }
            UserDefaults.standard.set(claudeChin, forKey: "claudeChin")
            ClaudeWatch.shared.setEnabled(claudeChin)
        }
    }

    // Pause a speaking reply while another app has the microphone on
    // (MicWatch, Deck.micChanged). On by default: talking over your own
    // dictation is never what you want.
    @Published var pauseForMic: Bool = true {
        didSet {
            guard !loading, demoScene == nil else { return }
            UserDefaults.standard.set(pauseForMic, forKey: "pauseForMic")
            if !pauseForMic, Deck.shared.micBusy { Deck.shared.micChanged(false) }
            if pauseForMic, MicWatch.shared.busy { Deck.shared.micChanged(true) }
        }
    }

    let kokoroInstalled: Bool
    @Published private(set) var sayVoices: [String] = []

    /// The voice, whichever engine speaks: what Settings ▸ Speech ▸ Voice
    /// shows on the Mac, the iPhone and the iPad.
    var voiceChoices: [(id: String, label: String)] {
        if usingKokoro {
            let known = kokoroVoiceChoices.contains { $0.id == kokoroVoice }
            return (known ? [] : [(kokoroVoice, kokoroVoice)]) + kokoroVoiceChoices
        }
        let extra = !sayVoice.isEmpty && !sayVoices.contains(sayVoice) ? [(sayVoice, sayVoice)] : []
        return [("", "Automatic (best installed)")] + extra + sayVoices.map { ($0, $0) }
    }
    var voiceID: String { usingKokoro ? kokoroVoice : sayVoice }
    func setVoice(_ id: String) {
        if usingKokoro { if !id.isEmpty { kokoroVoice = id } } else { sayVoice = id }
    }

    var usingKokoro: Bool {
        switch engine {
        case .kokoro: return true
        case .say:    return false
        case .auto:   return kokoroInstalled
        }
    }

    private init() {
        kokoroInstalled = FileManager.default.isExecutableFile(
            atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/mlx_audio.tts.generate").path)
        // NEVER run `say -v ?` synchronously here: Process.waitUntilExit() on
        // the main thread pumps the run loop, which drains queued main-queue
        // blocks into code that reads SettingsStore.shared — while this init
        // still holds its dispatch_once lock. That recursion crashed the app
        // at launch whenever a fresh reply was autoplaying (2026-07-20).
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let v = SettingsStore.loadSayVoices()
            DispatchQueue.main.async { self?.sayVoices = v }
        }
        // These are loads, not choices: guard them like reload() does.
        // Unguarded, each didSet persisted the fallback default to disk on
        // first launch and let a demo instance, which shares the real
        // defaults domain, write into the live app's settings.
        loading = true
        hudVisibility = UserDefaults.standard.string(forKey: "hudVisibility").flatMap(HUDVisibility.init) ?? .whileSpeaking
        claudeChin = UserDefaults.standard.bool(forKey: "claudeChin")
        keepOnTop = UserDefaults.standard.object(forKey: "keepOnTop") as? Bool ?? true
        deckLook = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_LOOK"].flatMap(DeckLook.init)
            ?? UserDefaults.standard.string(forKey: "deckLook").flatMap(DeckLook.init) ?? .list
        pauseForMic = UserDefaults.standard.object(forKey: "pauseForMic") as? Bool ?? true
        loading = false
        reload()
    }

    func reload() {
        loading = true
        enabled = !FileManager.default.fileExists(atPath: path("speak-off"))
        engine = SpeechEngine(rawValue: read("speak-engine")) ?? .auto
        let kv = read("speak-voice-kokoro"); kokoroVoice = kv.isEmpty ? "bf_lily" : kv
        sayVoice = read("speak-voice")
        sayRate = read("speak-rate")
        speakWhen = SpeakWhen(rawValue: read("speak-when")) ?? .end
        nameFirst = FileManager.default.fileExists(atPath: path("speak-name-first"))
        loading = false
    }

    private func path(_ n: String) -> String { dir.appendingPathComponent(n).path }
    private func read(_ n: String) -> String {
        (try? String(contentsOfFile: path(n), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    private func writeOrRemove(_ n: String, _ v: String) {
        if v.isEmpty { try? FileManager.default.removeItem(atPath: path(n)) }
        else { try? v.write(toFile: path(n), atomically: true, encoding: .utf8) }
    }
    private func setFlag(_ n: String, present: Bool) {
        if present { FileManager.default.createFile(atPath: path(n), contents: nil) }
        else { try? FileManager.default.removeItem(atPath: path(n)) }
    }

    // Parse `say -v '?'` → English voice names (e.g. "Ava (Premium)").
    private static func loadSayVoices() -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "?"]
        let pipe = Pipe(); p.standardOutput = pipe
        guard (try? p.run()) != nil else { return [] }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let s = String(data: data, encoding: .utf8) else { return [] }
        var names: [String] = []
        for line in s.split(separator: "\n") {
            let str = String(line)
            guard let r = str.range(of: #"\s+[a-z]{2}_[A-Z]{2}"#, options: .regularExpression) else { continue }
            guard str[r].trimmingCharacters(in: .whitespaces).hasPrefix("en") else { continue }
            let name = String(str[str.startIndex..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { names.append(name) }
        }
        return Array(Set(names)).sorted()
    }
}

// MARK: - Kokoro rendering (shared by voice preview and queue re-render)

let kokoroRenderDir = URL(fileURLWithPath: speechRoot + "/render", isDirectory: true)

// Same request-file protocol as the hook's render_via_daemon (see tts-daemon.py):
// write <id>.req, wait for <id>.done, trust the daemon only while its heartbeat
// is fresh. Blocking — call from a background queue, never the main thread.
// Returns false fast when the daemon is down (no cold fallback here; callers
// that need one, like the previewer, bring their own).
func kokoroDaemonRender(text: String, voice: String, out: URL) -> Bool {
    let fm = FileManager.default
    let alive = kokoroRenderDir.appendingPathComponent("daemon.alive").path
    func aliveFresh() -> Bool {
        guard let m = (try? fm.attributesOfItem(atPath: alive))?[.modificationDate] as? Date
        else { return false }
        return Date().timeIntervalSince(m) <= 8
    }
    guard aliveFresh() else { return false }
    let id = "app-\(Int(Date().timeIntervalSince1970 * 1000))"
    let req = kokoroRenderDir.appendingPathComponent(id + ".req")
    let mark = kokoroRenderDir.appendingPathComponent(id + ".done")
    try? fm.removeItem(at: mark)
    guard let data = try? JSONSerialization.data(
        withJSONObject: ["text": text, "voice": voice, "out": out.path]) else { return false }
    let tmp = kokoroRenderDir.appendingPathComponent(".tmp-" + id + ".req")
    do {
        try data.write(to: tmp)
        try fm.moveItem(at: tmp, to: req)
    } catch { return false }
    var done = false
    // Length-scaled ceiling, mirroring the hook: 15s slack + 1s per 80 chars, in
    // 0.05s ticks. A flat 20s made every long item fall back to the CLI on a
    // voice change. The liveness check below still bounds a dead daemon to ~8s.
    for i in 1...(300 + text.count / 4) {
        usleep(50_000)
        if fm.fileExists(atPath: mark.path) { done = true; break }
        if i % 40 == 0, !aliveFresh() { break }   // daemon died mid-render
    }
    guard done else { try? fm.removeItem(at: req); return false }
    let status = (try? String(contentsOf: mark, encoding: .utf8)) ?? ""
    try? fm.removeItem(at: mark)
    return status == "ok" && fm.fileExists(atPath: out.path)
}

// MARK: - Speech encoder (no ffmpeg needed)
//
// Kokoro renders about 12 dB quieter than normal speech, so every reply is
// brought to -16 LUFS. ffmpeg's loudnorm did that, which made Homebrew a
// requirement for one filter; a Mac without it played every reply too quiet.
// This measures loudness the same way (ITU-R BS.1770: K-weighting, 400 ms
// blocks, absolute and relative gates), applies one gain, and soft-limits the
// few peaks above -1.5 dBFS. The hook reaches it as
//   SpeakySpeak --encode in.wav out.m4a   (or out.wav)
// which runs before any window exists and exits.
enum SpeechEncoder {
    static let target = -16.0, ceiling = pow(10, -1.5 / 20)

    /// Integrated loudness in LUFS, nil when the audio is silence.
    static func loudness(_ x: [Float], rate: Double) -> Double? {
        func biquad(_ x: [Double], _ b0: Double, _ b1: Double, _ b2: Double, _ a1: Double, _ a2: Double) -> [Double] {
            var y = [Double](repeating: 0, count: x.count), x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            for i in x.indices {
                let v = b0 * x[i] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                x2 = x1; x1 = x[i]; y2 = y1; y1 = v; y[i] = v
            }
            return y
        }
        // the standard's two filters, designed for any sample rate
        var k = tan(Double.pi * 1681.974450955533 / rate), q = 0.7071752369554196
        let vh = pow(10, 3.999843853973347 / 20), vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + k / q + k * k
        var y = biquad(x.map(Double.init), (vh + vb * k / q + k * k) / a0, 2 * (k * k - vh) / a0,
                       (vh - vb * k / q + k * k) / a0, 2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0)
        k = tan(Double.pi * 38.13547087602444 / rate); q = 0.5003270373238773
        a0 = 1 + k / q + k * k
        y = biquad(y, 1, -2, 1, 2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0)
        let win = min(Int(0.4 * rate), y.count), hop = max(1, Int(0.1 * rate))
        guard win > 0 else { return nil }
        var power: [Double] = []
        var i = 0
        while i + win <= y.count {
            var e = 0.0
            for j in i..<(i + win) { e += y[j] * y[j] }
            power.append(e / Double(win)); i += hop
        }
        let lufs = { (p: Double) -> Double in -0.691 + 10 * log10(max(p, 1e-12)) }
        let loud = power.filter { lufs($0) > -70 }
        guard !loud.isEmpty else { return nil }
        let gate = lufs(loud.reduce(0, +) / Double(loud.count)) - 10
        let kept = loud.filter { lufs($0) > gate }
        return lufs(kept.reduce(0, +) / Double(max(kept.count, 1)))
    }

    static func normalize(_ x: [Float], rate: Double) -> [Float] {
        guard let l = loudness(x, rate: rate) else { return x }
        let gain = pow(10, min(target - l, 30) / 20)
        let knee = ceiling * 0.7   // below this nothing is touched
        return x.map { v in
            let g = Double(v) * gain, m = abs(g)
            guard m > knee else { return Float(g) }
            let over = (m - knee) / (ceiling - knee)
            return Float((g < 0 ? -1 : 1) * (knee + (ceiling - knee) * tanh(over)))
        }
    }

    static func encode(_ src: URL, to out: URL) -> Bool {
        guard let f = try? AVAudioFile(forReading: src), f.length > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: buf)) != nil, let ch = buf.floatChannelData, buf.frameLength > 0 else { return false }
        let n = Int(buf.frameLength), rate = f.processingFormat.sampleRate
        let channels = Int(f.processingFormat.channelCount)
        // mono: speech, and every engine here renders mono anyway
        var mono = [Float](repeating: 0, count: n)
        for c in 0..<channels { for i in 0..<n { mono[i] += ch[c][i] / Float(channels) } }
        mono = normalize(mono, rate: rate)
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let o = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)) else { return false }
        o.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { o.floatChannelData![0][i] = mono[i] }
        let wav = out.pathExtension.lowercased() == "wav"
        let settings: [String: Any] = wav
            ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
               AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
            : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
               AVEncoderBitRateKey: 64000, AVEncoderAudioQualityKey: AVAudioQuality.max.rawValue]
        try? FileManager.default.removeItem(at: out)
        do {
            // the file is complete only once this object is gone
            let w = try AVAudioFile(forWriting: out, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try w.write(from: o)
        } catch {
            try? FileManager.default.removeItem(at: out)
            return false
        }
        return ((try? AVAudioFile(forReading: out))?.length ?? 0) > 0
    }
}

// Matches the hook's convert_wav: -16 LUFS while encoding AAC, with ffmpeg
// where it is installed (as before) and SpeechEncoder where it isn't.
func convertWavToM4a(_ wav: URL, out: URL) -> Bool {
    guard let f = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
        .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    else { return SpeechEncoder.encode(wav, to: out) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: f)
    p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-i", wav.path,
                   "-af", "loudnorm=I=-16:TP=-1.5:LRA=11", "-c:a", "aac", "-b:a", "96k", out.path]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: out.path)
}

// MARK: - Voice preview

// Speaks a short sample in the currently selected voice so voices can be
// auditioned from Settings without waiting for a real reply. Kokoro renders
// through the same warm-daemon request-file protocol the Stop hook uses
// (cold CLI as a fallback) and caches each voice's sample under
// /tmp/claude-speech/preview/, so hearing a voice again is instant.
// `say` voices speak live through the speakers — no file, no wait.
final class VoicePreviewer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = VoicePreviewer()

    enum State { case idle, rendering, playing }
    @Published var state: State = .idle

    private let previewDir = URL(fileURLWithPath: speechRoot + "/preview", isDirectory: true)
    private let kokoroBin = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/bin/mlx_audio.tts.generate")
    private var player: AVAudioPlayer?
    private var sayProcess: Process?
    private var generation = 0   // invalidates an in-flight render on stop/change

    func toggle() { state == .idle ? start() : stop() }

    // A different voice picked mid-audition: keep talking, in the new voice.
    func voiceChanged() {
        guard state != .idle else { return }
        stop()
        start()
    }

    func stop() {
        generation += 1
        player?.stop()
        player = nil
        if let p = sayProcess { p.terminationHandler = nil; p.terminate() }
        sayProcess = nil
        state = .idle
    }

    private func start() {
        let s = SettingsStore.shared
        if Deck.shared.isPlaying { Deck.shared.togglePlay() }   // don't talk over a reply
        if s.usingKokoro && s.kokoroInstalled {
            previewKokoro(voice: s.kokoroVoice)
        } else {
            previewSay(s)   // also the fallback when Kokoro is forced but missing
        }
    }

    private func sample(_ name: String?) -> String {
        name.map { "Hi, I'm \($0). This is how Claude's replies will sound." }
            ?? "Hi. This is how Claude's replies will sound."
    }

    // Mirrors the hook's say path: explicit voice if set, else the same probe
    // order pick_say_voice uses, else the system default voice (no -v).
    private func previewSay(_ s: SettingsStore) {
        var voice = s.sayVoice
        if voice.isEmpty {
            voice = ["Ava (Premium)", "Ava (Enhanced)", "Zoe (Premium)", "Samantha (Enhanced)", "Samantha"]
                .first { s.sayVoices.contains($0) } ?? ""
        }
        let name = voice.isEmpty ? nil
            : String(voice.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces)
        runSay(s, voice: voice, text: sample(name))
    }

    // Rendered to a file and played through AVAudioPlayer rather than spoken
    // live: live `say` output can't be volume-scaled, so it ignored the app's
    // Volume slider while every other sound honored it (2026-08-18 loudness
    // audit). No loudnorm here on purpose — say's native level is the -16
    // reference the hook normalizes Kokoro TO, and the hook plays say renders
    // unnormalized too.
    private func runSay(_ s: SettingsStore, voice: String, text: String) {
        state = .rendering
        generation += 1
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let fm = FileManager.default
            try? fm.createDirectory(at: previewDir, withIntermediateDirectories: true)
            let out = previewDir.appendingPathComponent("say-render.aiff")
            try? fm.removeItem(at: out)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            var args: [String] = []
            if !voice.isEmpty { args += ["-v", voice] }
            if !s.sayRate.isEmpty { args += ["-r", s.sayRate] }
            args += ["-o", out.path, text]
            p.arguments = args
            try? p.run()
            p.waitUntilExit()
            DispatchQueue.main.async {
                guard gen == self.generation, self.state == .rendering else { return }
                guard p.terminationStatus == 0, let ap = try? AVAudioPlayer(contentsOf: out) else {
                    dlog("voice preview: say render failed")
                    self.state = .idle
                    return
                }
                ap.delegate = self
                ap.volume = Float(Deck.shared.volume)
                ap.play()
                self.player = ap
                self.state = .playing
            }
        }
    }

    // The hook loudness-normalizes every queued reply to -16 LUFS (Kokoro's
    // raw output is ~12dB quieter than say). Anything the APP renders must go
    // through the same gain stage or it plays noticeably quieter than replies
    // — Adam heard exactly that on the first spoken update confirmation
    // (2026-08-18). Same ffmpeg filter as the hook's convert_wav; no ffmpeg =
    // SpeechEncoder, as in the hook.
    // The normalized file is cached next to the raw one; callers that must
    // re-render (announce) delete both first.
    private func normalized(_ raw: URL) -> URL {
        let out = raw.deletingPathExtension().appendingPathExtension("norm.wav")
        let fm = FileManager.default
        if fm.fileExists(atPath: out.path) { return out }
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
            .first(where: { fm.isExecutableFile(atPath: $0) })
        else { return SpeechEncoder.encode(raw, to: out) ? out : raw }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-i", raw.path,
                       "-af", "loudnorm=I=-16:TP=-1.5:LRA=11", out.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return (p.terminationStatus == 0 && fm.fileExists(atPath: out.path)) ? out : raw
    }

    // One-line spoken announcements from the app itself — today only the
    // post-update confirmation (Adam's pick, 2026-08-18: the talking app
    // announces its own update; no modal, no notification). Same engine and
    // voice as replies. Callers gate on mute/enabled/busy; this only guards
    // against double-starting the previewer.
    func announce(_ text: String) {
        guard state == .idle else { return }
        let s = SettingsStore.shared
        if s.usingKokoro && s.kokoroInstalled {
            state = .rendering
            generation += 1
            let gen = generation
            let out = previewDir.appendingPathComponent("announce.wav")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let fm = FileManager.default
                try? fm.createDirectory(at: previewDir, withIntermediateDirectories: true)
                // never cache: the text carries a version (raw AND normalized)
                try? fm.removeItem(at: out)
                try? fm.removeItem(at: out.deletingPathExtension().appendingPathExtension("norm.wav"))
                var ok = kokoroDaemonRender(text: text, voice: s.kokoroVoice, out: out)
                if !ok { ok = renderViaCLI(text: text, voice: s.kokoroVoice, out: out) }
                let playURL = ok ? self.normalized(out) : out
                DispatchQueue.main.async {
                    guard gen == self.generation, self.state == .rendering else { return }
                    guard ok, let p = try? AVAudioPlayer(contentsOf: playURL) else {
                        dlog("announce: kokoro render failed")
                        self.state = .idle
                        return
                    }
                    p.delegate = self
                    p.volume = Float(Deck.shared.volume)
                    p.play()
                    self.player = p
                    self.state = .playing
                }
            }
        } else {
            var voice = s.sayVoice
            if voice.isEmpty {
                voice = ["Ava (Premium)", "Ava (Enhanced)", "Zoe (Premium)", "Samantha (Enhanced)", "Samantha"]
                    .first { s.sayVoices.contains($0) } ?? ""
            }
            runSay(s, voice: voice, text: text)
        }
    }

    private func previewKokoro(voice: String) {
        state = .rendering
        generation += 1
        let gen = generation
        let out = previewDir.appendingPathComponent("\(voice).wav")
        let text = sample(kokoroDisplayName(voice))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let fm = FileManager.default
            try? fm.createDirectory(at: previewDir, withIntermediateDirectories: true)
            var ok = fm.fileExists(atPath: out.path)
            if !ok { ok = kokoroDaemonRender(text: text, voice: voice, out: out) }
            if !ok { ok = renderViaCLI(text: text, voice: voice, out: out) }
            // Previews advertise "how Claude's replies will sound" — so they
            // must match reply loudness, not Kokoro's quiet raw output.
            let playURL = ok ? self.normalized(out) : out
            DispatchQueue.main.async {
                guard gen == self.generation, self.state == .rendering else { return }
                guard ok, let p = try? AVAudioPlayer(contentsOf: playURL) else {
                    dlog("voice preview: kokoro render failed (\(voice))")
                    self.state = .idle
                    return
                }
                p.delegate = self
                p.volume = Float(Deck.shared.volume)
                p.play()
                self.player = p
                self.state = .playing
            }
        }
    }

    private func renderViaCLI(text: String, voice: String, out: URL) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: kokoroBin.path) else { return false }
        let p = Process()
        p.executableURL = kokoroBin
        // mlx-audio writes "<file_prefix>.wav", which is exactly `out`
        p.arguments = ["--model", "mlx-community/Kokoro-82M-bf16", "--voice", voice,
                       "--join_audio", "--file_prefix", out.deletingPathExtension().path,
                       "--text", text]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: out.path)
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            guard p === self.player else { return }
            self.player = nil
            self.state = .idle
        }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @ObservedObject var settings = SettingsStore.shared
    @ObservedObject var previewer = VoicePreviewer.shared
    @ObservedObject var updater = Updater.shared
    // Inline "Copied." confirmation on the Claude-prompt button; clears itself.
    @State private var promptCopied = false
    @State private var mergePromptCopied = false
    // "Up to date ✓" after an explicit check. Drawn as an OVERLAY above the
    // button, not as a row beneath it: a new row grew the window and made the
    // whole panel jump, which is what Adam objected to (2026-08-25).
    @State private var upToDate = false

    // SPEAKYSPEAK_DEMO_UPDATED_FROM stages the post-update lines for screenshots
    private var updatedFrom: String? {
        updater.justUpdatedFrom
            ?? (demoScene != nil ? ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_UPDATED_FROM"] : nil)
    }

    private var versionLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("SpeakySpeak · \(updater.versionLabel)")
            if let from = updatedFrom {
                Text("updated from \(from) ✓")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        Form {
            Section("Speech") {
                Toggle("Speak Claude's replies", isOn: $settings.enabled)
                // Voice comes first: it is the setting people change, and the
                // one they change most often (Adam, 2026-08-24).
                // No Engine row: Kokoro when installed, system voice otherwise
                // (~/.claude/speak-engine still overrides for the shell-inclined).
                if settings.usingKokoro {
                    HStack(spacing: 10) {
                        Picker("Voice", selection: $settings.kokoroVoice) {
                            if !kokoroVoiceChoices.contains(where: { $0.id == settings.kokoroVoice }) {
                                Text(settings.kokoroVoice).tag(settings.kokoroVoice)
                            }
                            ForEach(kokoroVoiceChoices, id: \.id) { Text($0.label).tag($0.id) }
                        }
                        previewButton
                    }
                } else {
                    HStack(spacing: 10) {
                        Picker("Voice", selection: $settings.sayVoice) {
                            Text("Automatic (best installed)").tag("")
                            if !settings.sayVoice.isEmpty, !settings.sayVoices.contains(settings.sayVoice) {
                                Text(settings.sayVoice).tag(settings.sayVoice)
                            }
                            ForEach(settings.sayVoices, id: \.self) { Text($0).tag($0) }
                        }
                        previewButton
                    }
                    Picker("Rate", selection: $settings.sayRate) {
                        Text("Natural").tag("")
                        ForEach(["150", "175", "200", "225", "250"], id: \.self) { Text("\($0) wpm").tag($0) }
                    }
                }
                Picker("When to read", selection: $settings.speakWhen) {
                    ForEach(SpeakWhen.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Say the session name first", isOn: $settings.nameFirst)
                    .accessibilityHint("Each reply opens with its session name, so you can tell which project is talking.")
                Toggle("Pause while you dictate", isOn: $settings.pauseForMic)
                    .help("A reply pauses while another app has the microphone on (MacWhisper, Apple dictation, a call), and carries on when it goes off.")
                    .accessibilityHint("A reply pauses while another app has the microphone on, and carries on when it goes off.")
            }
            // Settings holds only what the players cannot express: speed,
            // volume and mute are on the players themselves (Adam, 2026-08-24).
            // The look has no settings at all: one opaque card, one accent, no
            // glow (Adam, 2026-11-29: "every additional little option and
            // control is just messy and gross").
            Section("Player") {
                Picker("Show the mini player", selection: $settings.hudVisibility) {
                    ForEach(HUDVisibility.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Keep the full player above other windows", isOn: $settings.keepOnTop)
                    .help("The full player stays above other windows. Off: it goes behind the app you click, like any window.")
                Toggle("Show Claude usage and status", isOn: $settings.claudeChin)
                    .help("Your plan usage, status.claude.com and your Claude Code version along the bottom of the players. It uses your Claude Code sign-in to ask Anthropic for your usage every 5 minutes.")
            }
            // Version, updating and reporting a problem all live here: the
            // status-item menu used to carry them and grew too tall to fit on
            // short screens (2026-08-17). This is the only place an update is
            // started; the popover and the menu bar just point at it.
            Section("About") {
                // Version and the check button share one line, and nothing
                // announces the daily check (Adam, 2026-08-25). The check's
                // RESULT still appears, but only after someone presses the
                // button — otherwise pressing it would look like nothing
                // happened once the label stops saying "Checking…".
                if updater.availableVersion == nil {
                    // the answer to a press shows where the button was, for a few
                    // seconds; it used to float over the version and covered it
                    // once the build number made the line longer (Adam's
                    // screenshot, 12/8)
                    LabeledContent {
                        if upToDate {
                            Label("Up to date", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.green)
                                .transition(.opacity)
                        } else {
                            Button(updater.checking ? "Checking…" : "Check for updates") {
                                Updater.shared.checkNow()
                            }
                            .disabled(updater.checking)
                        }
                    } label: {
                        versionLabel
                    }
                } else {
                    versionLabel
                }
                // the moment after an update is when people notice what
                // changed, so the way to answer sits right there (Adam, 2026-10-02)
                if updatedFrom != nil {
                    Text("Ideas or problems? Email [\(Feedback.address)](mailto:\(Feedback.address)?subject=SpeakySpeak%20\(updater.localVersion)) and a human reads it.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let v = updater.availableVersion {
                    // The update runs for ~a minute; every state is visible
                    // here (2026-08-18: a silent updater cost a real user a
                    // stalled update with a working-looking button).
                    switch updater.phase {
                    case .running:
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Updating to \(v)… pulling and rebuilding, about a minute.")
                        }
                    case .relaunching:
                        Text("Update installed ✓ Relaunching…")
                    case .failed(let reason):
                        Button("Update to \(v)…") { Updater.shared.performUpdate() }
                            .buttonStyle(.borderedProminent)
                        Text("The last try failed: \(reason)")
                            .font(.caption).foregroundStyle(.red)
                    case .localChanges:
                        Text("Your copy of SpeakySpeak has changes of its own that clash with \(v). Nothing was changed. Paste this prompt into Claude Code and it will merge the update and keep your changes.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            Button(mergePromptCopied ? "Copied" : "Copy the prompt for Claude") {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(Updater.mergePrompt(version: v), forType: .string)
                                mergePromptCopied = true
                                AccessibilityNotification.Announcement("Prompt copied. Paste it into Claude Code.").post()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { mergePromptCopied = false }
                            }
                            .buttonStyle(.borderedProminent)
                            Button("Try again") { Updater.shared.performUpdate() }
                        }
                    case .idle:
                        Button("Update to \(v)…") { Updater.shared.performUpdate() }
                            .buttonStyle(.borderedProminent)
                        Text("Pulls the latest, rebuilds, and relaunches in about a minute.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                // The guide (GUIDE.md, carried by this build) links the visual
                // tour; the release notes answer "what did that update change?"
                LabeledContent("Help") {
                    HStack(spacing: 8) {
                        Button("Guide") { GuideWindowController.open() }
                        Button("What's new") {
                            NSWorkspace.shared.open(URL(string: Updater.repoPage + "/blob/main/CHANGELOG.md")!)
                        }
                    }
                }
                // Who writes it is the choice: you, in an email draft, or your
                // own Claude Code, from a prompt this copies.
                LabeledContent("Report an issue") {
                    HStack(spacing: 8) {
                        Button("Email") { Feedback.openMailReport() }
                            .help("Opens a draft to \(Feedback.address) with version, engine, and a log entry")
                            .accessibilityLabel("Write the report yourself in an email draft")
                        Button(promptCopied ? "Copied" : "Ask Claude") {
                            Feedback.copyClaudePrompt()
                            promptCopied = true
                            AccessibilityNotification.Announcement("Prompt copied. Paste it into Claude Code.").post()
                            // self-clearing: the Settings window is reused for the app's whole life
                            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { promptCopied = false }
                        }
                        .help("Copies a prompt to paste into Claude Code: it gathers the logs and writes the report")
                        .accessibilityLabel("Copy a prompt for Claude to write the report")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 400)
        .onAppear {
            settings.reload()
            // screenshot staging: the settings scene shows the up-to-date
            // flash so its placement is capturable (and verifiable)
            if demoScene == "settings" { upToDate = true }
            // SPEAKYSPEAK_DEMO_UPDATE=clash stages the "your edits clash with
            // the update" state for a screenshot; never set in normal use
            if demoScene != nil, ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_UPDATE"] == "clash" {
                updater.stageDemoClash()
            }
        }
        // fires when a check finishes; only meaningful when it found nothing,
        // since finding something swaps the row for the update controls
        .onChange(of: updater.checking) { was, now in
            guard was, !now, updater.availableVersion == nil else { return }
            withAnimation { upToDate = true }
            // the flash is visual-only; say it for VoiceOver users too
            AccessibilityNotification.Announcement("SpeakySpeak is up to date").post()
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                withAnimation { upToDate = false }
            }
        }
        // picking a different voice mid-audition hops the sample to it;
        // switching engines just stops (the voice list changes wholesale)
        .onChange(of: settings.kokoroVoice) { _, _ in previewer.voiceChanged() }
        .onChange(of: settings.sayVoice) { _, _ in previewer.voiceChanged() }
        .onChange(of: settings.sayRate) { _, _ in previewer.voiceChanged() }
        .onChange(of: settings.engine) { _, _ in previewer.stop() }
        .onDisappear { previewer.stop() }
    }

    // Compact preview control beside the voice picker: play → spinner → stop.
    // Fixed frame so the row doesn't shift as the state changes.
    private var previewButton: some View {
        Button(action: { previewer.toggle() }) {
            Group {
                switch previewer.state {
                case .idle:      Image(systemName: "play.circle.fill")
                case .rendering: ProgressView().controlSize(.small)
                case .playing:   Image(systemName: "stop.circle.fill")
                }
            }
            .font(.system(size: 18))
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help("Preview this voice. Switch voices while it plays to hop between them")
        .accessibilityLabel(previewer.state == .idle ? "Preview voice" : "Stop preview")
    }
}

// MARK: - Guide (GUIDE.md, read inside the app)
//
// Settings ▸ About ▸ "How it works" opens GUIDE.md in a window of its own.
// build.sh copies the repo's GUIDE.md into Resources, so the guide a user reads
// is always the guide of the version they are running, and verify.sh fails a
// release whose guide misses a Settings control or a ~/.claude knob (Adam,
// 2026-10-04: "always make sure it's up to date"). A deliberately small
// markdown reader: the block shapes GUIDE.md uses (headings, paragraphs, lists,
// code, tables), with inline styling by AttributedString. Anything it does not
// recognise reads as a paragraph, so a new shape degrades instead of vanishing.

enum GuideBlock {
    case heading(level: Int, text: String, anchor: String)
    case paragraph(String)
    case list([GuideListItem])
    case code(String)
    case table([[String]])
}

struct GuideListItem {
    let indent: Int        // nesting depth, two spaces a level
    let marker: String     // "•" or "1."
    var text: String
}

enum GuideDoc {
    static let webURL = URL(string: Updater.repoPage + "/blob/main/GUIDE.md")!

    static func bundled() -> String? {
        guard let u = Bundle.main.url(forResource: "GUIDE", withExtension: "md") else { return nil }
        return try? String(contentsOf: u, encoding: .utf8)
    }

    /// GitHub's heading anchors, so the guide's own [x](#anchor) links land:
    /// lowercase, punctuation dropped, spaces to hyphens.
    static func anchor(_ s: String) -> String {
        let kept = s.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" || $0 == "_"
        }
        return String(String.UnicodeScalarView(kept)).replacingOccurrences(of: " ", with: "-")
    }

    static func parse(_ md: String) -> [GuideBlock] {
        var out: [GuideBlock] = []
        var para: [String] = []
        var items: [GuideListItem] = []
        func flushPara() {
            if !para.isEmpty { out.append(.paragraph(para.joined(separator: " "))); para = [] }
        }
        func flushList() {
            if !items.isEmpty { out.append(.list(items)); items = [] }
        }
        let lines = md.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                flushPara(); flushList()
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[i]); i += 1
                }
                out.append(.code(code.joined(separator: "\n")))
                i += 1
                continue
            }
            if let r = t.range(of: #"^#{1,4} "#, options: .regularExpression) {
                flushPara(); flushList()
                let level = t[r].filter { $0 == "#" }.count
                let text = String(t[r.upperBound...])
                out.append(.heading(level: level, text: text, anchor: anchor(text)))
                i += 1
                continue
            }
            if t.hasPrefix("|") {
                flushPara(); flushList()
                var rows: [[String]] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    // the |---|---| rule under the header carries no words
                    if row.range(of: #"^\|[\s:|-]+\|$"#, options: .regularExpression) == nil {
                        var cells = row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                        cells.removeFirst()
                        if cells.last == "" { cells.removeLast() }
                        rows.append(cells)
                    }
                    i += 1
                }
                out.append(.table(rows))
                continue
            }
            if let r = line.range(of: #"^\s*([-*]|\d+\.)\s+"#, options: .regularExpression) {
                flushPara()
                let head = line[r]
                let spaces = head.prefix { $0 == " " }.count
                let mark = head.trimmingCharacters(in: .whitespaces)
                items.append(GuideListItem(indent: spaces / 2, marker: mark == "-" || mark == "*" ? "•" : mark,
                                           text: String(line[r.upperBound...])))
                i += 1
                continue
            }
            if t.isEmpty {
                flushPara(); flushList()
            } else if !items.isEmpty, line.hasPrefix("  ") {
                items[items.count - 1].text += " " + t     // a wrapped list item
            } else {
                flushList()
                para.append(t)
            }
            i += 1
        }
        flushPara(); flushList()
        return out
    }
}

struct GuideView: View {
    @Environment(\.colorScheme) private var scheme
    private var theme: Theme { Theme.of(scheme) }
    private let blocks: [GuideBlock]
    private let sections: [(text: String, anchor: String)]

    init(markdown: String) {
        // the file's own table of contents repeats the sidebar; drop it here
        blocks = GuideDoc.parse(markdown).filter {
            if case let .list(items) = $0 {
                return !items.allSatisfy { $0.text.range(of: #"^\[[^\]]+\]\(#[^)]+\)$"#, options: .regularExpression) != nil }
            }
            return true
        }
        sections = blocks.compactMap {
            if case let .heading(level, text, anchor) = $0, level == 2 { return (text, anchor) }
            return nil
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            HStack(spacing: 0) {
                contents(proxy)
                Rectangle().fill(theme.cardStroke).frame(width: 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                            block(b)
                        }
                    }
                    .frame(maxWidth: 640, alignment: .leading)
                    .padding(.horizontal, 32).padding(.vertical, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .background(theme.bg)
            }
            // [x](#anchor) scrolls here; another file in the repo opens on
            // GitHub; anything else goes to the browser or mail app
            .environment(\.openURL, OpenURLAction { url in
                let s = url.absoluteString
                if s.hasPrefix("#") {
                    withAnimation { proxy.scrollTo(String(s.dropFirst()), anchor: .top) }
                    return .handled
                }
                if url.scheme == nil, s.hasSuffix(".md") {
                    NSWorkspace.shared.open(URL(string: Updater.repoPage + "/blob/main/" + s)!)
                    return .handled
                }
                return .systemAction
            })
            .onAppear {
                // screenshot staging: SPEAKYSPEAK_DEMO_ANCHOR opens the guide at a section
                if demoScene != nil, let a = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_ANCHOR"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { proxy.scrollTo(a, anchor: .top) }
                }
            }
        }
        .tint(Theme.accent)
        .frame(minWidth: 680, idealWidth: 860, minHeight: 480, idealHeight: 700)
    }

    private func contents(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                Text("CONTENTS")
                    .font(.system(size: 9, weight: .bold)).kerning(0.8)
                    .foregroundStyle(theme.secondary)
                    .padding(.horizontal, 8).padding(.bottom, 6)
                // ids by position: an anchor here would be found by scrollTo
                // before the heading it names, and scroll this list instead
                ForEach(Array(sections.enumerated()), id: \.offset) { _, s in
                    Button {
                        withAnimation { proxy.scrollTo(s.anchor, anchor: .top) }
                    } label: {
                        Text(s.text)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.text)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 24).padding(.horizontal, 10)
        }
        .frame(width: 210)
        .background(theme.card)
    }

    private func inline(_ s: String) -> Text {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let a = try? AttributedString(markdown: s, options: opts) { return Text(a) }
        return Text(s)
    }

    @ViewBuilder private func block(_ b: GuideBlock) -> some View {
        switch b {
        case let .heading(level, text, anchor):
            inline(text)
                .font(level == 1 ? .system(size: 26, weight: .bold)
                      : level == 2 ? .system(size: 19, weight: .semibold)
                      : .system(size: 14, weight: .semibold))
                .foregroundStyle(theme.text)
                .padding(.top, level == 1 ? 0 : level == 2 ? 18 : 8)
                .id(anchor)
        case let .paragraph(s):
            inline(s)
                .font(.system(size: 13)).lineSpacing(3)
                .foregroundStyle(theme.text)
                .fixedSize(horizontal: false, vertical: true)
        case let .list(items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(it.marker)
                            .font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(theme.secondary)
                            .frame(minWidth: 14, alignment: .trailing)
                        inline(it.text)
                            .font(.system(size: 13)).lineSpacing(3)
                            .foregroundStyle(theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(it.indent) * 18)
                }
            }
        case let .code(s):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(s)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(theme.text)
                    .padding(12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(theme.card))
        case let .table(rows):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { n, cells in
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(cells.enumerated()), id: \.offset) { c, cell in
                            Group {
                                if n == 0 {
                                    Text(cell.uppercased())
                                        .font(.system(size: 9, weight: .bold)).kerning(0.8)
                                        .foregroundStyle(theme.secondary)
                                } else {
                                    inline(cell)
                                        .font(.system(size: 12.5)).lineSpacing(2)
                                        .foregroundStyle(theme.text)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(width: c == 0 && cells.count > 1 ? 180 : nil, alignment: .leading)
                            .frame(maxWidth: c == 0 && cells.count > 1 ? nil : .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 7)
                    if n < rows.count - 1 {
                        Rectangle().fill(theme.cardStroke).frame(height: 1)
                    }
                }
            }
        }
    }
}

final class GuideWindowController: NSWindowController {
    static let shared = GuideWindowController()

    private init() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 700),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = "SpeakySpeak Guide"
        win.isReleasedWhenClosed = false
        win.contentViewController = NSHostingController(rootView: GuideView(markdown: GuideDoc.bundled() ?? ""))
        win.setContentSize(NSSize(width: 860, height: 700))
        super.init(window: win)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The guide inside the app; a bundle without GUIDE.md (a build that
    /// predates it) opens the copy on GitHub instead.
    static func open() {
        guard GuideDoc.bundled() != nil else { NSWorkspace.shared.open(GuideDoc.webURL); return }
        let c = shared
        if !(c.window?.isVisible ?? false) { c.window?.center() }
        if demoScene != nil, ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_DARK"] == "1" {
            c.window?.appearance = NSAppearance(named: .darkAqua)
        }
        NSApp.activate(ignoringOtherApps: true)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
    }
}

final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    // Kokoro voice as of the last time the window opened. If it's different
    // when the window closes, the queued replies get re-spoken in the new
    // voice — on close (not per change) so auditioning voices costs nothing.
    private var voiceAtOpen = ""
    private var closeObserver: NSObjectProtocol?

    private init() {
        let host = NSHostingController(rootView: SettingsView())
        host.sizingOptions = [.preferredContentSize]
        let win = NSWindow(contentViewController: host)
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.title = "SpeakySpeak Settings"
        win.isReleasedWhenClosed = false
        super.init(window: win)
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
            self?.windowClosed()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    // Open Settings and the mini player comes up as a live preview, so a
    // change of style or accent is visible on the thing it changes rather than
    // described in a caption (Adam, 2026-08-25).
    var isOpen: Bool { window?.isVisible ?? false }

    private func windowClosed() {
        NotificationCenter.default.post(name: .speakyHUDPreview, object: nil)
        let s = SettingsStore.shared
        if s.usingKokoro, s.kokoroVoice != voiceAtOpen {
            Deck.shared.reRenderQueued(voice: s.kokoroVoice)
        }
    }

    func show() {
        SettingsStore.shared.reload()
        if !(window?.isVisible ?? false) {
            window?.center()
            voiceAtOpen = SettingsStore.shared.kokoroVoice
        }
        // above the full deck, even one kept on top (Adam, 12/5: "settings should
        // always be on top of the player even when the player is set to be always
        // on top"): one step over the deck's floating level, or an ordinary window
        // when the deck is ordinary too
        window?.level = SettingsStore.shared.keepOnTop ? NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1) : .normal
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .speakyHUDPreview, object: nil)
    }
}

// The menu-bar "Sy" is the same hand-made mark as the app icon: SyGlyph.png is
// the exact white-on-transparent "Sy" (Optima, extracted from SyLogo.png by
// Icon/render-icon.swift), flagged as a template so the system tints it for
// light/dark bars. Two tweaks for the menu bar: Optima Regular reads thin at
// this size, so the strokes get a clean morphological dilation (~0.75% of
// glyph height); and the glyph is centered in a full-bar-height canvas at 64%
// so there's padding top and bottom (it was clipping at the top before).
func makeSyGlyph() -> NSImage {
    let barH = NSStatusBar.system.thickness
    let glyphH = barH * 0.64
    guard let url = Bundle.main.url(forResource: "SyGlyph", withExtension: "png"),
          let ci = CIImage(contentsOf: url) else { return fallbackSyGlyph(barH) }
    let thick: CIImage = {
        guard let f = CIFilter(name: "CIMorphologyMaximum",
                               // 0.016, not 0.0075: the hairline Sy vanished
                               // beside Apple's icons (Adam picked weight 2, 10/20)
                               parameters: [kCIInputImageKey: ci,
                                            kCIInputRadiusKey: ci.extent.height * 0.016]),
              let out = f.outputImage else { return ci }
        return out.cropped(to: ci.extent)
    }()
    guard let cg = CIContext().createCGImage(thick, from: ci.extent) else { return fallbackSyGlyph(barH) }
    let glyph = NSImage(cgImage: cg, size: ci.extent.size)

    let glyphW = glyphH * (ci.extent.width / ci.extent.height)
    let img = NSImage(size: NSSize(width: ceil(glyphW + 3), height: ceil(barH)))
    img.lockFocus()
    glyph.draw(in: NSRect(x: (img.size.width - glyphW) / 2, y: (barH - glyphH) / 2,
                          width: glyphW, height: glyphH))
    img.unlockFocus()
    img.isTemplate = true
    return img
}

// Fallback if SyGlyph.png is missing: live Didot render, sized by true ink
// bounds so the y descender isn't clipped (NSAttributedString.size() undercounts it).
func fallbackSyGlyph(_ barH: CGFloat) -> NSImage {
    let pt: CGFloat = 16
    let font = NSFont(name: "Optima-Bold", size: pt) ?? NSFont.systemFont(ofSize: pt, weight: .bold)
    let line = CTLineCreateWithAttributedString(
        NSAttributedString(string: "Sy", attributes: [.font: font, .kern: -pt * 0.06]) as CFAttributedString)
    let ink = CTLineGetImageBounds(line, nil)
    let img = NSImage(size: NSSize(width: ceil(ink.width + 2), height: ceil(barH)))
    img.lockFocus()
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.textPosition = CGPoint(x: 1 - ink.minX, y: (barH - ink.height) / 2 - ink.minY)
    CTLineDraw(line, ctx)
    img.unlockFocus()
    img.isTemplate = true
    return img
}

// The card the mini player grows through on its way to the full deck.
struct MorphCard: View {
    let pad: CGFloat
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let theme = Theme.of(scheme)
        RoundedRectangle(cornerRadius: 15, style: .continuous)
            .fill(theme.bg)
            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(theme.cardStroke, lineWidth: 1))
            .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
            .padding(pad)
    }
}

// MARK: - The full deck (its window)
//
// The full deck is a window of its own: drag it anywhere, resize it, and it
// stays open until you close it (Adam, 2026-11-22: "turn the mini window into a
// big popout player ... so i can resize it and drag it around and keep it
// open"). Opened from the expand button on the mini player or a left-click on
// the menu-bar icon (which also closes it). While it is open the mini player
// stands down: one player on screen at a time. Its size is remembered (frame
// autosave), and so is being open: an update or relaunch brings it back. It
// floats above other windows and follows you to every Space, like the mini
// player. (A pin to make it an ordinary window was tried on 11/22 and dropped
// the same day: the change was invisible from inside the window, so the pin
// looked like it did nothing.)

// MARK: - The Tape on the Mac (12/6, docs/TAPE-BUILD.md stage 2)
//
// Settings ▸ Player ▸ Look: Tape puts the Tape (shared/TapeView.swift) in the
// full deck in place of the list. Deck stays the player: it plays, pauses,
// holds for the mic and the peer Mac, hands over to the iPhone; TapeHub only
// feeds the tape Deck's replies and turns the tape's requests into Deck calls.
// While the Tape is on, Deck.nextPlayable follows the tape's order (oldest
// first, then on along the tape from wherever the listener is).

enum DeckLook: String, CaseIterable, Identifiable {
    case list, tape
    var id: String { rawValue }
    var label: String { self == .list ? "List" : "Timeline" }
}

final class TapeHub {
    static let shared = TapeHub()
    static var on: Bool { SettingsStore.shared.deckLook == .tape }

    let model = TapeScreenModel()
    private var bag = Set<AnyCancellable>()
    private var synced = (version: -1, muted: Set<String>(), rate: 0.0, playing: false, holding: false)
    private var lengths: [String: Double] = [:]

    private init() {
        let d = Deck.shared
        model.clock = { [weak d] in
            guard let d else { return (nil, 0, false) }
            return (d.currentID, d.exactProgress, d.isPlaying)
        }
        model.info = { r in
            let item = d.items.first { $0.id == r.id }
            let text = item.map { unstamp($0.preview) } ?? ""
            return TapeReplyInfo(title: item?.title ?? r.session,
                                 time: r.created.formatted(date: .omitted, time: .shortened),
                                 source: "", tint: SessionTint.hex(r.session),
                                 preview: text, canOpen: item.flatMap(openInClaude) != nil)
        }
        model.loadWords = { r in
            guard let item = d.items.first(where: { $0.id == r.id }) else { return [] }
            return TapeHub.words(item, duration: r.duration)
        }
        model.loadMarkdown = { r in
            guard let item = d.items.first(where: { $0.id == r.id }) else { return nil }
            let manifest = item.audioURL.deletingPathExtension().appendingPathExtension("json")
            guard let data = try? Data(contentsOf: manifest),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return o["md"] as? String
        }
        model.perform = { [weak self] c in self?.perform(c) }
        model.menu = { AnyView(PlayerMenuItems()) }   // the one ⋯ menu (Adam, 12/8)
        model.hostWaiting = { d.waitingForNext }
        model.hostPlayOne = { d.playOne }
        model.rate = { d.rate }
        model.volume = { d.volume }
        model.routes = {
            let awake = PhoneLink.shared.lastSeen.map { Date().timeIntervalSince($0) < 120 } ?? false
            guard awake || d.onPhone else { return [] }
            return [TapeRoute(id: "mac", label: "This Mac", on: !d.onPhone),
                    TapeRoute(id: "phone", label: d.phoneLabel, on: d.onPhone)]
        }
        // Deck's changes reach the tape at most once a run-loop turn
        d.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncIfNeeded() }
            .store(in: &bag)
        if demoScene != nil { DispatchQueue.main.async { self.demo() } }
        if ProcessInfo.processInfo.environment["SPEAKYSPEAK_TAPE_EVENTS"] != nil { DispatchQueue.main.async { self.testEvents() } }
        if ProcessInfo.processInfo.environment["SPEAKYSPEAK_TAPE_PERF"] == "1" { perfWatch() }
    }

    // SPEAKYSPEAK_TAPE_PERF=1: how smooth the main thread is (12/6, Adam:
    // "extremely slow and jittery when dragging"). A timer asks for a turn
    // every 1/120 s; every 2 s the log says how late the turns came, and the
    // screen model logs the frames it drew (tests/run-tape-perf.sh reads both).
    private func perfWatch() {
        var last = CACurrentMediaTime(), start = last
        var gaps: [Double] = []
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in
            let now = CACurrentMediaTime()
            gaps.append(now - last); last = now
            if now - start >= 2 {
                let s = gaps.sorted()
                let p95 = s[min(s.count - 1, Int(Double(s.count) * 0.95))]
                dlog(String(format: "tape perf: main turns %d, p95 %.1f ms, max %.1f ms, over 50 ms %d",
                            gaps.count, p95 * 1000, (s.last ?? 0) * 1000, gaps.filter { $0 > 0.05 }.count))
                gaps.removeAll(); start = now
            }
        }
        RunLoop.main.add(t, forMode: .common)
        model.log = { dlog($0) }
    }

    // SPEAKYSPEAK_TAPE_EVENTS="open@1;tap 3@3;drag -200@5;key space@7;state@8":
    // real clicks and drags sent to the full deck's window, and keys, for
    // tests/run-tape-play-test.sh (any instance; a test copy with its own
    // queue and preferences in practice)
    private func testEvents() {
        guard let spec = ProcessInfo.processInfo.environment["SPEAKYSPEAK_TAPE_EVENTS"] else { return }
        func mouse(_ t: NSEvent.EventType, _ p: CGPoint, _ w: NSWindow) {
            let at = NSPoint(x: p.x, y: (w.contentView?.bounds.height ?? w.frame.height) - p.y)
            if let e = NSEvent.mouseEvent(with: t, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1) { NSApp.sendEvent(e) }
        }
        for step in spec.split(separator: ";") {
            let parts = step.split(separator: "@")
            guard parts.count == 2, let at = Double(parts[1]) else { continue }
            let words = parts[0].split(separator: " ").map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { [self] in
                let w = PopOutController.shared.window
                switch words.first {
                case "open":
                    PopOutController.shared.open()
                    if let w = PopOutController.shared.window { w.setContentSize(NSSize(width: 980, height: 680)) }
                case "tap":
                    guard let w, let i = words.dropFirst().first.flatMap(Int.init), let p = model.blockPoint(i) else {
                        dlog("tape test: block not on screen"); return
                    }
                    dlog("tape test: click on block \(i)")
                    mouse(.leftMouseDown, p, w); mouse(.leftMouseUp, p, w)
                case "drag":
                    guard let w, let dx = words.dropFirst().first.flatMap(Double.init), model.stripFrame.width > 0 else { return }
                    let y = model.stripFrame.minY + 40
                    let x0 = model.stripFrame.midX
                    dlog("tape test: drag \(Int(dx))")
                    mouse(.leftMouseDown, CGPoint(x: x0, y: y), w)
                    for k in 1...12 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) * 0.03) {
                            mouse(.leftMouseDragged, CGPoint(x: x0 + dx * Double(k) / 12, y: y), w)
                            if k == 12 {
                                // a still hand before letting go: no flick
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { mouse(.leftMouseUp, CGPoint(x: x0 + dx, y: y), w) }
                            }
                        }
                    }
                case "key":
                    let codes: [String: (UInt16, NSEvent.ModifierFlags, String)] = [
                        "space": (49, [], " "), "left": (123, [], ""), "right": (124, [], ""),
                        "sleft": (123, .shift, ""), "sright": (124, .shift, ""),
                        "cmdplus": (24, .command, "="), "cmdminus": (27, .command, "-"),
                        "one": (18, [], "1"), "two": (19, [], "2"), "three": (20, [], "3")]
                    guard let w, let name = words.dropFirst().first, let c = codes[name],
                          let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: c.1, timestamp: 0,
                                                   windowNumber: w.windowNumber, context: nil, characters: c.2,
                                                   charactersIgnoringModifiers: c.2, isARepeat: false, keyCode: c.0) else { return }
                    dlog("tape test: key \(name) \(key(e) ? "used" : "not used")")
                case "sdrag":
                    // a slow drag: dx points over so many seconds, a move every 1/120 s
                    guard let w, words.count >= 3, let dx = Double(words[1]), let secs = Double(words[2]),
                          model.stripFrame.width > 0 else { return }
                    let y = model.stripFrame.minY + 40, x0 = model.stripFrame.midX
                    let n = max(2, Int(secs * 120))
                    dlog("tape test: slow drag \(Int(dx)) over \(secs) s")
                    mouse(.leftMouseDown, CGPoint(x: x0, y: y), w)
                    for k in 1...n {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) / 120) {
                            mouse(.leftMouseDragged, CGPoint(x: x0 + dx * Double(k) / Double(n), y: y), w)
                            if k == n { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { mouse(.leftMouseUp, CGPoint(x: x0 + dx, y: y), w) } }
                        }
                    }
                case "click":
                    // a click at x y in the window (points from its top left)
                    guard let w, words.count >= 3, let x = Double(words[1]), let y = Double(words[2]) else { return }
                    dlog("tape test: click at \(Int(x)) \(Int(y))")
                    mouse(.leftMouseDown, CGPoint(x: x, y: y), w); mouse(.leftMouseUp, CGPoint(x: x, y: y), w)
                case "vdrag":
                    // a drag up or down at x y in the window, dy points, over 0.4 s (the words' page)
                    guard let w, words.count >= 4, let x = Double(words[1]), let y = Double(words[2]), let dy = Double(words[3]) else { return }
                    dlog("tape test: vertical drag \(Int(dy)) at \(Int(x)) \(Int(y))")
                    mouse(.leftMouseDown, CGPoint(x: x, y: y), w)
                    for k in 1...24 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) / 60) {
                            mouse(.leftMouseDragged, CGPoint(x: x, y: y + dy * Double(k) / 24), w)
                            if k == 24 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { mouse(.leftMouseUp, CGPoint(x: x, y: y + dy), w) } }
                        }
                    }
                case "keep":
                    guard let n = words.dropFirst().first.flatMap(Int.init) else { return }
                    model.perform(.keepNewest(n))
                case "size":
                    // the full deck's window at w x h points (one column under 900 wide)
                    guard words.count >= 3, let ww = Double(words[1]), let hh = Double(words[2]) else { return }
                    PopOutController.shared.window?.setContentSize(NSSize(width: ww, height: hh))
                    if let w = PopOutController.shared.window {
                        // where it is, top-left and from the main screen's top (screencapture -R)
                        w.orderFrontRegardless()
                        let top = (NSScreen.screens.first?.frame.height ?? 0) - w.frame.maxY
                        dlog("tape test: window at \(Int(w.frame.minX)),\(Int(top)),\(Int(w.frame.width)),\(Int(w.frame.height))")
                    }
                case "moveto":
                    // the full deck's window to x y on the main screen (from its top left), for a video
                    guard words.count >= 3, let x = Double(words[1]), let y = Double(words[2]),
                          let w = PopOutController.shared.window, let scr = NSScreen.screens.first else { return }
                    w.setFrameTopLeftPoint(NSPoint(x: x, y: scr.frame.maxY - y))
                    dlog("tape test: window at \(Int(w.frame.minX)),\(Int(scr.frame.maxY - w.frame.maxY)),\(Int(w.frame.width)),\(Int(w.frame.height))")
                case "play":
                    // what play would start: the next reply up
                    if let n = Deck.shared.nextPlayable { Deck.shared.play(n) }
                case "toggle":
                    // the play button, pressed
                    Deck.shared.togglePlay()
                case "one", "all":
                    // the bar's Play One or All (tests/run-play-one-test.sh)
                    Deck.shared.setPlayOne(words[0] == "one")
                case "repeatone", "repeatall", "newonly":
                    // the bar's Repeat one, Repeat all or Play only new (12/10, the same test)
                    Deck.shared.setAfterReply(words[0] == "repeatone" ? .repeatOne : words[0] == "repeatall" ? .repeatAll : .newOnly)
                case "listat":
                    NotificationCenter.default.post(name: .testListAt, object: words.dropFirst().first)
                case "pageat":
                    NotificationCenter.default.post(name: .testPageAt, object: words.dropFirst().first)
                case "arrows":
                    // the centre line's double arrow: both columns back to the reply playing
                    dlog("tape test: both columns back")
                    HaloSpots.shared.goBoth()
                    // where both columns are, every frame for 1.8 s: a glide that
                    // overshoots and comes back shows as a turn in either list
                    func scrollers(_ v: NSView) -> [NSScrollView] {
                        (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(scrollers)
                    }
                    if let content = w?.contentView {
                        // the two columns: the scroll views on screen, the list's at the left
                        let svs = scrollers(content)
                            .filter { $0.frame.height > 200 && $0.window != nil && !$0.isHiddenOrHasHiddenAncestor && $0.visibleRect.width > 100 }
                            .sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
                        dlog("tape test: scrollers at " + svs.map { "\(Int($0.convert($0.bounds, to: nil).minX)) (\(Int($0.contentView.bounds.origin.y)))" }.joined(separator: ", "))
                        for k in 0...108 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) / 60) {
                                dlog("tape test: glide " + svs.map { String(format: "%.1f", $0.contentView.bounds.origin.y) }.joined(separator: " "))
                            }
                        }
                    }
                case "back":
                    // Return to spoken reply
                    dlog("tape test: back to the voice")
                    HaloSpots.shared.goReply()
                case "read":
                    // the list's read-along page slides out, as a click on the open row does
                    NotificationCenter.default.post(name: .testOpenRead, object: nil)
                case "state":
                    let t = model.tape, d = Deck.shared
                    let words = t.current.map { model.words($0).count } ?? 0
                    dlog(String(format: "tape state: current %@ at %.1f, playing %@, end %@, z %.2f, words %d, text %.2f, view away %@",
                                d.currentID ?? "-", d.exactProgress, d.isPlaying ? "yes" : "no", t.atEnd ? "yes" : "no", model.currentZ, words, model.textScale,
                                model.tapeAway ? "yes" : "no"))
                default: break
                }
            }
        }
    }

    // SPEAKYSPEAK_DEMO_TAPE="z0@2,z2@4,z1@6,land@7,lane1@9,dark@10": steps a demo
    // deck through the Tape with no mouse, for recorded reviews (12/6): a level
    // (z0 Sessions, z1 Tape, z2 Reading), a demo reply landing, One lane on or
    // off, at so many seconds after launch
    private func demo() {
        guard let spec = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_TAPE"] else { return }
        var landed = 0
        for step in spec.split(separator: ",") {
            let parts = step.split(separator: "@")
            guard parts.count == 2, let at = Double(parts[1]) else { continue }
            let what = String(parts[0])
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { [self] in
                dlog("demo tape: \(what)")
                switch what {
                case "z0": model.animateZ(to: 0)
                case "z1": model.animateZ(to: 1)
                case "z2": model.animateZ(to: 2)
                case "lane1": model.setOneLane(true)
                case "lane0": model.setOneLane(false)
                case "next": model.next()
                case "prev": model.previous()
                case "back": model.seek(by: -10)
                case "crowd":   // twelve sessions, like a busy day
                    let d = Deck.shared
                    let names = ["api", "billing", "blog", "cli", "design", "infra", "mobile", "search", "support", "tests"]
                    for (k, nm) in names.enumerated() {
                        for j in 0..<3 {
                            var it = SpeechItem(id: "c\(k)-\(j)", sessionId: "s-\(nm)", project: nm, title: nm,
                                                preview: "Step \(j + 1) of the \(nm) work is done; the next one starts now.",
                                                text: "Step \(j + 1) of the \(nm) work is done; the next one starts now.",
                                                created: Date().addingTimeInterval(-Double(3000 - k * 200 - j * 60)),
                                                audioURL: queueDir.appendingPathComponent("c\(k)-\(j).m4a"))
                            it.state = j == 0 ? .done : .queued
                            d.items.append(it)
                        }
                    }
                    d.resort()
                case "land":
                    landed += 1
                    let d = Deck.shared
                    var it = SpeechItem(id: "land\(landed)", sessionId: "s-guide", project: "docs", title: "docs",
                                        preview: "The print preview matches the PDF on all three pages.",
                                        text: "The print preview matches the PDF on all three pages.",
                                        created: Date(), audioURL: queueDir.appendingPathComponent("land\(landed).m4a"))
                    it.state = .queued
                    d.items.append(it)
                    d.resort()
                default: break
                }
            }
        }
    }

    func lookChanged() {
        syncIfNeeded(force: true)
        PopOutController.shared.lookChanged()
        dlog("deck look: \(SettingsStore.shared.deckLook.rawValue)")
    }

    func syncIfNeeded(force: Bool = false) {
        guard Self.on else { return }   // the list costs nothing extra while the Tape is off
        let d = Deck.shared
        guard force || synced.version != d.itemsVersion || synced.muted != d.mutedSessions
                || synced.rate != d.rate || synced.playing != d.isPlaying || synced.holding != d.holding else { return }
        synced = (d.itemsVersion, d.mutedSessions, d.rate, d.isPlaying, d.holding)
        let replies = d.items.map { item -> TapeReply in
            TapeReply(id: item.id, session: item.sessionId, created: item.created,
                      duration: length(item), heard: item.state == .done)
        }
        model.update(replies, muted: d.mutedSessions, speed: d.rate, playing: d.isPlaying)
    }

    private func length(_ item: SpeechItem) -> Double {
        if let l = lengths[item.id] { return l }
        let l = AudioLength.of(item) ?? max(1, Double(item.text.split(separator: " ").count) * 0.4)
        lengths[item.id] = l
        return l
    }

    /// Deck asks what plays next: along the tape from the reply playing (or
    /// the last one), heard or not; with nothing played yet, the oldest not heard.
    func nextPlayable(_ d: Deck) -> SpeechItem? {
        syncIfNeeded()
        let tape = model.tape
        guard let i = tape.next(after: d.currentID ?? d.lastCurrentID) else { return nil }
        let id = tape.replies[i].id
        return d.items.first { $0.id == id }
    }

    func firstNotHeard(_ d: Deck) -> SpeechItem? {
        syncIfNeeded()
        guard let i = model.tape.firstNotHeard else { return nil }
        let id = model.tape.replies[i].id
        return d.items.first { $0.id == id }
    }

    private func perform(_ c: TapeCommand) {
        let d = Deck.shared
        func item(_ id: String) -> SpeechItem? { d.items.first { $0.id == id } }
        switch c {
        case .start(let id, let at):
            guard let it = item(id) else { return }
            d.play(it)
            if at > 0.05 { d.seek(to: at) }
        case .cue(let id, let at):
            if let it = item(id) { d.cue(it, at: at) }
        case .resume:
            if !d.isPlaying { d.togglePlay() }
        case .pause:
            if d.isPlaying { d.togglePlay() }
        case .end:
            if d.isPlaying { d.togglePlay() }
            d.rest()
        case .hold(let on): d.hold(on)
        case .playOne(let on): d.setPlayOne(on)
        case .rate(let r): d.setRate(r)
        case .volume(let v): d.volume = v
        case .mute(let s, let m):
            guard let it = d.items.first(where: { $0.sessionId == s }) else { return }
            if d.mutedSessions.contains(s) != m { d.toggleSessionMute(it) }
        case .heard(let id, let h):
            guard let it = item(id) else { return }
            if h { if it.id != d.currentID { d.markHeard(it) } } else { d.markUnheard(it) }
        case .allHeard: d.markAllHeard()
        case .keepNewest(let n): d.keepNewest(n)
        case .open(let id):
            if let it = item(id), let url = openInClaude(it) { NSWorkspace.shared.open(url) }
        case .route(let r):
            if r == "phone", !d.onPhone { d.handToPhone() }
            if r == "mac", d.onPhone { d.takeBackFromPhone(id: nil, position: 0, play: false) }
        case .list: SettingsStore.shared.deckLook = .list
        case .settings: SettingsWindowController.shared.show()
        }
        syncIfNeeded(force: true)
    }

    /// The words of a reply as the voice said them: the voice's own timings
    /// when the reply has them (the queue json's `words`, 11/30), else its
    /// text shared out by length. A spoken "[12:04 pm]" stamp is left off.
    static func words(_ item: SpeechItem, duration: Double) -> [TapeWord] {
        var out: [TapeWord] = []
        let manifest = item.audioURL.deletingPathExtension().appendingPathExtension("json")
        if let data = try? Data(contentsOf: manifest),
           let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for w in (o["words"] as? [[String: Any]]) ?? [] {
                guard let t = w["w"] as? String, let s = w["s"] as? Double else { continue }
                out.append(TapeWord(w: t, s: s, e: (w["e"] as? Double) ?? s))
            }
        }
        if out.isEmpty {
            let spoken = unstamp(item.text.isEmpty ? item.preview : item.text)
            let parts = spoken.split(whereSeparator: \.isWhitespace).map(String.init)
            let total = Double(max(1, parts.reduce(0) { $0 + $1.count + 1 }))
            var t = 0.0
            for p in parts {
                let len = max(0.5, duration) * Double(p.count + 1) / total
                out.append(TapeWord(w: p, s: t, e: t + len))
                t += len
            }
        }
        // the spoken time stamp at a reply's start ("12:04 pm")
        if let f = out.first, f.w.range(of: #"^\[?\d{1,2}:\d{2}\]?$"#, options: .regularExpression) != nil {
            out.removeFirst()
            if let g = out.first, g.w.range(of: #"^[apAP]\.?[mM]\.?\]?[.,:]?$"#, options: .regularExpression) != nil { out.removeFirst() }
        }
        return out
    }

    /// Keys in the full deck while the Tape shows (rule 13): space, ← →
    /// (10 s), ⇧← ⇧→ (a reply), ⌘+ ⌘− (the levels), ⌥⌘+ ⌥⌘− ⌥⌘0 (text size), + − (the time scale),
    /// 1 2 3 (Sessions, Tape, Reading). Answers true when it used the key.
    func key(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        let ch = e.charactersIgnoringModifiers ?? ""
        // ⌥⌘+ ⌥⌘− ⌥⌘0: the reader's text size (12/6)
        if mods == [.command, .option] || mods == [.command, .option, .shift] {
            if ch == "=" || ch == "+" { model.stepText(1); return true }
            if ch == "-" || ch == "_" { model.stepText(-1); return true }
            if ch == "0" { model.stepText(0); return true }
            return false
        }
        if mods == .command || mods == [.command, .shift] {
            if ch == "=" || ch == "+" { model.stepLevel(1); return true }
            if ch == "-" || ch == "_" { model.stepLevel(-1); return true }
            return false
        }
        guard mods.isEmpty || mods == .shift else { return false }
        switch e.keyCode {
        case 49: model.togglePlay(); return true
        case 123: mods == .shift ? model.previous() : model.seek(by: -10); return true
        case 124: mods == .shift ? model.next() : model.seek(by: 10); return true
        default: break
        }
        guard mods.isEmpty || ch == "+" || ch == "_" else { return false }
        switch ch {
        case "+", "=": model.zoomTime(1.4); return true
        case "-", "_": model.zoomTime(1 / 1.4); return true
        case "1": model.animateZ(to: 0); return true
        case "2": model.animateZ(to: 1); return true
        case "3": model.animateZ(to: 2); return true
        default: return false
        }
    }
}

/// The full deck: the list, or the Tape (Settings ▸ Player ▸ Look).
struct DeckRoot: View {
    @ObservedObject private var settings = SettingsStore.shared
    var body: some View {
        if settings.deckLook == .tape { TapeDeckView() } else { DeckView(poppedOut: true) }
    }
}

/// The Tape's top left on the Mac: the deck's two window buttons and its name
/// (the name steps aside in a narrow window).
struct TapeLeading: View {
    let theme: Theme
    @Environment(\.tapeCompact) private var compact
    var body: some View {
        HStack(spacing: 10) {
            WindowPair(theme: theme, full: true)
            if !compact { Text("Replies").font(.system(size: 13, weight: .semibold)) }
        }
    }
}

struct TapeDeckView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var popOut = PopOutController.shared
    var body: some View {
        let theme = Theme.of(scheme)
        VStack(spacing: 0) {
            TapeScreen(model: TapeHub.shared.model, device: .mac,
                       leading: TapeLeading(theme: theme),
                       barBackground: WindowDragArea())
                .ignoresSafeArea()
            // the Claude usage strip closes the window, as under the list (Adam,
            // 12/7: "when you are on Tape mode, we should add the Claude usage info
            // at the bottom of that too"); Settings ▸ Claude turns it on for both
            if settings.claudeChin && (demoScene == nil || demoChin) {
                ClaudeChin(theme: theme, open: $popOut.drawerOpen,
                           onDrawerHeight: { popOut.drawerHeight = $0 })
            }
        }
        .frame(minWidth: 400, minHeight: 560)
        .background(theme.bg.ignoresSafeArea())
        .onAppear { TapeHub.shared.syncIfNeeded(force: true) }
    }
}

final class PopOutController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = PopOutController()

    private(set) var window: NSWindow?
    var onChange: () -> Void = {}
    var isOpen: Bool { window?.isVisible ?? false }

    // The Claude drawer at the bottom. It opens DOWNWARD (Adam, 11/22: "when
    // usage is clicked i'd rather it expand down rather than pull up"): the
    // window's bottom edge moves down by the drawer's height and the top stays
    // put, so the list above keeps its size. ClaudeChin reports the height.
    @Published var drawerOpen = false {
        didSet { if drawerOpen != oldValue { resizeForDrawer(open: drawerOpen, animate: false) } }
    }
    var drawerHeight: CGFloat = 0
    // what opening actually added, so closing takes away exactly that. Taking
    // away the CURRENT measurement drifted: the drawer is measured again when
    // Claude's numbers arrive or an incident appears, and each open/close pair
    // could shrink the window a little more, until the deck no longer fitted
    // and its header slid under the traffic lights (Adam's screenshot, 11/22:
    // the saved frame had gone from 660 to 320 points tall).
    private var drawerAdded: CGFloat = 0

    // Where the user put the deck and how big, per arrangement of displays
    // (PlacementMemory; Adam, 11/28). Kept with the drawer folded. AppKit's
    // own frame autosave stays for a relaunch, but it also saved the forced
    // move off a sleeping display, so it can't be the memory.
    private let memory = PlacementMemory(key: "deckSpots")

    private func folded(_ f: NSRect) -> NSRect {
        NSRect(x: f.minX, y: f.minY + drawerAdded, width: f.width, height: f.height - drawerAdded)
    }

    /// The user just moved or resized the deck (or it opened where they asked).
    /// Settings ▸ Player ▸ Look changed: the Tape wants room (about 1000 x 680
    /// in the spec); back to the list, the list's own size.
    func lookChanged() {
        guard let w = window else { return }
        let tape = SettingsStore.shared.deckLook == .tape
        var f = w.frame
        let want = tape ? NSSize(width: 980, height: 680) : NSSize(width: 400, height: 640)
        if tape ? f.width < 700 : f.width > 520 {
            let top = f.maxY
            f.size = want
            f.origin.y = top - want.height
            if let vf = (w.screen ?? NSScreen.main)?.visibleFrame {
                f.origin.x = min(max(vf.minX, f.origin.x), vf.maxX - f.width)
                f.origin.y = max(vf.minY, f.origin.y)
            }
            w.setFrame(f, display: true, animate: false)
        }
    }

    /// Settings ▸ Player ▸ Keep the full deck on top.
    func applyLevel() {
        window?.level = SettingsStore.shared.keepOnTop ? .floating : .normal
        // Settings stays a step above the deck (12/5)
        if let w = SettingsWindowController.shared.window, w.isVisible {
            w.level = SettingsStore.shared.keepOnTop ? NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1) : .normal
        }
    }

    func userPlaced() {
        guard let w = window, w.isVisible else { return }
        memory.remember(folded(w.frame))
    }

    /// Displays changed: back to where the user put it in this arrangement.
    func displaysChanged() {
        guard let w = window, w.isVisible, var f = memory.spot() else { return }
        f.size.height += drawerAdded
        f.origin.y -= drawerAdded
        let target = fitted(f, in: w)
        guard target != w.frame else { return }
        dlog("displays: deck back to \(NSStringFromRect(target)) from \(NSStringFromRect(w.frame))")
        w.setFrame(target, display: true)
    }

    private var generation = 0   // bumped by every open and close: a late grow step must not undo a close
    private static let openKey = "popOutOpen"
    private static let frameName = "SpeakySpeakPopOut"

    private override init() { super.init() }

    private func resizeForDrawer(open: Bool, animate: Bool) {
        guard let w = window, w.isVisible else { return }
        if open && drawerHeight <= 0 { return }
        var f = w.frame
        let dh = open ? drawerHeight : -drawerAdded
        f.size.height += dh
        f.origin.y -= dh   // the top edge stays where it is
        let target = fitted(f, in: w)
        drawerAdded = open ? max(0, target.height - w.frame.height) : 0   // less when the screen ran out
        w.setFrame(target, display: true, animate: animate)
    }

    // A frame the deck fits in: never shorter or narrower than the content's
    // minimum (a frame set in code skips AppKit's own minimum, and a deck
    // squeezed below it overflows: the header rides up under the traffic
    // lights and the bottom is cut off), top edge kept, kept on its screen.
    private func fitted(_ frame: NSRect, in w: NSWindow) -> NSRect {
        var f = frame
        let minFrame = w.frameRect(forContentRect: NSRect(origin: .zero, size: w.contentMinSize))
        if f.width < minFrame.width { f.size.width = minFrame.width }
        if f.height < minFrame.height {
            f.origin.y -= minFrame.height - f.height
            f.size.height = minFrame.height
        }
        // no room below: the window moves up just enough to fit
        if let vf = (w.screen ?? NSScreen.main)?.visibleFrame, f.minY < vf.minY {
            f.origin.y = vf.minY
            f.size.height = min(f.height, vf.height)
        }
        return f
    }

    private func build() -> Bool {
        // a click from another app acts at once instead of only bringing the
        // window forward (Adam, 12/5: "you shouldn't have to click ... twice
        // when you are coming from another app")
        let host = NSHostingController(rootView: DeckRoot())
        host.sizingOptions = [.minSize]   // the window can't shrink past what the deck needs
        host.view.setAccessibilityLabel("The full player")
        let w = FirstClickWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.title = "SpeakySpeak"
        // No traffic lights (Adam, 11/22: "It would be better if the top of
        // the app just went to the very top, and we got rid of those. much
        // simpler"). The inward arrows and the menu-bar icon close it; the
        // window stays .titled and .closable underneath, so it keeps its
        // rounded corners and resizes. ⌘W is in the key monitor: with no main
        // menu nothing else answers it.
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            w.standardWindowButton(b)?.isHidden = true
        }
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.level = SettingsStore.shared.keepOnTop ? .floating : .normal
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window = w
        w.setContentSize(NSSize(width: 400, height: 640))
        // true = a size and place from last time came back
        // a demo instance shares the live app's defaults: it must not move the real window
        guard demoScene == nil else { return false }
        let restored = w.setFrameUsingName(Self.frameName)
        _ = w.setFrameAutosaveName(Self.frameName)
        return restored
    }

    /// Open (or bring forward). It grows out of `source` (the mini player's
    /// card, or the menu-bar icon) and opens with its top edge and centre line
    /// on `home` (where the mini player is, or would be).
    /// `quietly`: on screen without activating the app (a relaunch while you type).
    func open(from source: NSRect? = nil, at home: NSRect? = nil, quietly: Bool = false) {
        var placed = true
        if window == nil { placed = build() }
        guard let w = window else { return }
        let wasOpen = w.isVisible
        // the size the user gave it in this arrangement, not whatever AppKit
        // squeezed it to while a display was away
        if !wasOpen, let s = memory.spot() {
            w.setFrame(NSRect(x: w.frame.minX, y: w.frame.maxY - s.height, width: s.width, height: s.height), display: false)
        }
        // Grow in place (Adam, 11/22: "make it do it in the same spot, not jump
        // to its old spot"), anchored on the size button (Adam, 11/22 later:
        // "whenever it grows or shrinks, it could let that icon be the anchor
        // point"): the window keeps its size but opens with its collapse
        // button exactly where the mini player's expand button was. Since
        // 12/3 both sit at the top left (WindowPair), so it grows right and
        // down from under the pointer, and the shrink comes back up and left
        // into the same spot (windowShouldClose). Clicking the button again
        // and again never moves it.
        if let r = home ?? source, !wasOpen {
            w.setFrameOrigin(Self.origin(topLeft: NSPoint(x: r.minX + Self.anchorShift.x,
                                                          y: r.maxY + Self.anchorShift.y),
                                         size: w.frame.size, near: r))
        } else if !placed {
            w.center()
        }
        // a saved frame from the drifting build may be too small for the deck
        if !wasOpen { w.setFrame(fitted(w.frame, in: w), display: false) }
        generation += 1
        if !quietly { NSApp.activate(ignoringOtherApps: true) }   // so sliders and the scrubber take clicks
        if let src = source, !wasOpen, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            grow(w, from: src)
        } else {
            w.alphaValue = 1
            if quietly { w.orderFrontRegardless() } else { w.makeKeyAndOrderFront(nil) }
        }
        if !wasOpen { memory.remember(folded(w.frame)) }   // opened where it was asked to
        if demoScene == nil { UserDefaults.standard.set(true, forKey: Self.openKey) }
        PlayerVisibility.lastWasFull = true
        ClaudeWatch.shared.refreshIfStale()
        onChange()
    }

    /// The red button's meaning: put the player away until the next reply.
    func close() { requestClose() }

    // performClose's meaning without its button: with the close button hidden,
    // whether it refuses depends on the macOS version.
    private func requestClose() {
        guard let w = window, w.isVisible, windowShouldClose(w) else { return }
        w.close()
    }

    /// The inward arrows: back to the mini player, which always comes up.
    func collapseToMini() {
        guard isOpen else { return }
        MiniHUDController.shared.openByHand()
        PlayerVisibility.lastWasFull = false
        collapsing = true
        requestClose()
        collapsing = false
    }

    /// "Hide until the next reply" with the deck open: a quick fade instead
    /// of the shrink, since there is no mini player to shrink into.
    func fadeAndClose() {
        guard let w = window, w.isVisible else { return }
        generation += 1
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            w.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.requestClose()   // windowShouldClose: the mini player won't show, so it just closes
            w.alphaValue = 1
        })
    }
    // demo "tiny": squeeze the window in code (as the old drawer drift did),
    // then reopen and toggle the drawer; deck.log shows each frame
    func demoTiny() {
        guard let w = window else { return }
        let log = { (what: String) in dlog("demo tiny \(what): \(NSStringFromRect(w.frame)) min \(NSStringFromSize(w.contentMinSize))") }
        w.setFrame(NSRect(x: w.frame.minX, y: w.frame.maxY - 320, width: 345, height: 320), display: true)
        log("squeezed")
        close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.open(); log("reopened")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self?.drawerHeight = 150; self?.drawerOpen = true; log("drawer open")
                self?.drawerHeight = 190   // measured again while open
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self?.drawerOpen = false; log("drawer closed")
                }
            }
        }
    }
    func demoNudge(dx: CGFloat) {
        guard let w = window else { return }
        w.setFrameOrigin(NSPoint(x: w.frame.minX + dx, y: w.frame.minY))
    }

    /// The deck's top-left corner minus the mini player's card's, so the
    /// collapse button lands on the expand button (12/3, both at the top left
    /// in WindowPair): the mini's expand sits 43pt in and 19pt down from its
    /// card's corner (16pt padding, less 4, plus the 16pt hide button, 7pt
    /// spacing and half its own 16pt frame; 11pt plus 8), the deck's collapse
    /// 43 and 22 (14pt padding, less 4, plus 20, 3 and half of 20; 12pt plus
    /// half of 20). Checked with demo scene "sizes", which logs both frames.
    static let anchorShift = NSPoint(x: 0, y: 3)

    /// Bottom-left origin for a frame of `size` whose top-left corner sits at
    /// `p`, clamped onto the visible part of the screen `near` is on.
    static func origin(topLeft p: NSPoint, size: NSSize, near: NSRect) -> NSPoint {
        origin(topCentre: NSPoint(x: p.x + size.width / 2, y: p.y), size: size, near: near)
    }

    /// Bottom-left origin for a frame of `size` whose top-centre sits at `p`,
    /// clamped onto the visible part of the screen `near` is on.

    static func origin(topCentre p: NSPoint, size: NSSize, near: NSRect) -> NSPoint {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(p) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(near) }) ?? NSScreen.main
        var x = p.x - size.width / 2, y = p.y - size.height
        if let vf = screen?.visibleFrame {
            x = min(max(vf.minX + 6, x), vf.maxX - size.width - 6)
            y = max(vf.minY + 6, min(y, vf.maxY - size.height))
        }
        return NSPoint(x: x, y: y)
    }

    // The grow (Adam, 2026-11-22: "make the miniplayer smoothly grow into the
    // full-size player"). A plain card the colour of the deck starts on the
    // mini player's card and grows to the window's frame while the mini player
    // fades out under it; then the real window fades in on top and the card
    // goes. The card is drawn, not a snapshot: a panel can't be
    // captured cheaply from inside the app, and laying the real deck out at every
    // in-between size would squash it below its 340pt minimum. Reduce Motion
    // skips it (open() shows the window directly).
    private var morph: NSPanel?
    private static let morphPad: CGFloat = 40   // room for the card's shadow inside its panel

    // The card, on screen at `rect` (card coordinates), invisible until faded in.
    private func makeMorph(at rect: NSRect) -> NSPanel {
        morph?.orderOut(nil)
        let pad = Self.morphPad
        let p = NSPanel(contentRect: rect.insetBy(dx: -pad, dy: -pad),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = .statusBar   // above the mini player, which it grows out of
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let h = NSHostingView(rootView: MorphCard(pad: pad))
        h.sizingOptions = []   // the animation sets the size, not the view
        p.contentView = h
        p.setFrame(rect.insetBy(dx: -pad, dy: -pad), display: true)
        p.alphaValue = 0
        p.orderFrontRegardless()
        morph = p
        return p
    }

    private func grow(_ w: NSWindow, from src: NSRect) {
        let pad = Self.morphPad
        let end = w.frame
        // never fly across displays (a window can't straddle two when each has
        // its own Spaces): start from a mini-player-sized card at the spot
        var src = src
        let scr = { (r: NSRect) in NSScreen.screens.first { $0.frame.contains(NSPoint(x: r.midX, y: r.maxY - 1)) } }
        if let a = scr(src), let b = scr(end), a != b {
            src = NSRect(x: end.minX - Self.anchorShift.x, y: end.maxY - Self.anchorShift.y - 60, width: 264, height: 60)
        }
        let p = makeMorph(at: src)
        w.alphaValue = 0
        w.makeKeyAndOrderFront(nil)
        // the card dissolves in over the mini player's last moment on screen
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.1
            p.animator().alphaValue = 1
        }
        // A gentle ease-in-out so the growth fills the whole time; a steep
        // ease-out did nearly all of it in the first tenth of a second and then
        // sat as a blank card (recorded 11/22).
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.32
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0.2, 1)
            p.animator().setFrame(end.insetBy(dx: -pad, dy: -pad), display: true)
        }, completionHandler: { [weak self] in
            p.orderOut(nil)
            if self?.morph === p { self?.morph = nil }
        })
        // The hand-off starts in the curve's last few points of travel, so the
        // blank card never sits still (it held for ~0.13 s when this waited for
        // the end, recorded 11/22). The window goes fully opaque UNDER the card,
        // then the card fades off it: fading both at once left both
        // half-transparent and the desktop showed through the player.
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.generation == gen, w.isVisible else { p.alphaValue = 0; return }
            w.alphaValue = 1
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                p.animator().alphaValue = 0
            }
        }
    }

    // The shrink, the grow run backwards: the card covers the window, shrinks
    // onto the mini player's card, and the mini player fades in on top of it.
    // The mini player moves to the window's spot first (same top-centre
    // anchor as the grow), so nothing jumps. Every close arrives here: the
    // inward arrows (collapsing) shrink into the mini player; the red button,
    // the icon and "Hide until the next reply" put the player away. Until
    // 11/22 evening both shrank, but only into a mini player that "would be
    // up", so with nothing playing the arrows made everything vanish (Adam).
    private var closingForReal = false
    private var collapsing = false

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closingForReal { return true }
        let f = sender.frame
        let card = MiniHUDController.shared.moveCard(topLeft: NSPoint(x: f.minX - Self.anchorShift.x,
                                                                       y: f.maxY - Self.anchorShift.y), near: f)
        guard collapsing else {
            MiniHUDController.shared.dismiss()   // nothing pops up as the deck goes
            return true
        }
        guard let target = card,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return true }
        shrinkThenClose(sender, to: target)
        return false
    }

    private func shrinkThenClose(_ w: NSWindow, to target: NSRect) {
        generation += 1
        let pad = Self.morphPad
        let p = makeMorph(at: w.frame)
        // the card covers the window first, so the window can go without a flash
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.08
            p.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            w.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0.2, 1)
                p.animator().setFrame(target.insetBy(dx: -pad, dy: -pad), display: true)
            }
            // The mini player starts fading in on top while the card is in its
            // last few points of travel; waiting for the end left a blank card
            // sitting there for ~0.2 s, and 0.2 s in still left ~0.1 s (both
            // recorded 11/22). Then the card lifts.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self else { return }
                self.closingForReal = true
                w.close()
                self.closingForReal = false
                w.alphaValue = 1
                self.onChange()   // the mini player comes up, above the card
                // weak here too: a nested [weak self] alone is not enough once
                // the guard above has made self strong in this scope
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = 0.12
                        p.animator().alphaValue = 0
                    }, completionHandler: { [weak self] in
                        p.orderOut(nil)
                        if self?.morph === p { self?.morph = nil }
                    })
                }
            }
        })
    }

    func windowDidEndLiveResize(_ notification: Notification) { userPlaced() }

    func windowWillClose(_ notification: Notification) {
        generation += 1
        // close with the drawer folded, so the window comes back at its own size
        if drawerOpen { drawerOpen = false }   // didSet folds it, by what it added
        if demoScene == nil { UserDefaults.standard.set(false, forKey: Self.openKey) }
        ClaudeWatch.shared.freshSeen()
        // isVisible is still true inside willClose; ask once it has gone
        DispatchQueue.main.async { [weak self] in self?.onChange() }
    }

    /// Open at launch if it was open when the app last quit.
    func restoreIfWasOpen() {
        if UserDefaults.standard.bool(forKey: Self.openKey) { open(quietly: true) }
    }

}

// MARK: - iCloud (step 2 of the rethink, Adam 12/5: "simple and rocksolid")
//
// Every reply this Mac holds goes into the user's own private iCloud, so the
// iPhone, the iPad and the other Mac have the one feed with no Tailscale and
// no address to type: the same Apple ID is the whole setup.
//
// Two zones, so a phone can take the text of every reply at once (tiny, the
// feed stays readable with no signal) and fetch audio only for the replies it
// wants (the newest dozen by itself, Adam 12/5, the rest on a tap):
//   Replies: one "Reply" record per reply, named by its id: who, when, the
//            text, the markdown and word timings for the read-along, heard.
//   Audio:   one "Audio" record per reply, the same name, its m4a as an asset.
//   Heard:   one "Heard" record per reply heard or un-heard on another device
//            (the iPad), with when and by whom; the Mac takes the newest
//            (step 2b, Adam 12/5: "go on 1"). The Mac's own heard rides on the
//            Reply record, with heardAt.
//
// Apple's CKSyncEngine does the sending: it batches, retries, waits out a dead
// network and survives a relaunch (its state is kept in Application Support).
// This class only says what changed: it watches the deck's list and diffs it
// with what it last sent (`sent`, kept beside the engine's state), so every
// path that adds, marks or removes a reply is covered without touching them.
//
// Only a build signed with the team's iCloud profile has the entitlement; any
// other build (a user's own source build, the tests) never touches CloudKit,
// which would crash without it.

final class CloudSync: CKSyncEngineDelegate, @unchecked Sendable {
    static let shared = CloudSync()
    static let containerID = "iCloud.com.adamraabe.SpeakySpeak"
    static let replies = CKRecordZone.ID(zoneName: "Replies")
    static let audio = CKRecordZone.ID(zoneName: "Audio")
    static let heard = CKRecordZone.ID(zoneName: "Heard")
    // the same Wi-Fi link's key (LanSecret, 12/6): one "Link" record per Mac,
    // named by its link id, the key in an encrypted field, for this user's
    // own iPhone and iPad to sign their requests with
    static let link = CKRecordZone.ID(zoneName: "Link")
    static var zones: [CKRecordZone] { [replies, audio, heard, link].map { CKRecordZone(zoneID: $0) } }
    private var linkSecret: LanSecret?

    private var engine: CKSyncEngine?
    // when each reply's heard last changed here (the Reply record's heardAt),
    // to weigh a Heard record from another device against
    private var heardAt: [String: Date] = [:]
    // heard as the deck last showed it, to tell a change made here from one
    // still on its way to iCloud (stamping on every pass while a save was
    // pending made a later mark from the iPad look older)
    private var lastHeard: [String: Bool] = [:]
    private var timer: Timer?
    private var syncing = false
    // the server's last copy of each record we sent: a save must carry its
    // change tag, or iCloud refuses it as a conflict (serverRecordChanged)
    private var known: [CKRecord.ID: CKRecord] = [:]
    private var bag = Set<AnyCancellable>()
    private let dir: URL
    // what iCloud holds for us: reply id -> heard
    private var sent: [String: Bool] = [:]
    private var latest: [String: SpeechItem] = [:]
    private let lock = NSLock()
    private(set) var lastSent: Date?
    private(set) var problem: String?

    private init() {
        dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeakySpeak/iCloud", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static var entitled: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let v = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
        return (v as? [String])?.contains(containerID) == true
    }

    func start(_ deck: Deck) {
        guard engine == nil, demoScene == nil, Self.entitled,
              speechRoot == "/tmp/claude-speech" else {   // never from a test or filming copy
            dlog("iCloud: off (\(Self.entitled ? "not the live deck" : "this build has no iCloud entitlement"))")
            return
        }
        if let d = try? Data(contentsOf: dir.appendingPathComponent("sent.json")),
           let m = try? JSONDecoder().decode([String: Bool].self, from: d) { sent = m }
        if let d = try? Data(contentsOf: dir.appendingPathComponent("heardAt.json")),
           let m = try? JSONDecoder().decode([String: Date].self, from: d) { heardAt = m }
        var state: CKSyncEngine.State.Serialization?
        if let d = try? Data(contentsOf: dir.appendingPathComponent("engine.json")) {
            state = try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: d)
        }
        let db = CKContainer(identifier: Self.containerID).privateCloudDatabase
        // Sends and fetches are ours to start (sync()): left to itself the engine
        // would fetch every zone, and the Audio zone would bring this Mac's own
        // audio back down. The Mac fetches only the Heard zone.
        var config = CKSyncEngine.Configuration(database: db, stateSerialization: state, delegate: self)
        config.automaticallySync = false
        let e = CKSyncEngine(config)
        engine = e
        e.state.add(pendingDatabaseChanges: Self.zones.map { .saveZone($0) })
        // the link key goes up (again) on every launch: cheap, and a new key
        // after the file was deleted reaches the devices at once
        if let s = LanSecret.loadOrMake() {
            linkSecret = s
            e.state.add(pendingRecordZoneChanges: [.saveRecord(CKRecord.ID(recordName: s.id, zoneID: Self.link))])
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.sync() }
        NSApp.registerForRemoteNotifications()   // a push: another device marked something
        sync()
        dlog("iCloud: on, \(sent.count) replies already there")
        // a second after the list settles, send the difference
        deck.$items
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] list in self?.diff(list) }
            .store(in: &bag)
    }

    private func save() {
        let (m, h) = lock.withLock { (sent, heardAt) }
        if let d = try? JSONEncoder().encode(m) { try? d.write(to: dir.appendingPathComponent("sent.json"), options: .atomic) }
        if let d = try? JSONEncoder().encode(h) { try? d.write(to: dir.appendingPathComponent("heardAt.json"), options: .atomic) }
    }

    /// Send what is waiting, then take the Heard zone's news. Overlapping
    /// calls (a push during the timer's round) fold into the running one.
    func sync() {
        guard let e = engine else { return }
        let busy = lock.withLock { () -> Bool in if syncing { return true }; syncing = true; return false }
        if busy { return }
        Task {
            do { try await e.sendChanges() } catch { dlog("iCloud: send failed, \(error.localizedDescription)") }
            do { try await e.fetchChanges(.init(scope: .zoneIDs([Self.heard]))) }
            catch { dlog("iCloud: fetch failed, \(error.localizedDescription)") }
            lock.withLock { syncing = false }
        }
    }

    private func diff(_ list: [SpeechItem]) {
        guard let e = engine else { return }
        var now: [String: SpeechItem] = [:]
        for it in list { now[it.id] = it }
        let had = lock.withLock { latest = now; return sent }
        var changes: [CKSyncEngine.PendingRecordZoneChange] = []
        for (id, it) in now {
            let heard = it.state == .done
            lock.withLock {
                switch lastHeard[id] {
                case nil: if heardAt[id] == nil { heardAt[id] = it.created }
                case .some(let was) where was != heard: heardAt[id] = Date()
                default: break
                }
                lastHeard[id] = heard
            }
            if had[id] == nil {
                changes.append(.saveRecord(CKRecord.ID(recordName: id, zoneID: Self.replies)))
                changes.append(.saveRecord(CKRecord.ID(recordName: id, zoneID: Self.audio)))
            } else if had[id] != heard {
                changes.append(.saveRecord(CKRecord.ID(recordName: id, zoneID: Self.replies)))
            }
        }
        for id in had.keys where now[id] == nil {
            changes.append(.deleteRecord(CKRecord.ID(recordName: id, zoneID: Self.replies)))
            changes.append(.deleteRecord(CKRecord.ID(recordName: id, zoneID: Self.audio)))
            changes.append(.deleteRecord(CKRecord.ID(recordName: id, zoneID: Self.heard)))
            lock.withLock { heardAt[id] = nil }
        }
        guard !changes.isEmpty else { return }
        e.state.add(pendingRecordZoneChanges: changes)
        sync()
    }

    // Heard or not heard on another device: the newest word wins.
    private func applyHeard(_ records: [CKRecord]) {
        let me = Host.current().localizedName ?? "Mac"
        var todo: [(String, Bool)] = []
        lock.withLock {
            for r in records where r.recordType == "Heard" {
                let id = r.recordID.recordName
                guard (r["by"] as? String) != me, let at = r["at"] as? Date else { continue }
                guard at > (heardAt[id] ?? .distantPast) else {
                    dlog("iCloud: \(id) mark from \(r["by"] as? String ?? "?") is older than ours, kept ours")
                    continue
                }
                heardAt[id] = at
                let h = (r["heard"] as? Int ?? 0) == 1
                lastHeard[id] = h   // the deck's change that follows is this mark, not a new one
                todo.append((id, h))
            }
        }
        guard !todo.isEmpty else { return }
        DispatchQueue.main.async {
            let deck = Deck.shared
            for (id, heard) in todo {
                guard let it = deck.items.first(where: { $0.id == id }) else { continue }
                if heard, it.state != .done { deck.markHeard(it); dlog("iCloud: \(id) heard on another device") }
                if !heard, it.state == .done { deck.markUnheard(it); dlog("iCloud: \(id) not heard, from another device") }
            }
        }
        save()
    }

    // the record for one pending change, from the deck's list as it is now
    private func record(for id: CKRecord.ID) -> CKRecord? {
        if id.zoneID == Self.link {
            guard let s = linkSecret, s.id == id.recordName else { return nil }
            let r = lock.withLock { known[id] } ?? CKRecord(recordType: "Link", recordID: id)
            r["name"] = Host.current().localizedName ?? "Mac"
            r.encryptedValues["key"] = s.hex
            return r
        }
        let it = lock.withLock { latest[id.recordName] }
        guard let it else { return nil }
        if id.zoneID == Self.audio {
            guard FileManager.default.fileExists(atPath: it.audioURL.path) else { return nil }
            let r = lock.withLock { known[id] } ?? CKRecord(recordType: "Audio", recordID: id)
            r["audio"] = CKAsset(fileURL: it.audioURL)
            return r
        }
        let r = lock.withLock { known[id] } ?? CKRecord(recordType: "Reply", recordID: id)
        r["session"] = it.sessionId
        r["title"] = it.title
        r["project"] = it.project
        r["preview"] = it.preview
        r["text"] = it.text
        r["created"] = it.created
        r["heard"] = it.state == .done ? 1 : 0
        r["heardAt"] = lock.withLock { heardAt[it.id] } ?? it.created
        r["mac"] = Host.current().localizedName ?? "Mac"
        if let l = it.link { r["link"] = l }
        // the read-along (markdown and the voice's word timings), from the manifest
        let man = queueDir.appendingPathComponent(it.id + ".json")
        if let d = try? Data(contentsOf: man), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let md = o["md"] as? String { r["md"] = md }
            if let w = o["words"], let wd = try? JSONSerialization.data(withJSONObject: w) {
                r["words"] = String(data: wd, encoding: .utf8)
            }
            if let dur = o["duration"] as? Double { r["duration"] = dur }
        }
        return r
    }

    // MARK: CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let u):
            if let d = try? JSONEncoder().encode(u.stateSerialization) {
                try? d.write(to: dir.appendingPathComponent("engine.json"), options: .atomic)
            }
        case .accountChange(let c):
            dlog("iCloud: account changed (\(c.changeType))")
            if case .signOut = c.changeType { lock.withLock { sent = [:] }; save() }
        case .sentRecordZoneChanges(let s):
            lock.withLock {
                for r in s.savedRecords where r.recordID.zoneID == Self.replies {
                    sent[r.recordID.recordName] = (r["heard"] as? Int ?? 0) == 1
                }
                for id in s.deletedRecordIDs where id.zoneID == Self.replies { sent[id.recordName] = nil }
                for r in s.savedRecords { known[r.recordID] = r }
                for id in s.deletedRecordIDs { known[id] = nil }
            }
            var retry: [CKSyncEngine.PendingRecordZoneChange] = []
            var zones = false
            for f in s.failedRecordSaves {
                switch f.error.code {
                case .serverRecordChanged:
                    // ours wins (we hold the reply), on top of the server's copy
                    if let server = f.error.serverRecord { lock.withLock { known[server.recordID] = server } }
                    retry.append(.saveRecord(f.record.recordID))
                case .zoneNotFound:
                    zones = true; retry.append(.saveRecord(f.record.recordID))
                case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
                     .notAuthenticated, .operationCancelled, .requestRateLimited:
                    break   // the engine tries these again by itself
                default:
                    problem = "\(f.error.code)"
                    dlog("iCloud: \(f.record.recordID.recordName) not saved: \(f.error)")
                }
            }
            for f in s.failedRecordDeletes where f.value.code == .zoneNotFound || f.value.code == .unknownItem {
                syncEngine.state.remove(pendingRecordZoneChanges: [.deleteRecord(f.key)])   // nothing there to delete
            }
            if zones {
                syncEngine.state.add(pendingDatabaseChanges: Self.zones.map { .saveZone($0) })
            }
            if !retry.isEmpty { syncEngine.state.add(pendingRecordZoneChanges: retry) }
            if !s.savedRecords.isEmpty || !s.deletedRecordIDs.isEmpty {
                lastSent = Date()
                dlog("iCloud: sent \(s.savedRecords.count) saved, \(s.deletedRecordIDs.count) deleted")
            }
            save()
        case .fetchedRecordZoneChanges(let f):
            if !f.modifications.isEmpty { dlog("iCloud: fetched \(f.modifications.count) heard mark(s)") }
            applyHeard(f.modifications.map(\.record))
        case .fetchedDatabaseChanges:
            break
        default:
            break
        }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { [weak self] id in
            guard let self, let r = self.record(for: id) else {
                // the reply is gone before it went: nothing to send
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
                return nil
            }
            return r
        }
    }
}

// MARK: - App shell (accessory app, menu-bar deck)
//
// The app lives behind a menu-bar icon: left-click opens or closes the full
// deck (a window, see PopOutController), right-click (or ctrl-click) shows a
// small Mute / Settings / Quit menu. The
// icon itself reflects state: the Sy, orange with bars moving over it while
// speaking, crossed out when silenced, with an orange dot when replies wait
// behind a silenced mark (statusImage).

final class AppDelegate: NSObject, NSApplicationDelegate {
    // iCloud's push: another device marked a reply heard or not (CloudSync)
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        CloudSync.shared.sync()
    }

    private var statusItem: NSStatusItem!
    private var pulseTimer: Timer?
    private var pulsePhase: CGFloat = 0
    private var bag = Set<AnyCancellable>()
    private lazy var syGlyph = makeSyGlyph()
    private var appearanceWatch: NSKeyValueObservation?
    private var drawnAppearance: NSAppearance.Name?
    private var appearanceCheck: DispatchWorkItem?
    private func scheduleAppearanceCheck() {
        appearanceCheck?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let button = self.statusItem?.button,
                  button.effectiveAppearance.name != self.drawnAppearance else { return }
            self.refreshStatus()
        }
        appearanceCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }
    private var quietHotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if demoScene == nil { MicWatch.shared.start() }
        if demoScene != nil, ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_DARK"] == "1" {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        } else if demoScene != nil, ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_DARK"] == "0" {
            NSApp.appearance = NSAppearance(named: .aqua)   // light, whatever the Mac is set to
        }
        // ⌘Z / ⇧⌘Z undo and redo the deck's removals (Deck.removeByHand). An
        // accessory app has no Edit menu to carry them, so a key monitor does;
        // a text field that has the keyboard keeps its own undo.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
            // Space, ← →, ↑ ↓ in the players (Adam, 12/5): play and pause, a
            // sentence back or on, the next or the last reply. Never in Settings
            // or while a text field has the keyboard.
            // the Tape's own keys, in the full deck while it shows (12/6)
            if TapeHub.on, let w = e.window, w === PopOutController.shared.window,
               !(w.firstResponder is NSText), TapeHub.shared.key(e) { return nil }
            if mods.isEmpty, let w = e.window, !(w.windowController is SettingsWindowController),
               !(w.firstResponder is NSText) {
                let d = Deck.shared
                switch e.keyCode {
                case 49: d.togglePlay(); return nil        // space
                case 124: d.stepSentence(1); return nil    // →
                case 123: d.stepSentence(-1); return nil   // ←
                case 126: d.stepRow(-1); return nil        // ↑ the row above
                case 125: d.stepRow(1); return nil         // ↓ the row below
                default: break
                }
            }
            // no main menu, so nothing else answers ⌘W
            if e.charactersIgnoringModifiers?.lowercased() == "w", mods == .command, let w = e.window {
                if w === PopOutController.shared.window { PopOutController.shared.close(); return nil }
                if w.styleMask.contains(.closable) { w.performClose(nil); return nil }
                return e
            }
            guard e.charactersIgnoringModifiers?.lowercased() == "z",
                  mods == .command || mods == [.command, .shift],
                  !(e.window?.firstResponder is NSText) else { return e }
            let d = Deck.shared
            if mods.contains(.shift) {
                guard d.undoer.canRedo else { return e }
                d.redo()
            } else {
                guard d.undoer.canUndo else { NSSound.beep(); return nil }
                d.undo()
            }
            return nil
        }
        // Opened by the user after a Quit: replies speak again (quitForGood)
        if demoScene == nil, FileManager.default.fileExists(atPath: speakQuitURL.path) {
            try? FileManager.default.removeItem(at: speakQuitURL)
            dlog("opened after a quit: replies speak again")
        }

        NotificationCenter.default.addObserver(
            forName: .speakyHUDPreview, object: nil, queue: .main) { [weak self] _ in
            self?.updateHUD()
        }
        NotificationCenter.default.addObserver(
            forName: .speakyOpenDeck, object: nil, queue: .main) { [weak self] _ in
            self?.openDeck()
        }
        // the expand button on the mini player
        NotificationCenter.default.addObserver(
            forName: .speakyPopOut, object: nil, queue: .main) { [weak self] _ in
            self?.openDeck()
        }
        PopOutController.shared.onChange = { [weak self] in self?.updateHUD() }
        // the icon is no longer a template, so nothing re-tints it for us
        DistributedNotificationCenter.default.addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main) { [weak self] _ in self?.refreshStatus() }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // The count sits BEFORE the icon, which is not a style choice.
            // A variable-length status item keeps its RIGHT edge fixed and
            // grows leftward (measured 2026-08-23: right edge 1626.0 with a
            // badge and without one; only the left edge moved, by 24pt). With
            // the icon on the left it therefore slid 24pt sideways every time
            // the badge cleared or went 9 to 10, which left an open popover's
            // arrow pointing at bare menu bar and moved the click target under
            // Adam's cursor. On the right, the icon holds still (within 2pt of
            // padding) and the count grows away from it into empty space.
            button.imagePosition = .imageRight
            button.font = .systemFont(ofSize: 11, weight: .semibold)
            button.target = self
            button.action = #selector(statusClicked(_:))
            // The icon is tinted by hand against the button's effective
            // appearance (statusImage), and that appearance is not final at
            // launch: the first refreshStatus() runs before the menu bar has
            // told the button how dark it is, so over a dark wallpaper the
            // mark came out black on black and stayed that way until the next
            // queue event redrew it. The Air sat like that for 20 minutes on
            // 2026-09-12 (relaunched into an empty queue; one forced redraw
            // fixed it). Theme toggles fire the distributed notification
            // above, but a wallpaper-driven menu bar does not, so watch the
            // property itself: it changes when the item lands in the bar, when
            // the wallpaper's tone changes, and on theme toggles.
            // Never act on the change itself, only on what is true a moment
            // later. AppKit renders a status item's replicant snapshot by
            // calling setAppearance: on the button, drawing, and setting it
            // back, and every setImage schedules such a snapshot. Acting on
            // each KVO fire therefore fed itself (1.2.13: ~95% CPU while
            // idle on both Macs, found 2026-09-12; 1.2.16's "only if the
            // name differs" guard did not hold because during the flip the
            // name really does differ, sample(1) showed the exact chain).
            // A coalesced check 0.4s later reads the settled appearance: a
            // transient flip has been undone by then and nothing happens; a
            // real change (the launch settle, a wallpaper that darkens the
            // bar, a theme toggle) still differs and triggers one redraw.
            appearanceWatch = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                self?.scheduleAppearanceCheck()
            }
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "SpeakySpeak"
        }

        Deck.shared.start()
        refreshStatus()
        if demoScene == nil { Updater.shared.start() }
        if (demoScene == nil || demoChin) && SettingsStore.shared.claudeChin { ClaudeWatch.shared.setEnabled(true) }
        // the mini player's strip comes and goes with the setting: resize the panel to fit
        SettingsStore.shared.$claudeChin.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in DispatchQueue.main.async { MiniHUDController.shared.refit() } }
            .store(in: &bag)
        // the Claude dot on the mark: repaint when it appears, clears or is seen
        let watch = ClaudeWatch.shared
        watch.$flag.removeDuplicates().map { _ in () }
            .merge(with: watch.$attention.removeDuplicates().map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refreshStatus() }
            .store(in: &bag)

        // Rebuild the icon only on discrete state changes, never on every
        // progress or level tick.
        let deck = Deck.shared
        Publishers.Merge4(
            deck.$isPlaying.removeDuplicates().map { _ in () },
            deck.$muted.removeDuplicates().map { _ in () },
            deck.$enabled.removeDuplicates().map { _ in () },
            deck.$items.map { $0.lazy.filter { $0.state == .queued }.count }
                .removeDuplicates().map { _ in () }
        )
        // a session mute changes the badge count without touching items
        .merge(with: deck.$mutedSessions.removeDuplicates().map { _ in () })
        // handing playback to the iPhone slashes the mark and says so
        .merge(with: deck.$onPhone.removeDuplicates().map { _ in () })
        // currentID: a skip while already playing changes the reply without
        // toggling isPlaying — Now Playing needs the new title/duration
        .merge(with: deck.$currentID.removeDuplicates().map { _ in () })
        // the chime gap ending without a next reply lets the mini player go
        .merge(with: deck.$advancePending.removeDuplicates().map { _ in () })
        // a reply waiting for the microphone says so in the tooltip
        .merge(with: deck.$micWaiting.removeDuplicates().map { _ in () })
        .merge(with: deck.$micHolders.removeDuplicates().map { _ in () })
        .merge(with: deck.$micWaitShown.removeDuplicates().map { _ in () })
        // …and the ↑ update hint the moment the daily check finds one
        .merge(with: Updater.shared.$availableVersion.removeDuplicates().map { _ in () })
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.refreshStatus()
            self?.updateHUD()
            NowPlayingBridge.shared.update()
        }
        .store(in: &bag)

        // Switching the menu-bar icon style (Sy mark ↔ speaker) repaints it.

        // A new "Mini player comes up" choice (Settings or the menu) shows
        // or hides it now, and counts as bringing a hidden one back.
        SettingsStore.shared.$hudVisibility
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MiniHUDController.shared.undismiss(); self?.updateHUD() }
            .store(in: &bag)

        // A demo instance runs beside the live deck: it must not steal the
        // global hotkey, the Now Playing seat, or the peer-gate port.
        if demoScene == nil {
            registerQuietHotKey()
            NowPlayingBridge.shared.setup()
            PeerGate.shared.start()
            // same Wi-Fi only where iCloud can hand the key to the user's devices
            PhoneLink.shared.start(local: CloudSync.entitled ? LanSecret.loadOrMake() : nil)
            PopOutController.shared.restoreIfWasOpen()
            CloudSync.shared.start(deck)
        } else if ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_LAN"] == "1" {
            // a demo copy with the same Wi-Fi listener only (its own key under
            // its speech root, no Tailscale, no iCloud), to test the iPhone
            // app's finding it in the simulator without touching the live deck
            PhoneLink.shared.start(tailscale: false, local: LanSecret.loadOrMake())
        }
        _ = TapeHub.shared   // the Tape follows the deck from the start (and runs its test steps)
        updateHUD()
        PlacementMemory.startWatching()   // a display that sleeps and wakes gets its players back
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MiniHUDController.shared.settle() }

        if demoScene != nil, let m = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_MODE"].flatMap(HUDVisibility.init) {
            SettingsStore.shared.hudVisibility = m   // in memory only: demo instances don't write it
            updateHUD()
        }
        // Demo scenes stage the window to capture: "deck" opens the full deck;
        // "hud" leaves the mini player up on its own.
        if let m = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_MIC"], demoScene != nil { deck.demoMicWait(m) }
        // SPEAKYSPEAK_DEMO_PERF=<seconds>: scroll the biggest scroll view in the full
        // deck up and down by itself and print how evenly the main thread kept up
        // (12/5, Adam: "test the frame rate"), then quit
        if demoScene != nil, let secs = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_PERF"].flatMap(Double.init) {
            let wait = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_PERF_DELAY"].flatMap(Double.init) ?? 5
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { PerfProbe.run(seconds: secs) }
        }
        if demoScene == "deck" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let po = PopOutController.shared
                po.open()
                // SPEAKYSPEAK_DEMO_SIZE=400x560: the window's size, for the site's figures
                let wh = (ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_SIZE"] ?? "")
                    .split(separator: "x").compactMap { Double($0) }
                if wh.count == 2, let w = po.window {
                    w.setContentSize(NSSize(width: wh[0], height: wh[1]))
                }
                // SPEAKYSPEAK_DEMO_SIZE2=1000x680: the window resized to this 3 s later,
                // to see one column turn into two (and back) with no mouse (12/6)
                let wh2 = (ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_SIZE2"] ?? "")
                    .split(separator: "x").compactMap { Double($0) }
                if wh2.count == 2 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        po.window?.setContentSize(NSSize(width: wh2[0], height: wh2[1]))
                    }
                }
            }
            // SPEAKYSPEAK_DEMO_CLICK=x,y@seconds: one click at that point of the deck
            // (points from its top left), sent to the window, not the pointer: to
            // click a halo's shelf with no mouse (12/6)
            if let spec = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_CLICK"] {
                let parts = spec.split(separator: "@")
                let xy = parts.first.map { $0.split(separator: ",").compactMap { Double($0) } } ?? []
                let secs = parts.count > 1 ? Double(parts[1]) ?? 4 : 4
                if xy.count == 2 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
                        guard let w = PopOutController.shared.window else { return }
                        let at = NSPoint(x: xy[0], y: w.frame.height - xy[1])
                        dlog("demo click at \(xy[0]),\(xy[1])")
                        for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            if let e = NSEvent.mouseEvent(with: t, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                                          clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1) { NSApp.sendEvent(e) }
                        }
                    }
                }
            }
            // SPEAKYSPEAK_DEMO_MENU=1: a click on the header's ⋯, so a still shows the menu
            if ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_MENU"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    guard let w = PopOutController.shared.window else { return }
                    let at = NSPoint(x: w.frame.width - 26, y: w.frame.height - 22)
                    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let e = NSEvent.mouseEvent(with: t, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                                      clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1) { NSApp.sendEvent(e) }
                    }
                }
            }
        }
        if demoScene == "settings" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                SettingsWindowController.shared.show()
            }
        }
        if demoScene == "grow" || demoScene == "roundtrip" {   // the mini player, then the grow into the full deck
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                NotificationCenter.default.post(name: .speakyPopOut,
                                                object: MiniHUDController.shared.frameValue)
            }
        }
        if demoScene == "sizes" {   // expand and collapse twice: the size button should never move
            let po = PopOutController.shared
            for t in [2.0, 6.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    NotificationCenter.default.post(name: .speakyPopOut, object: MiniHUDController.shared.frameValue)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + t + 2.0) { po.collapseToMini() }
            }
            for t in [1.5, 3.5, 5.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    dlog("demo sizes mini card \(NSStringFromRect(MiniHUDController.shared.frameValue?.rectValue ?? .zero)) deck \(po.isOpen ? NSStringFromRect(po.window?.frame ?? .zero) : "closed")")
                }
            }
        }
        if demoScene == "drawer" {   // the mini's drawer, then the full deck's (needs SPEAKYSPEAK_DEMO_CHIN=1)
            let m = MiniHUDController.shared, po = PopOutController.shared
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { m.drawerOpen = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { m.drawerOpen = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                NotificationCenter.default.post(name: .speakyPopOut, object: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { po.drawerOpen = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7.5) { po.drawerOpen = false }
        }
        if demoScene == "tiny" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { PopOutController.shared.open() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { PopOutController.shared.demoTiny() }
        }
        if demoScene == "otherdisplay" {   // the icon clicked on the display without the mini player
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                let mini = MiniHUDController.shared.frameValue?.rectValue ?? .zero
                guard let other = NSScreen.screens.first(where: {
                    !$0.frame.contains(NSPoint(x: mini.midX, y: mini.midY)) }) else { return }
                self?.openDeck(clickedAt: NSPoint(x: other.frame.midX, y: other.frame.maxY - 12))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { PopOutController.shared.collapseToMini() }
        }
        if demoScene == "roundtrip" {   // …then moved 240pt left and closed: the shrink lands there
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                PopOutController.shared.demoNudge(dx: -240)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { PopOutController.shared.collapseToMini() }
        }
        if demoScene == "popout" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { PopOutController.shared.open() }
            // who would take a click along the header row (in the old title bar)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                guard let w = PopOutController.shared.window, let frame = w.contentView?.superview else { return }
                // 24 pt down: the title row; 42 pt: the strip just above the
                // hairline (48.5 pt), which did not drag until 12/5
                for y in [24.0, 42.0] {
                    for x in stride(from: 20.0, to: w.frame.width, by: 40) {
                        let pt = NSPoint(x: x, y: w.frame.height - y)
                        let hit = frame.hitTest(pt)
                        dlog("demo popout hit y \(Int(y)) x \(Int(x)): \(hit.map { String(describing: type(of: $0)) } ?? "nil")")
                    }
                }
            }
            // drag the header 100pt left and 50pt up with events sent to the window
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                guard let w = PopOutController.shared.window else { return }
                let start = NSPoint(x: w.frame.minX + 200, y: w.frame.maxY - 14)   // screen
                func send(_ t: NSEvent.EventType, _ screen: NSPoint) {
                    let loc = w.convertPoint(fromScreen: screen)
                    if let e = NSEvent.mouseEvent(with: t, location: loc, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                                  clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1) { NSApp.sendEvent(e) }
                }
                // one event per tick, as a real hand sends them
                send(.leftMouseDown, start)
                for i in 1...10 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03 * Double(i)) {
                        send(.leftMouseDragged, NSPoint(x: start.x - CGFloat(i * 10), y: start.y + CGFloat(i * 5)))
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    send(.leftMouseUp, NSPoint(x: start.x - 100, y: start.y + 50))
                }
                // and the header's buttons still take a click: the speed button
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    let rate = Deck.shared.rate
                    let sp = NSPoint(x: w.frame.maxX - 70, y: w.frame.maxY - 26)
                    send(.leftMouseDown, sp)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { send(.leftMouseUp, sp) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        dlog("demo popout speed click: \(rate) -> \(Deck.shared.rate)")
                    }
                }
            }
            for t in [2.5, 6.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    if let w = PopOutController.shared.window { dlog("demo popout frame \(NSStringFromRect(w.frame))") }
                }
            }
        }
        if demoScene == "menu" {   // the menu-bar icon's right-click menu, popped for a screenshot
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let m = self?.buildMenu() else { return }
                for i in m.items {
                    dlog("demo menu: " + (i.isSeparatorItem ? "----" : "\(i.state == .on ? "✓ " : "")\(i.title)\(i.isSectionHeader ? " [header]" : "")\(i.action == nil && !i.isSectionHeader ? " [disabled]" : "")"))
                }
            }
        }
        if demoScene == "hide" {   // every show/hide control in turn (run with SPEAKYSPEAK_DEMO_IDLE=1)
            let at = { (t: Double, f: @escaping () -> Void) in
                DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
            let note = { (what: String) in
                dlog("demo hide \(what): mode \(SettingsStore.shared.hudVisibility.rawValue) mini \(MiniHUDController.shared.isVisible) opened \(MiniHUDController.shared.opened) dismissed \(MiniHUDController.shared.isDismissed) deck \(PopOutController.shared.isOpen) lastFull \(PlayerVisibility.lastWasFull)") }
            // a click on the icon of the display the mini player lives on
            let iconClick = { [weak self] in
                let home = MiniHUDController.shared.homeCardRect(anchor: self?.statusItem?.button) ?? .zero
                let scr = NSScreen.screens.first { $0.frame.contains(NSPoint(x: home.midX, y: home.midY)) } ?? NSScreen.main!
                self?.iconLeftClick(at: NSPoint(x: home.midX, y: scr.frame.maxY - 12))
            }
            // a labelled still of the area after each step (SPEAKYSPEAK_DEMO_SHOTS=dir;x,y,w,h)
            let shots = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_SHOTS"]?.split(separator: ";").map(String.init)
            var n = 0
            let log = { (what: String) in
                note(what)
                guard let sh = shots, sh.count == 2 else { return }
                n += 1
                let name = String(format: "%02d-", n) + what.replacingOccurrences(of: " ", with: "_")
                    .replacingOccurrences(of: ":", with: "").replacingOccurrences(of: ",", with: "")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    p.arguments = ["-x", "-R", sh[1], "\(sh[0])/\(name).png"]
                    try? p.run()
                }
            }
            PlayerVisibility.lastWasFull = false
            at(1.0) { log("start") }
            at(1.5) { iconClick(); log("icon: mini opens") }
            at(3.0) { NotificationCenter.default.post(name: .speakyPopOut, object: MiniHUDController.shared.frameValue); log("expand") }
            at(5.0) { PopOutController.shared.collapseToMini(); log("arrows: back to mini") }
            at(7.5) { log("mini still up, nothing playing") }
            at(8.0) { PlayerVisibility.hideUntilNextReply(); log("X") }
            at(9.5) { iconClick(); log("icon: mini again") }
            at(11.0) { iconClick(); log("icon: mini away") }
            at(12.5) { iconClick(); log("icon: mini") }
            at(13.5) { NotificationCenter.default.post(name: .speakyPopOut, object: MiniHUDController.shared.frameValue); log("expand") }
            at(15.5) { iconClick(); log("icon: deck away") }
            at(17.0) { iconClick(); log("icon: deck back (last size)") }
            at(19.0) { PopOutController.shared.close(); log("red button") }
            at(20.5) { log("end") }
        }
        if demoScene == "undo" {   // remove, clear, delete all, each brought back with ⌘Z (needs SPEAKYSPEAK_SPEECH_ROOT)
            let at = { (t: Double, f: @escaping () -> Void) in
                DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
            let d = Deck.shared
            let dir = ProcessInfo.processInfo.environment["SPEAKYSPEAK_DEMO_SHOTS"]
            var n = 0
            let log = { (what: String) in
                let files = ((try? FileManager.default.contentsOfDirectory(atPath: queueDir.path)) ?? [])
                    .filter { $0.hasSuffix(".json") }.count
                dlog("demo undo \(what): items \(d.items.map { $0.id + ($0.state == .done ? "✓" : "") }.joined(separator: " ")) · json \(files) · hint '\(d.hint)'")
                guard let dir, let w = PopOutController.shared.window else { return }
                n += 1
                let name = String(format: "%02d-", n) + what.replacingOccurrences(of: " ", with: "_")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    p.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", "\(dir)/\(name).png"]
                    try? p.run()
                }
            }
            // ⌘Z the way a keyboard sends it: queued, so the key monitor sees it
            func key(_ shift: Bool, _ letter: String = "z", _ code: UInt16 = 6) {
                guard let w = PopOutController.shared.window else { return }
                w.makeKeyAndOrderFront(nil)
                for t in [NSEvent.EventType.keyDown, .keyUp] {
                    if let e = NSEvent.keyEvent(with: t, location: .zero,
                                                modifierFlags: shift ? [.command, .shift] : [.command],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                context: nil, characters: shift ? letter.uppercased() : letter,
                                                charactersIgnoringModifiers: shift ? letter.uppercased() : letter,
                                                isARepeat: false, keyCode: code) { NSApp.postEvent(e, atStart: false) }
                }
            }
            at(0.8) { PopOutController.shared.open() }
            at(1.2) {   // real files behind the staged replies, so the moves are real
                try? FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
                for it in d.items {
                    FileManager.default.createFile(atPath: it.audioURL.path, contents: Data())
                    FileManager.default.createFile(atPath: queueDir.appendingPathComponent(it.id + ".json").path, contents: Data("{}".utf8))
                    if it.state == .done { FileManager.default.createFile(atPath: queueDir.appendingPathComponent(it.id + ".done").path, contents: nil) }
                }
            }
            at(2.0) { log("start") }
            at(3.0) { d.removeByHand(d.items.filter { $0.id == "d3" }, "Remove Reply"); log("row X on d3") }
            at(4.5) { d.clearDone(byHand: true); log("clear played") }
            at(6.0) { key(false) }
            at(6.4) { log("cmd-z: played back") }   // and only that: d3 stays gone until the next one
            at(7.5) { key(false) }
            at(7.9) { log("cmd-z: d3 back") }
            at(9.0) { key(true) }
            at(9.4) { log("shift-cmd-z: d3 gone again") }
            at(10.5) { d.clearAll(); log("delete all") }
            at(12.0) { key(false) }
            at(12.4) { log("cmd-z: all back") }
            at(13.5) { log("end") }
            at(14.0) { key(false, "w", 13) }
            at(15.0) { dlog("demo undo cmd-w: deck \(PopOutController.shared.isOpen ? "STILL OPEN" : "closed")") }
        }
        if demoScene == "guide" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { GuideWindowController.open() }
        }
    }

    // ⌃⌥⌘Space, registered system-wide via Carbon so it works from any app and
    // needs no Accessibility/Input-Monitoring permission. Skips (stops) whatever
    // is speaking — the "make it quiet now" key, distinct from mute/pause.
    private func registerQuietHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        // We register exactly one hotkey, so any hot-key-pressed event reaching
        // this handler is ours — skip the event-param decode and just act.
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
            DispatchQueue.main.async {
                dlog("quiet hotkey — skip current")
                Deck.shared.quietSkip()
            }
            return noErr
        }, 1, &spec, nil, nil)

        let id = EventHotKeyID(signature: OSType(0x53504B59 /* "SPKY" */), id: 1)
        let mods = UInt32(controlKey | optionKey | cmdKey)
        let status = RegisterEventHotKey(UInt32(kVK_Space), mods, id,
                                         GetApplicationEventTarget(), 0, &quietHotKey)
        dlog(status == noErr ? "quiet hotkey registered (⌃⌥⌘Space)"
                             : "quiet hotkey registration failed (\(status))")
    }

    // Drives the mini player: show it while a reply is actually speaking (or
    // paused mid-reply), keep it up across the inter-track gap if it's already
    // showing and more is queued, and hide it otherwise. It stands down while
    // the full deck is open: one player on screen at a time.

    private func updateHUD() {
        let d = Deck.shared
        // "Always visible" keeps the panel up as a persistent controller.
        // Settings open counts as "always": the panel is the preview for the
        // Appearance controls, and it must not fade out mid-adjustment.
        let previewing = SettingsWindowController.shared.isOpen
        let poppedOut = PopOutController.shared.isOpen
        let mini = MiniHUDController.shared
        let onItsOwn: Bool
        switch SettingsStore.shared.hudVisibility {
        case .always: onItsOwn = true
        case .whileSpeaking: onItsOwn = d.isPlaying || d.isPausedMidItem || (mini.isVisible && d.advancePending)
            || (d.micWaitShown && d.micWaitLine != nil)
        case .never: onItsOwn = false
        }
        let always = (mini.opened || previewing) && !poppedOut
        let desired = !poppedOut && (mini.opened || previewing || onItsOwn)
        MiniHUDController.shared.setDesiredVisible(desired, always: always, currentID: d.currentID, anchor: statusItem?.button)
    }

    // Either click opens the icon's menu (Adam, 12/8: "I don't really like how
    // clicking the menu bar icon causes it to disappear and reappear. It would
    // probably make sense for that to just be another place to reach a few of
    // the menu bar icons that you might expect up there, like quit or. Pause or
    // show. Window"). It used to show or hide the player (11/22).
    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        menuClick = NSEvent.mouseLocation
        showMenu(sender)
    }
    private var menuClick: NSPoint?

    // the old left click, kept for the staged "hide" demo: the player up or away
    private func iconLeftClick(at click: NSPoint) {
        let mini = MiniHUDController.shared
        if PopOutController.shared.isOpen {
            PopOutController.shared.fadeAndClose()
        } else if mini.isVisible {
            mini.dismiss()
        } else if PlayerVisibility.lastWasFull {
            openDeck(clickedAt: click)
        } else {
            openMini(clickedAt: click)
        }
    }

    // The mini player by hand: where it lives, unless that's on the other
    // display, then under the icon you clicked (same rule as the full deck).
    private func openMini(clickedAt click: NSPoint) {
        let mini = MiniHUDController.shared
        if let scr = NSScreen.screens.first(where: { $0.frame.contains(click) }),
           let home = mini.homeCardRect(anchor: statusItem?.button),
           !scr.frame.contains(NSPoint(x: home.midX, y: home.maxY - 1)) {
            let top = min(scr.frame.maxY - 24, scr.visibleFrame.maxY) - 22
            _ = mini.moveCard(topCentre: NSPoint(x: click.x, y: top), near: scr.frame)
        }
        mini.openByHand()
        updateHUD()
    }

    // The full deck lives where the mini player lives: it opens on the mini
    // player's spot (top edge and centre line) and grows out of the mini player
    // if it is showing, or out of the menu-bar icon if not.
    //
    // Two displays (Adam, 11/22: "acting weird between the two connected
    // displays"): every display has its own menu bar and its own copy of the
    // icon, and with "Displays have separate Spaces" (his setting) a window
    // can't sit across two of them. So a click on the icon opens the deck on
    // the display you clicked: at the mini player if it's there, otherwise
    // under that display's icon. It used to open wherever the mini player last
    // was, even on the other display, with the grow flying across the gap.
    private func openDeck(clickedAt click: NSPoint? = nil) {
        let po = PopOutController.shared
        if po.isOpen { po.open(); return }
        let mini = MiniHUDController.shared
        let button = statusItem?.button
        var iconRect: NSRect?
        if let b = button, let w = b.window {
            iconRect = w.convertToScreen(b.convert(b.glyphRect, to: nil))
        }
        var source = mini.frameValue?.rectValue
        var home = mini.homeCardRect(anchor: button)
        if let c = click, let scr = NSScreen.screens.first(where: { $0.frame.contains(c) }) {
            // the icon you clicked: AppKit's button can belong to the other
            // display's menu bar, so trust it only if it's on this one
            if let r = iconRect, !scr.frame.contains(NSPoint(x: r.midX, y: r.midY)) {
                iconRect = NSRect(x: c.x - 11, y: scr.frame.maxY - 24, width: 22, height: 22)
            }
            let onThis = { (r: NSRect?) -> Bool in
                guard let r else { return false }
                return scr.frame.contains(NSPoint(x: r.midX, y: r.maxY - 1))
            }
            if !onThis(source) { source = nil }
            if !onThis(home), let ic = iconRect {
                // the mini player's default spot under the icon, on this display
                let top = min(ic.minY, scr.visibleFrame.maxY) - 22
                home = NSRect(x: ic.midX - 132, y: top - 60, width: 264, height: 60)
            }
        }
        if source == nil { source = iconRect }
        mini.standDown()
        po.open(from: source, at: home)
    }

    // Kept short: a taller menu scrolled off the top of short screens for one
    // user (2026-08-17). What's playing, Pause, Next reply, Mute all sessions,
    // a player up or away, Settings, an update when there is one, Quit.
    // Everything else is in the players' ⋯ (Adam, 12/8).
    private func showMenu(_ button: NSStatusBarButton) {
        buildMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
    }

    private func item(_ title: String, _ action: Selector?, _ key: String = "") -> NSMenuItem {
        let m = NSMenuItem(title: title, action: action, keyEquivalent: key)
        m.target = self
        return m
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let d = Deck.shared
        // what's playing, or what waits; a click opens the full player
        let waiting = d.items.filter { $0.state == .queued && !d.isSessionMuted($0) }.count
        let top: String = {
            if let s = d.shown, d.shownPlaying {
                let t = DateFormatter(); t.timeStyle = .short; t.dateStyle = .none
                return "Playing: \(s.title) · \(t.string(from: s.created))"
            }
            if d.onPhone { return "Playing on the \(d.phoneLabel)" }
            return waiting == 1 ? "1 reply waiting" : waiting > 1 ? "\(waiting) replies waiting" : "Nothing playing"
        }()
        menu.addItem(item(top, #selector(showFull)))
        menu.addItem(.separator())
        let play = item(d.shownPlaying ? "Pause" : "Play", #selector(togglePlay))
        play.isEnabled = d.shownPlaying || d.hasQueued || d.shown != nil
        menu.addItem(play)
        let next = item("Next reply", #selector(playNextReply))
        next.isEnabled = d.hasQueued
        menu.addItem(next)
        menu.addItem(item(d.muted ? "Unmute all sessions" : "Mute all sessions", #selector(toggleMute)))
        menu.addItem(.separator())
        let fullUp = PopOutController.shared.isOpen
        let miniUp = MiniHUDController.shared.isVisible && !fullUp
        if !fullUp { menu.addItem(item("Show the full player", #selector(showFull))) }
        if !miniUp { menu.addItem(item("Show the mini player", #selector(showMini))) }
        if fullUp || miniUp { menu.addItem(item("Hide the player until the next reply", #selector(hideUntilNextReply))) }
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(openSettings), ","))
        if let v = Updater.shared.availableVersion {
            let busy: Bool = {
                switch Updater.shared.phase {
                case .running, .relaunching: return true
                default: return false
                }
            }()
            // the update itself runs from Settings ▸ About, where every step shows
            menu.addItem(item(busy ? "Updating to \(v)…" : "Update to \(v)…", busy ? nil : #selector(openSettings)))
        }
        menu.addItem(item("Quit SpeakySpeak", #selector(quitFromMenu), "q"))
        return menu
    }

    @objc private func togglePlay() { Deck.shared.togglePlay() }
    @objc private func playNextReply() { Deck.shared.playNext() }
    @objc private func showFull() {
        PlayerVisibility.lastWasFull = true
        openDeck(clickedAt: menuClick)
    }
    @objc private func showMini() {
        PlayerVisibility.lastWasFull = false
        if PopOutController.shared.isOpen { PopOutController.shared.fadeAndClose() }
        openMini(clickedAt: menuClick ?? NSEvent.mouseLocation)
    }

    // Route through Deck.toggleMute() so the menu item means the same thing as
    // the deck's own Mute button: pause the voice now, resume/autoplay on
    // unmute. Flipping `muted` raw let the current reply keep talking (found
    // in the 2026-08-25 audit; shipped that way since the menu-bar move).
    @objc private func toggleMute() { Deck.shared.toggleMute() }
    @objc private func togglePauseForMic() { SettingsStore.shared.pauseForMic.toggle() }
    @objc private func hideUntilNextReply() { PlayerVisibility.hideUntilNextReply() }
    @objc private func pickMiniMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = HUDVisibility(rawValue: raw) {
            PlayerVisibility.set(mode)
        }
    }
    @objc private func quitFromMenu() { quitForGood() }
    @objc private func openSettings() { SettingsWindowController.shared.show() }

    // What the menu-bar icon shows. Silenced is anything that means nothing
    // will come out of this Mac: speech off, muted, playing on the iPhone, or
    // paused part way through a reply. Queued counts what will actually play:
    // muted sessions' replies sit in the list but aren't "waiting".
    // A queue with nothing playing and no chime gap is held too (after a
    // relaunch, or waiting on the other Mac), so it gets the dot like a
    // silenced one: the reply after this one never lights it.
    private func iconState() -> (queued: Int, silenced: Bool, speaking: Bool) {
        let deck = Deck.shared
        let queued = deck.advancePending ? 0
            : deck.items.filter { $0.state == .queued && !deck.isSessionMuted($0) }.count
        let silenced = !deck.enabled || deck.muted || deck.onPhone || deck.isPausedMidItem
        return (queued, silenced, deck.isPlaying)
    }

    private func refreshStatus() {
        guard let button = statusItem?.button else { return }
        let deck = Deck.shared
        let (queued, silenced, speaking) = iconState()
        if speaking {
            startPulse()   // it draws the icon while a reply plays
        } else {
            stopPulse()
            button.image = statusImage(waiting: queued > 0, silenced: silenced,
                                       speaking: false, on: button)
        }
        button.alphaValue = 1.0
        drawnAppearance = button.effectiveAppearance.name

        var parts: [String] = []
        var tip = stateTooltip(deck, queued: deck.items.filter {
            $0.state == .queued && !deck.isSessionMuted($0) }.count)
        if let wait = deck.micWaitLine { tip += "\n\(wait). Press play to hear it anyway." }
        let watch = ClaudeWatch.shared
        if let f = watch.flag {
            let down = watch.services.filter { !$0.ok }.map { "\($0.name) \($0.words)" }
            tip += f == .trouble ? "\nClaude: \(down.joined(separator: ", "))."
                                 : "\nClaude Code \(watch.latest ?? "") is out."
        }
        // A waiting update gets a persistent ↑ next to the icon, so it's
        // visible without opening the menu; the tooltip says what to do.
        if let v = Updater.shared.availableVersion {
            parts.append("↑")
            tip += "\nUpdate to \(v) available. Open Settings to install it."
        }
        // The queue count is drawn INTO the icon now, so the title carries
        // only the rare update arrow. Trailing space, not leading: the title
        // is drawn to the LEFT of the icon (see imagePosition above).
        button.title = parts.isEmpty ? "" : parts.joined(separator: " ") + " "
        button.toolTip = tip
        // The waiting dot and the silenced line are drawn as PIXELS into the
        // icon, and the title is empty, so without this the app's only entry
        // point was an unnamed button to VoiceOver and the queue was invisible
        // to assistive tech. The tooltip already says everything; speak it.
        button.setAccessibilityLabel(
            tip.replacingOccurrences(of: "\n", with: ". ")
               .replacingOccurrences(of: " · ", with: ", ")
               .replacingOccurrences(of: "↑", with: ""))
    }

    // The menu-bar icon, composed here rather than assembled out of a template
    // image plus a text title.
    //
    // Adam, 2026-10-20, from option sheets drawn with the real mark: the
    // count over a faded mark read as a slashed number, not as SpeakySpeak.
    // So the Sy is always drawn whole and a little bolder (C2):
    // - speaking: orange, with three bars rising from its foot to at most
    //   half its height ("let it be the moving bars from the bottom up and
    //   going halfway up the logo"; a breathing Sy came first and lost)
    // - silenced: a level line through the middle, like crossed-out text
    //   (M3 of eight silenced looks)
    // - replies waiting: an orange dot top right, only while nothing is
    //   saying them: silenced, paused, or held after a relaunch ("i don't
    //   like seeing the dot when it's actively reading. make it an orange
    //   dot and only when silenced/paused")
    // Everything draws INSIDE the glyph's own bounds, so the item's width
    // never changes, which keeps the icon-drifting fix from 1.2.2.
    //
    // This image is NOT a template — a template is one tint by definition and
    // this needs two. That means tinting the mark by hand, so it is drawn
    // inside the button's own effective appearance and NSColor.labelColor
    // resolves to whatever the menu bar actually is. AppleInterfaceThemeChanged
    // re-renders it (see start()).
    // No Claude dot on the icon any more (Adam, 2026-11-29, option A): a red
    // dot sat there for two days over a Microsoft 365 add-in incident. Claude's
    // status and new versions stay in the players' Claude strip and the tooltip.
    private func statusImage(waiting: Bool, silenced: Bool, speaking: Bool,
                             bars: [CGFloat] = [], on button: NSStatusBarButton) -> NSImage {
        let base = syGlyph
        let size = base.size
        let rect = NSRect(origin: .zero, size: size)
        let img = NSImage(size: size)
        img.lockFocus()
        button.effectiveAppearance.performAsCurrentDrawingAppearance {
            // the mark: drawn for its alpha, then recoloured through it
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            (speaking ? Theme.accentNS : NSColor.labelColor).set()
            rect.fill(using: .sourceAtop)

            // clear a channel first so a stroke or dot reads over the mark
            func cutThenFill(_ path: NSBezierPath, channel: CGFloat, stroke: CGFloat?,
                             color: NSColor = .labelColor) {
                let ctx = NSGraphicsContext.current
                ctx?.compositingOperation = .clear
                if let w = stroke {
                    path.lineWidth = channel; path.stroke()
                    ctx?.compositingOperation = .sourceOver
                    NSColor.labelColor.setStroke()
                    path.lineWidth = w; path.stroke()
                } else {
                    let b = path.bounds.insetBy(dx: -channel, dy: -channel)
                    let r = min(b.width, b.height) / 2
                    NSBezierPath(roundedRect: b, xRadius: r, yRadius: r).fill()
                    ctx?.compositingOperation = .sourceOver
                    color.setFill()
                    path.fill()
                }
            }
            if speaking, !bars.isEmpty {
                // from the foot of the mark up to at most half its height
                let markH = size.height * 0.64, foot = (size.height - markH) / 2
                let bw: CGFloat = 2.4, gap: CGFloat = 1.8
                let w = CGFloat(bars.count) * bw + CGFloat(bars.count - 1) * gap
                for (i, f) in bars.enumerated() {
                    let h = max(bw, markH / 2 * f)
                    let r = NSRect(x: (size.width - w) / 2 + CGFloat(i) * (bw + gap), y: foot, width: bw, height: h)
                    cutThenFill(NSBezierPath(roundedRect: r, xRadius: bw / 2, yRadius: bw / 2), channel: 1.0, stroke: nil)
                }
            }
            if silenced {
                // a level line through the middle, like crossed-out text
                // (Adam picked M3 of eight silenced looks, 10/20)
                let line = NSBezierPath()
                line.move(to: NSPoint(x: 0.5, y: size.height / 2))
                line.line(to: NSPoint(x: size.width - 0.5, y: size.height / 2))
                line.lineCapStyle = .round
                cutThenFill(line, channel: 3.0, stroke: 1.5)
            }
            if waiting {
                let d: CGFloat = 4.6
                let dot = NSRect(x: size.width - d - 0.2, y: size.height - d - size.height * 0.11,
                                 width: d, height: d)
                cutThenFill(NSBezierPath(ovalIn: dot), channel: 1.3, stroke: nil, color: Theme.accentNS)
            }
        }
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    private func stateTooltip(_ deck: Deck, queued: Int) -> String {
        let base: String
        if !deck.enabled      { base = "SpeakySpeak: speech off" }
        else if deck.isPlaying { base = "SpeakySpeak: playing" }
        else if deck.muted    { base = "SpeakySpeak: muted, queuing silently" }
        else if deck.onPhone  { base = "SpeakySpeak: playing on the \(deck.phoneLabel), queuing here" }
        else                  { base = "SpeakySpeak" }
        return queued > 0 ? "\(base) · \(queued) \(queued == 1 ? "reply" : "replies") queued" : base
    }

    // While a reply plays, bars move over the Sy, so the menu bar shows where
    // the sound comes from. Each bar has its own phase, so they keep moving
    // through quiet passages; the level (Deck.level) makes loud words taller.
    private func startPulse() {
        guard pulseTimer == nil else { return }
        // 10 Hz, not 15: every new image makes the system re-snapshot the
        // menu-bar item for each display, which was ~22% of the main thread
        // during speech (2026-09-24).
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 10, repeats: true) { [weak self] _ in
            guard let self, let button = self.statusItem?.button else { return }
            self.pulsePhase += 0.75
            let level = CGFloat(min(max(Deck.shared.level, 0), 1))
            let bars = (0..<3).map { i -> CGFloat in
                let osc = 0.5 + 0.5 * sin(self.pulsePhase + CGFloat(i) * 2.1)
                return 0.28 + 0.72 * osc * max(level, 0.35)
            }
            button.image = self.statusImage(waiting: false, silenced: false, speaking: true,
                                            bars: bars, on: button)
        }
        pulseTimer?.fire()
    }

    private func stopPulse() {
        pulseTimer?.invalidate()
        pulseTimer = nil
    }

    // The hook cold-starts the app with `open -g`; don't pop anything on reopen.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        return true
    }
}

// The hook's encoder (SpeechEncoder): no window, no icon, just the file.
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--encode" {
    exit(SpeechEncoder.encode(URL(fileURLWithPath: CommandLine.arguments[2]),
                              to: URL(fileURLWithPath: CommandLine.arguments[3])) ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
