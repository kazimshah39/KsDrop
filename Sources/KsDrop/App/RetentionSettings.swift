import SwiftUI

@MainActor
struct RetentionSettings: View {
    let flow: CloudflareConnectionFlow

    var body: some View {
        GroupBox("Retention") {
            VStack(alignment: .leading, spacing: 10) {
                bucketRow("Public uploads", target: flow.publicRetentionTarget, fallback: "Connect a public bucket first.")
                Divider()
                bucketRow("Private received files", target: flow.privateRetentionTarget, fallback: "Enable File Requests first.")
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func bucketRow(_ title: String, target: R2RetentionTarget?, fallback: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(target?.bucket ?? fallback).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let target {
                    if let summary = flow.retentionSummary(for: target) {
                        Text(summary.selection.label).font(.callout.weight(.medium))
                        Text("Checked \(summary.checkedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                        if summary.otherDeletionRules {
                            Text("Other deletion rules also apply.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Rules not checked on this Mac.").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if let target {
                HStack {
                    Button("Check Rules") { flow.openRetention(target, editing: false) }
                        .accessibilityLabel("Check retention rules for \(title)")
                        .disabled(!flow.canOpenSheet)
                    Button("Edit…") { flow.openRetentionEditor(target) }
                        .accessibilityLabel("Edit retention for \(title)")
                        .disabled(!flow.canOpenSheet)
                }
                .fixedSize()
            }
        }
    }
}

@MainActor
struct RetentionSheet: View {
    let target: R2RetentionTarget
    let uploads: UploadController
    let flow: CloudflareConnectionFlow
    @State private var openingStatus: WorkspaceStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Retention").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(target.isPrivate ? "Private received files" : "Public uploads").font(.headline)
            Text(target.bucket).foregroundStyle(.secondary).textSelection(.enabled)
            if let review = flow.retentionReview {
                RetentionEditor(review: review, flow: flow, uploads: uploads, status: status)
            } else {
                WorkspaceStatusMessage(status: status, announcesResults: flow.sheet != nil)
                HStack {
                    Spacer()
                    Button("Cancel") { flow.closeSheet() }.keyboardShortcut(.cancelAction)
                    if !flow.busy {
                        Button("Check Rules Again") { flow.openRetention(target, editing: true) }
                            .buttonStyle(.borderedProminent)
                            .disabled(uploads.isBusy)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .interactiveDismissDisabled(flow.committing)
        .task {
            openingStatus = flow.connectionStatus.current
            flow.openRetention(target, editing: true)
        }
    }

    private var status: WorkspaceStatus? {
        let current = flow.connectionStatus.current
        return current == openingStatus ? nil : current
    }
}

@MainActor
private struct RetentionEditor: View {
    let review: CloudflareConnectionFlow.RetentionReview
    let flow: CloudflareConnectionFlow
    let uploads: UploadController
    let status: WorkspaceStatus?
    @State private var draft: R2Retention

    init(review: CloudflareConnectionFlow.RetentionReview, flow: CloudflareConnectionFlow, uploads: UploadController,
         status: WorkspaceStatus?) {
        self.review = review
        self.flow = flow
        self.uploads = uploads
        self.status = status
        _draft = State(initialValue: review.policy.selection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Automatic deletion", selection: $draft) {
                ForEach(R2Retention.allCases, id: \.self) { Text($0.label).tag($0) }
            }.fixedSize().disabled(flow.busy)
            if draft != .none {
                Text(review.target.isPrivate
                     ? "This applies to received files, including ones already in the bucket. It can permanently delete those files but does not change when upload links expire."
                     : "This applies to the whole bucket, including existing files and uploads made outside KsDrop. It can permanently delete files, disable new File Requests, and break existing request links.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if review.policy.otherDeletionRules {
                Text("Other deletion rules stay active and may delete files sooner.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            WorkspaceStatusMessage(status: status, announcesResults: flow.sheet != nil)
            HStack {
                Spacer()
                Button("Cancel") { flow.closeSheet() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(flow.committing)
                Button(draft == .none && review.policy.selection != .none ? "Remove KsDrop Rule" : "Save Rule") {
                    flow.saveRetention(draft)
                }
                .buttonStyle(.borderedProminent)
                .disabled(flow.busy || uploads.isBusy || draft == review.policy.selection)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
