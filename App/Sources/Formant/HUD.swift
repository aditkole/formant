import AppKit
import SwiftUI

/// Liquid Glass droplet that drips out of the notch (or the bottom of the menu bar).
///
/// One `phase` from 0 (hidden) to 1 (pill) drives the whole thing, frame by frame, along one smooth curve:
/// a thin film of liquid spreads along the edge and sags into a curly-brace meniscus, gathers into a
/// bead that stretches down on a neck, pinches off (the leftover drip snaps back up), and the free
/// drop flattens into the pill with a wobble. Hiding runs the same film backwards.
///
/// The pill shows voice bars; if you keep talking it widens and shows the words as they're heard
/// (see `LiveWords`). `HUD.tick` advances everything once per display refresh and the view just
/// draws the current values, so nothing here uses SwiftUI animations.
@MainActor
final class HUDModel: ObservableObject {
    enum State: Equatable { case hidden, listening, finishing, message(String) }
    var state: State = .hidden
    var level: Float = 0         // latest mic level
    var phase: CGFloat = 0
    var anchorY: CGFloat = 32    // bottom of the notch / menu bar, from the screen top
    var clock = 0.0
    var voice: CGFloat = 0       // smoothed level, 0…1
    var width = Spring(x: HUDModel.barsWidth)   // pill width without live words
    var words = LiveWords()

    static let barsWidth: CGFloat = 84
    var message: String? { if case .message(let t) = state { return t }; return nil }
    var targetWidth: CGFloat { message.map { min(380, CGFloat($0.count) * 6.6 + 34) } ?? Self.barsWidth }
    /// Speech RMS (≈ 0.005–0.1) mapped to 0…1 on a perceptual curve.
    var targetVoice: CGFloat { state == .listening ? CGFloat(min(1, sqrt(max(0, level)) * 3.2)) : 0 }
}

/// Cool-to-warm "aurora" palette that gives the glass some colour.
enum Aurora {
    static let cyan = Color(red: 0.36, green: 0.82, blue: 1.0)
    static let violet = Color(red: 0.62, green: 0.48, blue: 1.0)
    static let pink = Color(red: 1.0, green: 0.44, blue: 0.72)
    static let gradient = LinearGradient(colors: [cyan, violet, pink], startPoint: .leading, endPoint: .trailing)
}

