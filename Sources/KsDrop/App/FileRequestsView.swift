import SwiftUI

@MainActor
struct FileRequestsView: View {
    let uploads: UploadController
    @Bindable var requests: FileRequestController
    @Environment(\.openURL) private var openURL
    @State private var title = ""
    @State private var duration: Int?
    @State private var megabytes: Int?
    @State private var showDefaults = false
    @State private var certifiedConnection: R2Connection?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let connection = uploads.connection {
                    if requests.available(for: connection) {
                        newRequest(connection)
                    } else {
                        setup(connection)
                    }
                    defaultsSection
                    if let message = requests.loadError ?? requests.error {
                        Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    } else if let feedback = requests.copyFeedback {
                        Text(feedback).font(.callout).foregroundStyle(.secondary)
                    }
                    recent(connection)
                } else {
                    Text("Connect Cloudflare R2 to create file requests.").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }

    private func setup(_ connection: R2Connection) -> some View {
        let checks = requests.setupChecks(for: connection)
        let bucketSettings = URL(string: "https://dash.cloudflare.com/\(connection.accountID)/r2/default/buckets/\(connection.bucket)/settings")!
        return GroupBox("One-time setup") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. Keep received files private").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("Block reads to /_ksdrop-incoming/ on every public route and turn off the bucket’s public r2.dev URL.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Copy Block Rule & Open Security Rules") {
                            let host = URL(string: connection.domain)?.host ?? connection.domain
                            copy("""
                            (http.host eq "\(host)" and starts_with(http.request.uri.path, "/_ksdrop-incoming/"))
                            """)
                            openURL(URL(string: "https://dash.cloudflare.com/?to=/:account/:zone/security/security-rules")!)
                        }
                        Link("Block Rule Guide", destination: URL(string: "https://developers.cloudflare.com/waf/custom-rules/create-dashboard/")!)
                    }
                    Text("Use the Block action. Repeat for other public domains.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("I’ve blocked public reads on all routes and turned off r2.dev", isOn: Binding(
                        get: { certifiedConnection == connection },
                        set: { certifiedConnection = $0 ? connection : nil }
                    ))
                    .disabled(requests.verifying)
                    setupStatus(checks?.privacy, success: "Configured public domain blocks reads.")
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("2. Allow browser uploads").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("Add the copied rule under CORS Policy. Keep any existing rules.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Copy Rule & Open Bucket Settings") {
                        copy(Self.corsRule)
                        openURL(bucketSettings)
                    }
                    setupStatus(checks?.browserUploads, success: "R2 allows uploads from the request page.")
                }
                HStack {
                    Spacer()
                    Button(requests.verifying ? "Checking…" : "Check Setup") {
                        let confirmedPrivacy = certifiedConnection == connection
                        Task { await requests.verify(connection, confirmedPrivacy: confirmedPrivacy) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(certifiedConnection != connection || requests.verifying || uploads.isConnecting)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }

    @ViewBuilder private func setupStatus(_ check: FileRequestSetupChecks.Check?, success: String) -> some View {
        switch check {
        case .passed:
            Label(success, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
        case .needsAttention(let message):
            Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case nil:
            EmptyView()
        }
    }

    private func newRequest(_ connection: R2Connection) -> some View {
        GroupBox("New request") {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Title (optional)", text: $title)
                HStack {
                    expiryPicker(selection: Binding(get: { duration ?? requests.duration }, set: { duration = $0 }))
                    sizePicker(selection: Binding(get: { megabytes ?? requests.megabytes }, set: { megabytes = $0 }))
                    Spacer()
                }
                HStack {
                    Text("One file. R2 retention still applies.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Create & Copy Link") {
                        do {
                            try requests.create(using: connection, title: title, duration: duration, megabytes: megabytes)
                            title = ""
                            duration = nil
                            megabytes = nil
                        } catch { requests.show(error) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(uploads.isConnecting)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var defaultsSection: some View {
        DisclosureGroup("Defaults for the menu-bar shortcut", isExpanded: $showDefaults) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    expiryPicker(selection: $requests.duration)
                    sizePicker(selection: $requests.megabytes)
                    Spacer()
                }
                if requests.available(for: uploads.connection) {
                    Button("Recheck Cloudflare Setup…") {
                        certifiedConnection = nil
                        requests.resetProtection()
                    }.buttonStyle(.link)
                }
            }.padding(.top, 6)
        }
    }

    private func recent(_ connection: R2Connection) -> some View {
        let entries = requests.entries(for: connection)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Recent requests").font(.headline).accessibilityAddTraits(.isHeader)
            if entries.isEmpty {
                Text("No file requests yet.").foregroundStyle(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.request.label).fontWeight(.medium).lineLimit(1)
                            let status = requests.statuses[entry.id] ?? (entry.request.isExpired ? .expired : .waiting)
                            Text(status.label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if case .received = requests.statuses[entry.id] {
                            Button("Download") { Task { await requests.download(entry, connection: connection) } }
                                .disabled(requests.working != nil || uploads.isConnecting)
                        }
                        Menu {
                            if !entry.request.isExpired && requests.available(for: connection) && entry.keyID == connection.accessKeyID {
                                Button("Copy Link") { requests.copyLink(entry, connection: connection, command: false) }
                                Button("Copy Upload Command") { requests.copyLink(entry, connection: connection, command: true) }
                            }
                            Button("Refresh Status") { Task { await requests.refresh(entry, connection: connection) } }
                                .disabled(requests.working != nil || uploads.isConnecting)
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Actions for \(entry.request.label)")
                        if requests.working == entry.id { ProgressView().controlSize(.small) }
                    }.padding(.vertical, 8)
                }
            }
        }
    }

    private func expiryPicker(selection: Binding<Int>) -> some View {
        Picker("Expires in", selection: selection) {
            Text("15 minutes").tag(900)
            Text("1 hour").tag(3_600)
            Text("24 hours").tag(86_400)
        }.fixedSize()
    }

    private func sizePicker(selection: Binding<Int>) -> some View {
        Picker("File limit", selection: selection) {
            ForEach(FileRequest.sizes, id: \.self) { Text("\($0) MB").tag($0) }
        }
        .fixedSize()
        .help("Checked by the upload page and before download, not enforced by R2.")
    }

    private static let corsRule = """
    [
      {
        "AllowedOrigins": ["\(FileRequestController.pageOrigin)"],
        "AllowedMethods": ["PUT"],
        "AllowedHeaders": ["content-type", "if-none-match", "content-disposition"],
        "MaxAgeSeconds": 3600
      }
    ]
    """
}
