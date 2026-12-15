import CryptoKit
import Foundation
import JavaScriptCore
import XCTest
@testable import KsDrop

final class FileRequestTests: XCTestCase {
    private func connection(key: String = "fake-key") throws -> R2Connection {
        try R2Connection(accountID: String(repeating: "a", count: 32), bucket: "fictional-bucket",
                         domain: "files.example.com", accessKeyID: key)
    }

    func testRequestSignsOnlyOneObjectAndKeepsTheOriginalExpiry() throws {
        let saved = try SavedR2Connection(connection: connection(), secret: "fictional-test-secret")
        let now = Date(timeIntervalSince1970: 1_796_792_000.75)
        let request = try FileRequest(title: " Receipt ", duration: 900, megabytes: 25, now: now)
        let url = try R2Uploader.signFileRequest(request, using: saved)
        XCTAssertEqual(try R2Uploader.signFileRequest(request, using: saved), url)
        XCTAssertEqual(url.host, String(repeating: "a", count: 32) + ".r2.cloudflarestorage.com")
        XCTAssertEqual(url.path, "/fictional-bucket/" + (try request.key(for: 1)))
        XCTAssertThrowsError(try R2Uploader.signFileRequest(request, slot: 2, using: saved))
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            .compactMap { item in item.value.map { (item.name, $0) } })
        XCTAssertEqual(query["X-Amz-Expires"], "900")
        XCTAssertEqual(query["X-Amz-SignedHeaders"], "content-type;host;if-none-match")
        XCTAssertEqual(query["X-Amz-Signature"]?.count, 64)

        let intake = try R2Connection(accountID: saved.connection.accountID, bucket: saved.connection.bucket,
                                      domain: nil, accessKeyID: String(repeating: "b", count: 32))
        let noTitle = try FileRequest(title: "", duration: 900, megabytes: 25, fileCount: 20, now: now)
        let signed = try noTitle.slots.map { try R2Uploader.signFileRequest(noTitle, slot: $0, using: .init(connection: intake, secret: saved.secret)) }
        let pageURL = URL(string: "https://pub-0123456789abcdef0123456789abcdef.r2.dev/\(RequestPage.key)")!
        let seed = SymmetricKey(data: Data(0..<16))
        let link = try EncryptedRequestLink(request: noTitle, uploads: signed, page: pageURL, secret: seed)
        XCTAssertEqual(link.url.absoluteString.count, 76)
        XCTAssertEqual(link.url.fragment, "AAECAwQFBgcICQoLDA0ODw")
        XCTAssertEqual(link.recordKey, "_ksdrop-requests-v3/7osSb5rtmayD_pRzEP7-VA")
        XCTAssertFalse(link.recordKey.contains(try XCTUnwrap(link.url.fragment)))
        XCTAssertNil(link.url.query)
        for count in [1, 5, 20] {
            let sized = try FileRequest(title: "📎 Sender's request", duration: 900, megabytes: 25, fileCount: count, now: now)
            let urls = try sized.slots.map { try R2Uploader.signFileRequest(sized, slot: $0, using: .init(connection: intake, secret: saved.secret)) }
            for (host, length) in [(pageURL.host!, 76), ("files.example.com", 50), ("ab.co", 38)] {
                let prepared = try EncryptedRequestLink(request: sized, uploads: urls, page: URL(string: "https://\(host)/r")!)
                XCTAssertEqual(prepared.url.absoluteString.count, length)
                XCTAssertTrue(EncryptedRequestLink.isValidFragment(try XCTUnwrap(prepared.url.fragment)))
            }
        }
        XCTAssertThrowsError(try FileRequest(title: "", duration: 900, megabytes: 25, fileCount: 21))
        XCTAssertThrowsError(try FileRequest(title: "", duration: 900, megabytes: 25, fileCount: 0))
        let encryption = HKDF<SHA256>.deriveKey(inputKeyMaterial: seed, salt: Data(),
            info: Data("ksdrop-request-v3:encryption".utf8), outputByteCount: 16)
        let bytes = try AES.GCM.open(.init(combined: link.record), using: encryption)
        XCTAssertEqual(bytes.count, 679)
        XCTAssertEqual(Array(bytes.prefix(3)), [3, 1, 20])
        XCTAssertEqual(bytes[23..<39], Data(repeating: 0xbb, count: 16))
        var tampered = link.record
        tampered[12] ^= 1
        XCTAssertThrowsError(try AES.GCM.open(.init(combined: tampered), using: encryption))
        let html = String(decoding: try RequestPage(intake: intake).data, as: UTF8.self)
        XCTAssertFalse(html.contains("__KSDROP_"))
        XCTAssertTrue(html.contains("data-bucket=\"fictional-bucket\""))
        XCTAssertFalse(html.contains(saved.secret))
        XCTAssertFalse(html.contains(try XCTUnwrap(link.url.fragment)))

