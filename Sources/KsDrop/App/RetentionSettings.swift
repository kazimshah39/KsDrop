import SwiftUI

@MainActor
struct RetentionSettings: View {
    let uploads: UploadController
    let flow: CloudflareConnectionFlow

    var body: some View {
        GroupBox("Retention") {
            VStack(alignment: .leading, spacing: 10) {
                if let review = flow.retentionReview {
                    RetentionEditor(review: review, flow: flow, uploads: uploads).id(review.target.bucket)
                } else if flow.purpose == .retention && flow.busy {
                    Button("Cancel") { flow.closeRetention() }
                } else {
                    bucketRow("Public uploads", target: flow.publicRetentionTarget, fallback: "Connect a public bucket first.")
                    Divider()
                    bucketRow("Private received files", target: flow.privateRetentionTarget, fallback: "Enable File Requests first.")
                }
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
                    Button("Edit…") { flow.openRetention(target) }
                        .accessibilityLabel("Edit retention for \(title)")
                }
                .fixedSize()
                .disabled(uploads.isBusy || flow.busy || flow.choosing)
            }
        }
    }
}

@MainActor
private struct RetentionEditor: View {
    let review: CloudflareConnectionFlow.RetentionReview
    let flow: CloudflareConnectionFlow
    let uploads: UploadController
    @State private var draft: R2Retention

    init(review: CloudflareConnectionFlow.RetentionReview, flow: CloudflareConnectionFlow, uploads: UploadController) {
        self.review = review
        self.flow = flow
        self.uploads = uploads
        _draft = State(initialValue: review.policy.selection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(review.target.isPrivate ? "Private received files" : "Public uploads").font(.headline)
            Text(review.target.bucket).foregroundStyle(.secondary).textSelection(.enabled)
            Picker("Automatic deletion", selection: $draft) {
                ForEach(R2Retention.allCases, id: \.self) { Text($0.label).tag($0) }
            }.fixedSize().disabled(flow.busy)
            if draft != .none {
                Text(review.target.isPrivate
                     ? "This can permanently delete files already received. It does not change when upload links expire."
                     : "This can permanently delete any object in this bucket, including existing files and uploads made outside KsDrop. It disables new File Requests and can break existing request links by deleting the upload page and request records.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if review.policy.otherDeletionRules {
                Text("Other deletion rules stay active and may delete files sooner.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { flow.closeRetention() }.disabled(flow.busy)
                Button(draft == .none && review.policy.selection != .none ? "Remove KsDrop Rule" : "Save Rule") {
                    flow.saveRetention(draft)
                }.disabled(flow.busy || uploads.isBusy || draft == review.policy.selection)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
