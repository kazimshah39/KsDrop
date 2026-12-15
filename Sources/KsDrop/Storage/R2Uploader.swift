import Foundation
import NIOHTTP1
import SotoS3
import SotoSignerV4
import UniformTypeIdentifiers

protocol UploadStorage: Sendable {
    func verifyConnection() async throws
    /// Returns the same link as a successful upload, without contacting storage.
    func link(for file: StagedUpload) throws -> URL
    func verifyPublicLink(_ url: URL) async throws
    func upload(file: StagedUpload, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
}

/// Cloudflare R2 only. The data path retains the signed, disk-streamed PUT
/// and bounded multipart flow; Soto handles the small multipart control calls.
final class R2Uploader: UploadStorage {
    static let multipartThreshold: Int64 = 64 * 1024 * 1024
    static let maxFileSize = FolderArchive.maxSize
    private static let maxConcurrentParts = 4
    private static let writeIDHeader = "x-amz-meta-ksdrop-write-id"
    private static let retryDelays = [1, 2, 4]
    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 45
        configuration.httpMaximumConnectionsPerHost = maxConcurrentParts * 2
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private let connection: R2Connection
    private let credential: StaticCredential
    private let client: AWSClient
    private let s3: S3
    private let session: URLSession
    private let multipartThreshold: Int64
    private let minimumPartSize: Int64

    convenience init(_ saved: SavedR2Connection) { self.init(saved, session: nil) }

    init(_ saved: SavedR2Connection, session: URLSession?, multipartThreshold: Int64 = R2Uploader.multipartThreshold,
         minimumPartSize: Int64 = R2Uploader.minimumPartSize, controlClient: (any AWSHTTPClient)? = nil) {
        self.session = session ?? Self.sharedSession
        self.multipartThreshold = multipartThreshold
        self.minimumPartSize = minimumPartSize
        connection = saved.connection
        credential = StaticCredential(accessKeyId: saved.connection.accessKeyID, secretAccessKey: saved.secret)
        let provider = CredentialProviderFactory.static(accessKeyId: saved.connection.accessKeyID, secretAccessKey: saved.secret)
        client = if let controlClient {
            AWSClient(credentialProvider: provider, httpClient: controlClient)
        } else {
            AWSClient(credentialProvider: provider)
        }
        s3 = S3(client: client, region: Region(rawValue: "auto"), endpoint: saved.connection.endpoint, timeout: .seconds(30))
    }

    deinit { try? client.syncShutdown() }

    func verifyConnection() async throws {
        // Never probe an existing object or send an R2 credential to the public domain.
        let token = UUID().uuidString.lowercased()
        let key = "ksdrop/check-\(token).txt"
        let expected = Data(token.utf8)
        do {
            let request = try signedRequest(method: .PUT, key: key, headers: ["Content-Type": "text/plain", "If-None-Match": "*", "Cache-Control": "no-store"])
            let (_, response) = try await session.upload(for: request, from: expected)
            try Self.check(response)
        } catch { throw R2Issue.translate(error) }

        do {
            var request = URLRequest(url: try connection.publicURL(for: key))
            request.timeoutInterval = 10
            let (bytes, response) = try await session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw R2Issue.publicDomain }
            // Read at most a few bytes even if a wrong domain returns an endless stream.
            var iterator = bytes.makeAsyncIterator()
            for byte in expected {
                guard try await iterator.next() == byte else { throw R2Issue.publicDomain }
            }
            guard try await iterator.next() == nil else { throw R2Issue.publicDomain }
        } catch {
            try? await removeProbe(key)
            if Task.isCancelled { throw CancellationError() }
            throw R2Issue.publicDomain
        }
        do { try await removeProbe(key) }
        catch { throw SetupIssue("The bucket is reachable, but KsDrop couldn’t remove its connection test. Check that the key has Object Read & Write access to this bucket.") }
    }

    enum RequestPageStatus {
        case working, restored
    }

