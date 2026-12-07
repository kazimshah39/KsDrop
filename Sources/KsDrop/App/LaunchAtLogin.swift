import Observation
import ServiceManagement

@MainActor @Observable
final class LaunchAtLogin {
    private(set) var status: SMAppService.Status = .notRegistered
    private(set) var errorMessage: String?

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
            errorMessage = nil
        }
    }

    func setRequested(_ requested: Bool) {
        refresh()
        guard requested != isRequested else { return }
        do {
            if requested { try register() } else { try unregister() }
            refresh()
            errorMessage = nil
        } catch {
            refresh()
            // System Settings can change the registration while the app is open.
            if requested == isRequested { return }
            errorMessage = requested ? "Couldn’t enable launch at login." : "Couldn’t disable launch at login."
        }
    }
}
