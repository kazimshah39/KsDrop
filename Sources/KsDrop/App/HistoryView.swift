import SwiftUI

@MainActor
struct HistoryView: View {
    let controller: UploadController
    let feedback: WorkspaceStatusSlot
    private let pageSize = 50
    @State private var query = ""
    @State private var loadedQuery: String?
    @State private var uploads: [UploadController.RecentUpload] = []
    @State private var nextOffset: UInt64?
    @State private var loadTask: Task<Void, Never>?
    @State private var loadFailed = false
    @State private var loadID: UUID?
    @State private var isLoading = true
    @State private var checkTask: Task<Void, Never>?
    @State private var checking: UUID?
    @State private var checkID: UUID?

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search filenames", text: $query).textFieldStyle(.roundedBorder)
            }
            .padding([.horizontal, .top], 16)
            if uploads.isEmpty && !isLoading && !loadFailed {
                ContentUnavailableView(searchTerm.isEmpty ? "No Uploads Yet" : "No Results",
                                       systemImage: searchTerm.isEmpty ? "link" : "magnifyingglass")
            } else {
                List {
                    ForEach(uploads) { upload in row(upload) }
                    if loadFailed {
                        Button("Retry Loading History") { requestPage(reset: loadedQuery != searchTerm) }
                    } else if !isLoading && nextOffset != nil {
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
            if let loadID { feedback.finishProgress(loadID) }
            if let checkID { feedback.finishProgress(checkID) }
        }
    }

    private func row(_ upload: UploadController.RecentUpload) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "link").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(upload.name).lineLimit(1).truncationMode(.middle).help(upload.name)
            Spacer()
            Button {
                controller.copyLink(for: upload)
                feedback.showCopied("Public link copied.")
            } label: {
                Image(systemName: "document.on.document")
                    .frame(width: 23, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Copy link for \(upload.name)")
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
        if let loadID { feedback.clear(loadID) }
        let id = !reset || loadFailed ? feedback.show(.progress, "Loading history…") : nil
        loadID = id
        loadFailed = false
        let term = searchTerm
        let offset = reset ? nil : nextOffset
        if reset {
            uploads = []
            nextOffset = nil
            loadedQuery = nil
        }
        loadTask = Task {
            defer { if let id { feedback.finishProgress(id) } }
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
                let message = "Couldn’t load upload history. Choose Retry Loading History to try again."
                if let id { feedback.update(id, .error, message) }
                else if feedback.current == nil { loadID = feedback.show(.error, message) }
                loadFailed = true
                isLoading = false
            }
        }
    }

    private func checkLink(_ upload: UploadController.RecentUpload) {
        guard checking == nil else { return }
        checking = upload.id
        let id = feedback.show(.progress, "Checking public link…")
        checkID = id
        checkTask = Task {
            defer { checking = nil; feedback.finishProgress(id) }
            do {
                try await controller.verifyPublicLink(for: upload)
                try Task.checkCancellation()
                feedback.update(id, .success, "Public link works: \(upload.name)")
            } catch {
                if !Task.isCancelled && !R2Issue.isCancellation(error) { feedback.update(id, .error, error.localizedDescription) }
            }
        }
    }
}
