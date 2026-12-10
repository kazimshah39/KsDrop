import Foundation

struct FileRequest: Codable, Identifiable, Equatable, Sendable {
    static let prefix = "_ksdrop-incoming/"
    static let durations = [900, 3_600, 86_400]
    static let sizes = [10, 25, 50, 100]
    static let contentType = "application/octet-stream"

    let id: UUID
    let title: String
    let created: Int64
    let duration: Int
    let maxBytes: Int

    var key: String { Self.prefix + id.uuidString.lowercased() }
    var expiresAt: Int64 { created + Int64(duration) }
    var isExpired: Bool { Date.now.timeIntervalSince1970 >= Double(expiresAt) }
    var label: String { title.isEmpty ? "File request" : title }

    init(title: String, duration: Int, megabytes: Int, now: Date = .now) throws {
        guard Self.durations.contains(duration), Self.sizes.contains(megabytes) else {
            throw SetupIssue("Choose a supported expiry and file size.")
        }
        id = UUID()
        self.title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        created = Int64(now.timeIntervalSince1970)
        self.duration = duration
        maxBytes = megabytes * 1_000_000
    }

    func pageLink(site: URL, upload: URL) throws -> URL {
        struct Payload: Encodable {
            let v = 1
            let url: String
            let expiresAt: Int64
            let maxBytes: Int
            let title: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys // Copy the same link when the request is unchanged.
        let data = try encoder.encode(Payload(url: upload.absoluteString, expiresAt: expiresAt, maxBytes: maxBytes, title: title))
        var parts = URLComponents(url: site, resolvingAgainstBaseURL: false)
        parts?.fragment = data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        guard let link = parts?.url else { throw SetupIssue("Couldn’t build the request link.") }
        return link
    }

    func uploadCommand(to url: URL) -> String {
        // Edit FILE only; expand quoted paths without interpreting names as shell syntax.
        let quotedURL = "'" + url.absoluteString.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
        FILE='./file-to-send.pdf'
        NAME=$(basename -- "$FILE")
        ENCODED=$(printf '%s' "$NAME" | LC_ALL=C od -An -v -tx1 | awk '{for (i=1; i<=NF; i++) printf "%%%s", $i}')
        curl --fail --show-error --globoff --upload-file "$FILE" \\
          --header 'Content-Type: application/octet-stream' --header 'If-None-Match: *' \\
          --header "Content-Disposition: attachment; filename*=UTF-8''$ENCODED" \\
          \(quotedURL)
        """
    }

    static func filename(from disposition: String?) -> String {
        let prefix = "attachment; filename*=UTF-8''"
        guard let disposition, disposition.utf8.count <= 4096, disposition.hasPrefix(prefix),
              let decoded = disposition.dropFirst(prefix.count).removingPercentEncoding else { return "Received File" }
        let safe = decoded.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || "/\\:".unicodeScalars.contains(scalar) ? "-" : String(scalar)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = String(safe.drop(while: { $0 == "." || $0 == " " }).prefix(160))
        var bytes = 0
        let bounded = filename.prefix { character in
            bytes += String(character).utf8.count
            return bytes <= 240
        }
        return bounded.isEmpty ? "Received File" : String(bounded)
    }
}

struct FileRequestSetupChecks: Equatable, Sendable {
    enum Check: Equatable, Sendable {
        case passed
        case needsAttention(String)
    }

    let privacy: Check
    let browserUploads: Check

    var passed: Bool { privacy == .passed && browserUploads == .passed }
}

struct ReceivedRequestFile: Equatable, Sendable {
    let filename: String
    let bytes: Int64
    let etag: String
}

struct FileRequestJournal: Codable, Sendable {
    struct Entry: Codable, Identifiable, Sendable {
        let request: FileRequest
        let account: String
        let bucket: String
        let keyID: String
        var id: UUID { request.id }
        func matches(_ connection: R2Connection?) -> Bool {
            connection?.accountID == account && connection?.bucket == bucket
        }
    }

    var entries: [Entry] = []
    static let file = URL.applicationSupportDirectory.appending(path: "KsDrop/file-requests.json")

    static func load(from file: URL) throws -> Self {
        do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return Self() }
    }

    func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
