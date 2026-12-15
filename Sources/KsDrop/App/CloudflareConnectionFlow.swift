import Foundation
import Observation

@MainActor @Observable
final class CloudflareConnectionFlow {
    enum Purpose { case sharing, requests, requestPage, retention }
    enum Sheet: Identifiable {
        case setup, retention(R2RetentionTarget)
        var id: String {
            switch self {
            case .setup: "setup"
            case .retention(let target): "retention/\(target.summaryKey)"
            }
        }
    }
    private(set) var sheet: Sheet?
    private(set) var committing = false
    let connectionStatus = WorkspaceStatusSlot()
    private var statusSlot: WorkspaceStatusSlot {
        purpose == .requests || purpose == .requestPage ? requests.feedback : connectionStatus
    }
    @ObservationIgnored private var operationID: UUID?

    private struct RequestPageRetentionWarning: LocalizedError {
        var errorDescription: String? {
            "A public bucket deletion rule covers /\(RequestPage.key) or could remove request records too soon. Review the rules in Cloudflare R2, then try again."
        }
    }

    struct RetentionReview {
        let target: R2RetentionTarget
        let policy: R2RetentionPolicy
    }
    private(set) var retentionReview: RetentionReview?
    private var retentionSummaries: R2RetentionSummaries
    var editingRetention: Bool { purpose == .retention && retentionReview != nil }
    private(set) var purpose: Purpose = .sharing
    private(set) var accounts: [CloudflareSetup.Account] = []
    private(set) var buckets: [CloudflareSetup.Bucket] = []
    private(set) var domains: [CloudflareSetup.Domain] = []
    private(set) var account: CloudflareSetup.Account?
    private(set) var choosingSharingBucket = false
    private(set) var bucket: CloudflareSetup.Bucket?
    private(set) var managedHost: String?
    private(set) var busy = false
    @ObservationIgnored private var setup: CloudflareSetup?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private let session: CloudflareSession
    private let uploads: UploadController
    private let requests: FileRequestController

    init(uploads: UploadController, requests: FileRequestController, defaults: UserDefaults = .standard) {
        self.uploads = uploads
        self.requests = requests
        retentionSummaries = R2RetentionSummaries(defaults: defaults)
        let browser = CloudflareSignIn()
        session = CloudflareSession(authorize: { try await browser.signIn(config: $0) })
    }

    var hasCloudflareSignIn: Bool { session.hasSignIn }

    func forgetCloudflareSignIn() {
        guard sheet == nil, !busy, !choosing, !editingRetention else { return }
        purpose = .sharing
        do {
            try session.forget()
            connectionStatus.show(.success, "Cloudflare sign-in forgotten on this Mac.")
        } catch { connectionStatus.show(.error, error.localizedDescription) }
    }

    private func managementSetup() -> CloudflareSetup {
        CloudflareSetup(managementToken: { [session, weak self] canSignIn in
            try await session.accessToken(interactive: canSignIn) { self?.progress("Waiting for Cloudflare sign-in…") }
        }, rejectManagementToken: { [session] token in
            await session.rejectAccessToken(token)
        })
    }

    var choosing: Bool { choosingSharingBucket || !accounts.isEmpty || !buckets.isEmpty || !domains.isEmpty || managedHost != nil }

    func openSetup() {
        guard canOpenSheet else { return }
        sheet = .setup
    }

    func openRetentionEditor(_ target: R2RetentionTarget) {
        guard canOpenSheet, target == currentTarget(for: target) else { return }
        sheet = .retention(target)
    }

    var canOpenSheet: Bool {
        sheet == nil && !busy && !choosing && !uploads.isBusy && !requests.isCreating && requests.working == nil
    }

    func closeSheet() {
        guard sheet != nil, !committing else { return }
        sheet = nil
        cancel()
    }

    func start(_ purpose: Purpose) {
        guard !busy, !choosing, !editingRetention, !uploads.isBusy, !requests.isCreating, requests.working == nil else { return }
        switch purpose {
        case .sharing: guard case .setup = sheet else { return }
        case .requests: guard sheet == nil, uploads.connection != nil else { return }
        case .requestPage, .retention: return
        }
        self.purpose = purpose
        let connected = uploads.connection
        run("Finding Cloudflare accounts…") {
            let setup = self.managementSetup()
            self.setup = setup
            let accounts = try await setup.accounts().filter { CloudflareSetup.validID($0.id) }
            try Task.checkCancellation()
            self.progress("Checking Cloudflare setup…")
            guard !accounts.isEmpty else { throw SetupIssue("No Cloudflare accounts were approved. Connect again and choose the account with your bucket.") }
            if purpose == .requests, let connected {
                guard let account = accounts.first(where: { $0.id == connected.accountID }) else {
                    throw SetupIssue("This sign-in does not include \(connected.bucket). In Cloudflare R2 settings, forget the sign-in and approve its account.")
                }
                try await self.setupRequests(for: connected, account: account, using: setup)
            } else if accounts.count == 1, let account = accounts.first {
                self.chooseSharingBucket(in: account)
            } else { self.accounts = accounts }
        }
    }

