import Foundation
import AppKit
import Logging
import NIOCore
import NIOHTTP1
import ServiceManagement
import SotoS3
import SwiftUI
import Synchronization
import XCTest
@testable import KsDrop

final class UploadOnlyTests: XCTestCase {
    private let link = URL(string: "https://files.example.com/ksdrop/test.png")!

    func testConnectionRequiresAValidPublicHTTPSHost() throws {
        let connection = try config(domain: " HTTPS://Files.Example.com/ ")
        XCTAssertEqual(connection.domain, "https://files.example.com")
        XCTAssertEqual(connection.endpoint, "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com")
        for invalid in ["http://files.example.com", "https://user@files.example.com", "https://files.example.com:1234", "files.example.com/prefix", "files.example.com?q=x", "files..example.com", "pub-123.r2.dev"] {
            XCTAssertThrowsError(try config(domain: invalid), invalid)
        }
        XCTAssertThrowsError(try R2Connection(accountID: "other.example.com", bucket: "demo", domain: "files.example.com", accessKeyID: "key"))
    }

    func testR2DevelopmentURLSupportsPublicLinksButCannotSignRequests() throws {
        let domain = "pub-0123456789abcdef0123456789abcdef.r2.dev"
        let connection = try config(domain: domain)
        XCTAssertTrue(connection.usesDevelopmentURL)
        XCTAssertEqual(try connection.publicURL(for: "Photo-a1b2c3d4.jpg").absoluteString, "https://\(domain)/Photo-a1b2c3d4.jpg")
        XCTAssertThrowsError(try config(domain: "other.r2.dev"))
        let request = try FileRequest(title: "", duration: 900, megabytes: 10)
        XCTAssertThrowsError(try R2Uploader.signFileRequest(request, using: .init(connection: connection, secret: "fixture")))
    }

    func testKeyAndDownloadMetadata() throws {
        let id = try XCTUnwrap(UUID(uuidString: "a9e08489-35cd-41b4-ad4b-48b66948358a"))
        let suffix = "kYiKecac"
        XCTAssertEqual(R2Uploader.objectKey(filename: "My File #?.HTML", id: id), "My-File-\(suffix).HTML")
        XCTAssertEqual(R2Uploader.objectKey(filename: "Backup.tar.gz", id: id), "Backup-tar-\(suffix).gz")
        XCTAssertEqual(R2Uploader.objectKey(filename: "--Café  +_Menu--.PDF", id: id), "Cafe-Menu-\(suffix).PDF")
        XCTAssertEqual(R2Uploader.objectKey(filename: "100% Done.txt", id: id), "100-Done-\(suffix).txt")
        XCTAssertEqual(R2Uploader.objectKey(filename: "Notes", id: id), "Notes-\(suffix)")
        XCTAssertEqual(R2Uploader.objectKey(filename: ".env", id: id), "env-\(suffix)")
        XCTAssertEqual(R2Uploader.objectKey(filename: "📷東京.JPG", id: id), "File-\(suffix).JPG")
        XCTAssertEqual(R2Uploader.objectKey(filename: "Report.💾", id: id), "Report-\(suffix)")
        let url = try config().publicURL(for: "Café-#1?+%2F.PDF")
        XCTAssertEqual(url.absoluteString, "https://files.example.com/Caf%C3%A9-%231%3F%2B%252F.PDF")
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
        let metadata = R2Uploader.metadata(filename: "a\r\n#é.svg")
        XCTAssertEqual(metadata.type, "application/octet-stream")
        XCTAssertEqual(metadata.disposition, "attachment; filename*=UTF-8''a%0D%0A%23%C3%A9.svg")
        XCTAssertEqual(R2Uploader.metadata(filename: "image.png").type, "image/png")
        XCTAssertEqual(R2Uploader.metadata(filename: "text.txt").type, "text/plain")
        let partSize = R2Uploader.partSize(for: R2Uploader.maxFileSize)
        XCTAssertLessThanOrEqual((R2Uploader.maxFileSize + partSize - 1) / partSize, 10_000)
        XCTAssertGreaterThanOrEqual(partSize, 5 * 1024 * 1024)
    }

    @MainActor func testFailureKeepsEarlyLinkAndRetryUsesOriginalSnapshotWithoutRecopying() async throws {
        let source = try testFile(Data("first".utf8))
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let storage = FakeStorage(url: link, failFirst: true)
        var clipboard: [URL] = []
        let model = try makeModel(storage) { clipboard.append($0) }
        model.submit(files: [source])
        await model.uploadTask?.value
        let failure = try XCTUnwrap(model.failures.first)
        XCTAssertEqual(failure.message, "Test upload failure.")
        XCTAssertTrue(failure.canRetry)
        XCTAssertTrue(model.hasUnreadFailures)
        model.markFailuresSeen()
        XCTAssertFalse(model.hasUnreadFailures)
        XCTAssertEqual(model.failures.first?.id, failure.id)
        XCTAssertEqual(clipboard, [link])
        try Data("changed".utf8).write(to: source)
        let waitingFile = Data("queued separately".utf8)
        model.submit(image: waitingFile, filename: "waiting.png")
        model.retry(id: failure.id)
        XCTAssertEqual(model.waiting.map(\.name), [source.lastPathComponent])
        await finishQueue(model)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(model.recentUploads.first?.name, source.lastPathComponent)
        XCTAssertEqual(model.recentUploads.first?.url, link)
        XCTAssertTrue(model.failures.isEmpty)
        XCTAssertEqual(clipboard, [link, link])
        let received = await storage.uploadedBytes
        XCTAssertEqual(received, [Data("first".utf8), waitingFile, Data("first".utf8)])
        let attemptedIDs = await storage.attemptedIDs
        XCTAssertEqual(attemptedIDs.first, attemptedIDs.last)
        XCTAssertEqual(try Data(contentsOf: source), Data("changed".utf8))
    }

    @MainActor func testEarlyLinkConflictDoesNotChangeLinkOrRecordSuccess() async throws {
        let storage = FakeStorage(url: link, uploadError: .nameTaken)
        var clipboard: [URL] = []
        let model = try makeModel(storage) { clipboard.append($0) }
        model.submit(image: Data([1]), filename: "Conflict.png")
        await finishQueue(model)
        XCTAssertEqual(clipboard, [link])
        XCTAssertTrue(model.recentUploads.isEmpty)
        let failure = try XCTUnwrap(model.failures.first)
        XCTAssertFalse(failure.canRetry)
        XCTAssertEqual(failure.message, R2Issue.nameTaken.localizedDescription)
        model.retry(id: failure.id)
        XCTAssertFalse(model.isBusy)
    }

    @MainActor func testCancelAndMultipleFilesDoNotCopyOrUpload() async throws {
        let source = try testFile(Data("bytes".utf8))
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let storage = FakeStorage(url: link, slow: true)
        let model = try makeModel(storage) { _ in XCTFail("Unexpected pasteboard write") }
        model.submit(files: [source, source])
        XCTAssertEqual(model.inputIssue?.message, "Choose one file or folder at a time.")
        XCTAssertEqual(model.inputIssue?.canRetry, false)
        model.submit(files: [source])
        XCTAssertTrue(model.isBusy)
        model.cancel()
        await model.uploadTask?.value
        XCTAssertEqual(model.phase, .idle)
        XCTAssertFalse(model.isBusy)
    }

