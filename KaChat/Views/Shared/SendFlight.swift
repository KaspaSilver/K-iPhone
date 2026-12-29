import SwiftUI
import UIKit

// A message being sent (owner, 2026-12-04: "smooth and flows in", as iMessage): its bubble lifts out of the text field
// where it was typed and flies to its place, and the chat moves up with it on a spring. One piece for every chat: a row
// says which message it is (`sentFlight`), its bubble carries the flight (`messageActions`, or `flies()` without one),
// and the chat's list hands over the scroll (`SendFlight.shared.land`).
// One that comes in (owner, the same day) grows out of its corner while the chat rises to it: the screen's `ChatArrivals`
// says which rows just came, and its scroll goes through `SendFlight.shared.arrive`.

/// Which messages came in while a chat was open and in front. One for each chat screen, shown every list it draws.
@MainActor
final class ChatArrivals {
    private var known: Set<String> = []
    private var fresh: [String: Date] = [:]
    private var openedAt: Date?

    /// The end of the list, oldest first, as it's drawn. More than three at once is catching up, not someone writing.
    func see(_ tail: [(id: String, isIncoming: Bool)]) {
        guard !tail.isEmpty else { return }
        defer { known = Set(tail.map(\.id)) }
        guard let openedAt else {
            self.openedAt = Date()
            return
        }
        // what the chat's opening brings in is there, not arriving
        guard Date().timeIntervalSince(openedAt) > 1.2, let first = tail.firstIndex(where: { known.contains($0.id) }) else { return }
        let new = tail[first...].filter { !known.contains($0.id) && fresh[$0.id] == nil }
        guard !new.isEmpty else { return }
        fresh = fresh.filter { Date().timeIntervalSince($0.value) < 30 }
        guard new.count <= 3, UIApplication.shared.applicationState == .active, !UIAccessibility.isReduceMotionEnabled else { return }
        for item in new where item.isIncoming { fresh[item.id] = Date() }
    }

    fileprivate func isArriving(_ id: String) -> Bool { fresh[id].map { Date().timeIntervalSince($0) < 1 } ?? false }

    /// One of them came just now: the list goes to it with `SendFlight.shared.arrive`.
    var hasNew: Bool { fresh.values.contains { Date().timeIntervalSince($0) < 0.6 } }
}

private struct ArrivingEnvironment: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    /// The row's bubble is still small, about to grow.
    var isArriving: Bool {
        get { self[ArrivingEnvironment.self] }
        set { self[ArrivingEnvironment.self] = newValue }
    }
}

private struct ArrivingRowModifier: ViewModifier {
    let id: String
    let arrivals: ChatArrivals
    @State private var isIn = false
    @State private var isShown = false

    func body(content: Content) -> some View {
        let arrives = arrivals.isArriving(id)
        content
            .environment(\.isArriving, arrives && !isIn)
            .opacity(arrives && !isShown ? 0 : 1)
            .onAppear {
                guard arrives else {
                    isIn = true
                    isShown = true
                    return
                }
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.2)) { isShown = true }
                    // once it's out from behind the composer
                    withAnimation(.spring(response: 0.46, dampingFraction: 0.62).delay(0.07)) { isIn = true }
                }
            }
    }
}

/// The message a row shows, for its bubble's flight. Nil: not one of yours.
struct SentFlightKey: Equatable {
    /// Its own time, in milliseconds: kept when its provisional id becomes the real one.
    let time: Int64
    /// Just put there by a send on this phone, and not on chain yet.
    let isNew: Bool
    /// The rest of its row (name, time, picture), which comes in after it.
    let row: SentRow

    static func == (a: SentFlightKey, b: SentFlightKey) -> Bool { a.time == b.time && a.isNew == b.isNew && a.row === b.row }
}

final class SentRow {
    var onBegin: (() -> Void)?
}

private struct SentFlightEnvironment: EnvironmentKey {
    static let defaultValue: SentFlightKey? = nil
}

extension EnvironmentValues {
    var sentFlight: SentFlightKey? {
        get { self[SentFlightEnvironment.self] }
        set { self[SentFlightEnvironment.self] = newValue }
    }
}

extension View {
    /// On a chat's row: what its bubble needs to fly in when it's sent, or grow when it comes in.
    func sentFlight(id: String, time: Int64, isOutgoing: Bool, arrivals: ChatArrivals) -> some View {
        modifier(SentRowModifier(time: time, isNew: id.hasPrefix("pending_"), isOutgoing: isOutgoing))
            .modifier(ArrivingRowModifier(id: id, arrivals: arrivals))
    }

