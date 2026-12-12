import Observation
import ServiceManagement

@MainActor @Observable
final class LaunchAtLogin {
    private(set) var status: SMAppService.Status = .notRegistered
    let feedback = WorkspaceStatusSlot()

    // Pending approval is a registration, not permission to launch. Leave the
    // switch on so the user can cancel the request without visiting System Settings.
    var isRequested: Bool { status == .enabled || status == .requiresApproval }
    var needsApproval: Bool { status == .requiresApproval }

    private let readStatus: () -> SMAppService.Status
    private let register: () throws -> Void
    private let unregister: () throws -> Void

    convenience init() {
        let service = SMAppService.mainApp
        self.init(status: { service.status }, register: { try service.register() }, unregister: { try service.unregister() })
    }

    init(status: @escaping () -> SMAppService.Status, register: @escaping () throws -> Void,
         unregister: @escaping () throws -> Void) {
        self.readStatus = status
        self.register = register
        self.unregister = unregister
        refresh()
    }

    func refresh() {
        let current = readStatus()
        if current != status {
            status = current
            if isRequested {
                feedback.show(needsApproval ? .warning : .success, needsApproval
                    ? "Approve KsDrop in Login Items to launch it automatically."
                    : "Launch at login enabled.")
            } else {
                feedback.show(.success, "Launch at login disabled.")
            }
        }
    }

    func setRequested(_ requested: Bool) {
        refresh()
        guard requested != isRequested else { return }
        do {
            if requested { try register() } else { try unregister() }
            refresh()
        } catch {
            refresh()
            // System Settings can change the registration while the app is open.
            if requested == isRequested { return }
            feedback.show(.error, requested ? "Couldn’t enable launch at login." : "Couldn’t disable launch at login.")
        }
    }
}
