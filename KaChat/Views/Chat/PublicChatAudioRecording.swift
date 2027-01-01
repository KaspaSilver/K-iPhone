import SwiftUI
import AVFoundation

/// The key a room voice note's length and waveform are kept under in `VoiceNoteInfoCache`: the parts themselves (their
/// count, sizes and hash), so two notes never share an entry.
enum VoiceNoteDurationCache {
    static func key(for input: PublicChatVoiceNoteInput) -> String {
        "\(input.count):\(input.signature):\(input.partContents.hashValue)"
    }
}

/// A long voice note's parts as the bubble plays them: the parts present, in index order.
struct PublicChatVoiceNoteInput: Equatable {
    /// How many parts the note has in all.
    let count: Int
    /// The parts present, in index order, as their messages read (the voice-message JSON). The
    /// audio is decoded only off the main thread, when the player needs it: decoding every part
    /// here ran on each pass of the room's body, and a room with more notes than the decode cache
    /// holds did it again every time.
    let partContents: [String]

    var isComplete: Bool { partContents.count >= count }
    /// Changes whenever a part arrives.
    var signature: String { partContents.map { String($0.utf8.count) }.joined(separator: ",") }

    /// The parts' audio, in order. Off the main thread only.
    static func decodedParts(_ contents: [String]) -> [Data] {
        contents.compactMap { VoiceMessageSniff.decode($0)?.data }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.count == rhs.count && lhs.signature == rhs.signature
    }
}

/// Plays a long voice note as one recording: every part present is decoded and joined with no
/// gap (`WebMOpusDecoder.decodePartsToPCMFile`), so the length is the total and seeking
/// crosses parts. Parts that arrive later are picked up on the next Play.
@MainActor
final class PublicChatMultipartAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var durationText = "0:00"
    /// The note's shape for the waveform, as 1:1 chats draw it (`VoiceNoteInfoCache`).
    @Published private(set) var waveformSamples: [Float] = []

    private var player: AVAudioPlayer?
    /// The room's players that started, so leaving the room stops them (audit 2026-12-10-2 L13).
    private static let livePlayers = NSHashTable<PublicChatMultipartAudioPlayer>.weakObjects()
    private var playbackURL: URL?
    private var playbackSignature: String?
    private var loadedSignature: String?
    private var duration: TimeInterval?
    private var progressTimer: Timer?
    /// A seek made before playback started: where the next Play begins.
    private var pendingSeekFraction: Double?

    /// The length of the parts present, again whenever a part arrives (unless playing).
    /// The length and waveform come from `VoiceNoteInfoCache` when this note was read before;
    /// otherwise the parts are decoded once off the main thread (as a 1:1 voice note's are) and
    /// cached, so scrolling the bubble back in costs nothing.
    func preload(_ input: PublicChatVoiceNoteInput) {
        let signature = input.signature
        guard loadedSignature != signature, !isPlaying else { return }
        loadedSignature = signature
        let key = "room|" + VoiceNoteDurationCache.key(for: input)
        if let info = VoiceNoteInfoCache.info(forKey: key) {
            apply(info)
            isLoading = false
            return
        }
        isLoading = duration == nil
        let contents = input.partContents
        Task.detached(priority: .utility) { [weak self] in
            let decoded = try? await VoiceNoteReading.shared.run {
                try WebMOpusDecoder.decodePartsToPCMFile(parts: PublicChatVoiceNoteInput.decodedParts(contents))
            }
            if let url = decoded?.url { try? FileManager.default.removeItem(at: url) }
            let info = decoded.map { VoiceNoteInfoCache.Info(duration: $0.duration, waveform: $0.waveform) }
            if let info { VoiceNoteInfoCache.store(info, forKey: key) }
            await MainActor.run { [weak self] in
                guard let self, self.loadedSignature == signature else { return }
                if let info {
                    self.apply(info)
                } else if self.waveformSamples.isEmpty {
                    self.waveformSamples = Array(repeating: 0.3, count: 40)
                }
                self.isLoading = false
            }
        }
    }

    private func apply(_ info: VoiceNoteInfoCache.Info) {
        waveformSamples = info.waveform
        guard player == nil else { return }
        duration = info.duration
        if !isPlaying { durationText = Self.formatted(info.duration) }
    }

    func toggle(_ input: PublicChatVoiceNoteInput) {
        if isPlaying {
            pause()
            return
        }
        // Paused on the same parts: carry on from there.
        if let player, playbackSignature == input.signature {
            if let fraction = pendingSeekFraction {
                player.currentTime = fraction * player.duration
                pendingSeekFraction = nil
            }
            start(player)
            return
        }
        let seek = pendingSeekFraction
        stop()
        pendingSeekFraction = seek
        isLoading = true
        let signature = input.signature
        let contents = input.partContents
        Task.detached(priority: .userInitiated) { [weak self] in
            let parts = PublicChatVoiceNoteInput.decodedParts(contents)
            let decoded = try? WebMOpusDecoder.decodePartsToPCMFile(parts: parts)
            await MainActor.run { [weak self] in
                guard let self else {
                    if let url = decoded?.url { try? FileManager.default.removeItem(at: url) }
                    return
                }
                self.isLoading = false
                guard let decoded else { return }
                do {
                    let player = try AVAudioPlayer(contentsOf: decoded.url, fileTypeHint: AVFileType.caf.rawValue)
                    player.delegate = self
                    player.prepareToPlay()
                    self.playbackURL = decoded.url
                    self.playbackSignature = signature
                    self.player = player
                    self.duration = decoded.duration
                    self.waveformSamples = decoded.waveform
                    if let fraction = self.pendingSeekFraction {
                        player.currentTime = fraction * player.duration
                        self.pendingSeekFraction = nil
                    }
                    self.start(player)
                } catch {
                    try? FileManager.default.removeItem(at: decoded.url)
                }
            }
        }
    }

    /// The scrubber: 0...1 across the whole note.
    func seek(toFraction fraction: Double) {
        let clamped = min(max(fraction, 0), 1)
        progress = clamped
        if let player {
            player.currentTime = clamped * player.duration
            durationText = Self.formatted(player.currentTime)
        } else {
            pendingSeekFraction = clamped
            if let duration { durationText = Self.formatted(clamped * duration) }
        }
    }

    private func start(_ player: AVAudioPlayer) {
        // One note at a time: the one playing before pauses here.
        guard VoicePlaybackCoordinator.shared.willStart(self, stop: { [weak self] in self?.pause() }) else {
            stop()
            return
        }
        guard player.play() else {
            stop()
            return
        }
        isPlaying = true
        Self.livePlayers.add(self)
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player else { return }
                if player.duration > 0 { self.progress = player.currentTime / player.duration }
                self.durationText = Self.formatted(player.currentTime)
            }
        }
    }

    private func pause() {
        player?.pause()
        progressTimer?.invalidate()
        progressTimer = nil
        isPlaying = false
        VoicePlaybackCoordinator.shared.didStop(self)
    }

    private func stop() {
        progressTimer?.invalidate()
        progressTimer = nil
        player?.stop()
        player = nil
        playbackSignature = nil
        if let playbackURL {
            try? FileManager.default.removeItem(at: playbackURL)
            self.playbackURL = nil
        }
        isPlaying = false
        progress = 0
        pendingSeekFraction = nil
        if let duration { durationText = Self.formatted(duration) }
        VoicePlaybackCoordinator.shared.didStop(self)
    }

    /// Stops every room voice note, as `LazyAudioBubble.stopAllPlayback()` does in 1:1 and groups: a room left (a tab
    /// switch) doesn't keep playing (audit 2026-12-10-2 L13).
    static func stopAllPlayback() {
        for player in livePlayers.allObjects { player.stop() }
        livePlayers.removeAllObjects()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }

    private static func formatted(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration.isFinite ? duration : 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    deinit {
        progressTimer?.invalidate()
        // a bubble dropped while playing stops with it (audit 2026-12-10-2 L13)
        player?.stop()
        VoicePlaybackCoordinator.shared.didStop(self)
        if let playbackURL {
            try? FileManager.default.removeItem(at: playbackURL)
        }
    }
}

