import AppKit
import SwiftUI

/// Critically damped spring: heads for a moving target without overshooting or stalling.
struct Spring {
    var x: CGFloat, vel: CGFloat = 0

    mutating func step(to target: CGFloat, dt: Double, speed w: CGFloat) {
        let dt = CGFloat(dt), d = x - target, c = vel + w * d, e = exp(-w * dt)
        x = target + (d + c * dt) * e
        vel = (vel - w * c * dt) * e
    }

    func settled(at target: CGFloat) -> Bool { abs(x - target) < 0.1 && abs(vel) < 1 }
}

/// The words in the pill while you talk. Pure state, advanced once per frame.
///
/// The speech model hands over words in bursts about once a second and may revise earlier ones.
/// Revisions are swapped in place; new words queue up and are let out one at a time so they flow
/// instead of jumping, and each one that lands sends a ripple back through the pill.
struct LiveWords {
    struct Word { var text: String; var x: CGFloat; var width: CGFloat; var born: Double; var lit: Double }
    /// `s` is how far left of the text's right edge the word landed.
    struct Ripple { let s: CGFloat, t: Double }

    static let maxWidth: CGFloat = 290          // text longer than this scrolls
    static let rippleLife = 0.9, rippleSpeed: CGFloat = 420
    private static let nsFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let font = Font.system(size: 13, weight: .medium)
    private static let space: CGFloat = 4

    private(set) var shown: [Word] = []
    private(set) var ripples: [Ripple] = []
    /// Length of the text so far. Below `maxWidth` it widens the pill; beyond that it scrolls.
    private(set) var extent = Spring(x: 0)
    private var pending: [String] = []
    private var heard: (words: [String], at: Double)?
    private var nextReveal = 0.0

    private var length: CGFloat { shown.reduce(0) { $0 + $1.width + Self.space } - (shown.isEmpty ? 0 : Self.space) }
    var busy: Bool { heard != nil || !pending.isEmpty || !ripples.isEmpty || !extent.settled(at: length) }

    mutating func hear(_ words: [String], at t: Double) { heard = (words, t) }

    mutating func clear() { shown = []; pending = []; ripples = []; heard = nil }

    /// Advance to time `t`. Words stay queued until `open`.
    mutating func step(_ t: Double, dt: Double, open: Bool) {
        // A burst replays its sentence word by word within a few ms; wait for it to finish.
        if let h = heard, t - h.at > 0.03 { merge(h.words, t); heard = nil }
        if open, !pending.isEmpty, t >= nextReveal {
            let word = pending.removeFirst()
            let w = Self.measure(word)
            shown.append(Word(text: word, x: shown.last.map { $0.x + $0.width + Self.space } ?? 0, width: w, born: t, lit: t))
            ripples.append(Ripple(s: w / 2, t: t))
            nextReveal = t + min(0.15, max(0.05, 0.85 / Double(pending.count + 1)))
        }
        ripples.removeAll { t - $0.t > Self.rippleLife }
        extent.step(to: length, dt: dt, speed: 15)
        // After a revision the words behind it slide to their new places.
        var x: CGFloat = 0
        let k = CGFloat(1 - exp(-dt / 0.06))
        for i in shown.indices { shown[i].x += (x - shown[i].x) * k; x += shown[i].width + Self.space }
    }

    /// Height of the rippling surface `s` points left of the text's right edge.
    func lift(_ s: CGFloat, _ t: Double) -> CGFloat {
        let sum = ripples.reduce(CGFloat(0)) { acc, r in
            let age = CGFloat(t - r.t)
            let u = (abs(s - r.s) - Self.rippleSpeed * age) / 24, q = u * u
            return acc + 1.9 * min(1, age / 0.05) * exp(-age / 0.3) * (1 - 2 * q) * exp(-q)
        }
        return min(3, max(-3, sum))
    }

