import Accessibility
import SwiftUI

struct WorkspaceStatus: Equatable {
    enum Kind { case progress, success, warning, error }
    let kind: Kind
    let text: String
    fileprivate let id: UUID
    private static let passiveID = UUID()

    static func passiveError(_ text: String) -> Self { .init(.error, text, id: passiveID) }

    init(_ kind: Kind, _ text: String, id: UUID = UUID()) {
        self.kind = kind
        self.text = text
        self.id = id
    }

    var accessibilityText: String {
        switch kind {
        case .progress, .success: text
        case .warning: "Warning: \(text)"
        case .error: "Error: \(text)"
        }
    }
}

/// One message per section. Older asynchronous work cannot replace a newer action's result.
@MainActor @Observable
final class WorkspaceStatusSlot {
    private(set) var current: WorkspaceStatus?
    @ObservationIgnored private var copyTimer: Task<Void, Never>?
    private let copyConfirmationDuration: Duration

    init(copyConfirmationDuration: Duration = .seconds(4)) {
        self.copyConfirmationDuration = copyConfirmationDuration
    }

    @discardableResult
    func show(_ kind: WorkspaceStatus.Kind, _ text: String) -> UUID {
        stopCopyTimer()
        let id = UUID()
        current = WorkspaceStatus(kind, text, id: id)
        return id
    }

    func showCopied(_ text: String) {
        let id = show(.success, text)
        copyTimer = Task { [weak self, copyConfirmationDuration] in
            do { try await Task.sleep(for: copyConfirmationDuration) }
            catch { return }
            self?.clear(id)
        }
    }

    func update(_ id: UUID, _ kind: WorkspaceStatus.Kind, _ text: String) {
        guard current?.id == id else { return }
        current = WorkspaceStatus(kind, text, id: id)
    }

    func clear(_ id: UUID) {
        guard current?.id == id else { return }
        stopCopyTimer()
        current = nil
    }

    func finishProgress(_ id: UUID) {
        if current?.kind == .progress { clear(id) }
    }

    private func stopCopyTimer() {
        copyTimer?.cancel()
        copyTimer = nil
    }
}

struct WorkspaceSectionHeader: View {
    let status: WorkspaceStatus?
    let section: WorkspaceWindow.Section
    var showsStatus = true

    var body: some View {
        Group {
            if showsStatus, let status {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        title.fixedSize()
                        Spacer(minLength: 0)
                        WorkspaceStatusMessage(status: status).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        title
                        WorkspaceStatusMessage(status: status)
                    }
                }
            } else {
                title
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .onChange(of: Announcement(section: section, status: status)) { old, new in
            guard showsStatus, old.section == new.section, let result = new.status, result.kind != .progress else { return }
            AccessibilityNotification.Announcement(result.accessibilityText).post()
        }
    }

    private var title: some View {
        Text(section.rawValue).font(.title2.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private struct Announcement: Equatable {
        let section: WorkspaceWindow.Section
        let status: WorkspaceStatus?
    }
}

struct WorkspaceStatusMessage: View {
    let status: WorkspaceStatus?
    var announcesResults = false

    var body: some View {
        Group {
            if let status {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    icon(for: status.kind).frame(width: 17).accessibilityHidden(true)
                    Text(status.text)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(status.accessibilityText)
                }
            }
        }
        .onChange(of: status) { _, result in
            guard announcesResults, let result, result.kind != .progress else { return }
            AccessibilityNotification.Announcement(result.accessibilityText).post()
        }
    }

    @ViewBuilder private func icon(for kind: WorkspaceStatus.Kind) -> some View {
        switch kind {
        case .progress: ProgressView().controlSize(.small)
        case .success: Image(systemName: "checkmark.circle").foregroundStyle(.green)
        case .warning: Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        case .error: Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
        }
    }

}
