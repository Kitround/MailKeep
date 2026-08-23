import SwiftUI
import Combine

@MainActor
final class AppState: ObservableObject {
    @Published var accounts: [IMAPAccount] = []
    @Published var backupRuns: [BackupRun] = []
    @Published var activeProgress: [UUID: BackupProgress] = [:]
    @Published var selectedAccountID: UUID? = nil
    @Published var selectedFolderID: UUID? = nil
    @Published var selectedEmail: EmailMessage? = nil
    @Published var backupBaseURL: URL? = nil

    /// History cap, in memory as well as on disk.
    private static let maxRuns = 500
    private let accountsKey = "mailkeep_accounts"
    private let runsKey = "mailkeep_runs"
    private let bookmarkKey = "mailkeep_backup_bookmark"

    init() { load() }

    var selectedAccount: IMAPAccount? {
        accounts.first { $0.id == selectedAccountID }
    }

    var selectedFolder: MailFolder? {
        selectedAccount?.folders.first { $0.id == selectedFolderID }
    }

    var isRunningBackup: Bool { !activeProgress.isEmpty }

    /// Listing the account's directory costs about 2 ms on a five-year mailbox, and this
    /// is read from a SwiftUI body — so it ran on the main thread on every render, twice,
    /// several times a second for as long as a backup was publishing progress.
    ///
    /// ponytail: a one-second memo rather than invalidation hooks on every path that adds
    /// or removes a file. The set changes when a backup rolls into a new month, an import
    /// lands, or a folder's backup is deleted; a second behind is invisible, and a file
    /// that has gone is one the reader skips anyway. `invalidateMboxURLCache()` covers the
    /// one case where the delay would show.
    private var mboxURLCache: (key: String, urls: [URL], at: Date)?
    private static let mboxCacheTTL: TimeInterval = 1

    var selectedMboxURLs: [URL] {
        guard let account = selectedAccount, let folder = selectedFolder,
              let base = backupBaseURL else { return [] }
        let key = "\(account.id)|\(folder.name)|\(base.path)"
        if let cached = mboxURLCache, cached.key == key,
           Date().timeIntervalSince(cached.at) < Self.mboxCacheTTL {
            return cached.urls
        }
        let urls = MboxStore.mboxURLs(baseDir: base, account: account, folderName: folder.name)
        mboxURLCache = (key, urls, Date())
        return urls
    }

    /// Drops the memo above — for the paths that delete files and must show it at once.
    func invalidateMboxURLCache() {
        mboxURLCache = nil
    }

    var selectedIndexURL: URL? {
        guard let account = selectedAccount, let folder = selectedFolder,
              let base = backupBaseURL else { return nil }
        return MboxStore.indexURL(baseDir: base, account: account, folderName: folder.name)
    }


    func save() {
        #if DEBUG
        if DemoSeeder.isActive { return }   // demo runs are ephemeral
        #endif
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: accountsKey)
        }
        // Same cap in memory as on disk: only 500 runs were ever persisted, but the live
        // array grew without end over a long session.
        if backupRuns.count > Self.maxRuns {
            backupRuns.removeFirst(backupRuns.count - Self.maxRuns)
        }
        if let data = try? JSONEncoder().encode(backupRuns) {
            UserDefaults.standard.set(data, forKey: runsKey)
        }
    }

    func load() {
        #if DEBUG
        if DemoSeeder.isActive { return }   // DemoSeeder will populate state
        #endif
        if let data = UserDefaults.standard.data(forKey: accountsKey),
           let decoded = try? JSONDecoder().decode([IMAPAccount].self, from: data) {
            accounts = decoded
        }
        if let data = UserDefaults.standard.data(forKey: runsKey),
           let decoded = try? JSONDecoder().decode([BackupRun].self, from: data) {
            let knownIDs = Set(accounts.map(\.id))
            backupRuns = decoded.filter { knownIDs.contains($0.accountID) }
            reconcileInterruptedRuns()
        }
        loadBackupBookmark()
    }

    /// A run stored without `finishedAt` belongs to an execution the app never finished
    /// (quit, crash, power loss). Nothing picks it up on the next launch: it stayed
    /// "En cours…" in the history forever, with a spinner that never stopped. It is closed
    /// as interrupted instead — which turns the row's "Reprendre" button back on.
    private func reconcileInterruptedRuns() {
        var changed = false
        for i in backupRuns.indices where backupRuns[i].finishedAt == nil {
            backupRuns[i].finishedAt = backupRuns[i].startedAt
            backupRuns[i].errorMessage = "Interrompu — l'app s'est fermée pendant le backup."
            changed = true
        }
        if changed { save() }
    }

    func clearHistory() {
        backupRuns = []
        save()
    }

    func addAccount(_ account: IMAPAccount) {
        accounts.append(account)
        save()
    }

    func updateAccount(_ account: IMAPAccount) {
        if let idx = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[idx] = account
            save()
        }
    }

    func removeAccount(_ account: IMAPAccount) {
        accounts.removeAll { $0.id == account.id }
        backupRuns.removeAll { $0.accountID == account.id }
        // Without this the IMAP password stayed in the keychain forever.
        KeychainStore().delete(for: account)
        // Same for the already-downloaded UIDs: the state directory is keyed by the
        // account UUID, which nothing references once the account is gone — it stayed on
        // disk forever.
        StateStore().wipeAccount(accountID: account.id)
        if selectedAccountID == account.id { selectedAccountID = nil }
        save()
    }

    func addRun(_ run: BackupRun) {
        backupRuns.append(run)
        save()
    }

    func updateRun(_ run: BackupRun) {
        if let idx = backupRuns.firstIndex(where: { $0.id == run.id }) {
            backupRuns[idx] = run
            save()
        }
    }

    func runsFor(accountID: UUID, folderName: String? = nil) -> [BackupRun] {
        backupRuns.filter {
            $0.accountID == accountID && (folderName == nil || $0.folderName == folderName)
        }.sorted { $0.startedAt > $1.startedAt }
    }

    func chooseBackupDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        // AppKit takes plain strings — nothing here is localized unless we ask.
        panel.message = String(localized: "Choisissez le dossier où stocker les sauvegardes mbox")
        panel.prompt = String(localized: "Choisir")
        if panel.runModal() == .OK, let url = panel.url {
            backupBaseURL = url
            saveBackupBookmark(url)
        }
    }

    private func saveBackupBookmark(_ url: URL) {
        guard let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) else { return }
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
    }

    private func loadBackupBookmark() {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return }
        var isStale = false
        if let url = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            _ = url.startAccessingSecurityScopedResource()
            backupBaseURL = url
            if isStale { saveBackupBookmark(url) }
        }
    }
}