    /// Fit the latest transcript to what's on screen: matching words stay, changed ones are replaced
    /// in place, and whatever comes after the last word shown waits its turn.
    private mutating func merge(_ words: [String], _ t: Double) {
        func key(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        func put(_ text: String, at i: Int, relight: Bool) {
            guard shown[i].text != text else { return }
            shown[i].text = text; shown[i].width = Self.measure(text)
            if relight { shown[i].lit = t }
        }
        let old = shown.map { key($0.text) }, new = words.map(key)
        var i = 0, j = 0
        while i < old.count, j < new.count, old[i] == new[j] { put(words[j], at: i, relight: false); i += 1; j += 1 }
        if i == old.count { pending = Array(words[j...]); return }
        if j == new.count { pending = []; return }   // shorter than what's shown: more is on its way

        // Something already on screen changed. Line up the rest.
        var gone = Set<Int>(), added = Set<Int>()
        for c in new[j...].map({ $0 }).difference(from: old[i...].map { $0 }) {
            switch c {
            case .remove(let o, _, _): gone.insert(o + i)
            case .insert(let o, _, _): added.insert(o + j)
            }
        }
        var result = Array(shown[..<i])
        pending = []
        while i < old.count || j < new.count {
            let i0 = i, j0 = j
            while gone.contains(i) { i += 1 }
            while added.contains(j) { j += 1 }
            let swaps = min(i - i0, j - j0)
            for n in 0..<swaps { put(words[j0 + n], at: i0 + n, relight: true); result.append(shown[i0 + n]) }
            if i == old.count { pending = Array(words[(j0 + swaps)...]); break }
            for n in (j0 + swaps)..<j {
                result.append(Word(text: words[n], x: shown[i].x, width: Self.measure(words[n]), born: t, lit: t))
            }
            put(words[j], at: i, relight: false); result.append(shown[i])
            i += 1; j += 1
        }
        shown = result
    }

    private static func measure(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: nsFont]).width)
    }
}

/// Draws the words with their right edge at `right`, fading out on the left once they scroll.
struct LiveWordsView: View {
    let words: LiveWords, t: Double
    let left: CGFloat, right: CGFloat, midY: CGFloat

    var body: some View {
        Canvas { ctx, _ in
            // Light carried along by each ripple.
            for r in words.ripples {
                let age = t - r.t, x = right - r.s - LiveWords.rippleSpeed * CGFloat(age)
                let glow = 0.4 * min(1, age / 0.05) * exp(-age / 0.25)
                ctx.fill(Path(ellipseIn: CGRect(x: x - 26, y: midY - 20, width: 52, height: 40)),
                         with: .radialGradient(Gradient(colors: [Aurora.violet.opacity(glow), .clear]),
                                               center: CGPoint(x: x, y: midY), startRadius: 0, endRadius: 24))
            }
            let start = right - words.extent.x
            for w in words.shown.reversed() {
                let x = start + w.x
                if x + w.width < left { break }
                let k = 1 - pow(1 - min(1, max(0, (t - w.born) / 0.3)), 3)
                let lit = 1 - min(1, max(0, (t - w.lit) / 0.9))
                var c = ctx
                c.opacity = k
                if k < 0.98 { c.addFilter(.blur(radius: 4 * (1 - k))) }
                let y = midY + 6 * (1 - k) - 1.2 * words.lift(right - x - w.width / 2, t)
                c.draw(Text(w.text).font(LiveWords.font).foregroundStyle(Color.white.mix(with: Aurora.violet, by: 0.75 * lit)),
                       at: CGPoint(x: x, y: y), anchor: .leading)
            }
        }
        .mask(alignment: .leading) {
            // Solid until the text starts to scroll, then faded over its first few points.
            let scrolled = min(1, max(0, words.extent.x - (right - left)) / 24)
            HStack(spacing: 0) {
                Color.white.opacity(1 - scrolled).frame(width: left)
                LinearGradient(colors: [.white.opacity(1 - scrolled), .white], startPoint: .leading, endPoint: .trailing).frame(width: 26)
                Color.white
            }
        }
    }
}
