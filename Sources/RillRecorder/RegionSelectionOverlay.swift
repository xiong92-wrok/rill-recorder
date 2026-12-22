import AppKit

@MainActor
final class RegionSelectionOverlay: NSObject {
    static let shared = RegionSelectionOverlay()

    private var window: SelectionWindow?
    private var completion: ((CGRect?) -> Void)?

    private override init() {}

    func begin(on screen: NSScreen, completion: @escaping (CGRect?) -> Void) {
        finish(with: nil, notify: false)
        self.completion = completion

        let window = SelectionWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.setFrame(screen.frame, display: true)
        window.level = .screenSaver
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let selectionView = RegionSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
        selectionView.onComplete = { [weak self] rect in
            self?.finish(with: rect, notify: true)
        }
        selectionView.onCancel = { [weak self] in
            self?.finish(with: nil, notify: true)
        }
        window.contentView = selectionView
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(selectionView)
    }

    private func finish(with rect: CGRect?, notify: Bool) {
        let callback = completion
        completion = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
        if notify { callback?(rect) }
    }
}

private final class SelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class RegionSelectionView: NSView {
    var onComplete: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var dragStart: NSPoint?
    private var selection = NSRect.zero

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dim = NSColor.black.withAlphaComponent(0.38)
        let active = selection.standardized.intersection(bounds)

        if active.width > 1, active.height > 1 {
            dim.setFill()
            NSRect(x: 0, y: active.maxY, width: bounds.width, height: bounds.height - active.maxY).fill()
            NSRect(x: 0, y: 0, width: bounds.width, height: active.minY).fill()
            NSRect(x: 0, y: active.minY, width: active.minX, height: active.height).fill()
            NSRect(x: active.maxX, y: active.minY, width: bounds.width - active.maxX, height: active.height).fill()

            let border = NSBezierPath(rect: active)
            border.lineWidth = 2
            NSColor.systemBlue.setStroke()
            border.stroke()

            let label = "\(Int(active.width.rounded())) × \(Int(active.height.rounded())) 点"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let textSize = label.size(withAttributes: attributes)
            let labelOrigin = NSPoint(
                x: min(max(active.minX, 8), max(8, bounds.width - textSize.width - 20)),
                y: min(bounds.height - textSize.height - 14, active.maxY + 10)
            )
            let backgroundRect = NSRect(x: labelOrigin.x - 8, y: labelOrigin.y - 4, width: textSize.width + 16, height: textSize.height + 8)
            NSColor.black.withAlphaComponent(0.72).setFill()
            NSBezierPath(roundedRect: backgroundRect, xRadius: 7, yRadius: 7).fill()
            label.draw(at: labelOrigin, withAttributes: attributes)
        } else {
            dim.setFill()
            bounds.fill()
        }

        let hint = "拖动鼠标框选录制区域 · 至少 64×64 点 · 按 Esc 取消"
        let hintAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 17, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let hintSize = hint.size(withAttributes: hintAttributes)
        let hintRect = NSRect(
            x: (bounds.width - hintSize.width) / 2 - 18,
            y: bounds.height - 96,
            width: hintSize.width + 36,
            height: hintSize.height + 20
        )
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: hintRect, xRadius: 12, yRadius: 12).fill()
        hint.draw(at: NSPoint(x: hintRect.minX + 18, y: hintRect.minY + 10), withAttributes: hintAttributes)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        dragStart = point
        selection = NSRect(origin: point, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart else { return }
        let point = convert(event.locationInWindow, from: nil)
        selection = NSRect(
            x: min(dragStart.x, point.x),
            y: min(dragStart.y, point.y),
            width: abs(point.x - dragStart.x),
            height: abs(point.y - dragStart.y)
        ).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil }
        guard selection.width >= 64, selection.height >= 64 else {
            NSSound.beep()
            selection = .zero
            needsDisplay = true
            return
        }
        let topLeftY = bounds.height - selection.maxY
        let region = CGRect(
            x: selection.minX.rounded(),
            y: topLeftY.rounded(),
            width: selection.width.rounded(),
            height: selection.height.rounded()
        )
        onComplete?(region)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }
}
