import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

// Replying as in iMessage (owner, 2026-12-25), one piece for private chats, groups and public chats:
// - `replySlide` on a row: its bubble slid to the right starts a reply to it. Up and down is still the list's, and a swipe
//   that starts off the bubble, or at the screen's edge, still goes back.
// - `replyMode` on the list: while a reply is being written the chat blurs and dims, and the message waits, sharp, right above
//   the composer. The screen's X, or a tap on the blurred chat, ends it.

private struct ReplyCopyKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// This bubble is reply mode's copy of the message: it isn't held, slid or flown.
    var isReplyCopy: Bool {
        get { self[ReplyCopyKey.self] }
        set { self[ReplyCopyKey.self] = newValue }
    }
}

extension View {
    /// `id` names the row for reply mode. `onReply` nil: nothing to reply to. `isAway`: it's the one reply mode shows.
    /// `onEnd`: the finger that slid it is up.
    func replySlide(id: String, isAway: Bool, onReply: (() -> Void)?, onEnd: @escaping () -> Void = {}) -> some View {
        modifier(ReplySlideModifier(id: id, isAway: isAway, onReply: onReply, onEnd: onEnd))
    }

    /// Right on the chat's list, under its header and composer. `inset` is the list's own side padding, `raise` room left for
    /// what floats over the composer (the fee pill).
    func replyMode<Message: Equatable, Row: View>(
        _ message: Message?, id: @escaping (Message) -> String, date: @escaping (Message) -> Date, inset: CGFloat, raise: CGFloat = 0,
        onClose: @escaping () -> Void, @ViewBuilder row: @escaping (Message) -> Row
    ) -> some View {
        modifier(ReplyModeModifier(message: message, id: id, date: date, inset: inset, raise: raise, onClose: onClose, row: row))
    }

    /// Behind something that takes a sideways drag itself (a voice note's waveform).
    func keepsReplySlideOff() -> some View { background(ReplySlideShield()) }
}

// MARK: - The slide

private struct ReplySlideModifier: ViewModifier {
    let id: String
    let isAway: Bool
    let onReply: (() -> Void)?
    let onEnd: () -> Void

    @Environment(\.isReplyCopy) private var isCopy
    @State private var x: CGFloat = 0
    /// The bubble in its row, for where the arrow comes out.
    @State private var bubble: CGRect = .zero

    func body(content: Content) -> some View {
        if isCopy {
            content
        } else {
            content
                .offset(x: x)
                .opacity(isAway ? 0 : 1)
                .overlay {
                    if x != 0, !isAway { arrow }
                }
                .background(ReplySlideProbe(id: id, isOn: onReply != nil, onMove: move, onRelease: release))
        }
    }

    /// In the gap the bubble leaves.
    private var arrow: some View {
        let progress = min(1, abs(x) / ReplySlideRow.commit)
        // someone else's row goes whole, picture and all; your own has room before its bubble
        let place = x > 0 ? (bubble.minX < 90 ? 0 : bubble.minX) + x - 24 : bubble.maxX + x + 24
        return Image(systemName: "arrowshape.turn.up.left.fill")
            .font(.scaled(size: 13, weight: .semibold))
            .foregroundColor(progress >= 1 ? .black : .secondary)
            .frame(width: 30, height: 30)
            .background(Circle().fill(progress >= 1 ? Color.accentColor : Color(.tertiarySystemFill)))
            .scaleEffect(0.5 + 0.5 * progress)
            .opacity(progress)
            .position(x: place, y: bubble.midY)
            .environment(\.layoutDirection, .leftToRight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func move(_ distance: CGFloat, _ frame: CGRect) {
        bubble = frame
        x = Self.eased(distance)
    }

    /// It gets heavier once it's far enough.
    private static func eased(_ distance: CGFloat) -> CGFloat {
        let size = abs(distance)
        let eased = size < ReplySlideRow.commit ? size : min(92, ReplySlideRow.commit + (size - ReplySlideRow.commit) * 0.3)
        return distance < 0 ? -eased : eased
    }

    /// `distance`: how far the finger went, nil when it was taken away. Never read from `x` here: on a quick slide the row
    /// hasn't caught up with the finger yet.
    private func release(_ distance: CGFloat?, _ replies: Bool) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.78)) { x = 0 }
        onEnd()
        if replies, let distance {
            ReplySlideRow.letGo = (id, Self.eased(distance), Date())
            onReply?()
        }
    }
}

