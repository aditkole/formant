import AppKit
import CoreAudio

/// Hidden stress mode: `open -n Formant.app --args --stress N`
/// Drives the real dictation controller (real mic, real speech model, paste disabled) through N
/// random sequences of presses, taps, cancels, duplicate events and audio device changes, including
/// real sample-rate changes on the default input device. After every step the app must return to
/// idle within 8 s. Writes ~/Library/Application Support/Formant/stress.json, then quits.
@MainActor
final class StressTest {
    let iterations: Int
    private var counts: [String: Int] = [:]
    private var failures: [String] = []

    init(iterations: Int) { self.iterations = iterations }

    private func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    private func rssMB() -> Double {
        var info = mach_task_basic_info()
        var n = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &n) } }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
    }

    func run() async {
        let d = Dictation(dryRun: true)
        d.start()
        while !d.isReady { await sleep(0.1) }
        let rate = SampleRateToggler()
        Log.write("stress: start, \(iterations) iterations, sample-rate toggling \(rate.available ? "on" : "unavailable")")
        let rss0 = rssMB()
        let t0 = now()

        for i in 0..<iterations {
            let action = Int.random(in: 0...8)
            let name: String
            switch action {
            case 0:
                name = "hold"
                d.keyDown(); await sleep(.random(in: 0.3...2.0)); d.keyUp()
            case 1:
                name = "tap"
                d.keyDown(); await sleep(.random(in: 0.02...0.2)); d.keyUp()
            case 2:
                name = "cancel"
                d.keyDown(); await sleep(.random(in: 0.05...1.0)); d.cancel("shortcut")
            case 3:
                name = "config-change-mid-take"
                d.keyDown(); await sleep(.random(in: 0.2...0.8))
                d.audioForTest?.simulateConfigurationChange()
                await sleep(.random(in: 0.2...0.8)); d.keyUp()
            case 4:
                name = "config-change-idle"
                d.audioForTest?.simulateConfigurationChange(); await sleep(0.05)
                d.keyDown(); await sleep(0.5); d.keyUp()
            case 5:
                name = "duplicate-events"
                d.keyDown(); d.keyDown(); await sleep(0.4); d.keyUp(); d.keyUp()
            case 6:
                name = "stray-up-and-cancel"
                d.keyUp(); d.cancel("esc"); d.keyDown(); await sleep(0.3); d.keyUp()
            case 7:
                name = "press-while-finishing"
                d.keyDown(); await sleep(0.4); d.keyUp(); d.keyDown(); await sleep(0.1); d.keyUp()
            default:
                name = rate.available ? "real-sample-rate-change-mid-take" : "hold"
                d.keyDown(); await sleep(0.3)
                if rate.available { rate.toggle() }
                await sleep(0.6); d.keyUp()
            }
            counts[name, default: 0] += 1
            // Must settle back to idle.
            let deadline = now() + 8
            while !d.isIdle, now() < deadline { await sleep(0.05) }
            if !d.isIdle {
                failures.append("iteration \(i) (\(name)): not idle after 8 s")
                Log.write("stress: STUCK at iteration \(i) (\(name))")
                break
            }
        }
        rate.restore()
        await sleep(1)
        let result: [String: Any] = [
            "iterations_run": counts.values.reduce(0, +), "by_action": counts, "failures": failures,
            "rss_start_mb": rss0, "rss_end_mb": rssMB(), "secs": now() - t0,
        ]
        let out = History.dir.appendingPathComponent("stress.json")
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: out) }
        Log.write("stress: done, failures=\(failures.count)")
        NSApp.terminate(nil)
    }
}

/// Flips the default input device between two of its supported sample rates — a real
/// configuration change, like plugging in a headset — and puts the original back afterwards.
final class SampleRateToggler {
    private var device = AudioObjectID(0)
    private var original: Float64 = 0
    private var rates: [Float64] = []
    var available: Bool { rates.count >= 2 }

    init() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr else { return }
        original = current() ?? 0
        addr.mSelector = kAudioDevicePropertyAvailableNominalSampleRates
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &ranges) == noErr else { return }
        rates = Array(Set(ranges.map(\.mMinimum).filter { [44100, 48000].contains($0) })).sorted()
    }

    private func current() -> Float64? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }

    private func set(_ r: Float64) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = r
        let st = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &v)
        Log.write("stress: input sample rate → \(Int(r)) (status \(st))")
    }

    func toggle() {
        guard available, let cur = current() else { return }
        set(rates.first { $0 != cur } ?? rates[0])
    }

    func restore() { if available, original > 0, current() != original { set(original) } }
}
