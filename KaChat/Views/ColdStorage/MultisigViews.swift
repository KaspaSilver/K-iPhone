import SwiftUI
import UIKit

// KasSigner multisig in Cold Storage (owner, 2026-12-03): a wallet that moves only when M of its N KasSigners
// sign. K holds the group's public keys, shows its addresses, builds a spend and collects the signatures one
// KasSigner at a time, here or from a cosigner somewhere else (the request copied as text).

// MARK: - Its card on the Cold Storage list

struct MultisigWalletCard: View {
    let wallet: MultisigWallet
    let sompi: UInt64?
    let waiting: Int
    let onShowDescriptor: () -> Void
    let onToggleAlerts: () -> Void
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
                    Image(systemName: "person.2.badge.key.fill")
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
                    Button(action: onRemove) {
                        Image(systemName: "trash")
                            .font(.scaled(size: 16, weight: .semibold))
                            .foregroundColor(.red)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Remove Account"))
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
                    AddressCardActionButton(title: "Keys", systemImage: "key.horizontal", action: onShowDescriptor)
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
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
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

// MARK: - Creating or importing one

/// Make a multisig wallet from its cosigners' keys, or bring one in from its descriptor. Both end on the same
/// check: its first address, read on every KasSigner before any Kaspa goes there.
struct MultisigSetupView: View {
    /// A descriptor scanned or pasted on the Cold Storage screen: straight to whose key is whose.
    var group: MultisigGroup? = nil
    /// The key its sender says is this person's: only picked to start with, and only here.
    var suggestedOwn: String? = nil
    let onAdded: (MultisigWallet) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MultisigManager.shared

    private enum Step: Int { case start, policy, keys, yours, check }
    @State private var step: Step = .start
    @State private var forward = true
    @State private var required = 2
    @State private var total = 3
    /// This person's own key, and the others' as added.
    @State private var mine: String?
    @State private var others: [String] = []
    private var keys: [String] { (mine.map { [$0] } ?? []) + others }
    @State private var imported: MultisigGroup?
    @State private var ownKpub: String?
    @State private var scanning = false
    @State private var problem: String?
    /// A bare kpub was read: KasSigner's two look the same, so which screen it came from is asked.
    @State private var unconfirmedKey: String?
    /// The key being read is this person's, for a cosigner making the wallet somewhere else.
    @State private var sharesKey = false
    @State private var sharedKey: String?
    @State private var picksChat = false
    /// The chat the keys came from: the wallet's signers talk there.
    @State private var keysChat: MultisigChat?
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
            case .keys: keysStep.transition(slide)
            case .yours: yours.transition(slide)
            case .check: check.transition(slide)
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .interactiveDismissDisabled(step.rawValue > Step.policy.rawValue)
        .onAppear {
            guard let group, imported == nil else { return }
            imported = group
            ownKpub = manager.ownKey(in: group) ?? suggestedOwn
            step = .yours
        }
        .sheet(isPresented: $scanning) {
            MultiFrameQRScannerView(
                formats: [QrFrameChunker.V11.formatKpub, QrFrameChunker.V11.formatDescriptor],
                isComplete: { data in if case .success = MultisigImport.read(data) { return true } else { return false } },
                onComplete: { take(MultisigImport.read($0)) }
            )
        }
        .alert("Couldn't Use That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
        .sheet(isPresented: Binding(get: { sharedKey != nil }, set: { if !$0 { sharedKey = nil } })) {
            if let sharedKey { MultisigSendInChatView(message: .key(sharedKey)) {
                manager.rememberOwnKey(sharedKey)
                dismiss()
            } }
        }
        .sheet(isPresented: $picksChat) { MultisigKeysFromChatView { addKeys(from: $0) } }
        .alert("Is This the Multisig Key?", isPresented: Binding(get: { unconfirmedKey != nil }, set: { if !$0 { unconfirmedKey = nil } })) {
            Button("Yes, kpub Multisig QR") {
                if let unconfirmedKey { add(unconfirmedKey) }
                unconfirmedKey = nil
            }
            Button("Cancel", role: .cancel) { unconfirmedKey = nil }
        } message: {
            Text("KasSigner has two keys that look the same. It must come from Seeds, Export, Watch-Only, kpub Multisig QR. The other one, kpub as QR, would make a wallet nobody can ever spend from.")
        }
    }

    private var slide: AnyTransition {
        .asymmetric(insertion: .move(edge: forward ? .trailing : .leading), removal: .move(edge: forward ? .leading : .trailing))
    }

    private func go(_ next: Step) {
        dismissSystemKeyboard()
        forward = next.rawValue > step.rawValue
        DispatchQueue.main.async { withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = next } }
    }

    // MARK: Steps

    private var start: some View {
        StepChoiceSheet(title: "Multisig", question: "What would you like to do?") {
            ActionSheetRow(title: "Create a Multisig Wallet", subtitle: "Several KasSigners share one wallet, and it takes more than one of them to spend.",
                           systemImage: "plus") {
                sharesKey = false
                go(.policy)
            }
            ActionSheetRow(title: "Scan a Multisig Wallet", subtitle: "Scan its descriptor from a KasSigner, or from another phone with K.",
                           systemImage: "qrcode.viewfinder") {
                sharesKey = false
                scanning = true
            }
            ActionSheetRow(title: "Paste a Multisig Wallet", subtitle: "Paste the descriptor you saved when it was made.",
                           systemImage: "doc.on.clipboard") {
                sharesKey = false
                paste()
            }
            ActionSheetRow(title: "Send My Key in Chat", subtitle: "Someone else is making the wallet somewhere else. Scan kpub Multisig QR on your KasSigner and K sends it to them.",
                           systemImage: "bubble.left.and.bubble.right") {
                sharesKey = true
                scanning = true
            }
        }
    }

    private var policy: some View {
        SendStepScreen(title: Text("Create Multisig"), onBack: { go(.start) }, onCancel: { dismiss() }, canContinue: true) {
            // fewer keys than already added: the last ones go
            others = Array(others.prefix(total - 1))
            go(.keys)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SendStepQuestion(text: "How many have to sign?")
                    counter("KasSigners in the Wallet", value: total, range: 2...MultisigGroup.maxKeys) {
                        total = $0
                        required = min(required, $0)
                    }
                    counter("Signatures to Send", value: required, range: 1...total) { required = $0 }
                    Text(verbatim: explanation)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    note("Every KasSigner needs v1.1 or later, with its own seed words, backed up.", icon: "info.circle")
                }
                .padding(20)
            }
        }
    }

    private var explanation: String {
        let spare = total - required
        if required == 1 {
            return AppLocalization.string("Any one of these KasSigners can send. Losing one doesn't lose the Kaspa, but anyone who gets one can take it.")
        }
        if spare == 0 {
            return AppLocalization.string("Every KasSigner has to sign. If one is lost, with its seed words, the Kaspa is lost too.")
        }
        return String(format: AppLocalization.string("Any %lld of the %lld can send. You can lose %lld and still reach your Kaspa, and one stolen KasSigner can't take it."),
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
        SendStepScreen(title: Text("Create Multisig"), onBack: { go(.policy) }, onCancel: { dismiss() }, canContinue: mine != nil && keys.count == total) {
            do {
                _ = try MultisigGroup(required: required, kpubs: keys)
                ownKpub = mine
                go(.check)
            } catch {
                problem = UserFacingError.message(for: error)
            }
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Add each KasSigner's key")
                    Text("On the KasSigner: Seeds, Export, Watch-Only, then kpub Multisig QR. Start with your own.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(0..<total, id: \.self) { keyRow($0) }
                    if keys.count < total {
                        HStack(spacing: 12) {
                            wideButton("Scan Key", icon: "qrcode.viewfinder") { scanning = true }
                            wideButton("Paste Key", icon: "doc.on.clipboard") { paste() }
                        }
                        .padding(.top, 4)
                        wideButton("Keys from a Chat", icon: "bubble.left.and.bubble.right") { picksChat = true }
                    }
                    note("Cosigners somewhere else? Make a group chat with all of them. Each one taps Cold Storage, Multisig Wallet, Send My Key in Chat, and picks the group. Then Keys from a Chat adds them all.", icon: "person.3")
                    note("These are public keys: they show the wallet's addresses but can't spend.", icon: "eye")
                }
                .padding(20)
            }
        }
    }

    private func keyRow(_ index: Int) -> some View {
        let key = index == 0 ? mine : (index <= others.count ? others[index - 1] : nil)
        return HStack(spacing: 12) {
            Image(systemName: key != nil ? "checkmark.circle.fill" : "circle.dashed")
                .font(.title3)
                .foregroundColor(key != nil ? .accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: index == 0 ? AppLocalization.string("Your KasSigner")
                     : String(format: AppLocalization.string("KasSigner %lld"), locale: AppLocalization.locale, Int64(index + 1)))
                    .font(.subheadline.weight(.semibold))
                if let key {
                    Text(verbatim: MultisigText.shortKey(key))
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
            if key != nil {
                Button {
                    Haptics.impact(.light)
                    // yours gone leaves its own place empty: the next one added is yours again
                    if index == 0 { mine = nil } else { others.remove(at: index - 1) }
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

    private var yours: some View {
        SendStepScreen(title: Text("Add Multisig"), onBack: group == nil ? { imported = nil; go(.start) } : nil, onCancel: { dismiss() }, canContinue: true) {
            go(.check)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Which key is yours?")
                    Text("Each cosigner receives on their own addresses, so two people never hand out the same one. Skip this if none of them is yours.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let imported {
                        MultisigPolicyTag(group: imported)
                        ForEach(Array(imported.kpubs.enumerated()), id: \.element) { position, kpub in
                            Button {
                                Haptics.selection()
                                ownKpub = ownKpub == kpub ? nil : kpub
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: ownKpub == kpub ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundColor(ownKpub == kpub ? .accentColor : .secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: String(format: AppLocalization.string("Cosigner %lld"), locale: AppLocalization.locale, Int64(position)))
                                            .font(.subheadline.weight(.semibold))
                                        Text(verbatim: MultisigText.shortKey(kpub))
                                            .font(.caption.monospaced())
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(14)
                                .background(glassBackground(cornerRadius: 16))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(20)
            }
        }
    }

    private var check: some View {
        let group = madeGroup
        let position = group.flatMap { group in ownKpub.flatMap { group.position(of: $0) } }
        let place = MultisigPlace(cosigner: UInt32(position ?? 0), chain: MultisigPlace.receive, index: 0)
        let address = group.flatMap { try? $0.address(at: place) }
        return SendStepScreen(title: Text("Check the Address"), onBack: { go(imported == nil ? .keys : .yours) }, onCancel: { dismiss() },
                              continueTitle: "The Addresses Match", canContinue: address != nil) {
            guard let group else { return }
            Haptics.success()
            let wallet = manager.add(group, label: name, ownPosition: position)
            if let own = ownKpub { manager.rememberOwnKey(own) }
            if let keysChat { manager.link(wallet.id, to: keysChat) }
            onAdded(wallet)
            dismiss()
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Does every KasSigner show this address?")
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
                        Text("On each KasSigner, scan this code from Home and tap Load, then open Tools, Multisig, Multisig Address. It must show the same address before you send anything here.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        AnimatedQRDisplayView(frames: QrFrameChunker.V11.display(Data(group.descriptor.utf8), format: QrFrameChunker.V11.formatDescriptor),
                                              frameDelaySeconds: QrFrameChunker.V11.seconds, displaySize: 230)
                            .frame(maxWidth: .infinity)
                    }
                    if imported == nil {
                        note("A cosigner somewhere else? Once it's added, open it, tap the key button and send it to them in a chat. Their K has them check an address too.", icon: "bubble.left.and.bubble.right")
                    }
                    Text("Name").font(.headline)
                    TextField(manager.nextLabel, text: $name)
                        .focused($nameFocused)
                        .submitLabel(.done)
                        .padding(14)
                        .background(glassBackground(cornerRadius: 16))
                    note("Back up the descriptor with your seed words. Your words alone can't find this wallet: its addresses need every cosigner's key. Keys, on the wallet, shows it any time.",
                         icon: "exclamationmark.triangle.fill", color: .orange)
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    // MARK: Pieces

    private func wideButton(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.black)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Capsule().fill(Color.accentColor))
        }
        .buttonStyle(.plain)
    }

    private func note(_ text: LocalizedStringKey, icon: String, color: Color = .secondary) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: icon).foregroundColor(color)
        }
        .font(.footnote)
        .foregroundColor(.secondary)
    }

    // MARK: Taking keys

    private func paste() {
        take(MultisigImport.read(UIPasteboard.general.string ?? ""))
    }

    private func take(_ read: Result<MultisigImport, MultisigGroup.GroupError>) {
        switch read {
        case .success(.group(let group)):
            imported = group
            ownKpub = manager.ownKey(in: group)
            go(.yours)
        case .success(.key(let kpub, let marked)):
            guard step == .keys || sharesKey else {
                fail(AppLocalization.string("That's one KasSigner's key, not a whole wallet. Create a Multisig Wallet to put keys together."))
                return
            }
            // an account K already watches with this key is a single-key one: certainly the wrong kpub
            if ColdStorageManager.shared.accounts.contains(where: { $0.kpubString == kpub }) {
                fail(MultisigGroup.GroupError.notACosignerKey.localizedDescription)
            } else if marked {
                add(kpub)
            } else {
                // once the scanner is down
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { unconfirmedKey = kpub }
            }
        case .failure(let error):
            fail(error.localizedDescription)
        }
    }

    private func addKeys(from chat: MultisigChat) {
        let posted = chat.keys
        // the first is taken as this person's, so it has to be
        var own = mine
        if own == nil {
            own = posted.first(where: { $0.posted.isOutgoing || manager.isOwnKey($0.kpub) })?.kpub
            guard own != nil else {
                fail(AppLocalization.string("Add your own KasSigner's key first, then the others from the chat."))
                return
            }
        }
        let more = posted.map(\.kpub).filter { kpub in
            kpub != own && !others.contains(kpub) && !ColdStorageManager.shared.accounts.contains { $0.kpubString == kpub }
        }
        guard 1 + others.count + more.count <= total else {
            fail(String(format: AppLocalization.string("There are more keys in that chat than the %lld this wallet takes. Go back and change the number, or paste the ones you want."),
                        locale: AppLocalization.locale, Int64(total)))
            return
        }
        mine = own
        others += more
        keysChat = chat
        Haptics.success()
    }

    private func add(_ kpub: String) {
        if sharesKey {
            // once the scanner or the question is down
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { sharedKey = kpub }
            return
        }
        guard keys.count < total else { return }
        // each against every one already there
        if keys.contains(where: { (try? MultisigGroup(required: 1, kpubs: [$0, kpub])) == nil }) {
            fail(MultisigGroup.GroupError.repeatedKey.localizedDescription)
            return
        }
        Haptics.success()
        if mine == nil { mine = kpub } else { others.append(kpub) }
    }

    private func fail(_ message: String) {
        Haptics.error()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { problem = message }
    }
}

enum MultisigText {
    static func shortKey(_ kpub: String) -> String { "\(kpub.prefix(10))…\(kpub.suffix(8))" }
}

/// The person behind a key, or a plus where nobody is named yet.
struct MultisigSignerPicture: View {
    let wallet: MultisigWallet
    let position: Int
    let size: CGFloat

    var body: some View {
        if let address = position == wallet.ownPosition ? WalletManager.shared.currentWallet?.publicAddress : wallet.people[position] {
            KNSAvatarView(avatarURLString: nil, fallbackText: wallet.cosignerName(position), size: size, contactAddress: address)
        } else {
            Image(systemName: "person.badge.plus")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.accentColor.opacity(0.18)))
        }
    }
}

