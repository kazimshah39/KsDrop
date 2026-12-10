import Foundation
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
        XCTAssertEqual(url.path, "/fictional-bucket/" + request.key)
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            .compactMap { item in item.value.map { (item.name, $0) } })
        XCTAssertEqual(query["X-Amz-Expires"], "900")
        XCTAssertEqual(query["X-Amz-SignedHeaders"], "content-type;host;if-none-match")
        XCTAssertEqual(query["X-Amz-Signature"]?.count, 64)

        let page = try XCTUnwrap(URL(string: "https://requests.example.com/"))
        let link = try request.pageLink(site: page, upload: url)
        XCTAssertEqual(link.host, page.host)
        XCTAssertNil(link.query)
        let fragment = try XCTUnwrap(link.fragment)
        XCTAssertNotNil(fragment.wholeMatch(of: #/[A-Za-z0-9_-]+/#))
        let base64 = fragment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let data = try XCTUnwrap(Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["v"] as? Int, 1)
        XCTAssertEqual(payload["url"] as? String, url.absoluteString)
        XCTAssertEqual(payload["expiresAt"] as? Int64, 1_796_792_900)
        XCTAssertEqual(payload["title"] as? String, "Receipt")
        XCTAssertEqual(payload["maxBytes"] as? Int, 25_000_000)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(saved.secret))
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

    @MainActor func testSetupRequiresConfirmationAndBothChecksBeforeEnablingRequests() async throws {
        let suite = "KsDropTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journal = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let saved = try SavedR2Connection(connection: connection(), secret: "fictional-test-secret")
        let first = FileRequestSetupChecks(privacy: .passed, browserUploads: .needsAttention("Missing rule"))
        var next = first
        var calls = 0
        let model = FileRequestController(defaults: defaults, journalURL: journal, loadConnection: { saved }, checkSetup: { _ in
            calls += 1
            return next
        })
        await model.verify(saved.connection, confirmedPrivacy: false)
        XCTAssertEqual(calls, 0)
        await model.verify(saved.connection, confirmedPrivacy: true)
        XCTAssertEqual(model.setupChecks(for: saved.connection), first)
        XCTAssertNil(model.setupChecks(for: try connection(key: "other-key")))
        XCTAssertFalse(model.available(for: saved.connection))
        XCTAssertNil(defaults.data(forKey: FileRequestController.protectionKey))

        next = FileRequestSetupChecks(privacy: .passed, browserUploads: .passed)
        await model.verify(saved.connection, confirmedPrivacy: true)
        XCTAssertTrue(model.available(for: saved.connection))
        XCTAssertNotNil(defaults.data(forKey: FileRequestController.protectionKey))
    }

    @MainActor func testRequestCreationRequiresProtectionAndDoesNotStoreTheSignedLink() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = folder.appending(path: "journal.json")
        let suite = "KsDropTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = try SavedR2Connection(connection: connection(), secret: "fictional-test-secret")
        var copies: [String] = []
        var model = FileRequestController(defaults: defaults, journalURL: journal, loadConnection: { saved }, copy: { copies.append($0) })
        XCTAssertThrowsError(try model.create(using: saved.connection))
        XCTAssertTrue(copies.isEmpty)
        defaults.set(try JSONEncoder().encode(saved.connection), forKey: FileRequestController.protectionKey)
        model = FileRequestController(defaults: defaults, journalURL: journal, loadConnection: { saved }, copy: { copies.append($0) })
        model.duration = 86_400
        try model.create(using: saved.connection, title: "For the sender", duration: 900)
        let entry = try XCTUnwrap(model.entries(for: saved.connection).first)
        XCTAssertEqual(entry.request.duration, 900)
        XCTAssertEqual(model.duration, 86_400)
        XCTAssertFalse(model.available(for: try connection(key: "another-key")))
        XCTAssertEqual(copies.count, 1)
        let persisted = try String(contentsOf: journal, encoding: .utf8)
        XCTAssertFalse(persisted.contains("X-Amz"))
        XCTAssertFalse(persisted.contains(saved.secret))
        model.copyLink(entry, connection: saved.connection, command: true)
        XCTAssertTrue(try XCTUnwrap(copies.last).contains("If-None-Match: *"))
        model.copyLink(entry, connection: saved.connection, command: false)
        XCTAssertEqual(copies.first, copies.last)
    }
}
