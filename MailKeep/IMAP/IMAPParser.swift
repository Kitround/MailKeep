import Foundation

enum IMAPParser {

    static func parseLine(_ line: String) -> IMAPResponseLine {
        if line.hasPrefix("+ ") {
            return .continuation(text: String(line.dropFirst(2)))
        }
        if line.hasPrefix("* ") {
            let rest = String(line.dropFirst(2))
            let parts = rest.split(separator: " ", maxSplits: 1)
            let keyword = parts.first.map(String.init) ?? ""
            let remainder = parts.count > 1 ? String(parts[1]) : ""
            return .untagged(keyword: keyword, rest: remainder)
        }
        // Tagged: "A001 OK ..." or "A001 NO ..."
        let parts = line.split(separator: " ", maxSplits: 2)
        if parts.count >= 2 {
            let tag = String(parts[0])
            let statusStr = String(parts[1])
            let text = parts.count > 2 ? String(parts[2]) : ""
            let status = IMAPResponseLine.TaggedStatus.from(statusStr)
            return .tagged(tag: tag, status: status, text: text)
        }
        return .untagged(keyword: line, rest: "")
    }

    /// What a line means while a command is waiting for its "+" continuation.
    enum ContinuationOutcome: Equatable {
        case ready      // the "+" we were waiting for
        case refused    // the command answered instead: it was rejected
        case skip       // untagged chatter, keep reading
        case other      // anything else — hand it to the caller to decide
    }

    /// A server may send untagged responses at any moment (RFC 3501 §2.2.2), and commonly
    /// does during APPEND. Reading exactly one line and demanding a "+" meant a stray
    /// `* 5 EXISTS` failed the whole restore on its first message.
    static func classifyContinuationLine(_ line: String, tag: String) -> ContinuationOutcome {
        if line.hasPrefix("+") { return .ready }
        if line.hasPrefix(tag + " ") { return .refused }
        if line.isEmpty || line.hasPrefix("* ") { return .skip }
        return .other
    }

    static func extractLiteralSize(from line: String) -> Int? {
        guard line.hasSuffix("}") else { return nil }
        guard let open = line.lastIndex(of: "{") else { return nil }
        let sizeStr = line[line.index(after: open)..<line.index(before: line.endIndex)]
        // Digits only: `Int("-5")` parses, and a negative size is not a literal marker.
        guard !sizeStr.isEmpty, sizeStr.allSatisfy(\.isNumber) else { return nil }
        return Int(sizeStr)
    }

    /// Quote an IMAP string, escaping backslash and double-quote. CR and LF are dropped:
    /// a quoted string cannot contain them (RFC 3501 §4.3) and letting them through would
    /// end the command line early — anything after would be read as a new command.
    static func quote(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    // Parse "* LIST (\HasNoChildren) "/" "INBOX"" → folder name
    static func parseFolderName(from line: String) -> String? {
        // Remove flags section in parens
        var rest = line
        if let closeFlags = rest.firstIndex(of: ")") {
            rest = String(rest[rest.index(after: closeFlags)...]).trimmingCharacters(in: .whitespaces)
        }
        // Skip delimiter
        let parts = rest.components(separatedBy: " ")
        guard parts.count >= 2 else { return nil }
        let namePart = parts.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespaces)
        // Unquote
        if namePart.hasPrefix("\"") && namePart.hasSuffix("\"") {
            return String(namePart.dropFirst().dropLast())
        }
        return namePart
    }

    // Parse "* SEARCH 1 2 3 100" → [1, 2, 3, 100]
    static func parseSearchUIDs(from rest: String) -> [UInt32] {
        rest.split(separator: " ").compactMap { UInt32($0) }
    }

    // Parse EXISTS count from "* 5 EXISTS"
    static func parseExists(keyword: String, rest: String) -> UInt32? {
        if rest.uppercased().hasPrefix("EXISTS") {
            return UInt32(keyword)
        }
        return nil
    }

    // Parse UIDVALIDITY from "* OK [UIDVALIDITY 1234567890] UIDs valid"
    static func parseUIDValidity(from line: String) -> UInt32? {
        parseOKBracket("UIDVALIDITY", from: line)
    }

    static func parseUIDNext(from line: String) -> UInt32? {
        parseOKBracket("UIDNEXT", from: line)
    }

    private static func parseOKBracket(_ key: String, from line: String) -> UInt32? {
        let upper = line.uppercased()
        guard let keyRange = upper.range(of: "[\(key) ") else { return nil }
        let after = line[keyRange.upperBound...]
        let value = after.prefix(while: { $0.isNumber })
        return UInt32(value)
    }

    // Extract UID from "* N FETCH (UID 42 ...)"
    static func parseUID(from rest: String) -> UInt32? {
        let upper = rest.uppercased()
        guard let range = upper.range(of: "UID ") else { return nil }
        let after = rest[range.upperBound...]
        let digits = after.prefix(while: { $0.isNumber })
        return UInt32(digits)
    }

    // MARK: - Mailbox names (modified UTF-7, RFC 3501 §5.1.3)

    /// Decodes a mailbox name from the modified UTF-7 the protocol carries them in.
    ///
    /// Anything outside printable ASCII travels as base64 of UTF-16BE between `&` and `-`,
    /// with `,` standing in for `/` and no padding. Nothing decoded it, so "Éléments
    /// supprimés" showed up in the sidebar spelled `&AMk-l&AOk-ments supprim&AOk-s`, and
    /// every non-English mailbox with it.
    ///
    /// Only for display. The undecoded name is what `SELECT` and `APPEND` take, and what
    /// the .mbox files on disk are named after — decoding it there would orphan every
    /// existing backup.
    static func decodeMailboxName(_ raw: String) -> String {
        guard raw.contains("&") else { return raw }
        var out = ""
        var i = raw.startIndex
        while i < raw.endIndex {
            guard raw[i] == "&" else {
                out.append(raw[i])
                i = raw.index(after: i)
                continue
            }
            guard let close = raw[raw.index(after: i)...].firstIndex(of: "-") else {
                // Unterminated shift — show the rest as it came rather than drop it.
                out.append(contentsOf: raw[i...])
                return out
            }
            let encoded = raw[raw.index(after: i)..<close]
            if encoded.isEmpty {
                out.append("&")                       // "&-" is a literal ampersand
            } else if let decoded = decodeModifiedBase64(String(encoded)) {
                out.append(decoded)
            } else {
                out.append(contentsOf: raw[i...close]) // undecodable: leave it verbatim
            }
            i = raw.index(after: close)
        }
        return out
    }

    private static func decodeModifiedBase64(_ s: String) -> String? {
        var b64 = s.replacingOccurrences(of: ",", with: "/")
        while b64.count % 4 != 0 { b64.append("=") }
        guard let data = Data(base64Encoded: b64), !data.isEmpty, data.count % 2 == 0 else {
            return nil
        }
        let bytes = [UInt8](data)
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        for j in stride(from: 0, to: bytes.count, by: 2) {
            units.append(UInt16(bytes[j]) << 8 | UInt16(bytes[j + 1]))
        }
        return String(decoding: units, as: UTF16.self)
    }

    // Extract INTERNALDATE value (quoted string) from FETCH response
    static func parseInternalDate(from line: String) -> String {
        guard let start = line.range(of: "INTERNALDATE \"") else { return "" }
        let after = line[start.upperBound...]
        guard let end = after.firstIndex(of: "\"") else { return "" }
        return String(after[..<end])
    }
}
