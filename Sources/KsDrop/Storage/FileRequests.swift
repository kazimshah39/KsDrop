import CryptoKit
import Foundation

struct FileRequest: Codable, Identifiable, Equatable, Sendable {
    static let prefix = "_ksdrop-incoming/"
    static let durations = [900, 3_600, 86_400]
    static let sizes = [10, 25, 50, 100]
    static let fileCounts = 1...20
    static let contentType = "application/octet-stream"

    let id: UUID
    let title: String
    let created: Int64
    let duration: Int
    let maxBytes: Int
    let fileCount: Int

    var slots: ClosedRange<Int> { 1...fileCount }
    func key(for slot: Int) throws -> String {
        guard slots.contains(slot) else { throw SetupIssue("This file slot isn’t part of the request.") }
        return Self.prefix + id.uuidString.lowercased() + "/\(slot)"
    }
    var expiresAt: Int64 { created + Int64(duration) }
    var creationDate: Date { Date(timeIntervalSince1970: Double(created)) }
    var expiryDate: Date { Date(timeIntervalSince1970: Double(expiresAt)) }
    var isExpired: Bool { hasExpired(at: .now) }

    func hasExpired(at date: Date) -> Bool { date >= expiryDate }
    var label: String { title.isEmpty ? "File request" : title }

    init(title: String, duration: Int, megabytes: Int, fileCount: Int = 1, now: Date = .now) throws {
        guard Self.fileCounts.contains(fileCount) else { throw SetupIssue("Choose a file count from 1 to 20.") }
        guard Self.durations.contains(duration), Self.sizes.contains(megabytes) else {
            throw SetupIssue("Choose a supported expiry and file size.")
        }
        id = UUID()
        var titleBytes = 0
        self.title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80).prefix { character in
            titleBytes += String(character).utf8.count
            return titleBytes <= 320
        })
        created = Int64(now.timeIntervalSince1970)
        self.duration = duration
        maxBytes = megabytes * 1_000_000
        self.fileCount = fileCount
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

/// The only shared secret is the 128-bit fragment, which never goes to the object server.
/// Encrypt the packet before sending it to the bucket, with a separate derived key for lookup.
struct EncryptedRequestLink: Sendable {
    static let recordPrefix = "_ksdrop-requests-v3/"
    let url: URL
    let recordKey: String
    let record: Data

