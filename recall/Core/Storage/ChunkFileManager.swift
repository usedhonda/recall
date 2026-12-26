import Foundation

actor ChunkFileManager {
    static let shared = ChunkFileManager()

    private let chunksDirectory: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        chunksDirectory = docs.appendingPathComponent("chunks", isDirectory: true)
        try? FileManager.default.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)
    }

    func generateChunkURL(startedAt: Date) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let name = formatter.string(from: startedAt) + ".caf"
        let preferred = chunksDirectory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: preferred.path) { return preferred }
        // A same-second or resumed chunk must never overwrite an unACKed original.
        return chunksDirectory.appendingPathComponent(formatter.string(from: startedAt) + "_" + UUID().uuidString.lowercased() + ".caf")
    }

    func deleteChunk(at path: String) throws {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func fileSize(at path: String) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int64 else { return 0 }
        return size
    }
}
