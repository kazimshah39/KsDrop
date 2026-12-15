import Foundation
import XCTest
@testable import KsDrop

final class FileRequestLiveTests: XCTestCase {
    @MainActor func testLiveAgentCommandIsPrivateAndCreateOnly() async throws {
        let env = ProcessInfo.processInfo.environment
        let names = ["ACCOUNT", "BUCKET", "DOMAIN", "ACCESS_KEY", "SECRET", "PUBLIC_BUCKET", "PUBLIC_ACCESS_KEY", "PUBLIC_SECRET"]
            .map { "KSDROP_REQUEST_QA_\($0)" }
        if names.allSatisfy({ env[$0] == nil }), env["KSDROP_REQUIRE_LIVE_REQUEST"] != "1" {
            throw XCTSkip("No disposable File Requests R2 buckets configured.")
        }
        let values = try names.map { try XCTUnwrap(env[$0], "Missing disposable bucket setting \($0)") }
        for bucket in [values[1], values[5]] {
            guard bucket.hasPrefix("ksdrop-"), bucket.contains("qa") else { return XCTFail("Refusing to use a non-QA bucket.") }
        }
        let intake = try R2Connection(accountID: values[0], bucket: values[1], domain: nil, accessKeyID: values[3])
        let sharing = try R2Connection(accountID: values[0], bucket: values[5], domain: values[2], accessKeyID: values[6])
        guard sharing.usesDevelopmentURL, sharing.bucket != intake.bucket else { return XCTFail("Use distinct disposable buckets and r2.dev only.") }
        let privateStorage = R2Uploader(.init(connection: intake, secret: values[4]))
        let publicStorage = R2Uploader(.init(connection: sharing, secret: values[7]))
        let page = try await publicStorage.ensureRequestPage(RequestPage(intake: intake)).url
        let helper = try XCTUnwrap(FileRequestAgent.bundled)
        _ = try await publicStorage.ensureRequestAgent(helper)
        let request = try FileRequest(title: "Agent QA", duration: 900, megabytes: 10, fileCount: 3)
        let urls = try request.slots.map { try R2Uploader.signFileRequest(request, slot: $0, using: .init(connection: intake, secret: values[4])) }
        let link = try EncryptedRequestLink(request: request, uploads: urls, page: page)
        try await publicStorage.publishRequestRecord(link)

        // Occupy slot 1 independently before the agent runs.
        var first = URLRequest(url: urls[0])
        first.httpMethod = "PUT"
        first.setValue("*", forHTTPHeaderField: "If-None-Match")
        first.setValue(FileRequest.contentType, forHTTPHeaderField: "Content-Type")
        let (_, firstResult) = try await URLSession.shared.upload(for: first, from: Data("Already received\n".utf8))
        XCTAssertEqual((firstResult as? HTTPURLResponse)?.statusCode, 200)
        let before = try await privateStorage.receivedFiles(for: request)
        XCTAssertNotNil(before[1])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let namesToSend = ["Café plus #1.txt", "Second file.txt"]
        for (index, name) in namesToSend.enumerated() {
            try Data("Fixture \(index)\n".utf8).write(to: directory.appending(path: name))
        }
        let command = helper.command(link: link.url) + " " + namesToSend.map { "'./\($0)'" }.joined(separator: " ")
        XCTAssertEqual(try run(command, in: directory), 0)
        let received = try await privateStorage.receivedFiles(for: request)
        XCTAssertEqual(received[1], before[1])
        for (index, name) in namesToSend.enumerated() {
            let file = try XCTUnwrap(received[index + 2])
            XCTAssertEqual(file.filename, name)
            let destination = directory.appending(path: "verified-\(index)")
            try await privateStorage.saveReceivedFile(for: request, slot: index + 2, expected: file, to: destination)
            XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: directory.appending(path: name)))
        }
        XCTAssertNotEqual(try run(command, in: directory), 0)
        let after = try await privateStorage.receivedFiles(for: request)
        XCTAssertEqual(after, received)
        var parts = try XCTUnwrap(URLComponents(url: urls[1], resolvingAgainstBaseURL: false))
        parts.query = nil
        let (_, unsigned) = try await URLSession.shared.data(from: XCTUnwrap(parts.url))
        XCTAssertEqual((unsigned as? HTTPURLResponse)?.statusCode, 403)
    }

    private func run(_ command: String, in directory: URL) throws -> Int32 {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.currentDirectoryURL = directory
        shell.arguments = ["-c", command]
        var environment = ProcessInfo.processInfo.environment
        if let path = environment["KSDROP_REQUEST_QA_PATH"] { environment["PATH"] = path }
        shell.environment = environment
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        shell.waitUntilExit()
        return shell.terminationStatus
    }
}