/// Behind a row, taking no touches: where the row is, and what its slide does.
private struct ReplySlideProbe: UIViewRepresentable {
    let id: String
    let isOn: Bool
    let onMove: (CGFloat, CGRect) -> Void
    let onRelease: (CGFloat?, Bool) -> Void

    func makeUIView(context: Context) -> ReplySlideRow {
        let view = ReplySlideRow()
        update(view)
        return view
    }

    func updateUIView(_ view: ReplySlideRow, context: Context) { update(view) }

    private func update(_ view: ReplySlideRow) {
        view.id = id
        view.isOn = isOn
        view.onMove = onMove
        view.onRelease = onRelease
    }
}

final class ReplySlideRow: UIView {
    /// Past this, letting go replies.
    fileprivate static let commit: CGFloat = 54

    fileprivate var id = ""
    fileprivate var isOn = false
    fileprivate var onMove: ((CGFloat, CGRect) -> Void)?
    fileprivate var onRelease: ((CGFloat?, Bool) -> Void)?

    private static let live = NSHashTable<ReplySlideRow>.weakObjects()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            Self.live.remove(self)
            return
        }
        Self.live.add(self)
        if let scroller { ReplySlidePan.follow(in: scroller) }
    }

    private var scroller: UIScrollView? {
        var view = superview
        while let current = view {
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled { return scroll }
            view = current.superview
        }
        return nil
    }

    private var frameInWindow: CGRect { convert(bounds, to: nil) }

    /// How far a slide had taken a row when it was let go: reply mode's copy sets off from there.
    fileprivate static var letGo: (id: String, x: CGFloat, at: Date)?

    fileprivate static func slid(_ id: String) -> CGFloat {
        letGo.map { $0.id == id && Date().timeIntervalSince($0.at) < 0.3 ? $0.x : 0 } ?? 0
    }

    /// Where a message's row is in the window now, if it's drawn.
    static func frame(of id: String) -> CGRect? {
        live.allObjects.first { $0.id == id && $0.window != nil && $0.bounds.height > 1 }?.frameInWindow
    }

    /// The row whose bubble is under the finger, and that bubble in the window.
    fileprivate static func at(_ point: CGPoint, in scroller: UIView?) -> (row: ReplySlideRow, bubble: CGRect)? {
        guard let scroller, let row = live.allObjects.first(where: {
            $0.isOn && $0.window != nil && $0.isDescendant(of: scroller) && $0.frameInWindow.contains(point)
        }) else { return nil }
        guard !ReplySlideShield.ShieldView.covers(point) else { return nil }
        let frame = row.frameInWindow
        let bubbles = MessageHoldProbe.ProbeView.live.allObjects
            .filter { $0.window != nil }
            .map { $0.convert($0.bounds, to: nil) }
            .filter { frame.intersects($0) && $0.height > 1 }
        if let bubble = bubbles.first(where: { $0.contains(point) }) { return (row, bubble) }
        // a row with nothing to hold in it (a chess game's card) is slid as a whole
        return bubbles.isEmpty ? (row, frame) : nil
    }
}

private struct ReplySlideShield: UIViewRepresentable {
    func makeUIView(context: Context) -> ShieldView { ShieldView() }
    func updateUIView(_ view: ShieldView, context: Context) {}

