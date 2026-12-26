import SwiftUI
import UIKit

// A held message (owner, 2026-12-03: "more dynamic feel", a half sheet of tiles before). It sinks under
// the finger, then lifts over the dimmed chat with its menu growing out of it: the action button's own
// panel. Keep the finger down and slide to a choice, or let go and tap one. One modifier
// (`messageActions`) for every kind of bubble, in private chats, groups, public chats and posts.

/// The message held down, from the hold until it's back in its place. Drawn over the whole window, so
/// no screen needs to hold an overlay for it.
@MainActor
final class MessageHold: ObservableObject {
    static let shared = MessageHold()

    struct Held {
        /// The bubble as it was on screen.
        let snapshot: UIView
        let cornerRadius: CGFloat
        let items: [FloatingActionMenu.Item]
        /// The part of it on screen, in the window.
        var frame: CGRect
        let insets: UIEdgeInsets
    }

    @Published private(set) var held: Held?
    @Published private(set) var isOpen = false
    /// The choice under the finger that's still down.
    @Published private(set) var highlighted: String?
    /// Where the menu and its rows are, in the window and in the menu, for that finger.
    var panelFrame: CGRect = .zero
    var rowFrames: [String: CGRect] = [:]

    private var host: UIHostingController<AnyView>?
    private weak var source: MessageHoldProbe.ProbeView?
    private var setHidden: ((Bool) -> Void)?
    private var start: CGPoint?
    /// The finger went somewhere: the menu may have opened right under it.
    private var moved = false
    /// Scrolling and the swipe back, off while the finger picks.
    private var stilled: [UIGestureRecognizer] = []
    /// The keyboard's top edge, in the screen; nil when it's down.
    private var keyboardTop: CGFloat?

