import AppKit
import Observation

@MainActor @Observable
final class FileRequestController {
    enum Status: Equatable {
        case unchecked, waiting, expired, unavailable, tooLarge(Int), received([Int: ReceivedRequestFile], blocked: Int)

        var files: [Int: ReceivedRequestFile] {
            if case .received(let files, _) = self { return files }
            return [:]
        }

        func label(limit: Int) -> String {
            switch self {
            case .unchecked: "Not checked for files yet"
            case .waiting: "No files found"
            case .expired: "Link expired"
            case .unavailable: "Previously received files are gone"
            case .tooLarge(let count): count == 1 ? "File exceeds the download limit" : "\(count) files exceed the download limit"
            case .received(let files, let blocked):
                blocked == 0 ? "\(files.count) of \(limit) received" : "\(files.count) ready to download · \(blocked) over the size limit"
            }
        }
    }

    func displayStatus(for entry: FileRequestJournal.Entry, now: Date) -> Status {
        switch statuses[entry.id] {
        case nil: entry.request.hasExpired(at: now) ? .expired : .unchecked
        case .waiting: entry.request.hasExpired(at: now) ? .expired : .waiting
        case .some(let status): status
        }
    }

    struct RequestGroups {
        let active: [FileRequestJournal.Entry]
        let expired: [FileRequestJournal.Entry]

