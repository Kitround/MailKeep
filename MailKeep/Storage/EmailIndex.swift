import Foundation

// MARK: - Index entry

struct EmailIndexEntry: Codable, Identifiable, Sendable {
    var id: UUID
    var from: String
    var to: String
    var cc: String
    var subject: String
    var date: Date?
    var filename: String        // e.g. "INBOX_2024-03.mbox"
    var offset: Int64           // byte offset of message block in mbox file (at 'F' of "From " line)
    var length: Int             // byte length of message block in mbox file
    var hasAttachments: Bool = false
}

// MARK: - Index store

struct EmailIndexStore: Sendable {
    let url: URL

    init(indexURL: URL) {
        self.url = indexURL
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: Read / Write

    /// The index is an envelope around the entries, not a bare array.
    ///
    /// That is the whole point: an index written by an older build *is* a bare array and
    /// no longer decodes, so it reads as empty and the folder rebuilds itself once. Which
    /// it needs to — those indexes hold subjects decoded before the RFC 2047 fix, with a
    /// stray space wherever the sender's client had wrapped a long non-ASCII subject.
    /// Bump `currentVersion` for any later change that makes stored entries wrong again.
    private struct Envelope: Codable {
        var version: Int
        var entries: [EmailIndexEntry]
    }
    private static let currentVersion = 2

    func load() -> [EmailIndexEntry] {
        guard let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.version == Self.currentVersion else {
            return []
        }
        return envelope.entries
    }

    func save(_ entries: [EmailIndexEntry]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let envelope = Envelope(version: Self.currentVersion, entries: entries)
        try JSONEncoder().encode(envelope).write(to: url, options: .atomic)
    }

}