        // Compare the browser parser's decoded parameters against Soto's signer output.
        // JavaScriptCore has no browser URLSearchParams, so preserve the parameters as JSON.
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
            class TextDecoder { decode() { return ''; } }
            class URLSearchParams {
              constructor(fields) { this.fields = fields; }
              set(k, v) { this.fields[k] = v; }
              toString() { return Object.entries(this.fields).map(([k,v]) => k + '=' + encodeURIComponent(v)).join('&'); }
            }
            """)
        let source = try XCTUnwrap(Bundle.main.url(forResource: "request", withExtension: "mjs", subdirectory: "public"))
        js.evaluateScript(try String(contentsOf: source, encoding: .utf8))
        let input = try XCTUnwrap(js.evaluateScript("new Uint8Array([\(bytes.map(String.init).joined(separator: ","))])"))
        let result = try XCTUnwrap(js.objectForKeyedSubscript("parseRequest").call(withArguments: [input, intake.accountID, intake.bucket, now.timeIntervalSince1970]))
        XCTAssertEqual(result.forProperty("kind")?.toString(), "ready")
        let rebuiltURLs = try XCTUnwrap(result.forProperty("slots")?.toArray() as? [String])
        XCTAssertEqual(rebuiltURLs.count, 20)
        for (raw, signedURL) in zip(rebuiltURLs, signed) {
            let rebuilt = try XCTUnwrap(URLComponents(string: raw))
            let original = try XCTUnwrap(URLComponents(url: signedURL, resolvingAgainstBaseURL: false))
            XCTAssertEqual(rebuilt.host, original.host)
            XCTAssertEqual(rebuilt.path, original.path)
            XCTAssertEqual(Set(rebuilt.queryItems ?? []), Set(original.queryItems ?? []))
        }
    }

    @MainActor func testRequestGroupsMoveAllExpiredLinksOutOfTheActiveList() throws {
        let now = Date(timeIntervalSince1970: 1_796_792_000)
        func entry(created: Date) throws -> FileRequestJournal.Entry {
            .init(request: try FileRequest(title: "", duration: 900, megabytes: 25, now: created),
                  account: "fixture", bucket: "fixture", keyID: "fixture")
        }
        let fresh = try entry(created: now.addingTimeInterval(-30))
        let deadline = try entry(created: now.addingTimeInterval(-900))
        let old = try entry(created: now.addingTimeInterval(-980))
        let entries = [fresh, deadline, old]
        let before = FileRequestController.RequestGroups(entries: entries, now: now.addingTimeInterval(-0.01))
        XCTAssertEqual(before.active.map(\.id), [fresh.id, deadline.id])
        XCTAssertEqual(before.expired.map(\.id), [old.id])
        let atDeadline = FileRequestController.RequestGroups(entries: entries, now: now)
        XCTAssertEqual(atDeadline.active.map(\.id), [fresh.id])
        XCTAssertEqual(atDeadline.expired.map(\.id), [deadline.id, old.id])
        XCTAssertEqual(deadline.request.expiryDate, now)
        XCTAssertEqual(deadline.request.creationDate, now.addingTimeInterval(-900))
    }

    func testFilenameMetadataIsDecodedAndCannotNameADifferentPath() {
        XCTAssertEqual(FileRequest.filename(from: "attachment; filename*=UTF-8''Caf%C3%A9%20%23.pdf"), "Café #.pdf")
        XCTAssertEqual(FileRequest.filename(from: "attachment; filename*=UTF-8''..%2Fdir%5Csub%3A%0Areport.txt"), "-dir-sub--report.txt")
        XCTAssertEqual(FileRequest.filename(from: "attachment; filename*=UTF-8''.."), "Received File")
        XCTAssertEqual(FileRequest.filename(from: "inline; filename=test"), "Received File")
        XCTAssertEqual(FileRequest.filename(from: "attachment; filename*=UTF-8''%FF"), "Received File")
        let repeated = String(repeating: "©", count: 250)
        XCTAssertLessThanOrEqual(FileRequest.filename(from: "attachment; filename*=UTF-8''\(repeated)").utf8.count, 240)
    }

    @MainActor func testRequestCreationWaitsForPublicationBeforeSavingAndCopying() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = folder.appending(path: "journal.json")
        let suite = "KsDropTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = try SavedR2Connection(connection: connection(), secret: "fictional-test-secret")
        var copies: [String] = []
        let intake = try R2Connection(accountID: saved.connection.accountID, bucket: "private-intake", domain: nil, accessKeyID: String(repeating: "c", count: 32))
        let publication = PublicationFixture()
        let model = FileRequestController(defaults: defaults, journalURL: journal, loadConnection: { saved },
                                          loadIntakes: { [:] }, saveIntakes: { _ in }, publish: { target, link in
            XCTAssertEqual(target.connection, saved.connection)
            XCTAssertEqual(link.url.absoluteString.count, 50)
            try await publication.publish()
        }, copy: { copies.append($0) })
        let unconfigured = await model.create(using: saved.connection)
        XCTAssertFalse(unconfigured)
        XCTAssertTrue(copies.isEmpty)
        let page = try saved.connection.publicURL(for: RequestPage.key)
        try model.installPrivateIntake(.init(connection: intake, secret: "private-secret"), for: saved.connection, page: page)
        model.duration = 86_400
        model.fileCount = 8
        XCTAssertEqual(defaults.integer(forKey: "fileRequestFileCount"), 8)
        let failing = Task { await model.create(using: saved.connection) }
        await publication.waitForWrite()
        XCTAssertTrue(model.isCreating)
        XCTAssertEqual(model.feedback.current?.kind, .progress)
        XCTAssertTrue(copies.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let duplicate = await model.create(using: saved.connection)
        XCTAssertFalse(duplicate)
        publication.finish(error: SetupIssue("Write failed."))
        let failed = await failing.value
        XCTAssertFalse(failed)
        XCTAssertEqual(model.feedback.current?.text, "Write failed.")
        XCTAssertTrue(copies.isEmpty)
        XCTAssertTrue(model.entries(for: saved.connection).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let retry = Task { await model.create(using: saved.connection, title: "For the sender", duration: 900, fileCount: 5) }
        await publication.waitForWrite()
        publication.finish()
        let copied = await retry.value
        XCTAssertTrue(copied)
        let entry = try XCTUnwrap(model.entries(for: saved.connection).first)
        XCTAssertEqual(model.displayStatus(for: entry, now: entry.request.creationDate), .unchecked)
        XCTAssertEqual(model.displayStatus(for: entry, now: entry.request.expiryDate), .expired)
        XCTAssertEqual(entry.request.duration, 900)
        XCTAssertEqual(entry.request.fileCount, 5)
        XCTAssertEqual(model.duration, 86_400)
        XCTAssertEqual(model.fileCount, 8)
        XCTAssertTrue(model.available(for: saved.connection))
        XCTAssertEqual(copies.count, 1)
        let persisted = try String(contentsOf: journal, encoding: .utf8)
        let permissions = try FileManager.default.attributesOfItem(atPath: journal.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        XCTAssertFalse(persisted.contains("X-Amz"))
        XCTAssertFalse(persisted.contains(saved.secret))
        let agent = try XCTUnwrap(FileRequestAgent.bundled)
        XCTAssertFalse(model.agentAvailable(for: saved.connection))
        model.copyLink(entry, connection: saved.connection, asAgentCommand: true)
        XCTAssertEqual(copies.count, 1)
        let storage = try XCTUnwrap(model.privateIntake(for: saved.connection)?.storage)
        try model.installPrivateIntake(storage, for: saved.connection, page: page, agentChecksum: agent.checksum)
        XCTAssertTrue(model.agentAvailable(for: saved.connection))
        model.copyLink(entry, connection: saved.connection, asAgentCommand: true)
        let command = try XCTUnwrap(copies.last)
        let requestLink = try XCTUnwrap(entry.pageURL)
        for host in ["files.example.com", "pub-0123456789abcdef0123456789abcdef.r2.dev"] {
            let origin = "https://\(host)"
            let requestURL = try XCTUnwrap(URL(string: origin + "/r#" + (requestLink.fragment ?? "")))
            let emitted = agent.command(link: requestURL)
            XCTAssertTrue(emitted.contains("u='\(requestURL.absoluteString)'"))
            XCTAssertEqual(emitted.components(separatedBy: origin).count, 2)
        }
        XCTAssertEqual(command, agent.command(link: requestLink))
        XCTAssertTrue(command.hasPrefix("# Add each file's full path"))
        XCTAssertTrue(command.hasSuffix("\nks_send"))
        XCTAssertTrue(command.contains("${u%/r#*}/\(FileRequestAgent.key)"))
        XCTAssertTrue(command.contains(agent.checksum))
        XCTAssertFalse(command.contains("file-to-send.pdf"))
        XCTAssertFalse(command.contains("X-Amz-"))
        try model.invalidateAgent(for: saved.connection)
        XCTAssertFalse(model.agentAvailable(for: saved.connection))
        XCTAssertTrue(model.canCopyPage(entry, for: saved.connection))
        model.copyLink(entry, connection: saved.connection)
        XCTAssertEqual(copies.first, copies.last)
    }

    @MainActor func testIntakeRequiresCurrentPublicBucketAndOrigin() async throws {
        let journal = FileManager.default.temporaryDirectory.appending(path: "\(UUID())/journal.json")
        let upload = try SavedR2Connection(connection: connection(), secret: "public-secret")
        let intake = try R2Connection(accountID: upload.connection.accountID, bucket: "private-intake", domain: nil, accessKeyID: String(repeating: "c", count: 32))
        let changedDomain = try R2Connection(accountID: upload.connection.accountID, bucket: upload.connection.bucket,
                                             domain: "pub-0123456789abcdef0123456789abcdef.r2.dev", accessKeyID: upload.connection.accessKeyID)
        let changedBucket = try R2Connection(accountID: upload.connection.accountID, bucket: "another-bucket",
                                             domain: upload.connection.domain, accessKeyID: upload.connection.accessKeyID)
        let model = FileRequestController(journalURL: journal, loadConnection: { upload }, loadIntakes: { [:] },
                                          saveIntakes: { _ in }, copy: { _ in XCTFail("Must not copy") })
        let page = try upload.connection.publicURL(for: RequestPage.key)
        try model.installPrivateIntake(.init(connection: intake, secret: "private-secret"), for: upload.connection, page: page)
        XCTAssertTrue(model.available(for: upload.connection))
        XCTAssertFalse(model.available(for: changedDomain))
        XCTAssertFalse(model.available(for: changedBucket))
        try model.invalidateSenderPage(for: upload.connection)
        XCTAssertNotNil(model.repairableIntake(for: upload.connection))
        XCTAssertNil(model.repairableIntake(for: changedDomain))
        XCTAssertNil(model.repairableIntake(for: changedBucket))
        let result = await model.create(using: upload.connection)
        XCTAssertFalse(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let storage = try XCTUnwrap(model.repairableIntake(for: upload.connection)?.storage)
        try model.installPrivateIntake(storage, for: upload.connection, page: page)
        XCTAssertTrue(model.available(for: upload.connection))
    }
}

@MainActor private final class PublicationFixture {
    private var write: CheckedContinuation<Void, any Error>?
    private var waiting: CheckedContinuation<Void, Never>?

    func publish() async throws {
        try await withCheckedThrowingContinuation {
            write = $0
            waiting?.resume()
            waiting = nil
        }
    }

    func waitForWrite() async {
        if write == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func finish(error: (any Error)? = nil) {
        if let error { write?.resume(throwing: error) }
        else { write?.resume() }
        write = nil
    }
}
