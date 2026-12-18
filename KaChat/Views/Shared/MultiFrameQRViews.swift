import SwiftUI
import AVFoundation
import CoreImage
import UIKit

/// Cycles through a KasSigner-style animated multi-frame QR sequence (see QrFrameChunker) at a
/// fixed interval. A single-frame sequence just renders a static code with no play/pause
/// controls or frame counter. Matches KasSee's own 2.5s auto-advance (kassee/web/js/app.js's
/// displayKsptQr) — a scanning camera needs real time to lock onto and decode each frame.
struct AnimatedQRDisplayView: View {
    let frames: [Data]
    var frameDelaySeconds: Double = 2.5
    var displaySize: CGFloat = 240

    @State private var frameIndex = 0
    @State private var isPlaying = true
    @State private var frameImages: [UIImage?] = []
    @State private var renderGeneration = 0

    var body: some View {
        VStack(spacing: 12) {
            Group {
                if let image = safeImage(at: frameIndex) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: displaySize, height: displaySize)
                } else {
                    ProgressView()
                        .frame(width: displaySize, height: displaySize)
                }
            }
            .padding(20)
            .background(Color.white)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.accentColor, lineWidth: 3)
            )
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

            if frames.count > 1 {
                HStack(spacing: 4) {
                    ForEach(frames.indices, id: \.self) { i in
                        Circle()
                            .fill(i == frameIndex ? Color.accentColor : Color(.systemGray3)) // both themes (audit 2026-12-10-6 L)
                            .frame(width: 8, height: 8)
                    }
                }
                HStack(spacing: 20) {
                    Button {
                        frameIndex = (frameIndex - 1 + frames.count) % frames.count
                    } label: {
                        Image(systemName: "backward.frame.fill")
                    }
                    .accessibilityLabel(Text("Previous"))
                    Button {
                        isPlaying.toggle()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    }
                    .accessibilityLabel(isPlaying ? Text("Pause") : Text("Play"))
                    Button {
                        frameIndex = (frameIndex + 1) % frames.count
                    } label: {
                        Image(systemName: "forward.frame.fill")
                    }
                    .accessibilityLabel(Text("Next"))
                }
                .foregroundColor(.accentColor)
                Text("Frame \(frameIndex + 1) / \(frames.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .onAppear { renderFrames() }
        .onChange(of: frames) { _ in
            frameIndex = 0
            renderFrames()
        }
        .task(id: isPlaying) {
            guard isPlaying, frames.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(frameDelaySeconds * 1_000_000_000))
                if Task.isCancelled { return }
                frameIndex = (frameIndex + 1) % frames.count
            }
        }
    }

    private func safeImage(at index: Int) -> UIImage? {
        guard frameImages.indices.contains(index) else { return nil }
        return frameImages[index]
    }

    /// Drawn off the main thread, every frame at once (audit 2026-12-10-6 B3); a newer set of frames wins.
    private func renderFrames() {
        let frames = frames
        renderGeneration += 1
        let generation = renderGeneration
        frameImages = []
        Task { @MainActor in
            let images = await Task.detached(priority: .userInitiated) {
                frames.map { try? ByteModeQRCode.generateImage(for: $0) }
            }.value
            guard generation == renderGeneration else { return }
            frameImages = images
        }
    }
}

/// Scans a KasSigner animated multi-frame QR sequence (a signed KSPT response, or anything else
/// chunked with QrFrameChunker) and reassembles it: a bare code, v1.0.7 frames, or v1.1's tagged
/// frames (every reply to a quantum 0x06 request). The dots and count come from the
/// Accumulator either way; a v1.1 set that fails its digest check starts over, so the count
/// goes back to the prompt and fills again. Unlike QRScannerView, which fires once on the
/// first decode, this keeps scanning until every frame has been seen.
struct MultiFrameQRScannerView: View {
    let onComplete: (Data) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isAuthorized = false
    @State private var showPermissionDenied = false
    @State private var progress: (received: Int, total: Int)?
    @State private var receivedIndices: Set<Int> = []
    @State private var done = false

