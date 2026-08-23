import Foundation

struct BackupRun: Identifiable, Codable, Sendable {
    var id: UUID = UUID()
    var accountID: UUID
    var accountLabel: String
    var folderName: String
    var startedAt: Date
    var finishedAt: Date? = nil
    var messagesDownloaded: Int = 0
    var messagesSkipped: Int = 0
    var bytesWritten: Int64 = 0
    var errorMessage: String? = nil
    var wasStopped: Bool = false

    enum Status { case inProgress, success, stopped, failed }
    var status: Status {
        guard finishedAt != nil else { return .inProgress }
        if wasStopped { return .stopped }
        if errorMessage != nil { return .failed }
        return .success
    }

    var duration: TimeInterval? {
        guard let end = finishedAt else { return nil }
        return end.timeIntervalSince(startedAt)
    }
}

struct BackupProgress: Identifiable, Sendable {
    var id: UUID = UUID()
    var accountID: UUID
    var accountLabel: String
    var folderName: String
    var phase: Phase = .connecting
    var current: Int = 0
    var total: Int = 0
    var currentUID: UInt32? = nil
    var errorMessage: String? = nil

    /// No `String` raw value any more: the raw text was what the interface showed, and a
    /// raw value is not a literal the compiler's string extraction can see — those ten
    /// labels were the one part of the UI that stayed French in every language.
    enum Phase: Sendable {
        case connecting
        case authenticating
        case selectingFolder
        case fetchingUIDList
        case downloadingMessages
        case archiving
        case importing
        case stopped
        case done
        case failed

        /// The run is over — what is on screen is a result, not work in progress.
        var isTerminal: Bool {
            switch self {
            case .stopped, .done, .failed: return true
            default: return false
            }
        }

        var label: String {
            switch self {
            case .connecting:          return String(localized: "Connexion…")
            case .authenticating:      return String(localized: "Authentification…")
            case .selectingFolder:     return String(localized: "Sélection du dossier…")
            case .fetchingUIDList:     return String(localized: "Récupération des UIDs…")
            case .downloadingMessages: return String(localized: "Téléchargement des messages…")
            case .archiving:           return String(localized: "Archivage du contenu…")
            case .importing:           return String(localized: "Importation en cours…")
            case .stopped:             return String(localized: "Arrêté")
            case .done:                return String(localized: "Terminé")
            case .failed:              return String(localized: "Échec")
            }
        }
    }

    var percentComplete: Double {
        guard total > 0 else { return 0 }
        return Double(current) / Double(total)
    }
}