    struct InvalidRequestPage: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Create the fixed sender page only when missing. Accept only the exact expected page.
    func ensureRequestPage(_ page: RequestPage) async throws -> (url: URL, status: RequestPageStatus) {
        try await ensureRequestAsset(key: RequestPage.key, data: page.data, mime: "text/html", label: "upload page")
    }

    /// Only called from explicit File Requests setup or repair on the selected public origin.
    func ensureRequestAgent(_ agent: FileRequestAgent) async throws -> URL {
        try await ensureRequestAsset(key: FileRequestAgent.key, data: agent.data, mime: "application/octet-stream", label: "agent helper").url
    }

    private func ensureRequestAsset(key: String, data: Data, mime: String, label: String) async throws -> (url: URL, status: RequestPageStatus) {
        let url = try connection.publicURL(for: key)
        let writeID = UUID().uuidString.lowercased()
        var status = RequestPageStatus.working
        // Check using authenticated HEAD so a missing page won't cache a public 404.
        if try await destination(key: key, writeID: writeID) == .missing {
            do {
                try await commit(key: key, writeID: writeID) {
                    let put = try signedRequest(method: .PUT, key: key, headers: [
                        "Content-Type": mime == "text/html" ? "text/html; charset=utf-8" : mime,
                        "Cache-Control": "no-store", "If-None-Match": "*", Self.writeIDHeader: writeID,
                    ])
                    let (_, response) = try await session.upload(for: put, from: data)
                    try Self.check(response)
                }
                status = .restored
            } catch R2Issue.nameTaken {
                // Another Mac may have published the same asset. Verify without overwriting.
            }
        }
        var get = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        get.httpShouldHandleCookies = false
        let (bytes, response) = try await session.bytes(for: get, delegate: PublicLinkDelegate())
        guard let http = response as? HTTPURLResponse else { throw R2Issue.unexpected }
        if http.statusCode == 429 || http.statusCode >= 500 { throw R2Issue.http(http.statusCode) }
        guard http.url == url, http.statusCode == 200, http.mimeType == mime,
              mime != "text/html" || http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("attachment") != true else {
            throw InvalidRequestPage("The public address didn’t open the \(label). Check public access and any cache rules.")
        }
        let mismatch = InvalidRequestPage("The public address returned different content for the \(label). Check the file and any cache or page rules in Cloudflare. Nothing was overwritten.")
        var iterator = bytes.makeAsyncIterator()
        for byte in data where try await iterator.next() != byte { throw mismatch }
        guard try await iterator.next() == nil else { throw mismatch }
        return (url, status)
    }

    /// Normal path: one authenticated, create-only write. Resolve uncertain replies using the write ID.
    func publishRequestRecord(_ link: EncryptedRequestLink) async throws {
        let writeID = UUID().uuidString.lowercased()
        do {
            try await commit(key: link.recordKey, writeID: writeID) {
                var put = try signedRequest(method: .PUT, key: link.recordKey, headers: [
                    "Content-Type": FileRequest.contentType, "Cache-Control": "no-store",
                    "If-None-Match": "*", Self.writeIDHeader: writeID,
                ])
                put.timeoutInterval = 15
                let (_, response) = try await session.upload(for: put, from: link.record)
                try Self.check(response)
            }
        } catch R2Issue.nameTaken {
            throw SetupIssue("That request link is already in use. Create a new link to try again.")
        } catch {
            throw R2Issue.translate(error)
        }
    }

    private func removeProbe(_ key: String) async throws {
        try await Task.detached {
            let request = try self.signedRequest(method: .DELETE, key: key)
            let (_, response) = try await self.session.data(for: request)
            try Self.check(response)
        }.value
    }

    func link(for file: StagedUpload) throws -> URL {
        try connection.publicURL(for: Self.objectKey(filename: file.name, id: file.id))
    }

