import AppKit
import SwiftUI

@MainActor
struct UploadPanel: View {
    let controller: UploadController
    let uploadClipboard: () -> Void

    let openWorkspace: (WorkspaceWindow.Section) -> Void
    var fileRequestsReady: () -> Bool = { false }
    var requestInProgress: () -> Bool = { false }
    var requestActionBlocked: () -> Bool = { false }
    var copyFileRequest: () async -> Bool = { false }
    @State private var creatingRequest = false
    var connectCloudflare: () -> Void = {}
    @State private var requestCopied = false
    @State private var requestFeedbackTask: Task<Void, Never>?
    @State private var copiedUploadID: UUID?
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header.padding(.horizontal, 12)
            if controller.connection == nil {
                Button("Connect Cloudflare…", action: connectCloudflare)
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .padding(.horizontal, 12)
            } else {
                pasteButton.padding(.horizontal, 12)
            }
            ScrollView {
                details
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            Group {
                switch controller.phase {
                case let .preparing(name, isFolder):
                    activeUpload(name: name, fraction: nil, isFinishing: false, isCreatingZIP: isFolder)
                case let .uploading(name, fraction, finishing): activeUpload(name: name, fraction: fraction, isFinishing: finishing)
                case .idle: EmptyView()
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .padding(.top, 8)
        .frame(width: 320, height: 300, alignment: .top)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let issue = controller.inputIssue { failureRow(issue) }
            if !controller.waiting.isEmpty { waitingUploads }
            if !controller.failures.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    sectionLabel("Failed uploads")
                    ForEach(controller.failures) { failure in failureRow(failure) }
                }
            }
            recentUploads
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 4) {
            Text("KsDrop").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            let ready = fileRequestsReady()
            if creatingRequest || requestInProgress() {
                ProgressView().controlSize(.mini)
                    .frame(width: 23, height: 23)
                    .accessibilityLabel("Creating request link")
                    .help("Creating request link…")
            } else {
                iconButton(ready ? (requestCopied ? "Request link copied" : "Copy File Request Link") : "Set Up File Requests",
                           icon: requestCopied && ready ? "checkmark" : "tray.and.arrow.down", action: requestLink)
                    .disabled(requestActionBlocked() || controller.isConnecting)
            }
            iconButton("Settings", icon: "gearshape") { openWorkspace(.general) }
            iconButton("Quit KsDrop", icon: "power") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 2)
    }

    private func requestLink() {
        guard !creatingRequest else { return }
        creatingRequest = true
        requestFeedbackTask?.cancel()
        requestCopied = false
        Task { @MainActor in
            defer { creatingRequest = false }
            guard await copyFileRequest() else { return }
            requestCopied = true
            requestFeedbackTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { requestCopied = false }
            }
        }
    }

    private var pasteButton: some View {
        Button(action: uploadClipboard) {
            HStack(spacing: 8) {
                Label("Paste and upload", systemImage: "clipboard")
                Spacer()
                Text("⌘U").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .help("Upload one file, folder, or image from the clipboard (⌘U). Folders become ZIPs. \(FolderArchive.exclusions)")
    }

    private var recentUploads: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionLabel("Recent uploads")
            ForEach(controller.recentUploads) { upload in
                HStack(spacing: 8) {
                    Image(systemName: "link").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(upload.name).font(.subheadline).lineLimit(1).truncationMode(.middle).help(upload.name)
                    Spacer(minLength: 4)
                    iconButton(copiedUploadID == upload.id ? "Link copied" : "Copy link for \(upload.name)",
                               icon: copiedUploadID == upload.id ? "checkmark" : "document.on.document") {
                        controller.copyLink(for: upload)
                        showCopied(upload.id)
                    }
                }
                .padding(.leading, 4)
                .frame(height: 25)
            }
        }
    }

    private func showCopied(_ id: UUID) {
        copiedUploadID = id
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copiedUploadID = nil }
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func activeUpload(name: String, fraction: Double?, isFinishing: Bool, isCreatingZIP: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle).help(name)
                Spacer(minLength: 2)
                Button("Cancel") { controller.cancel() }
                    .controlSize(.small)
                    .disabled(controller.isCancelling)
            }
            HStack {
                Text(controller.isCancelling ? "Cancelling…" : isFinishing ? "Finishing…" : fraction.map { "Uploading · \(Int($0 * 100))%" } ?? (isCreatingZIP ? "Creating ZIP…" : "Preparing file…"))
                    .monospacedDigit()
                Spacer()
                if !controller.waiting.isEmpty { Text("\(controller.waiting.count) waiting") }
            }
            .font(.caption).foregroundStyle(.secondary)
            if let fraction {
                ProgressView(value: fraction).controlSize(.small)
                if controller.activeLink != nil {
                    HStack(spacing: 4) {
                        if controller.activeLinkCopied {
                            Text("Link copied").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 2)
                        iconButton("Copy link early", icon: "document.on.document") { controller.copyActiveLink() }
                            .disabled(controller.isCancelling)
                    }
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private var waitingUploads: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionLabel("Waiting (\(controller.waiting.count))")
            ForEach(controller.waiting) { item in
                HStack(spacing: 6) {
                    Image(systemName: "clock").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(item.name).font(.subheadline).lineLimit(1).truncationMode(.middle).help(item.name)
                    Spacer(minLength: 4)
                    iconButton("Remove \(item.name) from queue", icon: "xmark") {
                        controller.removeWaiting(id: item.id)
                    }
                }
            }
        }
    }

    private func failureRow(_ failure: UploadController.Failure) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).accessibilityHidden(true)
                Text(failure.name ?? "Couldn’t add upload").font(.subheadline.weight(.medium))
                    .lineLimit(1).truncationMode(.middle).help(failure.name ?? failure.message)
                Spacer(minLength: 4)
                if failure.canRetry {
                    Button("Retry") { controller.retry(id: failure.id) }.controlSize(.small)
                }
                iconButton("Dismiss error", icon: "xmark") { controller.dismissFailure(id: failure.id) }
            }
            Text(failure.message).font(.caption).foregroundStyle(.secondary)
                .lineLimit(3).help(failure.message)
        }
    }

    private func iconButton(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12, weight: .medium))
                .frame(width: 23, height: 23).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel(label)
        .help(label)
    }
}