    var publicRetentionTarget: R2RetentionTarget? {
        guard let connected = uploads.connection, connected.domain != nil else { return nil }
        return .init(public: connected)
    }

    var privateRetentionTarget: R2RetentionTarget? {
        guard let connected = uploads.connection, let intake = requests.privateIntake(for: connected) else { return nil }
        return .init(intake: intake)
    }

    func retentionSummary(for target: R2RetentionTarget) -> R2RetentionSummary? {
        retentionSummaries[target]
    }

    func openRetention(_ target: R2RetentionTarget, editing: Bool) {
        guard !busy, !choosing, !uploads.isBusy, !requests.isCreating, requests.working == nil else { return }
        if editing {
            guard case .retention(let reviewedTarget) = sheet, reviewedTarget == target else { return }
        } else if sheet != nil { return }
        guard target == currentTarget(for: target) else {
            connectionStatus.show(.error, "The connected bucket changed. Open Retention again.")
            return
        }
        clearSelection()
        purpose = .retention
        run("Reading retention rules…") {
            let setup = self.managementSetup()
            let policy = try await setup.retention(for: target)
            try Task.checkCancellation()
            guard target == self.currentTarget(for: target) else { throw SetupIssue("The connected bucket changed. Open Retention again.") }
            self.retentionSummaries[target] = .init(policy: policy)
            if let connection = self.uploads.connection {
                if policy.endangersRequestLinks { try self.requests.invalidateSenderPage(for: connection) }
                else if policy.deletesRequestAgent { try self.requests.invalidateAgent(for: connection) }
            }
            if editing {
                self.setup = setup
                self.retentionReview = .init(target: target, policy: policy)
            } else if policy.endangersRequestLinks {
                self.result(.warning, "Rules checked. A deletion rule can break File Request links.")
            } else if policy.deletesRequestAgent {
                self.result(.warning, "Rules checked. A deletion rule covers the File Requests agent helper.")
            } else {
                self.result(.success, "Retention rules checked for \(target.bucket).")
            }
        }
    }

    func saveRetention(_ selection: R2Retention) {
        guard purpose == .retention, !busy, let setup, let review = retentionReview,
              selection != review.policy.selection else { return }
        guard review.target == currentTarget(for: review.target) else {
            clearSelection()
            connectionStatus.show(.error, "The connected bucket changed. Open Retention again.")
            return
        }
        run("Saving retention…", committing: true) {
            // A lost write response or an outside edit can make the earlier snapshot stale.
            self.retentionSummaries[review.target] = nil
            if !review.target.isPrivate, selection != .none, let connection = self.uploads.connection {
                // A lost write response can still mean the page is now covered.
                try self.requests.invalidateSenderPage(for: connection)
            }
            let saved = try await setup.setRetention(selection, for: review.target, reviewed: review.policy)
            self.retentionSummaries[review.target] = .init(policy: saved)
            if let connection = self.uploads.connection {
                if saved.endangersRequestLinks { try self.requests.invalidateSenderPage(for: connection) }
                else if saved.deletesRequestAgent { try self.requests.invalidateAgent(for: connection) }
            }
            self.clearSelection()
            if saved.endangersRequestLinks {
                self.result(.warning, selection == .none
                    ? "KsDrop rule removed. Another deletion rule can still break File Request links."
                    : "Retention saved. A deletion rule can break File Request links.")
            } else {
                self.result(.success, selection == .none ? "KsDrop rule removed. Other rules were kept." : "Retention saved for \(review.target.bucket).")
            }
            self.sheet = nil
        }
    }

    private func currentTarget(for target: R2RetentionTarget) -> R2RetentionTarget? {
        target.isPrivate ? privateRetentionTarget : publicRetentionTarget
    }

    func choose(_ account: CloudflareSetup.Account) {
        guard purpose == .sharing, !busy, accounts.contains(where: { $0.id == account.id }) else { return }
        chooseSharingBucket(in: account)
    }

