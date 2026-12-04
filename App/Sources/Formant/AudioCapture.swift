import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

/// Mic capture through a raw input-only AUHAL unit bound to one specific device.
///
/// Why not AVAudioEngine: it brings up the system's default devices when it starts, and with
/// Bluetooth headphones connected that forced them into the low-quality call profile (measured:
/// WH-1000XM4 output dropped 44.1 → 16 kHz on every take) even when recording from the built-in
/// mic. An input-only AUHAL never touches output or any other device.
///
/// - Idle: the unit is initialized but not started, so the orange mic dot stays off. A Bluetooth
///   mic (only used when it's the sole option) is not even initialized until key-down, and is
///   released right after the take.
/// - Device changes (sample rate, device unplugged, default changed) rebuild the unit; mid-take
///   the take keeps recording on the new unit.
final class AudioCapture: @unchecked Sendable {
    private let converter: Converter
    private let onBuffer: (AVAudioPCMBuffer) -> Void
    private let onLevel: (Float) -> Void
    private let ctl = DispatchQueue(label: "audio.control", qos: .userInteractive)
    private let work = DispatchQueue(label: "audio.work", qos: .userInteractive)   // conversion off the IO thread

    // Owned by `ctl`.
    private var unit: AudioUnit?
    private var running = false
    private var needsRebuild = true
    private(set) var device: AudioDevices.Choice?
    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    // Read on the IO thread; written on `ctl` while the unit is stopped.
    private var clientFormat: AVAudioFormat?
    private var generation = 0

    // Shared with the IO/work threads; guarded by `lock`.
    private let lock = NSLock()
    private var capturing = false
    private var tailTarget: Double?
    private var tailDone: ((Double) -> Void)?
    private var firstSampleHost: Double?
    private var lastLevelAt = 0.0
    private var activeGeneration = 0
    private var peak: Float = 0   // loudest RMS (per buffer) this take, for diagnosing silent takes

    init(analyzerFormat: AVAudioFormat, onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onLevel: @escaping (Float) -> Void) {
        converter = Converter(to: analyzerFormat)
        self.onBuffer = onBuffer
        self.onLevel = onLevel
        AudioDevices.observeChanges { [weak self] in self?.devicesChanged() }
        ctl.async { [self] in prepareWhileIdle() }
    }

