import AppKit
import SwiftUI

/// Liquid Glass droplet that drips out of the notch.
///
/// Two glass shapes live in one `GlassEffectContainer`, which melts glass together when shapes are
/// close: a small bead hanging under the notch, and the pill. Showing: the bead swells, the pill
/// stretches down out of it (still fused, like a drop forming), then the bead retracts and the pill
/// pinches off with a little bounce. Hiding plays it backwards: the pill is sucked back up into the
/// notch. On a screen without a notch it drips from the bottom of the menu bar.
@MainActor
final class HUDModel: ObservableObject {
    enum State: Equatable { case hidden, listening, finishing, message(String) }
    enum Drop: Int { case gone, bead, drip, free }
    @Published var state: State = .hidden
    @Published var level: Float = 0
    @Published var drop: Drop = .gone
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

/// One continuous liquid outline. The drop is a round blob (`squash` 0) that flattens into the pill
/// (`squash` 1). While `neck` > 0.8 a liquid bridge joins it to the notch: wide where it clings to
/// the notch, pinched in the middle, flaring smoothly into the drop. When the neck snaps, the pill
/// is free and the leftover drip (`tip`) pulls back up. Everything animates, so springs between
/// stages make it swell, stretch, pinch off and wobble like water.
private struct Droplet: Shape {
    enum Part { case body, highlight, caustic }
    var part: Part = .body
    var cx: CGFloat, a: CGFloat, stalk: CGFloat
    var top: CGFloat, w: CGFloat, h: CGFloat, neck: CGFloat, tip: CGFloat, squash: CGFloat

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>>> {
        get { .init(.init(top, w), .init(.init(h, neck), .init(tip, squash))) }
        set {
            top = newValue.first.first; w = newValue.first.second
            h = newValue.second.first.first; neck = newValue.second.first.second
            tip = newValue.second.second.first; squash = newValue.second.second.second
        }
    }

    /// Drop outline, clockwise on screen starting at the top: an ellipse blended toward a capsule.
    private func outline() -> [CGPoint] {
        let A = max(w, 4) / 2, B = max(h, 4) / 2
        let c = CGPoint(x: cx, y: top + B)
        let capR = min(A, B), sx = max(0, A - capR)
        let n = 240
        return (0..<n).map { i in
            let u = -CGFloat.pi / 2 + 2 * .pi * CGFloat(i) / CGFloat(n)
            let th = atan2(B * sin(u), A * cos(u))
            let dc = cos(th), ds = sin(th)
            let rEll = A * B / ((B * dc) * (B * dc) + (A * ds) * (A * ds)).squareRoot()
            let rCap: CGFloat
            if abs(ds) > 1e-6, abs(capR / abs(ds) * dc) <= sx { rCap = capR / abs(ds) }
            else { let k = sx * abs(dc); rCap = k + max(0, k * k - sx * sx + capR * capR).squareRoot() }
            let r = rEll + (rCap - rEll) * min(max(squash, 0), 1.2)
            return CGPoint(x: c.x + r * dc, y: c.y + r * ds)
        }
    }

    private static func unit(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let l = max((x * x + y * y).squareRoot(), 1e-6); return CGPoint(x: x / l, y: y / l)
    }

    func path(in rect: CGRect) -> Path {
        let w = max(w, 4), h = max(h, 4)
        var p = Path()
        switch part {
        case .highlight:   // specular glint, upper left
            p.addEllipse(in: CGRect(x: cx - w * 0.34, y: top + h * 0.12, width: w * 0.3, height: h * 0.18))
            return p
        case .caustic:     // light focused through the drop onto its lower edge
            p.addEllipse(in: CGRect(x: cx - w * 0.28, y: top + h * 0.7, width: w * 0.56, height: h * 0.18))
            return p
        case .body: break
        }
        let pts = outline()
        let jx = min(max(neck, 0) + 4, w / 2 * 0.85)   // half-width where the bridge meets the drop
        if neck > 0.8,
           let iR = pts.indices.first(where: { pts[$0].x >= cx + jx }),
           let iL = pts.indices.last(where: { pts[$0].x <= cx - jx }),
           iR > 0, iL > iR, iL + 1 < pts.count + 1 {
            let L = pts[iL], R = pts[iR]
            let y0 = min(a, min(L.y, R.y)) - 6           // clings to the notch, hidden behind it
            let span = max(6, min(L.y, R.y) - y0)
            let k1 = span * 0.6, k2 = min(span * 0.6, jx * 0.9)
            let dL = Self.unit(pts[iL - 1].x - L.x, pts[iL - 1].y - L.y)
            let nR = pts[(iR + 1) % pts.count]
            let dR = Self.unit(R.x - nR.x, R.y - nR.y)
            p.move(to: CGPoint(x: cx - stalk, y: y0))
            p.addCurve(to: L, control1: CGPoint(x: cx - stalk, y: y0 + k1), control2: CGPoint(x: L.x - dL.x * k2, y: L.y - dL.y * k2))
            for idx in stride(from: iL - 1, through: iR, by: -1) { p.addLine(to: pts[idx]) }
            p.addCurve(to: CGPoint(x: cx + stalk, y: y0), control1: CGPoint(x: R.x + dR.x * k2, y: R.y + dR.y * k2), control2: CGPoint(x: cx + stalk, y: y0 + k1))
            p.closeSubpath()
        } else {
            p.addLines(pts); p.closeSubpath()
            if tip > 0.5 {   // the leftover drip, pulling back into the notch
                let y0 = a - 6, end = a + tip, tw = stalk * 0.7
                p.move(to: CGPoint(x: cx - tw, y: y0))
                p.addCurve(to: CGPoint(x: cx, y: end), control1: CGPoint(x: cx - tw * 0.3, y: a + tip * 0.3), control2: CGPoint(x: cx - 3, y: end))
                p.addCurve(to: CGPoint(x: cx + tw, y: y0), control1: CGPoint(x: cx + 3, y: end), control2: CGPoint(x: cx + tw * 0.3, y: a + tip * 0.3))
                p.closeSubpath()
            }
        }
        return p
    }
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel
    static let canvas = CGSize(width: 420, height: 120)

