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
    @State private var domainID: String?

    private var active: Bool { flow.purpose == .sharing }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let connection = controller.connection {
                Label("Connected to \(connection.bucket)", systemImage: "checkmark.circle")
                if let address = connection.domain { Text(address).font(.callout).foregroundStyle(.secondary) }
            }
            if active && flow.busy {
                Button("Cancel") { flow.cancel() }
            } else if active && !flow.accounts.isEmpty {
                choices("Choose an account", items: flow.accounts, label: \.name, action: flow.choose)
            } else if active && flow.choosingSharingBucket {
                Text("KsDrop uses a built-in public R2 address for the new bucket. Anyone with a file link can open it.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Create Public Bucket") { flow.createPublicBucket() }.buttonStyle(.borderedProminent)
                    Button("Use Existing Bucket…") { flow.useExistingBucket() }
                }.disabled(controller.isBusy)
            } else if active && !flow.buckets.isEmpty {
                choices("Choose a bucket", items: flow.buckets, label: \.name, action: flow.choose)
            } else if active && (!flow.domains.isEmpty || flow.managedHost != nil) {
                addressChoices
            } else {
                Text("Connect your bucket to create public links.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(controller.connection == nil ? "Connect Cloudflare" : "Manage Cloudflare Setup") { flow.start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy || flow.busy || flow.choosing || flow.editingRetention)
            }
            if active && !flow.busy && flow.choosing { Button("Cancel") { flow.cancel() } }
            if controller.connection != nil && !(active && (flow.busy || flow.choosing)) {
                RetentionSettings(uploads: controller, flow: flow)
            }
            if flow.hasCloudflareSignIn && !flow.busy && !flow.choosing && !flow.editingRetention {
                Button("Forget Cloudflare Sign-In on This Mac") { flow.forgetCloudflareSignIn() }
                    .buttonStyle(.link)
                    .help("Keeps your connection, links, and bucket keys. The next settings action will ask you to sign in.")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choices<Item: Identifiable>(_ title: String, items: [Item], label: KeyPath<Item, String>, action: @escaping (Item) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(items) { item in Button(item[keyPath: label]) { action(item) } }
        }.disabled(controller.isBusy)
    }

    private var addressChoices: some View {
        let current = controller.connection?.domain.flatMap { URL(string: $0)?.host }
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
                    Button("Use Existing Bucket URL") { flow.connectSharing(host: host) }.buttonStyle(.borderedProminent)
                } else {
                    Button("Use Existing Bucket URL") { flow.connectSharing(host: host) }
                }
            }
        }.disabled(controller.isBusy)
    }
}
