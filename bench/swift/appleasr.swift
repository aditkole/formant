import Foundation
import Speech
import AVFoundation

// usage: appleasr <speech|dictation> <file-with-paths>
func now() -> Double { Date().timeIntervalSince1970 }
func emit(_ d: [String: Any]) {
    let j = try! JSONSerialization.data(withJSONObject: d); print(String(data: j, encoding: .utf8)!); fflush(stdout)
}
let mode = CommandLine.arguments[1]
let paths = try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8).split(separator: "\n").map(String.init)
let locale = Locale(identifier: "en-US")

func makeModule() -> any SpeechModule {
    if mode == "speech" { return SpeechTranscriber(locale: locale, preset: .transcription) }
    return DictationTranscriber(locale: locale, preset: .longDictation)
}

func transcribe(_ path: String) async throws -> String {
    let module = makeModule()
    let analyzer = SpeechAnalyzer(modules: [module])
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let collector = Task { () -> String in
        var out = ""
        if let t = module as? SpeechTranscriber {
            for try await r in t.results where r.isFinal { out += String(r.text.characters) }
        } else if let d = module as? DictationTranscriber {
            for try await r in d.results where r.isFinal { out += String(r.text.characters) }
        }
        return out
    }
    if let last = try await analyzer.analyzeSequence(from: file) {
        try await analyzer.finalizeAndFinish(through: last)
    } else { await analyzer.cancelAndFinishNow() }
    return try await collector.value
}

let t0 = now()
let probe = makeModule()
if let req = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
    emit(["event": "installing_assets"]); try await req.downloadAndInstall()
}
emit(["event": "setup", "secs": now() - t0])
for line in paths {
    let parts = line.split(separator: "\t").map(String.init)
    let s = now()
    do {
        let text = try await transcribe(parts[1])
        emit(["id": parts[0], "secs": now() - s, "text": text, "start": s, "end": now()])
    } catch { emit(["id": parts[0], "error": "\(error)"]) }
}
