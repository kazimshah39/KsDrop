import SwiftUI

@MainActor
struct FileRequestsView: View {
    let uploads: UploadController
    @Bindable var requests: FileRequestController
    let cloudflare: CloudflareConnectionFlow
    let openConnection: () -> Void

    private var settingUp: Bool { cloudflare.purpose == .requests && (cloudflare.busy || cloudflare.choosing) }
    private var canCreate: Bool { !settingUp && requests.available(for: uploads.connection) }
    private var checkingPage: Bool { cloudflare.purpose == .requestPage && cloudflare.busy }
    private var connectionBusy: Bool { uploads.isConnecting || cloudflare.busy || cloudflare.choosing || cloudflare.editingRetention }
    private var settingsBusy: Bool { uploads.isBusy || requestBusy }
    private var requestBusy: Bool { requests.isCreating || requests.working != nil || connectionBusy }
    @State private var title = ""
    @State private var duration: Int?
    @State private var megabytes: Int?
    @State private var fileCount: Int?
    @State private var showSettings = false
    @State private var showExpired = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let connection = uploads.connection {
                    if settingUp {
                        setupSection
                    } else if canCreate {
                        newRequest(connection)
                    } else if requests.repairableIntake(for: connection) != nil {
                        repairNotice(connection)
                    } else if requests.intakeError == nil, requests.loadError == nil {
                        setupSection
                    }
                    recent(connection)
                    requestSettings(connection)
                } else {
                    Button("Connect Cloudflare…", action: openConnection).buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }

