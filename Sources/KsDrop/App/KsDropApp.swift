import AppKit
import SwiftUI
import KeyboardShortcuts
import UniformTypeIdentifiers

extension KeyboardShortcuts.Name {
    // Use a new identifier so installs that saved the old default get ⌘U too.
    static let uploadClipboard = Self("uploadClipboardCommandU", initial: .init(.u, modifiers: [.command]))
}

@main
struct KsDropApp: App {
    @NSApplicationDelegateAdaptor(KsDropAppDelegate.self) private var delegate
    var body: some Scene {
        // AppKit owns the single workspace window for this menu-bar app.
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.showWorkspace(.general) }
                        .keyboardShortcut(",", modifiers: .command)
                }
            }
    }
}

@MainActor
final class KsDropAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private lazy var controller = UploadController()
    private var indicator: MenuBarIndicator?
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var didStart = false
    private lazy var requests = FileRequestController()
    private lazy var workspaceWindow = WorkspaceWindow(controller: controller, requests: requests)

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard NSClassFromString("XCTestCase") == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        didStart = true
        StagedUpload.clearPreviousSession()
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = statusItem.button else { return }
        indicator = MenuBarIndicator(button: button, controller: controller)
        button.target = self
        button.action = #selector(togglePopover)
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: UploadPanel(
            controller: controller,
            uploadClipboard: { [weak self] in self?.uploadClipboard() },
            openWorkspace: { [weak self] section in self?.showWorkspace(section) },
            fileRequestsReady: { [weak self] in
                guard let self else { return false }
                return self.requests.available(for: self.controller.connection)
            },
            requestInProgress: { [weak self] in self?.requests.isCreating == true },
            requestActionBlocked: { [weak self] in
                guard let self else { return true }
                return self.requests.working != nil || self.workspaceWindow.isChangingCloudflareSettings
            },
            copyFileRequest: { [weak self] in await self?.copyFileRequest() ?? false },
            connectCloudflare: { [weak self] in
                self?.popover.performClose(nil)
                self?.workspaceWindow.connectCloudflare()
            }
        ))
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        KeyboardShortcuts.onKeyUp(for: .uploadClipboard) { [weak self] in self?.uploadClipboard() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard didStart else { return .terminateNow }
        controller.prepareToQuit()
        guard let task = controller.uploadTask else { return .terminateNow }
        Task {
            await task.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        popover.performClose(nil)
        workspaceWindow.bringForwardIfPresented()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if didStart { StagedUpload.clearCurrentSession() }
    }

    @objc private func togglePopover() {
        if popover.isShown { popover.performClose(nil) } else { showPopover() }
    }

    func showWorkspace(_ section: WorkspaceWindow.Section) {
        popover.performClose(nil)
        workspaceWindow.show(section)
    }

    func popoverDidShow(_ notification: Notification) {
        controller.acknowledgeAttention()
    }

    private func showPopover() {
        guard let button = statusItem?.button else { return }
        if !popover.isShown { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
        // Make the pop-up key first so activation does not bring the workspace forward.
        popover.contentViewController?.view.window?.makeKey()
        NSApp.activate()
    }

    @objc func uploadFiles(_ pasteboard: NSPasteboard, userData: String?, error _: AutoreleasingUnsafeMutablePointer<NSString?>) {
        Self.submitServiceInput(pasteboard, to: controller)
    }

    static func submitServiceInput(_ pasteboard: NSPasteboard, to controller: UploadController) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard urls.count == 1 else {
            controller.reportInputError("Select one local file or folder to upload.")
            return
        }
        // Both menu choices are explicit upload requests, regardless of the frontmost app.
        controller.submit(files: urls)
    }

    private func copyFileRequest() async -> Bool {
        guard !controller.isConnecting, !workspaceWindow.isChangingCloudflareSettings else { return false }
        guard let connection = controller.connection, requests.available(for: connection) else {
            showWorkspace(.requests)
            return false
        }
        let copied = await requests.create(using: connection)
        if !copied, let status = requests.feedback.current, status.kind == .error {
            controller.reportInputError(status.text, name: "Couldn’t copy the request link")
        }
        return copied
    }

    func uploadClipboard() {
        let board = NSPasteboard.general
        let items = board.pasteboardItems ?? []
        guard items.count == 1, let item = items.first else {
            controller.reportInputError("Copy one file, folder, or image before uploading.")
            return
        }
        if let raw = item.string(forType: .fileURL), let url = URL(string: raw), url.isFileURL {
            controller.submitClipboardFile(url)
            return
        }
        // Some apps include a URL or caption alongside actual image bytes. Never fetch
        // the URL, but accept the image representation when one was explicitly copied.
        if let data = item.data(forType: .png) {
            controller.submit(image: data, filename: "Clipboard.png")
        } else if let data = item.data(forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier)) {
            controller.submit(image: data, filename: "Clipboard.jpg")
        } else if let data = item.data(forType: .tiff) {
            controller.submit(image: data, filename: "Clipboard.tiff")
        } else {
            controller.reportInputError("Copy one local file, folder, or image, not text or a link.")
        }
    }
}
