import SwiftUI
import UIKit

// KasSigner multisig in Cold Storage (owner, 2026-12-03): a wallet that moves only when M of its N KasSigners
// sign. K holds the group's public keys, shows its addresses, builds a spend and collects the signatures one
// KasSigner, or one seed on it, at a time. Signers somewhere else copy and paste (`MultisigText`).

// MARK: - Its card on the Cold Storage list

struct MultisigWalletCard: View {
    let wallet: MultisigWallet
    let sompi: UInt64?
    let waiting: Int
    let onShowDescriptor: () -> Void
    let onToggleAlerts: () -> Void
    let removeMenu: PanelMenu
    let onRemove: () -> Void

    @State private var isRenaming = false
    @State private var draft = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        ZStack {
            NavigationLink { MultisigWalletView(walletId: wallet.id) } label: { EmptyView() }
                .opacity(0)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: SystemSymbol.name("person.2.badge.key.fill", else: "person.2.fill"))
                        .font(.subheadline)
                        .foregroundColor(.accentColor)
                    if isRenaming {
                        InlineRenameField(placeholder: wallet.label, draft: $draft, focused: $nameFocused) { finishRename() }
                    } else {
                        Text(verbatim: wallet.label)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    MultisigPolicyTag(group: wallet.group)
                    Spacer(minLength: 0)
                    ColdStorageRemoveButton(
                        menu: removeMenu, title: "Remove Multisig Wallet?",
                        note: "K stops watching it and drops any transaction waiting for signatures. The Kaspa stays with its cosigners. To add it again you need its descriptor, so copy that from Keys first.",
                        onRemove: onRemove
                    )
                }
                Text(verbatim: ManagedAddressCardAmount.kas(sompi))
                    .font(.title.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                if let sompi {
                    KaspaFiatText(sompi: sompi)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                if waiting > 0 {
                    Label("Waiting for Signatures", systemImage: "signature")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.orange)
                        .padding(.top, 2)
                }

                HStack(spacing: 0) {
                    AddressCardActionButton(title: "Keys", systemImage: SystemSymbol.name("key.horizontal", else: "key"), action: onShowDescriptor)
                    if isRenaming {
                        AddressCardActionButton(title: "Done", systemImage: "checkmark") { nameFocused = false }
                    } else {
                        AddressCardActionButton(title: "Rename", systemImage: "pencil") {
                            draft = wallet.label
                            isRenaming = true
                            DispatchQueue.main.async { nameFocused = true }
                        }
                    }
                    AddressCardActionButton(title: wallet.notifyOnReceive ? "Alerts On" : "Alerts Off",
                                            systemImage: wallet.notifyOnReceive ? "bell.fill" : "bell.slash", action: onToggleAlerts)
                }
                .padding(.top, 10)

                HStack(spacing: 4) {
                    Spacer()
                    Text("Tap to Open")
                    Image(systemName: "chevron.forward").font(.caption2.weight(.semibold))
                    Spacer()
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(.accentColor)
                .padding(.top, 8)
            }
            .padding(18)
        }
        .background(BalanceCardBackground())
        .onChange(of: nameFocused) { focused in if !focused { finishRename() } }
        .onDisappear { finishRename() }
    }

    private func finishRename() {
        guard isRenaming else { return }
        isRenaming = false
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        MultisigManager.shared.update(wallet.id) { $0.label = name }
    }
}

/// "2 of 3"
struct MultisigPolicyTag: View {
    let group: MultisigGroup

    var body: some View {
        Text(verbatim: group.title)
            .font(.caption.weight(.bold))
            .foregroundColor(.accentColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.accentColor.opacity(0.18)))
            .fixedSize()
    }
}

// MARK: - Shared pieces

/// "1 … 2 … 3 …": what to do, in order.
private struct MultisigSteps: View {
    let steps: [LocalizedStringKey]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 12) {
                    Text(verbatim: "\(index + 1)")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.black)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.accentColor))
                    Text(step)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 3)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(16)
        .background(glassBackground(cornerRadius: 18))
    }
}

private struct MultisigNote: View {
    let text: LocalizedStringKey
    var icon = "info.circle"
    var color: Color = .secondary

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: icon).foregroundColor(color)
        }
        .font(.footnote)
        .foregroundColor(.secondary)
    }
}

private struct MultisigButton: View {
    let title: LocalizedStringKey
    let icon: String
    var isProminent = false
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(isProminent ? .black : .accentColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Capsule().fill(Color.accentColor.opacity(isProminent ? 1 : 0.18)))
        }
        .buttonStyle(.plain)
    }
}

/// Copies a piece of multisig as text (`MultisigText`), to paste in any chat or note.
private struct MultisigCopyButton: View {
    let title: LocalizedStringKey
    let text: String
    var isProminent = false
    var onCopy: () -> Void = {}
    @State private var copied: String?

    var body: some View {
        MultisigButton(title: copied == text ? "Copied" : title, icon: copied == text ? "checkmark" : "doc.on.doc", isProminent: isProminent) {
            // half an hour to paste it: it shows every address to whatever reads the clipboard later
            UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.expirationDate: Date().addingTimeInterval(1_800)])
            Haptics.success()
            copied = text
            onCopy()
        }
    }
}

// MARK: - Creating or importing one

/// Sets up a multisig wallet, one path for each way it can be: all seeds on one KasSigner, several KasSigners
/// (other people's keys pasted from a chat), someone else making it, or one already made. All end on the same
/// check: its first address, read on the KasSigner before any Kaspa goes there.
struct MultisigSetupView: View {
    /// A descriptor scanned or pasted on the Cold Storage screen.
    var group: MultisigGroup? = nil
    let onAdded: (MultisigWallet) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MultisigManager.shared

    private enum Step: Int { case start, policy, device, join, have, keys, yours, check, done }
    private enum Route { case device, several, join, have }
    private enum Wanted { case key, wallet }
    private struct ReadKey { let kpub: String; let isPasted: Bool }

    @State private var step: Step = .start
    @State private var route: Route = .several
    @State private var forward = true
    @State private var required = 2
    @State private var total = 3
    /// This person's own key, and the others' as added.
    @State private var mine: String?
    @State private var others: [String] = []
    private var keys: [String] { (mine.map { [$0] } ?? []) + others }
    @State private var imported: MultisigGroup?
    @State private var ownKpub: String?
    @State private var isAllMine = false
    /// The wallet someone else made hasn't got the key copied for it.
    @State private var lacksOwnKey = false
    /// The key copied for whoever is making the wallet.
    @State private var sharedKey: String?
    @State private var wanted: Wanted = .wallet
    @State private var scanning = false
    @State private var problem: String?
    @State private var asksStartOver = false
    /// A bare kpub was read: KasSigner's two look the same, so which screen it came from is asked.
    @State private var unconfirmed: ReadKey?
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    private var madeGroup: MultisigGroup? {
        imported ?? (keys.count == total ? try? MultisigGroup(required: required, kpubs: keys) : nil)
    }

