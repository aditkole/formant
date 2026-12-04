import Foundation
import FoundationModels

// usage: applefm <inputs.json> <prompt.txt>
func now() -> Double { Date().timeIntervalSince1970 }
func emit(_ d: [String: Any]) {
    let j = try! JSONSerialization.data(withJSONObject: d); print(String(data: j, encoding: .utf8)!); fflush(stdout)
}
let inputs = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [[String: Any]]
let prompt = try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)
guard case .available = SystemLanguageModel.default.availability else { emit(["error": "unavailable"]); exit(1) }
let opts = GenerationOptions(sampling: .greedy, maximumResponseTokens: 700)

func clean(_ text: String) async throws -> String {
    let session = LanguageModelSession(instructions: prompt)  // fresh session per item, no carried context
    return try await session.respond(to: text, options: opts).content
}

var s = now()
_ = try? await clean(inputs[0]["input"] as! String)
emit(["event": "cold", "secs": now() - s])
for it in inputs {
    s = now()
    do {
        let out = try await clean(it["input"] as! String)
        emit(["id": it["id"]!, "secs": now() - s, "start": s, "end": now(), "text": out])
    } catch { emit(["id": it["id"]!, "error": "\(error)", "start": s, "end": now(), "secs": now() - s]) }
}
