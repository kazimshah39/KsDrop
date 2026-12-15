import AppKit
import ServiceManagement
import SwiftUI

@MainActor
struct GeneralSettings: View {
    let launchAtLogin: LaunchAtLogin

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Launch at Login").accessibilityHidden(true)
                LaunchAtLoginSwitch(launchAtLogin: launchAtLogin)
                    .fixedSize()
            }
            if launchAtLogin.needsApproval {
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { launchAtLogin.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchAtLogin.refresh()
        }
    }
}

// The SwiftUI switch can first draw without its thumb in the hosted workspace.
// Initialize the AppKit control before display rather than waiting for a redraw.
@MainActor
struct LaunchAtLoginSwitch: NSViewRepresentable {
    let launchAtLogin: LaunchAtLogin

    func makeCoordinator() -> Coordinator { Coordinator(launchAtLogin) }

    func makeNSView(context: Context) -> NSSwitch {
        let control = NSSwitch()
        control.setAccessibilityLabel("Launch at Login")
        control.target = context.coordinator
        control.action = #selector(Coordinator.toggle(_:))
        control.state = launchAtLogin.isRequested ? .on : .off
        return control
    }

    func updateNSView(_ control: NSSwitch, context: Context) {
        context.coordinator.launchAtLogin = launchAtLogin
        let state: NSControl.StateValue = launchAtLogin.isRequested ? .on : .off
        if control.state != state { control.state = state }
    }

    @MainActor
    final class Coordinator: NSObject {
        var launchAtLogin: LaunchAtLogin

        init(_ launchAtLogin: LaunchAtLogin) { self.launchAtLogin = launchAtLogin }

        @objc func toggle(_ sender: NSSwitch) {
            launchAtLogin.setRequested(sender.state == .on)
            // If registration failed, put the switch back in its actual state.
            let state: NSControl.StateValue = launchAtLogin.isRequested ? .on : .off
            if sender.state != state { sender.state = state }
        }
    }
}

@MainActor
struct ConnectionSettings: View {
    let controller: UploadController
    let flow: CloudflareConnectionFlow
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let connection = controller.connection {
                Label("Connected to \(connection.bucket)", systemImage: "checkmark.circle")
                if let address = connection.domain { Text(address).font(.callout).foregroundStyle(.secondary) }
            } else {
                Text("Connect your bucket to create public links.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(controller.connection == nil ? "Connect Cloudflare…" : "Manage Cloudflare Setup…") { flow.openSetup() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!flow.canOpenSheet)
                if flow.sheet == nil && flow.busy && flow.purpose == .retention {
                    Button("Cancel Check") { flow.cancel() }
                }
            }
            if controller.connection != nil {
                RetentionSettings(flow: flow)
            }
            if flow.hasCloudflareSignIn {
                Button("Forget Cloudflare Sign-In on This Mac") { flow.forgetCloudflareSignIn() }
                    .buttonStyle(.link)
                    .disabled(flow.busy || flow.sheet != nil)
                    .help("Keeps your connection, links, and bucket keys. The next settings action will ask you to sign in.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: Binding(get: { flow.sheet }, set: { if $0 == nil { flow.closeSheet() } })) { panel in
            switch panel {
            case .setup: CloudflareSetupSheet(uploads: controller, flow: flow)
            case .retention(let target): RetentionSheet(target: target, uploads: controller, flow: flow)
            }
        }
    }
}

@MainActor
private struct CloudflareSetupSheet: View {
    let uploads: UploadController
    let flow: CloudflareConnectionFlow
    @State private var domainID: String?
    @State private var openingStatus: WorkspaceStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Cloudflare Setup").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if !flow.busy {
                steps.disabled(uploads.isBusy)
            }
            WorkspaceStatusMessage(status: flow.connectionStatus.current == openingStatus ? nil : flow.connectionStatus.current,
                                   announcesResults: flow.sheet != nil)
            HStack {
                Spacer()
                Button("Cancel") { flow.closeSheet() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(flow.committing)
            }
        }
        .padding(20)
        .frame(width: 460)
        .interactiveDismissDisabled(flow.committing)
        .task {
            openingStatus = flow.connectionStatus.current
            flow.start(.sharing)
        }
    }

    @ViewBuilder private var steps: some View {
        if !flow.accounts.isEmpty {
            choices("Choose an account", items: flow.accounts, label: \.name, action: flow.choose)
        } else if flow.choosingSharingBucket {
            Text("A new bucket uses Cloudflare’s built-in r2.dev address. Anyone with a file link can open it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Create Public Bucket") { flow.createPublicBucket() }.buttonStyle(.borderedProminent)
                Button("Use Existing Bucket…") { flow.useExistingBucket() }
            }
        } else if !flow.buckets.isEmpty {
            choices("Choose a bucket", items: flow.buckets, label: \.name, action: flow.choose)
        } else if !flow.domains.isEmpty || flow.managedHost != nil {
            addressChoices
        } else {
            Button("Try Again") { flow.start(.sharing) }.buttonStyle(.borderedProminent)
        }
    }

    private func choices<Item: Identifiable>(_ title: String, items: [Item], label: KeyPath<Item, String>, action: @escaping (Item) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 6) { choiceButtons(items, label: label, action: action) }
                ScrollView { LazyVStack(alignment: .leading, spacing: 6) { choiceButtons(items, label: label, action: action) } }
            }
            .frame(maxHeight: 240)
        }
    }

    private func choiceButtons<Item: Identifiable>(_ items: [Item], label: KeyPath<Item, String>, action: @escaping (Item) -> Void) -> some View {
        ForEach(items) { item in Button(item[keyPath: label]) { action(item) } }
    }

    private var addressChoices: some View {
        let current = uploads.connection?.domain.flatMap { URL(string: $0)?.host }
        let domain = flow.domains.first(where: { $0.id == (domainID ?? current) }) ?? flow.domains.first
        return VStack(alignment: .leading, spacing: 8) {
            if let domain {
                if flow.domains.count > 1 {
                    Picker("Custom domain", selection: Binding(get: { domain.id }, set: { domainID = $0 })) {
                        ForEach(flow.domains) { Text($0.domain).tag($0.id) }
                    }
                } else { Text(domain.domain) }
                Button("Use Custom Domain") { flow.connectSharing(host: domain.domain) }
                    .buttonStyle(.borderedProminent)
            }
            if let host = flow.managedHost {
                if domain != nil { Divider().padding(.vertical, 2) }
                Text(host)
                Text("Cloudflare rate-limits this address.").font(.callout).foregroundStyle(.secondary)
                if domain == nil {
                    Button("Use r2.dev Address") { flow.connectSharing(host: host) }.buttonStyle(.borderedProminent)
                } else {
                    Button("Use r2.dev Address") { flow.connectSharing(host: host) }
                }
            }
        }
    }
}