    @MainActor func testQueueContinuesAfterFailureAndRemovesWaitingFile() async throws {
        let storage = FakeStorage(url: link, failFirst: true)
        var clipboard: [URL] = []
        let model = try makeModel(storage) { clipboard.append($0) }
        for name in ["fails", "second", "remove", "last"] {
            model.submit(image: Data(name.utf8), filename: name)
        }
        XCTAssertEqual(model.waiting.map(\.name), ["second", "remove", "last"])
        model.removeWaiting(id: try XCTUnwrap(model.waiting.first { $0.name == "remove" }).id)
        model.reportInputError("Bad clipboard")
        XCTAssertEqual(model.phase, .uploading(name: "fails", fraction: 0, isFinishing: false))
        model.dismissFailure(id: try XCTUnwrap(model.inputIssue).id)
        await finishQueue(model)
        let received = await storage.uploadedBytes
        XCTAssertEqual(received, ["fails", "second", "last"].map { Data($0.utf8) })
        XCTAssertEqual(model.recentUploads.map(\.name), ["last", "second"])
        XCTAssertEqual(clipboard, [link, link, link])
        let failure = try XCTUnwrap(model.failures.first)
        XCTAssertEqual(failure.name, "fails")
        XCTAssertTrue(model.hasUnreadFailures)
        model.dismissFailure(id: failure.id)
        XCTAssertTrue(model.failures.isEmpty)
    }

    @MainActor func testCancelAdvancesQueueAndQuitDoesNotStartAnotherUpload() async throws {
        let storage = FakeStorage(url: link)
        var clipboard: [URL] = []
        let model = try makeModel(storage) { clipboard.append($0) }
        model.submit(image: Data([1]), filename: "cancel")
        model.submit(image: Data([2]), filename: "next")
        model.cancel()
        await finishQueue(model)
        XCTAssertEqual(model.recentUploads.map(\.name), ["next"])
        XCTAssertEqual(clipboard, [link])
        XCTAssertTrue(model.failures.isEmpty)

        model.submit(image: Data([3]), filename: "active at quit")
        model.submit(image: Data([4]), filename: "waiting at quit")
        model.prepareToQuit()
        await finishQueue(model)
        XCTAssertTrue(model.waiting.isEmpty)
        let received = await storage.uploadedBytes
        XCTAssertEqual(received, [Data([2])])
        XCTAssertEqual(clipboard, [link])
    }

    @MainActor func testMenuBarAppearanceIgnoresPercentButKeepsAttentionWhileBusy() {
        typealias Icon = MenuBarIndicator.Appearance
        XCTAssertEqual(Icon.resolve(phase: .idle, needsAttention: false), .init(isBusy: false, needsAttention: false))
        XCTAssertEqual(Icon.resolve(phase: .idle, needsAttention: true), .init(isBusy: false, needsAttention: true))
        for phase: UploadController.Phase in [.preparing(name: "Photos.zip"),
            .uploading(name: "file", fraction: 0.1, isFinishing: false),
            .uploading(name: "file", fraction: 1, isFinishing: true)] {
            XCTAssertEqual(Icon.resolve(phase: phase, needsAttention: false), .init(isBusy: true, needsAttention: false))
            XCTAssertEqual(Icon.resolve(phase: phase, needsAttention: true), .init(isBusy: true, needsAttention: true))
        }
    }

    @MainActor func testNativeMenuButtonUsesBrandMarkWhenIdle() throws {
        let statusBar = NSStatusBar.system
        let item = statusBar.statusItem(withLength: NSStatusItem.squareLength)
        defer { statusBar.removeStatusItem(item) }
        let button = try XCTUnwrap(item.button)
        let model = try makeModel(FakeStorage(url: link)) { _ in }
        let indicator = MenuBarIndicator(button: button, controller: model)
        let mark = try XCTUnwrap(NSImage(named: "KsDropMark"))
        XCTAssertTrue(mark.isTemplate)
        XCTAssertEqual(mark.size, NSSize(width: 15, height: 15))
        let idle = try XCTUnwrap(button.image)
        XCTAssertTrue(idle.isTemplate)
        XCTAssertEqual(idle.size, NSSize(width: 23, height: 23))
        func centerPixels(_ image: NSImage) throws -> [Bool] {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 46, pixelsHigh: 46,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            let size = image.size.width * 2
            image.draw(in: NSRect(x: (46 - size) / 2, y: (46 - size) / 2, width: size, height: size))
            // Sample the K without including the corner dot or accessibility underline.
            return (12..<34).flatMap { y in (12..<34).map { x in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 } }
        }
        let idlePixels = try centerPixels(idle)
        XCTAssertTrue(idlePixels.contains(true))
        XCTAssertEqual(idlePixels, try centerPixels(mark))
        for (dot, underline) in [(true, false), (false, true), (true, true)] {
            let image = MenuBarIndicator.image(showDot: dot, showUnderline: underline)
            XCTAssertEqual(image.size, idle.size)
            XCTAssertEqual(try centerPixels(image), idlePixels)
        }
        withExtendedLifetime(indicator) {}
    }