    /// One per kind of KasSigner code looked for: they keep their own frames.
    private let accumulators: [QrFrameChunker.Accumulator]

    init(formats: [UInt8] = [QrFrameChunker.V11.formatKspt], isComplete: @escaping (Data) -> Bool, onComplete: @escaping (Data) -> Void) {
        self.onComplete = onComplete
        self.accumulators = formats.map { QrFrameChunker.Accumulator(v11Format: $0, isComplete: isComplete) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if isAuthorized {
                    MultiFrameScannerRepresentable { data in
                        guard !done else { return }
                        let found = accumulators.map { $0.addFrame(data) }
                        guard let complete = found.compactMap({ $0 }).first else {
                            let furthest = accumulators.max { ($0.progress?.received ?? 0) < ($1.progress?.received ?? 0) }
                            progress = furthest?.progress
                            receivedIndices = furthest?.receivedFrameIndices ?? []
                            return
                        }
                        done = true
                        onComplete(complete)
                        dismiss()
                    }
                    .ignoresSafeArea()

                    VStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.white, lineWidth: 3)
                            .frame(width: 250, height: 250)
                        Spacer()

                        if let progress, progress.total > 0 {
                            HStack(spacing: 4) {
                                ForEach(0..<progress.total, id: \.self) { i in
                                    Circle()
                                        .fill(receivedIndices.contains(i) ? Color.accentColor : Color.white.opacity(0.4))
                                        .frame(width: 8, height: 8)
                                }
                            }
                            .padding(.bottom, 8)
                            Text("\(progress.received) / \(progress.total) frames")
                                .font(.headline)
                                .foregroundColor(.white)
                                .padding()
                                .background(.ultraThinMaterial)
                                .cornerRadius(8)
                                .padding(.bottom, 50)
                        } else {
                            Text("Point camera at the KasSigner screen")
                                .font(.headline)
                                .foregroundColor(.white)
                                .padding()
                                .background(.ultraThinMaterial)
                                .cornerRadius(8)
                                .padding(.bottom, 50)
                        }
                    }
                    // over the camera: dark glass whatever the theme (audit 2026-12-10-6 UI2)
                    .environment(\.colorScheme, .dark)
                } else if showPermissionDenied {
                    VStack(spacing: 20) {
                        Image(systemName: "camera.fill")
                            .font(.scaled(size: 60))
                            .foregroundColor(.secondary)
                        Text("Camera Access Required")
                            .font(.title2)
                            .fontWeight(.semibold)
                        Text("Please enable camera access in Settings to scan the signed transaction.")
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
                    }
                    .padding()
                } else {
                    ProgressView("Requesting camera access...")
                }
            }
            .navigationTitle("Scan Signed Transaction")
            .navigationBarTitleDisplayMode(.inline)
            .cameraChrome(isAuthorized)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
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
            await MainActor.run { showPermissionDenied = true }
        @unknown default:
            await MainActor.run { showPermissionDenied = true }
        }
    }
}

// MARK: - UIKit camera plumbing

private struct MultiFrameScannerRepresentable: UIViewControllerRepresentable {
    var onFrame: (Data) -> Void = { _ in }
    /// Every code as read: its byte-mode payload when it has one, and its text. For SeedQR, whose Standard form is
    /// numeric mode (no byte payload) and whose Compact form is raw bytes (no usable text).
    var onCode: ((Data?, String?) -> Void)? = nil

    func makeUIViewController(context: Context) -> MultiFrameScannerViewController {
        let controller = MultiFrameScannerViewController()
        controller.onFrame = onFrame
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ uiViewController: MultiFrameScannerViewController, context: Context) {}
}

