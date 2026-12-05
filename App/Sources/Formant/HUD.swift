import AppKit
import SwiftUI

/// Liquid Glass droplet that drips out of the notch (or the bottom of the menu bar).
///
/// One `phase` from 0 (hidden) to 1 (pill) drives the whole thing, frame by frame:
/// a thin film of liquid spreads along the edge and sags into a curly-brace meniscus, gathers into a
/// bead that stretches down on a neck, pinches off (the leftover drip snaps back up), and the free
/// drop flattens into the pill with a wobble. Hiding runs the same film backwards.
@MainActor
final class HUDModel: ObservableObject {
    enum State: Equatable { case hidden, listening, finishing, message(String) }
    @Published var state: State = .hidden
    @Published var level: Float = 0
    @Published var phase: CGFloat = 0
    @Published var anchorY: CGFloat = 32   // bottom of the notch / menu bar, from the screen top
}

/// Cool-to-warm "aurora" palette that gives the glass some colour.
private enum Aurora {
    static let cyan = Color(red: 0.36, green: 0.82, blue: 1.0)
    static let violet = Color(red: 0.62, green: 0.48, blue: 1.0)
    static let pink = Color(red: 1.0, green: 0.44, blue: 0.72)
    static let gradient = LinearGradient(colors: [cyan, violet, pink], startPoint: .leading, endPoint: .trailing)
}

/// Speech RMS (≈ 0.005–0.1) mapped to 0…1 on a perceptual curve.
private func voice(_ level: Float) -> CGFloat { CGFloat(min(1, sqrt(max(0, level)) * 3.2)) }

private struct Bars: View {
    let level: Float
    let dimmed: Bool
    private let weights: [CGFloat] = [0.45, 0.8, 1.0, 0.7, 0.4]

    var body: some View {
        let v = voice(level)
        HStack(spacing: 3.5) {
            ForEach(weights.indices, id: \.self) { i in
                Capsule().frame(width: 3.5, height: 4 + 13 * v * weights[i])
            }
        }
        .foregroundStyle(Aurora.gradient)
        .opacity(dimmed ? 0.4 : 1)
        .shadow(color: Aurora.violet.opacity(0.35 + 0.45 * Double(v)), radius: 3 + 4 * v)
        .frame(height: 18)
        .animation(.easeOut(duration: 0.12), value: v)
    }
}

/// Soft coloured light inside the glass that blooms as you talk.
private struct Glow: View {
    let level: Float
    var body: some View {
        let v = voice(level)
        Capsule()
            .fill(Aurora.gradient)
            .opacity(0.22 + 0.38 * Double(v))
            .blur(radius: 10)
            .scaleEffect(x: 0.7 + 0.25 * v, y: 0.55 + 0.25 * v)
            .animation(.easeOut(duration: 0.18), value: v)
    }
}

private func clamp01(_ x: CGFloat) -> CGFloat { min(max(x, 0), 1) }
private func seg(_ p: CGFloat, _ p0: CGFloat, _ p1: CGFloat) -> CGFloat { clamp01((p - p0) / (p1 - p0)) }
private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
private func smooth(_ t: CGFloat) -> CGFloat { t * t * (3 - 2 * t) }
private func easeOut(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }

/// Where the liquid is at a given phase. Everything is mirror-symmetric about the centre line, so the
/// outline is just a half-width per height:
/// - `film`: liquid clinging to the edge, `S` wide at the edge and thinning as `S·e^(−depth/λ)` below
///   it. That decay gives the concave shoulders of a meniscus (the curly-brace look) and the neck.
/// - `bulb`: the drop, an ellipse (`squash` 0) that flattens into a capsule (`squash` 1), centred
///   `d` below the edge.
private struct Liquid {
    var S: CGFloat = 0, lam: CGFloat = 2, d: CGFloat = 1, A: CGFloat = 0, B: CGFloat = 0, squash: CGFloat = 0

