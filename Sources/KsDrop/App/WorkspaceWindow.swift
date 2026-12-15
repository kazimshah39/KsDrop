import AppKit
import SwiftUI

@MainActor
final class WorkspaceWindow: NSObject, NSWindowDelegate {
    enum Section: String, CaseIterable {
        case history = "History"
        case requests = "File Requests"
        case connection = "Cloudflare R2"
        case general = "General"

        var icon: String {
            switch self {
            case .history: "clock"
            case .requests: "tray.and.arrow.down"
            case .connection: "externaldrive"
            case .general: "gearshape"
            }
        }
    }

    @Observable
    final class Navigation {
        var section: Section = .history
        var requestSheet: FileRequestsView.Sheet?
    }

    private static let minimumContentSize = NSSize(width: 720, height: 350)
    private static let defaultContentSize = NSSize(width: 760, height: 500)
    private static let sizeKey = "workspaceContentSize"
    let navigation = Navigation()
    private let historyStatus = WorkspaceStatusSlot()
    private let launchAtLogin = LaunchAtLogin()
    private let controller: UploadController
    private let requests: FileRequestController
    private lazy var cloudflare = CloudflareConnectionFlow(uploads: controller, requests: requests, defaults: defaults)
    private let defaults: UserDefaults
    private let visibleFrame: (NSWindow) -> NSRect?
    private let setActivationPolicy: (NSApplication.ActivationPolicy) -> Void
    private var window: NSWindow?
    private var isPresented = false

    init(controller: UploadController, requests: FileRequestController? = nil, defaults: UserDefaults = .standard,
         visibleFrame: @escaping (NSWindow) -> NSRect? = { ($0.screen ?? NSScreen.main)?.visibleFrame },
         setActivationPolicy: @escaping (NSApplication.ActivationPolicy) -> Void = { _ = NSApp.setActivationPolicy($0) }) {
        self.controller = controller
        self.requests = requests ?? FileRequestController(defaults: defaults)
        self.defaults = defaults
        self.visibleFrame = visibleFrame
        self.setActivationPolicy = setActivationPolicy
    }

    func windowForPresentation(_ section: Section) -> NSWindow {
        if navigation.requestSheet == nil, cloudflare.sheet == nil { navigation.section = section }
        let window = window ?? makeWindow()
        if window.contentViewController == nil {
            let frame = window.frame
            let host = NSHostingController(rootView: WorkspaceView(controller: controller, requests: requests, navigation: navigation,
                                                                    cloudflare: cloudflare, historyStatus: historyStatus, launchAtLogin: launchAtLogin))
            host.sizingOptions = []
            window.contentViewController = host
            // Installing the hosting controller can reset the AppKit frame.
            window.setFrame(frame, display: false)
        }
        return window
    }

    func show(_ section: Section) {
        _ = windowForPresentation(section)
        if !isPresented {
            isPresented = true
            setActivationPolicy(.regular)
        }
        bringForwardIfPresented()
    }

    var isChangingCloudflareSettings: Bool { cloudflare.busy || cloudflare.sheet != nil }

    func connectCloudflare() {
        show(.connection)
        if navigation.requestSheet == nil { cloudflare.openSetup() }
    }

    func bringForwardIfPresented() {
        guard isPresented, let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        rememberContentSize()
    }

    func windowWillClose(_ notification: Notification) {
        rememberContentSize()
        cloudflare.closeSheet()
        cloudflare.cancel()
        navigation.requestSheet = nil
        // Release History work on close.
        window?.contentViewController = nil
        if isPresented {
            isPresented = false
            setActivationPolicy(.accessory)
        }
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let minimumFrame = sender.frameRect(forContentRect: NSRect(origin: .zero, size: Self.minimumContentSize)).size
        return NSSize(width: max(frameSize.width, minimumFrame.width),
                      height: max(frameSize.height, minimumFrame.height))
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "KsDrop"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = Self.minimumContentSize
        if let size = restoredContentSize(for: window) {
            let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            window.setFrame(frame, display: false)
        }
        window.center()
        self.window = window
        return window
    }

    private func rememberContentSize() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let size = window.contentRect(forFrameRect: window.frame).size
        defaults.set(["width": Double(size.width), "height": Double(size.height)], forKey: Self.sizeKey)
    }

    private func restoredContentSize(for window: NSWindow) -> NSSize? {
        guard let stored = defaults.dictionary(forKey: Self.sizeKey),
              let storedWidth = stored["width"] as? Double, storedWidth.isFinite, storedWidth > 0,
              let storedHeight = stored["height"] as? Double, storedHeight.isFinite, storedHeight > 0 else { return nil }
        let width = CGFloat(storedWidth)
        let height = CGFloat(storedHeight)
        let available = visibleFrame(window).map { window.contentRect(forFrameRect: $0).size }
        return NSSize(width: max(Self.minimumContentSize.width, min(width, available?.width ?? width)),
                      height: max(Self.minimumContentSize.height, min(height, available?.height ?? height)))
    }
}

@MainActor
private struct WorkspaceView: View {
    typealias Section = WorkspaceWindow.Section
    let controller: UploadController
    let requests: FileRequestController
    let navigation: WorkspaceWindow.Navigation
    let cloudflare: CloudflareConnectionFlow
    let historyStatus: WorkspaceStatusSlot
    let launchAtLogin: LaunchAtLogin

    private var status: WorkspaceStatus? {
        switch navigation.section {
        case .history: return historyStatus.current
        case .requests:
            return (requests.intakeError ?? requests.loadError).map(WorkspaceStatus.passiveError) ?? requests.feedback.current
        case .connection:
            return cloudflare.connectionStatus.current ?? controller.setupError.map(WorkspaceStatus.passiveError)
        case .general: return launchAtLogin.feedback.current
        }
    }

    var body: some View {
        // Keep navigation visible at every window size, without a sidebar toggle.
        HStack(spacing: 0) {
            List(Section.allCases, id: \.self, selection: Binding<Section?>(
                get: { navigation.section }, set: { if let section = $0 { navigation.section = section } }
            )) { section in
                Label(section.rawValue, systemImage: section.icon).tag(section)
            }
            .listStyle(.sidebar)
            .accessibilityLabel("KsDrop sections")
            .frame(width: 172)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                WorkspaceSectionHeader(status: status, section: navigation.section,
                                       showsStatus: navigation.requestSheet == nil && cloudflare.sheet == nil)
                Divider()
                switch navigation.section {
                case .history:
                    HistoryView(controller: controller, feedback: historyStatus)
                case .requests:
                    FileRequestsView(uploads: controller, requests: requests, cloudflare: cloudflare, sheet: Binding(
                        get: { navigation.requestSheet }, set: { navigation.requestSheet = $0 }
                    )) {
                        navigation.section = .connection
                        cloudflare.openSetup()
                    }
                case .connection:
                    ScrollView { ConnectionSettings(controller: controller, flow: cloudflare).padding(20) }
                case .general:
                    ScrollView { GeneralSettings(launchAtLogin: launchAtLogin).padding(20) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
