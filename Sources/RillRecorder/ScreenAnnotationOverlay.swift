import AppKit

enum AnnotationPalette: Int, CaseIterable {
    case red = 0
    case yellow = 1
    case green = 2
    case blue = 3

    var color: NSColor {
        switch self {
        case .red: return NSColor.systemRed.withAlphaComponent(0.92)
        case .yellow: return NSColor.systemYellow.withAlphaComponent(0.95)
        case .green: return NSColor.systemGreen.withAlphaComponent(0.92)
        case .blue: return NSColor.systemBlue.withAlphaComponent(0.92)
        }
    }

    var title: String {
        switch self {
        case .red: return "红"
        case .yellow: return "黄"
        case .green: return "绿"
        case .blue: return "蓝"
        }
    }
}

struct AnnotationStroke {
    var points: [CGPoint]
    var colorIndex: Int
    var width: CGFloat
}

final class AnnotationWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AnnotationCanvasView: NSView {
    private(set) var strokes: [AnnotationStroke] = []
    private var activeStroke: [CGPoint] = []
    private var redoStrokes: [AnnotationStroke] = []
    private var colorIndex = 0
    private var lineWidth: CGFloat = 6
    var onClose: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)
        let allStrokes = strokes + (activeStroke.isEmpty ? [] : [AnnotationStroke(points: activeStroke, colorIndex: colorIndex, width: lineWidth)])
        for stroke in allStrokes {
            guard let first = stroke.points.first else { continue }
            let color = AnnotationPalette(rawValue: stroke.colorIndex)?.color ?? AnnotationPalette.red.color
            context.setStrokeColor(color.cgColor)
            context.setFillColor(color.cgColor)
            context.setLineWidth(stroke.width)
            if stroke.points.count == 1 {
                context.fillEllipse(in: CGRect(x: first.x - 3, y: first.y - 3, width: 6, height: 6))
                continue
            }
            context.beginPath()
            context.move(to: first)
            for point in stroke.points.dropFirst() { context.addLine(to: point) }
            context.strokePath()
        }
        context.restoreGState()
        drawHUD()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        activeStroke = [convert(event.locationInWindow, from: nil)]
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        activeStroke.append(convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if !activeStroke.isEmpty {
            strokes.append(AnnotationStroke(points: activeStroke, colorIndex: colorIndex, width: lineWidth))
            redoStrokes.removeAll()
        }
        activeStroke = []
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onClose?()
            return
        }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            if event.modifierFlags.contains(.shift) { redoLastStroke() } else { undoLastStroke() }
            return
        }
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            strokes.removeAll()
            redoStrokes.removeAll()
            needsDisplay = true
            return
        }
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let character = event.charactersIgnoringModifiers {
            if let number = Int(character), let palette = AnnotationPalette(rawValue: number - 1) {
                colorIndex = palette.rawValue
                return
            }
            if character == "-" { lineWidth = max(2, lineWidth - 2); return }
            if character == "=" || character == "+" { lineWidth = min(18, lineWidth + 2); return }
        }
        super.keyDown(with: event)
    }

    func addSelfTestStroke(colorIndex: Int = 0, lineWidth: CGFloat = 6) {
        let start = CGPoint(x: bounds.width * 0.2, y: bounds.height * 0.55)
        let end = CGPoint(x: bounds.width * 0.8, y: bounds.height * 0.55)
        self.colorIndex = colorIndex
        self.lineWidth = lineWidth
        strokes.append(AnnotationStroke(points: (0...24).map { index in
            CGPoint(x: start.x + (end.x - start.x) * CGFloat(index) / 24, y: start.y)
        }, colorIndex: colorIndex, width: lineWidth))
        needsDisplay = true
    }

    @discardableResult
    func undoLastStroke() -> Bool {
        guard let last = strokes.popLast() else { return false }
        redoStrokes.append(last)
        needsDisplay = true
        return true
    }

    @discardableResult
    func redoLastStroke() -> Bool {
        guard let last = redoStrokes.popLast() else { return false }
        strokes.append(last)
        needsDisplay = true
        return true
    }

    private func drawHUD() {
        let text = "标注中 · 拖动绘制 · 1红 2黄 3绿 4蓝 · -/+ 粗细 · ⌘Z 撤销 · ⇧⌘Z 重做 · C 清空 · Esc 结束"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let rect = NSRect(x: 18, y: 18, width: size.width + 28, height: size.height + 16)
        NSColor.black.withAlphaComponent(0.76).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
        (text as NSString).draw(at: NSPoint(x: rect.minX + 14, y: rect.minY + 8), withAttributes: attributes)
    }
}

@MainActor
final class ScreenAnnotationController {
    static let shared = ScreenAnnotationController()
    private(set) var isPresented = false
    private var windows: [AnnotationWindow] = []

    func begin() {
        guard !isPresented else { return }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        windows = screens.map { screen in
            let window = AnnotationWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.ignoresMouseEvents = false
            let canvas = AnnotationCanvasView(frame: CGRect(origin: .zero, size: screen.frame.size))
            canvas.onClose = { [weak self] in self?.end() }
            window.contentView = canvas
            window.orderFrontRegardless()
            return window
        }
        isPresented = true
        NSApp.activate(ignoringOtherApps: true)
        if let keyWindow = windows.first(where: { $0.screen == NSScreen.main }) ?? windows.first {
            keyWindow.makeKeyAndOrderFront(nil)
            if let canvas = keyWindow.contentView as? AnnotationCanvasView { keyWindow.makeFirstResponder(canvas) }
        }
    }

    func end() {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        isPresented = false
        NSApp.activate(ignoringOtherApps: true)
    }

    var currentCanvas: AnnotationCanvasView? {
        windows.first?.contentView as? AnnotationCanvasView
    }
}
