import SwiftUI

@MainActor
struct FileRequestsView: View {
    let uploads: UploadController
    @Bindable var requests: FileRequestController
    let openConnection: () -> Void
    @State private var title = ""
    @State private var duration: Int?
    @State private var megabytes: Int?
    @State private var showDefaults = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let connection = uploads.connection {
                    if requests.available(for: connection) {
                        newRequest(connection)
                    } else {
                        Button("Set Up File Requests…", action: openConnection).buttonStyle(.borderedProminent)
                    }
                    defaultsSection
                    if let message = requests.loadError ?? requests.error {
                        Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    } else if let feedback = requests.copyFeedback {
                        Text(feedback).font(.callout).foregroundStyle(.secondary)
                    }
                    recent(connection)
                } else {
                    Button("Connect Cloudflare…", action: openConnection).buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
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
                    Button("Manage Cloudflare Setup…", action: openConnection).buttonStyle(.link)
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
}
