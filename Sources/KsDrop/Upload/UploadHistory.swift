import Foundation

/// A local list of links created by this version of KsDrop, not a browser
/// for the bucket. Each upload adds one small record to the file.
struct UploadHistory: Sendable {
    struct Page: Sendable {
        let uploads: [UploadController.RecentUpload]
        let nextOffset: UInt64?
    }

    private static let chunkSize = 64 * 1024
    let file: URL

    static let local = Self(file: URL.applicationSupportDirectory
        .appending(path: "KsDrop", directoryHint: .isDirectory)
        .appending(path: "uploaded-links.jsonl", directoryHint: .notDirectory))

    /// Reads newest first. Pass `nextOffset` back as `before` with the same
    /// filename filter to continue. `nil` starts at EOF; appends won't shift offsets.
    func page(before offset: UInt64? = nil, limit: Int, matching query: String = "") async throws -> Page {
        try Task.checkCancellation()
        let work = Task.detached(priority: .utility) {
            try scan(before: offset, limit: limit, matching: query)
        }
        let page = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        try Task.checkCancellation()
        return page
    }

    private func scan(before offset: UInt64?, limit: Int, matching query: String) throws -> Page {
        try Task.checkCancellation()
        guard limit > 0, offset != 0 else { return Page(uploads: [], nextOffset: nil) }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Page(uploads: [], nextOffset: nil)
        }
        defer { try? handle.close() }

        let eof = try handle.seekToEnd()
        var position = min(offset ?? eof, eof)
        var lineEnd = position
        let decoder = JSONDecoder()
        var uploads: [UploadController.RecentUpload] = []
        // Only a line crossing a chunk boundary needs to be assembled.
        var fragments: [Data] = []

        func consume(_ head: Data) throws -> Bool {
            try Task.checkCancellation()
            var line = head
            if !fragments.isEmpty {
                for fragment in fragments.reversed() {
                    try Task.checkCancellation()
                    line.append(fragment)
                }
                fragments.removeAll()
            }
            guard !line.isEmpty,
                  let upload = try? decoder.decode(UploadController.RecentUpload.self, from: line),
                  query.isEmpty || upload.name.localizedStandardContains(query) else { return false }
            // Look ahead one match so the last page has no cursor.
            if uploads.count == limit { return true }
            uploads.append(upload)
            return false
        }

        while position > 0 {
            try Task.checkCancellation()
            let count = Int(min(position, UInt64(Self.chunkSize)))
            let start = position - UInt64(count)
            try handle.seek(toOffset: start)
            guard let chunk = try handle.read(upToCount: count), chunk.count == count else {
                throw CocoaError(.fileReadUnknown)
            }
            var end = chunk.endIndex
            while let newline = chunk[..<end].lastIndex(of: 0x0A) {
                if try consume(chunk[chunk.index(after: newline)..<end]) {
                    return Page(uploads: uploads, nextOffset: lineEnd)
                }
                lineEnd = start + UInt64(newline - chunk.startIndex)
                end = newline
            }
            if start == 0 {
                if try consume(chunk[..<end]) {
                    return Page(uploads: uploads, nextOffset: lineEnd)
                }
            } else if end > chunk.startIndex {
                fragments.append(chunk[..<end])
            }
            position = start
        }
        return Page(uploads: uploads, nextOffset: nil)
    }

    func append(_ upload: UploadController.RecentUpload) throws {
        var data = try JSONEncoder().encode(upload)
        data.append(0x0A)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: file.path) {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: file, options: .atomic)
        }
    }
}
