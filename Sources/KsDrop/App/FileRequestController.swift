import AppKit
import Observation

@MainActor @Observable
final class FileRequestController {
    static let pageOrigin = "https://ksdrop-request.kazimshah39.workers.dev"
    static let page = URL(string: pageOrigin + "/")!
    static let protectionKey = "fileRequestProtection"

    enum Status: Equatable {
        case waiting, expired, unavailable, tooLarge, received(ReceivedRequestFile)
        var label: String {
            switch self {
            case .waiting: "Waiting"
            case .expired: "Expired"
            case .unavailable: "No longer in R2"
            case .tooLarge: "Not within download limit"
            case .received(let file): file.filename
            }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let journalURL: URL
    @ObservationIgnored private let loadConnection: () throws -> SavedR2Connection?
    @ObservationIgnored private let copy: (String) -> Void
    @ObservationIgnored private let checkSetup: (SavedR2Connection) async throws -> FileRequestSetupChecks
    private var journal = FileRequestJournal()
    private var protectedConnection: R2Connection?
    private var setupResult: (connection: R2Connection, checks: FileRequestSetupChecks)?
    private(set) var verifying = false
    private(set) var working: UUID?
    private(set) var error: String?
    private(set) var loadError: String?
    private(set) var statuses: [UUID: Status] = [:]
    private(set) var copyFeedback: String?
    var duration: Int = 3_600 { didSet { defaults.set(duration, forKey: "fileRequestDuration") } }
    var megabytes: Int = 25 { didSet { defaults.set(megabytes, forKey: "fileRequestMegabytes") } }

    init(defaults: UserDefaults = .standard, journalURL: URL = FileRequestJournal.file,
         loadConnection: @escaping () throws -> SavedR2Connection? = R2Keychain.load,
         checkSetup: @escaping (SavedR2Connection) async throws -> FileRequestSetupChecks = {
             try await R2Uploader($0).verifyFileRequests(origin: FileRequestController.pageOrigin)
         },
         copy: @escaping (String) -> Void = { value in
             let board = NSPasteboard.general
             board.clearContents()
             board.setString(value, forType: .string)
         }) {
        self.defaults = defaults
        self.journalURL = journalURL
        self.loadConnection = loadConnection
        self.checkSetup = checkSetup
        self.copy = copy
        if let data = defaults.data(forKey: Self.protectionKey) {
            protectedConnection = try? JSONDecoder().decode(R2Connection.self, from: data)
        }
        let seconds = defaults.integer(forKey: "fileRequestDuration")
        if FileRequest.durations.contains(seconds) { duration = seconds }
        let mb = defaults.integer(forKey: "fileRequestMegabytes")
        if FileRequest.sizes.contains(mb) { megabytes = mb }
        do { journal = try FileRequestJournal.load(from: journalURL) }
        catch { loadError = "Couldn’t read saved file requests. The existing file was left unchanged." }
    }

    func available(for connection: R2Connection?) -> Bool {
        connection != nil && connection == protectedConnection && loadError == nil
    }

    func entries(for connection: R2Connection?) -> [FileRequestJournal.Entry] {
        journal.entries.filter { $0.matches(connection) }
    }

    func setupChecks(for connection: R2Connection) -> FileRequestSetupChecks? {
        setupResult?.connection == connection ? setupResult?.checks : nil
    }

    func resetProtection() {
        protectedConnection = nil
        setupResult = nil
        defaults.removeObject(forKey: Self.protectionKey)
        copyFeedback = nil
        error = nil
    }

    func verify(_ connection: R2Connection, confirmedPrivacy: Bool) async {
        guard confirmedPrivacy, !verifying else { return }
        verifying = true
        resetProtection()
        defer { verifying = false }
        do {
            let saved = try savedConnection(connection)
            let checks = try await checkSetup(saved)
            try Task.checkCancellation()
            _ = try savedConnection(connection)
            setupResult = (connection, checks)
            guard checks.passed else { return }
            defaults.set(try JSONEncoder().encode(connection), forKey: Self.protectionKey)
            protectedConnection = connection
        } catch { show(error) }
    }

    func create(using connection: R2Connection, title: String = "", duration: Int? = nil, megabytes: Int? = nil) throws {
        guard available(for: connection) else { throw SetupIssue("Verify File Requests setup first.") }
        let request = try FileRequest(title: title, duration: duration ?? self.duration, megabytes: megabytes ?? self.megabytes)
        let saved = try savedConnection(connection)
        let upload = try R2Uploader.signFileRequest(request, using: saved)
        let link = try request.pageLink(site: Self.page, upload: upload)
        var updated = journal
        updated.entries.insert(.init(request: request, account: connection.accountID, bucket: connection.bucket,
                                     keyID: connection.accessKeyID), at: 0)
        try updated.save(to: journalURL)
        journal = updated
        copy(link.absoluteString)
        copyFeedback = "Request link copied"
        error = nil
    }

    func copyLink(_ entry: FileRequestJournal.Entry, connection: R2Connection, command: Bool) {
        do {
            guard available(for: connection), entry.matches(connection), entry.keyID == connection.accessKeyID,
                  !entry.request.isExpired else { throw SetupIssue("This request has expired or no longer uses the current R2 key.") }
            let upload = try R2Uploader.signFileRequest(entry.request, using: savedConnection(connection))
            let text = command ? entry.request.uploadCommand(to: upload)
                : try entry.request.pageLink(site: Self.page, upload: upload).absoluteString
            copy(text)
            copyFeedback = command ? "Upload command copied" : "Request link copied"
            error = nil
        } catch { show(error) }
    }

    func refresh(_ entry: FileRequestJournal.Entry, connection: R2Connection) async {
        guard working == nil, entry.matches(connection) else { return }
        working = entry.id
        error = nil
        defer { working = nil }
        do {
            let received = try await R2Uploader(savedConnection(connection)).receivedFile(for: entry.request)
            if let received {
                statuses[entry.id] = (1...Int64(entry.request.maxBytes)).contains(received.bytes) ? .received(received) : .tooLarge
            } else if let existing = statuses[entry.id], existing == .unavailable || existing == .tooLarge || isReceived(existing) {
                statuses[entry.id] = .unavailable
            } else {
                statuses[entry.id] = entry.request.isExpired ? .expired : .waiting
            }
        } catch { show(error) }
    }

    func download(_ entry: FileRequestJournal.Entry, connection: R2Connection) async {
        guard working == nil, entry.matches(connection), case .received(let file) = statuses[entry.id] else { return }
        working = entry.id
        error = nil
        defer { working = nil }
        let panel = NSSavePanel()
        panel.title = "Save Received File"
        panel.nameFieldStringValue = file.filename
        let response = await withCheckedContinuation { continuation in
            if let window = NSApp.keyWindow {
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        guard response == .OK, let url = panel.url else { return }
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            try await R2Uploader(savedConnection(connection)).saveReceivedFile(for: entry.request, expected: file, to: url)
        } catch { show(error) }
    }

    func show(_ error: Error) {
        if error is CancellationError { return }
        copyFeedback = nil
        if let issue = error as? SetupIssue { self.error = issue.message }
        else if let issue = error as? R2Issue { self.error = issue.localizedDescription }
        else { self.error = "Couldn’t finish the file request. Check the connection and try again." }
    }

    private func isReceived(_ status: Status) -> Bool {
        if case .received = status { return true }
        return false
    }

    private func savedConnection(_ connection: R2Connection) throws -> SavedR2Connection {
        guard let saved = try loadConnection(), saved.connection == connection else {
            throw SetupIssue("The R2 connection changed. Open File Requests and try again.")
        }
        return saved
    }
}
