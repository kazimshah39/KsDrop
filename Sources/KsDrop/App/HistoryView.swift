import SwiftUI

@MainActor
struct HistoryView: View {
    let controller: UploadController
    private let pageSize = 50
    @State private var query = ""
    @State private var loadedQuery: String?
    @State private var uploads: [UploadController.RecentUpload] = []
    @State private var nextOffset: UInt64?
    @State private var loadTask: Task<Void, Never>?
    @State private var loadError: String?
    @State private var isLoading = true
    @State private var checkTask: Task<Void, Never>?
    @State private var checking: UUID?
    @State private var checkResult: String?
    @State private var copied: UUID?
    @State private var copyTask: Task<Void, Never>?

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search filenames", text: $query).textFieldStyle(.roundedBorder)
            }
            .padding([.horizontal, .top], 16)
            if let checkResult {
                Text(checkResult).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    .padding(.horizontal, 16)
            }
            if uploads.isEmpty && !isLoading && loadError == nil {
                ContentUnavailableView(searchTerm.isEmpty ? "No Uploads Yet" : "No Results",
                                       systemImage: searchTerm.isEmpty ? "link" : "magnifyingglass")
            } else {
                List {
                    ForEach(uploads) { upload in row(upload) }
                    if let loadError {
                        HStack {
                            Text(loadError).foregroundStyle(.secondary)
                            Spacer()
                            Button("Retry") { requestPage(reset: loadedQuery != searchTerm) }
                        }
                    } else if isLoading {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading history")
                    } else if nextOffset != nil {
                        Button("Load Older", action: { requestPage(reset: false) })
                    }
                }
                .listStyle(.inset)
            }
        }
        .onAppear { requestPage(reset: true) }
        .onChange(of: searchTerm) { requestPage(reset: true, debounce: true) }
        .onChange(of: controller.latestCompletedUpload) { _, upload in
            guard let upload, !uploads.contains(where: { $0.id == upload.id }),
                  searchTerm.isEmpty || upload.name.localizedStandardContains(searchTerm) else { return }
            uploads.insert(upload, at: 0)
        }
        .onDisappear {
            loadTask?.cancel()
            checkTask?.cancel()
            copyTask?.cancel()
        }
    }

    private func row(_ upload: UploadController.RecentUpload) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "link").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(upload.name).lineLimit(1).truncationMode(.middle).help(upload.name)
            Spacer()
            Button {
                controller.copyLink(for: upload)
                copied = upload.id
                copyTask?.cancel()
                copyTask = Task {
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copied = nil }
                }
            } label: {
                Image(systemName: copied == upload.id ? "checkmark" : "document.on.document")
                    .frame(width: 23, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(copied == upload.id ? "Link copied" : "Copy link for \(upload.name)")
            .help("Copy link")
        }
        .frame(minHeight: 27)
        .contextMenu {
            Button("Check Public Link") { checkLink(upload) }.disabled(checking != nil)
        }
        .accessibilityAction(named: Text("Check Public Link")) { checkLink(upload) }
    }

    private func requestPage(reset: Bool, debounce: Bool = false) {
        loadTask?.cancel()
        isLoading = true
        loadError = nil
        let term = searchTerm
        let offset = reset ? nil : nextOffset
        if reset {
            uploads = []
            nextOffset = nil
            loadedQuery = nil
        }
        loadTask = Task {
            do {
                if debounce { try await Task.sleep(for: .milliseconds(200)) }
                let page = try await controller.historyPage(before: offset, limit: pageSize, matching: term)
                try Task.checkCancellation()
                // An upload may already be visible from the live update above.
                let seen = Set(uploads.map(\.id))
                uploads.append(contentsOf: page.uploads.filter { !seen.contains($0.id) })
                nextOffset = page.nextOffset
                loadedQuery = term
                isLoading = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                loadError = "Couldn’t load upload history."
                isLoading = false
            }
        }
    }

    private func checkLink(_ upload: UploadController.RecentUpload) {
        guard checking == nil else { return }
        checking = upload.id
        checkResult = "Checking \(upload.name)…"
        checkTask = Task {
            defer { checking = nil }
            do {
                try await controller.verifyPublicLink(for: upload)
                try Task.checkCancellation()
                checkResult = "Public link works: \(upload.name)"
            } catch {
                if !Task.isCancelled { checkResult = error.localizedDescription }
            }
        }
    }
}