    func upload(file: StagedUpload, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let key = Self.objectKey(filename: file.name, id: file.id)
        let writeID = file.id.uuidString.lowercased()
        let metadata = Self.metadata(filename: file.name)
        do {
            try Task.checkCancellation()
            let url = try link(for: file)
            let reporter = ByteProgress(total: file.size, report: progress)
            if file.size > multipartThreshold {
                try await uploadMultipart(file: file, key: key, writeID: writeID, metadata: metadata, reporter: reporter)
            } else {
                try await put(file: file, key: key, writeID: writeID, metadata: metadata, reporter: reporter)
            }
            try Task.checkCancellation()
            progress(1)
            return url
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw R2Issue.translate(error)
        }
    }

    private func put(file: StagedUpload, key: String, writeID: String, metadata: Metadata, reporter: ByteProgress) async throws {
        try await commit(key: key, writeID: writeID) {
            try await withRetries {
                reporter.update(part: 0, sent: 0)
                var headers = metadata.headers
                headers["If-None-Match"] = "*"
                headers[Self.writeIDHeader] = writeID
                let request = try signedRequest(method: .PUT, key: key, headers: headers)
                let (_, response) = try await session.upload(for: request, fromFile: file.url, delegate: PartProgress { reporter.update(part: 0, sent: $0) })
                try Self.check(response)
            }
        }
    }

    private enum Destination { case missing, occupied, ownWrite }

    private func destination(key: String, writeID: String) async throws -> Destination {
        try await withRetries {
            let request = try signedRequest(method: .HEAD, key: key)
            let (_, response) = try await session.data(for: request)
            if (response as? HTTPURLResponse)?.statusCode == 404 { return .missing }
            try Self.check(response)
            return (response as? HTTPURLResponse)?.value(forHTTPHeaderField: Self.writeIDHeader) == writeID ? .ownWrite : .occupied
        }
    }

    private func commit(key: String, writeID: String, multipart: Bool = false, operation: () async throws -> Void) async throws {
        do { try await operation() }
        catch {
            try Task.checkCancellation()
            if R2Issue.isCancellation(error) { throw CancellationError() }
            let status = R2Issue.statusCode(error)
            // A conflict or a lost reply may mean the write already succeeded.
            // Confirm ownership before accepting the pinned URL as uploaded.
            if status == 412 || status == 409 || R2Issue.isTransient(error) || status == nil || (multipart && status == 404) {
                switch try await destination(key: key, writeID: writeID) {
                case .ownWrite: return
                case .occupied: throw R2Issue.nameTaken
                case .missing: break
                }
            }
            throw error
        }
    }

    func verifyPublicLink(_ url: URL) async throws {
        try Task.checkCancellation()
        guard let target = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let address = connection.domain, let domain = URLComponents(string: address),
              target.scheme?.lowercased() == "https",
              let host = target.host?.lowercased(), host == domain.host,
              target.port == nil, target.user == nil, target.password == nil,
              target.query == nil, target.fragment == nil else {
            throw R2Issue.publicLinkHost
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        request.httpShouldHandleCookies = false
        do {
            let (_, response) = try await session.data(for: request, delegate: PublicLinkDelegate())
            try Task.checkCancellation()
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw R2Issue.publicDomain }
        } catch {
            if Task.isCancelled || R2Issue.isCancellation(error) { throw CancellationError() }
            throw R2Issue.publicDomain
        }
    }

    static func objectKey(filename: String, id: UUID) -> String {
        let stem: Substring
        let ext: Substring
        if let dot = filename.lastIndex(of: "."), dot != filename.startIndex {
            stem = filename[..<dot]
            ext = filename[filename.index(after: dot)...]
        } else {
            stem = filename[...]
            ext = ""
        }
        let cleanStem = cleanKeyComponent(stem)
        let cleanExt = cleanKeyComponent(ext)
        let name = cleanStem.isEmpty ? "File" : cleanStem
        return "\(name)-\(shortCode(for: id))" + (cleanExt.isEmpty ? "" : ".\(cleanExt)")
    }

