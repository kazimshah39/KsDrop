import SwiftUI
import XCTest
@testable import KsDrop

final class WorkspaceStatusTests: XCTestCase {
    @MainActor func testHeaderKeepsShortStatusInlineAndWrapsLongStatus() {
        func height(_ status: WorkspaceStatus?, width: CGFloat) -> CGFloat {
            NSHostingController(rootView: WorkspaceSectionHeader(status: status, section: .requests).frame(width: width))
                .sizeThatFits(in: CGSize(width: width, height: 1_000)).height
        }
        let short = WorkspaceStatus(.success, "Upload page is working.")
        let long = WorkspaceStatus(.warning, "A retention rule covers send.html. Exclude it from the rule in Cloudflare R2, then try again.")
        let paneWidth: CGFloat = 547 // Minimum workspace width minus the sidebar and divider.
        XCTAssertEqual(height(short, width: paneWidth), height(nil, width: paneWidth), accuracy: 1)
        XCTAssertGreaterThan(height(long, width: paneWidth), height(short, width: paneWidth) + 15)
        XCTAssertEqual(height(long, width: 1_400), height(nil, width: 1_400), accuracy: 1)
    }

    @MainActor func testOldWorkCannotReplaceOrClearTheLatestResult() {
        let status = WorkspaceStatusSlot()
        let old = status.show(.progress, "Checking upload page…")
        let newer = status.show(.progress, "Checking rules…")
        status.update(old, .error, "Stale error")
        status.finishProgress(old)
        XCTAssertEqual(status.current?.text, "Checking rules…")
        status.update(newer, .warning, "A deletion rule covers send.html.")
        status.finishProgress(newer)
        XCTAssertEqual(status.current?.accessibilityText, "Warning: A deletion rule covers send.html.")
    }

    @MainActor func testCopyConfirmationExpiresButCheckResultDoesNot() async throws {
        let status = WorkspaceStatusSlot(copyConfirmationDuration: .milliseconds(10))
        status.showCopied("Request link copied.")
        XCTAssertEqual(status.current?.text, "Request link copied.")
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        while status.current != nil && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(status.current)

        status.showCopied("Request link copied.")
        status.show(.success, "Upload page is working.")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(status.current?.text, "Upload page is working.")
    }

    @MainActor func testCancellationIsQuietAndSectionsKeepSeparateResults() {
        let requests = WorkspaceStatusSlot()
        let connection = WorkspaceStatusSlot()
        requests.show(.error, "Couldn’t open upload page.")
        let action = connection.show(.progress, "Checking rules…")
        connection.finishProgress(action)
        XCTAssertNil(connection.current)
        XCTAssertEqual(requests.current?.text, "Couldn’t open upload page.")
        let check = requests.show(.progress, "Checking page…")
        requests.update(check, .success, "Page restored.")
        requests.finishProgress(check)
        XCTAssertEqual(requests.current?.kind, .success)
    }
}
