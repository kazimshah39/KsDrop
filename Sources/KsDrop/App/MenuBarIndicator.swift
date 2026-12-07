import AppKit
import Observation

@MainActor
final class MenuBarIndicator: NSObject {
    struct Appearance: Equatable {
        let isBusy: Bool
        let needsAttention: Bool

        static func resolve(phase: UploadController.Phase, needsAttention: Bool) -> Self {
            Self(isBusy: phase != .idle, needsAttention: needsAttention)
        }
    }

    private struct Artwork: Equatable {
        let dot: Bool
        let underline: Bool
        let tint: NSColor?
    }

    private static let artworkSize = NSSize(width: 23, height: 23)
    private static let brandMark = NSImage(named: "KsDropMark")

    static func busyTint(for appearance: NSAppearance) -> NSColor {
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 92.0 / 255, green: 224.0 / 255, blue: 205.0 / 255, alpha: 1)
        }
        return NSColor(srgbRed: 0, green: 104.0 / 255, blue: 94.0 / 255, alpha: 1)
    }

    private final class AppearanceObserver: NSView {
        var onChange: (() -> Void)?

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            onChange?()
        }
    }

    private weak var button: NSStatusBarButton?
    private let controller: UploadController
    private var lastArtwork: Artwork?

    init(button: NSStatusBarButton, controller: UploadController) {
        self.button = button
        self.controller = controller
        super.init()
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel("KsDrop")
        let appearanceObserver = AppearanceObserver(frame: .zero)
        appearanceObserver.onChange = { [weak self] in self?.update() }
        button.addSubview(appearanceObserver)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        observe()
    }

    @objc nonisolated private func displayOptionsChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.update() }
    }

    private func observe() {
        withObservationTracking {
            update()
        } onChange: { [weak self] in
            // Observation fires before mutation. Read the settled state on the next actor turn.
            Task { @MainActor [weak self] in self?.observe() }
        }
    }

    private func update() {
        guard let button else { return }
        let phase = controller.phase
        let unread = controller.hasUnreadFailures
        let appearance = Appearance.resolve(phase: phase, needsAttention: controller.needsAttention)
        let workspace = NSWorkspace.shared
        let monochrome = workspace.accessibilityDisplayShouldDifferentiateWithoutColor || workspace.accessibilityDisplayShouldIncreaseContrast
        let tint = appearance.isBusy && !monochrome ? Self.busyTint(for: button.effectiveAppearance) : nil
        let artwork = Artwork(dot: appearance.needsAttention, underline: appearance.isBusy, tint: tint)
        if artwork != lastArtwork {
            lastArtwork = artwork
            button.image = Self.image(showDot: artwork.dot, showUnderline: artwork.underline, tint: artwork.tint)
        }

        var details: [String] = []
        switch phase {
        case let .preparing(name, isFolder):
            let activity = isFolder ? "Creating ZIP" : "Preparing file"
            details.append(controller.isCancelling ? "Cancelling \(name)" : "\(activity): \(name)")
        case let .uploading(name, fraction, finishing):
            if controller.isCancelling { details.append("Cancelling \(name)") }
            else if finishing { details.append("Finishing \(name)") }
            else { details.append("Uploading \(name), \(Int(fraction * 100))%") }
        case .idle: break
        }
        if case .uploading = phase, controller.activeLinkCopied, !controller.isCancelling {
            details.append("Link copied")
        }
        if unread { details.append("New upload or connection error") }
        if controller.connection == nil { details.append("R2 setup needed") }
        else if controller.pendingName != nil { details.append("Upload confirmation needed") }
        let value = details.isEmpty ? nil : details.joined(separator: ". ")
        button.setAccessibilityValue(value)
        button.toolTip = value.map { "KsDrop — \($0)" } ?? "KsDrop"
    }

    static func image(showDot: Bool, showUnderline: Bool, tint: NSColor? = nil) -> NSImage {
        let mark = brandMark
        let image = NSImage(size: artworkSize, flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            if tint != nil {
                context.saveGState()
                context.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            if let mark {
                mark.draw(in: NSRect(x: center.x - mark.size.width / 2, y: center.y - mark.size.height / 2,
                                     width: mark.size.width, height: mark.size.height))
            }
            NSColor.black.setFill()
            if showDot {
                NSBezierPath(ovalIn: NSRect(x: bounds.maxX - 4, y: bounds.maxY - 4, width: 3.5, height: 3.5)).fill()
            }
            if showUnderline {
                NSBezierPath(roundedRect: NSRect(x: center.x - 3.5, y: 1, width: 7, height: 1.5), xRadius: 0.75, yRadius: 0.75).fill()
            }
            if let tint {
                context.setBlendMode(.sourceIn)
                context.setFillColor(tint.cgColor)
                context.fill(bounds)
                context.endTransparencyLayer()
                context.restoreGState()
            }
            return true
        }
        // A colored image avoids status-bar template rendering overriding the tint.
        image.isTemplate = tint == nil
        return image
    }
}
