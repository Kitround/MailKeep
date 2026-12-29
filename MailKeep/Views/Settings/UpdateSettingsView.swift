import SwiftUI
import Sparkle

/// The updater persists these settings itself; the state here only mirrors them on screen.
struct UpdateSettingsView: View {
    private let updates: UpdateService
    @State private var checks: Bool
    @State private var installs: Bool
    @State private var interval: TimeInterval

    init(updates: UpdateService) {
        self.updates = updates
        _checks = State(initialValue: updates.updater.automaticallyChecksForUpdates)
        _installs = State(initialValue: updates.updater.automaticallyDownloadsUpdates)
        _interval = State(initialValue: updates.updater.updateCheckInterval)
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var body: some View {
        Form {
            Section {
                Toggle("Vérifier automatiquement les mises à jour", isOn: $checks)
                    .onChange(of: checks) { _, new in updates.updater.automaticallyChecksForUpdates = new }
                Picker("Vérifier", selection: $interval) {
                    Text("Toutes les heures").tag(TimeInterval(3_600))
                    Text("Tous les jours").tag(TimeInterval(86_400))
                    Text("Toutes les semaines").tag(TimeInterval(604_800))
                }
                .onChange(of: interval) { _, new in updates.updater.updateCheckInterval = new }
                .disabled(!checks)
                Toggle("Télécharger et installer automatiquement", isOn: $installs)
                    .onChange(of: installs) { _, new in updates.updater.automaticallyDownloadsUpdates = new }
                    .disabled(!checks)
            } footer: {
                // The keychain knows an app without an Apple certificate by its exact hash, so
                // every new build has to be allowed again.
                Text("Une mise à jour téléchargée s'installe quand vous quittez MailKeep. macOS redemande ensuite l'accès aux mots de passe : choisissez « Toujours autoriser », sinon les backups automatiques restent en attente.")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }

            Section {
                HStack {
                    Text("Version \(version)")
                    Spacer()
                    Button("Rechercher maintenant") { updates.checkForUpdates() }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}
