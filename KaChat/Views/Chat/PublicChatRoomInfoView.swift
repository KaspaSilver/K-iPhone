import SwiftUI

/// Everything about one public chat room that is not the messages: what it is, what is in it, how
/// to share it, who you have hidden, and which indexer it reads from.
///
/// Reached by tapping the `#name` title in the room. It replaced two toolbar buttons (share and
/// hidden users) that had no room to say what they were, and gave the per-room indexer somewhere
/// to live that is not the app-wide Connection Settings.
struct PublicChatRoomInfoView: View {
    let channelName: String

    @EnvironmentObject var publicChatService: PublicChatService

    @State private var indexerText: String = ""
    @State private var toastMessage: String?

    /// What the last Save attempt did. The point of testing is that a typo in an indexer URL is
    /// otherwise silent - the room just stops filling in, with nothing to say why.
    private enum IndexerCheck: Equatable {
        case idle
        case checking
        case reachable(Int)
        case failed(String)
    }
    @State private var indexerCheck: IndexerCheck = .idle

    private var normalized: String { PublicChatChannelName.normalize(channelName) }

    private var isCurated: Bool {
        PublicChatService.curatedChannels.contains(normalized)
    }

    /// An indexer keeps this room: the app-wide one tracks it, or it has its own.
    private var hasIndexer: Bool {
        PublicChatService.isIndexerTracked(normalized)
            || !publicChatService.indexerOverride(forChannel: normalized).isEmpty
    }

    private var messages: [PublicChatMessage] {
        publicChatService.messages(forChannel: normalized)
    }

    /// Everyone who has said something in what this device is holding. Not "members" - a
    /// public chat room has no membership, anyone can post to it - so it is deliberately labelled
    /// as what it is.
    private var participantCount: Int {
        Set(messages.map(\.senderAddress)).count
    }