/// Same camera setup as QRScannerView's internal controller, except it keeps decoding every
/// frame (not just the first) and hands off the QR's raw byte-mode payload — via
/// AVMetadataMachineReadableCodeObject.descriptor, not .stringValue, since .stringValue silently
/// truncates/corrupts binary payloads with embedded 0x00 bytes (verified before this shipped).
private class MultiFrameScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onFrame: ((Data) -> Void)?
    var onCode: ((Data?, String?) -> Void)?

    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    /// Start and stop in order on one queue: a start still running on another queue when the
    /// scanner closed right after opening outran the stop, and the camera stayed on (audit
    /// 2026-11-27).
    private let sessionQueue = DispatchQueue(label: "com.kachat.multiframeqr.session", qos: .userInitiated)
    private var lastEmitTime: Date = .distantPast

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
        // turns with an iPad (audit 2026-12-10-3 L16)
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
        guard let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let descriptor = object.descriptor as? CIQRCodeDescriptor else {
            return
        }
        // Throttle: the same still frame gets redetected every camera tick while the physical
        // display hasn't advanced yet — feeding it repeatedly is harmless (Accumulator dedupes
        // by frame index) but wastes CPU on redundant bit-parses.
        let now = Date()
        guard now.timeIntervalSince(lastEmitTime) > 0.15 else { return }
        lastEmitTime = now

        let payload = try? ByteModeQRCode.extractPayload(
            errorCorrectedPayload: descriptor.errorCorrectedPayload,
            symbolVersion: descriptor.symbolVersion
        )
        if let onCode {
            onCode(payload, object.stringValue)
            return
        }
        guard let payload else { return }

        onFrame?(payload)
    }
}


// MARK: - SeedQR (owner, 2026-12-15)

/// Scans a seed's code from KasSigner (Tools > Import / Export > Export > Seed Backup > QR Export): a Standard
/// SeedQR, a CompactSeedQR or a Plain Text QR (`SeedQR`). Hands back the words and closes; anything else is
/// refused over the camera, which goes on looking. What was read is never shown.
struct SeedQRScannerView: View {
    let onWords: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isAuthorized = false
    @State private var showPermissionDenied = false
    @State private var refused = false
    @State private var done = false

    var body: some View {
        NavigationStack {
            ZStack {
                if isAuthorized {
                    MultiFrameScannerRepresentable(onCode: { payload, text in
                        guard !done else { return }
                        guard let words = SeedQR.words(scannedText: text, payload: payload,
                                                       wordList: BIP39.shared.englishWordList) else {
                            refused = true
                            return
                        }
                        done = true
                        Haptics.success()
                        onWords(words)
                        dismiss()
                    })
                    .ignoresSafeArea()

                    VStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.white, lineWidth: 3)
                            .frame(width: 250, height: 250)
                        Spacer()
                        VStack(spacing: 8) {
                            Text("Point the camera at KasSigner's SeedQR")
                                .font(.headline)
                                .foregroundColor(.white)
                                .multilineTextAlignment(.center)
                            if refused {
                                Text("That code isn't a seed. On KasSigner, show it from Seed Backup > QR Export.")
                                    .font(.subheadline)
                                    .foregroundColor(.orange)
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .padding()
                        .background(.ultraThinMaterial)
                        .cornerRadius(8)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 50)
                    }
                    .environment(\.colorScheme, .dark)
                } else if showPermissionDenied {
                    VStack(spacing: 20) {
                        Image(systemName: "camera.fill")
                            .font(.scaled(size: 60))
                            .foregroundColor(.secondary)
                        Text("Camera Access Required")
                            .font(.title2)
                            .fontWeight(.semibold)
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        // black on the accent, as every button
                        .foregroundColor(.black)
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                } else {
                    ProgressView("Requesting camera access...")
                }
            }
            .navigationTitle("Scan SeedQR")
            .navigationBarTitleDisplayMode(.inline)
            .cameraChrome(isAuthorized)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .task {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                isAuthorized = true
            case .notDetermined:
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                isAuthorized = granted
                showPermissionDenied = !granted
            default:
                showPermissionDenied = true
            }
        }
    }
}
