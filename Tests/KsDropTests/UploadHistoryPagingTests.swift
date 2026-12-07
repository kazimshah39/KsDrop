import Foundation
import XCTest
@testable import KsDrop

final class UploadHistoryPagingTests: XCTestCase {
    func testPagesCrossChunksWithoutSkippingOrRepeatingUploads() async throws {
        let history = try fixture()
        defer { removeFixture(history) }
        let records = (0..<120).map { upload("\($0)-" + String(repeating: "é", count: 1_024)) }
        var jsonl = Data("\n{broken}\n".utf8)
        let encoder = JSONEncoder()
        for (index, record) in records.enumerated() {
            jsonl.append(try encoder.encode(record))
            if index != records.count - 1 { jsonl.append(0x0A) }
            if index == 32 { jsonl.append(Data("\ninvalid row\n".utf8)) }
        }
        // Legacy files need not end with a newline.
        try jsonl.write(to: history.file)

        let expected = Array(records.reversed())
        var offset: UInt64?
        for start in stride(from: 0, to: expected.count, by: 12) {
            let page = try await history.page(before: offset, limit: 12)
            let end = start + 12
            XCTAssertEqual(page.uploads, Array(expected[start..<end]))
            if end == records.count {
                XCTAssertNil(page.nextOffset)
            } else {
                let next = try XCTUnwrap(page.nextOffset)
                XCTAssertGreaterThan(next, 0)
                if let offset { XCTAssertLessThan(next, offset) }
                offset = next
            }
        }
    }

    func testRecordLargerThanSeveralChunksAndMalformedTail() async throws {
        let history = try fixture()
        defer { removeFixture(history) }
        let older = upload("older")
        let long = upload(String(repeating: "📷", count: 48_000))
        try history.append(older)
        try history.append(long)
        let handle = try FileHandle(forWritingTo: history.file)
        defer { try? handle.close() }
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n{\"id\":\n{\"truncated\":".utf8))

        let first = try await history.page(limit: 1)
        XCTAssertEqual(first.uploads, [long])
        let second = try await history.page(before: XCTUnwrap(first.nextOffset), limit: 2)
        XCTAssertEqual(second.uploads, [older])
        XCTAssertNil(second.nextOffset)
    }

    func testContinuationIgnoresAppendsUntilARefresh() async throws {
        let history = try fixture()
        defer { removeFixture(history) }
        // Even records with the same name and URL must be kept as distinct uploads.
        let older = upload("same")
        let newer = upload("same")
        let appended = upload("latest")
        try history.append(older)
        try history.append(newer)

        let first = try await history.page(limit: 1)
        XCTAssertEqual(first.uploads, [newer])
        try history.append(appended)

        let previous = try await history.page(before: XCTUnwrap(first.nextOffset), limit: 1)
        XCTAssertEqual(previous.uploads, [older])
        XCTAssertNil(previous.nextOffset)
        let refreshed = try await history.page(limit: 5)
        XCTAssertEqual(refreshed.uploads, [appended, newer, older])
        XCTAssertNil(refreshed.nextOffset)
    }

    func testSearchMatchesFilenamesAcrossPages() async throws {
        let history = try fixture()
        defer { removeFixture(history) }
        let oldMatch = upload("Old Café file.txt")
        let newMatch = upload("New CAFE file.txt")
        let nonmatch = UploadController.RecentUpload(name: "other.txt", url: URL(string: "https://files.example.com/cafe")!)
        for record in [nonmatch, oldMatch, nonmatch, newMatch, nonmatch] {
            try history.append(record)
        }

        let first = try await history.page(limit: 1, matching: "cafe")
        XCTAssertEqual(first.uploads, [newMatch])
        let second = try await history.page(before: XCTUnwrap(first.nextOffset), limit: 1, matching: "cafe")
        XCTAssertEqual(second.uploads, [oldMatch])
        XCTAssertNil(second.nextOffset)
        let missing = try await history.page(limit: 1, matching: "not present")
        XCTAssertTrue(missing.uploads.isEmpty)
        XCTAssertNil(missing.nextOffset)
    }

    func testLargeHistoryKeepsFirstPageSmallAndFindsOldLinks() async throws {
        let history = try fixture()
        defer { removeFixture(history) }
        let oldest = upload("Earliest invoice.pdf")
        let encoder = JSONEncoder()
        var jsonl = try encoder.encode(oldest)
        jsonl.append(0x0A)
        for index in 1...10_000 {
            jsonl.append(try encoder.encode(upload("Upload \(index).png")))
            jsonl.append(0x0A)
        }
        try jsonl.write(to: history.file)

        let recent = try await history.page(limit: 5)
        XCTAssertEqual(recent.uploads.map(\.name), (9_996...10_000).reversed().map { "Upload \($0).png" })
        let next = try await history.page(before: XCTUnwrap(recent.nextOffset), limit: 50)
        XCTAssertEqual(next.uploads.count, 50)
        XCTAssertEqual(next.uploads.first?.name, "Upload 9995.png")
        let search = try await history.page(limit: 50, matching: "invoice")
        XCTAssertEqual(search.uploads, [oldest])
        XCTAssertNil(search.nextOffset)
    }

    func testEmptyAndOutOfRangeRequestsHaveNoCursor() async throws {
        let history = try fixture()
        defer { removeFixture(history) }
        let missing = try await history.page(limit: 10)
        try Data().write(to: history.file)
        let empty = try await history.page(limit: 10)
        try history.append(upload("one"))
        let zeroLimit = try await history.page(limit: 0)
        let negativeLimit = try await history.page(limit: -1)
        let zeroOffset = try await history.page(before: 0, limit: 10)

        for page in [missing, empty, zeroLimit, negativeLimit, zeroOffset] {
            XCTAssertTrue(page.uploads.isEmpty)
            XCTAssertNil(page.nextOffset)
        }
    }

    func testCancelledPageThrowsInsteadOfReturningEmptyHistory() async throws {
        let history = try fixture()
        defer { removeFixture(history) }
        try history.append(upload("one"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await history.page(limit: 1)
        }

        do {
            _ = try await task.value
            XCTFail("A cancelled read should not return a page")
        } catch is CancellationError {}
    }

    private func fixture() throws -> UploadHistory {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return UploadHistory(file: directory.appending(path: "uploaded-links.jsonl"))
    }

    private func removeFixture(_ history: UploadHistory) {
        try? FileManager.default.removeItem(at: history.file.deletingLastPathComponent())
    }

    private func upload(_ name: String) -> UploadController.RecentUpload {
        .init(name: name, url: URL(string: "https://files.example.com/fixture")!)
    }
}
