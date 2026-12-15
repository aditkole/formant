import AVFoundation
import CoreMedia
import Foundation
import Speech

func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

/// Converts mic buffers to the analyzer's format. Used only from the audio thread.
final class Converter {
    let out: AVAudioFormat
    private var conv: AVAudioConverter?
    private var inFormat: AVAudioFormat?

    init(to out: AVAudioFormat) { self.out = out }

    func convert(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if b.format == out { return b }
        if inFormat != b.format { conv = AVAudioConverter(from: b.format, to: out); inFormat = b.format }
        guard let conv else { return nil }
        let cap = AVAudioFrameCount(Double(b.frameLength) * out.sampleRate / b.format.sampleRate) + 64
        guard let o = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: cap) else { return nil }
        var given = false
        var err: NSError?
        conv.convert(to: o, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return b
        }
        return o.frameLength > 0 ? o : nil
    }
}

/// Routes mic buffers to the current take's session, holding any that arrive before it's attached.
final class AudioRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var session: TakeSession?
    private var pending: [AVAudioPCMBuffer] = []

    func push(_ b: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        if let session { session.feed(b) } else if pending.count < 600 { pending.append(b) }
    }

    func attach(_ s: TakeSession) {
        lock.lock(); defer { lock.unlock() }
        for b in pending { s.feed(b) }
        pending = []; session = s
    }

    func detach() {
        lock.lock(); defer { lock.unlock() }
        session = nil; pending = []
    }
}

/// Transcriber results for one take.
actor ResultLog {
    private var finals = ""
    private var settled: [String] = []   // words of `finals`, for the live display
    private var onWords: (@Sendable ([String]) -> Void)?

    func watch(_ f: @escaping @Sendable ([String]) -> Void) { onWords = f }

    func add(_ r: SpeechTranscriber.Result) {
        let text = String(r.text.characters)
        if r.isFinal { finals += text }
        guard let onWords else { return }
        let words = Self.dropFillers(text).split(whereSeparator: \.isWhitespace)
            .filter { $0.contains { $0.isLetter || $0.isNumber } }.map(String.init)
        if r.isFinal { settled += words } else { onWords(settled + words) }
    }

    func text() -> String { Self.clean(finals) }

    static func clean(_ s: String) -> String {
        var t = Substring(dropFillers(s))
        while let c = t.first, c.isWhitespace || c.isPunctuation { t = t.dropFirst() }
        return String(t).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "um"/"uh" (and "umm", "uhh", "uhm"), with the space before and the comma around them.
    private static let filler = try! NSRegularExpression(
        pattern: #"(,?)\s*(?<![\w'’-])(u+h+m*|u+m+)(?![\w'’-])([,.!?]?)"#, options: .caseInsensitive)

    private static let joiners: Set<String> = ["a", "an", "the", "my", "your", "his", "her", "our", "their", "its",
        "of", "to", "for", "with", "in", "on", "at", "by", "from", "about", "into", "this", "that", "these", "those"]

    /// Drops hesitation sounds without leaving stray commas or lowercase sentence starts:
    /// "bugs, uh, feel free" → "bugs, feel free"; "clear. Um, and" → "clear. And"; "it, um." → "it."
    static func dropFillers(_ s: String) -> String {
        var out = s
        for m in filler.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let whole = Range(m.range, in: out) else { continue }
            let ns = out as NSString
            let lead = ns.substring(with: m.range(at: 1)), word = ns.substring(with: m.range(at: 2))
            let trail = ns.substring(with: m.range(at: 3))
            let before = out[..<whole.lowerBound].last
            // Keep the trailing mark only if it still has a job: ", uh," → ","  "the uh." → "."
            // but not after a word that can't end a phrase: "my, uh, plan" → "my plan".
            let prevWord = out[..<whole.lowerBound].split(whereSeparator: { !$0.isLetter }).last?.lowercased() ?? ""
            let keep = (!lead.isEmpty && !(trail == "," && Self.joiners.contains(prevWord)))
                || (".!?".contains(trail) && !trail.isEmpty && before.map { !".!?".contains($0) } == true)
            out.replaceSubrange(whole, with: keep ? trail : "")
            // A capitalised filler started a sentence; hand the capital to the next word.
            let at = String.Index(utf16Offset: m.range.location, in: out)
            if word.first?.isUppercase == true, let i = out[at...].firstIndex(where: \.isLetter) {
                out.replaceSubrange(i...i, with: out[i].uppercased())
            }
        }
        return out
    }
}

/// One SpeechAnalyzer for one take. Phase 0 showed a fresh analyzer per take is far more accurate
/// than one long-lived analyzer (WER 2–5% vs 6–16% on the same audio) and costs only ~5–15 ms once
/// the model is resident, so we pre-build the next one while idle.
final class TakeSession: @unchecked Sendable {
    let format: AVAudioFormat
    private let analyzer: SpeechAnalyzer
    private let log: ResultLog
    private let cont: AsyncStream<AnalyzerInput>.Continuation
    private let consumer: Task<Void, Never>
    private let lock = NSLock()
    private var closed = false
    let builtAt = Date()

    init(locale: Locale, contextualStrings: [String]) async throws {
        // fastResults updates the live words about every second instead of every four. Final text is as
        // accurate either way (WER 3.0% vs 3.1% over the bench recordings).
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        analyzer = SpeechAnalyzer(modules: [transcriber],
                                  options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        guard let f = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw NSError(domain: "Formant", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio format for the speech model"])
        }
        format = f
        if !contextualStrings.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(ctx)
        }
        try await analyzer.prepareToAnalyze(in: format)
        let lg = ResultLog()
        log = lg
        consumer = Task.detached(priority: .userInitiated) {
            do { for try await r in transcriber.results { await lg.add(r) } }
            catch is CancellationError {}
            catch { Log.write("asr: results stream error: \(error)") }
        }
        let (stream, c) = AsyncStream<AnalyzerInput>.makeStream()
        cont = c
        try await analyzer.start(inputSequence: stream)
    }

    /// Reports every word heard so far each time the model updates its guess. Call before feeding audio.
    func watch(_ f: @escaping @Sendable ([String]) -> Void) async { await log.watch(f) }

    /// Thread-safe; called from the audio thread.
    func feed(_ b: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        if !closed { cont.yield(AnalyzerInput(buffer: b)) }
    }

    /// Close the input and return the final text.
    /// (Uses finalizeAndFinishThroughEndOfInput: finalizeAndFinish(through:) hung on live-paced input.)
    /// A watchdog cancels the analyzer if finishing takes longer than `timeout`, so a hang in the
    /// framework can never leave the app stuck; whatever text was finalized is still returned.
    func finish(timeout: Double = 5) async -> String {
        lock.withLock { closed = true }
        cont.finish()
        let analyzer = self.analyzer
        let watchdog = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
            Log.write("asr: finish exceeded \(timeout) s; cancelling analyzer")
            await analyzer.cancelAndFinishNow()
        }
        do { try await analyzer.finalizeAndFinishThroughEndOfInput() }
        catch { Log.write("asr: finalize error: \(error)") }
        watchdog.cancel()
        await consumer.value
        return await log.text()
    }

    func cancel() async {
        lock.withLock { closed = true }
        cont.finish()
        await analyzer.cancelAndFinishNow()
    }
}