    private init() {
        NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated {
                MessageHold.shared.keyboardTop = end.flatMap { $0.height > 0 && $0.minY < UIScreen.main.bounds.height - 1 ? $0.minY : nil }
            }
        }
    }

    /// The menu ends above the keyboard.
    func bottomLimit(in height: CGFloat, insets: UIEdgeInsets) -> CGFloat {
        min(height - max(insets.bottom, 12), keyboardTop ?? .infinity) - 8
    }

    /// `sunk` is the scale the bubble is drawn at under the finger. `setHidden` hides the bubble while
    /// its copy is up.
    func lift(_ probe: MessageHoldProbe.ProbeView, sunk: CGFloat, cornerRadius: CGFloat,
              items: [FloatingActionMenu.Item], setHidden: @escaping (Bool) -> Void) {
        guard held == nil, !items.isEmpty, let window = probe.window else { return }
        let frame = probe.visibleFrame
        guard frame.width > 1, frame.height > 1 else { return }
        let whole = probe.convert(probe.bounds, to: nil)
        // where it's drawn now: shrunk about its own center
        let drawn = CGRect(x: whole.midX + (frame.minX - whole.midX) * sunk, y: whole.midY + (frame.minY - whole.midY) * sunk,
                           width: frame.width * sunk, height: frame.height * sunk)
        guard let snapshot = window.resizableSnapshotView(from: drawn, afterScreenUpdates: false, withCapInsets: .zero) else { return }

        source = probe
        self.setHidden = setHidden
        highlighted = nil
        panelFrame = .zero
        rowFrames = [:]
        moved = false
        start = probe.fingerPoint
        if start != nil { stillScrolling(around: probe) }
        Haptics.impact(.medium)
        held = Held(snapshot: snapshot, cornerRadius: cornerRadius, items: items, frame: frame, insets: window.safeAreaInsets)

        // The overlay places things by the window's own (physical) frames, so it's laid out left to
        // right; the menu itself reads in K's language and its direction (audit 2026-12-10-3 M7, L10).
        let direction = AppSettings.load().language.layoutDirection   // the shared helper (audit 2026-12-10-5 L7)
        let host = UIHostingController(rootView: AnyView(
            MessageHoldOverlay(hold: self, direction: direction)
                .environment(\.locale, AppLocalization.locale)
                .environment(\.layoutDirection, .leftToRight)
        ))
        host.view.backgroundColor = .clear
        host.view.frame = window.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.accessibilityViewIsModal = true
        window.addSubview(host.view)
        host.view.layoutIfNeeded()
        self.host = host
        // on the next turn, so the copy is there to grow from
        DispatchQueue.main.async {
            guard self.host === host else { return }
            self.setHidden?(true)
            withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) { self.isOpen = true }
            UIAccessibility.post(notification: .screenChanged, argument: host.view)
        }
    }

    // MARK: The finger still down

    func slide(to point: CGPoint) {
        guard isOpen, let start else { return }
        if !moved {
            guard hypot(point.x - start.x, point.y - start.y) > 16 else { return }
            moved = true
        }
        let choice = choice(at: point)?.id
        guard choice != highlighted else { return }
        if choice != nil { Haptics.selection() }
        highlighted = choice
    }

    /// Let go on a choice: picked. Let go where it was held: the menu stays, to be tapped.
    func release(at point: CGPoint) {
        guard let start else { return }
        let picked = moved ? choice(at: point) : nil
        fingerLeft()
        if let picked {
            pick(picked)
        } else if hypot(point.x - start.x, point.y - start.y) > 40 {
            close()
        }
    }

    /// Up, or taken away by the system: scrolling is back, and the menu stays.
    func fingerLeft() {
        start = nil
        highlighted = nil
        stilled.forEach { $0.isEnabled = true }
        stilled = []
    }

    private func stillScrolling(around view: UIView) {
        var current: UIView? = view
        while let found = current {
            for recognizer in found.gestureRecognizers ?? [] where recognizer is UIPanGestureRecognizer && recognizer.isEnabled {
                recognizer.isEnabled = false
                stilled.append(recognizer)
            }
            current = found.superview
        }
    }

    // MARK: Picking and closing

    func pick(_ choice: FloatingActionMenu.Item) {
        guard isOpen else { return }
        Haptics.impact(.light)
        close()
        // once it's back in its place: a choice may open a sheet of its own
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { choice.action() }
    }

    func close() {
        guard let host else { return }
        fingerLeft()
        // the chat takes taps again at once, not only when the copy is back in its place
        host.view.isUserInteractionEnabled = false
        // the chat may have moved under it
        if let source, source.window != nil { held?.frame = source.visibleFrame }
        withAnimation(.easeOut(duration: 0.2)) { isOpen = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.21) {
            guard self.host === host else { return }
            self.remove()
        }
    }

    /// The message's row is gone (the chat closed, another tab opened): nothing to go back to.
    func sourceLeft(_ probe: MessageHoldProbe.ProbeView) {
        guard source === probe else { return }
        fingerLeft()
        // not while the view tree is being taken apart
        DispatchQueue.main.async {
            guard self.source === probe || self.source == nil else { return }
            if probe.window == nil { self.remove() }
        }
    }

    private func remove() {
        setHidden?(false)
        setHidden = nil
        source = nil
        host?.view.removeFromSuperview()
        host = nil
        isOpen = false
        held = nil
    }

    private func choice(at point: CGPoint) -> FloatingActionMenu.Item? {
        guard let held, panelFrame.insetBy(dx: -24, dy: 0).contains(point) else { return nil }
        let y = point.y - panelFrame.minY
        return held.items.first { item in
            guard let frame = rowFrames[item.id] else { return false }
            return y >= frame.minY - 1 && y <= frame.maxY + 1
        }
    }
}

/// The bubble's copy and its menu. The menu is always under the bubble, which moves up for it when
/// there's no room, and shrinks when it's too tall for both.
private struct MessageHoldOverlay: View {
    @ObservedObject var hold: MessageHold
    /// K's language's direction, for the menu's own rows.
    let direction: LayoutDirection
    @State private var panelSize: CGSize = .zero

