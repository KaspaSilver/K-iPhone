import SwiftUI
import AVFoundation

extension View {
    /// The bar over a camera is dark whatever the theme, so the title and Cancel read over the picture (audit
    /// 2026-12-10-6 UI2). Off the camera (asking for access, refused) it follows the theme.
    func cameraChrome(_ overCamera: Bool) -> some View {
        self.toolbarColorScheme(overCamera ? .dark : nil, for: .navigationBar)
            .toolbarBackground(overCamera ? .visible : .automatic, for: .navigationBar)
            .toolbarBackground(Color.black.opacity(0.55), for: .navigationBar)
    }
}

/// A view that scans QR codes using the device camera
struct QRScannerView: View {
    @Environment(\.dismiss) private var dismiss
    var title: LocalizedStringKey = "Scan QR Code"
    var hint: LocalizedStringKey = "Point camera at a QR code"
    /// A screen's first step rather than a sheet of its own: it stays up after a scan, with Paste beside Cancel.
    var isStep = false
    /// Why a code won't do: shown over the camera, which goes on looking. Nil takes it.
    var refusal: (String) -> String? = { _ in nil }
    let onScan: (String) -> Void

    @State private var refused: String?

    @State private var isAuthorized = false
    @State private var showPermissionDenied = false

    var body: some View {
        NavigationStack {
            ZStack {
                if isAuthorized {
                    QRScannerRepresentable(onScan: take)
                        .ignoresSafeArea()

                    // Scanning overlay
                    VStack {
                        Spacer()

                        // Scanning frame indicator
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.white, lineWidth: 3)
                            .frame(width: 250, height: 250)
                            .background(Color.clear)

                        Spacer()

                        VStack(spacing: 8) {
                            Text(hint)
                                .font(.headline)
                                .foregroundColor(.white)
                            if let refused {
                                Text(verbatim: refused)
                                    .font(.subheadline)
                                    .foregroundColor(.orange)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding()
                        .background(.ultraThinMaterial)
                        .cornerRadius(8)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 50)
                    }
                    // over the camera: dark glass whatever the theme, so the white hint reads (audit 2026-12-10-6 UI2)
                    .environment(\.colorScheme, .dark)
                } else if showPermissionDenied {
                    VStack(spacing: 20) {
                        Image(systemName: "camera.fill")
                            .font(.scaled(size: 60))
                            .foregroundColor(.secondary)

                        Text("Camera Access Required")
                            .font(.title2)
                            .fontWeight(.semibold)

                        Text("Please enable camera access in Settings to scan QR codes.")
                            .font(.body)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)

                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        // black on the accent, as every button
                        .foregroundColor(.black)
                        .buttonStyle(.borderedProminent)

                        // Paste works without the camera
                        if let refused {
                            Text(verbatim: refused)
                                .font(.subheadline)
                                .foregroundColor(.orange)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding()
                } else {
                    ProgressView("Requesting camera access...")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .cameraChrome(isAuthorized)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if isStep {
                        Button("Paste") { _ = take(UIPasteboard.general.string ?? "") }
                    }
                }
            }
        }
        .task {
            await checkCameraPermission()
        }
    }

    private func checkCameraPermission() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            isAuthorized = true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            await MainActor.run {
                isAuthorized = granted
                showPermissionDenied = !granted
            }
        case .denied, .restricted:
            await MainActor.run {
                showPermissionDenied = true
            }
        @unknown default:
            await MainActor.run {
                showPermissionDenied = true
            }
        }
    }

    /// False when the code won't do and the camera should go on.
    private func take(_ code: String) -> Bool {
        if let why = refusal(code) {
            if refused != why { Haptics.error() }
            refused = why
            return false
        }
        // Provide haptic feedback
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)

        onScan(code)
        if !isStep { dismiss() }
        return true
    }
}

// MARK: - UIKit Scanner Wrapper

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onScan: (String) -> Bool

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        controller.onScan = onScan
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

private class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScan: ((String) -> Bool)?

    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    /// Start and stop in order on one queue: a start still running on another queue when the
    /// scanner closed right after opening outran the stop, and the camera stayed on (audit
    /// 2026-11-27).
    private let sessionQueue = DispatchQueue(label: "com.kachat.qrscanner.session", qos: .userInitiated)
    private var hasScanned = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupCamera()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startScanning()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopScanning()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        previewLayer?.followInterfaceOrientation(of: view)
    }

    private func setupCamera() {
        let session = AVCaptureSession()

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
            return
        }

        if session.canAddInput(input) {
            session.addInput(input)
        }

        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
        }

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)

        self.captureSession = session
        self.previewLayer = preview
    }

    private func startScanning() {
        hasScanned = false
        guard let session = captureSession else { return }
        sessionQueue.async {
            if !session.isRunning { session.startRunning() }
        }
    }

    private func stopScanning() {
        // Whatever `isRunning` says now: a start may still be queued.
        guard let session = captureSession else { return }
        sessionQueue.async {
            session.stopRunning()
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !hasScanned,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let code = object.stringValue else {
            return
        }

        hasScanned = true
        if onScan?(code) == false { hasScanned = false } else { stopScanning() }
    }
}

#Preview {
    QRScannerView { code in
        AppLog.log("%@", "Scanned: \(code)")
    }
}

extension AVCaptureVideoPreviewLayer {
    /// Turns the camera's picture with the screen: an iPad turned sideways showed it on its side
    /// (audit 2026-12-10-3 L16). Called on every layout, so a turn follows.
    @MainActor
    func followInterfaceOrientation(of view: UIView) {
        guard let connection, let scene = view.window?.windowScene else { return }
        let orientation = scene.effectiveGeometry.interfaceOrientation
        if #available(iOS 17.0, *) {
            let angle: CGFloat
            switch orientation {
            case .landscapeLeft: angle = 180
            case .landscapeRight: angle = 0
            case .portraitUpsideDown: angle = 270
            default: angle = 90
            }
            if connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else {
            let videoOrientation: AVCaptureVideoOrientation
            switch orientation {
            case .landscapeLeft: videoOrientation = .landscapeLeft
            case .landscapeRight: videoOrientation = .landscapeRight
            case .portraitUpsideDown: videoOrientation = .portraitUpsideDown
            default: videoOrientation = .portrait
            }
            if connection.isVideoOrientationSupported, connection.videoOrientation != videoOrientation {
                connection.videoOrientation = videoOrientation
            }
        }
    }
}
