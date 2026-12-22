import AppKit
import AVFoundation
import QuartzCore

enum CameraPiPError: LocalizedError {
    case unavailable
    case denied
    case setup(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "没有找到可用摄像头。"
        case .denied: return "摄像头权限未开启。请前往“系统设置 → 隐私与安全性 → 摄像头”，允许 Rill Recorder 后重试。"
        case .setup(let message): return "摄像头画中画创建失败：\(message)"
        }
    }
}

final class CameraPreviewContentView: NSView {
    let previewLayer: CALayer
    private let closeButton: NSButton

    init(frame: NSRect, previewLayer: CALayer, onClose: @escaping () -> Void) {
        self.previewLayer = previewLayer
        self.closeButton = ClosureButton(title: "×", target: nil, action: nil)
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderWidth = 2
        layer?.borderColor = NSColor.white.withAlphaComponent(0.7).cgColor
        previewLayer.frame = bounds
        previewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(previewLayer)

        closeButton.bezelStyle = .circular
        closeButton.isBordered = false
        closeButton.font = .systemFont(ofSize: 18, weight: .bold)
        closeButton.contentTintColor = .white
        closeButton.wantsLayer = true
        closeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.48).cgColor
        closeButton.layer?.cornerRadius = 11
        closeButton.toolTip = "关闭摄像头画中画"
        (closeButton as? ClosureButton)?.onClick = onClose
        addSubview(closeButton)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        previewLayer.frame = bounds
        closeButton.frame = NSRect(x: bounds.maxX - 28, y: bounds.maxY - 28, width: 22, height: 22)
    }
}

final class ClosureButton: NSButton {
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title
        self.target = self
        self.action = #selector(fire)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func fire() { onClick?() }
}

@MainActor
final class CameraPiPController: ObservableObject {
    static let shared = CameraPiPController()
    @Published private(set) var isPresented = false
    @Published private(set) var statusMessage = ""
    private var session: AVCaptureSession?
    private var window: NSWindow?
    private let sessionQueue = DispatchQueue(label: "app.rillrecorder.camera", qos: .userInitiated)
    private let size = CGSize(width: 240, height: 180)
    var presentedWindowFrame: NSRect? { window?.frame }
    var presentedWindowVisible: Bool { window?.isVisible == true }

    func toggle() {
        if isPresented { end() } else { Task { await begin() } }
    }

    func begin() async {
        guard !isPresented else { return }
        statusMessage = "正在请求摄像头权限…"
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .video) { continuation.resume(returning: $0) }
            }
            guard granted else {
                statusMessage = CameraPiPError.denied.localizedDescription
                return
            }
        default:
            statusMessage = CameraPiPError.denied.localizedDescription
            return
        }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified)
            ?? AVCaptureDevice.default(for: .video) else {
            statusMessage = CameraPiPError.unavailable.localizedDescription
            return
        }

        let captureSession = AVCaptureSession()
        do {
            captureSession.beginConfiguration()
            captureSession.sessionPreset = .high
            let input = try AVCaptureDeviceInput(device: device)
            guard captureSession.canAddInput(input) else { throw CameraPiPError.setup("会话拒绝了摄像头输入。") }
            captureSession.addInput(input)
            captureSession.commitConfiguration()
        } catch {
            statusMessage = error.localizedDescription
            return
        }

        await withCheckedContinuation { continuation in
            sessionQueue.async {
                captureSession.startRunning()
                continuation.resume()
            }
        }
        guard captureSession.isRunning else {
            statusMessage = CameraPiPError.setup("摄像头预览没有启动。").localizedDescription
            return
        }
        let preview = AVCaptureVideoPreviewLayer(session: captureSession)
        preview.videoGravity = .resizeAspectFill
        preview.backgroundColor = NSColor.black.cgColor
        session = captureSession
        present(previewLayer: preview, syntheticBackground: nil)
        statusMessage = "摄像头画中画已开启，可在主显示器或区域录制中看到。"
    }

    func presentForSelfTest() {
        let layer = CALayer()
        layer.backgroundColor = NSColor.systemTeal.cgColor
        present(previewLayer: layer, syntheticBackground: nil)
        statusMessage = "摄像头窗口布局自检"
    }

    private func present(previewLayer: CALayer, syntheticBackground: NSColor?) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let origin = CGPoint(
            x: screen.visibleFrame.maxX - size.width - 28,
            y: screen.visibleFrame.minY + 28
        )
        let frame = CGRect(origin: origin, size: size)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isMovableByWindowBackground = true
        let content = CameraPreviewContentView(frame: CGRect(origin: .zero, size: size), previewLayer: previewLayer, onClose: { [weak self] in self?.end() })
        window.contentView = content
        window.orderFrontRegardless()
        self.window = window
        isPresented = true
    }

    func end() {
        window?.orderOut(nil)
        window = nil
        if let session {
            sessionQueue.async { session.stopRunning() }
            self.session = nil
        }
        isPresented = false
        statusMessage = "摄像头画中画已关闭。"
    }
}
