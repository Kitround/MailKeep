import SwiftUI
import AppKit

struct EmailDetailView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var backupEngine: BackupEngine
    let email: EmailMessage
    @State private var showRestoreSheet = false
    @State private var allowRemoteContent = false
    @State private var exportError: String? = nil
    @State private var showArchived = false
    @State private var archivedHTML: String? = nil
    /// Resolved once per message, outside the view body: the existence check used to run
    /// on every render, and on the main actor.
    @State private var archivedFileURL: URL? = nil

    /// Path to the self-contained .eml archive for this message, if it exists.
    /// The base name comes from `MboxStore`, the one place that decides what an archive is
    /// called — copied here, it had already diverged on names containing ".mbox".
    nonisolated private static func archiveURL(for email: EmailMessage) -> URL? {
        guard let mbox = email.mboxFileURL, email.mboxLength > 0 else { return nil }
        let base = MboxStore.archiveBaseName(mbox.lastPathComponent)
        let url = mbox.deletingLastPathComponent()
            .appendingPathComponent("archive")
            .appendingPathComponent("\(base)_\(email.mboxOffset).eml")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            if !email.attachments.isEmpty {
                Divider()
                attachmentsSection
            }
            Divider()
            bodySection
        }
        .navigationTitle(email.subject)
        // Esc closes the email and brings back the folder's action page.
        .onExitCommand { appState.selectedEmail = nil }
        .onChange(of: email.id) { _, _ in
            allowRemoteContent = false
            showArchived = false
            archivedHTML = nil
            // Cleared immediately: the task that recomputes it runs a frame later, and
            // until then "Copie archivée" would have opened the previous message's.
            archivedFileURL = nil
        }
        .task(id: email.id) {
            let email = email
            archivedFileURL = await Task.detached { Self.archiveURL(for: email) }.value
        }
        .task(id: "\(email.id)-\(showArchived)") {
            guard showArchived, archivedHTML == nil, let url = archivedFileURL else { return }
            let html = await Task.detached {
                guard let data = try? Data(contentsOf: url) else { return "" }
                return MessageArchiver.renderHTML(fromEML: data)
            }.value
            archivedHTML = html
        }
        .alert("Échec de l'export", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        .toolbar {
            ToolbarItem {
                Button {
                    exportEML()
                } label: {
                    Label("Exporter", systemImage: "square.and.arrow.up")
                }
                .help("Exporter ce message en fichier .eml (pièces jointes incluses)")
            }
            ToolbarItem {
                Button {
                    showRestoreSheet = true
                } label: {
                    Label("Restaurer ce message", systemImage: "arrow.up.circle")
                }
                .help("Réinjecter ce message dans un dossier IMAP")
                .disabled(appState.accounts.isEmpty)
            }
        }
        .sheet(isPresented: $showRestoreSheet) {
            RestoreMessageView(email: email)
                .environmentObject(appState)
                .environmentObject(backupEngine)
        }
    }

    // MARK: - Export

    private func exportEML() {
        Task {
            // Read off the main actor: a message with large attachments freezes the
            // interface for as long as its block takes to re-read from the mbox.
            let email = email
            let data: Data? = await Task.detached {
                if let url = email.mboxFileURL, email.mboxLength > 0 {
                    return try? MboxStore.readMessage(at: email.mboxOffset, length: email.mboxLength, from: url)
                }
                return email.rawData
            }.value
            guard let emlData = data, !emlData.isEmpty else { return }
            presentExportPanel(for: emlData)
        }
    }

    private func presentExportPanel(for emlData: Data) {
        // `MboxStore.sanitize` owns the illegal-character set; a second copy of it here
        // was one edit away from disagreeing with the first.
        let safeName = MboxStore.sanitize(email.subject)
            .trimmingCharacters(in: .whitespaces)
        let defaultName = safeName.isEmpty ? "email" : safeName

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(defaultName).eml"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.init(filenameExtension: "eml") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try emlData.write(to: url)
        } catch {
            exportError = error.localizedDescription
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(email.subject)
                .font(.title3.bold())
                .textSelection(.enabled)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 4) {
                headerRow(label: "De", value: email.from)
                if !email.to.isEmpty {
                    headerRow(label: "À", value: email.to)
                }
                if !email.cc.isEmpty {
                    headerRow(label: "Cc", value: email.cc)
                }
                if let date = email.date {
                    GridRow {
                        Text("Date")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                            .gridColumnAlignment(.trailing)
                        Text(date.formatted(date: .long, time: .shortened))
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background)
    }

    private func headerRow(label: LocalizedStringKey, value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .font(.caption)
                .gridColumnAlignment(.trailing)
            Text(value)
                .font(.caption)
                .lineLimit(2)
                .textSelection(.enabled)
        }
    }

    // MARK: - Attachments

    private var attachmentsSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(email.attachments) { att in
                    AttachmentChip(attachment: att)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(.background)
    }

    // MARK: - Body

    private var bodySection: some View {
        Group {
            if showArchived {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "archivebox.fill")
                            .foregroundStyle(.green)
                        Text("Copie archivée hors-ligne — images intégrées au backup.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !allowRemoteContent {
                            Button("Charger les images restantes") { allowRemoteContent = true }
                                .controlSize(.small)
                        }
                        Button("Version originale") { showArchived = false }
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(.quaternary.opacity(0.5))
                    Divider()
                    if let html = archivedHTML {
                        // Blocked by default here too. The embedded cid: images are the whole
                        // point of the archive and render offline; what stays a remote URL is
                        // what the archiver refused — including the beacons that answered with
                        // something that was not an image. Loading those on open would have
                        // fired the exact trackers the viewer exists to stop.
                        WebView(html: html, allowRemoteContent: allowRemoteContent)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if let html = email.bodyHTML, !html.isEmpty {
                VStack(spacing: 0) {
                    // The bar survives "Charger": the whole thing used to live behind
                    // `!allowRemoteContent`, so loading the images took the way to the
                    // archived copy — the better version of the message — with it.
                    if !allowRemoteContent || archivedFileURL != nil {
                        HStack(spacing: 8) {
                            if !allowRemoteContent {
                                Image(systemName: "photo.badge.exclamationmark")
                                    .accessibilityHidden(true)
                                    .foregroundStyle(.secondary)
                                Text("Images distantes bloquées pour protéger votre vie privée.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Image(systemName: "archivebox")
                                    .foregroundStyle(.secondary)
                                Text("Une copie archivée hors-ligne existe pour ce message.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if archivedFileURL != nil {
                                Button("Copie archivée") { showArchived = true }
                                    .controlSize(.small)
                            }
                            if !allowRemoteContent {
                                Button("Charger") { allowRemoteContent = true }
                                    .controlSize(.small)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(.quaternary.opacity(0.5))
                        Divider()
                    }
                    WebView(html: html, allowRemoteContent: allowRemoteContent)
                }
            } else if let text = email.bodyText, !text.isEmpty {
                ScrollView {
                    Text(text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView(
                    "Aucun contenu",
                    systemImage: "doc",
                    description: Text("Le corps de cet email est vide ou dans un format non supporté.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Attachment chip

struct AttachmentChip: View {
    let attachment: EmailAttachment
    @State private var isHovered = false
    @State private var saveError: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: attachment.sfSymbol)
                .font(.system(size: 13))
                .foregroundStyle(.blue)
                .accessibilityHidden(true)   // the name and size follow

            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.filename)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(attachment.formattedSize)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Button {
                saveAttachment(attachment)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Enregistrer \(attachment.filename)")
            .help("Enregistrer \(attachment.filename)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovered ? Color.accentColor.opacity(0.1) : Color(.windowBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
                )
        )
        .onHover { isHovered = $0 }
        .onTapGesture { saveAttachment(attachment) }
        .alert("Échec de l'enregistrement", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private func saveAttachment(_ att: EmailAttachment) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = att.filename
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try att.data.write(to: url)
        } catch {
            saveError = error.localizedDescription
        }
    }
}
