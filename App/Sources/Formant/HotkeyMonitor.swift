import AppKit
import CoreGraphics

/// Watches one modifier key with a listen-only event tap (never blocks or swallows events).
/// Hold = push-to-talk. Any other key pressed while held means it was a shortcut, so the take is dropped.
/// Esc cancels.
final class HotkeyMonitor {
    struct Key: Equatable {
        let code: Int64; let flag: CGEventFlags; let name: String; let id: String
        static func == (a: Key, b: Key) -> Bool { a.id == b.id }
    }
    static let choices: [Key] = [
        Key(code: 61, flag: .maskAlternate, name: "Right Option", id: "ropt"),
        Key(code: 54, flag: .maskCommand, name: "Right Command", id: "rcmd"),
    ]

    var key: Key
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    var onCancel: ((_ reason: String) -> Void)?
    var onNeedsRelaunch: (() -> Void)?
    private(set) var isRunning = false

    private var tap: CFMachPort?
    private var held = false
    private var retryTimer: Timer?

    init(key: Key) { self.key = key }

    /// Forget a held key (used when the release was never delivered).
    func resetHeld() { held = false }

    /// Creates the tap; if Input Monitoring isn't granted yet, keeps retrying every 2 s.
    func start() {
        if install() { Log.write("hotkey: armed (\(key.name))"); return }
        Log.write("hotkey: event tap unavailable (Input Monitoring granted: \(CGPreflightListenEventAccess())); retrying")
        retryTimer?.invalidate()
        var grantedSince: Date?
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if self.install() { Log.write("hotkey: event tap created"); t.invalidate(); return }
            // Permission granted but the tap still fails: macOS sometimes only applies it after a relaunch.
            if CGPreflightListenEventAccess() {
                if grantedSince == nil { grantedSince = Date() }
                if Date().timeIntervalSince(grantedSince!) > 6 { t.invalidate(); self.onNeedsRelaunch?() }
            }
        }
    }

    private func install() -> Bool {
        guard tap == nil else { return true }
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue) | (CGEventMask(1) << CGEventType.keyDown.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            let m = Unmanaged<HotkeyMonitor>.fromOpaque(refcon!).takeUnretainedValue()
            m.handle(type, event)
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: cb, userInfo: me) else { return false }
        tap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        isRunning = true
        return true
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        switch type {
        case .flagsChanged where code == key.code:
            let down = event.flags.contains(key.flag)
            if down, !held { held = true; onDown?() }
            else if !down, held { held = false; onUp?() }
        case .flagsChanged where held:
            break   // other modifiers pressed alongside are fine (e.g. Shift for a future raw mode)
        case .keyDown where held:
            held = false
            onCancel?(code == 53 ? "esc" : "shortcut")
        case .keyDown where code == 53:
            onCancel?("esc")
        default:
            break
        }
    }
}
