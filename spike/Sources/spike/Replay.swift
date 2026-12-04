import AVFoundation
import Foundation
import FoundationModels

/// Replays WAV files into the analyzer at real-time pace, as if they were live mic input,
/// then measures "key-up" (end of audio) to final text.
struct Replay {
    var files: [String]
    var longLived = true
    var fast = false
    var speed = 1.0
    var fmConcurrent = false
    var cleanup = false
    var manifest: [String: [String: Any]] = [:]

    static let fmProbeText = "so um I was thinking that we we should probably move the the meeting to thursday " +
        "because uh half the team is out on wednesday and like nobody wants to present to an empty room " +
        "can you check if the big conference room is free at two"

    func loadChunks(_ path: String, to format: AVAudioFormat) throws -> [AVAudioPCMBuffer] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let conv = Converter(to: format)
        let chunkFrames = AVAudioFrameCount(file.processingFormat.sampleRate / 10)  // 100 ms, like a mic callback
        var out: [AVAudioPCMBuffer] = []
        while file.framePosition < file.length {
            let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames)!
            try file.read(into: b, frameCount: chunkFrames)
            if b.frameLength == 0 { break }
            if let c = conv.convert(b) { out.append(c) }
        }
        return out
    }

    func run() async throws {
        let locale = Locale(identifier: "en-US")
        try await StreamingASR.installAssetsIfNeeded(locale: locale)

        var fmBaseline: [Double] = []
        if fmConcurrent || cleanup {
            guard Cleanup.available else { print("Apple Intelligence model unavailable"); return }
            _ = await Cleanup.run(Self.fmProbeText)  // cold
            for _ in 0..<3 { fmBaseline.append(await Cleanup.run(Self.fmProbeText).secs) }
            print("FM cleanup of the probe paragraph, alone: p50 \(ms(percentile(fmBaseline, 0.5)))")
        }

        var shared: StreamingASR?
        if longLived {
            let a = try await StreamingASR(locale: locale, fast: fast)
            print("Analyzer startup (once): create \(ms(a.timings.create)), prepare \(ms(a.timings.prepare)), start \(ms(a.timings.start))")
            // Warm-up take so the first measured take isn't a cold one.
            if let first = files.first {
                for c in try loadChunks(first, to: a.format).prefix(30) { a.feed(c) }
                _ = try await a.finalizeAll(finish: false)
            }
            shared = a
        }

        var rows: [(dur: Double, lat: Double, wer: Double?)] = []
        for path in files {
            let id = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let tDown = now()
            let asr: StreamingASR
            if let shared { asr = shared } else { asr = try await StreamingASR(locale: locale, fast: fast) }
            let startup = now() - tDown
            let chunks = try loadChunks(path, to: asr.format)
            let dur = chunks.reduce(0.0) { $0 + Double($1.frameLength) } / asr.format.sampleRate
            let takeStart = asr.position

            var session: LanguageModelSession?
            if cleanup { session = Cleanup.session(); session?.prewarm() }

            // Background cleanup load while audio streams (Phase 3 depends on this).
            var fmLat: [Double] = []
            let fmTask: Task<[Double], Never>? = fmConcurrent ? Task.detached {
                var l: [Double] = []
                while !Task.isCancelled { l.append(await Cleanup.run(Self.fmProbeText).secs) }
                return l
            } : nil

            // Real-time paced feed.
            let t0 = now()
            var fedSecs = 0.0
            for c in chunks {
                fedSecs += Double(c.frameLength) / asr.format.sampleRate
                let due = t0 + fedSecs / speed
                let wait = due - now()
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                asr.feed(c)
            }
            let tUp = now()
            fmTask?.cancel()
            let (finRet, ready) = try await asr.finalizeAll(finish: !longLived)
            let text = await asr.log.text(from: takeStart)
            let lat = ready - tUp
            if let fmTask { fmLat = await fmTask.value }

            var cleanSecs: Double?
            var cleaned: String?
            if cleanup, let session {
                let r = await Cleanup.run(text, session: session)
                cleanSecs = r.secs; cleaned = r.text ?? "[error: \(r.error ?? "?")] → raw"
            }

            let ref = manifest[id]?["ref"] as? String
            let w = ref.map { wer(ref: $0, hyp: text) }
            rows.append((dur, lat, w))
            var line = String(format: "%@  %5.1f s audio  up→final %4.0f ms (finalize %4.0f)", id.padding(toLength: 16, withPad: " ", startingAt: 0), dur, lat * 1000, (finRet - tUp) * 1000)
            if !longLived { line += String(format: "  startup %4.0f ms", startup * 1000) }
            if let w { line += String(format: "  WER %4.1f%%", w * 100) }
            if let cleanSecs { line += "  cleanup \(ms(cleanSecs))" }
            if !fmLat.isEmpty { line += "  FM during ASR: \(fmLat.count) runs p50 \(ms(percentile(fmLat, 0.5)))" }
            print(line)
            if let cleaned { print("    clean: \(cleaned.prefix(160))") }
            emit(["mode": "replay", "id": id, "audio_secs": dur, "up_to_final_s": lat, "finalize_return_s": finRet - tUp,
                  "startup_s": startup, "wer": w as Any, "text": text, "cleanup_s": cleanSecs as Any, "cleaned": cleaned as Any,
                  "fm_concurrent_lat": fmLat, "fm_baseline_lat": fmBaseline, "long_lived": longLived, "fast": fast])
        }
        await shared?.shutdown()

        print("\nSummary (\(longLived ? "long-lived analyzer" : "new analyzer per take")\(fast ? ", fastResults" : ""))")
        for (lo, hi, label) in [(0.0, 20.0, "≤20 s"), (20.0, 45.0, "20–45 s"), (45.0, 999.0, ">45 s")] {
            let sel = rows.filter { $0.dur > lo && $0.dur <= hi }
            guard !sel.isEmpty else { continue }
            let lats = sel.map(\.lat)
            let ws = sel.compactMap(\.wer)
            print(String(format: "  %-8@ n=%d  up→final p50 %4.0f ms  max %4.0f ms", label as NSString, sel.count,
                         percentile(lats, 0.5) * 1000, lats.max()! * 1000)
                  + (ws.isEmpty ? "" : String(format: "  mean WER %.1f%%", ws.reduce(0, +) / Double(ws.count) * 100)))
        }
    }
}
