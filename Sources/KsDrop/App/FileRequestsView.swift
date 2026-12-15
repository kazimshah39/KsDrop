import SwiftUI

@MainActor
struct FileRequestsView: View {
    let uploads: UploadController
    @Bindable var requests: FileRequestController
    let cloudflare: CloudflareConnectionFlow
    @Binding var sheet: Sheet?
    let openConnection: () -> Void

    enum Sheet: String, Identifiable {
        case newRequest, settings, expired, downloads
        var id: Self { self }
    }

    private var settingUp: Bool { cloudflare.purpose == .requests && (cloudflare.busy || cloudflare.choosing) }
    private var canCreate: Bool { !settingUp && requests.available(for: uploads.connection) }
    private var checkingPage: Bool { cloudflare.purpose == .requestPage && cloudflare.busy }
    private var connectionBusy: Bool { uploads.isConnecting || cloudflare.busy || cloudflare.choosing || cloudflare.editingRetention }
    private var settingsBusy: Bool { uploads.isBusy || requestBusy }
    private var requestBusy: Bool { requests.isCreating || requests.working != nil || connectionBusy }
    private var checkingSettings: Bool { settingUp || checkingPage }
    @State private var title = ""
    @State private var duration = 0
    @State private var megabytes = 0
    @State private var fileCount = 0
    @State private var openingStatus: WorkspaceStatus?
    @State private var downloadEntry: FileRequestJournal.Entry?
    @FocusState private var titleFocused: Bool

