import Darwin
import Foundation

/// Shared by the app and Share extension. Only filtered, data-only copies are given to the ZIP writer.
enum FolderArchive {
    static let maxSize: Int64 = 4_995 * 1024 * 1024 * 1024 / 1_000
    static let exclusions = "Hidden files and symlinks are skipped."

    enum Failure: LocalizedError {
        case notFolder, unreadable, unsupported, tooLarge, cannotZip

        var errorDescription: String? {
            switch self {
            case .notFolder: "Choose a local folder, not an alias or a symlink."
            case .unreadable: "Couldn’t read the whole folder. Make sure its files are available on this Mac and try again."
            case .unsupported: "The folder contains an item that can’t be included in a ZIP."
            case .tooLarge: "The ZIP is larger than R2 allows."
            case .cannotZip: "Couldn’t create the ZIP. Check the free space on this Mac and try again."
            }
        }
    }

    static func make(from source: URL, at output: URL, maxSize: Int64) async throws -> Int64 {
        let work = Task.detached(priority: .userInitiated) {
            try create(from: source, at: output, maxSize: maxSize)
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: { work.cancel() }
    }

    static func create(from source: URL, at output: URL, maxSize: Int64) throws -> Int64 {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isHiddenKey, .isSymbolicLinkKey, .isRegularFileKey, .isAliasFileKey]
        let root = try source.resourceValues(forKeys: keys)
        guard root.isDirectory == true, root.isSymbolicLink != true, root.isAliasFile != true else { throw Failure.notFolder }
        guard !source.lastPathComponent.contains("\\") else { throw Failure.unsupported }
        let work = output.deletingLastPathComponent().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let tree = work.appending(path: source.lastPathComponent, directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: work) }
        var keepOutput = false
        defer { if !keepOutput { try? manager.removeItem(at: output) } }
        try Task.checkCancellation()
        try manager.createDirectory(at: tree, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Canonicalize the selected root (e.g. /var -> /private/var), then never follow a
        // symlink inside it. The filtered tree lives in the process's own temp directory.
        guard let sourcePath = canonicalPath(source), let workPath = canonicalPath(work) else { throw Failure.unreadable }
        let canonicalSource = URL(fileURLWithPath: sourcePath, isDirectory: true)
        let sourcePrefix = sourcePath.hasSuffix("/") ? sourcePath : sourcePath + "/"
        guard !workPath.hasPrefix(sourcePrefix) else { throw Failure.notFolder }
        try copyTree(from: canonicalSource, to: tree, keys: keys)
        try Task.checkCancellation()

        // The coordinator's ZIP can omit empty directories or return an empty
        // archive in a sandbox. Use the macOS ZIP tool on the private tree instead.
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = work
        zip.arguments = ["-q", "-r", "-1", "-X", "-MM", output.path, "./" + tree.lastPathComponent]
        zip.environment = [:] // Ignore ZIPOPT and other shell defaults.
        zip.standardInput = FileHandle.nullDevice
        zip.standardOutput = FileHandle.nullDevice
        zip.standardError = FileHandle.nullDevice
        try zip.run()
        while zip.isRunning {
            if Task.isCancelled {
                zip.terminate()
                zip.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        zip.waitUntilExit()
        try Task.checkCancellation()
        guard zip.terminationStatus == 0, let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            throw Failure.cannotZip
        }
        guard Int64(size) <= maxSize else { throw Failure.tooLarge }
        keepOutput = true
        return Int64(size)
    }

    private static func copyTree(from source: URL, to target: URL, keys: Set<URLResourceKey>) throws {
        let manager = FileManager.default
        var traversalFailed = false
        guard let entries = manager.enumerator(at: source, includingPropertiesForKeys: Array(keys),
                                               options: [.skipsHiddenFiles], errorHandler: { _, _ in
            traversalFailed = true
            return false
        }) else { throw Failure.unreadable }
        let prefix = source.path.hasSuffix("/") ? source.path : source.path + "/"
        for case let entry as URL in entries {
            try Task.checkCancellation()
            let info = try entry.resourceValues(forKeys: keys)
            if info.isHidden == true || entry.lastPathComponent.hasPrefix(".") || info.isSymbolicLink == true || info.isAliasFile == true {
                if info.isDirectory == true && info.isSymbolicLink != true { entries.skipDescendants() }
                continue
            }
            guard entry.path.hasPrefix(prefix), canonicalPath(entry) == entry.path else { throw Failure.unreadable }
            // Some ZIP readers treat backslash as a directory separator.
            guard !entry.lastPathComponent.contains("\\") else { throw Failure.unsupported }
            let relative = String(entry.path.dropFirst(prefix.count))
            let destination = target.appending(path: relative, directoryHint: info.isDirectory == true ? .isDirectory : .notDirectory)
            if info.isDirectory == true {
                try manager.createDirectory(at: destination, withIntermediateDirectories: false)
            } else if info.isRegularFile == true {
                try copyFileData(from: entry, to: destination)
            } else { throw Failure.unsupported }
        }
        if traversalFailed { throw Failure.unreadable }
    }

    private static func canonicalPath(_ url: URL) -> String? {
        // Foundation can shorten /private/tmp to /tmp while enumeration keeps the full path.
        url.withUnsafeFileSystemRepresentation { path in
            guard let path, let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }

    private static func copyFileData(from source: URL, to destination: URL) throws {
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unreadable }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw Failure.unreadable }
        // An archive staged on a case-insensitive volume must not silently
        // overwrite another entry from a case-sensitive source volume.
        let destinationFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard destinationFD >= 0 else { throw Failure.cannotZip }
        let output = FileHandle(fileDescriptor: destinationFD, closeOnDealloc: true)
        defer { try? output.close() }
        while true {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty else { break }
            try output.write(contentsOf: data)
        }
        try output.close()
    }
}