    private var setupSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if settingUp {
                Button("Cancel") { cloudflare.cancel() }
            } else {
                Text("Received files stay in a private R2 bucket. Your public links stay unchanged.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Enable File Requests") { cloudflare.start(.requests) }
                    .buttonStyle(.borderedProminent)
                    .disabled(settingsBusy)
            }
        }
    }

    private func newRequest(_ connection: R2Connection) -> some View {
        GroupBox("New request") {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Title (optional)", text: $title)
                requestOptions(
                    duration: Binding(get: { duration ?? requests.duration }, set: { duration = $0 }),
                    megabytes: Binding(get: { megabytes ?? requests.megabytes }, set: { megabytes = $0 }),
                    fileCount: Binding(get: { fileCount ?? requests.fileCount }, set: { fileCount = $0 })
                )
                HStack {
                    Spacer()
                    Button("Create & Copy Link") {
                        Task {
                            guard await requests.create(using: connection, title: title, duration: duration, megabytes: megabytes, fileCount: fileCount) else { return }
                            title = ""
                            duration = nil
                            megabytes = nil
                            fileCount = nil
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(requestBusy)
    }

    private func repairNotice(_ connection: R2Connection) -> some View {
        GroupBox {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Upload page needs attention", systemImage: "exclamationmark.circle").fontWeight(.medium)
                    Text("Check the page before creating new links.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                repairButton(connection, prominent: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func repairButton(_ connection: R2Connection, prominent: Bool = false) -> some View {
        let check = Button("Check & Repair") { cloudflare.checkAndRepairRequestPage(connection) }
            .accessibilityLabel("Check and repair upload page")
            .help("Verify the page senders open and restore it if it’s missing.")
            .disabled(settingsBusy)
        return Group {
            if checkingPage {
                Button("Cancel") { cloudflare.cancel() }
            } else if prominent {
                check.buttonStyle(.borderedProminent)
            } else {
                check
            }
        }.fixedSize()
    }

    private func requestSettings(_ connection: R2Connection) -> some View {
        DisclosureGroup("Request settings", isExpanded: $showSettings) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Defaults for new links").fontWeight(.medium)
                requestOptions(duration: $requests.duration, megabytes: $requests.megabytes, fileCount: $requests.fileCount)
                if canCreate {
                    Divider().padding(.vertical, 2)
                    HStack {
                        Text("Upload page")
                        Spacer()
                        repairButton(connection)
                    }
                }
                if !settingUp, requests.repairableIntake(for: connection) != nil {
                    Button("Recheck Private Storage…") { cloudflare.start(.requests) }
                        .buttonStyle(.link).disabled(settingsBusy)
                }
            }.padding(.top, 8)
        }
    }

    private func recent(_ connection: R2Connection) -> some View {
        let entries = requests.entries(for: connection)
        let now = Date.now
        let expiryDates = Set(entries.map(\.request.expiryDate).filter { $0 > now }).sorted()
        // Use local expiry instants only; this does not check R2 or modify history.
        return TimelineView(.explicit([now] + expiryDates)) { tick in
            let date = max(Date.now, tick.date)
            let groups = FileRequestController.RequestGroups(entries: entries, statuses: requests.statuses, now: date)
            VStack(alignment: .leading, spacing: 8) {
                Text("Recent requests").font(.headline).accessibilityAddTraits(.isHeader)
                if groups.recent.isEmpty {
                    Text(entries.isEmpty ? (canCreate ? "Create a link to ask someone for files." : "No file requests yet.") : "No current requests.")
                        .foregroundStyle(.secondary)
                } else {
                    requestRows(groups.recent, connection: connection, now: date)
                }
                if !groups.expired.isEmpty {
                    DisclosureGroup("Expired requests (\(groups.expired.count))", isExpanded: $showExpired) {
                        requestRows(groups.expired, connection: connection, now: date)
                            .padding(.top, 4)
                    }
                }
            }
        }
    }

    private func requestRows(_ entries: [FileRequestJournal.Entry], connection: R2Connection, now: Date) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(entries) { entry in
                Divider()
                let expired = entry.request.hasExpired(at: now)
                let status = requests.displayStatus(for: entry, now: now)
                let created = entry.request.creationDate.formatted(date: .abbreviated, time: .standard)
                let expiry = entry.request.expiryDate.formatted(date: .abbreviated, time: .standard)
                let expiryLabel = expired ? "Link expired \(expiry)" : "Link expires \(expiry)"
                let info = VStack(alignment: .leading, spacing: 4) {
                    Text(entry.request.label).fontWeight(.medium).lineLimit(1)
                        .help(entry.request.label)
                    Text(status.label(limit: entry.request.fileCount)).font(.callout)
                    Text("Created \(created)")
                        .font(.caption).foregroundStyle(.secondary)
                        .help(expiryLabel)
                        .accessibilityHint(expiryLabel)
                }
                let actions = rowActions(entry, connection: connection, status: status, expired: expired)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        info.frame(minWidth: 164, alignment: .leading)
                        Spacer(minLength: 0)
                        actions
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        info
                        actions
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            }
        }
    }

    private func rowActions(_ entry: FileRequestJournal.Entry, connection: R2Connection, status: FileRequestController.Status, expired: Bool) -> some View {
        HStack(spacing: 6) {
            if !expired, requests.canCopyPage(entry, for: connection) {
                Button("Copy Link") { requests.copyLink(entry, connection: connection) }
                    .help("Copy the link to share with the sender.")
            }
            Button("Check for Files") { Task { await requests.refresh(entry, connection: connection) } }
                .help("Check this request for files in private storage.")
            if let slot = status.files.keys.first, status.files.count == 1 {
                Button("Download") { Task { await requests.download(entry, slot: slot, connection: connection) } }
                    .help(status.files[slot]?.filename ?? "Download received file")
            } else if status.files.count > 1 {
                Menu("Download") {
                    ForEach(status.files.keys.sorted(), id: \.self) { slot in
                        if let file = status.files[slot] {
                            Button("\(slot). \(file.filename)") { Task { await requests.download(entry, slot: slot, connection: connection) } }
                        }
                    }
                }
            }
            if !expired, requests.canCopy(entry, for: connection) {
                Menu {
                    if entry.request.fileCount == 1 {
                        Button("Copy Upload Command") { requests.copyLink(entry, connection: connection, commandSlot: 1) }
                    } else {
                        Menu("Copy Upload Command") {
                            ForEach(entry.request.slots, id: \.self) { slot in
                                Button("Slot \(slot)") { requests.copyLink(entry, connection: connection, commandSlot: slot) }
                            }
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel("More actions for \(entry.request.label)")
                .help("More actions")
            }
        }
        .fixedSize()
        .disabled(requestBusy)
    }

    private func requestOptions(duration: Binding<Int>, megabytes: Binding<Int>, fileCount: Binding<Int>) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                expiryPicker(selection: duration)
                sizePicker(selection: megabytes)
                countPicker(selection: fileCount)
            }
            VStack(alignment: .leading, spacing: 8) {
                expiryPicker(selection: duration)
                sizePicker(selection: megabytes)
                countPicker(selection: fileCount)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func countPicker(selection: Binding<Int>) -> some View {
        Picker("Max files", selection: selection) {
            ForEach(FileRequest.fileCounts, id: \.self) { Text("\($0)").tag($0) }
        }.fixedSize()
    }

    private func expiryPicker(selection: Binding<Int>) -> some View {
        Picker("Expires in", selection: selection) {
            Text("15 minutes").tag(900)
            Text("1 hour").tag(3_600)
            Text("24 hours").tag(86_400)
        }.fixedSize()
    }

    private func sizePicker(selection: Binding<Int>) -> some View {
        Picker("Size per file", selection: selection) {
            ForEach(FileRequest.sizes, id: \.self) { Text("\($0) MB").tag($0) }
        }
        .fixedSize()
        .help("Checked by the upload page and before download, not enforced by R2.")
    }
}