    final class ShieldView: UIView {
        private static let live = NSHashTable<ShieldView>.weakObjects()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { Self.live.add(self) } else { Self.live.remove(self) }
        }

        static func covers(_ point: CGPoint) -> Bool {
            live.allObjects.contains { $0.window != nil && $0.convert($0.bounds, to: nil).contains(point) }
        }
    }
}

/// One for each chat's list. It gives up at once on a touch off a bubble or one going up, down or back, so the list scrolls
/// as before; the list and the swipe back wait for that.
private final class ReplySlidePan: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var row: ReplySlideRow?
    private var bubble: CGRect = .zero
    private var start: CGPoint = .zero

    @MainActor static func follow(in scroller: UIScrollView) {
        guard !(scroller.gestureRecognizers ?? []).contains(where: { $0 is ReplySlidePan }) else { return }
        let pan = ReplySlidePan()
        pan.addTarget(pan, action: #selector(moved))
        pan.maximumNumberOfTouches = 1
        pan.delegate = pan
        scroller.addGestureRecognizer(pan)
    }

    /// To the right; to the left where the app reads right to left, as the swipe back does.
    private var direction: CGFloat { AppSettings.load().language.layoutDirection == .rightToLeft ? -1 : 1 }
    private var way: CGFloat = 1

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard state == .possible, let window = view?.window else { return false }
        let point = touch.location(in: nil)
        way = direction
        // the edge is the swipe back's
        guard way > 0 ? point.x > 24 : point.x < window.bounds.width - 24 else { return false }
        guard let found = ReplySlideRow.at(point, in: view) else { return false }
        row = found.row
        let whole = found.row.convert(found.row.bounds, to: nil)
        bubble = found.bubble.offsetBy(dx: -whole.minX, dy: -whole.minY)
        start = point
        return true
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard state == .possible, let point = touches.first?.location(in: nil) else { return }
        let dx = (point.x - start.x) * way, dy = abs(point.y - start.y)
        if dx < -4 || (dy > 4 && dy > dx) { state = .failed }
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        let moved = translation(in: view)
        return row?.window != nil && moved.x * way > 0 && abs(moved.x) > abs(moved.y) * 1.3
    }

    // Beside the bubble's own taps and holds, never beside the list's scroll or the swipe back.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        !(other is UIPanGestureRecognizer)
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer && !(other is UIScreenEdgePanGestureRecognizer)
    }

    @objc private func moved() {
        switch state {
        case .began:
            letGo()
            slide()
        case .changed: slide()
        case .ended: end(true)
        case .cancelled, .failed: end(false)
        default: break
        }
    }

    /// Whether the finger is far enough to reply: a tap is felt each time it gets there.
    private var isFar = false

    private func slide() {
        let distance = max(0, translation(in: view).x * way)
        let far = distance >= ReplySlideRow.commit
        if far, !isFar { Haptics.impact(.light) }
        isFar = far
        row?.onMove?(way * distance, bubble)
    }

    private func end(_ picked: Bool) {
        let distance = max(0, translation(in: view).x * way)
        // a quick flick counts from a little less
        let flicked = distance >= 30 && velocity(in: view).x * way > 400
        row?.onRelease?(picked ? way * distance : nil, picked && (distance >= ReplySlideRow.commit || flicked))
        row = nil
        isFar = false
    }

    /// What the finger came down on lets go of it: a link's card would take the slide for a tap when it lifts.
    private func letGo() {
        var current = view?.window?.hitTest(start, with: nil)
        while let found = current {
            for recognizer in found.gestureRecognizers ?? [] where !(recognizer is UIPanGestureRecognizer) && recognizer.isEnabled {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
            current = found.superview
        }
    }
}

// MARK: - Reply mode

/// The chat's top right while a reply is being written: ends it.
struct ReplyCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Image(systemName: "xmark").fontWeight(.semibold).foregroundColor(.primary)
        }
        .accessibilityLabel(Text("Cancel"))
    }
}