/// The pill in miniature, for the menu bar: same outline, same bars.
enum PillIcon {
    static let image: NSImage = {
        let size = NSSize(width: 27, height: 14)
        let image = NSImage(size: size, flipped: false) { rect in
            let pill = rect.insetBy(dx: 0.6, dy: 0.6)
            let outline = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
            outline.lineWidth = 1.2
            outline.stroke()
            let w: CGFloat = 1.5, pitch: CGFloat = 3
            for (i, weight) in Bars.weights.enumerated() {
                let h = 1.5 + 6.5 * weight
                let x = rect.midX + (CGFloat(i) - CGFloat(Bars.weights.count - 1) / 2) * pitch - w / 2
                NSBezierPath(roundedRect: NSRect(x: x, y: rect.midY - h / 2, width: w, height: h), xRadius: w / 2, yRadius: w / 2).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Formant"
        return image
    }()
}

private struct Bars: View {
    let v: CGFloat
    let dimmed: Bool
    static let weights: [CGFloat] = [0.45, 0.8, 1.0, 0.7, 0.4]

    var body: some View {
        HStack(spacing: 3.5) {
            ForEach(Self.weights.indices, id: \.self) { i in
                Capsule().frame(width: 3.5, height: 4 + 13 * v * Self.weights[i])
            }
        }
        .foregroundStyle(Aurora.gradient)
        .opacity(dimmed ? 0.4 : 1)
        .shadow(color: Aurora.violet.opacity(0.35 + 0.45 * Double(v)), radius: 3 + 4 * v)
        .frame(height: 18)
    }
}

/// Soft coloured light inside the glass that blooms as you talk.
private struct Glow: View {
    let v: CGFloat
    var body: some View {
        Capsule()
            .fill(Aurora.gradient)
            .opacity(0.22 + 0.38 * Double(v))
            .blur(radius: 10)
            .scaleEffect(x: 0.7 + 0.25 * v, y: 0.55 + 0.25 * v)
    }
}

private func clamp01(_ x: CGFloat) -> CGFloat { min(max(x, 0), 1) }
private func seg(_ p: CGFloat, _ p0: CGFloat, _ p1: CGFloat) -> CGFloat { clamp01((p - p0) / (p1 - p0)) }
private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
private func smooth(_ t: CGFloat) -> CGFloat { t * t * (3 - 2 * t) }

/// Monotone cubic through keyframes (Fritsch–Carlson): velocity stays continuous through every
/// keyframe and nothing overshoots. Starts at full speed, eases to rest at the last keyframe.
private func monotone(_ xs: [CGFloat], _ ys: [CGFloat], _ x: CGFloat) -> CGFloat {
    let n = xs.count
    if x <= xs[0] { return ys[0] }
    if x >= xs[n - 1] { return ys[n - 1] }
    let d = (0..<n - 1).map { (ys[$0 + 1] - ys[$0]) / (xs[$0 + 1] - xs[$0]) }
    var m = [CGFloat](repeating: 0, count: n)
    m[0] = d[0]
    for i in 1..<n - 1 { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
    for i in 0..<n - 1 {
        if d[i] == 0 { m[i] = 0; m[i + 1] = 0; continue }
        let a = m[i] / d[i], b = m[i + 1] / d[i], r = a * a + b * b
        if r > 9 { let t = 3 / r.squareRoot(); m[i] = t * a * d[i]; m[i + 1] = t * b * d[i] }
    }
    let k = (0..<n - 1).last(where: { xs[$0] <= x }) ?? 0
    let h = xs[k + 1] - xs[k], t = (x - xs[k]) / h, t2 = t * t, t3 = t2 * t
    return (2 * t3 - 3 * t2 + 1) * ys[k] + (t3 - 2 * t2 + t) * h * m[k]
        + (-2 * t3 + 3 * t2) * ys[k + 1] + (t3 - t2) * h * m[k + 1]
}

/// Where the liquid is at a given phase. Everything is mirror-symmetric about the centre line, so the
/// outline is just a half-width per height:
/// - `film`: liquid clinging to the edge, `S` wide at the edge and thinning as `S·e^(−depth/λ)` below
///   it. That decay gives the concave shoulders of a meniscus (the curly-brace look) and the neck.
/// - `bulb`: the drop, an ellipse (`squash` 0) that flattens into a capsule (`squash` 1), centred
///   `d` below the edge.
private struct Liquid {
    var S: CGFloat = 0, lam: CGFloat = 2, d: CGFloat = 1, A: CGFloat = 0, B: CGFloat = 0, squash: CGFloat = 0

    /// Keyframes: brace meniscus → bead on a stretched neck → just after the snap → pill.
    /// One smooth curve runs through them all, so the motion never stalls between stages.
    private static let knots: [CGFloat] = [0, 0.22, 0.5, 0.62, 1]

    static func at(_ p: CGFloat, W: CGFloat, H: CGFloat) -> Liquid {
        func ch(_ ys: [CGFloat]) -> CGFloat { monotone(knots, ys, p) }
        var g = Liquid()
        g.S = ch([0, 50, 30, 0, 0])                    // film width at the edge
        g.lam = ch([2, 4.5, 4, 1.2, 1.2])              // how far the film reaches down
        g.A = ch([0, 7, 15, 16.5, W / 2])              // drop half-width
        g.B = ch([0, 7, 18, 17.5, H / 2])              // drop half-height
        g.d = ch([1, 5, 25, 28, 12 + H / 2])           // drop centre below the edge
        g.squash = ch([0, 0, 0, 0, 1])                 // round → capsule
        // The freed drop wobbles once as it spreads (wider ⇄ taller), dying out as it settles.
        let s = seg(p, 0.62, 1)
        let wob = 0.07 * sin(2 * .pi * 1.25 * s) * (1 - s) * (1 - s)
        g.A *= 1 + wob; g.B *= 1 - wob
        return g
    }

    func film(_ y: CGFloat, _ a: CGFloat) -> CGFloat { y <= a ? S : S * exp(-(y - a) / max(lam, 0.1)) }

    func bulb(_ y: CGFloat, _ cy: CGFloat) -> CGFloat {
        let dy = abs(y - cy)
        guard B > 0.1, dy < B else { return 0 }
        let ell = A * (1 - (dy / B) * (dy / B)).squareRoot()
        let r = min(A, B), ey = max(0, dy - (B - r))
        let cap = (A - r) + max(0, r * r - ey * ey).squareRoot()
        return ell + (cap - ell) * squash
    }
}

/// Polynomial smooth maximum: rounds the joint where the bead meets the film.
private func smax(_ a: CGFloat, _ b: CGFloat, _ k: CGFloat) -> CGFloat {
    guard k > 0.01 else { return max(a, b) }
    let h = max(k - abs(a - b), 0) / k
    return max(a, b) + h * h * k / 4
}

private struct Droplet: Shape {
    enum Part { case body, highlight, caustic }
    var part: Part = .body
    var cx: CGFloat, a: CGFloat, phase: CGFloat
    var W: CGFloat, H: CGFloat
    /// Ripples push the free pill's surface in and out.
    struct Surface { let words: LiveWords, right: CGFloat, t: Double }
    var ripples: Surface?

    /// Adds a mirror-symmetric blob: down the left side at the given heights, back up the right.
    private static func addProfile(_ p: inout Path, cx: CGFloat, ys: [CGFloat], hw: (CGFloat) -> CGFloat) {
        guard let first = ys.first else { return }
        p.move(to: CGPoint(x: cx - hw(first), y: first))
        for y in ys.dropFirst() { p.addLine(to: CGPoint(x: cx - hw(y), y: y)) }
        for y in ys.reversed() { p.addLine(to: CGPoint(x: cx + hw(y), y: y)) }
        p.closeSubpath()
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard phase > 0.001 else { return p }
        let g = Liquid.at(phase, W: W, H: H)
        let cy = a + g.d, top = a - 4, bot = cy + g.B
        switch part {
        case .highlight:   // specular glint, upper left of the drop
            guard g.A > 4 else { return p }
            p.addEllipse(in: CGRect(x: cx - g.A + min(g.A * 0.32, 14), y: cy - g.B * 0.76, width: min(g.A * 0.6, 27), height: g.B * 0.36))
            return p
        case .caustic:     // light focused through the drop onto its lower edge
            guard g.A > 4 else { return p }
            p.addEllipse(in: CGRect(x: cx - g.A * 0.56, y: cy + g.B * 0.4, width: g.A * 1.12, height: g.B * 0.36))
            return p
        case .body: break
        }
        // Lower half of the drop, sampled by angle so its round bottom stays smooth.
        let lower = (1...40).map { cy + g.B * sin(CGFloat($0) / 40 * .pi / 2) }
        let neck = g.film(max(a, cy - g.B), a)
        if neck >= 0.7 {
            // Still attached: one outline from the edge, down the neck, round the bead.
            let n = max(30, Int((cy - top) * 2))
            let upper = (0...n).map { top + (cy - top) * CGFloat($0) / CGFloat(n) }
            Self.addProfile(&p, cx: cx, ys: upper + lower) { y in
                let b = g.bulb(y, cy)
                let f = g.film(y, a) * clamp01((bot - y) / max(g.B, 1))
                return smax(b, f, 3 * clamp01(min(b, f) / 1.5))
            }
        } else {
            // Snapped: the leftover drip pulling back into the edge, and the free drop.
            if g.S > 0.5 {
                let end = a + g.lam * log(g.S / 0.4)
                let ys = (0...24).map { top + (end - top) * CGFloat($0) / 24 } + [end + 0.6]
                Self.addProfile(&p, cx: cx, ys: ys) { y in y > end ? 0 : g.film(y, a) }
            }
            let ys = (-40...40).map { cy + g.B * sin(CGFloat($0) / 40 * .pi / 2) }
            guard let ripples else { Self.addProfile(&p, cx: cx, ys: ys) { g.bulb($0, cy) }; return p }
            // Rippling: walk the whole outline, including the long flat edges, pushing it in and out.
            let sides = ys.map { CGPoint(x: g.bulb($0, cy), y: $0) }
            let flat = sides[0].x, n = max(2, Int(flat / 3))
            let edge = (1..<n).map { flat - 2 * flat * CGFloat($0) / CGFloat(n) }
            let pts = sides.map { CGPoint(x: cx + $0.x, y: $0.y) } + edge.map { CGPoint(x: cx + $0, y: cy + g.B) }
                + sides.reversed().map { CGPoint(x: cx - $0.x, y: $0.y) } + edge.map { CGPoint(x: cx - $0, y: cy - g.B) }
            p.addLines(pts.map { CGPoint(x: $0.x, y: cy + ($0.y - cy) * (1 + ripples.words.lift(ripples.right - $0.x, ripples.t) / g.B)) })
            p.closeSubpath()
        }
        return p
    }
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel
    static let canvas = CGSize(width: 420, height: 120)

    var body: some View {
        let a = model.anchorY, p = model.phase, t = model.clock, words = model.words
        let cx = Self.canvas.width / 2
        let listening = model.state == .listening
        let v = model.voice
        // Live words: bars slide to the left end and the pill grows with the text up to a maximum.
        let textW = min(words.extent.x, LiveWords.maxWidth)
        let open = clamp01(words.extent.x / 20)
        let W = max(model.width.x, lerp(model.width.x, 16 + 32 + 10 + textW + 16, open)) + 5 * v, H = 34 + 2 * v
        let cy = a + Liquid.at(p, W: W, H: H).d
        let barsX = lerp(cx, cx - W / 2 + 32, open), textRight = cx + W / 2 - 16
        let ripples = words.ripples.isEmpty ? nil : Droplet.Surface(words: words, right: textRight, t: t)
        let shape = { (part: Droplet.Part) in Droplet(part: part, cx: cx, a: a, phase: p, W: W, H: H, ripples: ripples) }
        let content = Double(smooth(seg(p, 0.72, 0.92)))
        let tint = Aurora.cyan.opacity(0.04 + 0.08 * Double(v))   // barely-there water tint
        let h = Self.canvas.height

        ZStack {
            // Coloured light inside the drop + the bars / message, clipped to the liquid.
            ZStack {
                // Clear glass alone can't carry text over a bright window, so darken it behind the words.
                Color.black.opacity(0.5 * Double(open) * content)
                if model.message == nil {
                    Glow(v: v)
                        .frame(width: W * 0.8, height: H)
                        .opacity(0.55 * max(0.3, content))
                        .position(x: cx, y: cy)
                }
                Group {
                    switch model.state {
                    case .listening, .finishing:
                        Bars(v: v, dimmed: !listening).position(x: barsX, y: cy)
                        if open > 0 {
                            LiveWordsView(words: words, t: t, left: textRight - textW, right: textRight, midY: cy)
                                .opacity(listening ? 1 : 0.6)
                        }
                    case .message(let t):
                        Text(t).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize().position(x: cx, y: cy)
                    case .hidden:
                        EmptyView()
                    }
                }
                .opacity(content)
            }
            .frame(width: Self.canvas.width, height: h)
            .clipShape(shape(.body))

            // Water-like lighting: bright rim (fading out where the liquid clings to the edge),
            // a glint up top, a caustic along the bottom.
            shape(.body).stroke(LinearGradient(colors: [.white.opacity(0.7), .white.opacity(0.08), .white.opacity(0.35)],
                                          startPoint: .top, endPoint: .bottom), lineWidth: 1)
                .blendMode(.plusLighter)
                .mask(LinearGradient(stops: [.init(color: .clear, location: a / h), .init(color: .white, location: (a + 9) / h)],
                                     startPoint: .top, endPoint: .bottom))
            shape(.highlight).fill(.white.opacity(0.45)).blur(radius: 2.5).blendMode(.plusLighter)
            shape(.caustic).fill(.white.opacity(0.14)).blur(radius: 3).blendMode(.plusLighter)
        }
        .frame(width: Self.canvas.width, height: h)
        .background(
            Color.clear
                .frame(width: Self.canvas.width, height: h)
                .glassEffect(.clear.tint(tint), in: shape(.body))
        )
        // Nothing shows above the edge: on an external display the liquid hangs from the menu bar.
        .mask(VStack(spacing: 0) { Color.clear.frame(height: a); Color.black })
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A borderless panel that may sit over the menu bar (normal windows get pushed below it).
private final class TopPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class HUD: NSObject {
    let model = HUDModel()
    private let panel: TopPanel
    private var hideWork: DispatchWorkItem?
    static let showTime = 0.22   // seconds for the full drip, hidden → pill
    static let hideTime = 0.2    // seconds to draw it back up

    static let wordsAfter = 2.0  // seconds of listening before the pill widens to show words

    // Runs only while something is moving.
    private var link: CADisplayLink?
    private var last = 0.0, listeningSince = 0.0
    private var from: CGFloat = 0, to: CGFloat = 0, t0 = 0.0, duration = 0.0

    override init() {
        panel = TopPanel(contentRect: NSRect(origin: .zero, size: HUDView.canvas),
                         styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        super.init()
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: HUDView(model: model))
        host.sizingOptions = []
        panel.contentView = host
    }

    private func animate(to target: CGFloat) {
        from = model.phase; to = target; t0 = CACurrentMediaTime()
        duration = Double(abs(target - from)) * (target > from ? Self.showTime : Self.hideTime)
    }

    private func run() {
        guard link == nil, let view = panel.contentView else { return }
        last = CACurrentMediaTime()
        let l = view.displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick(_ l: CADisplayLink) {
        let t = CACurrentMediaTime(), dt = min(t - last, 0.05), m = model
        last = t
        m.clock = t
        if m.phase != to {
            let k = duration > 0 ? min(1, (t - t0) / duration) : 1
            m.phase = k < 1 ? from + (to - from) * CGFloat(k) : to
        }
        m.voice += (m.targetVoice - m.voice) * CGFloat(1 - exp(-dt / 0.05))
        m.width.step(to: m.targetWidth, dt: dt, speed: 18)
        m.words.step(t, dt: dt, open: m.state == .listening && t - listeningSince >= Self.wordsAfter)
        let hidden = m.phase == 0 && to == 0
        if hidden { m.state = .hidden; m.words = LiveWords() }
        m.objectWillChange.send()

        let moving = m.phase != to || m.state == .listening || m.voice > 0.005 || m.words.busy
            || !m.width.settled(at: m.targetWidth)
        if hidden || !moving { l.invalidate(); link = nil }
        if hidden { panel.orderOut(nil) }
    }

    func show(_ state: HUDModel.State, hideAfter: Double? = nil) {
        hideWork?.cancel()
        model.state = state
        switch state {
        case .listening: model.level = 0; model.words = LiveWords(); listeningSince = CACurrentMediaTime()
        case .message: model.words.clear()
        case .finishing, .hidden: break
        }
        if !panel.isVisible {
            place()
            model.phase = 0
            model.width = Spring(x: model.targetWidth)
            panel.orderFrontRegardless()
        }
        if to != 1 { animate(to: 1) }
        run()
        if let hideAfter {
            let w = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: w)
        }
    }

    /// Everything heard so far in this take.
    func hear(_ words: [String]) {
        guard model.state == .listening else { return }
        model.words.hear(words, at: CACurrentMediaTime())
    }

    func hide() {
        hideWork?.cancel()
        guard panel.isVisible, to != 0 else { return }
        animate(to: 0)
        run()
    }

    /// Top-centre of the screen with the mouse.
    private func place() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { return }
        let f = screen.frame
        let notch = screen.safeAreaInsets.top
        model.anchorY = notch > 0 ? notch : max(0, f.maxY - screen.visibleFrame.maxY)
        let size = HUDView.canvas
        panel.setFrame(NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height, width: size.width, height: size.height), display: false)
    }
}
