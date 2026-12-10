import AppKit
import ServiceManagement
import SwiftUI

@MainActor
struct GeneralSettings: View {
    @State private var launchAtLogin = LaunchAtLogin()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Launch at Login").accessibilityHidden(true)
                LaunchAtLoginSwitch(launchAtLogin: launchAtLogin)
                    .fixedSize()
            }
            if launchAtLogin.needsApproval {
                Text("Approve KsDrop in Login Items to launch it automatically.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let error = launchAtLogin.errorMessage {
                Text(error).font(.callout).foregroundStyle(.red)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let connection = controller.connection {
                Label("Connected to \(connection.bucket)", systemImage: "checkmark.circle")
                Text(connection.domain).font(.callout).foregroundStyle(.secondary)
            }
            if let message = flow.message {
                ProgressView(message).controlSize(.small)
            } else if !flow.accounts.isEmpty {
                choices("Choose an account", items: flow.accounts, label: \.name, action: flow.choose)
            } else if !flow.buckets.isEmpty {
                choices("Choose a bucket", items: flow.buckets, label: \.name, action: flow.choose)
            } else if !flow.domains.isEmpty {
                domainChoices
            } else {
                Text("Sign in to Cloudflare to connect your bucket and set up File Requests.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(controller.connection == nil ? "Connect Cloudflare" : "Manage Cloudflare Setup") { flow.start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy)
            }
            if flow.busy || flow.choosing { Button("Cancel") { flow.cancel() } }
            if let error = flow.error ?? controller.setupError {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choices<Item: Identifiable>(_ title: String, items: [Item], label: KeyPath<Item, String>, action: @escaping (Item) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(items) { item in Button(item[keyPath: label]) { action(item) } }
        }.disabled(controller.isBusy)
    }

    private var domainChoices: some View {
        let domain = flow.domains.first(where: { $0.id == domainID }) ?? flow.domains.first
        return VStack(alignment: .leading, spacing: 8) {
            if flow.domains.count > 1 {
                Picker("Public domain", selection: Binding(get: { domain?.id }, set: { domainID = $0 })) {
                    ForEach(flow.domains) { Text($0.domain).tag(Optional($0.id)) }
                }
            } else if let domain { Text(domain.domain) }
            Text("Use a bucket that no public Worker or other gateway serves. KsDrop can protect only the domains connected directly to R2.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if flow.needsDevelopmentURLApproval {
                Text("Turning off the public r2.dev address will stop links that use it. Your custom domains will stay on.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Button(flow.needsDevelopmentURLApproval ? "Turn Off r2.dev & Connect" : "Connect Bucket") {
                if let domain { flow.choose(domain, allowDisableDevelopmentURL: flow.needsDevelopmentURLApproval) }
            }.buttonStyle(.borderedProminent).disabled(domain == nil || controller.isBusy)
        }
    }
}
