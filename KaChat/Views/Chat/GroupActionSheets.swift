import SwiftUI

// Creating a group and adding members (owner, 2026-11-24): once confirmed, a progress half sheet
// that shows every transaction as it goes out
// (setting up, inviting each person, the recovery copy, the photo), so a slow network reads as
// "working", not "broken". The steps come from `GroupChatService`'s `GroupActionReport`.

/// The steps of one group action and how far each has got.
@MainActor
final class GroupActionProgress: ObservableObject, Identifiable {
    enum State: Equatable {
        case waiting
        case working
        case done
        case failed(String)
    }

    struct Step: Identifiable {
        let id: String
        let title: String
        var detail: String?
        var state: State = .waiting
    }

    let id = UUID()
    let headline: String
    @Published private(set) var steps: [Step]
    @Published private(set) var isFinished = false

    init(headline: String, steps: [Step]) {
        self.headline = headline
        self.steps = steps
    }

    var failedCount: Int { steps.filter { if case .failed = $0.state { return true } else { return false } }.count }
    /// Whether sending again could help: not when every failure is a quantum-safe group refusing someone without a key,
    /// which only their updating K changes (live test 2026-12-19: the sheet said to resend).
    var resendCanHelp: Bool {
        let template = AppLocalization.string("%@ can't join this quantum-safe group until they update K.")
        let part = template.components(separatedBy: "%@").max(by: { $0.count < $1.count })?.trimmingCharacters(in: .whitespaces) ?? ""
        return steps.contains { step in
            guard case .failed(let message) = step.state else { return false }
            return part.isEmpty || !message.contains(part)
        }
    }
    /// False only for a creation whose setup step didn't finish: there's no group to resend from.
    @MainActor var groupExists: Bool {
        guard let setUp = steps.first(where: { $0.id == GroupChatService.GroupActionStep.setUp }) else { return true }
        return setUp.state == .done
    }
    var settledCount: Int { steps.filter { $0.state != .waiting && $0.state != .working }.count }

    func set(_ id: String, _ state: State, detail: String? = nil) {
        guard let index = steps.firstIndex(where: { $0.id.lowercased() == id.lowercased() }) else { return }
        steps[index].state = state
        if let detail { steps[index].detail = detail }
    }

    func setDetail(_ id: String, _ detail: String?) {
        guard let index = steps.firstIndex(where: { $0.id.lowercased() == id.lowercased() }) else { return }
        steps[index].detail = detail
    }

    /// A step's news from `GroupChatService` (its key is the step's id).
    func apply(_ key: String, _ phase: GroupChatService.GroupActionPhase) {
        switch phase {
        case .started: set(key, .working)
        case .finished: set(key, .done)
        case .failed(let error): set(key, .failed(UserFacingError.message(for: error)))
        }
    }

    /// Anything still waiting or working when the action ends failed with it.
    func finish(failing message: String? = nil) {
        for index in steps.indices where steps[index].state == .waiting || steps[index].state == .working {
            steps[index].state = .failed(message ?? AppLocalization.string("Not sent"))
        }
        isFinished = true
    }
}

