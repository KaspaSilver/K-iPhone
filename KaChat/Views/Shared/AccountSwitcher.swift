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

/// Whether the accounts menu is up, and the finger sliding over it from the dock.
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
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @State private var contentHeight: CGFloat = 0
    @State private var keysMissing = false
    @State private var confirmAddAnother = false
    /// The rows, worked out when the saved accounts change or the menu opens, not on every wallet change:
    /// this view sits over every screen (audit 2026-12-10 M13).
    @State private var listed: [ListedAccount] = []
    /// The panel is built only while it's up or closing (audit 2026-12-10 M13).
    @State private var mounted = false

    private struct ListedAccount: Identifiable, Equatable {
        let account: SavedAccountSummary
        let isCurrent: Bool
        var id: String { account.id }
    }

    /// Read, not observed (audit 2026-12-10 M13).
    private var walletManager: WalletManager { WalletManager.shared }

    /// From the bottom of the safe area to just above the dock.
    private static let dockClearance: CGFloat = 72
    private static let space = "accountMenuPanel"

    private func isCurrent(_ account: SavedAccountSummary) -> Bool {
        guard let currentAddress = walletManager.currentWallet?.publicAddress else { return false }
        return WalletManager.accountAddressVariants(account.publicAddress)
            .contains { $0.lowercased() == currentAddress.lowercased() }
    }

    /// The signed-in account first, then the rest as the sign-in screen lists them.
    private func refreshAccounts(_ all: [SavedAccountSummary]) {
        let marked = all.map { ListedAccount(account: $0, isCurrent: isCurrent($0)) }
        listed = marked.filter(\.isCurrent) + marked.filter { !$0.isCurrent }
    }

    /// Until the panel has been measured once (it's no longer laid out while hidden): 48 pt rows, 2 pt
    /// apart, the divider and the padding.
    private var estimatedHeight: CGFloat {
        let rows = CGFloat(listed.count + 1)
        return rows * 48 + rows * 2 + 9 + 16
    }

    var body: some View {
        let shown = menu.isPresented
        GeometryReader { geo in
            let area = geo.frame(in: .global)
            let width = min(geo.size.width * 0.7, 300)
            let height = min(contentHeight > 0 ? contentHeight : estimatedHeight, geo.size.height * 0.5)
            let rest = CGRect(x: area.maxX - 16 - width, y: area.maxY - Self.dockClearance - height, width: width, height: height)
            ZStack(alignment: .bottomTrailing) {
                // a tap outside, the dock included, closes it
                Color.black.opacity(shown ? 0.35 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                    .allowsHitTesting(shown)
                    .accessibilityHidden(true)
                // built only while up (its rows lay out on the frame it opens, before the finger slides), and
                // kept until it has faded out (audit 2026-12-10 M13)
                if shown || mounted {
                    panel
                        .frame(width: width, height: height)
                        .coordinateSpace(name: Self.space)
                        .onPreferenceChange(AccountMenuRowFrames.self) { menu.rowFrames = $0 }
                        .background(
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .fill(.regularMaterial)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                                        .stroke(KPalette.hairline, lineWidth: 0.8)  // audit 2026-12-10-2 M10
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
                        .transition(.scale(scale: 0.4, anchor: .bottomTrailing).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .onAppear { menu.panelFrame = rest }
            .onChange(of: rest) { menu.panelFrame = $0 }
        }
        .onChange(of: menu.isPresented) { isUp in
            if isUp {
                refreshAccounts(walletManager.savedAccounts)
                mounted = true
            } else {
                // let the close animation finish before the panel leaves the tree
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    if !menu.isPresented {
                        mounted = false
                        // the rows are gone: a slide before they're measured again picks nothing (audit 2026-12-10-2 L5)
                        menu.rowFrames = [:]
                    }
                }
            }
        }
        // fires once on appear with the current list, then only when the saved accounts change
        .onReceive(WalletManager.shared.$savedAccounts.removeDuplicates()) { all in
            refreshAccounts(all)
        }
        // and when the signed-in account changes, so the menu's first frame after a switch has the new order and check
        // (audit 2026-12-10-2 L5)
        .onReceive(WalletManager.shared.$currentWallet.map { $0?.publicAddress }.removeDuplicates().dropFirst()) { _ in
            refreshAccounts(walletManager.savedAccounts)
        }
        .onChange(of: menu.released) { choice in
            guard let choice else { return }
            menu.released = nil
            pick(choice)
        }
        // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
        .panelNotice("Recovery Phrase Needed", Binding(
            get: { keysMissing ? "This account's keys aren't on this phone. Log out, then sign in to it from the accounts screen with its recovery phrase." : nil },
            set: { if $0 == nil { keysMissing = false } }
        ))
        .panelQuestion("Add Another Account?",
                       note: "You'll go to the accounts screen to create or import one. This account stays saved on this phone.",
                       isPresented: $confirmAddAnother, choices: [
            .init(title: "Log Out", icon: "rectangle.portrait.and.arrow.right") { Task { await walletManager.logout() } },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
    }

    private func close() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { menu.isPresented = false }
    }

    private var panel: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(listed) { item in
                    let account = item.account
                    row(.account(account.id)) {
                        SavedAccountAvatar(publicKey: account.publicKey, name: account.displayAlias, size: 34)
                        Text(verbatim: account.displayAlias)
                            .font(.body.weight(.medium))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if item.isCurrent {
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
                // the passcode alert worded for signing in, as the sign-in screen's (audit 2026-12-10-3 L14)
                DeviceAuth.authenticate(reason: String(format: AppLocalization.string("Unlock to sign in to %@"), account.displayAlias),
                                        passcodeMessage: OnboardingView.signInPasscodeMessage) {
                    go()
                } onRefusal: { _ in }
            } else {
                go()
            }
        }
    }
}

/// Share Profile beside Profile's title (owner, 2026-11-26).
struct ProfileShareChip: View {
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            GlassChipLabel(title: "Share Profile", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(.plain)
    }
}

/// The glass capsule Profile's buttons share (owner, 2026-12-25: all of them as Share Profile): the system's on iOS 26.
struct GlassCapsule: View {
    var body: some View {
        if #available(iOS 26.0, *) {
            Color.clear.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            Capsule()
                .fill(.regularMaterial)
                .overlay(Capsule().stroke(KPalette.hairline, lineWidth: 0.6))
        }
    }
}

/// A profile header's button: its icon in the accent and its name on `GlassCapsule`. Profile's own, other people's and User Info's.
struct GlassChipLabel: View {
    let title: LocalizedStringKey
    var systemImage = ""
    /// A picture in place of the symbol (Tip's Kaspa logo).
    var image: String? = nil
    /// Red on Log Out, its name too.
    var isDestructive = false

    var body: some View {
        HStack(spacing: 6) {
            if let image {
                Image(image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
            } else {
                Image(systemName: systemImage)
                    .foregroundColor(isDestructive ? .red : .accentColor)
            }
            Text(title)
                .foregroundColor(isDestructive ? .red : .primary)
                // a long translation shrinks rather than wraps
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(GlassCapsule())
        .contentShape(Capsule())
    }
}
