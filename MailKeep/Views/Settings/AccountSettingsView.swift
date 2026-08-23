import SwiftUI

struct AccountSettingsView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss

    @State var account: IMAPAccount
    let isNew: Bool

    @State private var password: String = ""
    @State private var isTestingConnection = false
    @State private var testResult: String? = nil
    @State private var testSuccess = false
    @State private var showFolderPicker = false
    @State private var isSaving = false
    /// Identity as of opening, so a changed username or host can be spotted.
    @State private var originalAccount: IMAPAccount? = nil

    private let keychain = KeychainStore()

    var body: some View {
        NavigationStack {
            Form {
                Section("Compte") {
                    TextField("Nom affiché", text: $account.label)
                        .textFieldStyle(.roundedBorder)
                    TextField("Serveur IMAP (ex. imap.gmail.com)", text: $account.host)
                        .textFieldStyle(.roundedBorder)
                    LabeledContent("Sécurité") {
                        Text("IMAPS — TLS (port 993)")
                            .foregroundStyle(.secondary)
                    }
                    TextField("Identifiant / Email", text: $account.username)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                    SecureField("Mot de passe", text: $password)
                        .textFieldStyle(.roundedBorder)
                }

                Section("Messages à sauvegarder") {
                    Picker("Filtre", selection: $account.messageFilter) {
                        ForEach(MessageFilter.allCases, id: \.self) { filter in
                            Text(filter.displayName).tag(filter)
                        }
                    }
                    Text(filterHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Archive complète") {
                    Toggle("Télécharger et inclure les images distantes", isOn: $account.archiveFullContent)
                    Text("Le .mbox contient déjà chaque mail complet, pièces jointes et images intégrées comprises — c'est la sauvegarde de référence.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(account.archiveFullContent
                         ? "En plus, chaque mail est enregistré dans un fichier .eml autonome qui récupère les images distantes (liens http) avant qu'elles ne disparaissent. Réimportable dans n'importe quel client mail. ⚠️ Télécharge depuis les serveurs des expéditeurs au moment du backup."
                         : "Activez pour créer en plus, par mail, un .eml autonome qui récupère les images distantes (liens http) avant qu'elles ne disparaissent.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Dossiers à sauvegarder") {
                    if account.folders.isEmpty {
                        Text("Aucun dossier sélectionné")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($account.folders) { $folder in
                            Toggle(folder.displayName, isOn: $folder.isEnabled)
                        }
                    }
                    Button("Sélectionner les dossiers…") {
                        showFolderPicker = true
                    }
                    .disabled(account.host.isEmpty || account.username.isEmpty || password.isEmpty)
                }

                Section("Backup automatique") {
                    Toggle("Activer les backups automatiques", isOn: $account.schedule.isEnabled)
                    if account.schedule.isEnabled {
                        Picker("Intervalle", selection: $account.schedule.intervalMinutes) {
                            ForEach(BackupSchedule.intervalOptions, id: \.minutes) { opt in
                                Text(opt.label).tag(opt.minutes)
                            }
                        }
                        if let last = account.schedule.lastBackupDate {
                            LabeledContent("Dernier backup") {
                                Text(last, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                            }
                        }
                        if let next = account.schedule.nextBackupDate {
                            LabeledContent("Prochain backup") {
                                Text(next, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                            }
                        }
                    }
                }

                Section {
                    HStack(spacing: 12) {
                        Button(isTestingConnection ? "Test en cours…" : "Tester la connexion") {
                            testConnection()
                        }
                        .disabled(isTestingConnection || account.host.isEmpty || account.username.isEmpty || password.isEmpty)

                        if let result = testResult {
                            Label(result, systemImage: testSuccess ? "checkmark.circle" : "xmark.circle")
                                .foregroundStyle(testSuccess ? .green : .red)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? "Nouveau compte" : "Modifier le compte")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Enregistrement…" : "Enregistrer") {
                        save()
                    }
                    .disabled(account.host.isEmpty || account.username.isEmpty || password.isEmpty || isSaving)
                }
            }
            .sheet(isPresented: $showFolderPicker) {
                FolderPickerView(account: $account, password: password)
                    .environmentObject(appState)
            }
        }
        .frame(minWidth: 480, minHeight: 520)
        .onAppear {
            password = (try? keychain.load(for: account)) ?? ""
            if originalAccount == nil { originalAccount = account }
        }
    }

    private var filterHint: String {
        switch account.messageFilter {
        case .all:     return String(localized: "Tous les messages du dossier seront sauvegardés.")
        case .seen:    return String(localized: "Seuls les messages déjà lus sont sauvegardés. Les non lus seront ignorés jusqu'à leur lecture.")
        case .unseen:  return String(localized: "Seuls les messages non lus sont sauvegardés.")
        case .flagged: return String(localized: "Seuls les messages marqués (drapeau) sont sauvegardés.")
        }
    }

    private func testConnection() {
        isTestingConnection = true
        testResult = nil
        Task {
            do {
                let client = IMAPClient()
                try await client.connect(host: account.host, port: account.port)
                try await client.login(username: account.username, password: password)
                // The test is about the server and the credentials, both already proven at
                // this point: a failing LOGOUT reported "failure" for a good connection.
                try? await client.logout()
                await MainActor.run {
                    testResult = String(localized: "Connexion réussie")
                    testSuccess = true
                    isTestingConnection = false
                }
            } catch {
                await MainActor.run {
                    testResult = error.localizedDescription
                    testSuccess = false
                    isTestingConnection = false
                }
            }
        }
    }

    /// Follows the backup files when the account's identity changes.
    ///
    /// The backup directory is named after "username@host" while the downloaded-UID state
    /// is keyed by the account's UUID. Editing either field left every .mbox behind under
    /// the old name, and the state — which survived the rename — still counted those
    /// messages as downloaded: the folder read empty and no backup ever refilled it.
    private func moveBackupDirectory(from previous: IMAPAccount, to updated: IMAPAccount) {
        guard let base = appState.backupBaseURL else { return }
        let old = MboxStore.accountDir(baseDir: base, account: previous)
        let new = MboxStore.accountDir(baseDir: base, account: updated)
        let fm = FileManager.default
        guard old != new, fm.fileExists(atPath: old.path) else { return }
        if !fm.fileExists(atPath: new.path), (try? fm.moveItem(at: old, to: new)) != nil { return }
        // Could not move — a directory already sits there, or the disk refused. The state
        // must then stop claiming those messages are backed up, so the next run refills.
        StateStore().wipeAccount(accountID: updated.id)
    }

    private func save() {
        isSaving = true
        do {
            // The keychain key is "username@host": renaming either of the two left the
            // old password orphaned in the keychain.
            if let previous = originalAccount,
               previous.username != account.username || previous.host != account.host {
                keychain.delete(for: previous)
                moveBackupDirectory(from: previous, to: account)
            }
            try keychain.save(password: password, for: account)
            if isNew {
                appState.addAccount(account)
            } else {
                appState.updateAccount(account)
            }
            dismiss()
        } catch {
            testResult = String(localized: "Erreur Keychain : \(error.localizedDescription)")
            testSuccess = false
        }
        isSaving = false
    }
}