/// The one bubble of a voice note in a room, one part or many: play, the waveform as a scrubber
/// across every part, the total length, and while parts are still on their way, "Receiving… 7 of
/// 12". A one-part note is a long one with a single part.
struct PublicChatVoiceNoteBubble: View {
    let input: PublicChatVoiceNoteInput
    let isOwnMessage: Bool
    @StateObject private var player = PublicChatMultipartAudioPlayer()

    var body: some View {
        HStack(spacing: 10) {
            Button {
                player.toggle(input)
            } label: {
                if player.isLoading {
                    ProgressView()
                        .frame(width: 32, height: 32)
                } else {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.scaled(size: 32))
                        .accessibilityLabel(player.isPlaying ? Text("Pause") : Text("Play"))
                }
            }
            .disabled(player.isLoading)

            // As a 1:1 voice note draws it (owner, 2026-11-25): the waveform, dragged to scrub.
            VStack(alignment: .leading, spacing: 4) {
                WaveformView(
                    samples: player.waveformSamples,
                    progress: player.progress,
                    isOutgoing: isOwnMessage
                )
                .frame(height: 24)
                .overlay {
                    GeometryReader { geometry in
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        guard geometry.size.width > 0 else { return }
                                        player.seek(toFraction: value.location.x / geometry.size.width)
                                    }
                            )
                    }
                }
                .keepsReplySlideOff()
                // its start is on the left in every language, where the finger's place is counted from (audit 2026-12-31)
                .environment(\.layoutDirection, .leftToRight)

                Text(player.durationText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundColor(isOwnMessage ? .white.opacity(0.8) : .secondary)
                if !input.isComplete {
                    Text("Receiving… \(input.partContents.count) of \(input.count)")
                        .font(.caption2)
                        .foregroundColor(isOwnMessage ? .white.opacity(0.8) : .secondary)
                }
            }
        }
        .foregroundColor(isOwnMessage ? .white : .primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 180, alignment: .leading)
        .onAppear { player.preload(input) }
        .onChange(of: input.signature) { _ in player.preload(input) }
    }
}