private struct ReplyModeModifier<Message: Equatable, Row: View>: ViewModifier {
    let message: Message?
    let id: (Message) -> String
    let date: (Message) -> Date
    let inset: CGFloat
    let raise: CGFloat
    let onClose: () -> Void
    @ViewBuilder let row: (Message) -> Row

    /// What's shown: it fades by itself, so nothing the list does at the same moment (a sent bubble coming in) fades with it.
    @State private var shown: Message?

    func body(content: Content) -> some View {
        content
            .blur(radius: shown == nil ? 0 : 14)
            .accessibilityHidden(shown != nil)
            .overlay {
                if let shown {
                    ReplyFocus(id: id(shown), date: date(shown), inset: inset, raise: raise, onClose: onClose) { row(shown) }
                        .id(id(shown))
                        // it's there at once, in the message's place; only the dimming comes in slowly
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                }
            }
            .onAppear { shown = message }
            .onChange(of: message) { new in
                withAnimation(.easeOut(duration: new == nil ? 0.2 : 0.25)) { shown = new }
            }
    }
}

/// The message over the blurred chat: it comes down (or up) from its own place to right above the composer.
private struct ReplyFocus<Row: View>: View {
    let id: String
    let date: Date
    let inset: CGFloat
    let raise: CGFloat
    let onClose: () -> Void
    @ViewBuilder let row: () -> Row

    /// How far it still is from its place; nil until it's known where it came from.
    @State private var away: CGSize?
    @State private var rowHeight: CGFloat = 0

    private var bottomGap: CGFloat { 6 + raise }
    private static var dateHeight: CGFloat { 34 }

    var body: some View {
        GeometryReader { area in
            let room = max(60, area.size.height - Self.dateHeight - bottomGap)
            // a very long message shows its beginning
            let isCut = rowHeight > room
            ZStack(alignment: .bottom) {
                Color(.systemBackground).opacity(away == .zero ? 0.65 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onClose)
                    .gesture(DragGesture(minimumDistance: 20).onEnded { value in
                        guard value.translation.height > 30 else { return }
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    })
                VStack(spacing: 0) {
                    dateLine
                        .frame(height: Self.dateHeight)
                        .opacity(away == .zero ? 1 : 0)
                    row()
                        .environment(\.isReplyCopy, true)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(GeometryReader { size in
                            Color.clear
                                .onAppear { rowHeight = size.size.height }
                                .onChange(of: size.size.height) { rowHeight = $0 }
                        })
                        .frame(height: isCut ? room : nil, alignment: .top)
                        .mask {
                            if isCut {
                                LinearGradient(stops: [.init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                                               startPoint: .top, endPoint: .bottom)
                            } else {
                                // nothing is cut off, shadows and what sits on the bubble's edge included
                                Rectangle().padding(-60)
                            }
                        }
                        .offset(away ?? .zero)
                        .opacity(away == nil ? 0 : 1)
                }
                .padding(.horizontal, inset)
                .padding(.bottom, bottomGap)
                .animation(.easeOut(duration: 0.2), value: raise)
                .allowsHitTesting(false)
            }
            .frame(width: area.size.width, height: area.size.height, alignment: .bottom)
            .onAppear {
                let place = area.frame(in: .global).maxY - bottomGap
                let up = ReplySlideRow.frame(of: id).map { $0.maxY - place } ?? 60
                away = UIAccessibility.isReduceMotionEnabled ? .zero : CGSize(width: ReplySlideRow.slid(id), height: up)
                DispatchQueue.main.async {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.84)) { away = .zero }
                }
            }
        }
        .accessibilityAction(.escape, onClose)
    }

    private var dateLine: some View {
        (Text(verbatim: MessageDaySeparatorFormatter.label(for: date)).fontWeight(.semibold)
            + Text(verbatim: " " + date.formatted(.dateTime.hour().minute().locale(AppLocalization.locale))))
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)
    }
}
