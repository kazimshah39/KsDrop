import Foundation
import Observation

@MainActor @Observable
final class CloudflareConnectionFlow {
    private(set) var accounts: [CloudflareSetup.Account] = []
    private(set) var buckets: [CloudflareSetup.Bucket] = []
    private(set) var domains: [CloudflareSetup.Domain] = []
    private(set) var account: CloudflareSetup.Account?
    private(set) var bucket: CloudflareSetup.Bucket?
    private(set) var needsDevelopmentURLApproval = false
    private(set) var message: String?
    private(set) var error: String?
    @ObservationIgnored private var setup: CloudflareSetup?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private let signIn = CloudflareSignIn()
    private let uploads: UploadController
    private let requests: FileRequestController

    init(uploads: UploadController, requests: FileRequestController) {
        self.uploads = uploads
        self.requests = requests
    }

    var busy: Bool { message != nil }
    var choosing: Bool { !accounts.isEmpty || !buckets.isEmpty || !domains.isEmpty }

    func start() {
        guard !choosing else { return }
        run("Waiting for Cloudflare…") {
            let token = try await self.signIn.signIn()
            try Task.checkCancellation()
            let setup = CloudflareSetup(accessToken: token)
            self.setup = setup
            self.message = "Finding Cloudflare accounts…"
            let accounts = try await setup.accounts().filter { CloudflareSetup.validID($0.id) }
            try Task.checkCancellation()
            guard !accounts.isEmpty else { throw SetupIssue("No Cloudflare accounts were approved. Connect again and choose the account with your bucket.") }
            if accounts.count == 1, let account = accounts.first { try await self.loadBuckets(account, using: setup) }
            else { self.accounts = accounts }
        }
    }

    func choose(_ account: CloudflareSetup.Account) {
        guard let setup else { return }
        run("Finding R2 buckets…") { try await self.loadBuckets(account, using: setup) }
    }

    func choose(_ bucket: CloudflareSetup.Bucket) {
        guard let setup, let account else { return }
        run("Finding public domains…") { try await self.loadDomains(bucket, account: account, using: setup) }
    }

    func choose(_ domain: CloudflareSetup.Domain, allowDisableDevelopmentURL: Bool) {
        guard let setup, let account, let bucket, domains.contains(where: { $0.id == domain.id }) else { return }
        run("Setting up KsDrop…") {
            try await self.finish(.init(account: account, bucket: bucket, domain: domain), using: setup,
                                  allowDisableDevelopmentURL: allowDisableDevelopmentURL)
        }
    }

    func cancel() {
        work?.cancel()
        if work == nil { clearSelection() }
    }

    private func loadBuckets(_ account: CloudflareSetup.Account, using setup: CloudflareSetup) async throws {
        message = "Finding R2 buckets…"
        let buckets = try await setup.buckets(account)
        try Task.checkCancellation()
        guard !buckets.isEmpty else { throw SetupIssue("No R2 buckets found. Create an R2 bucket with a public custom domain, then connect again.") }
        self.account = account
        self.accounts = []
        if buckets.count == 1, let only = buckets.first {
            try await loadDomains(only, account: account, using: setup)
        } else { self.buckets = buckets }
    }

    private func loadDomains(_ bucket: CloudflareSetup.Bucket, account: CloudflareSetup.Account, using setup: CloudflareSetup) async throws {
        message = "Finding public domains…"
        async let publicDomains = setup.domains(account: account, bucket: bucket)
        async let development = setup.publicDevelopmentURL(account: account, bucket: bucket)
        let attached = try await publicDomains
        let publicDevelopment = try await development
        try Task.checkCancellation()
        let domains = attached.filter(\.canVerify)
        guard !domains.isEmpty else {
            if attached.contains(where: \.enabled) {
                throw SetupIssue("Cloudflare hasn’t activated this bucket’s public domain yet. Check its status in R2, then try again.")
            }
            throw SetupIssue("This bucket has no public custom domain. Connect a domain in R2, then try again.")
        }
        self.bucket = bucket
        buckets = []
        needsDevelopmentURLApproval = publicDevelopment
        // R2 lists its attached domains, not other gateways that may serve the bucket.
        self.domains = domains
    }

    private func finish(_ selection: CloudflareSetup.Selection, using setup: CloudflareSetup, allowDisableDevelopmentURL: Bool) async throws {
        // Stop new submits to the old bucket while the connection is being checked and saved.
        try uploads.beginConnectionSetup()
        defer { uploads.endConnectionSetup() }
        message = "Checking uploads and privacy…"
        let existing = try R2Keychain.load()
        if existing?.connection.accountID == selection.account.id && existing?.connection.bucket == selection.bucket.name {
            requests.clearSetup()
        }
        try await setup.provision(selection, allowDisableDevelopmentURL: allowDisableDevelopmentURL, existing: existing,
                                  origin: FileRequestController.pageOrigin) { [uploads, requests] saved in
            let stamp = try JSONEncoder().encode(saved.connection)
            try uploads.installConnection(saved)
            requests.recordAutomaticSetup(saved.connection, encoded: stamp)
        }
        clearSelection()
    }

    private func run(_ status: String, _ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, !uploads.isBusy else { return }
        message = status
        error = nil
        work = Task { [weak self] in
            guard let self else { return }
            defer { message = nil; work = nil }
            do {
                try Task.checkCancellation()
                try await action()
            }
            catch is CancellationError { clearSelection() }
            catch { self.error = error.localizedDescription; clearSelection() }
        }
    }

    private func clearSelection() {
        accounts = []; buckets = []; domains = []
        account = nil; bucket = nil
        needsDevelopmentURLApproval = false
        setup = nil
    }
}
