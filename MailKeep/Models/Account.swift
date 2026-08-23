import Foundation

struct IMAPAccount: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var label: String
    var host: String
    var port: Int = 993
    var username: String
    var folders: [MailFolder] = []
    var isEnabled: Bool = true
    var schedule: BackupSchedule = BackupSchedule()
    /// Filter applied to UID SEARCH when picking which messages to back up.
    /// Default = .seen for backwards compatibility with the original behaviour.
    var messageFilter: MessageFilter = .seen
    /// When true, each backed-up message also gets a self-contained .html archive
    /// (remote images fetched + inlined, attachments embedded). Off by default —
    /// fetching remote content over HTTP leaks the IP/open signal to senders.
    var archiveFullContent: Bool = false

    static func new() -> IMAPAccount {
        IMAPAccount(label: "", host: "", username: "")
    }

    // Custom decoding so accounts persisted before new fields were added still decode.
    private enum CodingKeys: String, CodingKey {
        case id, label, host, port, username, folders, isEnabled, schedule, messageFilter, archiveFullContent
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        self.host = try c.decode(String.self, forKey: .host)
        self.port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 993
        self.username = try c.decode(String.self, forKey: .username)
        self.folders = try c.decodeIfPresent([MailFolder].self, forKey: .folders) ?? []
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.schedule = try c.decodeIfPresent(BackupSchedule.self, forKey: .schedule) ?? BackupSchedule()
        self.messageFilter = try c.decodeIfPresent(MessageFilter.self, forKey: .messageFilter) ?? .seen
        self.archiveFullContent = try c.decodeIfPresent(Bool.self, forKey: .archiveFullContent) ?? false
    }

    init(id: UUID = UUID(), label: String, host: String, port: Int = 993,
         username: String, folders: [MailFolder] = [], isEnabled: Bool = true,
         schedule: BackupSchedule = BackupSchedule(),
         messageFilter: MessageFilter = .seen,
         archiveFullContent: Bool = false) {
        self.id = id
        self.label = label
        self.host = host
        self.port = port
        self.username = username
        self.folders = folders
        self.isEnabled = isEnabled
        self.schedule = schedule
        self.messageFilter = messageFilter
        self.archiveFullContent = archiveFullContent
    }
}

enum MessageFilter: String, Codable, CaseIterable, Hashable, Sendable {
    case all
    case seen
    case unseen
    case flagged

    /// IMAP search criterion (without "UID SEARCH " prefix).
    var imapCriterion: String {
        switch self {
        case .all:     return "ALL"
        case .seen:    return "SEEN"
        case .unseen:  return "UNSEEN"
        case .flagged: return "FLAGGED"
        }
    }

    var displayName: String {
        switch self {
        case .all:     return String(localized: "Tous les messages")
        case .seen:    return String(localized: "Lus uniquement")
        case .unseen:  return String(localized: "Non lus uniquement")
        case .flagged: return String(localized: "Marqués (Flagged)")
        }
    }
}

struct BackupSchedule: Codable, Hashable, Sendable {
    var isEnabled: Bool = false
    var intervalMinutes: Int = 60
    var lastBackupDate: Date? = nil

    var nextBackupDate: Date? {
        guard isEnabled, let last = lastBackupDate else {
            return isEnabled ? Date() : nil
        }
        return last.addingTimeInterval(Double(intervalMinutes) * 60)
    }

    var isDue: Bool {
        guard isEnabled else { return false }
        guard let next = nextBackupDate else { return true }
        return next <= Date()
    }

    /// Computed, not a `static let`: a stored one is built once, on first use, and would
    /// keep whatever language was in force at that moment.
    static var intervalOptions: [(label: String, minutes: Int)] {
        [
            (String(localized: "15 minutes"), 15),
            (String(localized: "30 minutes"), 30),
            (String(localized: "1 heure"), 60),
            (String(localized: "6 heures"), 360),
            (String(localized: "12 heures"), 720),
            (String(localized: "24 heures"), 1440),
            (String(localized: "7 jours"), 10080),
        ]
    }
}