    static func at(_ p: CGFloat, W: CGFloat, H: CGFloat) -> Liquid {
        var g = Liquid()
        if p < 0.25 {            // a film spreads along the edge and sags into a brace
            let t = easeOut(seg(p, 0, 0.25))
            g.S = 50 * t; g.lam = 2 + 2.5 * t; g.A = 7 * t; g.B = 7 * t; g.d = 1 + 4 * t
        } else if p < 0.55 {     // it gathers into a bead that stretches down on a neck
            let t = smooth(seg(p, 0.25, 0.55))
            g.S = lerp(50, 30, t); g.lam = lerp(4.5, 4, t); g.A = lerp(7, 15, t); g.B = lerp(7, 18, t); g.d = lerp(5, 27, t)
        } else if p < 0.66 {     // the neck thins and snaps; the drop falls a touch and rounds up
            let t = pow(seg(p, 0.55, 0.66), 2)
            g.S = lerp(30, 0, t); g.lam = lerp(4, 1.2, t); g.A = lerp(15, 16.5, t); g.B = lerp(18, 15.5, t); g.d = lerp(27, 30, t)
        } else {                 // the free drop spreads into the pill, wobbling as it settles
            let s = seg(p, 0.66, 1), e = easeOut(s)
            let wob = 0.08 * sin(2 * .pi * 2 * s) * (1 - s) * (1 - s)
            g.A = lerp(16.5, W / 2, e) * (1 + wob); g.B = lerp(15.5, H / 2, e) * (1 - wob)
            g.d = lerp(30, 12 + H / 2, e); g.squash = e; g.S = 0
        }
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

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(W, H) }
        set { W = newValue.first; H = newValue.second }
    }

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
            p.addEllipse(in: CGRect(x: cx - g.A * 0.68, y: cy - g.B * 0.76, width: g.A * 0.6, height: g.B * 0.36))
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
            Self.addProfile(&p, cx: cx, ys: ys) { g.bulb($0, cy) }
        }
        return p
    }
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel
    static let canvas = CGSize(width: 420, height: 120)

    private var message: String? { if case .message(let t) = model.state { return t }; return nil }

    var body: some View {
        let a = model.anchorY, p = model.phase
        let cx = Self.canvas.width / 2
        let fullW: CGFloat = message.map { min(380, CGFloat($0.count) * 6.6 + 34) } ?? 84
        let fullH: CGFloat = 34
        let listening = model.state == .listening
        let v = listening ? voice(model.level) : 0
        let W = fullW + 5 * v, H = fullH + 2 * v
        let cy = a + Liquid.at(p, W: W, H: H).d
        let shape = { (part: Droplet.Part) in Droplet(part: part, cx: cx, a: a, phase: p, W: W, H: H) }
        let content = Double(smooth(seg(p, 0.72, 0.92)))
        let tint = Aurora.cyan.opacity(0.04 + 0.08 * Double(v))   // barely-there water tint
        let h = Self.canvas.height

        ZStack {
            // Coloured light inside the drop + the bars / message, clipped to the liquid.
            ZStack {
                if message == nil {
                    Glow(level: listening ? model.level : 0)
                        .frame(width: fullW * 0.8, height: fullH)
                        .opacity(0.55 * max(0.3, content))
                        .position(x: cx, y: cy)
                }
                Group {
                    switch model.state {
                    case .listening, .finishing:
                        Bars(level: listening ? model.level : 0, dimmed: model.state == .finishing)
                    case .message(let t):
                        Text(t).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                    case .hidden:
                        EmptyView()
                    }
                }
                .position(x: cx, y: cy)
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
        .animation(.spring(response: 0.22, dampingFraction: 0.6), value: v)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: fullW)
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
    static let showTime = 0.6    // seconds for the full drip, hidden → pill
    static let hideTime = 0.42   // seconds to draw it back up

    // Phase animation, stepped once per display refresh only while it runs.
    private var link: CADisplayLink?
    private var from: CGFloat = 0, to: CGFloat = 0, t0: CFTimeInterval = 0, duration: Double = 0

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
        if link == nil, let view = panel.contentView {
            let l = view.displayLink(target: self, selector: #selector(tick(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        }
    }

    @objc private func tick(_ l: CADisplayLink) {
        let k = duration > 0 ? min(1, (CACurrentMediaTime() - t0) / duration) : 1
        var tr = Transaction()
        tr.disablesAnimations = true
        withTransaction(tr) { model.phase = from + (to - from) * CGFloat(k) }
        guard k >= 1 else { return }
        l.invalidate(); link = nil
        if to == 0 { panel.orderOut(nil); model.state = .hidden }
    }

    func show(_ state: HUDModel.State, hideAfter: Double? = nil) {
        hideWork?.cancel()
        if state == .listening { model.level = 0 }
        model.state = state
        if !panel.isVisible {
            place()
            model.phase = 0
            panel.orderFrontRegardless()
        }
        if to != 1 || model.phase < 1 { animate(to: 1) }
        if let hideAfter {
            let w = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: w)
        }
    }

    func hide() {
        hideWork?.cancel()
        guard panel.isVisible, to != 0 || link == nil else { return }
        animate(to: 0)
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