    private func chooseSharingBucket(in account: CloudflareSetup.Account) {
        self.account = account
        self.accounts = []
        choosingSharingBucket = true
    }

    func useExistingBucket() {
        guard purpose == .sharing, choosingSharingBucket, let account, let setup else { return }
        run("Finding R2 buckets…") { try await self.loadBuckets(account, using: setup) }
    }

    func createPublicBucket() {
        guard purpose == .sharing, choosingSharingBucket, let account, let setup else { return }
        run("Setting up the public bucket…", committing: true) {
            try self.uploads.beginConnectionSetup()
            defer { self.uploads.endConnectionSetup() }
            try await setup.provisionManagedSharing(account: account, existing: R2Keychain.load()) { [uploads = self.uploads] saved in
                try uploads.installConnection(saved)
            }
            self.clearSelection()
            self.result(.success, "Public bucket connected.")
            self.sheet = nil
        }
    }

    func choose(_ bucket: CloudflareSetup.Bucket) {
        guard purpose == .sharing, let setup, let account, buckets.contains(where: { $0.name == bucket.name }) else { return }
        run("Checking active public addresses…") { try await self.loadDomains(bucket, account: account, using: setup) }
    }

    func connectSharing(host: String) {
        guard purpose == .sharing, let setup, let account, let bucket,
              host == managedHost || domains.contains(where: { $0.id == host }) else { return }
        run("Checking public uploads…", committing: true) {
            try self.uploads.beginConnectionSetup()
            defer { self.uploads.endConnectionSetup() }
            try await setup.provisionSharing(account: account, bucket: bucket, host: host, existing: R2Keychain.load()) { [uploads = self.uploads] saved in
                try uploads.installConnection(saved)
            }
            self.clearSelection()
            self.result(.success, "Public bucket connected.")
            self.sheet = nil
        }
    }

    private func setupRequests(for connected: R2Connection, account: CloudflareSetup.Account, using setup: CloudflareSetup) async throws {
        guard uploads.connection == connected, requests.intakeError == nil, requests.loadError == nil else {
            throw SetupIssue("Couldn’t load File Requests for the current connection.")
        }
        guard let origin = connected.domain, let sharing = try R2Keychain.load(), sharing.connection == connected else {
            throw SetupIssue("Connect a public bucket address first.")
        }
        let intake = requests.privateIntake(for: connected)
        let retention = try await checkRequestPageRetention(connected, using: setup)
        progress("Checking private storage…")
        try requests.pausePrivateIntake(for: connected)
        try await setup.provisionPrivateIntake(account: account, existing: intake?.storage, origin: origin) { saved in
            self.progress("Checking the shared upload page…")
            let uploader = R2Uploader(sharing)
            let page = try await uploader.ensureRequestPage(RequestPage(intake: saved.connection))
            let agent = try await self.verifyRequestAgent(using: uploader, retention: retention)
            try Task.checkCancellation()
            guard self.uploads.connection == connected else { throw SetupIssue("The public bucket changed. Try again.") }
            try self.requests.installPrivateIntake(saved, for: connected, page: page.url, agentChecksum: agent.checksum)
        }
        clearSelection()
        if requests.agentAvailable(for: connected) { result(.success, "File Requests is ready.") }
        else { result(.warning, "The upload page is ready. Use Check & Repair in Request settings to check the agent helper.") }
    }

    func checkAndRepairRequestPage(_ connected: R2Connection) {
        guard sheet == nil, !busy, !choosing, !editingRetention, !uploads.isBusy, !requests.isCreating,
              uploads.connection == connected, let intake = requests.repairableIntake(for: connected) else { return }
        purpose = .requestPage
        run("Checking retention…") {
            guard let sharing = try R2Keychain.load(), sharing.connection == connected else {
                throw SetupIssue("The public R2 connection changed. Try again.")
            }
            let retention = try await self.checkRequestPageRetention(connected, using: self.managementSetup())
            try self.requests.invalidateAgent(for: connected)
            self.progress("Checking upload page…")
            let uploader = R2Uploader(sharing)
            let page: (url: URL, status: R2Uploader.RequestPageStatus)
            do {
                page = try await uploader.ensureRequestPage(RequestPage(intake: intake.storage.connection))
            } catch let issue as R2Uploader.InvalidRequestPage {
                try self.requests.invalidateSenderPage(for: connected)
                throw issue
            }
            let agent = try await self.verifyRequestAgent(using: uploader, retention: retention)
            try Task.checkCancellation()
            guard self.uploads.connection == connected else { throw SetupIssue("The public bucket changed. Try again.") }
            try self.requests.installPrivateIntake(intake.storage, for: connected, page: page.url, agentChecksum: agent.checksum)
            if let warning = agent.warning { self.result(.warning, "Upload page is working. \(warning)") }
            else {
                self.result(.success, page.status == .working ? "Upload page and agent command are ready." : "Upload page restored. Unexpired links work if their request records are still in R2.")
            }
        }
    }