    private static let width: CGFloat = 236
    private static let gap: CGFloat = 10

    var body: some View {
        GeometryReader { geo in
            if let held = hold.held {
                content(held, in: geo.size)
            }
        }
        .ignoresSafeArea()
        .accessibilityAction(.escape) { hold.close() }
    }

    private func content(_ held: MessageHold.Held, in area: CGSize) -> some View {
        let open = hold.isOpen
        let top = held.insets.top + 8
        let bottom = hold.bottomLimit(in: area.height, insets: held.insets)
        let frame = held.frame
        let room = max(40, bottom - top - Self.gap - panelSize.height)
        let scale = min(1.04, room / frame.height)
        let size = CGSize(width: frame.width * scale, height: frame.height * scale)
        // it grows from its own side of the chat
        let trailing = frame.midX > area.width / 2
        let left = trailing ? frame.maxX - size.width : frame.minX
        let y = max(top, min(frame.midY - size.height / 2, bottom - panelSize.height - Self.gap - size.height))
        let panelX = min(max(trailing ? frame.maxX - Self.width : frame.minX, 16), max(16, area.width - Self.width - 16))
        let panelY = y + size.height + Self.gap
        let rest = CGRect(x: panelX, y: panelY, width: Self.width, height: panelSize.height)
        return ZStack(alignment: .topLeading) {
            // a tap outside closes it
            Color.black.opacity(open ? 0.5 : 0)
                .contentShape(Rectangle())
                .onTapGesture { hold.close() }
                .accessibilityHidden(true)
            SnapshotView(view: held.snapshot)
                .frame(width: frame.width, height: frame.height)
                .clipShape(RoundedRectangle(cornerRadius: held.cornerRadius, style: .continuous))
                .shadow(color: .black.opacity(open ? 0.35 : 0), radius: 14, y: 6)
                .scaleEffect(open ? scale : 1)
                .position(x: open ? left + size.width / 2 : frame.midX, y: open ? y + size.height / 2 : frame.midY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            FloatingActionPanel(items: held.items, width: Self.width, highlighted: hold.highlighted,
                                maxHeight: max(120, bottom - top - Self.gap - 60)) { hold.pick($0) }
                .environment(\.layoutDirection, direction)
                .onPreferenceChange(FloatingActionRowFrames.self) { hold.rowFrames = $0 }
                .background(GeometryReader { panel in
                    Color.clear
                        .onAppear { panelSize = panel.size }
                        .onChange(of: panel.size) { panelSize = $0 }
                })
                .scaleEffect(open ? 1 : 0.3, anchor: trailing ? .topTrailing : .topLeading)
                .opacity(open ? 1 : 0)
                // out of the bubble, wherever that is
                .offset(x: panelX, y: open ? panelY : frame.maxY)
                .onAppear { hold.panelFrame = rest }
                // from the change itself: what the closure captured is the last pass's
                .onChange(of: rest) { hold.panelFrame = $0 }
        }
        .frame(width: area.width, height: area.height, alignment: .topLeading)
        // turned, or the window resized: its place is no longer there
        .onChange(of: area) { _ in hold.close() }
    }

    private struct SnapshotView: UIViewRepresentable {
        let view: UIView

        func makeUIView(context: Context) -> UIView {
            let box = UIView()
            box.isUserInteractionEnabled = false
            view.frame = box.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            box.addSubview(view)
            return box
        }

        func updateUIView(_ box: UIView, context: Context) {}
    }
}

/// Behind a bubble, taking no touches: says where it is, and follows the finger that held it. The hold
/// itself is SwiftUI's, beside the bubble's own taps.
struct MessageHoldProbe: UIViewRepresentable {
    /// The probe's view, for the modifier to lift from.
    final class Reference {
        weak var view: ProbeView?
        /// The bubble is drawn smaller, under the finger.
        var isSunk = false
    }

