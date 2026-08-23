import Foundation

struct MailFolder: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var isEnabled: Bool = true

    /// Derived, never stored. Persisted as a field, a folder kept forever the label of
    /// whatever language it was added in, and a name added to the table below never
    /// reached the folders already on disk. Older JSON still carries a `displayName`
    /// key — an unknown key simply decodes to nothing.
    var displayName: String { Self.makeDisplayName(name) }

    init(name: String) {
        self.name = name
    }

    private static func makeDisplayName(_ name: String) -> String {
        // A switch, not a dictionary: `String(localized:)` in a dictionary literal would
        // look every entry up on every call, and only literals written out like this are
        // picked up by the compiler's string extraction.
        switch name {
        case "INBOX":            return String(localized: "Boîte de réception")
        case "Sent":             return String(localized: "Envoyés")
        case "Sent Messages":    return String(localized: "Envoyés")
        case "Drafts":           return String(localized: "Brouillons")
        case "Trash":            return String(localized: "Corbeille")
        case "Deleted Messages": return String(localized: "Corbeille")
        case "Junk":             return String(localized: "Indésirables")
        case "Spam":             return String(localized: "Indésirables")
        case "Archive":          return String(localized: "Archives")
        case "Archives":         return String(localized: "Archives")
        default:
            // The leaf of the path, decoded: mailbox names come off the wire in modified
            // UTF-7, so anything non-English arrived spelled "&AOk-" and stayed that way.
            let leaf = name.components(separatedBy: "/").last ?? name
            return IMAPParser.decodeMailboxName(leaf)
        }
    }
}