    @MainActor func testBusyMenuIconDrawsTealAndUnderlineOnLightAndDarkBackgrounds() throws {
        func luminance(_ color: NSColor) -> CGFloat {
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }

        for (name, background) in [(NSAppearance.Name.aqua, 0.90), (.darkAqua, 0.15)] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let tint = MenuBarIndicator.busyTint(for: appearance)
            let gray = NSColor(srgbRed: background, green: background, blue: background, alpha: 1)
            let light = max(luminance(tint), luminance(gray))
            let dark = min(luminance(tint), luminance(gray))
            XCTAssertGreaterThan((light + 0.05) / (dark + 0.05), 3)

            let image = MenuBarIndicator.image(showDot: false, showUnderline: true, tint: tint)
            XCTAssertFalse(image.isTemplate)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 46, pixelsHigh: 46,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            image.draw(in: NSRect(x: 0, y: 0, width: 46, height: 46))
            let underline = try XCTUnwrap(bitmap.colorAt(x: 23, y: 42)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(underline.alphaComponent, 0.9)
            XCTAssertGreaterThan(underline.greenComponent, underline.redComponent + 0.2)
            XCTAssertTrue((12..<34).contains { y in
                (12..<34).contains { x in
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return pixel.alphaComponent > 0.9 && pixel.greenComponent > pixel.redComponent + 0.2
                }
            }, "The K itself is teal, not only the underline")
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0.01)
        }
    }

    @MainActor func testNativeMenuButtonShowsTimedErrorButNoSetupDot() async throws {
        // Exercise real AppKit presentation without installing the app or opening a window.
        let statusBar = NSStatusBar.system
        let item = statusBar.statusItem(withLength: NSStatusItem.squareLength)
        defer { statusBar.removeStatusItem(item) }
        let button = try XCTUnwrap(item.button)
        let model = UploadController(load: { nil }, save: { _ in }, makeStorage: { _ in
            FakeStorage(url: URL(string: "https://files.example.com/test")!)
        }, attentionDuration: .milliseconds(120), copy: { _ in XCTFail("Unexpected clipboard write") })
        let indicator = MenuBarIndicator(button: button, controller: model)
        let initialImage = try XCTUnwrap(button.image)
        XCTAssertTrue(initialImage.isTemplate)
        XCTAssertEqual(initialImage.size, NSSize(width: 23, height: 23))
        XCTAssertTrue(button.toolTip?.contains("R2 setup needed") == true)
        XCTAssertFalse(model.needsAttention)

        model.reportInputError("Test input error")
        for _ in 0..<20 {
            if button.toolTip?.contains("New upload or connection error") == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(button.toolTip?.contains("New upload or connection error") == true)
        XCTAssertFalse(button.image === initialImage)
        XCTAssertEqual(button.image?.size, initialImage.size)
        let errorImage = button.image
        for _ in 0..<40 {
            if button.toolTip?.contains("New upload or connection error") != true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.needsAttention)
        XCTAssertFalse(button.image === errorImage)
        XCTAssertEqual(model.inputIssue?.message, "Test input error")
        withExtendedLifetime(indicator) {}
    }

    @MainActor func testNewErrorRestartsAttentionTimer() async throws {
        let saved = try SavedR2Connection(connection: config(), secret: "fixture")
        let storage = FakeStorage(url: link)
        let model = UploadController(load: { saved }, save: { _ in }, makeStorage: { _ in storage },
                                     attentionDuration: .milliseconds(240), copy: { _ in XCTFail("Unexpected clipboard write") })
        model.reportInputError("First error")
        try await Task.sleep(for: .milliseconds(150))
        model.reportInputError("New error")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(model.needsAttention)
        for _ in 0..<40 where model.needsAttention { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.needsAttention)
        XCTAssertEqual(model.inputIssue?.message, "New error")
    }

    @MainActor func testNativeMenuButtonClearsBusyCueAfterCancellation() async throws {
        let statusBar = NSStatusBar.system
        let item = statusBar.statusItem(withLength: NSStatusItem.squareLength)
        defer { statusBar.removeStatusItem(item) }
        let button = try XCTUnwrap(item.button)
        var copiedLinks: [URL] = []
        let model = try makeModel(FakeStorage(url: link, slow: true)) { copiedLinks.append($0) }
        let indicator = MenuBarIndicator(button: button, controller: model)
        let idle = try XCTUnwrap(button.image)
        XCTAssertNil(button.contentTintColor)
        model.submit(image: Data([1]), filename: "Busy.png")
        for _ in 0..<20 {
            if button.toolTip?.contains("Uploading Busy.png") == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(button.toolTip?.contains("Uploading Busy.png, 0%") == true)
        let workspace = NSWorkspace.shared
        let monochrome = workspace.accessibilityDisplayShouldDifferentiateWithoutColor || workspace.accessibilityDisplayShouldIncreaseContrast
        XCTAssertEqual(button.image?.isTemplate, monochrome)
        XCTAssertFalse(button.image === idle, "The underline changes the artwork even without color")
        model.cancel()
        await finishQueue(model)
        for _ in 0..<20 {
            if button.toolTip == "KsDrop" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(button.toolTip, "KsDrop")
        XCTAssertEqual(button.image?.isTemplate, true)
        XCTAssertFalse(model.hasUnreadFailures)
        XCTAssertTrue(model.failures.isEmpty)
        XCTAssertEqual(copiedLinks, [link])
        XCTAssertTrue(model.recentUploads.isEmpty)
        XCTAssertNil(model.activeLink)
        withExtendedLifetime(indicator) {}
    }

    @MainActor func testLaunchAtLoginTracksApprovalAndExternalChanges() {
        var status = SMAppService.Status.notRegistered
        let login = LaunchAtLogin(status: { status }, register: { status = .requiresApproval },
                                  unregister: { status = .notRegistered })
        XCTAssertFalse(login.isRequested)
        login.setRequested(true)
        XCTAssertTrue(login.isRequested)
        XCTAssertTrue(login.needsApproval)
        XCTAssertNotEqual(login.feedback.current?.kind, .error)

        status = .enabled // Approved in System Settings.
        login.refresh()
        XCTAssertTrue(login.isRequested)
        XCTAssertFalse(login.needsApproval)
        status = .requiresApproval // Disabled again in System Settings.
        login.refresh()
        XCTAssertTrue(login.needsApproval)
        login.setRequested(false)
        XCTAssertFalse(login.isRequested)
        XCTAssertEqual(status, .notRegistered)
    }

    @MainActor func testFailedLoginItemChangesLeaveToggleInSystemState() {
        var status = SMAppService.Status.notRegistered
        let login = LaunchAtLogin(status: { status }, register: { throw SetupIssue("Registration failed") },
                                  unregister: { throw SetupIssue("Unregistration failed") })
        login.setRequested(true)
        XCTAssertFalse(login.isRequested)
        XCTAssertEqual(login.feedback.current?.kind, .error)

        status = .enabled
        login.refresh()
        XCTAssertTrue(login.isRequested)
        XCTAssertNotEqual(login.feedback.current?.kind, .error)
        login.setRequested(false)
        XCTAssertTrue(login.isRequested)
        XCTAssertEqual(login.feedback.current?.kind, .error)
    }

    @MainActor func testLaunchAtLoginSwitchRendersInitialStateAndHandlesFailedChanges() throws {
        func findSwitch(in view: NSView) -> NSSwitch? {
            (view as? NSSwitch) ?? view.subviews.lazy.compactMap { findSwitch(in: $0) }.first
        }

        for initial in [SMAppService.Status.notRegistered, .enabled] {
            let login = LaunchAtLogin(status: { initial }, register: { throw SetupIssue("Test registration failure") },
                                      unregister: { throw SetupIssue("Test unregistration failure") })
            let host = NSHostingController(rootView: LaunchAtLoginSwitch(launchAtLogin: login).fixedSize())
            let view = host.view
            view.frame = NSRect(x: 0, y: 0, width: 100, height: 40)
            view.layoutSubtreeIfNeeded()
            let control = try XCTUnwrap(findSwitch(in: view))
            let expected: NSControl.StateValue = initial == .enabled ? .on : .off
            XCTAssertEqual(control.state, expected)
            XCTAssertEqual(control.accessibilityLabel(), "Launch at Login")
            XCTAssertGreaterThan(control.intrinsicContentSize.width, 0)

            control.state = expected == .on ? .off : .on
            XCTAssertTrue(control.sendAction(control.action, to: control.target))
            XCTAssertEqual(control.state, expected)
            XCTAssertEqual(login.feedback.current?.kind, .error)
            withExtendedLifetime(host) {}
        }
    }

    @MainActor func testNativeMenuPanelKeepsItsSizeThroughUpload() async throws {
        let model = try makeModel(FakeStorage(url: link)) { _ in }
        let hosting = NSHostingController(rootView: UploadPanel(
            controller: model, uploadClipboard: {}, openWorkspace: { _ in }
        ))
        hosting.view.layoutSubtreeIfNeeded()
        let idleSize = hosting.view.fittingSize
        XCTAssertEqual(idleSize.width, 320, accuracy: 1)
        XCTAssertEqual(idleSize.height, 300, accuracy: 1)

        model.submit(image: Data([1]), filename: "current.png")
        model.submit(image: Data([2]), filename: "waiting.png")
        hosting.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.view.fittingSize, idleSize)

        await finishQueue(model)
        XCTAssertEqual(model.recentUploads.count, 2)
        hosting.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.view.fittingSize, idleSize)
    }

    @MainActor func testWorkspaceRoutesEachSectionToOneReusableWindow() throws {
        let model = try makeModel(FakeStorage(url: link)) { _ in }
        let suite = "KsDropTests-routing-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journalURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let requests = FileRequestController(defaults: defaults, journalURL: journalURL, loadIntakes: { [:] })
        let workspace = WorkspaceWindow(controller: model, requests: requests, defaults: defaults)
        let window = workspace.windowForPresentation(.history)
        XCTAssertEqual(window.title, "KsDrop")
        XCTAssertTrue(window.styleMask.contains(.resizable))
        let minimumContent = NSSize(width: 720, height: 350)
        XCTAssertEqual(window.contentMinSize, minimumContent)
        let minimumFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: minimumContent)).size
        XCTAssertEqual(workspace.windowWillResize(window, to: NSSize(width: 400, height: 200)), minimumFrame)
        let larger = NSSize(width: 850, height: 550)
        XCTAssertEqual(workspace.windowWillResize(window, to: larger), larger)
        let host = try XCTUnwrap(window.contentViewController)
        for section in [WorkspaceWindow.Section.requests, .connection, .general, .history] {
            XCTAssertTrue(window === workspace.windowForPresentation(section))
            XCTAssertEqual(workspace.navigation.section, section)
            XCTAssertTrue(window.contentViewController === host)
            host.view.layoutSubtreeIfNeeded()
        }
        _ = workspace.windowForPresentation(.requests)
        workspace.navigation.requestSheet = .newRequest
        XCTAssertTrue(window === workspace.windowForPresentation(.connection))
        XCTAssertEqual(workspace.navigation.section, .requests, "External navigation must not dismiss the request sheet.")
        XCTAssertEqual(workspace.navigation.requestSheet, .newRequest)
        window.close()
        XCTAssertNil(window.contentViewController)
        XCTAssertNil(workspace.navigation.requestSheet)
        XCTAssertTrue(window === workspace.windowForPresentation(.connection))
        XCTAssertEqual(workspace.navigation.section, .connection)
        XCTAssertNotNil(window.contentViewController)
        XCTAssertFalse(window.contentViewController === host)
        window.close()
    }

    @MainActor func testWorkspaceShowsDockItemOnlyWhilePresented() throws {
        let suite = "KsDropTests-dock-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try makeModel(FakeStorage(url: link)) { _ in }
        var policies: [NSApplication.ActivationPolicy] = []
        let workspace = WorkspaceWindow(controller: model, defaults: defaults, setActivationPolicy: { policies.append($0) })
        let window = workspace.windowForPresentation(.history)
        XCTAssertTrue(policies.isEmpty)
        workspace.show(.history)
        workspace.show(.general)
        workspace.bringForwardIfPresented()
        XCTAssertEqual(workspace.navigation.section, .general)
        XCTAssertEqual(policies, [.regular])
        window.performClose(nil)
        XCTAssertEqual(policies, [.regular, .accessory])
        XCTAssertNil(window.contentViewController)
        workspace.bringForwardIfPresented()
        XCTAssertEqual(policies, [.regular, .accessory])
    }

    @MainActor func testWorkspaceRemembersUserResizeAcrossInstances() throws {
        let suite = "KsDropTests-window-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try makeModel(FakeStorage(url: link)) { _ in }
        let first = WorkspaceWindow(controller: model, defaults: defaults)
        let window = first.windowForPresentation(.history)
        let wanted = NSSize(width: 740, height: 400)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: wanted))
        window.setFrame(frame, display: false)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, wanted)
        first.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
        let second = WorkspaceWindow(controller: model, defaults: defaults,
                                     visibleFrame: { _ in NSRect(x: 0, y: 0, width: 1440, height: 900) })
        let restored = second.windowForPresentation(.general)
        XCTAssertEqual(restored.contentRect(forFrameRect: restored.frame).size, NSSize(width: 740, height: 400))
        let smallerDisplay = WorkspaceWindow(controller: model, defaults: defaults,
                                             visibleFrame: { _ in NSRect(x: 0, y: 0, width: 700, height: 320) })
        let clamped = smallerDisplay.windowForPresentation(.general)
        XCTAssertEqual(clamped.contentRect(forFrameRect: clamped.frame).size, clamped.contentMinSize)
        clamped.close()
        window.close()
        restored.close()
    }

    @MainActor private func finishQueue(_ model: UploadController) async {
        while let task = model.uploadTask { await task.value }
    }

    @MainActor func testEarlyLinkCopiesBeforeSuccessAndLeavesNewClipboardAlone() async throws {
        let source = try testFile(Data("copy first".utf8))
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let replacement = URL(string: "https://example.com/copied-in-another-app")!
        let gate = UploadTestGate()
        let storage = FakeStorage(url: link, beforeFinish: { await gate.wait() })
        var clipboard: [URL] = []
        let model = try makeModel(storage) { clipboard.append($0) }
        model.submitClipboardFile(source)
        XCTAssertEqual(model.phase, .preparing(name: source.lastPathComponent, isFolder: false))
        for _ in 0..<100 where model.activeLink == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.activeLink, link)
        XCTAssertTrue(model.activeLinkCopied)
        XCTAssertEqual(clipboard, [link])
        XCTAssertTrue(model.recentUploads.isEmpty)
        clipboard.append(replacement)
        await gate.release()
        await finishQueue(model)
        XCTAssertEqual(clipboard, [link, replacement])
        XCTAssertEqual(model.recentUploads.first?.url, link)
    }

    @MainActor func testUploadHistorySurvivesRelaunchAndCanCopyAnEarlierLink() async throws {
        let source = try testFile(Data("history test".utf8))
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let history = UploadHistory(file: source.deletingLastPathComponent().appending(path: "history.jsonl"))
        let previous = UploadController.RecentUpload(name: "Earlier.pdf", url: URL(string: "https://files.example.com/earlier.pdf")!)
        try history.append(previous)
        for index in 1...7 {
            try history.append(.init(name: "File \(index).pdf", url: link))
        }
        let saved = try SavedR2Connection(connection: config(), secret: "fixture")
        let storage = FakeStorage(url: link)
        var clipboard: [URL] = []
        func launch() -> UploadController {
            UploadController(load: { saved }, save: { _ in }, makeStorage: { _ in storage }, history: history) { clipboard.append($0) }
        }
        let model = launch()
        model.submit(files: [source])
        await model.uploadTask?.value
        let relaunched = launch()
        XCTAssertTrue(relaunched.recentUploads.isEmpty)
        await relaunched.recentHistoryTask?.value
        XCTAssertEqual(relaunched.recentUploads.map(\.name), [source.lastPathComponent, "File 7.pdf", "File 6.pdf", "File 5.pdf", "File 4.pdf"])
        let older = try await relaunched.historyPage(limit: 50, matching: "earlier")
        XCTAssertEqual(older.uploads, [previous])
        relaunched.copyLink(for: try XCTUnwrap(older.uploads.first))
        XCTAssertEqual(clipboard, [link, previous.url])
    }

    @MainActor func testFolderUploadsOneFilteredZIPAndLeavesSourceAlone() async throws {
        let (folder, workspace) = try folderFixture()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let storage = FakeStorage(url: link)
        var clipboard: [URL] = []
        let model = try makeModel(storage) { clipboard.append($0) }
        model.submit(files: [folder])
        XCTAssertEqual(model.phase, .preparing(name: "Client Photos.zip"))
        XCTAssertTrue(clipboard.isEmpty)
        await finishQueue(model)
        XCTAssertEqual(model.recentUploads.map(\.name), ["Client Photos.zip"])
        XCTAssertEqual(clipboard, [link])
        let uploaded = await storage.uploadedBytes
        let zip = workspace.appending(path: "Result.zip")
        try XCTUnwrap(uploaded.first).write(to: zip)
        let listing = try unzip(["-Z1", zip.path])
        XCTAssertEqual(Set(listing.split(separator: "\n").map(String.init)), [
            "Client Photos/", "Client Photos/Empty/", "Client Photos/Sub/", "Client Photos/Sub/Report.txt"
        ])
        let report = try folder.appending(path: "Sub/Report.txt").resourceValues(forKeys: [.fileSizeKey])
        XCTAssertEqual(report.fileSize, 7)
        XCTAssertEqual(try unzip(["-p", zip.path, "Client Photos/Sub/Report.txt"]), "example")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: ".env").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "Outside.txt").path))
    }

    func testFolderArchiveUsesTheSameCanonicalPathAsEnumeration() throws {
        let temp = FileManager.default.temporaryDirectory
        let canonicalTemp = temp.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + temp.path, isDirectory: true) : temp
        let root = canonicalTemp.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Finder Folder", directoryHint: .isDirectory)
        let zip = root.appending(path: "Result.zip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("example".utf8).write(to: folder.appending(path: "Report.txt"))
        _ = try FolderArchive.create(from: folder, at: zip, maxSize: 1_000_000)
        XCTAssertEqual(try unzip(["-p", zip.path, "Finder Folder/Report.txt"]), "example")
    }

    @MainActor func testCancelFolderPreparationAdvancesQueueWithoutCopyingAZIPLink() async throws {
        let (folder, workspace) = try folderFixture()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let storage = FakeStorage(url: link)
        var clipboard: [URL] = []
        let model = try makeModel(storage) { clipboard.append($0) }
        model.submit(files: [folder])
        model.submit(image: Data([9]), filename: "Next.png")
        model.cancel()
        await finishQueue(model)
        let uploaded = await storage.uploadedBytes
        XCTAssertEqual(uploaded, [Data([9])])
        XCTAssertEqual(model.recentUploads.map(\.name), ["Next.png"])
        XCTAssertTrue(model.failures.isEmpty)
        XCTAssertEqual(clipboard, [link])
    }

    private func folderFixture() throws -> (folder: URL, workspace: URL) {
        let manager = FileManager.default
        let workspace = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let folder = workspace.appending(path: "Client Photos", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder.appending(path: "Sub"), withIntermediateDirectories: true)
        try manager.createDirectory(at: folder.appending(path: "Empty"), withIntermediateDirectories: true)
        try Data("example".utf8).write(to: folder.appending(path: "Sub/Report.txt"))
        try Data("secret".utf8).write(to: folder.appending(path: ".env"))
        try manager.createDirectory(at: folder.appending(path: ".git"), withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: folder.appending(path: ".git/config"))
        let outside = workspace.appending(path: "Outside.txt")
        try Data("outside".utf8).write(to: outside)
        try manager.createSymbolicLink(at: folder.appending(path: "Outside.txt"), withDestinationURL: outside)
        return (folder, workspace)
    }

    private func unzip(_ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: output, as: UTF8.self)
    }

    @MainActor func testUploadServiceStartsImmediatelyAndQueuesShareSnapshot() async throws {
        let bytes = Data("shared".utf8)
        let source = try testFile(Data([1]))
        let directory = source.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sharedZip = directory.appending(path: "Client Photos.zip")
        try bytes.write(to: sharedZip)
        let storage = FakeStorage(url: link)
        var clipboard: [URL] = []
        let model = try makeModel(storage) { clipboard.append($0) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([source as NSURL]))
        KsDropAppDelegate.submitServiceInput(pasteboard, to: model)
        XCTAssertNotNil(model.uploadTask)

        // The extension sends a file URL and removes its temporary ZIP on return.
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString(sharedZip.absoluteString, forType: .fileURL))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))
        KsDropAppDelegate.submitServiceInput(pasteboard, to: model)
        try FileManager.default.removeItem(at: sharedZip)
        XCTAssertEqual(model.waiting.map(\.name), ["Client Photos.zip"])
        XCTAssertFalse(model.needsAttention)
        XCTAssertTrue(clipboard.isEmpty)
        await finishQueue(model)
        XCTAssertEqual(clipboard, [link, link])
        let received = await storage.uploadedBytes
        XCTAssertEqual(received, [Data([1]), bytes])
    }

    @MainActor func testConnectionCanOnlyBeSavedDuringSetup() throws {
        let config = try config()
        let storage = FakeStorage(url: link)
        let saved = SavedR2Connection(connection: config, secret: "test")
        var saves: [R2Connection] = []
        let model = UploadController(load: { nil }, save: { saves.append($0.connection) }, makeStorage: { _ in storage }, copy: { _ in })
        XCTAssertThrowsError(try model.installConnection(saved))
        XCTAssertTrue(saves.isEmpty)
        try model.beginConnectionSetup()
        defer { model.endConnectionSetup() }
        XCTAssertThrowsError(try model.beginConnectionSetup())
        try model.installConnection(saved)
        XCTAssertEqual(model.connection, config)
        XCTAssertEqual(saves, [config])
    }

    @MainActor func testLiveR2SingleAndMultipartEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        let names = ["KSDROP_TEST_R2_ACCOUNT", "KSDROP_TEST_R2_BUCKET", "KSDROP_TEST_R2_DOMAIN",
                     "KSDROP_TEST_R2_ACCESS_KEY", "KSDROP_TEST_R2_SECRET"]
        let missing = names.filter { env[$0]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false }
        if missing.count == names.count && env["KSDROP_REQUIRE_LIVE_R2"] != "1" {
            throw XCTSkip("No disposable R2 bucket configured.")
        }
        guard missing.isEmpty,
              let account = env[names[0]], let bucket = env[names[1]], let domain = env[names[2]],
              let key = env[names[3]], let secret = env[names[4]] else {
            XCTFail("Incomplete disposable R2 configuration. Missing: \(missing.joined(separator: ", ")).")
            return
        }
        let connection = try R2Connection(accountID: account, bucket: bucket, domain: domain, accessKeyID: key)
        // Exercise the real multipart path (two parts, first at R2's 5 MiB
        // minimum) without downloading a 64 MiB fixture from a rate-limited host.
        let partSize: Int64 = 5 * 1024 * 1024
        let uploader = R2Uploader(SavedR2Connection(connection: connection, secret: secret), session: nil,
                                  multipartThreshold: partSize, minimumPartSize: partSize)
        try await uploader.verifyConnection()
        // Use a fresh filename for this run, not an existing object in the bucket.
        let name = "QA Café #1+% \(UUID().uuidString).DAT"
        for (index, size) in [25, Int(partSize) + 17].enumerated() {
            let data = Data(repeating: UInt8(0x19 + index), count: size)
            let staged = try StagedUpload.make(image: data, filename: name)
            defer { staged.remove() }
            let url = try await uploader.upload(file: staged) { _ in }
            let expected = try uploader.link(for: staged)
            XCTAssertEqual(url, expected)
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.data(from: url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(bytes, data)
        }
    }

    @MainActor func testPinnedR2UploadUsesOnePUTOrMultipartPartsPlusTwoRequests() async throws {
        let transport = PinnedR2Transport()
        let session = transport.makeSession()
        defer { transport.close(session) }
        let connection = try config()
        let mib = 1024 * 1024
        let uploader = R2Uploader(SavedR2Connection(connection: connection, secret: "test-only"), session: session,
                                  multipartThreshold: Int64(mib), minimumPartSize: 1, controlClient: transport)
        let name = "Café #1?+%2F.PDF"
        for size in [3, 2 * mib + 17] {
            let file = try StagedUpload.make(image: Data(repeating: 0x61, count: size), filename: name)
            defer { file.remove() }
            let url = try uploader.link(for: file)
            let path = url.absoluteString
            let prefix = "https://files.example.com/Cafe-1-2F-"
            let code = String(path.dropFirst(prefix.count).dropLast(".PDF".count))
            XCTAssertNotNil(code.wholeMatch(of: #/[A-Za-z0-9]{8}/#))
            XCTAssertEqual(path, "\(prefix)\(code).PDF")
            XCTAssertEqual(try uploader.link(for: file), url)
            XCTAssertTrue(transport.takeRequests().isEmpty, "Making a link must not issue a request")
            let uploaded = try await uploader.upload(file: file) { _ in }
            XCTAssertEqual(uploaded, url)
            let requests = transport.takeRequests()
            let keyPath = "/\(connection.bucket)/Cafe-1-2F-\(code).PDF"
            XCTAssertTrue(requests.allSatisfy { $0.path == keyPath && $0.host == URL(string: connection.endpoint)?.host && $0.signed })
            let writeID = file.id.uuidString.lowercased()
            if size <= mib {
                XCTAssertEqual(requests.map(\.operation), ["PUT"])
                XCTAssertEqual(requests.first?.precondition, "*")
                XCTAssertEqual(requests.first?.writeID, writeID)
            } else {
                let partSize = R2Uploader.partSize(for: Int64(size), minimum: 1)
                XCTAssertEqual(partSize, Int64(mib))
                let count = (size + mib - 1) / mib
                XCTAssertEqual(requests.count, count + 2)
                XCTAssertEqual(requests.first?.operation, "create")
                XCTAssertEqual(requests.first?.writeID, writeID)
                XCTAssertEqual(requests.dropFirst().dropLast().map(\.operation).sorted(), (1...count).map { "part:\($0)" })
                XCTAssertEqual(requests.last?.operation, "complete")
                XCTAssertEqual(requests.last?.precondition, "*")
            }
        }
    }

    @MainActor func testPinnedR2ConflictsCheckWriteIDWithoutTryingAnotherKey() async throws {
        let transport = PinnedR2Transport()
        let session = transport.makeSession()
        defer { transport.close(session) }
        let saved = try SavedR2Connection(connection: config(), secret: "test-only")
        for (multipart, status, matchingWriteID) in [(false, 409, false), (false, 412, true), (true, 412, false), (true, 409, true)] {
            let file = try StagedUpload.make(image: Data([1, 2, 3]), filename: "retry.dat")
            defer { file.remove() }
            transport.setConflict(status: status, writeID: matchingWriteID ? file.id.uuidString.lowercased() : "another-write")
            let uploader = R2Uploader(saved, session: session, multipartThreshold: multipart ? 1 : 100,
                                      minimumPartSize: 1, controlClient: transport)
            let expected = try uploader.link(for: file)
            do {
                let result = try await uploader.upload(file: file) { _ in }
                XCTAssertTrue(matchingWriteID, "A different write ID must not be accepted")
                XCTAssertEqual(result, expected)
            } catch R2Issue.nameTaken {
                XCTAssertFalse(matchingWriteID, "A matching write ID confirms the original upload")
            }
            let requests = transport.takeRequests()
            var operations = multipart ? ["create", "part:1", "complete", "HEAD"] : ["PUT", "HEAD"]
            if multipart && !matchingWriteID { operations.append("abort") }
            XCTAssertEqual(requests.map(\.operation), operations)
            XCTAssertTrue(requests.allSatisfy { $0.signed && $0.path == "/\(saved.connection.bucket)\(expected.path)" })
            XCTAssertEqual(requests.first(where: { $0.operation == (multipart ? "complete" : "PUT") })?.precondition, "*")
        }
    }

    func testVerifyR2PublicLinkSendsOnlyUnsignedSameDomainHEAD() async throws {
        let transport = PinnedR2Transport()
        let session = transport.makeSession()
        defer { transport.close(session) }
        let uploader = R2Uploader(try SavedR2Connection(connection: config(), secret: "test-only"), session: session,
                                  controlClient: transport)
        let existing = try XCTUnwrap(URL(string: "https://files.example.com/older.pdf"))
        try await uploader.verifyPublicLink(existing)
        let requests = transport.takeRequests()
        XCTAssertEqual(requests.map(\.operation), ["HEAD"])
        XCTAssertEqual(requests.first?.host, "files.example.com")
        XCTAssertEqual(requests.first?.path, "/older.pdf")
        XCTAssertFalse(requests.first?.hasSigningHeaders ?? true)

        for invalid in ["https://foreign.example.com/older.pdf", "http://files.example.com/older.pdf", "https://files.example.com/older.pdf?X-Amz-Signature=example"] {
            let url = try XCTUnwrap(URL(string: invalid))
            do {
                try await uploader.verifyPublicLink(url)
                XCTFail("An invalid public URL must be rejected")
            } catch R2Issue.publicLinkHost {}
        }
        XCTAssertTrue(transport.takeRequests().isEmpty)
    }

    private func config(domain: String = "files.example.com") throws -> R2Connection {
        try R2Connection(accountID: "0123456789abcdef0123456789abcdef", bucket: "test-bucket", domain: domain, accessKeyID: "example")
    }

    @MainActor private func makeModel(_ storage: FakeStorage, copy: @escaping (URL) -> Void) throws -> UploadController {
        let saved = try SavedR2Connection(connection: config(), secret: "fixture")
        return UploadController(load: { saved }, save: { _ in }, makeStorage: { _ in storage }, copy: copy)
    }

    private func testFile(_ data: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appending(path: "test.dat", directoryHint: .notDirectory)
        try data.write(to: source)
        return source
    }
}

final class FileRequestSetupTransportTests: XCTestCase {
    func testRefreshChecksOnlyKnownSlotsAndReturnsReceivedFiles() async throws {
        let account = String(repeating: "a", count: 32)
        let intake = try R2Connection(accountID: account, bucket: "private-fixture", domain: nil, accessKeyID: "example")
        let request = try FileRequest(title: "", duration: 900, megabytes: 10, fileCount: 5)
        let occupied = Set(try [2, 4].map { "/\(intake.bucket)/" + (try request.key(for: $0)) })
        let transport = PinnedR2Transport(receivedPaths: occupied)
        let session = transport.makeSession()
        defer { transport.close(session) }
        let uploader = R2Uploader(.init(connection: intake, secret: "fixture"), session: session, controlClient: transport)
        let files = try await uploader.receivedFiles(for: request)
        XCTAssertEqual(files.keys.sorted(), [2, 4])
        XCTAssertEqual(files[4]?.filename, "Received File")
        let calls = transport.takeRequests()
        XCTAssertEqual(calls.count, 5)
        XCTAssertTrue(calls.allSatisfy { $0.operation == "HEAD" && $0.signed })
        XCTAssertEqual(Set(calls.map(\.path)), Set(try request.slots.map { "/\(intake.bucket)/" + (try request.key(for: $0)) }))
    }

    func testRequestRecordMakesOneConditionalWriteAndDoesNotReplaceAnOccupiedKey() async throws {
        let account = String(repeating: "a", count: 32)
        let sharing = try R2Connection(accountID: account, bucket: "public-fixture", domain: "files.example.com", accessKeyID: "example")
        let intake = try R2Connection(accountID: account, bucket: "private-fixture", domain: nil, accessKeyID: String(repeating: "b", count: 32))
        let request = try FileRequest(title: "Not public", duration: 900, megabytes: 25)
        let signed = try R2Uploader.signFileRequest(request, using: .init(connection: intake, secret: "fixture"))
        let link = try EncryptedRequestLink(request: request, uploads: [signed], page: sharing.publicURL(for: RequestPage.key))
        for fixture in [200, 412] {
            let transport = PinnedR2Transport()
            let session = transport.makeSession()
            defer { transport.close(session) }
            let uploader = R2Uploader(.init(connection: sharing, secret: "fixture"), session: session, controlClient: transport)
            if fixture == 412 { transport.setConflict(status: 412, writeID: "another-writer") }
            do {
                try await uploader.publishRequestRecord(link)
                XCTAssertEqual(fixture, 200)
            } catch let issue as SetupIssue {
                XCTAssertEqual(fixture, 412)
                XCTAssertTrue(issue.message.contains("already in use"))
            }
            let calls = transport.takeRequests()
            XCTAssertEqual(calls.map(\.operation), fixture == 200 ? ["PUT"] : ["PUT", "HEAD"])
            XCTAssertTrue(calls.allSatisfy { $0.signed && $0.path == "/public-fixture/" + link.recordKey })
            XCTAssertEqual(calls.first?.precondition, "*")
            XCTAssertNotNil(calls.first?.writeID)
        }
    }

    func testSenderPageRestoresOnlyMissingObjectAndVerifiesPublicBytes() async throws {
        let account = String(repeating: "a", count: 32)
        let sharing = try R2Connection(accountID: account, bucket: "public-fixture", domain: "files.example.com", accessKeyID: "example")
        let intake = try R2Connection(accountID: account, bucket: "private-fixture", domain: nil, accessKeyID: "example")
        let page = try RequestPage(intake: intake)
        let html = String(decoding: page.data, as: UTF8.self)
        for (head, document, putStatus, expected) in [
            (200, html, 200, R2Uploader.RequestPageStatus.working),
            (404, html, 200, .restored),
            (404, html, 412, .working),
            (200, "Unrelated page", 200, nil),
        ] {
            let transport = PinnedR2Transport(page: .init(head: head, document: document, putStatus: putStatus))
            let session = transport.makeSession()
            defer { transport.close(session) }
            let uploader = R2Uploader(.init(connection: sharing, secret: "fixture"), session: session, controlClient: transport)
            if let expected {
                let result = try await uploader.ensureRequestPage(page)
                XCTAssertEqual(result.status, expected)
                XCTAssertEqual(result.url.absoluteString, "https://files.example.com/\(RequestPage.key)")
            } else {
                do { _ = try await uploader.ensureRequestPage(page); XCTFail("Cannot adopt an unrelated page") }
                catch is R2Uploader.InvalidRequestPage { }
            }
            let calls = transport.takeRequests()
            XCTAssertEqual(calls.map(\.operation), head == 200 ? ["HEAD", "GET"] : putStatus == 412 ? ["HEAD", "PUT", "HEAD", "GET"] : ["HEAD", "PUT", "GET"])
            XCTAssertTrue(calls.allSatisfy { $0.path.hasSuffix("/\(RequestPage.key)") })
            XCTAssertEqual(calls.last?.hasSigningHeaders, false)
            if head == 404 { XCTAssertEqual(calls.first { $0.operation == "PUT" }?.precondition, "*") }
        }
    }

    func testAgentHelperUsesSelectedPublicAddressAndNeverOverwrites() async throws {
        let account = String(repeating: "a", count: 32)
        let host = "pub-0123456789abcdef0123456789abcdef.r2.dev"
        let sharing = try R2Connection(accountID: account, bucket: "public-fixture", domain: host, accessKeyID: "example")
        let helper = FileRequestAgent(data: Data("hello\n".utf8))
        for (head, document, status, succeeds) in [(404, "hello\n", 200, true), (200, "other bytes", 200, false), (404, "other bytes", 412, false)] {
            let transport = PinnedR2Transport(page: .init(head: head, document: document, putStatus: status,
                                                          mime: "application/octet-stream", host: host))
            let session = transport.makeSession()
            defer { transport.close(session) }
            let uploader = R2Uploader(.init(connection: sharing, secret: "fixture"), session: session, controlClient: transport)
            do {
                let url = try await uploader.ensureRequestAgent(helper)
                XCTAssertTrue(succeeds)
                XCTAssertEqual(url.absoluteString, "https://\(host)/\(FileRequestAgent.key)")
            } catch is R2Uploader.InvalidRequestPage { XCTAssertFalse(succeeds) }
            let calls = transport.takeRequests()
            XCTAssertEqual(calls.map(\.operation), head == 200 ? ["HEAD", "GET"] : status == 412 ? ["HEAD", "PUT", "HEAD", "GET"] : ["HEAD", "PUT", "GET"])
            XCTAssertEqual(calls.last?.host, host)
            XCTAssertTrue(calls.allSatisfy { $0.path.hasSuffix("/\(FileRequestAgent.key)") })
            if head == 404 { XCTAssertEqual(calls.first { $0.operation == "PUT" }?.precondition, "*") }
        }
    }

    func testPrivateIntakeMustDenyUnsignedS3AndManagedReads() async throws {
        let origin = await "https://files.example.com"
        let config = try R2Connection(accountID: String(repeating: "a", count: 32), bucket: "fixture-bucket",
                                      domain: nil, accessKeyID: "example")
        let managedHost = "pub-0123456789abcdef0123456789abcdef.r2.dev"
        let missingAuthorization = "<Error><Code>InvalidArgument</Code><Message>Authorization</Message></Error>"
        for (status, body, managedStatus, passes) in [(403, nil, 404, true), (400, missingAuthorization, 403, true),
                                                     (400, "Other error", 403, false), (200, nil, 404, false), (403, nil, 200, false)] {
            let transport = PinnedR2Transport(setup: .init(publicStatus: status, allowedOrigin: origin, managedStatus: managedStatus, unsignedBody: body))
            let session = transport.makeSession()
            defer { transport.close(session) }
            let uploader = R2Uploader(.init(connection: config, secret: "fixture"), session: session, controlClient: transport)
            let checks = try await uploader.verifyFileRequests(origin: origin, additionalPublicHosts: [managedHost])
            XCTAssertEqual(checks.passed, passes)
            let requests = transport.takeRequests()
            XCTAssertEqual(requests.last?.operation, "DELETE")
            let reads = requests.filter { $0.operation == "GET" }
            XCTAssertEqual(reads.first?.host, URL(string: config.endpoint)?.host)
            XCTAssertTrue(reads.allSatisfy { !$0.signed && !$0.hasSigningHeaders })
            if status == 403 || body == missingAuthorization { XCTAssertEqual(reads.last?.host, managedHost) }
        }
    }

    func testSetupReportsBothChecksAndDeletesTheProbe() async throws {
        let origin = await "https://files.example.com"
        let config = try R2Connection(accountID: String(repeating: "a", count: 32), bucket: "fixture-bucket",
                                      domain: "files.example.com", accessKeyID: "example")
        for (publicStatus, allowsBrowser) in [(200, true), (403, false), (403, true)] {
            let transport = PinnedR2Transport(setup: .init(publicStatus: publicStatus, allowedOrigin: allowsBrowser ? origin : nil))
            let session = transport.makeSession()
            defer { transport.close(session) }
            let uploader = R2Uploader(.init(connection: config, secret: "fixture"), session: session, controlClient: transport)
            let checks = try await uploader.verifyFileRequests(origin: origin)
            XCTAssertEqual(checks.privacy == .passed, publicStatus == 403)
            XCTAssertEqual(checks.browserUploads == .passed, allowsBrowser)
            XCTAssertEqual(checks.passed, publicStatus == 403 && allowsBrowser)
            let requests = transport.takeRequests()
            XCTAssertEqual(requests.map(\.operation).sorted(), ["DELETE", "GET", "HEAD", "OPTIONS", "PUT"])
            XCTAssertEqual(requests.last?.operation, "DELETE")
            XCTAssertFalse(requests.first { $0.operation == "GET" }?.hasSigningHeaders ?? true)
            XCTAssertEqual(requests.first { $0.operation == "OPTIONS" }?.origin, origin)
        }
    }
}

private final class PinnedR2Transport: AWSHTTPClient, Sendable {
    struct SetupFixture {
        let publicStatus: Int
        let allowedOrigin: String?
        var managedStatus: Int? = nil
        var unsignedBody: String? = nil
    }

    struct PageFixture {
        let head: Int
        let document: String
        let putStatus: Int
        var mime = "text/html; charset=utf-8"
        var host = "files.example.com"
    }

    private let setup: SetupFixture?
    private let page: PageFixture?
    private let receivedPaths: Set<String>?

    init(setup: SetupFixture? = nil, page: PageFixture? = nil, receivedPaths: Set<String>? = nil) {
        self.setup = setup
        self.page = page
        self.receivedPaths = receivedPaths
    }

    struct Request {
        let operation: String
        let host: String?
        let path: String
        let signed: Bool
        let hasSigningHeaders: Bool
        let precondition: String?
        let writeID: String?
        let origin: String?

        init(method: String, url: URL, header: (String) -> String?) {
            let target = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let query = target?.queryItems ?? []
            host = url.host
            path = target?.path ?? url.path
            signed = header("Authorization")?.contains("Credential=example/") == true
            hasSigningHeaders = ["Authorization", "X-Amz-Date", "X-Amz-Content-Sha256", "X-Amz-Security-Token"].contains { header($0) != nil }
            precondition = header("If-None-Match")
            writeID = header("x-amz-meta-ksdrop-write-id")
            origin = header("Origin")
            if let part = query.first(where: { $0.name == "partNumber" })?.value {
                operation = "part:\(part)"
            } else if query.contains(where: { $0.name == "uploads" }) {
                operation = "create"
            } else if query.contains(where: { $0.name == "uploadId" }) {
                operation = method == "DELETE" ? "abort" : "complete"
            } else {
                operation = method
            }
        }
    }

    private struct State {
        var requests: [Request] = []
        var conflict: Int?
        var writeID: String?
    }

    private let state = Mutex(State())

    func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PinnedR2URLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-KsDrop-Test-Transport": PinnedR2URLProtocol.register(self)]
        return URLSession(configuration: configuration)
    }

    func close(_ session: URLSession) {
        session.invalidateAndCancel()
        PinnedR2URLProtocol.unregister(self)
    }

    func setConflict(status: Int, writeID: String) {
        state.withLock {
            $0.conflict = status
            $0.writeID = writeID
        }
    }

    func takeRequests() -> [Request] {
        state.withLock {
            let requests = $0.requests
            $0.requests.removeAll()
            return requests
        }
    }

    func respond(to request: Request) -> (Int, [String: String], String?) {
        state.withLock {
            $0.requests.append(request)
            if let receivedPaths {
                guard request.operation == "HEAD", request.signed else { return (500, [:], nil) }
                return receivedPaths.contains(request.path) ? (200, ["ETag": "fixture", "Content-Length": "5"], nil) : (404, [:], nil)
            }
            if let page {
                switch (request.operation, request.host) {
                case ("HEAD", let host) where host?.hasSuffix(".r2.cloudflarestorage.com") == true:
                    return ($0.requests.count == 1 ? page.head : 200, [:], nil)
                case ("PUT", let host) where host?.hasSuffix(".r2.cloudflarestorage.com") == true:
                    return (request.precondition == "*" ? page.putStatus : 403, [:], nil)
                case ("GET", page.host):
                    return (200, ["Content-Type": page.mime], page.document)
                default: return (500, [:], nil)
                }
            }
            if let setup {
                if request.host == "files.example.com" || request.operation == "GET" && request.host?.hasSuffix(".r2.cloudflarestorage.com") == true {
                    return (setup.publicStatus, [:], setup.unsignedBody)
                }
                if request.host?.hasSuffix(".r2.dev") == true { return (setup.managedStatus ?? 500, [:], nil) }
                switch request.operation {
                case "PUT", "DELETE": return (204, [:], nil)
                case "HEAD":
                    return (200, ["ETag": "\"fixture\"", "Content-Length": "1",
                                  "Content-Disposition": "attachment; filename*=UTF-8''KsDrop%20probe.txt"], nil)
                case "OPTIONS":
                    guard let origin = setup.allowedOrigin else { return (403, [:], nil) }
                    return (204, ["Access-Control-Allow-Origin": origin, "Access-Control-Allow-Methods": "PUT",
                                  "Access-Control-Allow-Headers": "content-type, if-none-match, content-disposition"], nil)
                default: return (500, [:], nil)
                }
            }
            if request.host == "files.example.com" {
                return request.operation == "HEAD" && !request.hasSigningHeaders ? (200, [:], nil) : (403, [:], nil)
            }
            guard request.signed else { return (403, [:], nil) }
            switch request.operation {
            case "create":
                return (200, ["Content-Type": "application/xml"], "<InitiateMultipartUploadResult><UploadId>fixture</UploadId></InitiateMultipartUploadResult>")
            case "PUT", "complete":
                if let status = $0.conflict {
                    let code = status == 409 ? "ConditionalRequestConflict" : "PreconditionFailed"
                    return (status, ["Content-Type": "application/xml"], "<Error><Code>\(code)</Code></Error>")
                }
                return (200, ["Content-Type": "application/xml"], "<CompleteMultipartUploadResult><ETag>&quot;complete&quot;</ETag></CompleteMultipartUploadResult>")
            case "HEAD":
                guard let writeID = $0.writeID else { return (404, [:], nil) }
                return (200, ["x-amz-meta-ksdrop-write-id": writeID], nil)
            case "abort": return (204, [:], nil)
            default:
                return request.operation.hasPrefix("part:") ? (200, ["ETag": "\"fixture-part\""], nil) : (403, [:], nil)
            }
        }
    }

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        let (status, headers, body) = respond(to: Request(method: request.method.rawValue, url: request.url) { request.headers.first(name: $0) })
        if let body { return .init(status: .init(statusCode: status), headers: HTTPHeaders(headers.map { ($0.key, $0.value) }), body: .init(string: body)) }
        return .init(status: .init(statusCode: status), headers: HTTPHeaders(headers.map { ($0.key, $0.value) }))
    }

    func shutdown() async throws {}
}