        init(entries: [FileRequestJournal.Entry], now: Date) {
            var active: [FileRequestJournal.Entry] = []
            var expired: [FileRequestJournal.Entry] = []
            for entry in entries {
                if entry.request.hasExpired(at: now) { expired.append(entry) }
                else { active.append(entry) }
            }
            self.active = active
            self.expired = expired
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let journalURL: URL
    @ObservationIgnored private let loadConnection: () throws -> SavedR2Connection?
    @ObservationIgnored private let saveIntakes: ([String: PrivateIntake]) throws -> Void
    @ObservationIgnored private let publish: (SavedR2Connection, EncryptedRequestLink) async throws -> Void
    @ObservationIgnored private let copy: (String) -> Void
    private var journal = FileRequestJournal()
    private var intakes: [String: PrivateIntake] = [:]
    private(set) var intakeError: String?
    private(set) var working: UUID?
    private(set) var isCreating = false
    private(set) var loadError: String?
    private(set) var statuses: [UUID: Status] = [:]
    let feedback = WorkspaceStatusSlot()
    var duration: Int = 3_600 { didSet { defaults.set(duration, forKey: "fileRequestDuration") } }
    var megabytes: Int = 25 { didSet { defaults.set(megabytes, forKey: "fileRequestMegabytes") } }
    var fileCount: Int = 1 { didSet { defaults.set(fileCount, forKey: "fileRequestFileCount") } }

    init(defaults: UserDefaults = .standard, journalURL: URL = FileRequestJournal.file,
         loadConnection: @escaping () throws -> SavedR2Connection? = R2Keychain.load,
         loadIntakes: () throws -> [String: PrivateIntake] = R2Keychain.loadIntakes,
         saveIntakes: @escaping ([String: PrivateIntake]) throws -> Void = R2Keychain.saveIntakes,
         publish: @escaping (SavedR2Connection, EncryptedRequestLink) async throws -> Void = {
             try await R2Uploader($0).publishRequestRecord($1)
         },
         copy: @escaping (String) -> Void = { value in
             let board = NSPasteboard.general
             board.clearContents()
             board.setString(value, forType: .string)
         }) {
        self.defaults = defaults
        self.journalURL = journalURL
        self.loadConnection = loadConnection
        self.saveIntakes = saveIntakes
        self.publish = publish
        self.copy = copy
        do { intakes = try loadIntakes() }
        catch { intakeError = "Couldn’t read File Requests credentials in Keychain. No existing settings were changed." }
        let seconds = defaults.integer(forKey: "fileRequestDuration")
        if FileRequest.durations.contains(seconds) { duration = seconds }
        let mb = defaults.integer(forKey: "fileRequestMegabytes")
        if FileRequest.sizes.contains(mb) { megabytes = mb }
        let count = defaults.integer(forKey: "fileRequestFileCount")
        if FileRequest.fileCounts.contains(count) { fileCount = count }
        do { journal = try FileRequestJournal.load(from: journalURL) }
        catch { loadError = "Couldn’t read saved file requests. The existing file was left unchanged." }
    }

    func available(for connection: R2Connection?) -> Bool { activeStorage(for: connection) != nil }

    func isIntakeBucket(_ name: String, in account: String) -> Bool {
        intakes[account]?.storage.connection.bucket == name
    }

    func privateIntake(for connection: R2Connection?) -> PrivateIntake? {
        guard let account = connection?.accountID, let intake = intakes[account],
              intake.storage.connection.accountID == account, intake.storage.connection.domain == nil,
              intake.storage.connection.bucket != connection?.bucket else { return nil }
        return intake
    }

    func pausePrivateIntake(for connection: R2Connection) throws {
        guard var intake = privateIntake(for: connection), intake.verified else { return }
        intake.verified = false
        // Fail closed for this process too if a Keychain write fails.
        intakes[connection.accountID] = intake
        try saveIntakes(intakes)
    }

    func invalidateSenderPage(for connection: R2Connection) throws {
        guard var intake = repairableIntake(for: connection), intake.senderPage != nil else { return }
        intake.senderPage = nil
        intake.agentChecksum = nil
        intakes[connection.accountID] = intake
        try saveIntakes(intakes)
    }

    func invalidateAgent(for connection: R2Connection) throws {
        guard var intake = repairableIntake(for: connection), intake.agentChecksum != nil else { return }
        intake.agentChecksum = nil
        intakes[connection.accountID] = intake
        try saveIntakes(intakes)
    }

    func installPrivateIntake(_ storage: SavedR2Connection, for connection: R2Connection, page: URL, agentChecksum: String? = nil) throws {
        guard let origin = connection.domain, intakeError == nil, storage.connection.accountID == connection.accountID,
              storage.connection.domain == nil, storage.connection.bucket != connection.bucket,
              page == (try? connection.publicURL(for: RequestPage.key)) else {
            throw SetupIssue("Can’t save this File Requests bucket for the current account.")
        }
        var updated = intakes
        updated[connection.accountID] = .init(storage: storage, verified: true, verifiedOrigin: origin, senderPage: page,
                                              senderBucket: connection.bucket, agentChecksum: agentChecksum)
        try saveIntakes(updated)
        intakes = updated
    }

    func entries(for connection: R2Connection?) -> [FileRequestJournal.Entry] {
        let intake = privateIntake(for: connection)?.storage.connection
        return journal.entries.filter { $0.matches(connection) || $0.matches(intake) }
    }

    func agentAvailable(for connection: R2Connection) -> Bool {
        guard activeStorage(for: connection) != nil, let agent = FileRequestAgent.bundled else { return false }
        return privateIntake(for: connection)?.agentChecksum == agent.checksum
    }

    func canCopyPage(_ entry: FileRequestJournal.Entry, for connection: R2Connection) -> Bool {
        guard !entry.request.isExpired, let storage = activeStorage(for: connection), entry.matches(storage),
              entry.keyID == storage.accessKeyID, let page = entry.pageURL,
              var parts = URLComponents(url: page, resolvingAgainstBaseURL: false),
              let fragment = parts.percentEncodedFragment, EncryptedRequestLink.isValidFragment(fragment) else { return false }
        parts.fragment = nil
        return parts.url == privateIntake(for: connection)?.senderPage
    }

    func repairableIntake(for connection: R2Connection?) -> PrivateIntake? {
        guard loadError == nil, intakeError == nil, let connection, let origin = connection.domain,
              let intake = privateIntake(for: connection), intake.verified, intake.verifiedOrigin == origin,
              intake.senderBucket == connection.bucket,
              intake.senderPage == nil || intake.senderPage == (try? connection.publicURL(for: RequestPage.key)) else { return nil }
        return intake
    }

    private func activeStorage(for connection: R2Connection?) -> R2Connection? {
        guard let connection, let intake = repairableIntake(for: connection), let page = intake.senderPage,
              page == (try? connection.publicURL(for: RequestPage.key)) else { return nil }
        return intake.storage.connection
    }

    func create(using connection: R2Connection, title: String = "", duration: Int? = nil, megabytes: Int? = nil, fileCount: Int? = nil) async -> Bool {
        guard !isCreating, working == nil else { return false }
        isCreating = true
        let id = feedback.show(.progress, "Creating request link…")
        defer { isCreating = false; feedback.finishProgress(id) }
        do {
            try Task.checkCancellation()
            guard let storage = activeStorage(for: connection), let page = privateIntake(for: connection)?.senderPage else {
                throw SetupIssue("File Requests isn’t ready. Open File Requests to check setup.")
            }
            let request = try FileRequest(title: title, duration: duration ?? self.duration, megabytes: megabytes ?? self.megabytes,
                                          fileCount: fileCount ?? self.fileCount)
            let saved = try savedConnection(storage)
            let publicStorage = try savedConnection(connection)
            let uploads = try request.slots.map { try R2Uploader.signFileRequest(request, slot: $0, using: saved) }
            let link = try EncryptedRequestLink(request: request, uploads: uploads, page: page)
            try await publish(publicStorage, link)
            try Task.checkCancellation()
            guard try loadConnection()?.connection == connection, activeStorage(for: connection) == storage else {
                throw SetupIssue("The R2 connection changed. Create the link again for the current bucket.")
            }
            guard !request.isExpired else { throw SetupIssue("The request expired before it could be copied. Try again.") }
            var updated = journal
            updated.entries.insert(.init(request: request, account: storage.accountID, bucket: storage.bucket,
                                         keyID: storage.accessKeyID, pageURL: link.url), at: 0)
            do { try updated.save(to: journalURL) }
            catch { throw SetupIssue("Couldn’t save the request on this Mac. Check free space and try again.") }
            journal = updated
            copy(link.url.absoluteString)
            feedback.showCopied("Request link copied.")
            return true
        } catch {
            show(error, for: id)
            return false
        }
    }

    func copyLink(_ entry: FileRequestJournal.Entry, connection: R2Connection, asAgentCommand: Bool = false) {
        guard !isCreating else { return }
        do {
            guard canCopyPage(entry, for: connection), let page = entry.pageURL else {
                throw SetupIssue("This request expired or no longer uses the current upload page. Create a new link.")
            }
            if asAgentCommand {
                guard agentAvailable(for: connection), let agent = FileRequestAgent.bundled else {
                    throw SetupIssue("Use Check & Repair in Request settings to enable the agent command.")
                }
                copy(agent.command(link: page))
            } else {
                copy(page.absoluteString)
            }
            feedback.showCopied(asAgentCommand ? "Agent command copied." : "Request link copied.")
        } catch { show(error) }
    }

    func refresh(_ entry: FileRequestJournal.Entry, connection: R2Connection) async {
        guard !isCreating, working == nil else { return }
        working = entry.id
        let id = feedback.show(.progress, "Checking for received files…")
        defer { working = nil; feedback.finishProgress(id) }
        do {
            let received = try await R2Uploader(savedConnection(for: entry, publicConnection: connection)).receivedFiles(for: entry.request)
            if !received.isEmpty {
                let files = received.filter { (1...Int64(entry.request.maxBytes)).contains($0.value.bytes) }
                let blocked = received.count - files.count
                let status: Status = files.isEmpty ? .tooLarge(blocked) : .received(files, blocked: blocked)
                statuses[entry.id] = status
                feedback.update(id, blocked > 0 ? .warning : .success, status.label(limit: entry.request.fileCount) + ".")
            } else if let existing = statuses[entry.id], existing != .waiting, existing != .expired {
                statuses[entry.id] = .unavailable
                feedback.update(id, .warning, "No previously received files remain in R2.")
            } else {
                statuses[entry.id] = entry.request.isExpired ? .expired : .waiting
                feedback.update(id, .success, entry.request.isExpired ? "Request expired. No files found." : "No files received yet.")
            }
        } catch { show(error, for: id) }
    }

    func download(_ entry: FileRequestJournal.Entry, slot: Int, connection: R2Connection) async {
        guard !isCreating, working == nil, let file = statuses[entry.id]?.files[slot] else { return }
        working = entry.id
        defer { working = nil }
        let panel = NSSavePanel()
        panel.title = "Save Received File"
        panel.nameFieldStringValue = file.filename
        let response = await withCheckedContinuation { continuation in
            if let window = NSApp.keyWindow {
                // The chooser can already be a sheet. Attach to the front sheet,
                // not its parent, which would queue the save panel behind it.
                panel.beginSheetModal(for: window.attachedSheet ?? window) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        guard response == .OK, let url = panel.url else { return }
        let id = feedback.show(.progress, "Downloading received file…")
        defer { feedback.finishProgress(id) }
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            try await R2Uploader(savedConnection(for: entry, publicConnection: connection)).saveReceivedFile(for: entry.request, slot: slot, expected: file, to: url)
            feedback.update(id, .success, "File saved: \(url.lastPathComponent)")
        } catch { show(error, for: id) }
    }

    func show(_ error: Error, for id: UUID? = nil) {
        if R2Issue.isCancellation(error) { return }
        let message: String
        if let issue = error as? SetupIssue { message = issue.message }
        else if let issue = error as? R2Issue { message = issue.localizedDescription }
        else { message = "Couldn’t finish the file request. Check the connection and try again." }
        if let id { feedback.update(id, .error, message) }
        else { feedback.show(.error, message) }
    }

    private func savedConnection(for entry: FileRequestJournal.Entry, publicConnection: R2Connection) throws -> SavedR2Connection {
        if let intake = privateIntake(for: publicConnection), entry.matches(intake.storage.connection) { return intake.storage }
        guard entry.matches(publicConnection) else { throw SetupIssue("The File Requests bucket changed.") }
        return try savedConnection(publicConnection)
    }

    private func savedConnection(_ connection: R2Connection) throws -> SavedR2Connection {
        if connection.domain == nil, let intake = intakes[connection.accountID], intake.storage.connection == connection { return intake.storage }
        guard let saved = try loadConnection(), saved.connection == connection else {
            throw SetupIssue("The R2 connection changed. Open File Requests and try again.")
        }
        return saved
    }
}
