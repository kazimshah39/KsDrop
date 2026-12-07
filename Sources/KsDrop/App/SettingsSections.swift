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

@MainActor @Observable
final class ConnectionDraft {
    var accountID: String
    var bucket: String
    var domain: String
    var accessKeyID: String
    var secretAccessKey = ""

    init(connection: R2Connection?) {
        accountID = connection?.accountID ?? ""
        bucket = connection?.bucket ?? ""
        domain = connection?.domain ?? ""
        accessKeyID = connection?.accessKeyID ?? ""
    }
}

@MainActor
struct ConnectionSettings: View {
    let controller: UploadController
    @Bindable var draft: ConnectionDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let connection = controller.connection {
                Label("Connected to \(connection.bucket)", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow { Text("Account ID"); TextField("Account ID", text: $draft.accountID).labelsHidden() }
                GridRow { Text("Bucket"); TextField("Bucket", text: $draft.bucket).labelsHidden() }
                GridRow { Text("Public domain"); TextField("files.example.com", text: $draft.domain).labelsHidden().accessibilityLabel("Public domain") }
                GridRow { Text("Access key ID"); TextField("Access key ID", text: $draft.accessKeyID).labelsHidden() }
                GridRow { Text("Secret access key"); SecureField("Secret access key", text: $draft.secretAccessKey).labelsHidden() }
            }
            .disabled(controller.isConnecting)
            if let error = controller.setupError {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Button(controller.isConnecting ? "Connecting…" : "Connect") { connect() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(controller.isBusy || controller.pendingName != nil || draft.secretAccessKey.isEmpty)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func connect() {
        let values = (draft.accountID, draft.bucket, draft.domain, draft.accessKeyID, draft.secretAccessKey)
        Task { [controller, weak draft] in
            await controller.connect(accountID: values.0, bucket: values.1, domain: values.2,
                                     accessKeyID: values.3, secretAccessKey: values.4)
            if controller.setupError == nil, controller.connection != nil { draft?.secretAccessKey = "" }
        }
    }
}