    private var message: String? { if case .message(let t) = model.state { return t }; return nil }

    var body: some View {
        let a = model.anchorY
        let cx = Self.canvas.width / 2
        let fullW: CGFloat = message.map { min(380, CGFloat($0.count) * 6.6 + 34) } ?? 84
        let fullH: CGFloat = 34
        let listening = model.state == .listening
        let v = listening ? voice(model.level) : 0

        // (top, width, height, neck, tip, squash) per stage.
        let g: (top: CGFloat, w: CGFloat, h: CGFloat, neck: CGFloat, tip: CGFloat, squash: CGFloat) = switch model.drop {
        case .gone: (a - 18, 22, 14, 6, 0, 0)                            // hidden in the notch
        case .bead: (a - 10, 34, 28, 9, 0, 0)                            // swelling out of the notch
        case .drip: (a + 14, 40, 36, 2.5, 16, 0)                         // round drop on a thin neck
        case .free: (a + 12, fullW + 5 * v, fullH + 2 * v, -4, -2, 1)    // snapped off, flattens to a pill
        }
        let shape = { (part: Droplet.Part) in
            Droplet(part: part, cx: cx, a: a, stalk: 14, top: g.top, w: g.w, h: g.h, neck: g.neck, tip: g.tip, squash: g.squash)
        }
        let showContent = model.drop == .drip || model.drop == .free
        let tint = Aurora.cyan.opacity(0.04 + 0.08 * Double(v))   // barely-there water tint

        ZStack {
            // Coloured light inside the drop + the bars / message, clipped to the liquid.
            ZStack {
                if message == nil {
                    Glow(level: listening ? model.level : 0)
                        .frame(width: fullW * 0.8, height: fullH)
                        .opacity(0.55)
                        .position(x: cx, y: g.top + g.h / 2)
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
                .position(x: cx, y: g.top + g.h / 2)
                .opacity(showContent ? 1 : 0)
                .animation(showContent ? .easeOut(duration: 0.14).delay(0.04) : .easeIn(duration: 0.05), value: showContent)
            }
            .frame(width: Self.canvas.width, height: Self.canvas.height)
            .clipShape(shape(.body))

            // Water-like lighting: bright rim, a glint up top, a caustic along the bottom.
            shape(.body).stroke(LinearGradient(colors: [.white.opacity(0.7), .white.opacity(0.08), .white.opacity(0.35)],
                                          startPoint: .top, endPoint: .bottom), lineWidth: 1)
                .blendMode(.plusLighter)
            shape(.highlight).fill(.white.opacity(0.45)).blur(radius: 2.5).blendMode(.plusLighter)
            shape(.caustic).fill(.white.opacity(0.14)).blur(radius: 3).blendMode(.plusLighter)
        }
        .frame(width: Self.canvas.width, height: Self.canvas.height)
        .background(
            Color.clear
                .frame(width: Self.canvas.width, height: Self.canvas.height)
                .glassEffect(.clear.tint(tint), in: shape(.body))
        )
        .opacity(model.drop == .gone ? 0 : 1)
        .animation(.spring(response: 0.22, dampingFraction: 0.6), value: v)
        .animation(.spring(response: 0.26, dampingFraction: 0.52), value: model.drop)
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
final class HUD {
    let model = HUDModel()
    private let panel: TopPanel
    private var hideWork: DispatchWorkItem?
    private var steps: [DispatchWorkItem] = []

    init() {
        panel = TopPanel(contentRect: NSRect(origin: .zero, size: HUDView.canvas),
                         styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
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

    /// Run droplet stages one after another (cancelling any sequence in flight).
    private func sequence(_ stages: [(Double, () -> Void)]) {
        steps.forEach { $0.cancel() }
        steps = stages.map { delay, f in
            let w = DispatchWorkItem(block: f)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
            return w
        }
    }

    func show(_ state: HUDModel.State, hideAfter: Double? = nil) {
        hideWork?.cancel()
        if state == .listening { model.level = 0 }
        model.state = state
        if !panel.isVisible || model.drop == .gone {
            place()
            model.drop = .gone
            panel.orderFrontRegardless()
            sequence([(0.01, { self.model.drop = .bead }), (0.06, { self.model.drop = .drip }), (0.17, { self.model.drop = .free })])
        } else if model.drop != .free {
            sequence([(0.0, { self.model.drop = .drip }), (0.09, { self.model.drop = .free })])
        }
        if let hideAfter {
            let w = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: w)
        }
    }

    func hide() {
        hideWork?.cancel()
        guard panel.isVisible else { return }
        sequence([
            (0.0, { self.model.drop = .drip }),    // bead regrows, pill rises and fuses with it
            (0.07, { self.model.drop = .bead }),   // pill sucked into the bead
            (0.14, { self.model.drop = .gone }),   // bead retracts into the notch
            (0.4, { if self.model.drop == .gone { self.panel.orderOut(nil); self.model.state = .hidden } }),
        ])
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
