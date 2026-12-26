// Run from repository root with swift scripts/theo/Packets.swift on macOS 27.
import Foundation
import FoundationModels

let document = try String(contentsOfFile: "docs/stream-independence.md", encoding: .utf8)
let lines = document.components(separatedBy: "\n")
let summary = """
Each toggle controls only its stream. A silent launch suppresses automatic capture,
but starts independent streams. Audio stop preserves queued uploads. External OFF
persists and cancels pending starts. Only explicit ON clears a stored stop.
"""
let questions = [
    ("May Audio OFF defer Location?", "NO", 19...28),
    ("Should enabled Health start on silent launch?", "YES", 29...31),
    ("Should queued chunks drain after Audio OFF?", "YES", 29...31),
    ("Can foregrounding alone clear a stored stop?", "NO", 36...40),
    ("Does Control Center OFF invalidate an idle retry?", "YES", 33...35),
    ("Can the upload queue consult userStopIntent?", "NO", 21...28)
]
let model = SystemLanguageModel.default
for format in ["full", "summary", "index"] {
    var tokens = 0, correct = 0
    for (question, key, range) in questions {
        // A deterministic question-to-section index. Include every retrieved line.
        let excerpt = lines[(range.lowerBound-1)..<range.upperBound].joined(separator: "\n")
        let packet = format == "full" ? document : format == "summary" ? summary :
            "Stream Independence Contract lines \(range)\n" + excerpt
        let prompt = packet + "\nAnswer only YES or NO. " + question
        let session = LanguageModelSession(model: model)
        let reply = try await session.respond(to: prompt, options: .init(sampling: .greedy))
        let answer = reply.content.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let count = try await model.tokenCount(for: session.transcript)
        tokens += count
        if answer == key { correct += 1 }
        print(format, question, answer, count)
    }
    print(format, correct, questions.count, tokens)
}