/// Hands out ready-to-go sessions, building the next one in the background.
@MainActor
final class Transcriber {
    let locale: Locale
    private(set) var format: AVAudioFormat?
    var contextualStrings: [String] = []
    private var next: Task<TakeSession, Error>?

    init(locale: Locale) { self.locale = locale }

    /// Downloads assets if needed, loads the model and runs a silent warm-up take.
    func load() async throws {
        let probe = SpeechTranscriber(locale: locale, preset: .transcription)
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
            try await req.downloadAndInstall()
        }
        let s = try await TakeSession(locale: locale, contextualStrings: [])
        format = s.format
        if let b = AVAudioPCMBuffer(pcmFormat: s.format, frameCapacity: AVAudioFrameCount(s.format.sampleRate)) {
            b.frameLength = b.frameCapacity
            if let p = b.int16ChannelData { memset(p[0], 0, Int(b.frameLength) * 2) }
            else if let p = b.floatChannelData { memset(p[0], 0, Int(b.frameLength) * 4) }
            s.feed(b)
        }
        _ = await s.finish()
        prepareNext()
    }

    /// Build the next take's session now (call while idle).
    func prepareNext() {
        guard next == nil else { return }
        let locale = locale, words = contextualStrings
        next = Task { try await TakeSession(locale: locale, contextualStrings: words) }
    }

    /// The session for a new take (normally already built). Call `prepareNext()` after the take.
    func begin() async throws -> TakeSession {
        let t = next ?? Task { [locale, contextualStrings] in
            try await TakeSession(locale: locale, contextualStrings: contextualStrings)
        }
        next = nil
        return try await t.value
    }
}