    private var oldestMessageDate: Date? {
        messages.map(\.blockTime).min().map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    private var latestMessageDate: Date? {
        messages.map(\.blockTime).max().map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    private var hiddenCount: Int {
        publicChatService.hiddenSenderAddresses(forChannel: normalized).count
    }

    private var channel: PublicChatChannel? {
        publicChatService.channels.first { $0.channelName == normalized }
    }

    private var shareText: String {
        KaChatInternalLink.publicChatRoomShareText(channel: normalized)
    }

    /// The app-wide indexer this room falls back to; blank on testnet, which has none.
    private var appWideIndexer: String {
        let settings = AppSettings.load()
        let configured = settings.publicChatIndexerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard configured.isEmpty else { return configured }
        return settings.networkType == .mainnet
            ? AppSettings.defaultPublicChatIndexerURL
            : AppSettings.defaultTestnetIndexerURL
    }

    /// What the field's placeholder should say.
    private var indexerPlaceholder: String {
        appWideIndexer.isEmpty ? AppLocalization.string("No testnet indexer yet") : appWideIndexer
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Room") { Text("#\(normalized)") }
                if let language = PublicChatService.languageDisplayName(for: normalized) {
                    LabeledContent("Language") { Text(language) }
                }
                LabeledContent("Kind") {
                    Text(LocalizedStringKey(isCurated ? "Popular" : "Added by you"))
                }
                if let joined = channel?.joinedAt {
                    LabeledContent("Joined") {
                        Text(joined.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(AppLocalization.locale)))
                    }
                }
            } footer: {
                // nothing is in the list unasked since 2026-11-26: a default room is one you added too
                Text(LocalizedStringKey(isCurated
                     ? "A room the indexer keeps. You added it, and anyone on K can post to it."
                     : "A room you added. Anyone who knows the name can post to it."))
            }

            Section {
                LabeledContent("Messages") { Text("\(messages.count)") }
                LabeledContent("People who posted") { Text("\(participantCount)") }
                if let latest = latestMessageDate {
                    LabeledContent("Latest") {
                        Text(latest.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale)))
                    }
                }
                if let oldest = oldestMessageDate {
                    LabeledContent("Oldest held") {
                        Text(oldest.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale)))
                    }
                }
                // never removed for their age (owner, 2026-12-02)
                LabeledContent("Kept for") { Text("Forever") }
            } header: {
                Text("On this device")
            } footer: {
                // Create's "Messages aren't saved" means no indexer keeps them: say this phone does
                // (audit 2026-12-07 L2)
                if !hasIndexer {
                    Text("No indexer keeps its history. K reads it from the Kaspa network while the room is open, and keeps it on your phone.")
                }
            }

            Section {
                // Copied, no share sheet (owner, 2026-12-02): paste it in a chat, a post, anywhere.
                Button(action: copyInvite) {
                    Label("Share this room", systemImage: "doc.on.doc")
                }
                NavigationLink {
                    HiddenPublicChatSendersView(channel: normalized)
                } label: {
                    LabeledContent {
                        Text("\(hiddenCount)")
                    } label: {
                        Label("Hidden users", systemImage: "person.crop.circle.badge.xmark")
                    }
                }
            } footer: {
                Text("Sharing copies an invite with a link to this room, ready to paste in a chat or a post. Hiding is per room: someone hidden here still shows in every other room.")
            }

            Section {
                TextField(indexerPlaceholder, text: $indexerText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.done)
                    .onSubmit { saveIndexer() }

                indexerCheckRow

                Button {
                    saveIndexer()
                } label: {
                    HStack {
                        Text("Save").fontWeight(.semibold)
                        Spacer()
                        if indexerCheck == .checking { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(indexerCheck == .checking || !indexerChanged)

                if !indexerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Use the app's indexer", role: .destructive) {
                        indexerText = ""
                        saveIndexer()
                    }
                }
            } header: {
                Text("Indexer for this room")
            } footer: {
                // The honest explanation of why this is per room at all.
                if appWideIndexer.isEmpty {
                    Text("A public chat lives on the Kaspa blockDAG, so any indexer watching the same network serves the same room. Point this one wherever you like - your own, or someone else's - without changing the indexer every other room uses.")
                } else {
                    Text("A public chat lives on the Kaspa blockDAG, so any indexer watching the same network serves the same room. Point this one wherever you like - your own, or someone else's - without changing the indexer every other room uses. Leave it blank to follow \(appWideIndexer).")
                }
            }
        }
        .navigationTitle("Room Info")
        .navigationBarTitleDisplayMode(.inline)
        .toast(message: toastMessage, style: .success)
        .onAppear {
            indexerText = publicChatService.indexerOverride(forChannel: normalized)
        }
    }

    /// Its own property: this switch inside the Form pushed the body past what the type checker
    /// will spend on one expression.
    @ViewBuilder
    private var indexerCheckRow: some View {
        switch indexerCheck {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking the indexer...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        case .reachable(let count):
            Label(
                count == 0
                    ? "Connected. It holds nothing for this room yet."
                    : "Connected, and it has this room's messages.",
                systemImage: "checkmark.circle.fill"
            )
            .font(.caption)
            .foregroundColor(.green)
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(.orange)
        }
    }

    private var indexerChanged: Bool {
        indexerText.trimmingCharacters(in: .whitespacesAndNewlines)
            != publicChatService.indexerOverride(forChannel: normalized)
    }

    private func copyInvite() {
        UIPasteboard.general.string = shareText
        Haptics.success()
        let copied = AppLocalization.string("Copied to clipboard")
        toastMessage = copied
        // cleared, so copying again shows it again
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toastMessage == copied { toastMessage = nil }
        }
    }

    /// Saves the override, then asks the indexer for this room. A wrong URL is otherwise silent:
    /// the room simply stops filling in, with nothing on screen to say why.
    private func saveIndexer() {
        let trimmed = indexerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != publicChatService.indexerOverride(forChannel: normalized) else { return }
        publicChatService.setIndexerOverride(trimmed, forChannel: normalized)
        toastMessage = trimmed.isEmpty
            ? "This room follows the app's indexer again."
            : String(format: AppLocalization.string("Indexer updated for #%@."), normalized)

        // Whichever one the room now reads from - the override just saved, or the app-wide one
        // a cleared field falls back to.
        let appWide = AppSettings.load().publicChatIndexerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty
            ? (appWide.isEmpty && AppSettings.load().networkType == .mainnet ? AppSettings.defaultPublicChatIndexerURL : appWide)
            : trimmed
        // Nothing to check: following the app-wide setting on a network without an indexer.
        guard !target.isEmpty else {
            indexerCheck = .idle
            return
        }
        indexerCheck = .checking
        Task {
            do {
                let page = try await PublicChatIndexerClient.fetchHistoryPage(
                    baseURL: target,
                    channel: normalized,
                    limit: 1
                )
                indexerCheck = .reachable(page.messages.count)
            } catch {
                // Shown through `Label(String)`, which skips the lookup (audit 2026-11-24 #38).
                indexerCheck = .failed(String(format: AppLocalization.string("Could not reach it: %@"), error.localizedDescription))
            }
        }
    }
}