    private static let codeAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".utf8)
    private static let codeByteOffsets = [0, 1, 2, 3, 4, 5, 9, 10]

    private static func shortCode(for id: UUID) -> String {
        // Use eight random bytes, skipping the UUID version and variant bytes.
        // Only the public suffix is shortened; R2 metadata still uses the full ID.
        var value = withUnsafeBytes(of: id.uuid) { bytes in
            codeByteOffsets.reduce(UInt64(0)) { ($0 << 8) | UInt64(bytes[$1]) }
        }
        let radix = UInt64(codeAlphabet.count)
        var code = [UInt8](repeating: 0, count: 8)
        for index in code.indices.reversed() {
            code[index] = codeAlphabet[Int(value % radix)]
            value /= radix
        }
        return String(decoding: code, as: UTF8.self)
    }

    private static func cleanKeyComponent(_ text: Substring) -> String {
        String(text).folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "[^A-Za-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    struct Metadata {
        let type: String
        let disposition: String
        var headers: [String: String] {
            ["Content-Type": type, "Content-Disposition": disposition]
        }
    }

    static func metadata(filename: String) -> Metadata {
        let ext = (filename as NSString).pathExtension.lowercased()
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        // Only allow inert, known formats inline. Everything else downloads,
        // with the original name encoded rather than inserted in the header.
        let inline: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp", "image/avif", "image/heic",
                                   "video/mp4", "video/quicktime", "audio/mpeg", "audio/mp4", "audio/wav", "text/plain"]
        // Give every format (including inline media saved from a browser) its original name.
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? "download"
        return inline.contains(mime)
            ? Metadata(type: mime, disposition: "inline; filename*=UTF-8''\(encoded)")
            : Metadata(type: "application/octet-stream", disposition: "attachment; filename*=UTF-8''\(encoded)")
    }

    private func uploadMultipart(file: StagedUpload, key: String, writeID: String, metadata: Metadata, reporter: ByteProgress) async throws {
        let partSize = Self.partSize(for: file.size, minimum: minimumPartSize)
        let count = Int((file.size + partSize - 1) / partSize)
        let reply = try await s3.createMultipartUpload(.init(bucket: connection.bucket, contentDisposition: metadata.disposition,
                                                            contentType: metadata.type, key: key, metadata: ["ksdrop-write-id": writeID]))
        guard let id = reply.uploadId, !id.isEmpty else { throw R2Issue.unexpected }

        do {
            let parts = try await withThrowingTaskGroup(of: S3.CompletedPart.self) { group in
                var next = 1
                func addPart() {
                    guard next <= count else { return }
                    let number = next
                    next += 1
                    group.addTask {
                        let offset = Int64(number - 1) * partSize
                        let length = min(partSize, file.size - offset)
                        let chunk = file.url.deletingLastPathComponent().appendingPathComponent("part-\(UUID().uuidString)")
                        defer { try? FileManager.default.removeItem(at: chunk) }
                        try Self.copyPart(from: file.url, to: chunk, offset: offset, length: length)
                        let tag = try await self.withRetries {
                            reporter.update(part: number, sent: 0)
                            let request = try self.signedRequest(method: .PUT, key: key, query: [("partNumber", String(number)), ("uploadId", id)])
                            let (_, response) = try await self.session.upload(for: request, fromFile: chunk, delegate: PartProgress { reporter.update(part: number, sent: min(length, $0)) })
                            try Self.check(response)
                            guard let tag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"), !tag.isEmpty else { throw R2Issue.unexpected }
                            return tag
                        }
                        reporter.update(part: number, sent: length)
                        return S3.CompletedPart(eTag: tag, partNumber: number)
                    }
                }
                for _ in 0..<min(count, Self.maxConcurrentParts) { addPart() }
                var uploaded: [S3.CompletedPart] = []
                while let part = try await group.next() {
                    uploaded.append(part)
                    addPart()
                }
                return uploaded.sorted { ($0.partNumber ?? 0) < ($1.partNumber ?? 0) }
            }
            try Task.checkCancellation()
            try await commit(key: key, writeID: writeID, multipart: true) {
                _ = try await s3.completeMultipartUpload(.init(bucket: connection.bucket, ifNoneMatch: "*", key: key,
                                                               multipartUpload: .init(parts: parts), uploadId: id))
            }
        } catch {
            // The parent may be cancelled. Give the abort its own uncancelled task.
            await Task.detached {
                _ = try? await self.s3.abortMultipartUpload(.init(bucket: self.connection.bucket, key: key, uploadId: id))
            }.value
            throw error
        }
    }

    private static let minimumPartSize: Int64 = 16 * 1024 * 1024

    static func partSize(for fileSize: Int64, minimum: Int64 = minimumPartSize) -> Int64 {
        let mib: Int64 = 1024 * 1024
        let target = (fileSize + 8_999) / 9_000
        return max(minimum, (target + mib - 1) / mib * mib)
    }

    private static func copyPart(from source: URL, to chunk: URL, offset: Int64, length: Int64) throws {
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try input.seek(toOffset: UInt64(offset))
        guard FileManager.default.createFile(atPath: chunk.path, contents: nil) else { throw R2Issue.localSpace }
        let output = try FileHandle(forWritingTo: chunk)
        defer { try? output.close() }
        var remaining = length
        while remaining > 0 {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: Int(min(remaining, 1024 * 1024))), !data.isEmpty else { throw R2Issue.unexpected }
            try output.write(contentsOf: data)
            remaining -= Int64(data.count)
        }
        try output.close()
    }

    static func signFileRequest(_ request: FileRequest, slot: Int = 1, using saved: SavedR2Connection) throws -> URL {
        guard !saved.connection.usesDevelopmentURL else {
            throw SetupIssue("File Requests needs a protected custom domain.")
        }
        let credentials = StaticCredential(accessKeyId: saved.connection.accessKeyID, secretAccessKey: saved.secret)
        let signer = AWSSigner(credentials: credentials, name: "s3", region: "auto")
        let raw = try objectURL(for: request.key(for: slot), connection: saved.connection)
        guard let url = signer.processURL(url: raw) else { throw R2Issue.unexpected }
        return signer.signURL(url: url, method: .PUT,
                              headers: ["Content-Type": FileRequest.contentType, "If-None-Match": "*"],
                              body: .unsignedPayload, expires: .seconds(Int64(request.duration)),
                              date: Date(timeIntervalSince1970: Double(request.created)))
    }

    func verifyFileRequests(origin: String, additionalPublicHosts: [String] = []) async throws -> FileRequestSetupChecks {
        let probe = try FileRequest(title: "", duration: 900, megabytes: 10)
        let probeKey = try probe.key(for: 1)
        let marker = Data([0x4b])
        // Use the actual signed PUT to prove the signing contract and target key work.
        let signed = try Self.signFileRequest(probe, using: .init(connection: connection, secret: credential.secretAccessKey))
        var put = URLRequest(url: signed)
        put.httpMethod = "PUT"
        put.setValue(FileRequest.contentType, forHTTPHeaderField: "Content-Type")
        put.setValue("*", forHTTPHeaderField: "If-None-Match")
        put.setValue("attachment; filename*=UTF-8''KsDrop%20probe.txt", forHTTPHeaderField: "Content-Disposition")
        do {
            try Self.check((try await session.upload(for: put, from: marker)).1)
            guard let received = try await receivedFile(for: probe), received.bytes == marker.count,
                  received.filename == "KsDrop probe.txt" else {
                throw SetupIssue("Couldn’t verify the request test file in R2.")
            }
        } catch {
            try? await removeProbe(probeKey)
            if error is SetupIssue { throw error }
            throw R2Issue.translate(error)
        }

        // These checks are independent. A missing rule must not hide a result for the other step.
        async let privacy = checkRequestPrivacy(key: probeKey, additionalPublicHosts: additionalPublicHosts)
        async let browser = checkBrowserUploads(url: signed, origin: origin)
        let checks = await FileRequestSetupChecks(privacy: privacy, browserUploads: browser)
        do { try await removeProbe(probeKey) }
        catch { throw SetupIssue("Couldn’t remove the setup test file. Check that the R2 key still has Object Read & Write access.") }
        try Task.checkCancellation()
        return checks
    }

    private func checkRequestPrivacy(key: String, additionalPublicHosts: [String]) async -> FileRequestSetupChecks.Check {
        guard let address = connection.domain else {
            do {
                var targets = [try Self.objectURL(for: key, connection: connection)]
                for host in additionalPublicHosts {
                    guard R2Connection.isManagedHost(host) else { return .needsAttention("Cloudflare returned an invalid intake bucket address.") }
                    let route = try R2Connection(accountID: connection.accountID, bucket: connection.bucket, domain: host, accessKeyID: connection.accessKeyID)
                    targets.append(try route.publicURL(for: key))
                }
                for (index, target) in targets.enumerated() {
                    var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                    request.httpShouldHandleCookies = false
                    let (bytes, response) = try await session.bytes(for: request)
                    guard response.url == target, let status = (response as? HTTPURLResponse)?.statusCode else {
                        return .needsAttention("R2 didn’t confirm that unsigned downloads are blocked.")
                    }
                    if [401, 403, 404].contains(status) { continue }
                    // R2's S3 endpoint can report missing authorization as HTTP 400.
                    // Accept only that exact XML error, never arbitrary 400s or successful reads.
                    if index == 0 && status == 400 {
                        var body = Data()
                        for try await byte in bytes {
                            if body.count == 1024 { break }
                            body.append(byte)
                        }
                        if String(decoding: body, as: UTF8.self).contains("<Error><Code>InvalidArgument</Code><Message>Authorization</Message></Error>") { continue }
                    }
                    return .needsAttention("R2 didn’t confirm that unsigned downloads are blocked.")
                }
                return .passed
            } catch {
                return .needsAttention("Couldn’t verify that the intake bucket blocks unsigned downloads.")
            }
        }
        let hosts = Set(additionalPublicHosts + [URL(string: address)?.host].compactMap { $0 })
        guard !hosts.isEmpty else { return .needsAttention("The bucket has no public domain to check.") }
        for host in hosts.sorted() {
            do {
                let domain = try R2Connection(accountID: connection.accountID, bucket: connection.bucket,
                                              domain: host, accessKeyID: connection.accessKeyID)
                var request = URLRequest(url: try domain.publicURL(for: key))
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                let (_, response) = try await session.bytes(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode
                if status == 403 { continue }
                if let status, (200..<300).contains(status) {
                    return .needsAttention("\(host) still allows public downloads of received files.")
                }
                let code = status.map { " (HTTP \($0))" } ?? ""
                return .needsAttention("\(host) didn’t confirm that public downloads are blocked\(code).")
            } catch {
                return .needsAttention("Couldn’t reach \(host) to check that received files are private.")
            }
        }
        return .passed
    }

    private func checkBrowserUploads(url: URL, origin: String) async -> FileRequestSetupChecks.Check {
        let headers = ["content-type", "if-none-match", "content-disposition"]
        var preflight = URLRequest(url: url)
        preflight.httpMethod = "OPTIONS"
        preflight.setValue(origin, forHTTPHeaderField: "Origin")
        preflight.setValue("PUT", forHTTPHeaderField: "Access-Control-Request-Method")
        preflight.setValue(headers.joined(separator: ", "), forHTTPHeaderField: "Access-Control-Request-Headers")
        do {
            let (_, reply) = try await session.data(for: preflight)
            guard let http = reply as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == origin,
                  Self.headerList(http, "Access-Control-Allow-Methods").contains("put"),
                  Set(headers).isSubset(of: Self.headerList(http, "Access-Control-Allow-Headers")) else {
                return .needsAttention("R2 didn’t allow browser uploads from the request page. Try Cloudflare setup again.")
            }
            return .passed
        } catch {
            return .needsAttention("Couldn’t reach R2 to check browser uploads. Try again.")
        }
    }

    private static func headerList(_ response: HTTPURLResponse, _ name: String) -> Set<String> {
        Set((response.value(forHTTPHeaderField: name) ?? "").lowercased().split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) })
    }

    func receivedFiles(for request: FileRequest) async throws -> [Int: ReceivedRequestFile] {
        try await withThrowingTaskGroup(of: (Int, ReceivedRequestFile?).self) { group in
            var slots = request.slots.makeIterator()
            for _ in 0..<min(request.fileCount, 4) {
                guard let slot = slots.next() else { break }
                group.addTask { (slot, try await self.receivedFile(for: request, slot: slot)) }
            }
            var files: [Int: ReceivedRequestFile] = [:]
            while let (slot, file) = try await group.next() {
                files[slot] = file
                try Task.checkCancellation()
                if let next = slots.next() {
                    group.addTask { (next, try await self.receivedFile(for: request, slot: next)) }
                }
            }
            return files
        }
    }

    func receivedFile(for request: FileRequest, slot: Int = 1) async throws -> ReceivedRequestFile? {
        let head = try signedRequest(method: .HEAD, key: request.key(for: slot))
        let (_, response) = try await session.data(for: head)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        try Self.check(response)
        guard let http = response as? HTTPURLResponse, let etag = http.value(forHTTPHeaderField: "ETag"),
              let raw = http.value(forHTTPHeaderField: "Content-Length"), let size = Int64(raw), size >= 0 else {
            throw SetupIssue("R2 didn’t return the received file’s size.")
        }
        return ReceivedRequestFile(filename: FileRequest.filename(from: http.value(forHTTPHeaderField: "Content-Disposition")),
                                   bytes: size, etag: etag)
    }

    func saveReceivedFile(for request: FileRequest, slot: Int = 1, expected: ReceivedRequestFile, to destination: URL) async throws {
        guard (1...Int64(request.maxBytes)).contains(expected.bytes) else { throw SetupIssue("This file exceeds the request’s download limit or is empty.") }
        let get = try signedRequest(method: .GET, key: request.key(for: slot), headers: ["If-Match": expected.etag])
        let (body, response) = try await session.bytes(for: get)
        try Self.check(response)
        guard let http = response as? HTTPURLResponse,
              http.value(forHTTPHeaderField: "ETag") == expected.etag,
              response.expectedContentLength == expected.bytes else {
            throw SetupIssue("The received file changed. Refresh and try again.")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let temp = folder.appending(path: "received")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw R2Issue.localSpace }
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        var chunk = Data(capacity: 65_536)
        var count: Int64 = 0
        for try await byte in body {
            count += 1
            guard count <= expected.bytes else { throw SetupIssue("The received file is larger than expected.") }
            chunk.append(byte)
            if chunk.count == 65_536 {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        guard count == expected.bytes else { throw SetupIssue("The download was incomplete. Try again.") }
        try Task.checkCancellation()
        try output.write(contentsOf: chunk)
        try output.close()
        // Keep any existing local file until the complete download is ready.
        let data = try Data(contentsOf: temp, options: .mappedIfSafe)
        try data.write(to: destination, options: .atomic)
    }

    private static func objectURL(for key: String, connection: R2Connection, query: [(String, String)] = []) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "\(connection.accountID).r2.cloudflarestorage.com"
        components.path = "/\(connection.bucket)/\(key)"
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        guard let url = components.url else { throw R2Issue.unexpected }
        return url
    }

    private func signedRequest(method: HTTPMethod, key: String, query: [(String, String)] = [], headers: [String: String] = [:]) throws -> URLRequest {
        let signer = AWSSigner(credentials: credential, name: "s3", region: "auto")
        guard let url = signer.processURL(url: try Self.objectURL(for: key, connection: connection, query: query)) else { throw R2Issue.unexpected }
        let signed = signer.signHeaders(url: url, method: method, headers: HTTPHeaders(headers.map { ($0.key, $0.value) }), body: .unsignedPayload)
        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        for (name, value) in signed where name.lowercased() != "host" {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    private static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw R2Issue.unexpected }
        guard (200..<300).contains(http.statusCode) else { throw R2Issue.http(http.statusCode) }
    }

    private func withRetries<T>(_ operation: () async throws -> T) async throws -> T {
        for delay in Self.retryDelays {
            try Task.checkCancellation()
            do { return try await operation() }
            catch {
                try Task.checkCancellation()
                guard R2Issue.isTransient(error) else { throw error }
                try await Task.sleep(for: .seconds(delay))
            }
        }
        try Task.checkCancellation()
        return try await operation()
    }
}