    private var sheetStatus: WorkspaceStatus? {
        if let error = requests.intakeError ?? requests.loadError { return .passiveError(error) }
        let status = requests.feedback.current
        return status == openingStatus ? nil : status
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let connection = uploads.connection {
                    if canCreate {
                        requestButtons
                    } else if sheet == nil, settingUp || (requests.intakeError == nil && requests.loadError == nil) {
                        if !settingUp, requests.repairableIntake(for: connection) != nil {
                            repairNotice
                        } else {
                            setupSection
                        }
                    }
                    requestHistory(connection)
                } else {
                    Button("Connect Cloudflare…", action: openConnection).buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .sheet(item: $sheet) { panel in
            if let connection = uploads.connection {
                switch panel {
                case .newRequest: newRequestSheet(connection)
                case .settings: requestSettingsSheet(connection)
                case .expired, .downloads: requestFilesSheet(connection, panel: panel)
                }
            }
        }
        .onChange(of: uploads.connection) {
            downloadEntry = nil
            sheet = nil
        }
    }

    private var requestButtons: some View {
        HStack(spacing: 8) {
            Button("New Request…", systemImage: "plus") {
                title = ""
                duration = requests.duration
                megabytes = requests.megabytes
                fileCount = requests.fileCount
                open(.newRequest)
            }
            .buttonStyle(.borderedProminent)
            Spacer()
            Button("Request Settings…") { open(.settings) }
                .buttonStyle(.bordered)
        }
        .disabled(requestBusy)
    }

    private func open(_ panel: Sheet) {
        downloadEntry = nil
        openingStatus = requests.feedback.current
        sheet = panel
    }

    private var setupSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if settingUp {
                Button("Cancel") { cloudflare.cancel() }
            } else {
                Text("Received files stay in a private R2 bucket. KsDrop puts the upload page and agent helper on your selected public bucket address.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let address = uploads.connection?.domain {
                    Text(address).font(.callout).foregroundStyle(.secondary)
                }
                Button("Enable File Requests") { cloudflare.start(.requests) }
                    .buttonStyle(.borderedProminent)
                    .disabled(settingsBusy)
            }
        }
    }

    private func newRequestSheet(_ connection: R2Connection) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            sheetTitle("New Request")
            VStack(alignment: .leading, spacing: 12) {
                TextField("Title (optional)", text: $title)
                    .focused($titleFocused)
                requestOptions(duration: $duration, megabytes: $megabytes, fileCount: $fileCount)
            }
            .disabled(requestBusy)
            WorkspaceStatusMessage(status: sheetStatus, announcesResults: sheetStatus?.kind != .success)
            HStack {
                Spacer()
                Button("Cancel") { sheet = nil }
                    .keyboardShortcut(.cancelAction)
                    .disabled(requests.isCreating)
                Button("Create & Copy Link") {
                    Task {
                        if await requests.create(using: connection, title: title, duration: duration, megabytes: megabytes, fileCount: fileCount),
                           sheet == .newRequest {
                            sheet = nil
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(requestBusy || !canCreate)
            }
        }
        .padding(20)
        .frame(width: 432)
        .defaultFocus($titleFocused, true)
        .interactiveDismissDisabled(requests.isCreating)
    }

    private var repairNotice: some View {
        GroupBox {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Upload page needs attention", systemImage: "exclamationmark.circle").fontWeight(.medium)
                    Text("Open Request Settings to check the page before creating new links.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Request Settings…") { open(.settings) }
                    .buttonStyle(.borderedProminent)
                    .disabled(requestBusy)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func requestSettingsSheet(_ connection: R2Connection) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            sheetTitle("Request Settings")
            VStack(alignment: .leading, spacing: 8) {
                Text("Defaults for new links").fontWeight(.medium)
                requestOptions(duration: $requests.duration, megabytes: $requests.megabytes, fileCount: $requests.fileCount)
            }
            .disabled(checkingSettings)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Upload page and agent helper").fontWeight(.medium)
                Text(canCreate && !requests.agentAvailable(for: connection) && !checkingSettings
                     ? "Browser links work. Check & Repair can enable the agent command at \(connection.domain ?? "the public bucket address")."
                     : "Check & Repair restores missing sender files at \(connection.domain ?? "the public bucket address").")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Check & Repair") { cloudflare.checkAndRepairRequestPage(connection) }
                        .disabled(requests.repairableIntake(for: connection) == nil)
                    Button("Recheck Private Storage…") { cloudflare.start(.requests) }
                }
                .disabled(settingsBusy)
            }
            WorkspaceStatusMessage(status: sheetStatus, announcesResults: true)
            HStack {
                Spacer()
                if checkingSettings {
                    Button("Cancel Check") { cloudflare.cancel() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Done") { sheet = nil }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 432)
        .interactiveDismissDisabled(checkingSettings)
    }

    private func sheetTitle(_ title: String) -> some View {
        Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private func requestTimeline<Content: View>(for connection: R2Connection,
                                               @ViewBuilder content: @escaping (FileRequestController.RequestGroups, Date) -> Content) -> some View {
        let entries = requests.entries(for: connection)
        let now = Date.now
        let expiryDates = Set(entries.map(\.request.expiryDate).filter { $0 > now }).sorted()
        // Use local expiry instants only; this does not check R2 or modify history.
        return TimelineView(.explicit([now] + expiryDates)) { tick in
            let date = max(Date.now, tick.date)
            content(FileRequestController.RequestGroups(entries: entries, now: date), date)
        }
    }

    private func requestHistory(_ connection: R2Connection) -> some View {
        requestTimeline(for: connection) { groups, date in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Active requests").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if !groups.expired.isEmpty {
                        Button("Expired (\(groups.expired.count))", systemImage: "clock") { open(.expired) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel("Expired requests (\(groups.expired.count))")
                            .help("View expired requests")
                    }
                }
                if groups.active.isEmpty {
                    Text(groups.expired.isEmpty && canCreate ? "Create a link to ask someone for files." : "No active requests.")
                        .foregroundStyle(.secondary)
                } else {
                    requestRows(groups.active, connection: connection, now: date)
                }
            }
        }
    }

    private func requestFilesSheet(_ connection: R2Connection, panel: Sheet) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let entry = downloadEntry {
                sheetTitle("Download Received Files")
                Text(entry.request.label).foregroundStyle(.secondary).lineLimit(1).help(entry.request.label)
                receivedFiles(entry, connection: connection)
            } else {
                sheetTitle("Expired Requests")
                requestTimeline(for: connection) { groups, date in
                    if groups.expired.isEmpty {
                        Text("No expired requests.").foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            requestRows(groups.expired, connection: connection, now: date)
                                .padding(.trailing, 8)
                        }
                    }
                }
            }
            WorkspaceStatusMessage(status: sheetStatus, announcesResults: true)
            HStack {
                if panel == .expired, downloadEntry != nil {
                    Button("Back to Expired Requests") { downloadEntry = nil }
                }
                Spacer()
                Button("Done") { sheet = nil }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.borderedProminent)
            }
            .disabled(requests.working != nil)
        }
        .padding(20)
        .frame(width: 500, height: 360)
        .interactiveDismissDisabled(requests.working != nil)
    }

    private func receivedFiles(_ entry: FileRequestJournal.Entry, connection: R2Connection) -> some View {
        let files = requests.statuses[entry.id]?.files ?? [:]
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(files.keys.sorted(), id: \.self) { slot in
                    if let file = files[slot] {
                        Divider()
                        HStack(spacing: 12) {
                            Text(file.filename).lineLimit(1).truncationMode(.middle).help(file.filename)
                            Spacer()
                            rowButton("Download File", icon: "arrow.down.to.line", help: "Download \(file.filename)") {
                                Task { await requests.download(entry, slot: slot, connection: connection) }
                            }
                            .accessibilityLabel("Download \(file.filename)")
                        }
                        .padding(.vertical, 8)
                    }
                }
            }
            .padding(.trailing, 8)
        }
        .disabled(requestBusy)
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
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.request.label).fontWeight(.medium).lineLimit(1)
                            .help(entry.request.label)
                        Text(status.label(limit: entry.request.fileCount)).font(.callout)
                        Text("Created \(created)")
                            .font(.caption).foregroundStyle(.secondary)
                            .help(expiryLabel)
                            .accessibilityHint(expiryLabel)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    rowActions(entry, connection: connection, status: status, expired: expired)
                }
                .padding(.vertical, 8)
            }
        }
    }

    private func rowActions(_ entry: FileRequestJournal.Entry, connection: R2Connection, status: FileRequestController.Status, expired: Bool) -> some View {
        HStack(spacing: 4) {
            if !expired, requests.canCopyPage(entry, for: connection) {
                rowButton("Copy Link", icon: "link") { requests.copyLink(entry, connection: connection) }
                if requests.agentAvailable(for: connection) {
                    rowButton("Copy Agent Command", icon: "terminal") {
                        requests.copyLink(entry, connection: connection, asAgentCommand: true)
                    }
                }
            }
            rowButton("Check for Files", icon: "arrow.clockwise") {
                Task { await requests.refresh(entry, connection: connection) }
            }
            if let slot = status.files.keys.first, status.files.count == 1 {
                rowButton("Download File", icon: "arrow.down.to.line", help: status.files[slot].map { "Download \($0.filename)" }) {
                    Task { await requests.download(entry, slot: slot, connection: connection) }
                }
            } else if status.files.count > 1 {
                rowButton("Choose a File to Download", icon: "arrow.down.to.line") {
                    if sheet != .expired { open(.downloads) }
                    downloadEntry = entry
                }
            }
        }
        .controlSize(.small)
        .fixedSize()
        .disabled(requestBusy)
    }

    private func rowButton(_ title: String, icon: String, help: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) { rowIcon(title, icon: icon) }
            .buttonStyle(.bordered)
            .help(help ?? title)
    }

    private func rowIcon(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon).labelStyle(.iconOnly).frame(width: 18, height: 18)
    }

    private func requestOptions(duration: Binding<Int>, megabytes: Binding<Int>, fileCount: Binding<Int>) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("Expires in").accessibilityHidden(true)
                expiryPicker(selection: duration).labelsHidden()
            }
            GridRow {
                Text("Max files").accessibilityHidden(true)
                countPicker(selection: fileCount).labelsHidden()
            }
            GridRow {
                Text("Size per file").accessibilityHidden(true)
                sizePicker(selection: megabytes).labelsHidden()
            }
        }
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
