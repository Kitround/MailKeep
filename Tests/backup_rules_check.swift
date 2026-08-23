// Standalone check of the rules fixed during the review pass: the host filter that keeps
// requests off the local network (SSRF), the filename of a .eml archive, and the sender
// read out of non-UTF-8 headers.
//
// No test framework: the project has none, and an XCTest target for three pure functions
// would cost more than the check itself.
//
//   swiftc -O MailKeep/Models/MailFolder.swift MailKeep/Models/Account.swift \
//          MailKeep/Models/EmailMessage.swift MailKeep/Storage/MboxStore.swift \
//          MailKeep/Storage/EmailParser.swift MailKeep/Storage/MessageArchiver.swift \
//          MailKeep/Storage/EmailIndex.swift MailKeep/Views/EmailList/EmailLoader.swift \
//          MailKeep/IMAP/IMAPParser.swift MailKeep/IMAP/IMAPResponse.swift \
//          Tests/backup_rules_check.swift -o /tmp/rulescheck && /tmp/rulescheck

import Foundation

@main
enum BackupRulesCheck {

static var failures = 0

static func check(_ condition: Bool, _ label: String) {
    if condition {
        print("  ok   \(label)")
    } else {
        print("  FAIL \(label)")
        failures += 1
    }
}

static func main() async {
let account = IMAPAccount(label: "x", host: "h", username: "u")
let base = URL(fileURLWithPath: "/tmp/backup")

print("archiveURL — only the extension goes")
check(MboxStore.archiveURL(baseDir: base, account: account,
                           mboxFilename: "INBOX_2026-08.mbox", offset: 42)
        .lastPathComponent == "INBOX_2026-08_42.eml", "the common case")
// A ".mbox" in the middle of the name belongs to the folder, not to the extension:
// stripping it landed two distinct folders on the same archive file.
check(MboxStore.archiveBaseName("A.mboxB_2026-08.mbox") == "A.mboxB_2026-08", "inner \".mbox\" kept")
check(MboxStore.archiveBaseName("sans_extension") == "sans_extension", "name without an extension")

print("extractSender — the sender survives a non-UTF-8 header")
check(MboxStore.extractSender(from: Data("From: Remy <remy@ex.com>\r\n\r\nbody".utf8)) == "remy@ex.com",
      "UTF-8 header")
let latin1 = "From: R\u{E9}my <remy@ex.com>\r\n\r\nbody".data(using: .isoLatin1)!
check(MboxStore.extractSender(from: latin1) == "remy@ex.com", "ISO-8859-1 header")
check(MboxStore.extractSender(from: Data("Subject: nothing\r\n\r\n".utf8)) == "unknown@unknown",
      "no From header at all")

print("isBlockedHost — the local network stays out of reach")
for host in ["127.0.0.1", "localhost", "10.0.0.5", "192.168.1.1", "172.16.0.1",
             "169.254.169.254", "100.64.0.1", "::1", "0.0.0.0", "machine.local"] {
    check(MessageArchiver.isBlockedHost(host), "blocked: \(host)")
}
// inet_aton accepts far more than the dotted quad — each of these forms reaches
// 127.0.0.1 and walked straight past the filter.
for host in ["2130706433", "0177.0.0.1", "127.1", "0x7f.0.0.1"] {
    check(MessageArchiver.isBlockedHost(host), "disguised form: \(host)")
}
// And public hosts have to keep going through, including those whose name is made of
// nothing but hexadecimal digits and dots.
for host in ["example.com", "8.8.8.8", "93.184.216.34", "cdn.example.org",
             "1e100.net", "abc.def", "ad.ee"] {
    check(!MessageArchiver.isBlockedHost(host), "allowed: \(host)")
}

print("attachment names — a header value never becomes a path")
for (given, expected) in [("../../../../etc/passwd", "passwd"),
                          ("/etc/passwd", "passwd"),
                          ("..\\..\\windows\\system32", "system32"),
                          ("a/b/c.txt", "c.txt"),
                          ("\u{202E}txt.exe", "txt.exe"),      // bidi override stripped
                          ("plain.pdf", "plain.pdf")] {
    let eml = """
    Content-Type: multipart/mixed; boundary="x"\r
    \r
    --x\r
    Content-Type: application/octet-stream\r
    Content-Disposition: attachment; filename="\(given)"\r
    \r
    Zm9v\r
    --x--\r
    """
    let got = EmailParser.parse(data: Data(eml.utf8)).attachments.first?.filename ?? "(none)"
    check(got == expected, "\(given.debugDescription) → \(got.debugDescription)")
}

print("MIME depth — a nested bomb must not take the stack down")
// Each level wraps the previous one; a few thousand of these used to reach the stack
// guard and kill the app with SIGSEGV, mid-backup, before anyone opened the message.
var bomb = "Content-Type: text/plain\r\n\r\nboom\r\n"
for i in 0..<5_000 {
    let b = "b\(i)"
    bomb = "Content-Type: multipart/mixed; boundary=\"\(b)\"\r\n\r\n--\(b)\r\n\(bomb)\r\n--\(b)--\r\n"
}
_ = EmailParser.parse(data: Data(bomb.utf8))
check(true, "5 000 nested multiparts survived")
// And a legitimately nested message still delivers its body.
var deep = "Content-Type: text/plain\r\n\r\ndeep\r\n"
for i in 0..<20 {
    let b = "d\(i)"
    deep = "Content-Type: multipart/mixed; boundary=\"\(b)\"\r\n\r\n--\(b)\r\n\(deep)\r\n--\(b)--\r\n"
}
check(EmailParser.parse(data: Data(deep.utf8)).bodyText?.contains("deep") == true,
      "20 nested levels still reach the body")

print("\nsender token — the mbox \"From \" line needs exactly one token")
// The header line keeps its CR, and `.whitespaces` does not trim it: every "From " line
// the app wrote used to carry one in the middle.
check(MboxStore.extractSender(from: Data("From: a@b.c\r\n\r\nbody".utf8)) == "a@b.c",
      "trailing CR dropped")
// No angle brackets and a display name: the spaces broke the ctime that follows, and the
// restored message lost its INTERNALDATE.
check(MboxStore.extractSender(from: Data("From: Jean Dupont\r\n\r\nbody".utf8)) == "unknown@unknown",
      "display name alone is not a sender")
check(MboxStore.extractSender(from: Data("From: Jean Dupont sales@ex.com\r\n\r\nbody".utf8)) == "sales@ex.com",
      "the address wins over the display name")
// And the whole round trip: the date written into the "From " line has to come back out.
for header in ["From: a@b.c", "From: Jean Dupont", "From: R\u{E9}my <remy@ex.com>", "Subject: none"] {
    let sender = MboxStore.extractSender(from: Data("\(header)\r\n\r\nbody".utf8))
    let line = "From \(sender) \(MboxStore.imapdateToCtime("12-Aug-2026 09:15:00 +0200"))"
    check(MboxStore.ctimeToImapDate(fromMboxFromLine: line) == "12-Aug-2026 07:15:00 +0000",
          "round trip: \(header.debugDescription)")
}

print("\nbase64 — one 8-bit byte must not empty the part")
// `String(data:encoding:.ascii)` returned nil on any byte over 127, so a single stray one
// blanked the body and made the attachment vanish entirely.
var body8 = Data("Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\nSGVsbG8gd29ybGQ=".utf8)
body8.append(0xC3)
check(EmailParser.parse(data: body8).bodyText == "Hello world", "body survives")

var att8 = Data("Content-Type: multipart/mixed; boundary=\"x\"\r\n\r\n--x\r\nContent-Type: application/pdf\r\nContent-Transfer-Encoding: base64\r\nContent-Disposition: attachment; filename=\"a.pdf\"\r\n\r\nSGVsbG8=".utf8)
att8.append(0xC3)
att8.append(Data("\r\n--x--\r\n".utf8))
check(EmailParser.parse(data: att8).attachments.first?.data == Data("Hello".utf8), "attachment survives")

print("\nMIME breadth — a wide bomb is capped like a deep one")
// maxMIMEDepth bounded how deep the tree went, nothing bounded how wide: 20 000 sibling
// parts in a 1 MB message left 20 000 decoded buffers in memory.
var wide = "Content-Type: multipart/mixed; boundary=\"w\"\r\n\r\n"
for _ in 0..<20_000 {
    wide += "--w\r\nContent-Type: application/octet-stream\r\n\r\nZm9v\r\n"
}
wide += "--w--\r\n"
let wideCount = EmailParser.parse(data: Data(wide.utf8)).attachments.count
check(wideCount <= 200, "20 000 sibling parts capped at \(wideCount)")

print("\nisBlockedHost — a domain is not an IPv6 prefix")
// "fc" and "fd" were matched as prefixes of the host string, so every domain starting
// with those two letters lost its images.
for host in ["fcbank.com", "fdj.fr", "fdn.fr", "fc-barcelona.com", "fe80.example.com"] {
    check(!MessageArchiver.isBlockedHost(host), "allowed: \(host)")
}
// The real IPv6 forms stay out, including the spellings a prefix test never caught.
for host in ["::1", "0:0:0:0:0:0:0:1", "[::1]", "fe80::1", "fe80::1%en0", "fd00::1",
             "fc00::1", "::", "::ffff:127.0.0.1", "::ffff:7f00:1"] {
    check(MessageArchiver.isBlockedHost(host), "blocked: \(host)")
}
check(!MessageArchiver.isBlockedHost("2001:4860:4860::8888"), "allowed: public IPv6")

print("\nindexCovers — a short index sends the folder back through the rebuild")
// UIDs flush every 50 messages, the index every 250. A run cut short leaves messages in
// the mbox that the state counts as downloaded and the index never learned about; the
// fast path trusted any non-empty index and they stayed invisible for good.
let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("mailkeep-indexcheck-\(UUID().uuidString)", isDirectory: true)
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mbox = tmp.appendingPathComponent("INBOX_2026-08.mbox")
try? Data(repeating: 0x41, count: 1000).write(to: mbox)
func entry(_ offset: Int64, _ length: Int) -> EmailIndexEntry {
    EmailIndexEntry(id: UUID(), from: "", to: "", cc: "", subject: "", date: nil,
                    filename: "INBOX_2026-08.mbox", offset: offset, length: length)
}
check(EmailLoader.indexCovers([mbox], entries: [entry(0, 500), entry(500, 500)]),
      "an index reaching the last byte is trusted")
check(EmailLoader.indexCovers([mbox], entries: [entry(0, 500), entry(500, 499)]),
      "one byte of slack for a rebuilt index")
check(!EmailLoader.indexCovers([mbox], entries: [entry(0, 500)]),
      "500 bytes of message the index never saw")
check(!EmailLoader.indexCovers([mbox], entries: [entry(0, 500)].map { _ in
        EmailIndexEntry(id: UUID(), from: "", to: "", cc: "", subject: "", date: nil,
                        filename: "OTHER_2026-08.mbox", offset: 0, length: 1000) }),
      "an index that describes another file entirely")

print("\nnormalizeToCRLF — what goes back up the wire is RFC 5322")
// The mbox stores LF; an IMAP APPEND carries a message whose lines end with CRLF.
// Restored messages used to go up with bare LFs, MIME boundaries included.
check(MboxStore.normalizeToCRLF(Data("a\nb\n".utf8)) == Data("a\r\nb\r\n".utf8), "LF becomes CRLF")
check(MboxStore.normalizeToCRLF(Data("a\r\nb\r\n".utf8)) == Data("a\r\nb\r\n".utf8), "CRLF left alone")
check(MboxStore.normalizeToCRLF(Data("a\r\nb\nc\n".utf8)) == Data("a\r\nb\r\nc\r\n".utf8), "mixed endings")
check(MboxStore.normalizeToCRLF(Data("\nx".utf8)) == Data("\r\nx".utf8), "LF in first position")
check(MboxStore.normalizeToCRLF(Data("no newline".utf8)) == Data("no newline".utf8), "nothing to do")
// Idempotent: a second pass must not double the CRs.
let once = MboxStore.normalizeToCRLF(Data("a\nb\n".utf8))
check(MboxStore.normalizeToCRLF(once) == once, "idempotent")
// And the full write → read → wire path, which is what a restore actually does.
let src = Data("From: a@b.c\r\nSubject: x\r\n\r\nligne1\r\nligne2\r\n".utf8)
let mboxFile = tmp.appendingPathComponent("roundtrip.mbox")
if let written = try? MboxStore.appendMessage(messageData: src,
                                              internalDate: "12-Aug-2026 09:15:00 +0200",
                                              sender: MboxStore.extractSender(from: src),
                                              to: mboxFile),
   let back = try? MboxStore.readMessage(at: written.offset, length: written.length, from: mboxFile) {
    check(back.filter { $0 == 0x0D }.isEmpty, "the mbox itself keeps LF endings")
    // The stored block ends with the blank line the mbox format puts between messages.
    check(MboxStore.normalizeToCRLF(back)
            == Data("From: a@b.c\r\nSubject: x\r\n\r\nligne1\r\nligne2\r\n\r\n".utf8),
          "the wire copy gets its CRs back")
} else {
    check(false, "mbox round trip")
}

print("\nmailbox names — modified UTF-7 is what the protocol speaks")
// Nothing decoded them, so every non-English mailbox showed its wire spelling.
for (wire, shown) in [("INBOX", "INBOX"),
                      ("Envoy&AOk-s", "Envoyés"),
                      ("&AMk-l&AOk-ments supprim&AOk-s", "Éléments supprimés"),
                      ("Caf&AOk-", "Café"),
                      ("&ZeVnLIqe-", "日本語"),
                      ("&BBoEPgRABDcEOAQ9BDA-", "Корзина"),
                      ("Sent &- Drafts", "Sent & Drafts"),
                      ("&-", "&")] {
    let got = IMAPParser.decodeMailboxName(wire)
    check(got == shown, "\(wire.debugDescription) → \(got.debugDescription)")
}
// Malformed input is shown, never swallowed.
check(IMAPParser.decodeMailboxName("&AOk") == "&AOk", "unterminated shift kept verbatim")
check(IMAPParser.decodeMailboxName("&!!!-x") == "&!!!-x", "undecodable shift kept verbatim")
check(IMAPParser.decodeMailboxName("") == "", "empty name")
// The display name goes through it; the wire name must not change — it is what SELECT
// takes and what the .mbox files are named after.
let folder = MailFolder(name: "&AMk-l&AOk-ments supprim&AOk-s")
check(folder.displayName == "Éléments supprimés", "folder displays decoded")
check(folder.name == "&AMk-l&AOk-ments supprim&AOk-s", "folder keeps its wire name")
check(MboxStore.sanitize(folder.name) == "&AMk-l&AOk-ments supprim&AOk-s",
      "the file name on disk is unchanged, so existing backups still match")

print("\nAPPEND continuation — untagged chatter is not a refusal")
// A server may send untagged responses at any moment, and commonly does during APPEND.
// Reading one line and demanding a "+" failed the restore on its very first message.
for (line, want) in [("+ Ready for literal data", IMAPParser.ContinuationOutcome.ready),
                     ("+", .ready),
                     ("* 5 EXISTS", .skip),
                     ("* 1 RECENT", .skip),
                     ("* OK [UIDNEXT 12] Predicted", .skip),
                     ("", .skip),
                     ("A0007 NO [OVERQUOTA] Not enough space", .refused),
                     ("A0007 OK done", .refused),
                     ("A00071 OK another tag", .other)] {
    let got = IMAPParser.classifyContinuationLine(line, tag: "A0007")
    check(got == want, "\(line.debugDescription) → \(got)")
}

print("\nliteral sizes — only digits are a literal marker")
check(IMAPParser.extractLiteralSize(from: "* 1 FETCH (UID 4 BODY[] {100}") == 100, "a real literal")
check(IMAPParser.extractLiteralSize(from: "* 1 FETCH (BODY[] {0}") == 0, "an empty literal")
check(IMAPParser.extractLiteralSize(from: "* 1 FETCH (BODY[] {-5}") == nil, "negative size refused")
check(IMAPParser.extractLiteralSize(from: "* 1 FETCH (BODY[] {}") == nil, "empty size refused")
check(IMAPParser.extractLiteralSize(from: "A1 OK done") == nil, "an ordinary line")

print("\nnested MIME — real mailers number their boundaries")
// "----=_Part_1" wrapping "----=_Part_12": the outer boundary is a prefix of the inner
// one, so a search for the outer delimiter also matches inside the inner's lines.
let nested = """
Content-Type: multipart/mixed; boundary="----=_Part_1"\r
\r
------=_Part_1\r
Content-Type: multipart/alternative; boundary="----=_Part_12"\r
\r
------=_Part_12\r
Content-Type: text/plain; charset=utf-8\r
\r
TEXTE BRUT\r
------=_Part_12\r
Content-Type: text/html; charset=utf-8\r
\r
<p>HTML</p>\r
------=_Part_12--\r
------=_Part_1\r
Content-Type: application/pdf\r
Content-Disposition: attachment; filename="doc.pdf"\r
\r
JVBERi0=\r
------=_Part_1--\r
"""
let nestedMsg = EmailParser.parse(data: Data(nested.utf8))
check(nestedMsg.bodyText?.contains("TEXTE BRUT") == true, "plain part found")
check(nestedMsg.bodyHTML?.contains("HTML") == true, "html part found")
check(nestedMsg.attachments.count == 1, "one attachment, not the inner parts too")
check(nestedMsg.attachments.first?.filename == "doc.pdf", "the attachment is the pdf")

print("\nstored accounts — the JSON already on disk still decodes")
// `displayName` used to be a stored field and is derived now. Every account saved by an
// earlier build still carries it, and an account that fails to decode is an account the
// user loses, password and backup history included.
let legacyJSON = """
[{"id":"3F2504E0-4F89-41D3-9A0C-0305E82C3301","label":"Perso","host":"imap.example.com",
  "port":993,"username":"a@b.c","isEnabled":true,
  "schedule":{"isEnabled":true,"intervalMinutes":60},
  "messageFilter":"seen","archiveFullContent":false,
  "folders":[{"id":"3F2504E0-4F89-41D3-9A0C-0305E82C3302","name":"INBOX",
              "displayName":"Boîte de réception","isEnabled":true},
             {"id":"3F2504E0-4F89-41D3-9A0C-0305E82C3303","name":"Envoy&AOk-s",
              "displayName":"Envoy&AOk-s","isEnabled":false}]}]
"""
if let accounts = try? JSONDecoder().decode([IMAPAccount].self, from: Data(legacyJSON.utf8)) {
    check(accounts.count == 1, "the account decodes")
    check(accounts.first?.folders.count == 2, "both folders decode")
    check(accounts.first?.folders.first?.name == "INBOX", "the wire name is what was stored")
    // The stale stored label is gone; the derived one is right in both languages.
    check(accounts.first?.folders.last?.name == "Envoy&AOk-s", "second folder keeps its wire name")
    check(accounts.first?.folders.last?.displayName == "Envoyés", "and displays decoded")
    check(accounts.first?.folders.last?.isEnabled == false, "isEnabled survives")
    // And it round-trips back out.
    if let data = try? JSONEncoder().encode(accounts),
       let again = try? JSONDecoder().decode([IMAPAccount].self, from: data) {
        check(again == accounts, "re-encoding and decoding gives the same accounts")
    } else {
        check(false, "round trip through JSON")
    }
} else {
    check(false, "legacy account JSON decodes at all")
}

print("\nRFC 2047 — adjacent encoded words join without a space")
// §6.2: whitespace separating two adjacent encoded words is not part of the text. An
// encoded word holds at most 75 characters, so every long non-ASCII subject arrives split
// into several — the spurious space landed in nearly all of them, index included.
check(EmailParser.decodeHeaderValue("=?UTF-8?B?SGVs?= =?UTF-8?B?bG8=?=") == "Hello",
      "two words, one space between them")
check(EmailParser.decodeHeaderValue("=?UTF-8?B?UsOpdW5pb24g?= =?UTF-8?B?ZGUgbHVuZGk=?=") == "Réunion de lundi",
      "a real French subject as a client would split it")
check(EmailParser.decodeHeaderValue("Re: =?UTF-8?B?w6l0w6k=?=") == "Re: été",
      "the space after plain text is kept")
check(EmailParser.decodeHeaderValue("=?ISO-8859-1?Q?Caf=E9?=") == "Café", "Q / latin-1")
check(EmailParser.decodeHeaderValue("=?UTF-8?Q?Bonjour_le_monde?=") == "Bonjour le monde",
      "underscore is a space in a Q word")
check(EmailParser.decodeHeaderValue("=?windows-1252?Q?It=92s?=") == "It’s", "windows-1252")
check(EmailParser.decodeHeaderValue("plain") == "plain", "nothing encoded")
// A fold puts the two words on separate lines; joining them must not leave the space either.
let foldedSubject = EmailParser.parse(data: Data(
    "Subject: =?UTF-8?B?SGVs?=\r\n =?UTF-8?B?bG8=?=\r\nFrom: a@b.c\r\n\r\nx".utf8))
check(foldedSubject.subject == "Hello", "word split across a folded header")

print("\nindex format — an index from an older build rebuilds itself")
// Old indexes are a bare array and hold subjects decoded before the fix above.
let idxURL = tmp.appendingPathComponent("legacy_index.json")
let legacyEntry = """
[{"id":"3F2504E0-4F89-41D3-9A0C-0305E82C3304","from":"a@b.c","to":"","cc":"",
  "subject":"Sujet ancien","filename":"INBOX_2026-08.mbox","offset":0,"length":10,
  "hasAttachments":false}]
"""
try? Data(legacyEntry.utf8).write(to: idxURL)
check(EmailIndexStore(indexURL: idxURL).load().isEmpty, "a bare array reads as empty")
// And what this build writes round-trips.
let store = EmailIndexStore(indexURL: tmp.appendingPathComponent("new_index.json"))
let written = [EmailIndexEntry(id: UUID(), from: "a@b.c", to: "", cc: "", subject: "Réunion",
                               date: nil, filename: "INBOX_2026-08.mbox", offset: 0, length: 10)]
try? store.save(written)
check(store.load().first?.subject == "Réunion", "what this build writes reads back")

print("\nbody charsets and transfer encodings")
var latin = Data("Content-Type: text/plain; charset=iso-8859-1\r\n\r\n".utf8)
latin.append(contentsOf: [0x43, 0x61, 0x66, 0xE9])            // "Café" in latin-1
check(EmailParser.parse(data: latin).bodyText == "Café", "iso-8859-1 body")
var cp1252 = Data("Content-Type: text/plain; charset=windows-1252\r\n\r\n".utf8)
cp1252.append(contentsOf: [0x49, 0x74, 0x92, 0x73])           // Outlook's curly apostrophe
check(EmailParser.parse(data: cp1252).bodyText == "It’s", "windows-1252 body")
func parsed(_ headers: String, _ body: String) -> EmailMessage {
    EmailParser.parse(data: Data((headers + "\r\n\r\n" + body).utf8))
}
check(parsed("Content-Type: text/plain; charset=x-nope", "repli").bodyText == "repli",
      "an unknown charset falls back rather than blanking the body")
check(parsed("Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable",
             "Caf=C3=A9 et =\r\nsuite").bodyText == "Café et suite",
      "quoted-printable, escape and soft line break")
check(parsed("Content-Type: text/plain\r\nContent-Transfer-Encoding: quoted-printable",
             "a=ZZb").bodyText == "a=ZZb", "an invalid QP escape is kept verbatim")
// A boundary is a quoted string: it may hold the character that separates parameters.
let semi = EmailParser.parse(data: Data(
    "Content-Type: multipart/mixed; boundary=\"a;b\"\r\n\r\n--a;b\r\nContent-Type: text/plain\r\n\r\nDEDANS\r\n--a;b--\r\n".utf8))
check(semi.bodyText?.contains("DEDANS") == true, "boundary containing a semicolon")
for raw in ["Wed, 12 Aug 2026 09:15:00 +0200", "12 Aug 2026 09:15:00 +0200",
            "Wed, 12 Aug 2026 09:15:00 GMT", "Wed, 2 Aug 2026 09:15:00 +0200",
            "Wed, 12 Aug 2026 09:15:00 +0200 (CEST)"] {
    check(parsed("Date: \(raw)", "x").date != nil, "date: \(raw)")
}
check(parsed("Date: pas une date", "x").date == nil, "an unparseable date is nil, not now")

print("\noffsets — writing and rebuilding an index must agree")
// An .eml archive is named after its mbox file plus its byte offset. Were a rebuilt index
// to compute different offsets, every "Copie archivée" button would quietly disappear.
// A name of its own: the indexCovers check above already wrote INBOX_2026-08.mbox here.
let roundMbox = tmp.appendingPathComponent("ROUNDTRIP_2026-08.mbox")
var writtenOffsets: [Int64] = []
for i in 1...5 {
    let raw = Data("From: exp\(i)@ex.com\r\nSubject: Message \(i)\r\n\r\nCorps \(i)\r\nFrom the start of a line\r\n".utf8)
    if let w = try? MboxStore.appendMessage(messageData: raw,
                                            internalDate: "1\(i)-Aug-2026 09:15:00 +0200",
                                            sender: MboxStore.extractSender(from: raw),
                                            to: roundMbox) {
        writtenOffsets.append(w.offset)
    }
}
let rebuilt = (try? MboxStore.messageRanges(in: roundMbox)) ?? []
check(rebuilt.map(\.offset) == writtenOffsets, "offsets identical: \(writtenOffsets) vs \(rebuilt.map(\.offset))")
for (i, r) in rebuilt.enumerated() {
    let text = String(data: (try? MboxStore.readMessage(at: r.offset, length: r.length, from: roundMbox)) ?? Data(),
                      encoding: .utf8) ?? ""
    check(text.contains("Corps \(i + 1)"), "message \(i + 1) reads back")
    // "From " opening a line is escaped going in and must come back unquoted.
    check(text.contains("From the start of a line") && !text.contains(">From the start"),
          "message \(i + 1) un-escaped exactly once")
}

print("\n.eml archive — a real message any mail client can re-import")
let archiveSource = Data("""
From: Rémy <remy@ex.com>\r
To: Alex <alex@ex.com>\r
Subject: =?UTF-8?B?UsOpdW5pb24g?= =?UTF-8?B?ZGUgbHVuZGk=?=\r
Message-ID: <abc123@ex.com>\r
Date: Wed, 12 Aug 2026 09:15:00 +0200\r
Content-Type: multipart/mixed; boundary="b1"\r
\r
--b1\r
Content-Type: text/html; charset=utf-8\r
\r
<p>Bonjour <b>Alex</b> — accentué</p>\r
--b1\r
Content-Type: application/pdf\r
Content-Transfer-Encoding: base64\r
Content-Disposition: attachment; filename="rapport été.pdf"\r
\r
JVBERi0xLjQK\r
--b1--\r
""".utf8)
let emlURL = tmp.appendingPathComponent("archive.eml")
await MessageArchiver.archive(rfc822: archiveSource, to: emlURL)
if let eml = try? Data(contentsOf: emlURL) {
    let back = EmailParser.parse(data: eml)
    check(back.subject == "Réunion de lundi", "subject survives")
    check(back.from.contains("remy@ex.com"), "From survives")
    check(back.messageID == "<abc123@ex.com>", "Message-ID kept — re-importing does not duplicate")
    check(back.date != nil, "Date survives")
    check(back.bodyHTML?.contains("accentué") == true, "html body and accents survive")
    check(back.attachments.count == 1, "one attachment")
    check(back.attachments.first?.filename == "rapport été.pdf", "RFC 2231 filename survives")
    check(back.attachments.first?.data == Data("%PDF-1.4\n".utf8), "attachment bytes intact")
    let rendered = MessageArchiver.renderHTML(fromEML: eml)
    check(rendered.contains("Bonjour"), "the offline view renders the body")
    check(!rendered.contains("cid:"), "no unresolved cid: left in the offline view")
} else {
    check(false, ".eml archive written at all")
}

print(failures == 0 ? "\nAll green." : "\n\(failures) failure(s).")
if failures > 0 { exit(1) }
}
}