/// The steps of a group action as they happen, with Done once it's over. It can't be swiped
/// away while it works.
struct GroupActionProgressSheet: View {
    @ObservedObject var progress: GroupActionProgress
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: progress.headline)
                    .font(.title3.weight(.bold))
                ProgressView(value: Double(progress.settledCount), total: Double(max(progress.steps.count, 1)))
                    .tint(progress.failedCount > 0 ? .orange : .accentColor)
                    .animation(.easeInOut(duration: 0.25), value: progress.settledCount)
                Text(verbatim: String(format: AppLocalization.string("%lld of %lld"), progress.settledCount, progress.steps.count))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .padding(.top, 22)

            VStack(spacing: 0) {
                ForEach(progress.steps) { step in
                    row(step)
                    if step.id != progress.steps.last?.id { Divider().padding(.leading, 44) }
                }
            }
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemGroupedBackground)))

            footer
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .background(Color(.systemGroupedBackground))
        .interactiveDismissDisabled(!progress.isFinished)
        .fittedSheetDetent(estimate: 420)
    }

    private func row(_ step: GroupActionProgress.Step) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                switch step.state {
                case .waiting:
                    Image(systemName: "circle").foregroundColor(.secondary.opacity(0.5))
                case .working:
                    ProgressView().controlSize(.small)
                case .done:
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                case .failed:
                    Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                }
            }
            .font(.title3)
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: step.title)
                    .font(.subheadline.weight(step.state == .working ? .semibold : .regular))
                    .foregroundColor(step.state == .waiting ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if case .failed(let message) = step.state {
                    Text(verbatim: message)
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let detail = step.detail, step.state == .working {
                    Text(verbatim: detail)
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var footer: some View {
        if progress.isFinished {
            // only when the group exists: a creation whose setup failed has no Group Info (audit 2026-12-10-4 L5)
            if progress.failedCount > 0, progress.groupExists, progress.resendCanHelp {
                Text("Some steps didn't go through. You can send them again from Group Info > Resend invites to all.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                Haptics.impact(.light)
                onDone()
            } label: {
                Text("Done")
                    .font(.headline)
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Capsule().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
        } else {
            Text("Each step is a transaction on Kaspa and can take a few seconds. Keep K open until it's done.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A membership line as the thread shows it: the stored English line ("<address> joined the group")
/// in the reader's language, with each address as that person's current name.
enum GroupSystemLine {
    private static let addressPattern = try? NSRegularExpression(pattern: "kaspa(?:test)?:[a-z0-9]{40,90}", options: [])
    private static let kinds: [(suffix: String, key: String)] = [
        (" joined the group", "%@ joined the group"),
        (" declined the invite", "%@ declined the invite"),
        (" was invited to the group chat", "%@ was invited to the group chat"),
        (" was removed from the group chat", "%@ was removed from the group chat"),
        (" changed the group photo", "%@ changed the group photo"),
        (" removed the group photo", "%@ removed the group photo"),
    ]

    /// Where a group's messages start being quantum-safe, stored whole (the 1:1 chats' line).
    static let quantumSafeLine = "Messages from here on are quantum-safe"

    /// The admin took you out (audit 2026-12-28 M10), stored whole.
    static let removedLine = "You were removed from the group chat"

    /// Your own changes, stored whole ("You changed the group photo").
    private static let ownLines: Set<String> = ["You changed the group photo", "You removed the group photo", quantumSafeLine, removedLine]
    private static let ownRenamePrefix = "You changed the group name to \""
    private static let renameInfix = " changed the group name to \""

    @MainActor
    static func display(_ stored: String, name: (String) -> String) -> String {
        if ownLines.contains(stored) { return AppLocalization.string(stored) }
        // "You changed the group name to "<name>"" / "<who> changed the group name to "<name>""
        if stored.hasSuffix("\""), let infix = stored.range(of: renameInfix) {
            let newName = String(stored[infix.upperBound..<stored.index(before: stored.endIndex)])
            if stored.hasPrefix(ownRenamePrefix) {
                return String(format: AppLocalization.string("You changed the group name to \"%@\""), newName)
            }
            let who = String(stored[..<infix.lowerBound])
            return String(format: AppLocalization.string("%@ changed the group name to \"%@\""),
                          replacingAddresses(in: who, name: name), newName)
        }
        // "<who> joined the group" and the like: translated, with the name filled in
        for kind in kinds where stored.hasSuffix(kind.suffix) {
            let who = String(stored.dropLast(kind.suffix.count))
            return String(format: AppLocalization.string(kind.key), replacingAddresses(in: who, name: name))
        }
        return replacingAddresses(in: stored, name: name)
    }

    @MainActor
    private static func replacingAddresses(in text: String, name: (String) -> String) -> String {
        guard text.contains("kaspa"), let regex = addressPattern else { return text }
        let ns = text as NSString
        var out = text
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let address = ns.substring(with: match.range)
            if let range = Range(match.range, in: out) { out.replaceSubrange(range, with: name(address)) }
        }
        return out
    }
}
