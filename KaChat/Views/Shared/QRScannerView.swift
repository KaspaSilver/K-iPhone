import SwiftUI
import AVFoundation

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
