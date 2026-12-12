import Foundation
import XCTest
@testable import KsDrop

final class FileRequestLiveTests: XCTestCase {
    @MainActor func testLiveRequestCommandIsPrivateAndCreateOnly() async throws {
        let env = ProcessInfo.processInfo.environment
        let names = ["ACCOUNT", "BUCKET", "DOMAIN", "ACCESS_KEY", "SECRET"].map { "KSDROP_REQUEST_QA_\($0)" }
        if names.allSatisfy({ env[$0] == nil }), env["KSDROP_REQUIRE_LIVE_REQUEST"] != "1" {
            throw XCTSkip("No disposable File Requests R2 bucket configured.")
        }
        let values = try names.map { try XCTUnwrap(env[$0], "Missing disposable bucket setting \($0)") }
        XCTAssertTrue(values[1].hasPrefix("ksdrop-") && values[1].contains("qa"))
        guard values[1].hasPrefix("ksdrop-"), values[1].contains("qa") else { return }
        let connection = try R2Connection(accountID: values[0], bucket: values[1], domain: values[2], accessKeyID: values[3])
        let saved = SavedR2Connection(connection: connection, secret: values[4])
        let r2 = R2Uploader(saved)
        let checks = try await r2.verifyFileRequests(origin: try XCTUnwrap(connection.domain))
        XCTAssertEqual(checks, FileRequestSetupChecks(privacy: .passed, browserUploads: .passed))
        let request = try FileRequest(title: "Command QA", duration: 900, megabytes: 10)
        let uploadURL = try R2Uploader.signFileRequest(request, using: saved)
        let contents = Data("Command fixture\n".utf8)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "Café plus #1.txt"
        try contents.write(to: directory.appending(path: name))
        let command = request.uploadCommand(to: uploadURL).replacingOccurrences(of: "FILE='./file-to-send.pdf'", with: "FILE='./\(name)'")

        // Run the exact emitted shell command, not a different HTTP client.
        let first = try run(command, in: directory)
        XCTAssertEqual(first, 0, "The generated curl command should send the fixture")
        guard first == 0 else { return }
        let received = try await r2.receivedFile(for: request)
        let file = try XCTUnwrap(received)
        XCTAssertEqual(file.filename, name)
        XCTAssertEqual(file.bytes, Int64(contents.count))
        let destination = directory.appending(path: "private-download")
        try await r2.saveReceivedFile(for: request, expected: file, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), contents)
        // Curl --fail yields 22 on an HTTP failure; confirm the response code separately.
        XCTAssertEqual(try run(command + " --write-out '%{http_code}' >status", in: directory), 22)
        XCTAssertEqual(try String(contentsOf: directory.appending(path: "status"), encoding: .utf8), "412")
        let (_, response) = try await URLSession.shared.data(from: connection.publicURL(for: request.key(for: 1)))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 403)
        let expired = try FileRequest(title: "", duration: 900, megabytes: 10,
                                      now: Date.now.addingTimeInterval(-1_200))
        let expiredURL = try R2Uploader.signFileRequest(expired, using: saved)
        let expiredCommand = expired.uploadCommand(to: expiredURL).replacingOccurrences(of: "FILE='./file-to-send.pdf'", with: "FILE='./\(name)'")
        XCTAssertEqual(try run(expiredCommand + " --write-out '%{http_code}' >status", in: directory), 22)
        XCTAssertEqual(try String(contentsOf: directory.appending(path: "status"), encoding: .utf8), "403")
        let expiredFile = try await r2.receivedFile(for: expired)
        XCTAssertNil(expiredFile)
        // Leave the occupied slot in place until the disposable bucket is removed by QA.
    }

    private func run(_ command: String, in directory: URL) throws -> Int32 {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.currentDirectoryURL = directory
        shell.arguments = ["-c", command]
        // The shell command contains a live short-lived upload URL. Never log it.
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        shell.waitUntilExit()
        return shell.terminationStatus
    }
}