    var body: some View {
        ZStack {
            switch step {
            case .start: start.transition(slide)
            case .policy: policy.transition(slide)
            case .device: device.transition(slide)
            case .join: join.transition(slide)
            case .have: have.transition(slide)
            case .keys: keysStep.transition(slide)
            case .yours: yours.transition(slide)
            case .check: check.transition(slide)
            case .done: done.transition(slide)
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .onAppear {
            guard let group, imported == nil else { return }
            route = .have
            imported = group
            ownKpub = manager.ownKey(in: group)
            step = ownKpub == nil ? .yours : .check
        }
        .sheet(isPresented: $scanning) {
            MultiFrameQRScannerView(
                formats: [QrFrameChunker.V11.formatKpub, QrFrameChunker.V11.formatDescriptor],
                isComplete: { data in if case .success = MultisigImport.read(data) { return true } else { return false } },
                onComplete: { take(MultisigImport.read($0), isPasted: false) }
            )
        }
        .panelNotice("Couldn't Use That", $problem)
        .panelQuestion("Start Over?", note: "You already have a wallet waiting for keys. Starting a new one removes the keys collected for it.",
                       isPresented: $asksStartOver, choices: [
                           .init(title: "Start Over", icon: "trash", isDestructive: true) { startSeveral() },
                           .init(title: "Keep Them", icon: "xmark"),
                       ])
        .panelQuestion(
            "Is This the Multisig Key?",
            note: "KasSigner has two keys that look the same. It must come from Seeds, Export, Watch-Only, kpub Multisig QR. The other one, kpub as QR, would make a wallet nobody can ever spend from.",
            isPresented: Binding(get: { unconfirmed != nil }, set: { if !$0 { unconfirmed = nil } }),
            choices: [
                .init(title: "Yes, kpub Multisig QR", icon: "checkmark") { [unconfirmed] in
                    if let unconfirmed { add(unconfirmed.kpub, isPasted: unconfirmed.isPasted) }
                },
                .init(title: "Cancel", icon: "xmark"),
            ]
        )
    }

    private var slide: AnyTransition {
        .asymmetric(insertion: .move(edge: forward ? .trailing : .leading), removal: .move(edge: forward ? .leading : .trailing))
    }

    private func go(_ next: Step) {
        dismissSystemKeyboard()
        forward = next.rawValue > step.rawValue
        DispatchQueue.main.async { withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = next } }
    }

    private func start(_ next: Route, at first: Step) {
        route = next
        imported = nil
        ownKpub = nil
        lacksOwnKey = false
        isAllMine = next == .device
        go(first)
    }

    private func startSeveral() {
        manager.draft = nil
        required = 2
        total = 3
        mine = nil
        others = []
        start(.several, at: .policy)
    }

    // MARK: Which way

    private var start: some View {
        StepChoiceSheet(title: "Multisig", question: "Where are the keys?") {
            if let draft = manager.draft {
                ActionSheetRow(title: "Continue Your New Wallet",
                               subtitle: String(format: AppLocalization.string("%lld of %lld, with %lld of its %lld keys added."), locale: AppLocalization.locale,
                                                Int64(draft.required), Int64(draft.total), Int64(draft.count), Int64(draft.total)),
                               systemImage: "arrow.forward.circle.fill") {
                    required = draft.required
                    total = draft.total
                    mine = draft.mine
                    others = draft.others
                    start(.several, at: .keys)
                }
            }
            ActionSheetRow(title: "One KasSigner, Several Seeds", subtitle: "They're all yours, on one device. You make the wallet there and K scans it.",
                           systemImage: "square.stack.3d.up.fill") { start(.device, at: .device) }
            ActionSheetRow(title: "Several KasSigners", subtitle: "Yours, or other people's too. You collect every key here, then give everyone the finished wallet.",
                           systemImage: SystemSymbol.name("person.2.badge.key.fill", else: "person.2.fill")) {
                if manager.draft != nil { asksStartOver = true } else { startSeveral() }
            }
            ActionSheetRow(title: "Someone Else Is Making It", subtitle: "You give them your key. They send back the finished wallet.",
                           systemImage: "tray.and.arrow.down.fill") {
                sharedKey = manager.newestOwnKey
                start(.join, at: .join)
            }
            ActionSheetRow(title: "It's Already Made", subtitle: "Bring back a wallet you have the descriptor of.",
                           systemImage: "arrow.counterclockwise") { start(.have, at: .have) }
        }
    }

    // MARK: One KasSigner

    private var device: some View {
        SendStepScreen(title: Text("One KasSigner"), onBack: { go(.start) }, onCancel: { dismiss() },
                       continueTitle: "Scan Descriptor", canContinue: true,
                       secondaryTitle: "Paste Descriptor", secondaryIcon: "doc.on.clipboard", onSecondary: { paste(.wallet) }) {
            scan(.wallet)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Make the wallet on your KasSigner")
                    MultisigSteps(steps: [
                        "Put every seed on it: on Seeds, tap + for each. A wallet of 3 keys needs 3 different seeds.",
                        "Open Tools, Multisig, Create Multisig. Set the signatures and the keys, then tap Next.",
                        "For each key, tap Use Loaded Seed and pick a seed you haven't used yet.",
                        "Open Multisig Descriptor, tap Show QR, then Wallet. Scan that code here.",
                    ])
                    MultisigNote(text: "To send, you sign with one seed, pick the next seed on the same KasSigner, and sign again.", icon: "signature")
                    MultisigNote(text: "Keep each seed's words in a different place. Anyone who finds enough of them can take the Kaspa.", icon: "exclamationmark.triangle.fill", color: .orange)
                    MultisigNote(text: "KasSigner needs v1.1 or later.")
                }
                .padding(20)
            }
        }
    }

    // MARK: Someone else is making it

    private var join: some View {
        SendStepScreen(title: Text("Someone Else Is Making It"), onBack: { go(.start) }, onCancel: { dismiss() },
                       continueTitle: "Paste Wallet", canContinue: true,
                       secondaryTitle: "Scan Wallet", secondaryIcon: "qrcode.viewfinder", onSecondary: { scan(.wallet) }) {
            paste(.wallet)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Give them your key, then add the wallet")
                    MultisigSteps(steps: [
                        "On your KasSigner, open Seeds, Export, Watch-Only, kpub Multisig QR. Scan it with Scan My Key.",
                        "Tap Copy My Key and paste it in your chat or group with them.",
                        "When they have every key, they send back the finished wallet. Copy their message, come back here and tap Paste Wallet.",
                    ])
                    if let sharedKey {
                        keyCard(title: AppLocalization.string("Your Key"), key: sharedKey, onRemove: nil)
                        HStack(spacing: 12) {
                            MultisigCopyButton(title: "Copy My Key", text: MultisigText.key(sharedKey), isProminent: true)
                            MultisigButton(title: "Scan Another", icon: "qrcode.viewfinder") { scan(.key) }
                        }
                    } else {
                        MultisigButton(title: "Scan My Key", icon: "qrcode.viewfinder", isProminent: true) { scan(.key) }
                    }
                    MultisigNote(text: "It's a public key: it shows addresses but can't spend.", icon: "eye")
                }
                .padding(20)
            }
        }
    }

    // MARK: Already made

    private var have: some View {
        SendStepScreen(title: Text("It's Already Made"), onBack: { go(.start) }, onCancel: { dismiss() },
                       continueTitle: "Paste Descriptor", canContinue: true,
                       secondaryTitle: "Scan Descriptor", secondaryIcon: "qrcode.viewfinder", onSecondary: { scan(.wallet) }) {
            paste(.wallet)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Add its descriptor")
                    Text("The descriptor is the whole wallet in one line, starting with multi_hd45. You'll find it:")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    MultisigNote(text: "Where you saved it when the wallet was made", icon: "doc.text")
                    MultisigNote(text: "In K on any signer's phone: the wallet's Keys", icon: "iphone")
                    MultisigNote(text: "On a KasSigner that has it loaded: Tools, Multisig, Multisig Descriptor, Show QR, Wallet", icon: "qrcode")
                }
                .padding(20)
            }
        }
    }

    // MARK: Several KasSigners

    private var policy: some View {
        SendStepScreen(title: Text("Several KasSigners"), onBack: { go(.start) }, onCancel: { dismiss() }, canContinue: true) {
            // fewer keys than already added: the last ones go
            others = Array(others.prefix(total - 1))
            if !keys.isEmpty { saveDraft() }
            go(.keys)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SendStepQuestion(text: "How many have to sign?")
                    // in the order a KasSigner asks: signatures (M), then keys (N)
                    counter("Signatures to Send", value: required, range: 1...total) { required = $0 }
                    counter("Keys in the Wallet", value: total, range: 2...MultisigGroup.maxKeys) {
                        total = $0
                        required = min(required, $0)
                    }
                    Text(verbatim: explanation)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    MultisigNote(text: "Every KasSigner needs v1.1 or later, with its own seed words, backed up.")
                }
                .padding(20)
            }
        }
    }

    private var explanation: String {
        let spare = total - required
        if required == 1 {
            return AppLocalization.string("Any one of these keys can send. Losing one doesn't lose the Kaspa, but anyone who gets one can take it.")
        }
        if spare == 0 {
            return AppLocalization.string("Every key has to sign. If one is lost, with its seed words, the Kaspa is lost too.")
        }
        return String(format: AppLocalization.string("Any %lld of the %lld can send. You can lose %lld and still reach your Kaspa, and one stolen key can't take it."),
                      locale: AppLocalization.locale, Int64(required), Int64(total), Int64(spare))
    }

    private func counter(_ title: LocalizedStringKey, value: Int, range: ClosedRange<Int>, change: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 14) {
            Text(title).font(.headline)
            Spacer(minLength: 8)
            stepButton("minus", enabled: value > range.lowerBound) { change(value - 1) }
                .accessibilityLabel(Text("Less"))
            Text(verbatim: "\(value)")
                .font(.title.weight(.bold))
                .monospacedDigit()
                .frame(minWidth: 34)
            stepButton("plus", enabled: value < range.upperBound) { change(value + 1) }
                .accessibilityLabel(Text("More"))
        }
        .padding(16)
        .background(glassBackground(cornerRadius: 18))
    }

    private func stepButton(_ icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Image(systemName: icon)
                .font(.headline.weight(.bold))
                .foregroundColor(.accentColor)
                .frame(width: 42, height: 42)
                .background(Circle().fill(Color.accentColor.opacity(0.18)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    private var keysStep: some View {
        SendStepScreen(title: Text("Several KasSigners"), onBack: { go(.policy) }, onCancel: { dismiss() }, canContinue: mine != nil && keys.count == total) {
            do {
                _ = try MultisigGroup(required: required, kpubs: keys)
                // these keys, and no wallet read in between (audit 2026-12-04 H3)
                imported = nil
                isAllMine = false
                ownKpub = mine
                go(.check)
            } catch {
                problem = UserFacingError.message(for: error)
            }
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Add every key")
                    Text(verbatim: String(format: AppLocalization.string("%lld of %lld keys added"), locale: AppLocalization.locale, Int64(keys.count), Int64(total)))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    ForEach(0..<total, id: \.self) { keyRow($0) }
                    if keys.count < total {
                        part("A KasSigner You Have Here",
                             mine == nil ? "Scan your own first. On it, open Seeds, Export, Watch-Only, kpub Multisig QR."
                                         : "On it, open Seeds, Export, Watch-Only, kpub Multisig QR.") {
                            MultisigButton(title: mine == nil ? "Scan My Key" : "Scan Key", icon: "qrcode.viewfinder", isProminent: true) { scan(.key) }
                        }
                        part("Someone Else's",
                             "Copy the instructions and paste them in your chat or group. Each person answers with their key: copy their message and paste it here.") {
                            HStack(spacing: 12) {
                                MultisigCopyButton(title: "Copy Instructions", text: MultisigText.invite(required: required, total: total))
                                MultisigButton(title: "Paste Key", icon: "doc.on.clipboard", isProminent: true) { paste(.key) }
                            }
                        }
                        MultisigNote(text: "You can close this while you wait. The keys you've added are kept.", icon: "clock")
                    }
                }
                .padding(20)
            }
        }
    }

    private func part<Buttons: View>(_ title: LocalizedStringKey, _ text: LocalizedStringKey, @ViewBuilder buttons: () -> Buttons) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            Text(text)
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            buttons()
        }
        .padding(.top, 8)
    }

    private func keyRow(_ index: Int) -> some View {
        let key = index == 0 ? mine : (index <= others.count ? others[index - 1] : nil)
        let title = index == 0 ? AppLocalization.string("Your Key")
            : String(format: AppLocalization.string("Key %lld"), locale: AppLocalization.locale, Int64(index + 1))
        return keyCard(title: title, key: key) {
            // yours gone leaves its own place empty: the next one scanned is yours again
            if index == 0 { mine = nil } else { others.remove(at: index - 1) }
            saveDraft()
        }
    }

    private func keyCard(title: String, key: String?, onRemove: (() -> Void)?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: key != nil ? "checkmark.circle.fill" : "circle.dashed")
                .font(.title3)
                .foregroundColor(key != nil ? .accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.subheadline.weight(.semibold))
                if let key {
                    Text(verbatim: MultisigText.shortKey(key))
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
            if key != nil, let onRemove {
                Button {
                    Haptics.impact(.light)
                    onRemove()
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3).foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Remove"))
            }
        }
        .padding(14)
        .background(glassBackground(cornerRadius: 16))
    }

    private func saveDraft() {
        // none with no key yet: taking them all out starts over
        manager.draft = keys.isEmpty ? nil : .init(required: required, total: total, mine: mine, others: others)
    }

    // MARK: Whose key is whose

    private var yours: some View {
        SendStepScreen(title: Text("Add Multisig"), onBack: group == nil ? { backToFirst() } : nil, onCancel: { dismiss() }, canContinue: true) {
            go(.check)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Which key is yours?")
                    if lacksOwnKey {
                        MultisigNote(text: "The key you copied isn't in this wallet. Ask whoever made it before anyone sends Kaspa to it.", icon: "exclamationmark.triangle.fill", color: .orange)
                    }
                    Text("Each signer receives on their own addresses, so two people never hand out the same one. Pick none if you only want to watch it.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let imported {
                        MultisigPolicyTag(group: imported)
                        pick(AppLocalization.string("All of Them"), nil, isPicked: isAllMine) {
                            isAllMine.toggle()
                            ownKpub = nil
                        }
                        ForEach(Array(imported.kpubs.enumerated()), id: \.element) { position, kpub in
                            pick(String(format: AppLocalization.string("Cosigner %lld"), locale: AppLocalization.locale, Int64(position)),
                                 MultisigText.shortKey(kpub), isPicked: ownKpub == kpub) {
                                ownKpub = ownKpub == kpub ? nil : kpub
                                isAllMine = false
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
    }

    private func pick(_ title: String, _ detail: String?, isPicked: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isPicked ? .accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).font(.subheadline.weight(.semibold))
                    if let detail {
                        Text(verbatim: detail)
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(glassBackground(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// What was read is left behind: the next wallet is the next one read, or made.
    private func backToFirst() {
        imported = nil
        ownKpub = nil
        isAllMine = route == .device
        go(firstStep)
    }

    private var firstStep: Step {
        switch route {
        case .device: return .device
        case .several: return .keys
        case .join: return .join
        case .have: return .have
        }
    }

    // MARK: The check

    private var check: some View {
        let group = madeGroup
        let position = isAllMine ? nil : group.flatMap { group in ownKpub.flatMap { group.position(of: $0) } }
        let place = MultisigPlace(cosigner: UInt32(position ?? 0), chain: MultisigPlace.receive, index: 0)
        let address = group.flatMap { try? $0.address(at: place) }
        let onBack: (() -> Void)? = route == .device || route == .several ? { backToFirst() } : { go(.yours) }
        return SendStepScreen(title: Text("Check the Address"), onBack: onBack, onCancel: { dismiss() },
                              continueTitle: "The Addresses Match", canContinue: address != nil) {
            guard let group else { return }
            Haptics.success()
            let wallet = manager.add(group, label: name, ownPosition: position, isAllMine: isAllMine)
            if let own = ownKpub { manager.rememberOwnKey(own) }
            // only the wallet made from them: the keys collected outlast one added in between
            if route == .several, imported == nil { manager.draft = nil }
            onAdded(wallet)
            go(.done)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Does your KasSigner show this address?")
                    if let group, let address {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                MultisigPolicyTag(group: group)
                                Text(verbatim: String(format: AppLocalization.string("Cosigner %lld, Receive #0"), locale: AppLocalization.locale, Int64(place.cosigner)))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            SendReviewAddress(address: address)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(glassBackground(cornerRadius: 18))
                        if route == .device {
                            MultisigSteps(steps: [
                                "On your KasSigner, open Tools, Multisig, Multisig Address.",
                                "Use − and + to get to Cosigner \(Int(place.cosigner)). It must show exactly the address above.",
                            ])
                        } else {
                            MultisigSteps(steps: [
                                "Scan this code with your KasSigner from its Home screen, and tap Load.",
                                "Open Tools, Multisig, Multisig Address. Use − and + to get to Cosigner \(Int(place.cosigner)).",
                                "It must show exactly the address above. Check it on every KasSigner you have here.",
                            ])
                            AnimatedQRDisplayView(frames: QrFrameChunker.V11.display(Data(group.descriptor.utf8), format: QrFrameChunker.V11.formatDescriptor),
                                                  frameDelaySeconds: QrFrameChunker.V11.seconds, displaySize: 230)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    MultisigNote(text: "Don't send anything here if it shows another address.", icon: "exclamationmark.triangle.fill", color: .orange)
                    Text("Name").font(.headline)
                    TextField(manager.nextLabel, text: $name)
                        .focused($nameFocused)
                        .submitLabel(.done)
                        .padding(14)
                        .background(glassBackground(cornerRadius: 16))
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    // MARK: Ready

    private var done: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Multisig"))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Your wallet is ready")
                    if let group = madeGroup {
                        MultisigPolicyTag(group: group)
                        if route == .several {
                            part("Give It to the Others", "Copy the wallet and paste it in your chat or group. Each person copies your message and adds it with Someone Else Is Making It, Paste Wallet.") { EmptyView() }
                        }
                        part("Back It Up", "Save the wallet with your seed words. The words alone can't find it: its addresses need every key.") {
                            MultisigCopyButton(title: "Copy Wallet", text: MultisigText.wallet(group), isProminent: true)
                        }
                        part("How to Send", "Start in K, sign on KasSigner.") {
                            MultisigSteps(steps: isAllMine ? [
                                "Tap Send on the address holding the Kaspa and make the transaction.",
                                "Scan its code with your KasSigner, sign, and scan the code it shows back.",
                                "Pick the next seed on it and do that again, until K has enough signatures.",
                            ] : [
                                "Tap Send on the address holding the Kaspa and make the transaction.",
                                "Scan its code with a KasSigner, sign, and scan the code it shows back.",
                                "For a signer somewhere else, copy the transaction and paste it in your chat. They sign it in their K and send it back.",
                            ])
                        }
                    }
                }
                .padding(20)
            }
        }
        .safeAreaInset(edge: .bottom) { SendContinueButton(title: "Done", isEnabled: true) { dismiss() } }
    }

    // MARK: Taking keys and wallets

    private func scan(_ what: Wanted) {
        wanted = what
        scanning = true
    }

    private func paste(_ what: Wanted) {
        wanted = what
        let text = UIPasteboard.general.string ?? ""
        let found = MultisigText.keys(in: text)
        // several people's answers copied together; only keys that say what they are
        if what == .key, found.count > 1, !text.contains(MultisigGroup.descriptorPrefix) {
            var isLeftOut = false
            for key in found {
                guard case .success(.key(let kpub, true)) = MultisigImport.read(key) else { isLeftOut = true; continue }
                guard !keys.contains(kpub) else { continue }
                if keys.count < total { add(kpub, isPasted: true) } else { isLeftOut = true }
            }
            if isLeftOut { fail(AppLocalization.string("Not every key in that text was added. Paste the missing ones one at a time.")) }
            return
        }
        take(MultisigImport.read(text), isPasted: true)
    }

    private func take(_ read: Result<MultisigImport, MultisigGroup.GroupError>, isPasted: Bool) {
        switch read {
        case .success(.group(let group)):
            guard wanted == .wallet else {
                fail(AppLocalization.string("That's a whole wallet, not one key. To add it, go back and choose It's Already Made."))
                return
            }
            imported = group
            isAllMine = route == .device
            ownKpub = manager.ownKey(in: group)
            lacksOwnKey = route == .join && sharedKey != nil && ownKpub == nil
            Haptics.success()
            go(isAllMine || ownKpub != nil ? .check : .yours)
        case .success(.key(let kpub, let marked)):
            guard wanted == .key else {
                fail(AppLocalization.string(route == .device
                    ? "That's one seed's key, not the whole wallet. On KasSigner, open Multisig Descriptor instead."
                    : "That's one key, not the whole wallet. The wallet starts with multi_hd45."))
                return
            }
            // an account K already watches with this key is a single-key one: certainly the wrong kpub
            if ColdStorageManager.shared.accounts.contains(where: { $0.kpubString == kpub }) {
                fail(MultisigGroup.GroupError.notACosignerKey.localizedDescription)
            } else if marked {
                add(kpub, isPasted: isPasted)
            } else {
                // once the scanner is down
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { unconfirmed = ReadKey(kpub: kpub, isPasted: isPasted) }
            }
        case .failure(let error):
            fail(error.localizedDescription)
        }
    }

    private func add(_ kpub: String, isPasted: Bool) {
        if step == .join {
            manager.rememberOwnKey(kpub)
            sharedKey = kpub
            Haptics.success()
            return
        }
        guard keys.count < total else { return }
        // each against every one already there
        if keys.contains(where: { (try? MultisigGroup(required: 1, kpubs: [$0, kpub])) == nil }) {
            fail(MultisigGroup.GroupError.repeatedKey.localizedDescription)
            return
        }
        Haptics.success()
        // the first one scanned is this person's; a pasted one is someone else's unless K knows it, or only theirs is missing
        if mine == nil, !isPasted || manager.isOwnKey(kpub) || others.count >= total - 1 { mine = kpub } else if others.count < total - 1 { others.append(kpub) }
        saveDraft()
    }

    private func fail(_ message: String) {
        Haptics.error()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { problem = message }
    }
}

// MARK: - Keys: the descriptor and who is who

struct MultisigKeysView: View {
    let walletId: UUID
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MultisigManager.shared
    @State private var names: [Int: String] = [:]

    var body: some View {
        NavigationStack {
            ScrollView {
                if let wallet = manager.wallet(walletId) {
                    VStack(spacing: 18) {
                        MultisigPolicyTag(group: wallet.group)
                        AnimatedQRDisplayView(frames: QrFrameChunker.V11.display(Data(wallet.group.descriptor.utf8), format: QrFrameChunker.V11.formatDescriptor),
                                              frameDelaySeconds: QrFrameChunker.V11.seconds, displaySize: 250)
                        Text("The whole wallet in one code. Scan it with a KasSigner, so it can check your change, or with another phone's K to watch this wallet there.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        MultisigCopyButton(title: "Copy Wallet", text: MultisigText.wallet(wallet.group), isProminent: true)
                        MultisigNote(text: "Keep it with your seed words: without it they can't find this wallet. It can't spend, but whoever has it sees every address.",
                                     icon: "exclamationmark.triangle.fill", color: .orange)
                        cosigners(wallet)
                    }
                    .padding(20)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .qrScreenBackground()
            .navigationTitle("Keys")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { names = manager.wallet(walletId)?.names ?? [:] }
        .onDisappear { saveNames() }
    }

    private func cosigners(_ wallet: MultisigWallet) -> some View {
        let allMine = wallet.isAllMine == true
        return VStack(alignment: .leading, spacing: 10) {
            Text("Signers").font(.headline)
            Text("Name each key, to see on the signing screen who has signed. The names stay on this phone.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("All the Keys Are Mine", isOn: Binding(get: { allMine }, set: { on in
                saveNames()
                manager.update(walletId) {
                    $0.isAllMine = on
                    if on { $0.setOwn(nil) }
                }
            }))
            .font(.subheadline.weight(.semibold))
            .tint(.accentColor)
            .padding(14)
            .background(glassBackground(cornerRadius: 16))
            ForEach(Array(wallet.group.kpubs.enumerated()), id: \.element) { position, kpub in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        TextField("", text: Binding(get: { names[position] ?? "" }, set: { names[position] = $0 }),
                                  prompt: Text(verbatim: wallet.cosignerName(position)))
                            .font(.subheadline.weight(.semibold))
                            .submitLabel(.done)
                        Text(verbatim: MultisigText.shortKey(kpub))
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                    if !allMine {
                        Button {
                            Haptics.selection()
                            saveNames()
                            manager.update(walletId) { $0.setOwn($0.ownPosition == position ? nil : position) }
                        } label: {
                            Text(wallet.ownPosition == position ? "Yours" : "Set as Yours")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(wallet.ownPosition == position ? .black : .accentColor)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Color.accentColor.opacity(wallet.ownPosition == position ? 1 : 0.18)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(14)
                .background(glassBackground(cornerRadius: 16))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func saveNames() {
        manager.update(walletId, watchChanged: false) { wallet in
            wallet.names = names.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
        }
    }
}

// MARK: - The wallet

/// Laid out as any Cold Storage account (owner, 2026-12-03): the total, then a card for each address with its
/// own Copy, Send, Receive, Rename and history. The + adds one, and has what only a multisig needs.
struct MultisigWalletView: View {
    let walletId: UUID
    @ObservedObject private var manager = MultisigManager.shared
    @Environment(\.dismiss) private var dismiss
    /// On screen (`onScreenPresence`): on Wallet's stack a hidden-Hub check never trips, so coin
    /// activity elsewhere reloaded this over the network for nothing (audit 2026-12-10-2 M7).
    @State private var onScreen = false

    private struct Shown: Identifiable {
        let place: MultisigPlace
        let address: String
        /// Nil until the coins have been read: "--", never 0.
        let sompi: UInt64?
        var id: String { address }
    }
    private struct SendTarget: Identifiable {
        let id = UUID()
        /// None: from every address.
        let place: MultisigPlace?
    }

    @State private var shown: [Shown] = []
    /// Whether an empty address was ever used; missing while not known.
    @State private var usedByAddress: [String: Bool] = [:]
    @State private var receiving: Shown?
    @State private var sendTarget: SendTarget?
    @State private var showsKeys = false
    @State private var showsVisibility = false
    @State private var signing: MultisigSpend?
    @State private var scanning = false
    @State private var problem: String?
    @State private var toast: String?
    @State private var toastToken = UUID()
    @State private var activityReload: Task<Void, Never>?

    private func isUsed(_ item: Shown) -> Bool { (item.sompi ?? 0) > 0 || usedByAddress[item.address] == true }

    /// Cold Storage's order: unused first, newest first, then the used ones by number.
    private var sorted: [Shown] {
        shown.sorted { a, b in
            let aUsed = isUsed(a), bUsed = isUsed(b)
            if aUsed != bUsed { return !aUsed }
            let left = (a.place.cosigner, a.place.chain, a.place.index), right = (b.place.cosigner, b.place.chain, b.place.index)
            return aUsed ? left < right : left > right
        }
    }

    var body: some View {
        List {
            if let wallet = manager.wallet(walletId) {
                Group {
                    if let sompi = manager.balances[walletId] {
                        KaspaAddressBalanceCard(label: AppLocalization.string("Total Balance"), sompi: sompi)
                    } else {
                        AddressBalanceCard(label: AppLocalization.string("Total Balance"), amount: "-- \(KaspaUnit.symbol)", detail: nil)
                    }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                let spends = manager.spends(of: walletId)
                if !spends.isEmpty {
                    header("Waiting for Signatures")
                    ForEach(spends) { spend in
                        MultisigSpendRow(wallet: wallet, spend: spend) { signing = spend }
                            .cardRow()
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { manager.delete(spend) } label: { Label("Delete", systemImage: "trash") }
                            }
                    }
                }

                ForEach(sorted) { item in
                    card(item, wallet: wallet)
                        .padding(.vertical, 6)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button {
                                Haptics.impact(.medium)
                                hide(item)
                            } label: {
                                Label("Hide", systemImage: "eye.slash.fill")
                            }
                            .tint(.orange)
                        }
                }
            }
        }
        .listStyle(.plain)
        .refreshable { await load(deep: true) }
        // room to scroll the last card out from under the floating button
        .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 72) }
        .overlay { addButton }
        .navigationTitle(manager.wallet(walletId)?.label ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    Haptics.impact(.light)
                    showsKeys = true
                } label: { Image(systemName: SystemSymbol.name("key.horizontal", else: "key")) }
                    .accessibilityLabel(Text("Keys"))
                Button {
                    Haptics.impact(.light)
                    showsVisibility = true
                } label: { Image(systemName: "checklist") }
                    .accessibilityLabel(Text("Address Visibility"))
            }
        }
        .toast(message: toast)
        .onScreenPresence(appear: { onScreen = true; Task { await load() } }, disappear: { onScreen = false })
        .onReceive(NotificationCenter.default.publisher(for: .ownAddressActivity)) { _ in reloadAfterActivity() }
        .onReceive(NotificationCenter.default.publisher(for: .ownAddressUtxoActivity)) { note in
            // only coins on this wallet's addresses (M7)
            if let posted = note.userInfo?[AddressActivityNotifier.utxoActivityAddressesKey] as? [String],
               !posted.contains(where: { manager.wallet(watching: $0)?.id == walletId }) { return }
            reloadAfterActivity()
        }
        .onChange(of: manager.wallet(walletId)) { wallet in
            if wallet == nil { dismiss() } else { Task { await show(); await checkUsed() } }
        }
        // a route elsewhere closes these (audit 2026-12-08-4 M7)
        .closesOnRoute { receiving = nil; sendTarget = nil; showsKeys = false; showsVisibility = false; signing = nil; scanning = false }
        .sheet(item: $receiving) { MultisigReceiveView(walletId: walletId, place: $0.place) }
        .sheet(item: $sendTarget) { target in
            MultisigSendView(walletId: walletId, place: target.place) { signing = $0 }
        }
        .sheet(isPresented: $showsKeys) { MultisigKeysView(walletId: walletId) }
        .sheet(isPresented: $showsVisibility) { MultisigVisibilityView(walletId: walletId) }
        .sheet(item: $signing, onDismiss: { Task { await load() } }) { MultisigSignView(spendId: $0.id, walletId: walletId) }
        .sheet(isPresented: $scanning) {
            MultiFrameQRScannerView(isComplete: { KsptCodec.looksLikeKspt($0) }) { data in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { take(data) }
            }
        }
        .panelNotice("Couldn't Use That", $problem)
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline)
            .padding(.top, 10)
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private var addButton: some View {
        var items: [FloatingActionMenu.Item] = [
            .init(title: "New Address", hint: "Adds this wallet's next receive address.", icon: "plus", showsHint: true) { addAddress() },
        ]
        if manager.wallet(walletId)?.isAllMine != true {
            items += [
                .init(title: "Paste Transaction", hint: "Another signer sent you one to sign. Copy their message first.",
                      icon: "doc.on.clipboard", startsGroup: true, showsHint: true) {
                    take(MultisigText.kspt(in: UIPasteboard.general.string ?? ""))
                },
                .init(title: "Scan Transaction", hint: "Read it from another signer's phone.", icon: "qrcode.viewfinder", showsHint: true) { scanning = true },
            ]
        }
        // an amount no single address holds
        if shown.filter({ ($0.sompi ?? 0) > 0 }).count > 1 {
            items.append(.init(title: "Send from All Addresses", hint: "When no single address holds enough.", icon: "arrow.up", startsGroup: true, showsHint: true) {
                sendTarget = SendTarget(place: nil)
            })
        }
        return FloatingActionMenu(label: "New Address", width: 312, items: items)
    }

    private func card(_ item: Shown, wallet: MultisigWallet) -> some View {
        let used = isUsed(item)
        let name = wallet.name(of: item.place)
        return ManagedAddressCard(
            name: name,
            amount: ManagedAddressCardAmount.kas(item.sompi),
            canSend: (item.sompi ?? 0) > 0,
            used: used ? .used : (usedByAddress[item.address] == false ? .unused : .checking),
            ownsUsername: false,
            // no tag: its keys are hidden on chain until it spends, but every signer has them in the descriptor
            quantum: nil,
            nameAccessory: { EmptyView() },
            detail: { if let sompi = item.sompi { KaspaFiatText(sompi: sompi) } },
            onCopy: {
                UIPasteboard.general.string = item.address
                Haptics.success()
                showToast(item.address.addressCopiedToastText)
            },
            onSend: { sendTarget = SendTarget(place: item.place) },
            onReceive: { receiving = item },
            rename: InlineRename(current: wallet.addressNames?[item.place.key] ?? "", placeholder: wallet.defaultName(of: item.place)) { text in
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                manager.update(walletId, watchChanged: false) { wallet in
                    var names = wallet.addressNames ?? [:]
                    names[item.place.key] = trimmed.isEmpty ? nil : trimmed
                    wallet.addressNames = names.isEmpty ? nil : names
                }
            },
            more: .hide { hide(item) }
        ) {
            ColdStorageAddressTransactionHistoryView(
                entry: ColdStorageAddressEntry(index: Int(item.place.index), address: item.address, balanceSompi: item.sompi ?? 0,
                                               balanceKnown: item.sompi != nil, everUsed: used, label: name),
                multisigWallet: walletId
            )
        }
    }

    private func addAddress() {
        Task {
            guard await manager.isReadyToAdd(walletId) else {
                problem = MultisigManager.Failure.unreadable.localizedDescription
                return
            }
            addNextAddress()
        }
    }

    private func addNextAddress() {
        guard let place = manager.addAddress(to: walletId), let wallet = manager.wallet(walletId) else {
            problem = AppLocalization.string("Use one of these addresses first. K, here and for the other signers, looks 20 addresses past the last one used, so Kaspa sent further ahead might not be found.")
            return
        }
        Haptics.success()
        showToast(String(format: AppLocalization.string("%@ is ready."), wallet.name(of: place)))
    }

    private func hide(_ item: Shown) {
        guard let sompi = item.sompi, sompi == 0 else {
            showToast(AppLocalization.string(item.sompi == nil ? "This address can't be hidden." : "An address holding Kaspa stays on the list."))
            return
        }
        manager.update(walletId, watchChanged: false) { $0.setHidden(true, item.place) }
        Haptics.success()
        showToast(AppLocalization.string("Address hidden. Re-enable it in Address Visibility."))
    }

    private func showToast(_ message: String) {
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) { toast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token { withAnimation(.easeIn(duration: 0.2)) { toast = nil } }
        }
    }

    /// The own branch's addresses on the list, and any other that holds Kaspa, hidden or not.
    private func show() async {
        guard let wallet = manager.wallet(walletId) else { return }
        let known = manager.coins[walletId] != nil
        let held = (manager.coins[walletId] ?? []).reduce(into: [MultisigPlace: UInt64]()) { $0[$1.place, default: 0] = ($0[$1.place] ?? 0).addingSaturated($1.utxo.amount) }
        let own = (0...wallet.lastReceive).map { MultisigPlace(cosigner: wallet.branch, chain: MultisigPlace.receive, index: $0) }.filter { !wallet.isHidden($0) }
        let places = Set(own).union(held.keys)
        let group = wallet.group
        shown = await Task.detached(priority: .userInitiated) {
            places.compactMap { place in (try? group.address(at: place)).map { Shown(place: place, address: $0, sompi: known ? held[place] ?? 0 : nil) } }
        }.value
    }

    /// One at a time, as Cold Storage asks. A failed one stays Checking until the next load.
    private func checkUsed() async {
        for item in shown where item.sompi == 0 && usedByAddress[item.address] != true {
            guard let used = await ChatService.shared.spendingAddressUsedState(item.address) else { continue }
            if usedByAddress[item.address] != used { usedByAddress[item.address] = used }
        }
    }

    private func load(deep: Bool = false) async {
        await show()
        await manager.refresh(walletId, deep: deep)
        await show()
        await checkUsed()
    }

    /// Coins moved on one of the phone's own addresses: once, two seconds after the last such change.
    private func reloadAfterActivity() {
        // off screen: showing again reloads (M7)
        guard onScreen else { return }
        activityReload?.cancel()
        activityReload = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await load()
        }
    }

    private func take(_ kspt: Data?) {
        guard let wallet = manager.wallet(walletId) else { return }
        Task {
            do {
                guard let kspt else { throw MultisigTransaction.Failure.notARequest }
                let transaction = try MultisigTransaction(kspt: kspt, group: wallet.group)
                try await manager.checkReach(transaction, for: walletId)
                guard manager.wallet(walletId) != nil else { return }
                signing = try manager.keep(transaction, for: walletId)
            } catch {
                Haptics.error()
                problem = UserFacingError.message(for: error)
            }
        }
    }
}

/// Which receive addresses are on the list, as Cold Storage's Address Visibility. It ends where the other
/// signers' K stops looking.
private struct MultisigVisibilityView: View {
    let walletId: UUID
    @ObservedObject private var manager = MultisigManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [(place: MultisigPlace, address: String)] = []
    @State private var usedByAddress: [String: Bool] = [:]

    var body: some View {
        NavigationStack {
            List {
                if let wallet = manager.wallet(walletId) {
                    ForEach(rows, id: \.address) { row($0.place, $0.address, wallet: wallet) }
                    Text("Addresses past these come up once some of these have been used.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Address Visibility")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
            .task {
                guard let wallet = manager.wallet(walletId) else { return }
                let last = max(wallet.lastReachable, wallet.lastReceive)
                rows = await Task.detached(priority: .userInitiated) {
                    (0...last).compactMap { index in
                        let place = MultisigPlace(cosigner: wallet.branch, chain: MultisigPlace.receive, index: index)
                        return (try? wallet.group.address(at: place)).map { (place, $0) }
                    }
                }.value
            }
        }
    }

    private func row(_ place: MultisigPlace, _ address: String, wallet: MultisigWallet) -> some View {
        let sompi = manager.balance(at: place, in: walletId)
        let isOn = sompi > 0 || (place.index <= wallet.lastReceive && !wallet.isHidden(place))
        return HStack(spacing: 10) {
            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                .font(.scaled(size: 20))
                .foregroundColor(isOn ? .accentColor : .secondary)
                .opacity(sompi > 0 ? 0.45 : 1)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: "#\(place.index)")
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                    if let name = wallet.addressNames?[place.key] {
                        Text(verbatim: name)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                Text(verbatim: "\(address.prefix(16))…\(address.suffix(6))")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Group {
                if sompi > 0 {
                    Text(verbatim: "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)").fontWeight(.semibold).foregroundColor(.accentColor)
                } else if let used = usedByAddress[address] {
                    Text(used ? "Used" : "Unused").fontWeight(.semibold).foregroundColor(used ? .orange : .secondary)
                } else {
                    Text(verbatim: "…").foregroundColor(.secondary)
                }
            }
            .font(.caption2)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // one holding Kaspa, or not known not to, stays on the list
            guard sompi == 0, !isOn || manager.coins[walletId] != nil else { return }
            Haptics.selection()
            manager.update(walletId) { wallet in
                if isOn { wallet.setHidden(true, place) } else { wallet.reveal(place.index) }
            }
        }
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .listRowSeparatorTint(Color.secondary.opacity(0.2))
        .task(id: address) {
            guard sompi == 0, usedByAddress[address] == nil else { return }
            if let used = await ChatService.shared.spendingAddressUsedState(address) { usedByAddress[address] = used }
        }
    }
}

private extension View {
    func cardRow() -> some View {
        listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

private struct MultisigSpendRow: View {
    let wallet: MultisigWallet
    let spend: MultisigSpend
    let onTap: () -> Void

    var body: some View {
        // read once per request, not on every redraw (audit 2026-12-10-2 L11)
        let transaction = try? MultisigManager.shared.transaction(of: spend.kspt, group: wallet.group)
        Button {
            Haptics.impact(.light)
            onTap()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "signature")
                    .font(.title3)
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    if let transaction {
                        Text(verbatim: "\(KaspaUnit.plain(transaction.payments.reduce(UInt64(0)) { $0.addingSaturated($1.amount) })) \(KaspaUnit.symbol)")
                            .font(.subheadline.weight(.semibold))
                        Text(verbatim: MultisigManager.shared.gone.contains(spend.id) ? AppLocalization.string("Already sent, or its Kaspa was spent")
                             : transaction.isComplete ? AppLocalization.string("Signed, ready to send") : MultisigSignText.progress(transaction))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundColor(.secondary)
            }
            .padding(14)
            .background(glassBackground(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MultisigReceiveView: View {
    let walletId: UUID
    let place: MultisigPlace
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MultisigManager.shared

    var body: some View {
        NavigationStack {
            if let wallet = manager.wallet(walletId), let address = try? wallet.group.address(at: place) {
                AddressReceiveView(
                    title: AppLocalization.string("Receive Kaspa"),
                    address: address,
                    addressLabel: "\(wallet.label) · \(wallet.name(of: place))",
                    privacyNote: ReceiveNote(kind: .info, text: String(
                        format: AppLocalization.string("A multisig address: %lld of its %lld KasSigners have to sign to spend from it."),
                        locale: AppLocalization.locale, Int64(wallet.group.required), Int64(wallet.group.total))),
                    notes: [ReceiveNotes.kaspaOnly, ReceiveNote(kind: .warning, text: AppLocalization.string("Don't send kUSDT here: Cold Storage can't move it."))],
                    icon: { KaspaLogoIcon() }
                )
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarLeading) { Button("Close") { dismiss() } } }
            }
        }
    }
}

// MARK: - Sending

/// To, Amount, Review, as every send; Continue makes the request the KasSigners sign.
private struct MultisigSendView: View {
    let walletId: UUID
    /// The address it goes from; none for every one.
    let place: MultisigPlace?
    let onBuilt: (MultisigSpend) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MultisigManager.shared
    @ObservedObject private var portfolio = PortfolioViewModel.shared
    @StateObject private var fiat = KaspaFiatAmountState()

    private enum Step: Int { case recipient, amount, review }
    @State private var step: Step = .recipient
    @State private var forward = true
    @State private var slide = StepSlideState()
    @State private var input = ""
    @State private var resolved: NameResolution?
    @State private var resolutions: [NameResolution] = []
    @State private var isResolving = false
    @State private var lookupError: String?
    @State private var scanning = false
    @State private var amountText = ""
    @State private var isEstimatingMax = false
    @State private var tier: WithdrawFeeTier = .normal
    @State private var rate: UInt64 = KaspaFeePolicy.minimumRelayFeePerGramSompi
    /// The network's rate is in: nothing is signed at the floor rate before it (audit 2026-12-10-4 L5).
    @State private var rateQuoted = false
    @State private var isBuilding = false
    @State private var built: MultisigTransaction?
    /// Who it was built for: what's typed can change while it's being made.
    @State private var builtName: String?
    @State private var buildTask: Task<Void, Never>?
    /// The amount is all of it: worked out again when the fee speed changes.
    @State private var usedMax = false
    @State private var maxFailed = false
    @State private var problem: String?
    /// "Use a High Fee?" is up for the Review (audit 2026-12-10-2 M1).
    @State private var askHighFee = false

    private var address: String? {
        if let address = resolved?.address { return address }
        let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return KaspaAddress.isValidOnActiveNetwork(typed) ? typed : nil
    }
    private var sompi: UInt64? { KaspaUnit.sompi(fromUserText: amountText).flatMap { $0 > 0 ? $0 : nil } }
    private var available: UInt64 { place.map { manager.balance(at: $0, in: walletId) } ?? manager.balances[walletId] ?? 0 }
    private var label: String {
        guard let wallet = manager.wallet(walletId) else { return "" }
        return place.map { "\(wallet.label) · \(wallet.name(of: $0))" } ?? wallet.label
    }

    var body: some View {
        NavigationStack {
            ZStack {
                switch step {
                case .recipient: recipient.transition(transition)
                case .amount: amount.transition(transition)
                case .review: review.transition(transition)
                }
            }
            .ignoresKeyboardWhileSliding(slide)
            .toolbar(.hidden, for: .navigationBar)
            .highFeeQuestion(isPresented: askHighFee,
                             note: AppLocalization.string("This is much more than the network needs."),
                             onUse: { askHighFee = false; keepBuilt() },
                             onCancel: { askHighFee = false })
            .task {
                rate = await ColdStorageSendEngine.fetchQuotedFeeRateSompiPerGram()
                rateQuoted = true
            }
            // a spend built at the floor before the quote came is built again at the quote (audit 2026-12-10-4 L5)
            .onChange(of: rate) { _ in if step == .review { build() } }
            .onChange(of: input) { lookUp($0) }
            .onChange(of: tier) { _ in if step == .review { build() } }
            .sheet(isPresented: $scanning) {
                QRScannerView { code in input = KaspaAddress.normalizedCase(code.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
        }
    }

    private var transition: AnyTransition {
        .asymmetric(insertion: .move(edge: forward ? .trailing : .leading), removal: .move(edge: forward ? .leading : .trailing))
    }

    private func go(_ next: Step) {
        slide.begin()
        dismissSystemKeyboard()
        forward = next.rawValue > step.rawValue
        DispatchQueue.main.async { withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = next } }
    }

    private var recipient: some View {
        // an Inheritance Vault's address whose date has passed (owner, 2026-12-16)
        let refusal = address.flatMap { InheritanceManager.shared.refusal($0) }?.localizedDescription
        return SendStepScreen(title: Text("Send from Multisig"), onCancel: { dismiss() }, canContinue: address != nil && !isResolving && refusal == nil) { go(.amount) } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Who are you sending to?")
                    SendRecipientCard(
                        input: $input, isResolving: isResolving, resolvedAddress: resolved?.address, resolvedName: resolved?.display,
                        lookupError: refusal ?? lookupError, isValidAddress: address != nil && resolved == nil, onScan: { scanning = true },
                        nameResolutions: resolutions, selectedTLD: resolved?.tld, onSelectResolution: { resolved = $0 }, focusOnAppear: true
                    )
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var amount: some View {
        let tooMuch = (sompi ?? 0) > available
        return SendStepScreen(title: Text("Send from Multisig"), onBack: { go(.recipient) }, onCancel: { dismiss() }, continueTitle: "Review",
                              canContinue: sompi != nil && !tooMuch && !isEstimatingMax) {
            go(.review)
            build()
        } content: {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    SendStepChip(label: "To", value: resolved?.display ?? address ?? "", isAddress: resolved == nil)
                    SendStepChip(label: "From", value: label)
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                KaspaKeypadAmountEntry(
                    fiatAmountState: fiat, onAmountChange: { amountText = $0; usedMax = false; maxFailed = false }, isEstimatingMax: isEstimatingMax, maxEnabled: address != nil,
                    footnote: maxFailed
                        ? AppLocalization.string("Couldn't work out the most you can send. Check your connection and try again.")
                        : tooMuch ? AppLocalization.string("This is more than the address you're sending from holds.")
                        : KaspaUnit.label(String(format: AppLocalization.string("Available: %@ KAS"), locale: AppLocalization.locale, KaspaUnit.plain(available))),
                    footnoteIsError: tooMuch || maxFailed, onMax: { setMax() }
                )
            }
        }
    }

    private var review: some View {
        SendStepScreen(title: Text("Review"), onBack: { buildTask?.cancel(); go(.amount) }, onCancel: { dismiss() },
                       continueTitle: isBuilding ? "Building the transaction…" : "Sign with KasSigner", canContinue: built != nil && !isBuilding && rateQuoted) {
            guard let built else { return }
            // a fee past 1 KAS asks first: every KasSigner would sign it (audit 2026-12-10-2 M1)
            if built.fee > MessageFeeLimit.maxSompi {
                askHighFee = true
                return
            }
            keepBuilt()
        } content: {
            ScrollView {
                VStack(spacing: 18) {
                    if let built {
                        MultisigSummary(transaction: built, walletLabel: label, recipientName: builtName)
                        if manager.replacesWaiting(built, in: walletId) {
                            Label("This uses Kaspa from a transaction still waiting for signatures. Once one of the two is sent, the other can't be.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundColor(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if problem == nil {
                        ProgressView().padding(.vertical, 60)
                    }
                    if let problem {
                        Text(verbatim: problem)
                            .font(.subheadline)
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Picker("Network Fee", selection: $tier) {
                        ForEach(WithdrawFeeTier.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(20)
            }
        }
    }

    /// Saves the built transaction as a spend waiting for signatures and hands it to the signing screen.
    private func keepBuilt() {
        guard let built else { return }
        do {
            let spend = try manager.keep(built, for: walletId, recipientName: builtName)
            Haptics.success()
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { onBuilt(spend) }
        } catch {
            problem = UserFacingError.message(for: error)
        }
    }

    private func setMax() {
        guard let address else { return }
        isEstimatingMax = true
        maxFailed = false
        Task {
            do {
                let most = try await manager.maxAmount(walletId, from: place, to: address, rate: rate * tier.multiplier)
                amountText = fiat.setMaxSompi(most, priceInCurrency: portfolio.currentPriceUsd)
                usedMax = true
            } catch {
                Haptics.error()
                maxFailed = true
            }
            isEstimatingMax = false
        }
    }

    private func build() {
        guard let address, let sompi else { return }
        buildTask?.cancel()
        isBuilding = true
        built = nil
        problem = nil
        let speed = rate * tier.multiplier
        let name = resolved?.display
        buildTask = Task {
            do {
                var amount = sompi
                if usedMax {
                    amount = try await manager.maxAmount(walletId, from: place, to: address, rate: speed)
                    guard !Task.isCancelled else { return }
                    amountText = fiat.setMaxSompi(amount, priceInCurrency: portfolio.currentPriceUsd)
                }
                let made = try await manager.build(walletId, from: place, to: address, amount: amount, rate: speed)
                guard !Task.isCancelled else { return }
                builtName = name
                built = made
            } catch {
                guard !Task.isCancelled else { return }
                problem = UserFacingError.message(for: error)
            }
            isBuilding = false
        }
    }

    private func lookUp(_ text: String) {
        resolved = nil
        resolutions = []
        lookupError = nil
        isResolving = false
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, !KaspaAddress.hasAddressPrefix(typed), NameServicesClient.looksLikeName(typed) else { return }
        isResolving = true
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard input.trimmingCharacters(in: .whitespacesAndNewlines) == typed else { return }
            let results = await NameServicesClient.shared.resolveEverywhere(typed)
            guard input.trimmingCharacters(in: .whitespacesAndNewlines) == typed else { return }
            resolutions = results
            isResolving = false
            if let found = NameServicesClient.primary(of: results, typed: typed), found.address != nil {
                resolved = found
            } else {
                lookupError = NameServicesClient.notFoundMessage(typed: typed, results: results)
            }
        }
    }
}

/// What a multisig transaction does: worked out from the transaction itself, never from what was typed.
private struct MultisigSummary: View {
    let transaction: MultisigTransaction
    let walletLabel: String
    var recipientName: String?

    var body: some View {
        let payments = transaction.payments
        let sent = payments.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text(payments.isEmpty ? "Moving inside this wallet" : "You're sending")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Text(verbatim: "\(KaspaUnit.plain(payments.isEmpty ? transaction.totalOut : sent)) \(KaspaUnit.symbol)")
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(payments.enumerated()), id: \.offset) { index, payment in
                    SendReviewParty(label: "To", address: payment.address, name: index == 0 ? recipientName : nil, isRecipient: true)
                    if payments.count > 1 { line("Amount", payment.amount) }
                    Divider()
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("From").foregroundColor(.secondary)
                    Spacer(minLength: 12)
                    Text(verbatim: walletLabel)
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                    MultisigPolicyTag(group: transaction.group)
                }
                if transaction.change > 0 {
                    Divider()
                    line("Change, back to this wallet", transaction.change)
                }
                Divider()
                line("Network Fee", transaction.fee)
                // someone else's request can ask for any fee
                if transaction.fee > 100_000_000 {
                    Label("That's a very high fee. Check with whoever made this before you sign.", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note = payments.lazy.compactMap({ InheritanceManager.shared.depositNote($0.address) }).first {
                    Text(verbatim: note)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !payments.isEmpty {
                    Divider()
                    line("Total", sent.addingSaturated(transaction.fee), bold: true)
                }
            }
            .font(.subheadline)
            .padding(14)
            .background(sendKaspaGlass(cornerRadius: 20))
        }
    }

    private func line(_ title: LocalizedStringKey, _ sompi: UInt64, bold: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(verbatim: "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)")
                .fontWeight(bold ? .semibold : .regular)
                .monospacedDigit()
        }
    }
}

@MainActor
enum MultisigSignText {
    static func progress(_ transaction: MultisigTransaction) -> String {
        String(format: AppLocalization.string("%lld of %lld signatures"), locale: AppLocalization.locale,
               Int64(min(transaction.signers.count, transaction.group.required)), Int64(transaction.group.required))
    }
}

// MARK: - Collecting signatures

/// One spend, from its first signature to the network. Each KasSigner scans the code, signs, and K reads its
/// answer; the next one sees a code with that signature in it. With enough of them, swipe up to send.
struct MultisigSignView: View {
    let spendId: UUID
    let walletId: UUID
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MultisigManager.shared
    @State private var scanning = false
    @State private var problem: String?
    /// Another signer added the last signature and sent it.
    @State private var sentElsewhere = false
    @State private var confirmsDelete = false
    @State private var isSending = false
    @State private var sendError: String?
    @State private var sent: SentTransaction?
    /// The transaction as it was when it went out: the spend leaves the list then.
    @State private var finished: (spend: MultisigSpend, transaction: MultisigTransaction)?

    private var current: (spend: MultisigSpend, transaction: MultisigTransaction)? {
        if let finished { return finished }
        guard let wallet = manager.wallet(walletId), let spend = manager.spends.first(where: { $0.id == spendId }),
              let transaction = try? manager.transaction(of: spend.kspt, group: wallet.group) else { return nil }
        return (spend, transaction)
    }

    var body: some View {
        Group {
            if let current {
                if current.transaction.isComplete { ready(current.spend, current.transaction) } else { collect(current.spend, current.transaction) }
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .sheet(isPresented: $scanning) {
            MultiFrameQRScannerView(isComplete: { KsptCodec.looksLikeKspt($0) }) { data in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { take(data) }
            }
        }
        .panelNotice("Couldn't Use That", $problem)
        .task {
            while !Task.isCancelled {
                // on the foreground beat, and nothing asked while K isn't active (audit 2026-12-10 L3)
                await ForegroundBeat.sleepUntilNextBeat(offset: 5)
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active,
                      finished == nil, !isSending, let now = current else { continue }
                if await manager.fate(of: now.transaction) == .sent, finished == nil, !isSending { sentElsewhere = true; return }
            }
        }
        .panelQuestion("Already Sent", note: "Another signer has sent this transaction.", isPresented: $sentElsewhere, choices: [
            .init(title: "OK", icon: "checkmark") {
                if let current { manager.drop(current.transaction, of: walletId) }
                dismiss()
            },
        ])
        .panelQuestion(
            "Delete This Transaction?", note: "It's removed from this phone. A cosigner who has a copy with enough signatures could still send it.",
            isPresented: $confirmsDelete,
            choices: [
                .init(title: "Delete", icon: "trash", isDestructive: true) {
                    if let spend = current?.spend { manager.delete(spend) }
                    dismiss()
                },
                .init(title: "Keep", icon: "tray.and.arrow.down"),
            ]
        )
    }

    private func collect(_ spend: MultisigSpend, _ transaction: MultisigTransaction) -> some View {
        let signers = transaction.signers
        let isAllMine = manager.wallet(walletId)?.isAllMine == true
        // Back keeps it, waiting on the wallet's screen; Delete asks first
        return SendStepScreen(title: Text("Sign with KasSigner"), onBack: { dismiss() }, onCancel: { confirmsDelete = true },
                              continueTitle: "Scan Signed Transaction", canContinue: true) {
            scanning = true
        } content: {
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 10) {
                        Text(verbatim: MultisigSignText.progress(transaction)).font(.title3.weight(.bold))
                        signerDots(signers.count, of: transaction.group.required)
                    }
                    .padding(.top, 6)
                    AnimatedQRDisplayView(frames: QrFrameChunker.V11.display(spend.kspt, format: QrFrameChunker.V11.formatKspt),
                                          frameDelaySeconds: QrFrameChunker.V11.seconds, displaySize: 270)
                    MultisigSteps(steps: [
                        signers.isEmpty ? "Scan this code with a KasSigner."
                            : isAllMine ? "Pick the next seed on your KasSigner, then scan this code. It has the signatures so far."
                            : "Scan this code with the next KasSigner, or with the next seed on the same one. It has the signatures so far.",
                        "Check the amount and the address on its screen, and sign.",
                        "Tap Scan Signed Transaction below and read the code it shows.",
                    ])
                    MultisigNote(text: "If it says No Descriptor, it has forgotten the wallet. Scan the code in the wallet's Keys with it, tap Load, then scan this one.")
                    if let wallet = manager.wallet(walletId) { cosigners(wallet, signers) }
                    if !isAllMine {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Signers Somewhere Else").font(.headline)
                            Text("Copy the transaction and paste it in your chat or group. They copy your message, open this wallet in their K, tap +, Paste Transaction, and sign. Then they copy it again and send it back, and you paste it here.")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 12) {
                                MultisigCopyButton(title: signers.isEmpty ? "Copy Transaction" : "Copy with Signatures",
                                                   text: MultisigText.request(spend.kspt, signatures: signers.count, of: transaction.group), isProminent: true)
                                MultisigButton(title: "Paste Reply", icon: "doc.on.clipboard") { take(MultisigText.kspt(in: UIPasteboard.general.string ?? "")) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    MultisigSummary(transaction: transaction, walletLabel: manager.sourceName(of: transaction, in: walletId), recipientName: spend.recipientName)
                    Text("You can leave this screen: the transaction waits in the wallet until it has every signature.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
    }

    private func signerDots(_ done: Int, of needed: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<needed, id: \.self) { index in
                Capsule()
                    .fill(index < done ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 44, height: 6)
            }
        }
        .accessibilityHidden(true)
    }

    private func cosigners(_ wallet: MultisigWallet, _ signers: Set<Int>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(0..<wallet.group.total, id: \.self) { position in
                HStack(spacing: 10) {
                    Image(systemName: signers.contains(position) ? "checkmark.seal.fill" : "circle.dashed")
                        .foregroundColor(signers.contains(position) ? .green : .secondary)
                    Text(verbatim: wallet.cosignerName(position)).font(.subheadline).lineLimit(1)
                    Spacer(minLength: 8)
                    if signers.contains(position) {
                        Text("Signed").font(.caption.weight(.semibold)).foregroundColor(.green)
                    } else {
                        Text("Not Signed Yet").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(14)
        .background(glassBackground(cornerRadius: 16))
    }

    private func ready(_ spend: MultisigSpend, _ transaction: MultisigTransaction) -> some View {
        SwipeUpToSendScrollView(
            screenTitle: "Send from Multisig", onCancel: { confirmsDelete = true }, onBack: { dismiss() }, title: "Swipe up to Send",
            isBusy: isSending, isEnabled: !isSending && sent == nil,
            amountSompi: transaction.payments.isEmpty ? nil : transaction.payments.reduce(UInt64(0)) { $0.addingSaturated($1.amount) },
            recipient: spend.recipientName ?? transaction.payments.first?.address,
            sent: sent, failureMessage: sendError, onDone: { dismiss() },
            action: { send(spend, transaction) }
        ) {
            VStack(spacing: 18) {
                Label(MultisigSignText.progress(transaction), systemImage: "checkmark.seal.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.green)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.green.opacity(0.12)))
                    .padding(.top, 8)
                MultisigSummary(transaction: transaction, walletLabel: manager.sourceName(of: transaction, in: walletId), recipientName: spend.recipientName)
                Text("Nothing can change now: this is the transaction the KasSigners signed.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .interactiveDismissDisabled(isSending)
    }

    private func take(_ kspt: Data?) {
        guard let current, let wallet = manager.wallet(walletId) else { return }
        do {
            guard let kspt else { throw MultisigTransaction.Failure.notARequest }
            let merged = try current.transaction.adding(MultisigTransaction(kspt: kspt, group: wallet.group))
            try manager.replace(current.spend, with: merged)
            Haptics.success()
        } catch {
            Haptics.error()
            problem = UserFacingError.message(for: error)
        }
    }

    private func send(_ spend: MultisigSpend, _ transaction: MultisigTransaction) {
        isSending = true
        sendError = nil
        finished = (spend, transaction)
        Task {
            do {
                let txId = try await manager.send(spend)
                sent = SentTransaction(txId: txId)
            } catch {
                sendError = UserFacingError.message(for: error)
                finished = nil
            }
            isSending = false
        }
    }
}