    let reference: Reference

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        reference.view = view
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) { reference.view = view }

    final class ProbeView: UIView {
        /// Every bubble on screen, for the slide that replies (`ReplySlidePan`).
        static let live = NSHashTable<ProbeView>.weakObjects()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                Self.live.add(self)
                _ = MessageHold.shared
                let scroller = scroller
                MessageHoldFinger.follow(in: scroller ?? window)
                if let scroller { SendFlight.shared.list = scroller }
            } else {
                Self.live.remove(self)
                MessageHold.shared.sourceLeft(self)
            }
        }

        private var scroller: UIScrollView? {
            var view = superview
            while let current = view {
                if let scroll = current as? UIScrollView, scroll.isScrollEnabled { return scroll }
                view = current.superview
            }
            return nil
        }

        /// The finger holding it, in the window; nil when none is down (VoiceOver).
        var fingerPoint: CGPoint? { MessageHoldFinger.point(in: scroller ?? window) }

        /// The bubble's part that isn't under the chat's header or composer, in the window.
        var visibleFrame: CGRect {
            let whole = convert(bounds, to: nil)
            guard let scroller else { return whole }
            let shown = scroller.convert(scroller.bounds.inset(by: scroller.adjustedContentInset), to: nil)
            let visible = whole.intersection(shown)
            return visible.isNull || visible.height < 24 ? whole : visible
        }
    }
}