    /// On a bubble with no `messageActions`, which brings this itself.
    func flies() -> some View { modifier(SentFlightModifier()) }
}

private struct SentRowModifier: ViewModifier {
    let time: Int64
    let isNew: Bool
    let isOutgoing: Bool
    @State private var row = SentRow()
    @State private var hasBegun = false
    @State private var isIn = false
    /// Out of sight until its bubble leaves the text field.
    static let aside: CGFloat = 3_000

    func body(content: Content) -> some View {
        let key = isOutgoing ? SentFlightKey(time: time, isNew: isNew, row: row) : nil
        let waits = !hasBegun && key.map { SendFlight.shared.isWaiting($0) } == true
        content
            .environment(\.sentFlight, key)
            .offset(x: waits ? Self.aside : 0)
            .opacity(hasBegun && !isIn ? 0 : 1)
            .onAppear {
                guard waits else { return }
                row.onBegin = {
                    hasBegun = true
                    DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.28).delay(0.2)) { isIn = true } }
                }
            }
    }
}

struct SentFlightModifier: ViewModifier {
    @Environment(\.sentFlight) private var key
    @Environment(\.isArriving) private var isArriving
    @State private var isDone = false
    /// Out of sight, but drawn: the flying copy is taken from it.
    private static let aside: CGFloat = 3_000

    func body(content: Content) -> some View {
        let key = key
        let waits = !isDone && key.map { SendFlight.shared.isWaiting($0) || SendFlight.shared.isInAir($0.time) } == true
        content
            .scaleEffect(isArriving ? 0.35 : 1, anchor: .bottomLeading)
            .offset(x: waits ? Self.aside : 0)
            .background {
                if waits, let key { SentFlightProbe(key: key, aside: Self.aside) { isDone = true } }
            }
    }
}

/// Where the bubble goes; taking no touches.
private struct SentFlightProbe: UIViewRepresentable {
    let key: SentFlightKey
    let aside: CGFloat
    let onDone: () -> Void

    func makeUIView(context: Context) -> ProbeView { ProbeView(key: key, aside: aside, onDone: onDone) }
    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        let key: SentFlightKey
        let aside: CGFloat
        let onDone: () -> Void

        init(key: SentFlightKey, aside: CGFloat, onDone: @escaping () -> Void) {
            self.key = key
            self.aside = aside
            self.onDone = onDone
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                SendFlight.shared.list = scroller
                SendFlight.shared.arrived(self)
            }
        }

        var scroller: UIScrollView? {
            var view = superview
            while let current = view {
                if let scroll = current as? UIScrollView, scroll.isScrollEnabled { return scroll }
                view = current.superview
            }
            return nil
        }
    }
}

@MainActor
final class SendFlight {
    static let shared = SendFlight()

    /// The text field the moment it emptied: its text's place in the window.
    private struct Field {
        let frame: CGRect
        let at: Date
        /// What was typed, left where it was until its bubble takes over.
        let text: UIView?
    }

    private var field: Field?
    private var expectedAt = Date.distantPast
    private var flown: [Int64: Date] = [:]
    /// What shows each bubble's row once its copy has landed.
    private var inAir: [Int64: [() -> Void]] = [:]
    private weak var probe: SentFlightProbe.ProbeView?
    private var flights: [Flight] = []

    private init() {}

    /// A bubble just sent that hasn't flown: it stays out of sight until it does.
    func isWaiting(_ key: SentFlightKey) -> Bool {
        guard key.isNew, flown[key.time] == nil, !UIAccessibility.isReduceMotionEnabled else { return false }
        return abs(Date().timeIntervalSince1970 * 1000 - Double(key.time)) < 1_500
    }

    /// Its copy is on the way: the row stays out of sight even when its id becomes the real one meanwhile, or the row is
    /// made again for it.
    func isInAir(_ time: Int64) -> Bool { inAir[time] != nil }

    /// Its row was made again under its real id: nothing new to scroll for.
    func hasJustFlown(_ time: Int64) -> Bool { flown[time].map { Date().timeIntervalSince($0) < 30 } ?? false }

    private var restsAt = Date.distantPast

    private func isMoving(for seconds: Double) { restsAt = max(restsAt, Date().addingTimeInterval(seconds)) }

    var isResting: Bool { restsAt.timeIntervalSinceNow <= 0 }

