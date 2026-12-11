import AVFoundation
import ImageIO
import SwiftUI
import UIKit

/// Wraps `UIImagePickerController`'s camera source so a photo taken in-app can feed into the same
/// staging pipeline a library-picked photo already uses (`attachImageData(_:)` in
/// `ChatDetailView.swift`, the equivalent inline block in `GroupChatDetailView.swift`) - this view
/// only ever hands back raw JPEG `Data`, it has no opinion about what happens to it afterward.
/// The composers ask for camera access first (`MediaAccess.camera`), so this only opens once
/// it's allowed: a picker opened without access shows a blank camera with no way to Settings.
struct CameraCaptureView: UIViewControllerRepresentable {
    let onCapture: (Data) -> Void
    let onCancel: () -> Void
    /// When set, the camera UI offers its native Photo/Video mode switcher and recorded clips
    /// come back here as a temp-file URL (the caller owns deleting it). Nil keeps the picker
    /// photo-only — video has no on-chain send path, so callers enable this only when the
    /// Nextcloud media-send route can carry the file.
    var onCaptureVideo: ((URL) -> Void)? = nil

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        if onCaptureVideo != nil {
            picker.mediaTypes = ["public.image", "public.movie"]
            picker.videoQuality = .typeHigh
        }
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, onCancel: onCancel, onCaptureVideo: onCaptureVideo)
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onCapture: (Data) -> Void
        private let onCancel: () -> Void
        private let onCaptureVideo: ((URL) -> Void)?

        init(onCapture: @escaping (Data) -> Void, onCancel: @escaping () -> Void, onCaptureVideo: ((URL) -> Void)?) {
            self.onCapture = onCapture
            self.onCancel = onCancel
            self.onCaptureVideo = onCaptureVideo
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            // Recorded video: the picker's media URL lives in a system temp spot that can be
            // reclaimed after dismissal — copy it into our own temp dir before handing it over.
            if let onCaptureVideo, let mediaURL = info[.mediaURL] as? URL {
                let stableURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("kachat-capture-\(UUID().uuidString).\(mediaURL.pathExtension.isEmpty ? "mov" : mediaURL.pathExtension)")
                do {
                    try FileManager.default.copyItem(at: mediaURL, to: stableURL)
                    onCaptureVideo(stableURL)
                } catch {
                    onCancel()
                }
                return
            }
            guard let image = info[.originalImage] as? UIImage else {
                onCancel()
                return
            }
            // JPEG-encoding a full-resolution camera photo (often 12MP+) is expensive enough to
            // visibly stall the dismiss animation if done synchronously on the main thread here.
            let onCapture = onCapture
            let onCancel = onCancel
            Task.detached(priority: .userInitiated) {
                guard let data = image.jpegData(compressionQuality: 0.9) else {
                    await MainActor.run { onCancel() }
                    return
                }
                await MainActor.run { onCapture(data) }
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }
    }
}

/// Camera and microphone access for the chat composers (1:1 and group). The first use asks with
/// the system prompt (the reasons are `NSCameraUsageDescription` / `NSMicrophoneUsageDescription`,
/// translated in each language's InfoPlist.strings). Once access is off, the composers show
/// `mediaAccessAlert`, which explains it and opens Settings, instead of a blank camera or a bare
/// error. Someone who has just tapped Don't Allow isn't told again.
enum MediaAccess: Identifiable {
    case camera
    case microphone

    var id: Self { self }

    /// Access was turned off (or is restricted): asking again shows nothing, only Settings helps.
    var isDenied: Bool {
        switch self {
        case .camera:
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            return status == .denied || status == .restricted
        case .microphone:
            if #available(iOS 17.0, *) {
                return AVAudioApplication.shared.recordPermission == .denied
            }
            return AVAudioSession.sharedInstance().recordPermission == .denied
        }
    }

    /// True when allowed; asks the first time.
    func request() async -> Bool {
        switch self {
        case .camera:
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                return true
            case .notDetermined:
                return await AVCaptureDevice.requestAccess(for: .video)
            default:
                return false
            }
        case .microphone:
            return await withCheckedContinuation { continuation in
                if #available(iOS 17.0, *) {
                    AVAudioApplication.requestRecordPermission { allowed in
                        continuation.resume(returning: allowed)
                    }
                } else {
                    AVAudioSession.sharedInstance().requestRecordPermission { allowed in
                        continuation.resume(returning: allowed)
                    }
                }
            }
        }
    }

    var title: String {
        switch self {
        case .camera: return "Camera Access Required"
        case .microphone: return "Microphone Access Required"
        }
    }

    var message: String {
        switch self {
        case .camera: return "Allow camera access in Settings to take photos in chats."
        case .microphone: return "Allow microphone access in Settings to record voice messages."
        }
    }
}

extension View {
    /// "Camera Access Required" / "Microphone Access Required" with Open Settings and Not Now,
    /// while `denied` is set.
    func mediaAccessAlert(_ denied: Binding<MediaAccess?>) -> some View {
        alert(
            Text(LocalizedStringKey(denied.wrappedValue?.title ?? "")),
            isPresented: Binding(
                get: { denied.wrappedValue != nil },
                set: { if !$0 { denied.wrappedValue = nil } }
            ),
            presenting: denied.wrappedValue
        ) { _ in
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Not Now", role: .cancel) {}
        } message: { access in
            Text(LocalizedStringKey(access.message))
        }
    }
}

