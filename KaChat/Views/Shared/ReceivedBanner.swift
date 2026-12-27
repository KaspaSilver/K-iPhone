import SwiftUI
import UIKit
import UserNotifications

/// Kaspa received while K is open (owner, 2026-12-25): K's own banner, never iOS's. On any address: the Chatting Address (a chat's
/// payment, a tip), Manage Addresses' and Cold Storage's. Every notification that shows with K open passes `willPresent`, which
/// has decided by then that this one may show; `takesOver` draws it here and takes only iOS's banner out, its sound staying.
/// In the background and when closed, iOS's banner as before.
///
/// It says the amount whatever Show in Notifications is set to: that hides what a locked phone shows, and this is only ever
/// drawn inside K.
@MainActor
final class ReceivedBanner {
    static let shared = ReceivedBanner()

    /// What K's own notices carry with the full words, since the notification itself may be shortened.
    nonisolated static let textKey = "k_received"

    struct Item {
        let id: String
        var title: String?
        let text: String
        /// Whose picture it shows; nil is the Kaspa logo.
        var person: String?
        let open: @MainActor () -> Void
    }

    private var waiting: [Item] = []
    private var window: UIWindow?
    private var hideTask: Task<Void, Never>?

    /// K left the front: what's waiting is in Profile's bell, and shown when K is next opened it would be old news.
    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ReceivedBanner.shared.clear() }
        }
    }

    /// True when this notification is Kaspa received and K showed it itself.
    func takesOver(_ notification: UNNotification) -> Bool {
        guard UIApplication.shared.applicationState == .active,
              let item = Self.item(from: notification) else { return false }
        return show(item)
    }

    // MARK: - What it says

    private static func item(from notification: UNNotification) -> Item? {
        let content = notification.request.content, info = content.userInfo
        let id = InAppBanner.txId(of: notification)
        let type = info["type"] as? String
        let own = info[textKey] as? String

        if type == "address_activity" || content.threadIdentifier == AddressActivityNotifier.notificationThreadIdentifier {
            let address = (info["address"] as? String) ?? ""
            let open: @MainActor () -> Void = { openAddress(address) }
            if let own { return Item(id: id, text: own, open: open) }
            guard let kas = info["amount_kas"] as? String, !kas.isEmpty else {
                return Item(id: id, text: String(format: AppLocalization.string("Received %@"), "Kaspa"), open: open)
            }
            let amount = "\(kas) \(KaspaUnit.symbol)"
            // a send's own leftover: the push extension's words for it, never "Received"
            if OwnChangeLedger.holds(txId: id, address: address) {
                return Item(id: id, title: content.title == "K" ? nil : content.title, text: amount, open: open)
            }
            return Item(id: id, text: String(format: AppLocalization.string("Received %@ on %@"), locale: AppLocalization.locale,
                                             amount, AddressActivityNotifier.shortAddress(address)), open: open)
        }

        let kas = sompi(info["amount"]).map { "\(AddressActivityNotifier.formatKas($0)) \(KaspaUnit.symbol)" }
        if content.threadIdentifier == "kaposts" {
            guard type == "payment" || (info["kaposts_kind"] as? String) == "tip" else { return nil }
            let post = (info["postId"] as? String).flatMap { $0.count == 64 && $0.allSatisfy(\.isHexDigit) ? $0.lowercased() : nil }
            return Item(id: id, title: AppLocalization.string("Received tip"), text: kas ?? AppLocalization.string("Posts")) {
                if let post {
                    KaPostsDeepLink.pendingPostTxId = post
                    NotificationCenter.default.post(name: .openKaPost, object: nil, userInfo: [:])
                } else {
                    NotificationsRoute.pending = true
                    NotificationCenter.default.post(name: .openAllNotifications, object: nil)
                }
            }
        }

        // a payment in a chat, from its push or K's own notice of it
        let person = (info["sender"] as? String) ?? content.threadIdentifier
        guard own != nil || type == "payment", KaspaAddress.isValid(person) else { return nil }
        let name = ContactsManager.shared.getContact(byAddress: person).map { ContactsManager.shared.displayName(for: $0) }
            ?? KachatLive.identityName(person) ?? AddressActivityNotifier.shortAddress(person)
        // a push from a server of one's own only claims who sent it (audit 2026-12-26)
        let isNamed = own != nil || SharedDataManager.isBuiltInPushServer(AppSettings.load().pushIndexerURL)
        let text = own ?? kas.map { String(format: AppLocalization.string("Received %@"), $0) } ?? String(format: AppLocalization.string("Received %@"), "Kaspa")
        return Item(id: id, title: isNamed ? name : nil, text: text, person: isNamed ? person : nil) {
            ChatService.shared.pendingChatNavigation = person
            NotificationCenter.default.post(name: .openChat, object: nil, userInfo: ["contactAddress": person])
        }
    }

    private static func sompi(_ value: Any?) -> UInt64? {
        let sompi = (value as? NSNumber)?.uint64Value ?? (value as? String).flatMap(UInt64.init)
        return sompi.flatMap { $0 > 0 ? $0 : nil }
    }

    /// As the tapped notification: the address's history, or Wallet for a Cold Storage one.
    private static func openAddress(_ address: String) {
        if !address.isEmpty, AddressActivityNotifier.shared.opensHistory(for: address) {
            OwnAddressRoute.pending = address
            NotificationCenter.default.post(name: .openOwnAddress, object: nil)
        } else {
            PendingTabRoute.pending = .wallet
            NotificationCenter.default.post(name: .openProfile, object: nil)
        }
    }

    // MARK: - Showing it

    /// One at a time, in the order they came.
    private func show(_ item: Item) -> Bool {
        if window != nil || !waiting.isEmpty {
            waiting.append(item)
            showNext()
            return true
        }
        return put(item)
    }

    /// The next one leaves the line only once it's up: K may not be in front just then (Control Center, a call).
    private func showNext() {
        guard window == nil, let next = waiting.first else { return }
        if put(next) { waiting.removeFirst() } else { AppActiveGate.whenActive(key: "received-banner") { [weak self] in self?.showNext() } }
    }

    private func put(_ item: Item) -> Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return false }
        let bounds = scene.coordinateSpace.bounds
        let top = scene.windows.first(where: \.isKeyWindow)?.safeAreaInsets.top ?? 0
        let width = min(bounds.width, 480)
        let host = UIHostingController(rootView: ReceivedBannerCard(item: item) { [weak self] opens in
            self?.hide()
            if opens { item.open() }
        })
        host.view.backgroundColor = .clear
        if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
        let height = host.sizeThatFits(in: CGSize(width: width, height: bounds.height / 2)).height
        // a window of its own, over sheets and full-screen pages, only as large as the banner, so the rest of the screen
        // keeps every touch
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .statusBar + 1
        window.backgroundColor = .clear
        window.clipsToBounds = false
        window.frame = CGRect(x: bounds.midX - width / 2, y: max(top, 8), width: width, height: height)
        window.rootViewController = host
        self.window = window
        let away = CGAffineTransform(translationX: 0, y: -(window.frame.maxY + 40))
        window.transform = UIAccessibility.isReduceMotionEnabled ? .identity : away
        window.alpha = UIAccessibility.isReduceMotionEnabled ? 0 : 1
        window.isHidden = false
        UIView.animate(withDuration: 0.45, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0,
                       options: [.allowUserInteraction]) {
            window.transform = .identity
            window.alpha = 1
        }
        UIAccessibility.post(notification: .announcement, argument: [item.title, item.text].compactMap { $0 }.joined(separator: ", "))
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UIAccessibility.isVoiceOverRunning ? 9_000_000_000 : 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.hide()
        }
        return true
    }

    private func hide() {
        hideTask?.cancel()
        guard let window, window.isUserInteractionEnabled else { return }
        window.isUserInteractionEnabled = false
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseIn]) {
            if UIAccessibility.isReduceMotionEnabled { window.alpha = 0 }
            else { window.transform = CGAffineTransform(translationX: 0, y: -(window.bounds.height + window.center.y + 40)) }
        } completion: { [weak self] _ in
            window.isHidden = true
            window.rootViewController = nil
            guard let self, self.window === window else { return }
            self.window = nil
            self.showNext()
        }
    }

    /// Log Out or an account switch: nothing of the last account's stays or follows.
    func clear() {
        waiting = []
        hide()
    }
}

private struct ReceivedBannerCard: View {
    let item: ReceivedBanner.Item
    /// True when tapped, false when swiped away.
    let close: (_ opens: Bool) -> Void
    @State private var drag: CGFloat = 0

    var body: some View {
        HStack(spacing: 12) {
            if let person = item.person {
                KNSAvatarView(avatarURLString: nil, fallbackText: item.title ?? "", size: 42, contactAddress: person)
            } else {
                Image("KaspaLogo").resizable().scaledToFit().frame(width: 42, height: 42)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let title = item.title, !title.isEmpty {
                    Text(verbatim: title).font(.footnote).foregroundColor(.secondary).lineLimit(1)
                }
                Text(verbatim: item.text)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.accentColor.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 14, x: 0, y: 6)
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .offset(y: min(drag * 0.25, 8) + min(0, drag))
        .onTapGesture { close(true) }
        .highPriorityGesture(
            DragGesture(minimumDistance: 4)
                .onChanged { drag = $0.translation.height }
                .onEnded { value in
                    if value.translation.height < -20 || value.predictedEndTranslation.height < -60 {
                        close(false)
                    } else {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { drag = 0 }
                    }
                }
        )
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text("Swipe up to dismiss"))
    }
}
