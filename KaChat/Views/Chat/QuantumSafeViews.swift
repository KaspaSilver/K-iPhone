import SwiftUI

// What people see of quantum-safe private chats (QUANTUM_SAFE_CHATS.md, section 10): a shield in the chat's header, a
// line where it starts, a held message's Quantum-Safe row, User Info's Encryption row, and Settings > Account >
// Quantum-Safe Chats (also in Help & About).

/// Where a private chat stands.
enum QuantumSafeChatStatus: Equatable {
    /// The chat has a quantum-safe key: everything sent in it from now on, both ways, is quantum-safe.
    case protected
    /// Their key is on chain: your next text starts it.
    case nextMessage
    /// Their K hasn't published a key (not updated, or another app).
    case standard

    @MainActor
    static func of(_ address: String) -> QuantumSafeChatStatus {
        if !QuantumSafeChatKeyStore.shared.keys(with: address).isEmpty { return .protected }
        if QuantumSafe.sends, QuantumSafeKeyDirectory.shared.pinned(address) != nil { return .nextMessage }
        return .standard
    }

    var label: String {
        switch self {
        case .protected: return AppLocalization.string("Quantum-Safe")
        case .nextMessage: return AppLocalization.string("Quantum-Safe From Your Next Message")
        case .standard: return AppLocalization.string("Standard")
        }
    }
}

/// Settings > Account > Quantum-Safe Chats, Help & About's row, and what the start line and the Encryption row open.
struct QuantumSafeChatsView: View {
    /// Shown as a sheet: a Done button.
    var showsDone = false

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var walletManager: WalletManager
    @State private var protectedCount = 0
    @State private var published = false

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundColor(.accentColor)
                    Text("Quantum-Safe Chats")
                        .font(.title3.weight(.semibold))
                    Text("Private chats are sealed with keys today's computers can't break. A large quantum computer may break them one day, and someone could keep today's messages until then. Quantum-safe chats add post-quantum keys (ML-KEM and ML-DSA), which it can't break.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }
            Section {
                LabeledContent {
                    Text(published ? LocalizedStringKey("Published") : LocalizedStringKey("Not Published Yet"))
                } label: {
                    Text("Your Quantum-Safe Key")
                }
                LabeledContent {
                    Text(verbatim: "\(protectedCount)")
                } label: {
                    Text("Protected Chats")
                }
            } footer: {
                Text("K puts your public quantum-safe key on chain once, by itself, for about 0.013 KAS from your Chatting Address.")
            }
            Section("How It Works") {
                point(icon: "bubble.left.and.bubble.right",
                      "It starts by itself: once both of you have an updated K, your next text in a chat starts it, and everything after it in that chat, both ways, is quantum-safe. Older messages stay as they were.")
                point(icon: "iphone",
                      "Every device with your words reads it, a phone you restore too.")
                point(icon: "exclamationmark.circle",
                      "Someone on an older K or another app stays on standard encryption. A device whose K can't read quantum-safe messages yet shows them as encrypted until it's updated.")
            }
        }
        .navigationTitle("Quantum-Safe Chats")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear(perform: refresh)
    }

    private func point(icon: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.scaled(size: 16, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: 26)
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func refresh() {
        guard let account = walletManager.currentWallet?.publicAddress else { return }
        // sets the chat keys' account when nothing has yet
        _ = QuantumSafeAccount.keys()
        protectedCount = QuantumSafeChatKeyStore.shared.peers().count
        published = ChatService.isQuantumSafeKeyPublished(account)
    }
}

/// The line above a chat's first quantum-safe message.
struct QuantumSafeStartLine: View {
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .font(.caption2.weight(.semibold))
                Text("Messages from here on are quantum-safe")
                    .font(.caption2.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
            .overlay(Capsule().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .accessibilityHint(Text("Shows how quantum-safe chats work."))
    }
}

extension MessageAction {
    /// A held message sealed the quantum-safe way: says so, and opens how it works.
    static func quantumSafe(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Quantum-Safe", subtitle: "Sealed with keys a quantum computer can't break.",
                      systemImage: "lock.shield", action: action)
    }
}

private struct QuantumSafeInfoKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Set on a quantum-safe message's bubble: its photo and voice menus add the Quantum-Safe row.
    var quantumSafeInfo: (() -> Void)? {
        get { self[QuantumSafeInfoKey.self] }
        set { self[QuantumSafeInfoKey.self] = newValue }
    }
}