    deinit {
        if let u = unit { AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u) }
    }

    // MARK: Unit lifecycle (on `ctl`)

    private func check(_ st: OSStatus, _ what: String) -> Bool {
        if st != noErr { Log.write("audio: \(what) failed (\(st))") }
        return st == noErr
    }

    private func teardown() {
        for (id, addr, block) in deviceListeners {
            var a = addr
            AudioObjectRemovePropertyListenerBlock(id, &a, ctl, block)
        }
        deviceListeners = []
        if let u = unit {
            if running { AudioOutputUnitStop(u) }
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
        }
        unit = nil
        running = false
        device = nil
    }

    /// Get ready for the next key-down — but never for a Bluetooth mic (initializing one switches
    /// the headphones into call mode); that one is opened only while recording.
    private func prepareWhileIdle() {
        guard !lock.withLock({ capturing }) else { return }
        guard let c = AudioDevices.choose(), !c.isBluetooth else { teardown(); needsRebuild = true; return }
        if c != device { needsRebuild = true }
        _ = rebuildIfNeeded()
    }

    private func rebuildIfNeeded() -> Bool {
        if !needsRebuild, unit != nil { return true }
        teardown()
        guard let choice = AudioDevices.choose() else { Log.write("audio: no input device"); return false }

        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { Log.write("audio: no AUHAL component"); return false }
        var newUnit: AudioUnit?
        guard check(AudioComponentInstanceNew(comp, &newUnit), "create unit"), let u = newUnit else { return false }

        var one: UInt32 = 1, zero: UInt32 = 0
        var dev = choice.id
        var ok = check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4), "enable input")
        ok = ok && check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4), "disable output")
        ok = ok && check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev,
                                              UInt32(MemoryLayout<AudioDeviceID>.size)), "select \(choice.name)")
        var hw = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        ok = ok && check(AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size), "read device format")
        guard ok, hw.mSampleRate > 0, let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hw.mSampleRate, channels: 1, interleaved: false) else {
            AudioComponentInstanceDispose(u); return false
        }
        var client = fmt.streamDescription.pointee
        ok = check(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size), "set client format")
        var cb = AURenderCallbackStruct(inputProc: lowkeyInputProc, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        ok = ok && check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb,
                                              UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set input callback")
        ok = ok && check(AudioUnitInitialize(u), "initialize")
        guard ok else { AudioComponentInstanceDispose(u); return false }

        generation += 1
        clientFormat = fmt
        unit = u
        device = choice
        needsRebuild = false
        listen(to: choice.id)
        Log.write("audio: input ready on \(choice.name)\(choice.isBluetooth ? " (Bluetooth; opened only while recording)" : "") — \(Int(hw.mSampleRate)) Hz")
        return true
    }

    /// Rebuild when the bound device changes rate or disappears.
    private func listen(to id: AudioObjectID) {
        for sel in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyStreamConfiguration] {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeWildcard, mElement: kAudioObjectPropertyElementWildcard)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.configurationChanged() }
            if AudioObjectAddPropertyListenerBlock(id, &a, ctl, block) == noErr { deviceListeners.append((id, a, block)) }
        }
    }

    private func configurationChanged() {
        ctl.async { [self] in
            Log.write("audio: device configuration changed")
            needsRebuild = true
            if lock.withLock({ capturing }) { _ = startUnit() } else { prepareWhileIdle() }
        }
    }

    private func devicesChanged() {
        ctl.async { [self] in
            let c = AudioDevices.choose()
            guard c != device || unit == nil else { return }
            Log.write("audio: preferred input → \(c?.name ?? "none")\(c?.isBluetooth == true ? " (Bluetooth)" : "")")
            needsRebuild = true
            prepareWhileIdle()   // a take in progress keeps its mic; the switch happens after it
        }
    }

    func refreshDevice() { devicesChanged() }

    /// (Re)builds if needed and starts. On `ctl`.
    private func startUnit() -> Error? {
        if let c = AudioDevices.choose(), c != device { needsRebuild = true }
        for attempt in 0..<2 {
            if attempt > 0 { needsRebuild = true }
            if needsRebuild, running, let u = unit { AudioOutputUnitStop(u); running = false }
            guard rebuildIfNeeded(), let u = unit else { continue }
            lock.withLock { activeGeneration = generation }
            if running { return nil }
            if check(AudioOutputUnitStart(u), "start (attempt \(attempt + 1))") { running = true; return nil }
        }
        return NSError(domain: "Formant", code: 3, userInfo: [NSLocalizedDescriptionKey: "Microphone unavailable"])
    }

    private func stopUnit() {
        if let u = unit, running { AudioOutputUnitStop(u) }
        running = false
        if device?.isBluetooth == true {
            teardown(); needsRebuild = true   // release the headset mic so the headphones return to full quality
        } else if needsRebuild {
            prepareWhileIdle()
        }
    }

    // MARK: IO thread

    fileprivate func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ ts: UnsafePointer<AudioTimeStamp>,
                            _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        let (live, gen) = lock.withLock { (capturing, activeGeneration) }
        guard live, gen == generation, let u = unit, let fmt = clientFormat,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return noErr }
        buf.frameLength = frames
        let st = AudioUnitRender(u, flags, ts, bus, frames, buf.mutableAudioBufferList)
        guard st == noErr else { return st }
        let host = ts.pointee.mFlags.contains(.hostTimeValid) ? AVAudioTime.seconds(forHostTime: ts.pointee.mHostTime) : now()
        work.async { [self] in process(buf, host) }
        return noErr
    }

    private func process(_ buf: AVAudioPCMBuffer, _ host: Double) {
        let end = host + Double(buf.frameLength) / buf.format.sampleRate
        lock.lock()
        guard capturing else { lock.unlock(); return }
        if firstSampleHost == nil { firstSampleHost = host }
        var finished: ((Double) -> Void)?
        if let target = tailTarget, end >= target { capturing = false; finished = tailDone; tailDone = nil }
        let t = now()
        let sendLevel = t - lastLevelAt > 0.05
        if sendLevel { lastLevelAt = t }
        lock.unlock()

        if let c = converter.convert(buf) { onBuffer(c) }
        if let ch = buf.floatChannelData, buf.frameLength > 0 {
            var sum: Float = 0
            let n = Int(buf.frameLength)
            for i in 0..<n { sum += ch[0][i] * ch[0][i] }
            let rms = (sum / Float(n)).squareRoot()
            lock.withLock { peak = max(peak, rms) }
            if sendLevel { onLevel(rms) }
        }
        finished?(now())
    }

    // MARK: Public API

    /// Starts capturing; completion gets the time the unit was running.
    func start(completion: @escaping (Result<Double, Error>) -> Void) {
        lock.withLock { capturing = true; tailTarget = nil; tailDone = nil; firstSampleHost = nil; peak = 0 }
        ctl.async { [self] in
            if let err = startUnit() {
                lock.withLock { capturing = false }
                completion(.failure(err))
            } else {
                completion(.success(now()))
            }
        }
    }

    var firstSampleTime: Double? { lock.withLock { firstSampleHost } }
    var peakLevel: Float { lock.withLock { peak } }

    /// Keep capturing until a buffer ends past `keyUp` (or 300 ms), then stop. `completion` runs exactly once.
    func stop(after keyUp: Double, completion: @escaping (Double) -> Void) {
        let once = NSLock()
        var called = false
        let finish: (Double) -> Void = { [self] t in
            let first = once.withLock { () -> Bool in if called { return false }; called = true; return true }
            guard first else { return }
            ctl.async { [self] in stopUnit() }
            completion(t)
        }
        let alreadyStopped = lock.withLock { () -> Bool in
            if !capturing { return true }
            tailTarget = keyUp; tailDone = finish
            return false
        }
        if alreadyStopped { finish(now()); return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [self] in
            let pending = lock.withLock { () -> ((Double) -> Void)? in
                let p = tailDone; tailDone = nil; capturing = false; return p
            }
            pending?(now())
        }
    }

    func cancel() {
        lock.withLock { capturing = false; tailTarget = nil; tailDone = nil }
        ctl.async { [self] in stopUnit() }
    }

    /// Test hook: behave as if the device's configuration changed.
    func simulateConfigurationChange() { configurationChanged() }
}

private func lowkeyInputProc(_ refCon: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                             _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                             _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    Unmanaged<AudioCapture>.fromOpaque(refCon).takeUnretainedValue().render(flags, ts, bus, frames)
}