// MARK: - Keys: the descriptor and who is who

struct MultisigKeysView: View {
    let walletId: UUID
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MultisigManager.shared
    @State private var names: [Int: String] = [:]
    @State private var copied = false
    @State private var sendsInChat = false
    @State private var naming: Naming?
    private struct Naming: Identifiable { let id: Int }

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
                        Button {
                            UIPasteboard.general.setItems([["public.utf8-plain-text": wallet.group.descriptor]], options: [.expirationDate: Date().addingTimeInterval(300)])
                            Haptics.success()
                            copied = true
                        } label: {
                            Label(copied ? "Copied" : "Copy Descriptor", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.black)
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(Capsule().fill(Color.accentColor))
                        }
                        .buttonStyle(.plain)
                        Button { sendsInChat = true } label: {
                            Label("Send to the Signers in Chat", systemImage: "bubble.left.and.bubble.right")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.accentColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                        }
                        .buttonStyle(.plain)
                        .sheet(isPresented: $sendsInChat) { MultisigSendInChatView(message: .wallet(wallet.group), walletId: walletId) }
                        Label {
                            Text("Keep it with your seed words: without it they can't find this wallet. It can't spend, but whoever has it sees every address.")
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        }
                        .font(.footnote)
                        .foregroundColor(.secondary)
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
        .sheet(item: $naming, onDismiss: { names = manager.wallet(walletId)?.names ?? [:] }) {
            MultisigPersonPicker(walletId: walletId, position: $0.id)
        }
        .onAppear { names = manager.wallet(walletId)?.names ?? [:] }
        .onDisappear { saveNames() }
    }

    private func cosigners(_ wallet: MultisigWallet) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Signers").font(.headline)
            Text("Tap a picture to say who holds each key. Everyone in the signers' chat then sees whose turn it is.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(wallet.group.kpubs.enumerated()), id: \.element) { position, kpub in
                HStack(spacing: 12) {
                    Button {
                        saveNames()
                        naming = Naming(id: position)
                    } label: {
                        MultisigSignerPicture(wallet: wallet, position: position, size: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Who holds this key?"))
                    VStack(alignment: .leading, spacing: 3) {
                        // a person's own name isn't a hint to type over
                        TextField("", text: Binding(get: { names[position] ?? "" }, set: { names[position] = $0 }),
                                  prompt: Text(verbatim: wallet.cosignerName(position))
                                    .foregroundColor(wallet.people[position] == nil && wallet.ownPosition != position ? .secondary : .primary))
                            .font(.subheadline.weight(.semibold))
                            .submitLabel(.done)
                        Text(verbatim: MultisigText.shortKey(kpub))
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                    Button {
                        Haptics.selection()
                        saveNames()
                        manager.update(walletId) { $0.ownPosition = $0.ownPosition == position ? nil : position }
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

struct MultisigWalletView: View {
    let walletId: UUID
    @ObservedObject private var manager = MultisigManager.shared
    @Environment(\.dismiss) private var dismiss

    private struct Shown: Identifiable {
        let place: MultisigPlace
        let address: String
        let sompi: UInt64
        var id: String { address }
    }

    @State private var shown: [Shown] = []
    @State private var receiving: MultisigPlace?
    @State private var isPreparingReceive = false
    @State private var showsSend = false
    @State private var showsKeys = false
    @State private var signing: MultisigSpend?
    @State private var showsTake = false
    @State private var scanning = false
    @State private var problem: String?
    @State private var toast: String?

    private var sompi: UInt64? { manager.balances[walletId] }

    var body: some View {
        List {
            if let wallet = manager.wallet(walletId) {
                Group {
                    if let sompi {
                        KaspaAddressBalanceCard(label: AppLocalization.string("Total Balance"), sompi: sompi)
                    } else {
                        AddressBalanceCard(label: AppLocalization.string("Total Balance"), amount: "-- \(KaspaUnit.symbol)", detail: nil)
                    }
                    HStack(spacing: 12) {
                        actionButton("Send", icon: "arrow.up", enabled: (sompi ?? 0) > 0) { showsSend = true }
                        actionButton("Receive", icon: "arrow.down", enabled: !isPreparingReceive) { receive() }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                if (0..<wallet.group.total).contains(where: { $0 != wallet.ownPosition && wallet.people[$0] == nil && wallet.names[$0, default: ""].isEmpty }) {
                    ActionSheetRow(title: "Name the Signers", subtitle: "Say who holds each key, so everyone sees whose turn it is to sign.",
                                   systemImage: "person.badge.plus") { showsKeys = true }
                        .cardRow()
                }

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

                header("Addresses")
                ForEach(shown) { row($0, wallet: wallet).cardRow() }
            }
        }
        .listStyle(.plain)
        .refreshable { await load(deep: true) }
        .navigationTitle(manager.wallet(walletId)?.label ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button { showsTake = true } label: { Image(systemName: "signature") }
                    .accessibilityLabel(Text("Sign a Request"))
                Button { showsKeys = true } label: { Image(systemName: "key.horizontal") }
                    .accessibilityLabel(Text("Keys"))
            }
        }
        .toast(message: toast)
        .task { await load() }
        .onChange(of: manager.wallet(walletId)) { wallet in
            if wallet == nil { dismiss() } else { Task { await show() } }
        }
        .sheet(item: Binding(get: { receiving.map(ReceiveTarget.init) }, set: { receiving = $0?.place })) { target in
            MultisigReceiveView(walletId: walletId, place: target.place)
        }
        .sheet(isPresented: $showsSend) {
            MultisigSendView(walletId: walletId) { signing = $0 }
        }
        .sheet(isPresented: $showsKeys) { MultisigKeysView(walletId: walletId) }
        .sheet(item: $signing, onDismiss: { Task { await load() } }) { MultisigSignView(spendId: $0.id, walletId: walletId) }
        .sheet(isPresented: $showsTake) {
            VStack(spacing: 12) {
                VStack(spacing: 4) {
                    Text("Sign a Request").font(.headline)
                    Text("A cosigner made a transaction on another phone and it needs your signature.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 20)
                ActionSheetRow(title: "Scan Request", subtitle: "Point the camera at the code on their phone.", systemImage: "qrcode.viewfinder") {
                    showsTake = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { scanning = true }
                }
                ActionSheetRow(title: "Paste Request", subtitle: "They sent it to you as text.", systemImage: "doc.on.clipboard") {
                    showsTake = false
                    let text = UIPasteboard.general.string ?? ""
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        take(MultisigManager.kspt(fromText: text))
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .fittedSheetDetent(estimate: 270)
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $scanning) {
            MultiFrameQRScannerView(isComplete: { KsptCodec.looksLikeKspt($0) }) { data in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { take(data) }
            }
        }
        .alert("Couldn't Use That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
    }

    private struct ReceiveTarget: Identifiable {
        let place: MultisigPlace
        var id: MultisigPlace { place }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline)
            .padding(.top, 10)
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func actionButton(_ title: LocalizedStringKey, icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundColor(.black)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(Capsule().fill(Color.accentColor))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private func row(_ item: Shown, wallet: MultisigWallet) -> some View {
        Button {
            Haptics.impact(.light)
            if item.place.chain == MultisigPlace.receive { receiving = item.place } else { copy(item.address) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: name(of: item.place, in: wallet)).font(.subheadline.weight(.semibold))
                    Text(verbatim: "\(item.address.prefix(14))…\(item.address.suffix(8))")
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Text(verbatim: ManagedAddressCardAmount.kas(item.sompi))
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(item.sompi > 0 ? .primary : .secondary)
                    .monospacedDigit()
            }
            .padding(14)
            .background(glassBackground(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func name(of place: MultisigPlace, in wallet: MultisigWallet) -> String {
        let label = String(format: AppLocalization.string(place.chain == MultisigPlace.receive ? "Address #%lld" : "Change #%lld"),
                           locale: AppLocalization.locale, Int64(place.index))
        return place.cosigner == wallet.branch ? label : "\(wallet.cosignerName(Int(place.cosigner))) · \(label)"
    }

    private func copy(_ address: String) {
        UIPasteboard.general.string = address
        Haptics.success()
        toast = address.addressCopiedToastText
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { toast = nil }
    }

    /// The addresses handed out here, and any other that holds Kaspa.
    private func show() async {
        guard let wallet = manager.wallet(walletId) else { return }
        let held = (manager.coins[walletId] ?? []).reduce(into: [MultisigPlace: UInt64]()) { $0[$1.place, default: 0] = ($0[$1.place] ?? 0).addingSaturated($1.utxo.amount) }
        let own = (0...wallet.lastReceive).map { MultisigPlace(cosigner: wallet.branch, chain: MultisigPlace.receive, index: $0) }
        let places = Set(own).union(held.keys)
        let group = wallet.group
        shown = await Task.detached(priority: .userInitiated) {
            places.compactMap { place in (try? group.address(at: place)).map { Shown(place: place, address: $0, sompi: held[place] ?? 0) } }
                .sorted { a, b in
                    if (a.sompi > 0) != (b.sompi > 0) { return a.sompi > 0 }
                    if a.place.cosigner != b.place.cosigner { return a.place.cosigner < b.place.cosigner }
                    if a.place.chain != b.place.chain { return a.place.chain < b.place.chain }
                    return a.place.index > b.place.index
                }
        }.value
    }

    private func load(deep: Bool = false) async {
        await show()
        await manager.refresh(walletId, deep: deep)
        await show()
    }

    private func receive() {
        isPreparingReceive = true
        Task {
            receiving = await manager.freshReceivePlace(for: walletId)
            isPreparingReceive = false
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
        let transaction = try? MultisigTransaction(kspt: spend.kspt, group: wallet.group)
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
                        Text(verbatim: "\(KaspaUnit.plain(transaction.payments.reduce(0) { $0.addingSaturated($1.amount) })) \(KaspaUnit.symbol)")
                            .font(.subheadline.weight(.semibold))
                        Text(verbatim: MultisigManager.shared.gone.contains(spend.id) ? AppLocalization.string("Already sent, or its Kaspa was spent")
                             : transaction.isComplete ? AppLocalization.string("Signed, ready to send") : MultisigSignText.progress(transaction))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundColor(.secondary)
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
                    addressLabel: "\(wallet.label) · \(String(format: AppLocalization.string("Address #%lld"), locale: AppLocalization.locale, Int64(place.index)))",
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
    @State private var isBuilding = false
    @State private var built: MultisigTransaction?
    /// Who it was built for: what's typed can change while it's being made.
    @State private var builtName: String?
    @State private var buildTask: Task<Void, Never>?
    /// The amount is all of it: worked out again when the fee speed changes.
    @State private var usedMax = false
    @State private var maxFailed = false
    @State private var problem: String?

    private var address: String? {
        if let address = resolved?.address { return address }
        let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return KaspaAddress.isValidOnActiveNetwork(typed) ? typed : nil
    }
    private var sompi: UInt64? { KaspaUnit.sompi(fromUserText: amountText).flatMap { $0 > 0 ? $0 : nil } }
    private var available: UInt64 { manager.balances[walletId] ?? 0 }
    private var label: String { manager.wallet(walletId)?.label ?? "" }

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
            .task { rate = await ColdStorageSendEngine.fetchQuotedFeeRateSompiPerGram() }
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
        SendStepScreen(title: Text("Send from Multisig"), onCancel: { dismiss() }, canContinue: address != nil && !isResolving) { go(.amount) } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Who are you sending to?")
                    SendRecipientCard(
                        input: $input, isResolving: isResolving, resolvedAddress: resolved?.address, resolvedName: resolved?.display,
                        lookupError: lookupError, isValidAddress: address != nil && resolved == nil, onScan: { scanning = true },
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
                       continueTitle: isBuilding ? "Building the transaction…" : "Sign with KasSigner", canContinue: built != nil && !isBuilding) {
            guard let built else { return }
            do {
                let spend = try manager.keep(built, for: walletId, recipientName: builtName)
                Haptics.success()
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { onBuilt(spend) }
            } catch {
                problem = UserFacingError.message(for: error)
            }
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

    private func setMax() {
        guard let address else { return }
        isEstimatingMax = true
        maxFailed = false
        Task {
            do {
                let most = try await manager.maxAmount(walletId, to: address, rate: rate * tier.multiplier)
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
                    amount = try await manager.maxAmount(walletId, to: address, rate: speed)
                    guard !Task.isCancelled else { return }
                    amountText = fiat.setMaxSompi(amount, priceInCurrency: portfolio.currentPriceUsd)
                }
                let made = try await manager.build(walletId, to: address, amount: amount, rate: speed)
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
                    Text(verbatim: walletLabel).fontWeight(.semibold)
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
    /// Whose turn it is: "Your turn to sign.", "Ana's turn to sign.", "Ana or Bob can sign next."
    static func turn(_ transaction: MultisigTransaction, in wallet: MultisigWallet) -> (text: String, isMine: Bool) {
        if transaction.isComplete { return (AppLocalization.string("Ready. Tap to send it."), true) }
        let left = (0..<wallet.group.total).filter { !transaction.signers.contains($0) }
        let mine = wallet.ownPosition.map(left.contains) ?? false
        let names = left.filter { $0 != wallet.ownPosition }.map { wallet.cosignerName($0) }
        // as many left as needed: each of them has to
        let all = left.count <= wallet.group.required - transaction.signers.count
        if mine, names.isEmpty { return (AppLocalization.string("Your turn to sign."), true) }
        if !mine, names.count == 1 { return (String(format: AppLocalization.string("%@'s turn to sign."), names[0]), false) }
        let joined = join(names, all ? AppLocalization.string("%@ and %@") : AppLocalization.string("%@ or %@"))
        switch (mine, all) {
        case (true, true): return (String(format: AppLocalization.string("Your turn to sign, and %@'s."), joined), true)
        case (true, false) where names.count > 1: return (AppLocalization.string("Your turn, or another signer's."), true)
        case (true, false): return (String(format: AppLocalization.string("Your turn, or %@'s."), joined), true)
        case (false, true): return (String(format: AppLocalization.string("Waiting for %@."), joined), false)
        case (false, false): return (String(format: AppLocalization.string("%@ can sign next."), joined), false)
        }
    }

    private static func join(_ names: [String], _ last: String) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return String(format: last, names.dropLast().joined(separator: ", "), names[names.count - 1])
    }

    /// "Ana, Bob": who has signed so far.
    static func signers(_ transaction: MultisigTransaction, in wallet: MultisigWallet) -> String? {
        let names = transaction.signers.sorted().map { position in
            position == wallet.ownPosition ? AppLocalization.string("You") : wallet.cosignerName(position)
        }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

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
    @State private var copied = false
    @State private var sendsInChat = false
    @State private var isSendingToChat = false
    /// Whose signatures the signers' chat has; none when the transaction isn't there.
    @State private var chatSigners: Set<Int>?
    @State private var confirmsDelete = false
    @State private var isSending = false
    @State private var sendError: String?
    @State private var sent: SentTransaction?
    /// The transaction as it was when it went out: the spend leaves the list then.
    @State private var finished: (spend: MultisigSpend, transaction: MultisigTransaction)?

    private var current: (spend: MultisigSpend, transaction: MultisigTransaction)? {
        if let finished { return finished }
        guard let wallet = manager.wallet(walletId), let spend = manager.spends.first(where: { $0.id == spendId }),
              let transaction = try? MultisigTransaction(kspt: spend.kspt, group: wallet.group) else { return nil }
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
        // here, not in the collecting screen: the last signature arriving swaps that one out
        .sheet(isPresented: $sendsInChat) {
            if let kspt = current?.spend.kspt { MultisigSendInChatView(message: .request(kspt), walletId: walletId) }
        }
        .sheet(isPresented: $scanning) {
            MultiFrameQRScannerView(isComplete: { KsptCodec.looksLikeKspt($0) }) { data in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { take(data) }
            }
        }
        .alert("Couldn't Use That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
        .task {
            var round = 0
            while !Task.isCancelled {
                await gather()
                if round % 8 == 7 { await leaveIfSent() }
                round += 1
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
        .alert("Delete This Transaction?", isPresented: $confirmsDelete) {
            Button("Delete", role: .destructive) {
                if let spend = current?.spend { manager.delete(spend) }
                dismiss()
            }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("It's removed from this phone. A cosigner who has a copy with enough signatures could still send it.")
        }
    }

    private func collect(_ spend: MultisigSpend, _ transaction: MultisigTransaction) -> some View {
        let signers = transaction.signers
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
                    Text(signers.isEmpty
                         ? "Scan this with the first KasSigner. Check what it shows, sign, then scan the code it gives back."
                         : "Now scan this with another cosigner's KasSigner. It already has the signatures so far.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let wallet = manager.wallet(walletId) { cosigners(wallet, signers) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("A Cosigner Somewhere Else?").font(.headline)
                        Text("Send it in a group chat with every signer, or to one person. They tap it, sign with their KasSigner and send their signature back, and it's added here by itself.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    chatButtons(spend, transaction)
                    HStack(spacing: 12) {
                        smallButton(copied ? "Copied" : "Copy Request", icon: copied ? "checkmark" : "doc.on.doc") {
                            UIPasteboard.general.string = MultisigManager.text(of: spend.kspt)
                            Haptics.success()
                            copied = true
                        }
                        smallButton("Paste Reply", icon: "doc.on.clipboard") {
                            take(MultisigManager.kspt(fromText: UIPasteboard.general.string ?? ""))
                        }
                    }
                    MultisigSummary(transaction: transaction, walletLabel: manager.wallet(walletId)?.label ?? "", recipientName: spend.recipientName)
                    Text("You can leave this screen: the transaction waits in the wallet until it has every signature.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
        .onChange(of: spend.kspt) { _ in copied = false }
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
                    MultisigSignerPicture(wallet: wallet, position: position, size: 28)
                    Text(verbatim: wallet.cosignerName(position)).font(.subheadline).lineLimit(1)
                    Spacer(minLength: 8)
                    if signers.contains(position) {
                        Text("Signed").font(.caption.weight(.semibold)).foregroundColor(.green)
                    } else if position == wallet.ownPosition {
                        Text("Your Turn").font(.caption.weight(.semibold)).foregroundColor(.accentColor)
                    } else {
                        Text("Not Signed Yet").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(14)
        .background(glassBackground(cornerRadius: 16))
    }

    /// The signers' chat in one tap once it's known, else a pick.
    @ViewBuilder
    private func chatButtons(_ spend: MultisigSpend, _ transaction: MultisigTransaction) -> some View {
        if let chat = manager.wallet(walletId)?.chat, let name = chat.name {
            let isThere = chatSigners.map { $0.isSuperset(of: transaction.signers) } ?? false
            Button { send(spend, to: chat) } label: {
                Label {
                    Text(verbatim: String(format: AppLocalization.string(isThere ? "In %@" : chatSigners == nil ? "Send to %@" : "Send the New Signature to %@"), name))
                } icon: {
                    if isSendingToChat { ProgressView().tint(.black) } else { Image(systemName: isThere ? "checkmark" : "paperplane.fill") }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundColor(isThere ? .green : .black)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Capsule().fill(isThere ? Color.green.opacity(0.15) : Color.accentColor))
            }
            .buttonStyle(.plain)
            .disabled(isThere || isSendingToChat)
            smallButton("Another Chat", icon: "bubble.left.and.bubble.right") { sendsInChat = true }
        } else {
            smallButton("Send in Chat", icon: "bubble.left.and.bubble.right") { sendsInChat = true }
        }
    }

    private func send(_ spend: MultisigSpend, to chat: MultisigChat) {
        guard !isSendingToChat else { return }
        isSendingToChat = true
        Task {
            do {
                try await chat.send(.request(spend.kspt), people: manager.peopleToShare(walletId))
                Haptics.success()
                await gather()
            } catch {
                Haptics.error()
                problem = UserFacingError.message(for: error)
            }
            isSendingToChat = false
        }
    }

    /// Signatures posted in the signers' chat, added here.
    private func gather() async {
        guard finished == nil, let now = current, let chat = manager.wallet(walletId)?.chat else { return }
        let posted = await chat.gathered(now.transaction, walletId: walletId)
        chatSigners = posted?.signers
        // again: a reply may have been scanned meanwhile
        guard let posted, finished == nil, let current, let merged = try? current.transaction.adding(posted) else { return }
        try? manager.replace(current.spend, with: merged)
        Haptics.success()
    }

    /// Someone else may add the last signature and send it.
    private func leaveIfSent() async {
        guard finished == nil, !isSending, let now = current, await manager.fate(of: now.transaction) == .sent, finished == nil else { return }
        manager.drop(now.transaction, of: walletId)
        dismiss()
        try? await Task.sleep(nanoseconds: 600_000_000)
        MultisigChatRouter.shared.notice = .init(title: AppLocalization.string("Already Sent"),
                                                 message: AppLocalization.string("This transaction has enough signatures and has been sent."))
    }

    private func smallButton(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.accentColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Capsule().fill(Color.accentColor.opacity(0.18)))
        }
        .buttonStyle(.plain)
    }

    private func ready(_ spend: MultisigSpend, _ transaction: MultisigTransaction) -> some View {
        SwipeUpToSendScrollView(
            screenTitle: "Send from Multisig", onCancel: { confirmsDelete = true }, onBack: { dismiss() }, title: "Swipe up to Send",
            isBusy: isSending, isEnabled: !isSending && sent == nil,
            amountSompi: transaction.payments.isEmpty ? nil : transaction.payments.reduce(0) { $0.addingSaturated($1.amount) },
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
                MultisigSummary(transaction: transaction, walletLabel: manager.wallet(walletId)?.label ?? "", recipientName: spend.recipientName)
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
