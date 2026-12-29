import SwiftUI
#if canImport(AVFoundation) && os(iOS)
import AVFoundation
import UIKit
#endif

// MARK: - Pairing QR Code Scanner Sheet (Camera + Simulator-Safe Fallback)

public struct MobileQRScannerSheet: View {
    public let onScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var manualURI: String = ""
    @State private var scannerError: String? = nil

    public init(onScanned: @escaping (String) -> Void) {
        self.onScanned = onScanned
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                #if canImport(AVFoundation) && os(iOS)
                if AVCaptureDevice.default(for: .video) != nil {
                    ZStack(alignment: .bottom) {
                        QRCameraPreviewView(
                            onCodeScanned: { code in
                                onScanned(code)
                                dismiss()
                            },
                            onError: { err in
                                scannerError = err
                            }
                        )
                        .ignoresSafeArea(edges: .horizontal)

                        VStack(spacing: 8) {
                            Text("Point camera at `wechatrelay://connect?...` QR code")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.65))
                                .clipShape(Capsule())
                            if let err = scannerError {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 4)
                                    .background(Color.black.opacity(0.7))
                                    .clipShape(Capsule())
                            }
                        }
                        .padding(.bottom, 24)
                    }
                } else {
                    simulatorFallbackView
                }
                #else
                simulatorFallbackView
                #endif
            }
            .navigationTitle("Scan Pairing QR")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private var simulatorFallbackView: some View {
        Form {
            Section("Camera Unavailable") {
                Text("No camera hardware detected (e.g. iOS Simulator). Paste a `wechatrelay://connect?...` pairing URI below to test pairing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Pairing URI") {
                TextField("wechatrelay://connect?url=https://...&token=...", text: $manualURI)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Button("Apply Pairing URI") {
                    let trimmed = manualURI.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        onScanned(trimmed)
                        dismiss()
                    }
                }
                .disabled(manualURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}

#if canImport(AVFoundation) && os(iOS)
private struct QRCameraPreviewView: UIViewControllerRepresentable {
    let onCodeScanned: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> QRCameraViewController {
        let vc = QRCameraViewController()
        vc.onCodeScanned = onCodeScanned
        vc.onError = onError
        return vc
    }

    func updateUIViewController(_ uiViewController: QRCameraViewController, context: Context) {}
}

private final class QRCameraViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeScanned: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didScan = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        checkPermissionAndConfigure()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.stopRunning()
            }
        }
    }

    private func checkPermissionAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.onError?("Camera permission denied.")
                    }
                }
            }
        default:
            onError?("Camera permission denied in Settings.")
        }
    }

    private func configureSession() {
        guard let device = AVCaptureDevice.default(for: .video) else {
            onError?("No video camera available.")
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) {
                session.addInput(input)
            }
            let output = AVCaptureMetadataOutput()
            if session.canAddOutput(output) {
                session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
                output.metadataObjectTypes = [.qr]
            }
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            self.previewLayer = layer

            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.startRunning()
            }
        } catch {
            onError?("Camera setup failed: \(error.localizedDescription)")
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didScan,
              let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue,
              !value.isEmpty else { return }
        didScan = true
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.stopRunning()
        }
        onCodeScanned?(value)
    }
}
#endif

// MARK: - Full-Screen Image Lightbox Sheet

public struct MobileMediaLightboxView: View {
    public let image: PlatformImage
    public let title: String
    public let fileURL: URL?

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    public init(image: PlatformImage, title: String = "Media Preview", fileURL: URL? = nil) {
        self.image = image
        self.title = title
        self.fileURL = fileURL
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { val in
                                scale = max(1.0, min(5.0, lastScale * val))
                            }
                            .onEnded { _ in
                                lastScale = scale
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(duration: 0.25)) {
                            if scale > 1.2 {
                                scale = 1.0
                                lastScale = 1.0
                            } else {
                                scale = 2.5
                                lastScale = 2.5
                            }
                        }
                    }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if let url = fileURL {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
    }
}
