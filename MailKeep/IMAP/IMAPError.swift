import Foundation

enum IMAPError: Error, LocalizedError {
    case connectionFailed(String)
    case authenticationFailed(String)
    case commandFailed(tag: String, response: String)
    case unexpectedResponse(String)
    case serverDisconnected
    case timeout
    case parseError(String)
    case literalTooLarge(Int)
    case folderNotFound(String)
    case appendFailed(String)

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let s): return String(localized: "Connexion impossible : \(s)")
        case .authenticationFailed(let s): return String(localized: "Authentification échouée : \(s)")
        case .commandFailed(let tag, let r): return String(localized: "Commande \(tag) refusée : \(r)")
        case .unexpectedResponse(let s): return String(localized: "Réponse inattendue : \(s)")
        case .serverDisconnected: return String(localized: "Déconnecté du serveur")
        case .timeout: return String(localized: "Délai d'attente dépassé")
        case .parseError(let s): return String(localized: "Erreur de parsing : \(s)")
        case .literalTooLarge(let n): return String(localized: "Literal trop grand : \(n) octets")
        case .folderNotFound(let s): return String(localized: "Dossier introuvable : \(s)")
        case .appendFailed(let s): return String(localized: "Réinjection échouée : \(s)")
        }
    }
}
