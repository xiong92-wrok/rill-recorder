import AppKit
import SwiftUI

/// Fits the restored SwiftUI window inside the current screen's usable work area.
/// The compact layout can then scroll when the user deliberately resizes it smaller.
struct WindowFitConfigurator: NSViewRepresentable {
    final class Coordinator {
        var configured = false
        var attempts = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = ReportingView()
        view.onMoveToWindow = { [weak coordinator = context.coordinator] window in
            guard let coordinator, !coordinator.configured else { return }
            DispatchQueue.main.async {
                Self.configure(window: window, coordinator: coordinator)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard !context.coordinator.configured else { return }
        DispatchQueue.main.async {
            Self.configure(window: nsView.window, coordinator: context.coordinator)
        }
    }

    @MainActor
    private static func configure(window: NSWindow?, coordinator: Coordinator) {
        guard !coordinator.configured else { return }
        guard let window, let screen = window.screen ?? NSScreen.main else {
            coordinator.attempts += 1
            if coordinator.attempts < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    configure(window: window, coordinator: coordinator)
                }
            }
            return
        }

        let visible = screen.visibleFrame
        let margin: CGFloat = 12
        let maxWidth = max(620, visible.width - margin * 2)
        let maxHeight = max(480, visible.height - margin * 2)
        let minimumWidth = min(660, maxWidth)
        let minimumHeight = min(500, maxHeight)

        window.minSize = NSSize(width: minimumWidth, height: minimumHeight)

        var frame = window.frame
        frame.size.width = min(max(frame.width, minimumWidth), maxWidth)
        frame.size.height = min(max(frame.height, minimumHeight), maxHeight)
        frame.origin.x = min(max(frame.origin.x, visible.minX + margin), visible.maxX - margin - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY + margin), visible.maxY - margin - frame.height)

        if !window.frame.equalTo(frame) {
            window.setFrame(frame, display: true)
        }
        coordinator.configured = true
    }
}

private final class ReportingView: NSView {
    var onMoveToWindow: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { onMoveToWindow?(window) }
    }
}
