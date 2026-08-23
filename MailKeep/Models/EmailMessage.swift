import Foundation

struct EmailAttachment: Identifiable, Sendable {
    let id = UUID()
    let filename: String   // ex. "rapport.pdf"
    let mimeType: String   // ex. "application/pdf"
    let data: Data         // décodé (base64/QP résolu)
    var contentID: String? = nil   // Content-ID without <> — for cid: inline images
    var isInline: Bool = false     // Content-Disposition: inline

    var size: Int { data.count }

    var sfSymbol: String {
        let m = mimeType.lowercased()
        if m.hasPrefix("image/")       { return "photo.fill" }
        if m.hasPrefix("audio/")       { return "music.note" }
        if m.hasPrefix("video/")       { return "video.fill" }
        if m.contains("pdf")           { return "doc.richtext.fill" }
        if m.contains("zip") || m.contains("archive") || m.contains("gzip") || m.contains("tar") {
            return "archivebox.fill"
        }
        if m.hasPrefix("text/")        { return "doc.text.fill" }
        if m.contains("spreadsheet") || m.contains("excel") || m.contains("csv") {
            return "tablecells.fill"
        }
        if m.contains("presentation") || m.contains("powerpoint") {
            return "rectangle.on.rectangle.fill"
        }
        if m.contains("word") || m.contains("document") { return "doc.fill" }
        return "paperclip"
    }

    /// Foundation's, not ours: the hand-rolled one hard-coded "Mo"/"Ko"/"o", which is
    /// French whatever the language, and there were three such formatters in the app.
    var formattedSize: String {
        Int64(size).formatted(.byteCount(style: .file))
    }
}

struct EmailMessage: Identifiable, Sendable {
    var id: UUID = UUID()
    var from: String = ""
    var to: String = ""
    var cc: String = ""
    var subject: String = "(Sans sujet)"
    var date: Date? = nil
    // RFC 5322 identity — carried as-is into the .eml archive, otherwise re-importing
    // creates duplicates and breaks conversation threads.
    var messageID: String? = nil
    var inReplyTo: String? = nil
    var references: String? = nil
    var bodyText: String? = nil
    var bodyHTML: String? = nil
    var hasAttachments: Bool = false   // set from index — true même avant chargement du corps
    var attachments: [EmailAttachment] = []
    // File location for lazy body loading (set for index-loaded messages)
    var mboxFileURL: URL? = nil
    var mboxOffset: Int64 = 0
    var mboxLength: Int = 0
    // Raw data kept only during streaming fallback
    var rawData: Data? = nil
    /// Sender, subject and recipient folded to lower case once, when the list is built.
    /// The search used to lower-case all three on every message on every keystroke.
    var searchKey: String = ""

    var displaySender: String {
        let s = from.trimmingCharacters(in: .whitespaces)
        if let ltIdx = s.lastIndex(of: "<") {
            let name = String(s[..<ltIdx]).trimmingCharacters(in: .init(charactersIn: "\" "))
            return name.isEmpty ? s : name
        }
        return s
    }

    var preview: String {
        let body = bodyText ?? ""
        return body
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
            .prefix(120)
            .description
    }
}