enum R2Issue: LocalizedError {
    case unexpected, localSpace, publicDomain, publicLinkHost, nameTaken, http(Int)

    var errorDescription: String? {
        switch self {
        case .unexpected: "R2 didn’t confirm the upload. Try again."
        case .localSpace: "There isn’t enough room to prepare the file. Free up space and try again."
        case .publicDomain: "The file isn’t reachable at the public address. Check that the address points to this bucket and allows public access."
        case .publicLinkHost: "This link doesn’t match the configured public HTTPS domain."
        case .http(401), .http(403): "R2 denied access. Check the access key and its bucket permissions."
        case .http(404): "R2 couldn’t find the bucket or upload. Check your bucket settings and try again."
        case .nameTaken: "Another file already uses this link. Don’t share it. Submit the file again to make a new link."
        case .http(409), .http(412): "R2 couldn’t confirm this upload because of a conflicting write. Try again."
        case .http(let status): "R2 couldn’t finish the request (HTTP \(status)). Try again."
        }
    }

    static func statusCode(_ error: Error) -> Int? {
        if case .http(let code)? = error as? Self { return code }
        if let code = (error as? AWSErrorType)?.context?.responseCode.code { return Int(code) }
        if let code = (error as? AWSRawError)?.context.responseCode.code { return Int(code) }
        return nil
    }

