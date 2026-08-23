import Foundation
import Network

actor IMAPClient {
    private var connection: NWConnection?
    private var receiveBuffer: Data = Data()
    private var tagCounter: Int = 1
    private let timeoutSeconds: TimeInterval = 30
    /// Literals have their own cap; without this one, a server that never sends a CRLF
    /// grows the line buffer without bound.
    private let maxLineBytes = 8 * 1024 * 1024
    private var connectContinuation: CheckedContinuation<Void, Error>?

    /// `logout()` closes the connection, but no error path calls it: a refused password,
    /// a missing folder, a timeout… all left the socket open until the process ended, and
    /// repeated failures hit the server's connection limit.
    deinit { connection?.cancel() }

    // MARK: - Connect (IMAPS — TLS direct sur port 993)

    func connect(host: String, port: Int = 993) async throws {
        guard (1...65535).contains(port) else {
            throw IMAPError.connectionFailed("Port invalide : \(port)")
        }
        // Refuse legacy TLS — IMAPS must be TLS 1.2 or newer.
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        let params = NWParameters(tls: tlsOptions)

        let conn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: UInt16(port))!,   // safe: range-checked above
            using: params
        )
        self.connection = conn

        // Watchdog: a server that never reaches .ready must not hang the app forever.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.waitForReady(conn)
            }
            group.addTask { [timeoutSeconds] in
                try await Task.sleep(for: .seconds(timeoutSeconds))
                conn.cancel()
                throw IMAPError.timeout
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }

        // Discard server greeting
        _ = try await receiveLine()
    }

    private func waitForReady(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.connectContinuation = cont
            conn.stateUpdateHandler = { [weak self] state in
                // Dispatch onto the actor to avoid captured mutable state
                Task { await self?.handleConnectState(state) }
            }
            conn.start(queue: .global(qos: .userInitiated))
        }
    }

    private func handleConnectState(_ state: NWConnection.State) {
        guard let cont = connectContinuation else { return }
        switch state {
        case .ready:
            connectContinuation = nil
            cont.resume()
        case .failed(let error):
            connectContinuation = nil
            cont.resume(throwing: IMAPError.connectionFailed(error.localizedDescription))
        case .cancelled:
            connectContinuation = nil
            cont.resume(throwing: IMAPError.serverDisconnected)
        default:
            break
        }
    }

    // MARK: - Login / Logout

    func login(username: String, password: String) async throws {
        let tag = nextTag()
        if password.allSatisfy(\.isASCII) && !password.contains("\r") && !password.contains("\n") {
            let cmd = "\(tag) LOGIN \(IMAPParser.quote(username)) \(IMAPParser.quote(password))\r\n"
            try await sendRaw(cmd)
        } else {
            // RFC 3501 quoted strings are 7-bit only — send non-ASCII passwords as a literal.
            let pwBytes = Data(password.utf8)
            try await sendRaw("\(tag) LOGIN \(IMAPParser.quote(username)) {\(pwBytes.count)}\r\n")
            let contLine = try await awaitContinuation(tag: tag)
            guard contLine.hasPrefix("+") else {
                throw IMAPError.authenticationFailed(contLine)
            }
            try await sendData(pwBytes)
            try await sendRaw("\r\n")
        }
        let resp = try await awaitTagged(tag: tag)
        guard case .tagged(_, let status, _) = resp.tagged, status == .ok else {
            throw IMAPError.authenticationFailed(responseText(resp.tagged))
        }
    }

    /// Waits for the server's "+" continuation, stepping over anything untagged on the
    /// way. A server may send untagged responses at any moment (RFC 3501 §2.2.2) and
    /// commonly does during APPEND — an `* 5 EXISTS` arriving before the continuation
    /// made the whole restore fail on the first message.
    private func awaitContinuation(tag: String) async throws -> String {
        while true {
            let line = try await receiveLine()
            switch IMAPParser.classifyContinuationLine(line, tag: tag) {
            case .skip:                     continue
            case .ready, .refused, .other:  return line
            }
        }
    }

    func logout() async throws {
        let tag = nextTag()
        try await sendRaw("\(tag) LOGOUT\r\n")
        _ = try? await awaitTagged(tag: tag)
        connection?.cancel()
        connection = nil
    }

    // MARK: - List Folders

    func listFolders() async throws -> [String] {
        let tag = nextTag()
        try await sendRaw("\(tag) LIST \"\" \"*\"\r\n")
        let resp = try await awaitTagged(tag: tag)
        var folders: [String] = []
        for line in resp.untagged {
            switch line {
            case .untagged(let kw, let rest) where kw.uppercased() == "LIST":
                if let name = IMAPParser.parseFolderName(from: rest) {
                    folders.append(name)
                }
            case .untaggedWithLiteral(let kw, _, let body) where kw.uppercased() == "LIST":
                // A mailbox name is an astring, so the server may send it as a literal
                // rather than a quoted string. Only the quoted form was read, and those
                // folders simply never appeared in the picker.
                if let name = String(data: body, encoding: .utf8), !name.isEmpty {
                    folders.append(name)
                }
            default:
                continue
            }
        }
        return folders
    }

    // MARK: - Select Folder

    func selectFolder(_ name: String) async throws -> FolderStatus {
        let tag = nextTag()
        try await sendRaw("\(tag) SELECT \(IMAPParser.quote(name))\r\n")
        let resp = try await awaitTagged(tag: tag)

        guard case .tagged(_, let status, _) = resp.tagged, status == .ok else {
            throw IMAPError.folderNotFound(name)
        }

        var fs = FolderStatus(name: name)
        for line in resp.untagged {
            switch line {
            case .untagged(let kw, let rest):
                if let exists = IMAPParser.parseExists(keyword: kw, rest: rest) {
                    fs.exists = exists
                }
                if let uv = IMAPParser.parseUIDValidity(from: "* \(kw) \(rest)") {
                    fs.uidValidity = uv
                }
                if let un = IMAPParser.parseUIDNext(from: "* \(kw) \(rest)") {
                    fs.uidNext = un
                }
            default: break
            }
        }
        return fs
    }

    // MARK: - Fetch UIDs

    /// Fetches every UID matching the given filter (ALL, SEEN, UNSEEN, FLAGGED).
    func fetchAllUIDs(filter: MessageFilter) async throws -> [UInt32] {
        try await searchUIDs(command: "UID SEARCH \(filter.imapCriterion)")
    }

    private func searchUIDs(command: String) async throws -> [UInt32] {
        let tag = nextTag()
        try await sendRaw("\(tag) \(command)\r\n")
        let resp = try await awaitTagged(tag: tag)
        // RFC 3501 §7.4.2 allows the server to spread results across multiple SEARCH lines.
        var uids: [UInt32] = []
        for line in resp.untagged {
            if case .untagged(let kw, let rest) = line, kw.uppercased() == "SEARCH" {
                uids.append(contentsOf: IMAPParser.parseSearchUIDs(from: rest))
            }
        }
        return Array(Set(uids)).sorted()
    }

    // MARK: - Fetch Message

    func fetchMessage(uid: UInt32) async throws -> FetchedMessage {
        let tag = nextTag()
        // BODY.PEEK[] reads the content without touching the \Seen flag
        try await sendRaw("\(tag) UID FETCH \(uid) (FLAGS INTERNALDATE BODY.PEEK[])\r\n")
        let resp = try await awaitTagged(tag: tag)

        // Find the untagged FETCH response with literal body
        for line in resp.untagged {
            if case .untaggedWithLiteral(_, let header, let body) = line {
                let internalDate = IMAPParser.parseInternalDate(from: header)
                let parsedUID = IMAPParser.parseUID(from: header) ?? uid
                return FetchedMessage(uid: parsedUID, rfc822: body, internalDate: internalDate)
            }
        }
        throw IMAPError.unexpectedResponse("No FETCH literal for UID \(uid)")
    }

    // MARK: - Append (restore)

    func appendMessage(to folder: String, data rawData: Data, internalDate: String?) async throws {
        // The mbox on disk stores LF line endings; RFC 5322 — and so the message this
        // literal carries — wants CRLF. The byte count below is taken after the fix, so
        // the literal size and what is actually sent stay in step.
        let data = MboxStore.normalizeToCRLF(rawData)
        let tag = nextTag()
        let size = data.count
        var cmd = "\(tag) APPEND \(IMAPParser.quote(folder)) (\\Seen)"
        if let date = internalDate, !date.isEmpty {
            cmd += " \"\(date)\""
        }
        cmd += " {\(size)}\r\n"
        try await sendRaw(cmd)

        // Wait for continuation "+", stepping over untagged responses on the way.
        let contLine = try await awaitContinuation(tag: tag)
        guard contLine.hasPrefix("+") else {
            throw IMAPError.appendFailed("Expected continuation, got: \(contLine)")
        }

        try await sendData(data)
        try await sendRaw("\r\n")

        let resp = try await awaitTagged(tag: tag)
        guard case .tagged(_, let status, let text) = resp.tagged, status == .ok else {
            throw IMAPError.appendFailed(responseText(resp.tagged))
        }
        _ = text
    }

    // MARK: - Low-level I/O

    private func sendRaw(_ string: String) async throws {
        guard let conn = connection else { throw IMAPError.serverDisconnected }
        let data = string.data(using: .utf8)!
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let e = error { cont.resume(throwing: e) }
                else { cont.resume() }
            })
        }
    }

    private func sendData(_ data: Data) async throws {
        guard let conn = connection else { throw IMAPError.serverDisconnected }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let e = error { cont.resume(throwing: e) }
                else { cont.resume() }
            })
        }
    }

    private func rawReceive() async throws -> Data {
        guard let conn = connection else { throw IMAPError.serverDisconnected }
        // Race the receive against a watchdog. NWConnection.receive has no native
        // timeout — without this, a stalled server hangs the backup forever and the
        // Stop button has no effect. On timeout the connection is cancelled, which
        // also unblocks the pending receive callback.
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                        if let e = error { cont.resume(throwing: e); return }
                        if isComplete && (data == nil || data!.isEmpty) {
                            cont.resume(throwing: IMAPError.serverDisconnected); return
                        }
                        cont.resume(returning: data ?? Data())
                    }
                }
            }
            group.addTask { [timeoutSeconds] in
                try await Task.sleep(for: .seconds(timeoutSeconds))
                conn.cancel()
                throw IMAPError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw IMAPError.timeout }
            return first
        }
    }

    func receiveLine() async throws -> String {
        let crlf = Data([0x0D, 0x0A])
        while true {
            if let range = receiveBuffer.range(of: crlf) {
                // Force genuine heap copies — removeSubrange/slice on NSData-backed Data creates
                // NSSubrangeData with an accumulating internal offset that overflows rangeOfData.
                let lineData = receiveBuffer.withUnsafeBytes { src in
                    Data(bytes: src.baseAddress!, count: range.lowerBound)
                }
                let upperBound = range.upperBound
                let remaining = receiveBuffer.count - upperBound
                receiveBuffer = remaining > 0
                    ? receiveBuffer.withUnsafeBytes { src in
                        Data(bytes: src.baseAddress!.advanced(by: upperBound), count: remaining)
                      }
                    : Data()
                return String(data: lineData, encoding: .utf8) ?? String(data: lineData, encoding: .isoLatin1) ?? ""
            }
            guard receiveBuffer.count <= maxLineBytes else {
                connection?.cancel()
                throw IMAPError.literalTooLarge(receiveBuffer.count)
            }
            let chunk = try await rawReceive()
            receiveBuffer.append(chunk)
        }
    }

    private func receiveBytes(_ count: Int) async throws -> Data {
        guard count >= 0, count < 200_000_000 else { throw IMAPError.literalTooLarge(count) }
        while receiveBuffer.count < count {
            let chunk = try await rawReceive()
            receiveBuffer.append(chunk)
        }
        // Force genuine heap copies — removeFirst on NSData-backed Data creates NSSubrangeData
        // with an accumulating internal offset that overflows rangeOfData:options:range:.
        let result = receiveBuffer.withUnsafeBytes { src in
            Data(bytes: src.baseAddress!, count: count)
        }
        let remaining = receiveBuffer.count - count
        receiveBuffer = remaining > 0
            ? receiveBuffer.withUnsafeBytes { src in
                Data(bytes: src.baseAddress!.advanced(by: count), count: remaining)
              }
            : Data()
        return result
    }

    // MARK: - Command helpers

    func awaitTagged(tag: String) async throws -> CollectedResponse {
        var untagged: [IMAPResponseLine] = []
        var lastLiteral: Data? = nil

        while true {
            let line = try await receiveLine()
            guard !line.isEmpty else { continue }

            if let literalSize = IMAPParser.extractLiteralSize(from: line) {
                let bodyData = try await receiveBytes(literalSize)
                // consume trailing CRLF or ")" line after literal
                let closingLine = try await receiveLine()
                _ = closingLine
                lastLiteral = bodyData
                let parsed = IMAPParser.parseLine(line)
                if case .untagged(let kw, let rest) = parsed {
                    untagged.append(.untaggedWithLiteral(keyword: kw, header: "* \(kw) \(rest)", body: bodyData))
                }
                continue
            }

            let parsed = IMAPParser.parseLine(line)
            switch parsed {
            case .tagged(let t, _, _) where t == tag:
                return CollectedResponse(tagged: parsed, untagged: untagged, literalBody: lastLiteral)
            case .tagged(let t, _, _):
                // unexpected tag — treat as untagged
                untagged.append(.untagged(keyword: t, rest: line))
            case .untagged, .continuation:
                untagged.append(parsed)
            case .untaggedWithLiteral:
                untagged.append(parsed)
            }
        }
    }

    private func nextTag() -> String {
        let tag = String(format: "A%04d", tagCounter)
        tagCounter += 1
        return tag
    }

    private func responseText(_ line: IMAPResponseLine) -> String {
        switch line {
        case .tagged(_, _, let text): return text
        case .untagged(let kw, let rest): return "\(kw) \(rest)"
        default: return ""
        }
    }
}