    init(request: FileRequest, uploads: [URL], page: URL, secret: SymmetricKey = SymmetricKey(size: .bits128)) throws {
        guard secret.bitCount == 128, var link = URLComponents(url: page, resolvingAgainstBaseURL: false) else {
            throw Self.invalid
        }
        func derive(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data(),
                                   info: Data("ksdrop-request-v3:\(purpose)".utf8), outputByteCount: 16)
        }
        link.fragment = secret.withUnsafeBytes { Self.base64url(Data($0)) }
        let lookup = derive("lookup").withUnsafeBytes { Self.base64url(Data($0)) }
        let payload = try Self.payload(request: request, uploads: uploads)
        guard let url = link.url,
              let record = try AES.GCM.seal(payload, using: derive("encryption")).combined else { throw Self.invalid }
        self.url = url
        recordKey = Self.recordPrefix + lookup
        self.record = record
    }

    static func isValidFragment(_ value: String) -> Bool {
        // A canonical unpadded base64url encoding of 16 bytes ends in A, Q, g, or w.
        value.wholeMatch(of: #/[A-Za-z0-9_-]{21}[AQgw]/#) != nil
    }

    private static let invalid = SetupIssue("Couldn’t build the short request link. Recheck File Requests setup.")

    // Version, option indexes, count, UInt32 signing time (big endian), 16-byte request ID,
    // 16-byte access key ID, N 32-byte signatures in slot order, then up to 320 UTF-8 title bytes.
    private static func payload(request: FileRequest, uploads: [URL]) throws -> Data {
        let queries = uploads.map { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems ?? [] }
        guard uploads.count == request.fileCount,
              let credential = queries.first?.first(where: { $0.name == "X-Amz-Credential" })?.value,
              let key = credential.split(separator: "/").first, let keyBytes = hex(String(key), count: 16),
              let time = UInt32(exactly: request.created),
              let duration = FileRequest.durations.firstIndex(of: request.duration),
              let size = FileRequest.sizes.firstIndex(of: request.maxBytes / 1_000_000) else { throw invalid }
        var data = Data([3, UInt8(duration << 2 | size), UInt8(request.fileCount)])
        data.append(contentsOf: withUnsafeBytes(of: time.bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: request.id.uuid) { Array($0) })
        data.append(contentsOf: keyBytes)
        for query in queries {
            guard query.first(where: { $0.name == "X-Amz-Credential" })?.value == credential,
                  let signature = query.first(where: { $0.name == "X-Amz-Signature" })?.value,
                  let bytes = hex(signature, count: 32) else { throw invalid }
            data.append(contentsOf: bytes)
        }
        data.append(contentsOf: request.title.utf8)
        return data
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func hex(_ value: String, count: Int) -> [UInt8]? {
        let input = Array(value.utf8)
        guard input.count == count * 2, input.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        func digit(_ byte: UInt8) -> UInt8 { byte < 58 ? byte - 48 : byte - 87 }
        return stride(from: 0, to: input.count, by: 2).map { (digit(input[$0]) << 4) | digit(input[$0 + 1]) }
    }
}

/// Static code only. The published helper never contains a request secret or bucket credentials.
struct FileRequestAgent: Sendable {
    static let key = "_ksdrop-send-v1.sh"
    static let bundled: Self? = {
        guard let file = Bundle.main.url(forResource: "send-v1", withExtension: "sh", subdirectory: "public"),
              let data = try? Data(contentsOf: file) else { return nil }
        return Self(data: data)
    }()
    let data: Data
    let checksum: String

    init(data: Data) {
        self.data = data
        checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func command(link: URL) -> String {
        let quotedLink = "'" + link.absoluteString.replacingOccurrences(of: "'", with: "'\\''") + "'"
        // The validated request link holds the origin. Do not send its fragment to the helper host.
        // Restore the one trailing newline stripped by command substitution before hashing.
        return #"""
        # Add each file's full path in quotes after ks_send on the last line. Run where the files exist (inside Docker if needed).
        ks_send() (
          fail() { echo "KsDrop: $*" >&2; exit 1; }
          [ "$#" -gt 0 ] || fail 'No files specified. Add file paths after ks_send.'
          command -v curl >/dev/null && command -v openssl >/dev/null || fail 'curl and OpenSSL are required.'
          u=\#(quotedLink)
          s=$(curl -qfsS --max-time 15 --max-filesize 131072 "${u%/\#(RequestPage.key)#*}/\#(Self.key)") || fail 'Could not download the helper. Check network access.'
          h=$(printf '%s\n' "$s" | openssl dgst -sha256 -r) && [ "${h%% *}" = \#(checksum) ] || fail 'Upload helper verification failed.'
          sh -c "$s" -- "$u" "$@"
        )
        ks_send
        """#
    }
}

/// One immutable page per public bucket, bound to its private intake target.
struct RequestPage: Sendable {
    static let key = "r"
    let data: Data

    init(intake: R2Connection, bundle: Bundle = .main) throws {
        guard intake.domain == nil, intake.accountID.wholeMatch(of: #/[a-f0-9]{32}/#) != nil,
              intake.bucket.wholeMatch(of: #/[a-z0-9][a-z0-9-]{1,61}[a-z0-9]/#) != nil else {
            throw SetupIssue("Couldn’t build a page for this private R2 bucket.")
        }
        func resource(_ filename: String) throws -> String {
            guard let url = bundle.url(forResource: filename, withExtension: nil, subdirectory: "public") else {
                throw SetupIssue("KsDrop is missing the File Requests page template.")
            }
            return try String(contentsOf: url, encoding: .utf8)
        }
        let script = try resource("request.mjs") + "\n" + resource("page.mjs")
        let style = try resource("style.css")
        func hash(_ text: String) -> String { Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString() }
        let html = try resource("index.html")
            .replacingOccurrences(of: "__KSDROP_SCRIPT_HASH__", with: hash(script))
            .replacingOccurrences(of: "__KSDROP_STYLE_HASH__", with: hash(style))
            .replacingOccurrences(of: "__KSDROP_R2_ORIGIN__", with: intake.endpoint)
            .replacingOccurrences(of: "__KSDROP_ACCOUNT__", with: intake.accountID)
            .replacingOccurrences(of: "__KSDROP_BUCKET__", with: intake.bucket)
            .replacingOccurrences(of: "__KSDROP_STYLE__", with: style)
            .replacingOccurrences(of: "__KSDROP_SCRIPT__", with: script)
        data = Data(html.utf8)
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
        var pageURL: URL? = nil
        var id: UUID { request.id }
        func matches(_ connection: R2Connection?) -> Bool {
            connection?.accountID == account && connection?.bucket == bucket
        }
    }

    var entries: [Entry] = []
    static let file = URL.applicationSupportDirectory.appending(path: "KsDrop/file-requests-v3.json")

    static func load(from file: URL) throws -> Self {
        do {
            let journal = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            guard journal.entries.allSatisfy({ FileRequest.fileCounts.contains($0.request.fileCount) }) else {
                throw SetupIssue("The request journal contains an invalid slot count.")
            }
            return journal
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return Self() }
    }

    func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // The fragment can authorize uploads. Set permissions before publishing it to disk.
        let temporary = file.deletingLastPathComponent().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: try JSONEncoder().encode(self),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw SetupIssue("Couldn’t save the request on this Mac.")
        }
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary, options: .usingNewMetadataOnly)
        } else {
            try FileManager.default.moveItem(at: temporary, to: file)
        }
    }
}