    static func isTransient(_ error: Error) -> Bool {
        if let code = statusCode(error) { return code == 429 || (500...599).contains(code) }
        guard let code = (error as? URLError)?.code else { return false }
        return [.timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(code)
    }

    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    static func translate(_ error: Error) -> Error {
        if isCancellation(error) { return CancellationError() }
        if error is Self || error is SetupIssue { return error }
        if let code = statusCode(error) { return Self.http(code) }
        if error is URLError { return SetupIssue("Couldn’t reach R2. Check your internet connection and try again.") }
        if error is CocoaError { return Self.localSpace }
        // Avoid putting credentials or signed request details in UI errors.
        return Self.unexpected
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}

private final class PublicLinkDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        // Verify TLS normally, but never authenticate to a public link.
        (challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }
}

private final class PartProgress: NSObject, URLSessionTaskDelegate {
    let report: @Sendable (Int64) -> Void
    init(_ report: @escaping @Sendable (Int64) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        report(totalBytesSent)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}

private final class ByteProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int64
    private let report: @Sendable (Double) -> Void
    private var sentByPart: [Int: Int64] = [:]
    private var sent: Int64 = 0
    private var lastReport: ContinuousClock.Instant?

    init(total: Int64, report: @escaping @Sendable (Double) -> Void) {
        self.total = max(total, 1)
        self.report = report
    }

    func update(part: Int, sent bytes: Int64) {
        lock.withLock {
            sent += bytes - (sentByPart.updateValue(bytes, forKey: part) ?? 0)
            let now = ContinuousClock.now
            if sent >= total || lastReport.map({ $0.duration(to: now) > .milliseconds(100) }) != false {
                lastReport = now
                report(min(1, Double(sent) / Double(total)))
            }
        }
    }
}
