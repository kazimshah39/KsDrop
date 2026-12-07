import AppKit
import Foundation
import Observation

struct StagedUpload: Sendable {
    // Keep the same identity when the user retries this staged file.
    let id = UUID()
    let url: URL
    let name: String
    let size: Int64

    private static let root = FileManager.default.temporaryDirectory.appending(path: "KsDrop-Uploads", directoryHint: .isDirectory)
    private static let session = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    @MainActor static func clearPreviousSession() {
        let manager = FileManager.default
        let cutoff = Date.now.addingTimeInterval(-86_400)
        let dirs = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for dir in dirs {
            guard UUID(uuidString: dir.lastPathComponent) != nil,
                  let date = try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  date < cutoff else { continue }
            try? manager.removeItem(at: dir)
        }
    }

    static func make(from source: URL) throws -> Self {
        guard source.isFileURL else { throw SetupIssue("Choose a local file to upload.") }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.isAliasFile != true, let size = values.fileSize else {
            throw SetupIssue("Choose one regular file, not an alias or symlink.")
        }
        try checkSize(Int64(size))
        return try make(named: source.lastPathComponent) { destination in
            // Copy while the file selection or service pasteboard still grants access.
            // A local APFS copy is usually cloned; the original is never modified.
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    @MainActor static func make(image: Data, filename: String) throws -> Self {
        guard !image.isEmpty else { throw SetupIssue("There’s no image to upload.") }
        try checkSize(Int64(image.count))
        return try make(named: filename) { try image.write(to: $0, options: .atomic) }
    }

    static func makeClipboardFile(from source: SelectedItem) async throws -> Self {
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let file = try withExtendedLifetime(source) { try make(from: source.url) }
            if Task.isCancelled { file.remove(); throw CancellationError() }
            return file
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: { work.cancel() }
    }

    static func make(from folder: SelectedItem) async throws -> Self {
        let directory = session.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let target = directory.appending(path: folder.archiveName, directoryHint: .notDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let size = try await FolderArchive.make(from: folder.url, at: target, maxSize: R2Uploader.maxFileSize)
            try Task.checkCancellation()
            return Self(url: target, name: folder.archiveName, size: size)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func make(named name: String, write: (URL) throws -> Void) throws -> Self {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw SetupIssue("The file name isn’t valid.")
        }
        let directory = session.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let target = directory.appending(path: name, directoryHint: .notDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try write(target)
            let values = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
                throw SetupIssue("Choose one regular file to upload.")
            }
            try checkSize(Int64(size))
            return Self(url: target, name: name, size: Int64(size))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func checkSize(_ size: Int64) throws {
        guard size <= R2Uploader.maxFileSize else { throw SetupIssue("This file is larger than R2 allows.") }
    }

    func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    static func clearCurrentSession() {
        try? FileManager.default.removeItem(at: session)
    }
}

/// Holds read access until the item is prepared or discarded.
final class SelectedItem: Sendable {
    let url: URL
    let name: String
    var archiveName: String { name + ".zip" }
    private let scoped: Bool

    init(_ url: URL) throws {
        guard url.isFileURL else { throw FolderArchive.Failure.notFolder }
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw FolderArchive.Failure.notFolder }
        self.url = url
        self.name = name
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
}

@MainActor @Observable final class UploadController {
    enum Phase: Equatable {
        case idle
        case preparing(name: String, isFolder: Bool = true)
        case uploading(name: String, fraction: Double, isFinishing: Bool)
    }

    fileprivate enum Input: Sendable {
        case file(StagedUpload, isFolderArchive: Bool = false)
        case folder(SelectedItem)
        case clipboardFile(SelectedItem)

        var name: String {
            switch self {
            case .file(let file, _): file.name
            case .folder(let folder): folder.archiveName
            case .clipboardFile(let item): item.name
            }
        }
        var isFolder: Bool {
            switch self {
            case .file(_, let isFolderArchive): isFolderArchive
            case .folder: true
            case .clipboardFile: false
            }
        }
        func remove() {
            if case let .file(file, _) = self { file.remove() }
        }
    }

    struct QueueItem: Identifiable {
        let id = UUID()
        fileprivate let input: Input
        fileprivate let isRetry: Bool
        var name: String { input.name }
    }

    struct Failure: Identifiable {
        let id = UUID()
        let name: String?
        let message: String
        fileprivate let file: StagedUpload?
        var canRetry: Bool { file != nil }
    }

    struct RecentUpload: Identifiable, Codable, Equatable, Sendable {
        var id = UUID()
        let name: String
        let url: URL
    }

    static let recentUploadLimit = 5
    private(set) var recentUploads: [RecentUpload] = []
    @ObservationIgnored private(set) var recentHistoryTask: Task<Void, Never>?
    private(set) var latestCompletedUpload: RecentUpload?
    private(set) var connection: R2Connection?
    private(set) var phase: Phase = .idle
    private(set) var setupError: String?
    private(set) var pendingName: String?
    private(set) var pendingIsFolder = false
    private(set) var isConnecting = false
    private(set) var isCancelling = false
    private(set) var waiting: [QueueItem] = []
    private(set) var failures: [Failure] = []
    private(set) var inputIssue: Failure?
    private(set) var hasUnreadFailures = false
    private var hasUnreadConfirmation = false
    private(set) var activeLink: URL?
    private(set) var activeLinkCopied = false
    var needsAttention: Bool { hasUnreadFailures || hasUnreadConfirmation }
    var isBusy: Bool { isConnecting || uploadTask != nil }

    // Bound staged files without silently evicting retries.
    private static let stagedLimit = 20
    @ObservationIgnored private var storage: (any UploadStorage)?
    @ObservationIgnored private var pending: Input?
    @ObservationIgnored private var uploadID: UUID?
    @ObservationIgnored private var isShuttingDown = false
    private(set) var uploadTask: Task<Void, Never>?
    @ObservationIgnored private let makeStorage: (SavedR2Connection) -> any UploadStorage
    @ObservationIgnored private let save: (SavedR2Connection) throws -> Void
    @ObservationIgnored private let copy: (URL) -> Void
    @ObservationIgnored private let history: UploadHistory?
    @ObservationIgnored private let attentionDuration: Duration
    @ObservationIgnored private var attentionTask: Task<Void, Never>?

    convenience init() {
        self.init(load: R2Keychain.load, save: R2Keychain.save, makeStorage: R2Uploader.init, history: .local) { link in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link.absoluteString, forType: .string)
        }
    }

    init(load: () throws -> SavedR2Connection?, save: @escaping (SavedR2Connection) throws -> Void,
         makeStorage: @escaping (SavedR2Connection) -> any UploadStorage, history: UploadHistory? = nil,
         attentionDuration: Duration = .seconds(10), copy: @escaping (URL) -> Void) {
        self.history = history
        self.attentionDuration = attentionDuration
        self.makeStorage = makeStorage
        self.save = save
        self.copy = copy
        do {
            if let saved = try load() {
                connection = saved.connection
                storage = makeStorage(saved)
            }
        } catch {
            setupError = error.localizedDescription
            announceFailure()
        }
        if let history {
            recentHistoryTask = Task { [weak self] in
                guard let page = try? await history.page(limit: Self.recentUploadLimit), let self else { return }
                // Uploads may complete while the first page is loading.
                let currentIDs = Set(self.recentUploads.map(\.id))
                let older = page.uploads.filter { !currentIDs.contains($0.id) }
                self.recentUploads = Array((self.recentUploads + older).prefix(Self.recentUploadLimit))
            }
        }
    }

    func historyPage(before offset: UInt64? = nil, limit: Int, matching query: String) async throws -> UploadHistory.Page {
        guard let history else { return .init(uploads: [], nextOffset: nil) }
        return try await history.page(before: offset, limit: limit, matching: query)
    }

    func connect(accountID: String, bucket: String, domain: String, accessKeyID: String, secretAccessKey: String) async {
        guard !isBusy, !isShuttingDown else { return }
        setupError = nil
        isConnecting = true
        defer { isConnecting = false }
        do {
            let config = try R2Connection(accountID: accountID, bucket: bucket, domain: domain, accessKeyID: accessKeyID)
            let secret = secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secret.isEmpty else { throw SetupIssue("Enter the R2 secret access key.") }
            let saved = SavedR2Connection(connection: config, secret: secret)
            let provider = makeStorage(saved)
            try await provider.verifyConnection()
            try Task.checkCancellation()
            try save(saved)
            connection = config
            storage = provider
            discardConfirmation()
            // Never retry a file submitted for the old bucket in the new bucket.
            failures.forEach { $0.file?.remove() }
            failures.removeAll()
            inputIssue = nil
            markFailuresSeen()
        } catch is CancellationError {
            return
        } catch {
            setupError = error.localizedDescription
            announceFailure()
        }
    }

    func submit(files: [URL]) {
        guard canAcceptInput() else { return }
        do { enqueue(try stage(files)) }
        catch { reportPreparationError(error) }
    }

    func submitClipboardFile(_ url: URL) {
        guard canAcceptInput() else { return }
        do { enqueue(try stage([url], deferFileCopy: true)) }
        catch { reportPreparationError(error) }
    }

    func submit(image: Data, filename: String) {
        guard canAcceptInput() else { return }
        do { enqueue(.file(try StagedUpload.make(image: image, filename: filename))) }
        catch { reportPreparationError(error) }
    }

    func stageForConfirmation(files: [URL], isFolderArchive: Bool = false) -> Bool {
        guard pending == nil else {
            reportInputError("Confirm or discard the previously shared file in KsDrop first.")
            return false
        }
        guard canAcceptInput() else { return false }
        do {
            let input = try stage(files, isFolderArchive: isFolderArchive)
            pending = input
            pendingName = input.name
            pendingIsFolder = input.isFolder
            hasUnreadConfirmation = true
            restartAttentionTimer()
            return true
        } catch {
            reportPreparationError(error)
            return false
        }
    }

    func confirmUpload() {
        guard !isConnecting, !isShuttingDown, let input = pending else { return }
        pending = nil
        pendingName = nil
        pendingIsFolder = false
        hasUnreadConfirmation = false
        enqueue(input)
    }

    func discardConfirmation() {
        pending?.remove()
        pending = nil
        pendingName = nil
        pendingIsFolder = false
        hasUnreadConfirmation = false
    }

    func reportInputError(_ message: String) {
        guard !isShuttingDown else { return }
        inputIssue = Failure(name: nil, message: message, file: nil)
        announceFailure()
    }

    func markFailuresSeen() { hasUnreadFailures = false }

    func acknowledgeAttention() {
        attentionTask?.cancel()
        attentionTask = nil
        hasUnreadFailures = false
        hasUnreadConfirmation = false
    }

    private func announceFailure() {
        hasUnreadFailures = true
        restartAttentionTimer()
    }

    private func restartAttentionTimer() {
        attentionTask?.cancel()
        attentionTask = Task { [weak self, attentionDuration] in
            do { try await Task.sleep(for: attentionDuration) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.acknowledgeAttention()
        }
    }

    func dismissFailure(id: UUID) {
        if inputIssue?.id == id { inputIssue = nil }
        if let index = failures.firstIndex(where: { $0.id == id }) {
            failures.remove(at: index).file?.remove()
        }
        markFailuresSeenIfCleared()
    }

    private func markFailuresSeenIfCleared() {
        if failures.isEmpty && inputIssue == nil && setupError == nil { markFailuresSeen() }
    }

    func cancel() {
        guard let uploadTask else { return }
        isCancelling = true
        uploadTask.cancel()
    }

    func prepareToQuit() {
        isShuttingDown = true
        waiting.forEach { $0.input.remove() }
        waiting.removeAll()
        discardConfirmation()
        cancel()
    }

    func removeWaiting(id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).input.remove()
    }

    func retry(id: UUID) {
        guard !isConnecting, !isShuttingDown, let file = failures.first(where: { $0.id == id })?.file else { return }
        failures.removeAll { $0.id == id }
        markFailuresSeenIfCleared()
        enqueue(.file(file), isRetry: true)
    }

    func copyLink(for upload: RecentUpload) { copy(upload.url) }

    func copyActiveLink() {
        guard !isCancelling, let activeLink else { return }
        copy(activeLink)
        activeLinkCopied = true
    }

    func verifyPublicLink(for upload: RecentUpload) async throws {
        guard let storage else { throw SetupIssue("Connect to R2 before checking links.") }
        try await storage.verifyPublicLink(upload.url)
    }

    private func rememberUpload(name: String, url: URL) {
        let upload = RecentUpload(name: name, url: url)
        recentUploads.insert(upload, at: 0)
        if recentUploads.count > Self.recentUploadLimit { recentUploads.removeLast() }
        // A failed local write must not turn a successful upload into a failure.
        try? history?.append(upload)
        latestCompletedUpload = upload
    }

    private func canAcceptInput() -> Bool {
        guard !isShuttingDown else { return false }
        guard !isConnecting else {
            reportInputError("Wait for KsDrop to finish connecting, then try again.")
            return false
        }
        guard storage != nil else {
            reportInputError("Connect a Cloudflare R2 bucket before uploading.")
            return false
        }
        let count = waiting.count + failures.count + (pending == nil ? 0 : 1) + (uploadTask == nil ? 0 : 1)
        guard count < Self.stagedLimit else {
            reportInputError("The queue is full. Wait for an upload to finish, or remove a waiting or failed file.")
            return false
        }
        return true
    }

    private func stage(_ files: [URL], isFolderArchive: Bool = false, deferFileCopy: Bool = false) throws -> Input {
        guard files.count == 1, let file = files.first else { throw SetupIssue("Choose one file or folder at a time.") }
        guard file.isFileURL else { throw SetupIssue("Choose a local file or folder to upload.") }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let info = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isAliasFileKey])
        guard info.isSymbolicLink != true, info.isAliasFile != true else { throw SetupIssue("Choose the original item, not an alias or symlink.") }
        if info.isDirectory == true { return .folder(try SelectedItem(file)) }
        if deferFileCopy { return .clipboardFile(try SelectedItem(file)) }
        return .file(try StagedUpload.make(from: file), isFolderArchive: isFolderArchive)
    }

    private func reportPreparationError(_ error: Error) {
        let message = (error as? SetupIssue)?.message ?? "Couldn’t prepare the file. Check that it’s available on this Mac and that there’s enough free space."
        reportInputError(message)
    }

    private func enqueue(_ input: Input, isRetry: Bool = false) {
        waiting.append(QueueItem(input: input, isRetry: isRetry))
        startNext()
    }

    private func startNext() {
        guard !isShuttingDown, uploadTask == nil, !waiting.isEmpty, let storage else { return }
        let item = waiting.removeFirst()
        let input = item.input
        let id = item.id
        uploadID = id
        switch input {
        case .folder: phase = .preparing(name: input.name)
        case .clipboardFile: phase = .preparing(name: input.name, isFolder: false)
        case .file: phase = .uploading(name: input.name, fraction: 0, isFinishing: false)
        }
        let shouldCopy = !item.isRetry
        uploadTask = Task { [weak self] in
            defer {
                if let self {
                    self.uploadID = nil
                    self.uploadTask = nil
                    self.isCancelling = false
                    self.activeLink = nil
                    self.activeLinkCopied = false
                    self.phase = .idle
                    self.startNext()
                }
            }
            var prepared: StagedUpload?
            if case let .file(file, _) = input { prepared = file }
            do {
                try Task.checkCancellation()
                switch input {
                case .folder(let folder): prepared = try await StagedUpload.make(from: folder)
                case .clipboardFile(let source): prepared = try await StagedUpload.makeClipboardFile(from: source)
                case .file: break
                }
                guard let file = prepared else { return }
                try Task.checkCancellation()
                let link = try storage.link(for: file)
                self?.activeLink = link
                self?.phase = .uploading(name: file.name, fraction: 0, isFinishing: false)
                if shouldCopy { self?.copyActiveLink() }
                let uploadedLink = try await storage.upload(file: file) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.uploadID == id, !self.isCancelling, fraction.isFinite else { return }
                        // Ignore late callbacks from earlier parts, including during finalization.
                        guard case .uploading(_, let current, _) = self.phase, fraction > current else { return }
                        self.phase = .uploading(name: file.name, fraction: min(fraction, 1), isFinishing: fraction >= 1)
                    }
                }
                try Task.checkCancellation()
                guard uploadedLink == link else { throw SetupIssue("R2 didn’t confirm the original link.") }
                file.remove()
                self?.rememberUpload(name: file.name, url: link)
            } catch {
                guard let self else { prepared?.remove(); return }
                if Task.isCancelled || error is CancellationError {
                    prepared?.remove()
                } else {
                    var message = error.localizedDescription
                    if prepared == nil && !(error is FolderArchive.Failure || error is SetupIssue) {
                        message = input.isFolder ? FolderArchive.Failure.cannotZip.localizedDescription
                            : "Couldn’t prepare the file. Check that it’s available on this Mac and that there’s enough free space."
                    }
                    let retryFile: StagedUpload?
                    if let issue = error as? R2Issue, case .nameTaken = issue {
                        prepared?.remove()
                        retryFile = nil
                    } else {
                        retryFile = prepared
                    }
                    self.failures.insert(Failure(name: input.name, message: message, file: retryFile), at: 0)
                    self.announceFailure()
                }
            }
        }
    }
}