private final class PinnedR2URLProtocol: URLProtocol, @unchecked Sendable {
    private static let transports = Mutex<[String: PinnedR2Transport]>([:])

    static func register(_ transport: PinnedR2Transport) -> String {
        let id = UUID().uuidString
        transports.withLock { $0[id] = transport }
        return id
    }

    static func unregister(_ transport: PinnedR2Transport) {
        transports.withLock { $0 = $0.filter { $0.value !== transport } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod,
              let id = request.value(forHTTPHeaderField: "X-KsDrop-Test-Transport"),
              let transport = Self.transports.withLock({ $0[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, headers, body) = transport.respond(to: .init(method: method, url: url) { request.value(forHTTPHeaderField: $0) })
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let body, method != "HEAD" { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor UploadTestGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor FakeStorage: UploadStorage {
    let url: URL
    let slow: Bool
    var failFirst: Bool
    var failConnection: Bool
    var uploadedBytes: [Data] = []
    var attemptedIDs: [UUID] = []
    let beforeFinish: (@Sendable () async -> Void)?
    let uploadError: R2Issue?

    init(url: URL, failFirst: Bool = false, slow: Bool = false, failConnection: Bool = false,
         beforeFinish: (@Sendable () async -> Void)? = nil, uploadError: R2Issue? = nil) {
        self.url = url
        self.failFirst = failFirst
        self.slow = slow
        self.failConnection = failConnection
        self.beforeFinish = beforeFinish
        self.uploadError = uploadError
    }

    nonisolated func link(for file: StagedUpload) throws -> URL { url }

    func verifyPublicLink(_ url: URL) async throws {}

    func allowConnection() { failConnection = false }

    func verifyConnection() async throws {
        if failConnection { throw SetupIssue("Test connection failure.") }
    }

    func upload(file: StagedUpload, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try Task.checkCancellation()
        if slow { try await Task.sleep(for: .seconds(20)) }
        attemptedIDs.append(file.id)
        uploadedBytes.append(try Data(contentsOf: file.url))
        progress(0.5)
        await beforeFinish?()
        if let uploadError { throw uploadError }
        if failFirst {
            failFirst = false
            throw SetupIssue("Test upload failure.")
        }
        return url
    }
}