    private func verifyRequestAgent(using uploader: R2Uploader, retention: R2RetentionPolicy) async throws -> (checksum: String?, warning: String?) {
        guard !retention.deletesRequestAgent else {
            return (nil, "A bucket deletion rule covers the agent helper. Review it in Cloudflare to enable the command.")
        }
        guard let agent = FileRequestAgent.bundled else { return (nil, "The agent helper is missing from this build.") }
        progress("Checking the agent helper…")
        do {
            _ = try await uploader.ensureRequestAgent(agent)
            return (agent.checksum, nil)
        } catch {
            if Task.isCancelled || R2Issue.isCancellation(error) { throw CancellationError() }
            if let issue = error as? R2Uploader.InvalidRequestPage { return (nil, issue.localizedDescription) }
            return (nil, "Couldn’t verify the agent helper. Check the bucket connection and run Check & Repair.")
        }
    }

    private func checkRequestPageRetention(_ connected: R2Connection, using setup: CloudflareSetup) async throws -> R2RetentionPolicy {
        progress("Checking retention…")
        let target = R2RetentionTarget(public: connected)
        let retention = try await setup.retention(for: target)
        try Task.checkCancellation()
        guard uploads.connection == connected else { throw SetupIssue("The public bucket changed. Try again.") }
        retentionSummaries[target] = .init(policy: retention)
        if retention.endangersRequestLinks {
            try requests.invalidateSenderPage(for: connected)
            throw RequestPageRetentionWarning()
        }
        return retention
    }

    func cancel() {
        work?.cancel()
        if work == nil { clearSelection() }
    }

    private func loadBuckets(_ account: CloudflareSetup.Account, using setup: CloudflareSetup) async throws {
        progress("Finding R2 buckets…")
        let buckets = try await setup.buckets(account).filter {
            !$0.name.hasPrefix("ksdrop-incoming-") && !requests.isIntakeBucket($0.name, in: account.id)
        }
        try Task.checkCancellation()
        guard !buckets.isEmpty else {
            result(.warning, "No existing buckets found. You can create a public bucket instead.")
            return
        }
        choosingSharingBucket = false
        if buckets.count == 1, let only = buckets.first {
            try await loadDomains(only, account: account, using: setup)
        } else { self.buckets = buckets }
    }

    private func loadDomains(_ bucket: CloudflareSetup.Bucket, account: CloudflareSetup.Account, using setup: CloudflareSetup) async throws {
        progress("Finding public addresses…")
        async let publicDomains = setup.domains(account: account, bucket: bucket)
        async let development = setup.managedDomain(account: account, bucket: bucket)
        let (attached, managed) = try await (publicDomains, development)
        try Task.checkCancellation()
        let domains = attached.filter(\.canVerify)
        let host = managed.publicHost
        guard !domains.isEmpty || host != nil else {
            throw SetupIssue("This bucket has no active public address. In Cloudflare R2 Settings, enable the Public Development URL or set up a custom domain, then try again.")
        }
        self.bucket = bucket
        buckets = []
        managedHost = host
        // R2 lists its attached domains, not other gateways that may serve the bucket.
        self.domains = domains
    }

    private func progress(_ text: String) { result(.progress, text) }

    private func result(_ kind: WorkspaceStatus.Kind, _ text: String) {
        if let operationID { statusSlot.update(operationID, kind, text) }
    }

    private func run(_ status: String, committing: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, !uploads.isBusy else { return }
        let slot = statusSlot
        let id = slot.show(.progress, status)
        operationID = id
        self.committing = committing
        busy = true
        work = Task { [weak self] in
            guard let self else { return }
            defer {
                slot.finishProgress(id)
                operationID = nil
                self.committing = false
                busy = false
                work = nil
            }
            do {
                try Task.checkCancellation()
                try await action()
            } catch {
                if !R2Issue.isCancellation(error) {
                    slot.update(id, error is RequestPageRetentionWarning ? .warning : .error, error.localizedDescription)
                }
                clearSelection()
            }
        }
    }

    private func clearSelection() {
        accounts = []; buckets = []; domains = []
        choosingSharingBucket = false
        account = nil; bucket = nil
        managedHost = nil
        setup = nil
        retentionReview = nil
    }
}
