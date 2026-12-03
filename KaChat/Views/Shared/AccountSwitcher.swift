import SwiftUI
import UIKit
import CryptoKit

// Switching accounts (owner, 2026-12-03): hold the dock's Profile and slide to one of the accounts saved
// on this phone (`AccountMenu`). The sign-in screen shows each account's picture
// beside its name. The pictures are each account's own avatar, saved on the phone while that
// account was signed in (`SavedAccountAvatars`), so neither screen looks up another address.

/// Each saved account's picture, kept on the phone: written while the account is signed in (the
/// dock's avatar, `DockAvatar`), read by the sign-in screen and the account switcher. Filed by the
/// account's public key, which is the same on mainnet and testnet.
@MainActor
final class SavedAccountAvatars: ObservableObject {
    static let shared = SavedAccountAvatars()

    /// Bumped on every save or removal, so the rows showing a picture redraw.
    @Published private(set) var revision = 0
    private var memory: [String: UIImage] = [:]
    private var missing: Set<String> = []

    /// Saved at this size: big enough for a 48 pt row on a 3x screen.
    private static let pixelSide: CGFloat = 144

    private static var folder: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let url = base.appendingPathComponent("AccountAvatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func key(_ publicKey: String) -> String {
        let digest = SHA256.hash(data: Data(publicKey.lowercased().utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func fileURL(_ publicKey: String) -> URL? {
        folder?.appendingPathComponent("\(key(publicKey)).png")
    }

    func image(publicKey: String) -> UIImage? {
        let key = Self.key(publicKey)
        if let cached = memory[key] { return cached }
        if missing.contains(key) { return nil }
        guard let url = Self.fileURL(publicKey), let data = try? Data(contentsOf: url),
              let image = UIImage(data: data) else {
            missing.insert(key)
            return nil
        }
        memory[key] = image
        return image
    }

    /// The signed-in account's picture changed (or was first worked out).
    func save(_ source: UIImage, publicKey: String) {
        let side = Self.pixelSide
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let square = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let scale = max(side / max(source.size.width, 1), side / max(source.size.height, 1))
            let w = source.size.width * scale, h = source.size.height * scale
            source.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }
        guard let data = square.pngData(), let url = Self.fileURL(publicKey) else { return }
        let key = Self.key(publicKey)
        if let old = try? Data(contentsOf: url), old == data { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        memory[key] = square
        missing.remove(key)
        revision += 1
    }

    /// The account has no picture any more, or the account was deleted.
    func remove(publicKey: String) {
        let key = Self.key(publicKey)
        guard let url = Self.fileURL(publicKey), FileManager.default.fileExists(atPath: url.path) else {
            memory[key] = nil
            return
        }
        try? FileManager.default.removeItem(at: url)
        memory[key] = nil
        missing.insert(key)
        revision += 1
    }
}

/// A saved account's picture, or its initials until one is known.
struct SavedAccountAvatar: View {
    let publicKey: String
    let name: String
    var size: CGFloat = 40
    @ObservedObject private var avatars = SavedAccountAvatars.shared

    var body: some View {
        let _ = avatars.revision
        KNSAvatarView(avatarURLString: nil, fallbackText: name, size: size,
                      overrideImage: avatars.image(publicKey: publicKey))
            .accessibilityHidden(true)
    }
}

/// Whether the accounts menu is up, and the finger sliding over it from the dock (`HubMenuState`'s twin).
@MainActor
final class AccountMenuState: ObservableObject {
    static let shared = AccountMenuState()

    enum Choice: Hashable {
        /// A saved account, by its id.
        case account(String)
        case addAnother
    }

    @Published var isPresented = false {
        didSet { if !isPresented, highlighted != nil { highlighted = nil } }
    }
    @Published private(set) var highlighted: Choice?
    /// What that finger was let go on: the menu acts on it and clears this.
    @Published var released: Choice?
    /// The panel's place in the window, and each row's in the panel.
    var panelFrame: CGRect = .zero
    var rowFrames: [Choice: CGRect] = [:]

    func slide(to point: CGPoint?) {
        let under = point.flatMap { choice(at: $0) }
        guard under != highlighted else { return }
        if under != nil { Haptics.selection() }
        highlighted = under
    }

    /// Let go on a choice: picked. Away from them all the menu closes; on Profile it stays, to be tapped.
    func release(at point: CGPoint, movedAway: Bool) {
        let picked = choice(at: point)
        highlighted = nil
        if let picked {
            released = picked
        } else if movedAway {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { isPresented = false }
        }
    }

    private func choice(at point: CGPoint) -> Choice? {
        guard isPresented, panelFrame.insetBy(dx: -24, dy: 0).contains(point) else { return nil }
        let y = point.y - panelFrame.minY
        return rowFrames.first { y >= $0.value.minY - 1 && y <= $0.value.maxY + 1 }?.key
    }
}

private struct AccountMenuRowFrames: PreferenceKey {
    static let defaultValue: [AccountMenuState.Choice: CGRect] = [:]
    static func reduce(value: inout [AccountMenuState.Choice: CGRect], nextValue: () -> [AccountMenuState.Choice: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct AccountMenuHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Holding the dock's Profile (owner, 2026-12-03; a button on Profile and a half sheet before): the accounts
/// saved on this phone in a panel over it, the signed-in one checked, and Add Another Account. Slide to
/// one and let go, or let go on Profile and tap one. Laid over the tabs, dock and all.
struct AccountMenu: View {
    @ObservedObject private var menu = AccountMenuState.shared
    @ObservedObject private var walletManager = WalletManager.shared
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @State private var contentHeight: CGFloat = 0
    @State private var keysMissing = false
    @State private var confirmAddAnother = false

    /// From the bottom of the safe area to just above the dock.
    private static let dockClearance: CGFloat = 72
    private static let space = "accountMenuPanel"

    private var currentAddress: String? { walletManager.currentWallet?.publicAddress }

    private func isCurrent(_ account: SavedAccountSummary) -> Bool {
        guard let currentAddress else { return false }
        return WalletManager.accountAddressVariants(account.publicAddress)
            .contains { $0.lowercased() == currentAddress.lowercased() }
    }

    /// The signed-in account first, then the rest as the sign-in screen lists them.
    private var accounts: [SavedAccountSummary] {
        let all = walletManager.savedAccounts
        return all.filter(isCurrent) + all.filter { !isCurrent($0) }
    }

    var body: some View {
        let shown = menu.isPresented
        GeometryReader { geo in
            let area = geo.frame(in: .global)
            let width = min(geo.size.width * 0.7, 300)
            let height = min(contentHeight > 0 ? contentHeight : 120, geo.size.height * 0.5)
            let rest = CGRect(x: area.maxX - 16 - width, y: area.maxY - Self.dockClearance - height, width: width, height: height)
            ZStack(alignment: .bottomTrailing) {
                // a tap outside, the dock included, closes it
                Color.black.opacity(shown ? 0.35 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                    .allowsHitTesting(shown)
                    .accessibilityHidden(true)
                // always in the tree, taking taps as soon as it opens (as Kaspa Hub's menu)
                panel
                    .frame(width: width, height: height)
                    .coordinateSpace(name: Self.space)
                    .onPreferenceChange(AccountMenuRowFrames.self) { menu.rowFrames = $0 }
                    .background(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(.regularMaterial)
                            .overlay(
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                            )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .shadow(color: Color.black.opacity(0.25), radius: 18, x: 0, y: 8)
                    .padding(.trailing, 16)
                    .padding(.bottom, Self.dockClearance)
                    .scaleEffect(shown ? 1 : 0.4, anchor: .bottomTrailing)
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(shown)
                    .accessibilityHidden(!shown)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .onAppear { menu.panelFrame = rest }
            .onChange(of: rest) { menu.panelFrame = $0 }
        }
        .onChange(of: menu.released) { choice in
            guard let choice else { return }
            menu.released = nil
            pick(choice)
        }
        .alert("Recovery Phrase Needed", isPresented: $keysMissing) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This account's keys aren't on this phone. Log out, then sign in to it from the accounts screen with its recovery phrase.")
        }
        .alert("Add Another Account?", isPresented: $confirmAddAnother) {
            Button("Log Out") { Task { await walletManager.logout() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll go to the accounts screen to create or import one. This account stays saved on this phone.")
        }
    }

    private func close() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { menu.isPresented = false }
    }

    private var panel: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(accounts) { account in
                    row(.account(account.id)) {
                        SavedAccountAvatar(publicKey: account.publicKey, name: account.displayAlias, size: 34)
                        Text(verbatim: account.displayAlias)
                            .font(.body.weight(.medium))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if isCurrent(account) {
                            Image(systemName: "checkmark")
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(.accentColor)
                                .accessibilityLabel(Text("Signed in"))
                        }
                    }
                }
                Divider()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                row(.addAnother) {
                    Image(systemName: "plus")
                        .font(.scaled(size: 16, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.accentColor.opacity(0.18)))
                    Text("Add Another Account")
                        .font(.body.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer(minLength: 4)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .background(GeometryReader { geo in
                Color.clear.preference(key: AccountMenuHeight.self, value: geo.size.height)
            })
        }
        .onPreferenceChange(AccountMenuHeight.self) { height in
            if height > 0, abs(height - contentHeight) > 0.5 { contentHeight = height }
        }
    }

    private func row<Content: View>(_ choice: AccountMenuState.Choice, @ViewBuilder content: () -> Content) -> some View {
        let content = content()
        return Button {
            pick(choice)
        } label: {
            HStack(spacing: 12) { content }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.accentColor.opacity(menu.highlighted == choice ? 0.22 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(GeometryReader { geo in
            Color.clear.preference(key: AccountMenuRowFrames.self, value: [choice: geo.frame(in: .named(Self.space))])
        })
    }

    private func pick(_ choice: AccountMenuState.Choice) {
        Haptics.impact(.light)
        close()
        switch choice {
        case .addAnother:
            confirmAddAnother = true
        case .account(let id):
            guard let account = walletManager.savedAccounts.first(where: { $0.id == id }), !isCurrent(account) else { return }
            guard walletManager.hasKeysOnThisPhone(account) else {
                keysMissing = true
                return
            }
            let go = { _ = Task { @MainActor in await walletManager.switchToSavedAccount(account) } }
            if settingsViewModel.settings.biometricAccountLoginEnabled {
                DeviceAuth.authenticate(reason: String(format: AppLocalization.string("Unlock to sign in to %@"), account.displayAlias)) {
                    go()
                } onFailure: {}
            } else {
                go()
            }
        }
    }
}

/// Share Profile beside Profile's title (owner, 2026-11-26).
struct ProfileShareChip: View {
    let action: () -> Void

    @ViewBuilder
    private var glass: some View {
        if #available(iOS 26.0, *) {
            Color.clear.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            Capsule()
                .fill(.regularMaterial)
                .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.6))
        }
    }

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.up")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                Text("Share Profile")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(glass)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