/// One recognizer per scrolling chat, beside every other gesture and cancelling none: it only tells
/// `MessageHold` where a finger held for a moment goes.
private final class MessageHoldFinger: UILongPressGestureRecognizer, UIGestureRecognizerDelegate {
    @MainActor static func follow(in view: UIView?) {
        guard let view, !(view.gestureRecognizers ?? []).contains(where: { $0 is MessageHoldFinger }) else { return }
        let finger = MessageHoldFinger()
        finger.addTarget(finger, action: #selector(moved))
        // before the bubble's own hold, so it's down by then
        finger.minimumPressDuration = 0.3
        finger.cancelsTouchesInView = false
        finger.delaysTouchesEnded = false
        finger.delegate = finger
        view.addGestureRecognizer(finger)
    }

    @MainActor static func point(in view: UIView?) -> CGPoint? {
        guard let finger = view?.gestureRecognizers?.first(where: { $0 is MessageHoldFinger }),
              finger.state == .began || finger.state == .changed else { return nil }
        return finger.location(in: nil)
    }

    @objc private func moved() {
        switch state {
        case .changed: MessageHold.shared.slide(to: location(in: nil))
        case .ended: MessageHold.shared.release(at: location(in: nil))
        case .cancelled, .failed: MessageHold.shared.fingerLeft()
        default: break
        }
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

// MARK: - The modifier

/// The moment a link under the finger asked for its own menu: the bubble's stands down for it.
@MainActor
enum LinkLongPress {
    static var lastFiredAt: Date = .distantPast
}

private struct MessageActionsModifier: ViewModifier {
    let cornerRadius: CGFloat
    /// A link in the text that was held, and what to offer for it.
    let link: Binding<URL?>
    let linkActions: (URL) -> [MessageAction]
    /// The message's text, scanned for links only while VoiceOver runs.
    let linkText: String?
    let actions: () -> [MessageAction]

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverOn
    @Environment(\.isReplyCopy) private var isReplyCopy
    @State private var isPressed = false
    @State private var isLifted = false
    @State private var probe = MessageHoldProbe.Reference()

    private static let sunk: CGFloat = 0.95

    func body(content: Content) -> some View {
        // reply mode's copy of the message only shows
        if isReplyCopy { content } else { live(content) }
    }

    private func live(_ content: Content) -> some View {
        content
            // your own flies in from the text field when it's sent
            .modifier(SentFlightModifier())
            .scaleEffect(isPressed ? Self.sunk : 1)
            .opacity(isLifted ? 0 : 1)
            .background(MessageHoldProbe(reference: probe))
            // Half a second: longer than the link long-press inside a text bubble (0.45s), so
            // on a link that one wins and this never fires.
            .onLongPressGesture(minimumDuration: 0.5) {
                guard Date().timeIntervalSince(LinkLongPress.lastFiredAt) > 0.8 else { return }
                lift(actions())
            } onPressingChanged: { pressing in
                press(pressing)
            }
            .onChange(of: link.wrappedValue) { url in
                guard let url else { return }
                link.wrappedValue = nil
                lift(linkActions(url))
            }
            // VoiceOver: each choice of the hold menu as an action, and Open Link for each link in
            // the text, which a hold can't reach (audit 2026-12-10-3 M10). Built only while it runs.
            .accessibilityActions {
                if voiceOverOn {
                    ForEach(actions()) { action in
                        Button(AppLocalization.string(action.title), action: action.action)
                    }
                    ForEach(Self.links(in: linkText), id: \.self) { url in
                        Button(Self.openLinkLabel(url)) { openLink(url) }
                    }
                }
            }
    }

    /// The http(s) links in the text, in order, each once.
    private static func links(in text: String?) -> [URL] {
        guard let text, !text.isEmpty, text.utf8.count <= 20_000, let detector = SharedDetectors.link else { return [] }
        var seen = Set<URL>()
        var found: [URL] = []
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  seen.insert(url).inserted else { continue }
            found.append(url)
            if found.count == 10 { break }
        }
        return found
    }

    private static func openLinkLabel(_ url: URL) -> String {
        let open = AppLocalization.string("Open Link")
        guard let host = url.host, !host.isEmpty else { return open }
        return "\(open): \(host)"
    }

    /// The link's own Open Link, as its hold menu has it; else the app's link router.
    private func openLink(_ url: URL) {
        if let open = linkActions(url).first(where: { $0.title == "Open Link" }) {
            open.action()
        } else {
            KaChatLinkRouter.openAnywhere(url, fromChat: true)
        }
    }

    /// It sinks a beat after the touch, so a flick or a tap never shows it.
    private func press(_ pressing: Bool) {
        if pressing {
            probe.isSunk = true
            withAnimation(.easeOut(duration: 0.28).delay(0.12)) { isPressed = true }
        } else {
            withAnimation(.easeOut(duration: 0.18)) { isPressed = false }
            // the hold that ends the press lifts it from where it's drawn now
            DispatchQueue.main.async { probe.isSunk = false }
        }
    }

    private func lift(_ built: [MessageAction]) {
        guard let view = probe.view else { return }
        MessageHold.shared.lift(view, sunk: probe.isSunk ? Self.sunk : 1, cornerRadius: cornerRadius,
                                items: built.map(\.menuItem)) { isLifted = $0 }
    }
}

private extension MessageAction {
    var menuItem: FloatingActionMenu.Item {
        .init(title: title, hint: subtitle, icon: systemImage, isDestructive: tint == .red, action: action)
    }
}

extension View {
    /// The message's hold menu, in place of `.contextMenu`. `actions` is built at the hold, so it sees
    /// the message as it is then. `cornerRadius` is the bubble's. `link` is a link in its text that was
    /// held instead, with `linkActions` for it.
    /// `linkText` is the message's text, whose links VoiceOver offers to open.
    func messageActions(cornerRadius: CGFloat = 16, link: Binding<URL?> = .constant(nil),
                        linkActions: @escaping (URL) -> [MessageAction] = { _ in [] },
                        linkText: String? = nil,
                        actions: @escaping () -> [MessageAction]) -> some View {
        modifier(MessageActionsModifier(cornerRadius: cornerRadius, link: link, linkActions: linkActions, linkText: linkText, actions: actions))
    }
}