    /// Once nothing is on its way in the chat, at once when nothing is. Work nobody waits for (badges, saving, the push
    /// service's lists) starts after it: on a phone with many chats it took frames out of the middle of a flight.
    func rest() async {
        while true {
            let left = restsAt.timeIntervalSinceNow
            guard left > 0 else { return }
            do { try await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) } catch { return }
        }
    }

    /// Right before a chat's composer empties for a message on its way (not an edit, or another chat's draft).
    func expect() {
        expectedAt = Date()
        isMoving(for: 0.8)
    }

    /// The composer's text went, with its last look still on screen.
    func fieldEmptied(_ view: UIView) {
        guard Date().timeIntervalSince(expectedAt) < 0.5, let window = view.window else { return }
        expectedAt = .distantPast
        dropField()
        let frame = view.convert(view.bounds, to: nil)
        var text: UIView?
        if !UIAccessibility.isReduceMotionEnabled, let copy = view.snapshotView(afterScreenUpdates: false) {
            copy.frame = frame
            copy.isUserInteractionEnabled = false
            window.addSubview(copy)
            text = copy
        }
        let field = Field(frame: frame, at: Date(), text: text)
        self.field = field
        // no bubble came for it (nothing was sent)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            if self?.field?.at == field.at { self?.dropField() }
        }
    }

    private func dropField() {
        if let text = field?.text {
            UIView.animate(withDuration: 0.1, animations: { text.alpha = 0 }, completion: { _ in text.removeFromSuperview() })
        }
        field = nil
    }

    fileprivate func arrived(_ view: SentFlightProbe.ProbeView) {
        // its row again, while its copy flies to it
        if inAir[view.key.time] != nil {
            inAir[view.key.time]?.append(view.onDone)
            flights.first { $0.time == view.key.time }?.probe = view
            return
        }
        // A second bubble of the same message (text and its link card): the first flies, and this one shows when it lands,
        // never left hidden (audit 2026-12-05 L13).
        if let current = probe, current !== view, current.key.time == view.key.time, current.window != nil, flown[view.key.time] == nil {
            extras[view.key.time, default: []].append(view.onDone)
            return
        }
        probe = view
        // never left out of sight, whatever happens to its flight
        let key = view.key, onDone = view.onDone
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.flown[key.time] == nil else { return }
            self.flown[key.time] = Date()
            key.row.onBegin?()
            onDone()
            self.extras.removeValue(forKey: key.time)?.forEach { $0() }
        }
    }

    /// Other bubbles of a message whose first one flies.
    private var extras: [Int64: [() -> Void]] = [:]

    /// Your own message is the newest now: its bubble flies in and the list goes with it. `otherwise` is the list's own
    /// scroll to the bottom, for a message with nothing to fly.
    func land(otherwise: @escaping () -> Void) {
        guard !UIAccessibility.isReduceMotionEnabled else { return otherwise() }
        isMoving(for: 0.7)
        if let list, list.window != nil {
            // sent from something over the chat (Send Kaspa, a photo's quality): nothing flies across it
            guard !isCovered(list) else {
                dropField()
                return otherwise()
            }
            if !list.isTracking { hold(list) }
        }
        attempt(left: 17, otherwise: otherwise)
    }

    /// Someone's message came in at the end of the list, which rises to it. `otherwise` is the list's own scroll there.
    func arrive(otherwise: @escaping () -> Void) {
        guard !UIAccessibility.isReduceMotionEnabled, let list, list.window != nil, !list.isTracking, !isCovered(list) else { return otherwise() }
        // held already: it sets off with what holds it
        if let ride, ride.scroller === list, ride.began == nil { return }
        isMoving(for: 0.6)
        hold(list)
        let held = ride
        // a frame later the row is laid out
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            guard let self, let held, self.ride === held, held.began == nil else { return }
            self.push(with: held)
            held.began = CACurrentMediaTime()
        }
    }

    /// Bubbles still in the air go up with the list, by what the new row added.
    private func push(with ride: Ride) {
        for flight in flights { flight.pushedFrom = flight.box.transform.ty }
    }

    /// The chat on screen, from the last bubble that came into it.
    weak var list: UIScrollView?

    private func attempt(left: Int, otherwise: @escaping () -> Void) {
        // the row is there as soon as this redraw is done, or a frame later
        DispatchQueue.main.asyncAfter(deadline: .now() + (left == 17 ? 0.003 : 1.0 / 60)) { [weak self] in
            guard let self else { return }
            if let probe = self.probe, self.flown[probe.key.time] == nil, probe.window != nil, probe.bounds.width > 1, self.fly(probe) { return }
            if left > 0 {
                // a list that ends above the composer makes its new row only once it comes into view: it sets off first
                if left < 16, let ride = self.ride, ride.began == nil { ride.began = CACurrentMediaTime() }
                self.attempt(left: left - 1, otherwise: otherwise)
            } else {
                self.stopRide()
                self.dropField()
                otherwise()
            }
        }
    }

    // MARK: The flight

    @MainActor private final class Flight {
        let box: UIView
        /// Where it was to come to rest when it left, and how far that has moved since: later messages push it up, the composer
        /// gets smaller as it's emptied, and a list's length is a guess until its new row has been measured.
        var pushedFrom: CGFloat = 0
        var pushedTo: CGFloat = 0
        let rest: CGFloat
        let time: Int64
        /// With no text field to come from.
        let rises: Bool
        /// In its row, which may be made again under its real id meanwhile.
        weak var probe: SentFlightProbe.ProbeView?
        init(box: UIView, rest: CGFloat, rises: Bool, probe: SentFlightProbe.ProbeView) {
            self.rises = rises
            self.box = box
            self.rest = rest
            self.probe = probe
            time = probe.key.time
        }
    }

    /// The list on its way to its end, a frame at a time: its rows are made as they come in, as with any scroll.
    @MainActor private final class Ride {
        weak var scroller: UIScrollView?
        /// Where the list was, and how long, before the message came.
        let from: CGFloat
        /// Nil: held still until the bubble is ready.
        var began: CFTimeInterval?
        var link: CADisplayLink?
        var isLetGo = false
        var isPlacing = false
        var watch: NSKeyValueObservation?
        init(scroller: UIScrollView) {
            self.scroller = scroller
            from = scroller.contentOffset.y
        }

        /// What's left of the way, 1 to 0.
        func left(at time: CFTimeInterval) -> CGFloat {
            guard let began else { return 1 }
            let damping = 0.9, speed = 2 * Double.pi / 0.42, t = max(0, time - began)
            let turn = speed * (1 - damping * damping).squareRoot()
            return CGFloat(exp(-damping * speed * t) * (cos(turn * t) + damping * speed / turn * sin(turn * t)))
        }
    }

    private var ride: Ride?

    /// The list stays where it is while the new row is laid out: with the newest message in view, SwiftUI takes it
    /// straight to its new end.
    private func hold(_ scroller: UIScrollView) {
        stopRide()
        let ride = Ride(scroller: scroller)
        self.ride = ride
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        ride.link = link
        // in this very frame too: put back as soon as it's moved
        ride.watch = scroller.observe(\.contentOffset, options: []) { [weak self, weak ride] _, _ in
            MainActor.assumeIsolated {
                guard let self, let ride, self.ride === ride, ride.began == nil, !ride.isPlacing else { return }
                self.place(ride, left: 1)
            }
        }
    }

    private func stopRide() {
        ride?.link?.invalidate()
        ride?.watch?.invalidate()
        ride = nil
    }

    private func place(_ ride: Ride, left: CGFloat) {
        guard let scroller = ride.scroller else { return }
        // a finger has it: theirs from here
        if scroller.isTracking { ride.isLetGo = true }
        guard !ride.isLetGo else { return }
        let end = bottom(of: scroller)
        let next = end + (ride.from - end) * left
        if abs(scroller.contentOffset.y - next) > 0.1 {
            ride.isPlacing = true
            scroller.setContentOffset(CGPoint(x: scroller.contentOffset.x, y: next), animated: false)
            ride.isPlacing = false
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let ride, ride.link === link, let scroller = ride.scroller, scroller.window != nil else {
            link.invalidate()
            return
        }
        let left = ride.left(at: link.targetTimestamp)
        place(ride, left: left)
        guard let began = ride.began else { return }
        // the bubbles in the air stay on their rows when the list is scrolled away under them
        let strayed = ride.isLetGo ? bottom(of: scroller) - scroller.contentOffset.y : 0
        for flight in flights {
            if let probe = flight.probe, probe.window != nil, probe.bounds.width > 1 {
                let now = probe.convert(probe.bounds, to: nil).minY - (bottom(of: scroller) - scroller.contentOffset.y) - flight.rest
                // it starts from its own place, not from the text field's: there at once when that was still a guess
                if flight.rises, link.targetTimestamp - began < 0.1 { flight.pushedFrom += now - flight.pushedTo }
                flight.pushedTo = now
            }
            flight.box.transform = CGAffineTransform(translationX: 0, y: flight.pushedTo + (flight.pushedFrom - flight.pushedTo) * left + strayed)
        }
        if link.targetTimestamp - began > 0.75 { stopRide() }
    }

    private static func spring(_ path: String, response: Double, damping: Double) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: path)
        spring.mass = 1
        spring.stiffness = pow(2 * .pi / response, 2)
        spring.damping = 4 * .pi * damping / response
        spring.duration = spring.settlingDuration
        return spring
    }

    private func fly(_ probe: SentFlightProbe.ProbeView) -> Bool {
        guard let window = probe.window, let scroller = probe.scroller, !scroller.isTracking, !isCovered(scroller),
              let copy = copy(of: probe, in: scroller) else { return false }
        flown[probe.key.time] = Date()
        flown = flown.filter { Date().timeIntervalSince($0.value) < 60 }

        // the list goes to its end on a spring; the bubble to where its row will be then
        if ride?.scroller !== scroller { hold(scroller) }
        guard let ride else { return false }
        let isOff = ride.began != nil
        if !isOff { place(ride, left: 1) }
        let moved = bottom(of: scroller) - scroller.contentOffset.y
        push(with: ride)
        if !isOff { ride.began = CACurrentMediaTime() }
        // its row is still aside
        let final = probe.convert(probe.bounds, to: nil).offsetBy(dx: probe.key.row.onBegin == nil ? 0 : -SentRowModifier.aside, dy: -moved)
        probe.key.row.onBegin?()
        let fromField = takeField(in: window)
        let box = UIView(frame: window.bounds)
        box.isUserInteractionEnabled = false
        box.accessibilityElementsHidden = true
        let bubble = UIImageView(image: copy)
        bubble.frame = final
        window.addSubview(box)

        if let fromField {
            // As iMessage (owner, 2026-12-05, from a recording of it): the text field turns into the bubble the moment Send is
            // tapped, as wide as the field; it narrows toward its side, then rises to its place. Its text starts right on the
            // text that was typed: the bubble's own margins are the field's.
            let across = fromField.frame.minX - 12 - final.minX, up = fromField.frame.maxY + 8 - final.maxY
            fromField.text?.removeFromSuperview()
            let wide = max(final.width, fromField.frame.maxX + 12 - (final.minX + across))
            let fill = UIView(frame: final)
            fill.backgroundColor = UIColor(OutgoingBubble.color)
            fill.layer.cornerRadius = min(16, final.height / 2)
            fill.layer.cornerCurve = .circular
            box.addSubview(fill)
            let narrow = Self.spring("bounds.size.width", response: 0.22, damping: 1)
            narrow.fromValue = wide
            narrow.toValue = final.width
            fill.layer.add(narrow, forKey: "narrow")
            animate(fill, "position.x", by: final.minX + across + wide / 2 - final.midX, response: 0.22, damping: 1)
            animate(bubble, "position.x", by: across, response: 0.22, damping: 1)
            // a short hop lands with a little give, a long way up without passing its place
            for view in [fill, bubble] {
                animate(view, "position.y", by: up, response: 0.44, damping: min(0.92, 0.76 + abs(up) / 1_800), after: 0.06)
            }
        } else {
            animate(bubble, "position.y", by: 56, response: 0.46, damping: 0.76)
            let grow = Self.spring("transform.scale", response: 0.42, damping: 0.74)
            grow.fromValue = 0.72
            grow.toValue = 1
            bubble.layer.add(grow, forKey: "grow")
            // a frame or two late, once its row has been measured and it starts from the right place
            fade(bubble, from: 0, to: 1, over: 0.16, after: 0.035)
        }
        box.addSubview(bubble)

        let flight = Flight(box: box, rest: final.minY, rises: fromField == nil, probe: probe)
        flights.append(flight)

        let onDone = probe.onDone
        let time = probe.key.time
        inAir[time] = [onDone] + (extras.removeValue(forKey: time) ?? [])
        DispatchQueue.main.asyncAfter(deadline: .now() + (fromField == nil ? 0.66 : 0.72)) { [weak self] in
            self?.inAir.removeValue(forKey: time)?.forEach { $0() }
            // the row is drawn again before its copy goes
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                flight.box.removeFromSuperview()
                self?.flights.removeAll { $0 === flight }
            }
        }
        return true
    }

    private func animate(_ view: UIView, _ path: String, by distance: CGFloat, response: Double, damping: Double, after delay: Double = 0) {
        let spring = Self.spring(path, response: response, damping: damping)
        if delay > 0 {
            spring.beginTime = CACurrentMediaTime() + delay
            spring.fillMode = .backwards
        }
        spring.isAdditive = true
        spring.fromValue = distance
        spring.toValue = 0
        view.layer.add(spring, forKey: path)
    }

    private func fade(_ view: UIView, from alpha: Double, to end: Double, over duration: Double, after delay: Double = 0) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = alpha
        fade.toValue = end
        fade.duration = duration
        fade.beginTime = delay > 0 ? CACurrentMediaTime() + delay : 0
        fade.fillMode = .backwards
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        view.layer.add(fade, forKey: "fade")
    }

    private func isCovered(_ scroller: UIScrollView) -> Bool {
        guard let window = scroller.window else { return true }
        let shown = scroller.convert(scroller.bounds.inset(by: scroller.adjustedContentInset), to: nil)
        guard let top = window.hitTest(CGPoint(x: shown.midX, y: shown.midY), with: nil) else { return false }
        return !top.isDescendant(of: scroller) && !scroller.isDescendant(of: top)
    }

    private func bottom(of scroller: UIScrollView) -> CGFloat {
        max(-scroller.adjustedContentInset.top, scroller.contentSize.height - scroller.bounds.height + scroller.adjustedContentInset.bottom)
    }

    /// Where the text was typed, if this message came from a text field just now.
    private func takeField(in window: UIWindow) -> Field? {
        guard let field, Date().timeIntervalSince(field.at) < 1, window.bounds.intersects(field.frame) else {
            dropField()
            return nil
        }
        self.field = nil
        return field
    }

    /// The bubble as it's drawn, without what's around it.
    private func copy(of probe: SentFlightProbe.ProbeView, in scroller: UIScrollView) -> UIImage? {
        var content: UIView = probe
        while let above = content.superview, above !== scroller { content = above }
        guard content !== probe else { return nil }
        let place = probe.convert(probe.bounds, to: content).offsetBy(dx: probe.aside, dy: 0)
        guard place.width > 1, place.height > 1, place.height < 2_400 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = probe.window?.screen.scale ?? 3
        format.opaque = false
        return UIGraphicsImageRenderer(size: place.size, format: format).image { context in
            context.cgContext.translateBy(x: -place.minX, y: -place.minY)
            Self.draw(content.layer, only: place, in: context.cgContext)
        }
    }

    /// The layers in `place` and no others: the whole chat hangs off one layer, and drawing all of it for one bubble held the
    /// flight up.
    private static func draw(_ layer: CALayer, only place: CGRect, in context: CGContext) {
        let isPlain = type(of: layer) == CALayer.self && layer.contents == nil && layer.backgroundColor == nil && layer.mask == nil
            && layer.cornerRadius == 0 && layer.borderWidth == 0 && layer.shadowOpacity == 0 && layer.opacity == 1 && !layer.masksToBounds
        guard isPlain, !place.contains(layer.bounds), let inner = layer.sublayers, !inner.isEmpty else {
            layer.render(in: context)
            return
        }
        for sub in inner where !sub.isHidden && sub.opacity > 0 && sub.frame.intersects(place) {
            guard CATransform3DIsIdentity(sub.transform) else {
                // drawn by what holds it, with its transform
                layer.render(in: context)
                return
            }
            let dx = sub.frame.minX - sub.bounds.minX, dy = sub.frame.minY - sub.bounds.minY
            context.saveGState()
            context.translateBy(x: dx, y: dy)
            draw(sub, only: place.offsetBy(dx: -dx, dy: -dy), in: context)
            context.restoreGState()
        }
    }
}

#if DEBUG
/// Debug builds launched with `KACHAT_FAKE_SENDS=1`: a text sent in any chat shows as sent and nothing leaves the phone, to
/// look at the send animation.
enum FakeSends {
    static let isOn = ProcessInfo.processInfo.environment["KACHAT_FAKE_SENDS"] == "1"
    /// `KACHAT_FAKE_SENDS=2`: everything a send does but its last step, so the phone is as busy as with a real one. No transaction at
    /// all leaves the phone. What it shows as sent stays in the simulator's chats.
    static let stopsAtSubmit = ProcessInfo.processInfo.environment["KACHAT_FAKE_SENDS"] == "2"

    /// And a made-up answer comes in two seconds later, to look at that one's.
    static func answer(_ add: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { add() } }
    }
}
#endif