/// Location out of photos and videos before they go to Nextcloud: a share link is public, and the
/// file's GPS would say where it was taken (audit 2026-12-10-4 M5).
enum MediaLocationStrip {
    /// The photo ready for a share link: its own bytes without GPS (same format, orientation kept,
    /// every GIF frame), else a JPEG re-encode of it, which carries none. Nil if neither works.
    /// Off the main thread: a HEIC may be encoded again.
    static func shareablePhoto(_ data: Data, filename: String, contentType: String)
        -> (data: Data, filename: String, contentType: String)? {
        if let clean = imageWithoutLocation(data) { return (clean, filename, contentType) }
        // A GIF that can't be cleaned isn't turned into a still behind the person's back: it isn't
        // uploaded, and the screen says why (`isGIF`, audit 2026-12-10-5 L1).
        if isGIF(data) { return nil }
        guard let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.9) else { return nil }
        return (jpeg, (filename as NSString).deletingPathExtension + ".jpg", "image/jpeg")
    }

    /// Whether `data` is a GIF ("GIF8"), for the upload's failure note.
    static func isGIF(_ data: Data) -> Bool {
        data.starts(with: [0x47, 0x49, 0x46, 0x38])
    }

    /// `data` with no GPS in it, or nil when ImageIO can't make it so (checked on the result).
    static func imageWithoutLocation(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        if !hasLocation(source, count: count) { return data }
        // one frame: only the metadata is written again where ImageIO can (JPEG, PNG, TIFF)
        if count == 1 {
            let out = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(out, type, 1, nil) {
                let options = [kCGImageMetadataShouldExcludeGPS: true] as CFDictionary
                if CGImageDestinationCopyImageSource(dest, source, options, nil), isClean(out as Data) { return out as Data }
            }
        }
        // else every frame again, GPS taken out (HEIC, GIF); the rest of each frame's properties, orientation
        // and a GIF's delays included, come along from the source
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type, count, nil) else { return nil }
        if var container = CGImageSourceCopyProperties(source, nil) as? [CFString: Any] {
            container[kCGImagePropertyGPSDictionary] = nil
            CGImageDestinationSetProperties(dest, container as CFDictionary)
        }
        let frameOptions: [CFString: Any] = [kCGImagePropertyGPSDictionary: kCFNull as Any,
                                             kCGImageDestinationLossyCompressionQuality: 0.95]
        for index in 0..<count {
            CGImageDestinationAddImageFromSource(dest, source, index, frameOptions as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest), isClean(out as Data) else { return nil }
        return out as Data
    }

    private static func hasLocation(_ source: CGImageSource, count: Int) -> Bool {
        if let props = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
           props[kCGImagePropertyGPSDictionary] != nil { return true }
        for index in 0..<count {
            if let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
               props[kCGImagePropertyGPSDictionary] != nil { return true }
            // the XMP copy of it too
            if let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil),
               CGImageMetadataCopyTagMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLatitude) != nil {
                return true
            }
        }
        return false
    }

    private static func isClean(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        let count = CGImageSourceGetCount(source)
        return count > 0 && !hasLocation(source, count: count)
    }

    /// The file types a cleaned video may be written as, with the name ending and content type
    /// the upload uses for each.
    private static let videoTypes: [(type: AVFileType, ext: String, contentType: String)] = [
        (.mp4, "mp4", "video/mp4"),
        (.mov, "mov", "video/quicktime"),
        (.m4v, "m4v", "video/x-m4v"),
    ]

    /// A copy of the video with no metadata (location included), the streams copied as they are; the caller
    /// deletes it. With it, the name ending and content type of the type it was written as, so the upload's
    /// name and type agree with the file (audit 2026-12-10-5 L1). Nil when it can't be made: the video then
    /// isn't uploaded.
    static func videoWithoutLocation(_ url: URL) async -> (url: URL, ext: String, contentType: String)? {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { return nil }
        let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension.lowercased()
        let wanted: AVFileType = ext == "mp4" ? .mp4 : .mov
        let supported = session.supportedFileTypes
        let ordered = videoTypes.filter { $0.type == wanted } + videoTypes.filter { $0.type != wanted }
        guard let chosen = ordered.first(where: { supported.contains($0.type) }) else { return nil }
        let type = chosen.type
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("nc-video-\(UUID().uuidString).\(chosen.ext)")
        session.outputURL = out
        session.outputFileType = type
        session.metadata = []
        session.metadataItemFilter = AVMetadataItemFilter.forSharing()
        session.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { done.resume() }
        }
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: out)
            return nil
        }
        // checked: no location left at the file's level
        let items = (try? await AVURLAsset(url: out).load(.metadata)) ?? []
        let location = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .quickTimeMetadataLocationISO6709)
            + AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .quickTimeUserDataLocationISO6709)
        guard location.isEmpty else {
            try? FileManager.default.removeItem(at: out)
            return nil
        }
        return (out, chosen.ext, chosen.contentType)
    }
}
