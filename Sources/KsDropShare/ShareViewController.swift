import AppKit
import UniformTypeIdentifiers

/// The extension has no credentials or network access. It passes one staged
/// file (or prepared folder ZIP) to the app for confirmation.
final class ShareViewController: NSViewController {
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Self.removeOldCopies()
        Task { @MainActor in
            guard providers.count == 1 else {
                fail("Share one file, folder, or image with KsDrop.")
                return
            }
            let item: SharedItem
            do { item = try await Self.stagedFile(from: providers[0]) }
            catch {
                fail((error as? FolderArchive.Failure)?.localizedDescription ?? "KsDrop couldn’t read the shared item. Choose one local file, folder, or image and try again.")
                return
            }
            defer { try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.ksdrop.mac.share.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            // The service stages the file before returning, including when it asks for confirmation.
            // Put the marker on the URL's pasteboard item so the app can tell
            // this handoff from the Finder service even when Finder is frontmost.
            let entry = NSPasteboardItem()
            let fileURL = entry.setString(item.url.absoluteString, forType: .fileURL)
            let marker = entry.setString(item.isFolder ? "folder" : "file", forType: .init(FolderArchive.shareMarker))
            guard fileURL, marker, pasteboard.writeObjects([entry]), NSPerformService("Upload with KsDrop", pasteboard) else {
                fail("Couldn’t open KsDrop’s upload service. Open KsDrop and try sharing again.")
                return
            }
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func fail(_ message: String) {
        extensionContext?.cancelRequest(withError: NSError(domain: "com.ksdrop.mac.share", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
    }

    private struct SharedItem: Sendable {
        let url: URL
        let isFolder: Bool
    }

    private static func stagedFile(from provider: NSItemProvider) async throws -> SharedItem {
        for type in [UTType.fileURL, .folder] where provider.hasItemConformingToTypeIdentifier(type.identifier) {
            let item: SharedItem? = try await withCheckedThrowingContinuation { continuation in
                provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                    guard let source = item as? URL else { continuation.resume(returning: nil); return }
                    continuation.resume(with: Result { try Self.stageSharedURL(source) })
                }
            }
            if let item { return item }
        }
        guard let type = provider.registeredContentTypes.first(where: { $0.conforms(to: .image) || $0.conforms(to: .movie) }) else {
            throw FolderArchive.Failure.unreadable
        }
        let preferredName = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else { continuation.resume(throwing: FolderArchive.Failure.unreadable); return }
                // Callback URLs are only valid until the callback returns.
                var name = preferredName ?? url.lastPathComponent
                if (name as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension { name += ".\(ext)" }
                guard let file = stage(url, name: name) else { continuation.resume(throwing: FolderArchive.Failure.unreadable); return }
                continuation.resume(returning: SharedItem(url: file, isFolder: false))
            }
        }
    }

    nonisolated private static func stageSharedURL(_ source: URL) throws -> SharedItem? {
        guard source.isFileURL else { return nil }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let info = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isAliasFileKey])
        guard info.isSymbolicLink != true, info.isAliasFile != true else { throw FolderArchive.Failure.notFolder }
        if info.isDirectory != true {
            return stage(source, name: source.lastPathComponent).map { SharedItem(url: $0, isFolder: false) }
        }
        let directory = copiesFolder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let output = directory.appending(path: source.lastPathComponent + ".zip", directoryHint: .notDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Finish while the item provider still grants access to the directory.
            _ = try FolderArchive.create(from: source, at: output, maxSize: FolderArchive.maxSize)
            return SharedItem(url: output, isFolder: true)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    nonisolated private static func stage(_ source: URL, name: String) -> URL? {
        guard source.isFileURL else { return nil }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        let directory = copiesFolder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cleanName = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let safeName = ["", ".", ".."].contains(cleanName) ? "Shared File" : cleanName
        let dest = directory.appending(path: safeName, directoryHint: .notDirectory)
        do {
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.copyItem(at: source, to: dest)
            return dest
        } catch {
            try? manager.removeItem(at: directory)
            return nil
        }
    }

    nonisolated private static var copiesFolder: URL {
        FileManager.default.temporaryDirectory.appending(path: "KsDropShare", directoryHint: .isDirectory)
    }

    private static func removeOldCopies() {
        let manager = FileManager.default
        let cutoff = Date.now.addingTimeInterval(-86_400)
        let folders = (try? manager.contentsOfDirectory(at: copiesFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for folder in folders {
            guard let created = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate, created < cutoff else { continue }
            try? manager.removeItem(at: folder)
        }
    }
}
