import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// The Address Book (the Contacts tab): saved Kaspa addresses with a name and a note, per
// wallet. It replaced syncing with the phone's Contacts - see `AddressBookManager`.

/// Contacts, opened from Chats' top left (owner, 2026-12-02; a Kaspa Hub section before).
struct AddressBookView: View {
    /// Pushed from Chats: on that tab's stack, not one of its own.
    var embedded = false
    @ObservedObject private var book = AddressBookManager.shared
    @State private var search = ""
    @State private var showAdd = false
    @State private var showFileImporter = false
    @State private var exportFile: ExportedFile?
    @State private var toastMessage: String?
    @State private var toastStyle: ToastStyle = .success
    @State private var toastToken = UUID()
    /// Select, to delete several at once (owner, 2026-12-31), by entry id. What's picked stays picked while the search changes.
    @State private var editMode: EditMode = .inactive
    @State private var selected: Set<UUID> = []
    @State private var asksDelete = false

    private var shown: [AddressBookEntry] { book.search(search) }
    private var isSelecting: Bool { editMode == .active }
    /// The picked ones still saved.
    private var picked: [AddressBookEntry] { book.entries.filter { selected.contains($0.id) } }
    private var allShownPicked: Bool { !shown.isEmpty && shown.allSatisfy { selected.contains($0.id) } }

    /// A written export waiting for the share sheet.
    private struct ExportedFile: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    var body: some View {
        if embedded {
            page
        } else {
            NavigationStack { page }
        }
    }

    private var page: some View {
            VStack(spacing: 0) {
                PinnedListHeader(
                    title: "Contacts",
                    search: $search,
                    prompt: "Search names and addresses",
                    showsSearch: !book.entries.isEmpty
                )
                if book.entries.isEmpty {
                    emptyState
                } else {
                    List(selection: $selected) {
                        ForEach(shown) { entry in
                            Group {
                                // a link is dimmed while selecting, as if it couldn't be picked
                                if isSelecting {
                                    AddressBookRow(entry: entry)
                                } else {
                                    NavigationLink {
                                        AddressBookEntryDetail(address: entry.address)
                                    } label: {
                                        AddressBookRow(entry: entry)
                                    }
                                }
                            }
                            .tag(entry.id)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    book.remove(address: entry.address)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                .tint(.red)
                            }
                        }
                    }
                    .environment(\.editMode, $editMode)
                    .listStyle(.insetGrouped)
                    .scrollDismissesKeyboard(.immediately)
                    // room to scroll the last row out from under Contact Actions
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if isSelecting { deleteBar } else { Color.clear.frame(height: 80) }
                    }
                }
            }
            // the list's own background, behind the header and the bar too
            .background((book.entries.isEmpty ? Color(.systemBackground) : Color(.systemGroupedBackground)).ignoresSafeArea())
            .navigationTitle("Contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    // no room beside Deselect All for the fund button; clear, or the bar shows its own title
                    if isSelecting {
                        Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                    } else {
                        BalanceToolbarLabel()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if isSelecting {
                        Button(allShownPicked ? "Deselect All" : "Select All") {
                            let ids = Set(shown.map(\.id))
                            if allShownPicked { selected.subtract(ids) } else { selected.formUnion(ids) }
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if isSelecting || !book.entries.isEmpty {
                        Button(isSelecting ? "Cancel" : "Select") {
                            withAnimation { isSelecting ? endSelecting() : (editMode = .active) }
                        }
                    }
                }
            }
            // room for Select All, as Chats drops its Contacts button
            .navigationBarBackButtonHidden(isSelecting)
            // Add and Import / Export live behind one pill, Contact Actions (like Chats'), not in the bar.
            .overlay { if !isSelecting { actionsButton } }
            .panelQuestion(deleteQuestion, note: "", isPresented: $asksDelete, choices: [
                .init(title: "Delete", icon: "trash", isDestructive: true) {
                    book.remove(addresses: picked.map(\.address))
                    withAnimation { endSelecting() }
                },
                .init(title: "Cancel", icon: "xmark", startsGroup: true),
            ])
            // a route elsewhere closes these (audit 2026-12-08-5 L13)
            .closesOnRoute { showAdd = false; exportFile = nil; asksDelete = false; endSelecting() }
            .sheet(isPresented: $showAdd) {
                AddressBookEntryEditor(address: nil) { _ in }
            }
            .sheet(item: $exportFile, onDismiss: removeExportFiles) { file in
                AddressBookShareSheet(fileURL: file.url)
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    showToast(AppLocalization.string("Couldn't read that file."), style: .error)
                    return
                }
                runImport(data)
            }
            .toast(message: toastMessage, style: toastStyle)
    }

    // MARK: Select

    private func endSelecting() {
        editMode = .inactive
        selected = []
    }

    /// Names the one picked, or counts them.
    private var deleteQuestion: String {
        let picked = picked
        if picked.count == 1, let entry = picked.first {
            return String(format: AppLocalization.string("Delete %@ from your contacts?"),
                          entry.customName ?? ContactsManager.shared.displayName(for: entry.address))
        }
        return String(format: AppLocalization.string("Delete %lld Contacts?"), picked.count)
    }

    /// Chats' Select bar, with Delete alone.
    private var deleteBar: some View {
        VStack(spacing: 0) {
            Divider()
            Button(role: .destructive) {
                asksDelete = true
            } label: {
                Image(systemName: "trash")
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text("Delete"))
            .disabled(picked.isEmpty)
            .font(.scaled(size: 18))
            .buttonStyle(.bordered)
            .padding(.horizontal)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }

    // MARK: Add / import / export

    /// Contact Actions, a pill at the bottom center (owner, 2026-12-17; a + in the corner since 2026-12-02, a half sheet
    /// before): add a contact, or import / export the whole list.
    private var actionsButton: some View {
        FloatingActionMenu(
            label: "Contact Actions",
            width: 300,
            pillTitle: "Contact Actions",
            items: actionItems
        )
    }

    private var actionItems: [FloatingActionMenu.Item] {
        let items: [FloatingActionMenu.Item] = [
            .init(title: "Add Contact", hint: "Save a Kaspa address with a name you'll recognize.", icon: "plus") {
                showAdd = true
            },
            .init(title: "Import File", hint: "Add contacts from a contacts export.",
                  icon: "square.and.arrow.down", startsGroup: true) {
                showFileImporter = true
            },
            .init(title: "Export File", hint: "Save your contacts, with their photos, to a file.",
                  icon: "square.and.arrow.up") {
                exportToFile()
            },
        ]
        return items
    }

    /// The export as a file in a temporary folder, or nil (with a toast) when there is nothing to
    /// write or the write fails.
    private func writeExport() -> URL? {
        guard !book.entries.isEmpty else {
            showToast(AppLocalization.string("Nothing to export yet. Add a contact first."), style: .error)
            return nil
        }
        do {
            let data = try book.exportData()
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("address_book_exports", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(AddressBookManager.exportFileName())
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            showToast(AppLocalization.string("Export failed. Couldn't write the file."), style: .error)
            return nil
        }
    }

    /// The export holds every name and address in the book: once the share sheet is gone (the
    /// file saved or sent, or not), the copy in tmp goes too.
    private func removeExportFiles() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("address_book_exports", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    private func exportToFile() {
        guard let url = writeExport() else { return }
        // One turn later: the share sheet can't present while the import/export sheet leaves.
        DispatchQueue.main.async { exportFile = ExportedFile(url: url) }
    }

    private func runImport(_ data: Data) {
        do {
            let result = try book.importExport(data)
            var message = result.added + result.updated == 0
                ? AppLocalization.string("Already up to date. Every address in the file is saved.")
                : String(format: AppLocalization.string("Imported: %lld added, %lld updated."), result.added, result.updated)
            if result.skipped > 0 {
                message += " " + String(format: AppLocalization.string("Skipped %lld from the other network."), result.skipped)
            }
            showToast(message)
        } catch {
            showToast(UserFacingError.message(for: error), style: .error)
        }
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) { toastMessage = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) { toastMessage = nil }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.text.rectangle")
                .font(.system(size: 44))
                .foregroundColor(.accentColor)
            Text("No contacts yet")
                .font(.headline)
            Text("Save the Kaspa addresses you use with a name you'll recognize. They stay in K, for this wallet only, and never go into your phone's Contacts app.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button {
                showAdd = true
            } label: {
                Label("Add Contact", systemImage: "plus")
            }
            // black on the accent, as every button
            .foregroundColor(.black)
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// An Address Book picture: the photo you assigned to the entry, else exactly the avatar the
/// address set on its own profile, else the person glyph. Never a photo carried for a chat contact.
struct AddressBookAvatar: View {
    let address: String
    var size: CGFloat = 44
    /// The editor's not-yet-saved choice: a new photo, or `.some(nil)` for "removed".
    var pending: UIImage?? = nil

    @ObservedObject private var book = AddressBookManager.shared

    var body: some View {
        let _ = book.photoVersion
        let assigned: UIImage? = pending ?? book.photo(for: address)
        KNSAvatarView(
            avatarURLString: nil,
            fallbackText: "",
            size: size,
            overrideImage: assigned,
            contactAddress: address,
            includeBackupPhoto: false
        )
    }
}

/// One saved address in a list: avatar, name, short address.
struct AddressBookRow: View {
    let entry: AddressBookEntry

    var body: some View {
        HStack(spacing: 12) {
            AddressBookAvatar(address: entry.address, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.customName ?? ContactsManager.shared.displayName(for: entry.address))
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Text(verbatim: Contact.generateDefaultAlias(from: entry.address))
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// A saved address: send to it, message it, copy or share it, edit or delete it.
struct AddressBookEntryDetail: View {
    let address: String

    @ObservedObject private var book = AddressBookManager.shared
    @ObservedObject private var walletManager = WalletManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showEdit = false
    @State private var showSend = false
    @State private var confirmDelete = false
    @State private var copied = false

    private var entry: AddressBookEntry? { book.entry(for: address) }
    private var isOwnAddress: Bool {
        AddressBookManager.normalize(walletManager.currentWallet?.publicAddress ?? "") == AddressBookManager.normalize(address)
    }

    var body: some View {
        Group {
            if let entry {
                List {
                    Section {
                        VStack(spacing: 10) {
                            AddressBookAvatar(address: entry.address, size: 76)
                            Text(verbatim: entry.customName ?? ContactsManager.shared.displayName(for: entry.address))
                                .font(.title3.weight(.semibold))
                                .multilineTextAlignment(.center)
                            if !entry.note.isEmpty {
                                Text(verbatim: entry.note)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }

                    Section("Address") {
                        Text(verbatim: entry.address)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                        Button {
                            UIPasteboard.general.string = entry.address
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        } label: {
                            Label(copied ? LocalizedStringKey("Copied") : LocalizedStringKey("Copy Address"),
                                  systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        ShareLink(item: entry.address) {
                            Label("Share Address", systemImage: "square.and.arrow.up")
                        }
                    }

                    Section {
                        Button {
                            showSend = true
                        } label: {
                            Label("Send KAS", systemImage: "paperplane")
                        }
                        .disabled(walletManager.currentWallet == nil || otherNetwork != nil)
                        if !isOwnAddress, !WalletOnly.isOn {
                            Button {
                                openChat(with: entry.address)
                            } label: {
                                Label("Message", systemImage: "bubble.left")
                            }
                            .disabled(otherNetwork != nil)
                        }
                    } footer: {
                        if let otherNetwork { Text(verbatim: otherNetwork) }
                    }

                    Section {
                        Button {
                            showEdit = true
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("Delete Contact", systemImage: "trash")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                // a route elsewhere closes these (audit 2026-12-08-5 L13)
                .closesOnRoute { showEdit = false; showSend = false }
                .sheet(isPresented: $showEdit) {
                    AddressBookEntryEditor(address: entry.address) { result in
                        if result == .removed { dismiss() }
                    }
                }
                .sheet(isPresented: $showSend) {
                    if let wallet = walletManager.currentWallet {
                        WithdrawKaspaView(
                            fromAddress: wallet.publicAddress,
                            availableBalanceSompi: wallet.balanceSompi,
                            prefillAddress: entry.address
                        )
                    }
                }
                // the app's panel (L18; a system dialog before)
                .panelQuestion(String(format: AppLocalization.string("Delete %@ from your contacts?"),
                                      entry.customName ?? ContactsManager.shared.displayName(for: entry.address)),
                               note: "", isPresented: $confirmDelete, choices: [
                    .init(title: "Delete", icon: "trash", isDestructive: true) {
                        book.remove(address: entry.address)
                        dismiss()
                    },
                    .init(title: "Cancel", icon: "xmark", startsGroup: true),
                ])
            } else {
                // Deleted (here or by a backup restore) while open.
                Text("Not in your contacts")
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle(entry?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Why this entry can't be paid or messaged here: it's the other network's address (saved
    /// before IOS-063, or restored from a backup).
    private var otherNetwork: String? { KaspaAddress.otherNetworkReason(address) }

    /// Opens a chat from anywhere in the app.
    private func openChat(with address: String) {
        guard KaspaAddress.isValidOnActiveNetwork(address) else { return }
        let contact = ContactsManager.shared.getOrCreateContact(address: address)
        _ = ChatService.shared.getOrCreateConversation(for: contact)
        ChatService.shared.pendingChatNavigation = contact.address
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            NotificationCenter.default.post(name: .openChat, object: nil, userInfo: ["contactAddress": contact.address])
        }
    }
}

enum AddressBookEditResult: Equatable {
    case saved, removed
}

/// Add or edit one entry. With an `address` it edits that address's entry (or adds it - User
/// Info's "Add to Contacts"); without one the address is typed, pasted or scanned. A new entry
/// opens with no name - unless you already named them in their chat (`presetName`) - and Save
/// needs one; "Use Their Domain Name" fills it in.
struct AddressBookEntryEditor: View {
    let address: String?
    /// The name you gave them in User Info before they were in Contacts. Never their address or
    /// domain: those are what the empty field and the domain button are for.
    var presetName: String? = nil
    let onDone: (AddressBookEditResult) -> Void

    @ObservedObject private var book = AddressBookManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var addressInput = ""
    @State private var note = ""
    @State private var error: String?
    @State private var showScanner = false
    @State private var loaded = false
    @State private var photoItem: PhotosPickerItem?
    /// nil: keep what is saved; .some(image): use this photo; .some(nil): remove the photo.
    @State private var pendingPhoto: UIImage?? = nil
    @State private var pendingPhotoData: Data?
    /// What a typed username resolved to.
    @State private var resolvedAddress: String?
    @State private var resolvedName: String?
    @State private var isResolving = false
    @State private var lookupError: String?
    /// The address's own .kachat name, in full ("alice.kachat"), once looked up.
    @State private var kachatName: String?

    /// The address being saved: the one this editor was opened for, else what the typed domain
    /// resolved to, else what was typed.
    private var enteredAddress: String { address ?? resolvedAddress ?? addressInput }

    private var showsAssignedPhoto: Bool {
        switch pendingPhoto {
        case .some(.some): return true
        case .some(.none): return false
        case .none: return book.hasPhoto(for: enteredAddress)
        }
    }
    private var existing: AddressBookEntry? { book.entry(for: enteredAddress) }
    private var effectiveAddress: String { AddressBookManager.normalize(enteredAddress) }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The name "Use Their Username" fills in: a typed username that resolved, else the address's
    /// .kachat name. Bare, "alice", never "alice.kachat" (owner, 2026-11-26: the ending is never
    /// shown anywhere, so it isn't saved into a contact's name either).
    private var domainSuggestion: String? {
        let name = (resolvedAddress != nil ? resolvedName : nil) ?? kachatName
        guard var bare = name?.trimmingCharacters(in: .whitespacesAndNewlines), !bare.isEmpty else { return nil }
        if bare.lowercased().hasSuffix(".kachat") { bare.removeLast(".kachat".count) }
        return bare.isEmpty ? nil : bare
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        AddressBookAvatar(address: effectiveAddress, size: 84, pending: pendingPhoto)
                        HStack(spacing: 20) {
                            PhotosPicker(selection: $photoItem, matching: .images) {
                                Label(showsAssignedPhoto ? LocalizedStringKey("Change Photo") : LocalizedStringKey("Choose Photo"),
                                      systemImage: "photo")
                            }
                            if showsAssignedPhoto {
                                Button(role: .destructive) {
                                    pendingPhoto = .some(nil)
                                    pendingPhotoData = nil
                                    photoItem = nil
                                } label: {
                                    Label("Remove Photo", systemImage: "trash")
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.subheadline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                } footer: {
                    Text("Without a photo of your own, this shows the avatar they set on their profile.")
                }

                Section("Name") {
                    HStack {
                        TextField("Name", text: $name)
                            .textInputAutocapitalization(.words)
                        if !name.isEmpty {
                            Button {
                                name = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text("Clear"))
                        }
                    }
                    if let domainSuggestion, trimmedName != domainSuggestion {
                        Button {
                            name = domainSuggestion
                        } label: {
                            Label {
                                Text("Use Their Username") + Text(verbatim: " (\(domainSuggestion))").foregroundColor(.secondary)
                            } icon: {
                                Image(systemName: "at")
                            }
                        }
                    }
                }

                Section("Address") {
                    if let address {
                        Text(verbatim: address)
                            .font(.footnote.monospaced())
                            .foregroundColor(.secondary)
                    } else {
                        TextField("kaspa:qr... or username", text: $addressInput, axis: .vertical)
                            .font(.footnote.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: addressInput) { resolveIfName($0) }
                        if isResolving {
                            HStack(spacing: 6) {
                                ProgressView().scaleEffect(0.8)
                                Text("Looking up username...")
                            }
                            .font(.caption)
                            .foregroundColor(.secondary)
                        } else if let resolvedAddress {
                            VStack(alignment: .leading, spacing: 2) {
                                Label("Resolved: \(resolvedName ?? "")", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundColor(.green)
                                Text(verbatim: resolvedAddress)
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        } else if let lookupError {
                            Label(lookupError, systemImage: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                        HStack {
                            Button {
                                if let pasted = UIPasteboard.general.string {
                                    addressInput = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                }
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                            }
                            Spacer()
                            Button {
                                showScanner = true
                            } label: {
                                Label("Scan QR", systemImage: "qrcode.viewfinder")
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }

                Section {
                    TextField("Note (optional)", text: $note, axis: .vertical)
                        .lineLimit(1...4)
                } footer: {
                    Text("Saved in K for this wallet only. Never added to your phone's Contacts app.")
                }

                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                            .font(.footnote)
                    }
                }

                if address != nil, existing != nil {
                    Section {
                        Button(role: .destructive) {
                            book.remove(address: effectiveAddress)
                            onDone(.removed)
                            dismiss()
                        } label: {
                            Label("Delete Contact", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add Contact" : "Edit Contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(effectiveAddress.isEmpty || trimmedName.isEmpty)
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerView { code in
                    var scanned = code.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let q = scanned.firstIndex(of: "?") { scanned = String(scanned[..<q]) }
                    addressInput = scanned
                    showScanner = false
                }
            }
            .onChange(of: photoItem) { item in
                guard let item else { return }
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let image = UIImage(data: data),
                          let prepared = AddressBookManager.preparedPhoto(from: image),
                          let shown = UIImage(data: prepared) else {
                        error = AppLocalization.string("Couldn't use that photo.")
                        return
                    }
                    pendingPhoto = .some(shown)
                    pendingPhotoData = prepared
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                if let current = existing {
                    name = current.name
                    note = current.note
                } else if let presetName {
                    name = presetName
                }
            }
            .task(id: address) { await lookUpKachatName() }
        }
    }

    /// A typed name resolves on every service, .kachat first; the entry saves the address.
    private func resolveIfName(_ input: String) {
        let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        resolvedAddress = nil
        resolvedName = nil
        lookupError = nil
        isResolving = false
        guard !typed.isEmpty, NameServicesClient.looksLikeName(typed) else { return }
        isResolving = true
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard addressInput.trimmingCharacters(in: .whitespacesAndNewlines) == typed else { return }
            let results = await NameServicesClient.shared.resolveEverywhere(typed)
            guard addressInput.trimmingCharacters(in: .whitespacesAndNewlines) == typed else { return }
            isResolving = false
            if let primary = NameServicesClient.primary(of: results, typed: typed) {
                selectResolution(primary)
            } else {
                lookupError = NameServicesClient.notFoundMessage(typed: typed, results: results)
            }
        }
    }

    private func selectResolution(_ resolution: NameResolution) {
        // A name service's answer must be a valid address on this network (NameResolution drops
        // others too; checked again here, where it becomes the address used).
        guard let address = resolution.address, KaspaAddress.isValidOnActiveNetwork(address) else { return }
        resolvedAddress = address
        resolvedName = resolution.display
        lookupError = nil
        // The name stays as typed: "Use Their Domain Name" offers the domain.
    }

    /// The opened address's .kachat name, for "Use Their Domain Name".
    private func lookUpKachatName() async {
        guard let address, KachatNamesService.isEnabled else { return }
        let registry = KachatNamesRegistry.shared
        let label: String?
        if let cached = registry.cachedIdentity(for: address) {
            label = cached.label
        } else {
            label = (try? await registry.identity(address: address))?.label
        }
        guard let label, !label.isEmpty else { return }
        kachatName = label.lowercased().hasSuffix(NameServiceTLD.kachat.suffix) ? label : label + NameServiceTLD.kachat.suffix
    }

    private func save() {
        do {
            let photo: AddressBookManager.PhotoChange
            switch pendingPhoto {
            case .none: photo = .unchanged
            case .some(.none): photo = .removed
            case .some(.some): photo = pendingPhotoData.map { .set($0) } ?? .unchanged
            }
            // Add Contact with an address already saved: its note stays unless one was typed (audit 2026-12-28)
            let note = address == nil && self.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? existing?.note ?? "" : self.note
            let saved = try book.save(address: effectiveAddress, name: name, note: note, photo: photo)
            // One name per person: a chat with them goes by the same one - so clearing it here
            // really clears it, and they go by their .kachat name or their address.
            let contacts = ContactsManager.shared
            if var contact = contacts.getContact(byAddress: saved.address), contact.assignedName != saved.customName {
                contact.alias = saved.customName ?? Contact.generateDefaultAlias(from: contact.address)
                contacts.updateContact(contact)
            }
            onDone(.saved)
            dismiss()
        } catch {
            self.error = UserFacingError.message(for: error)
        }
    }
}

/// Pick from the Address Book, full screen: one address (New Chat, the Send screens), or several
/// at once with ticks (New Group).
struct AddressBookPickerSheet: View {
    private enum Mode {
        case single((AddressBookEntry) -> Void)
        case multiple((Set<String>), ([AddressBookEntry]) -> Void)
    }

    private let mode: Mode
    /// Never offered (your own address, in a group).
    private let excluding: String?

    /// One address: tapping a row picks it and closes.
    init(onSelect: @escaping (AddressBookEntry) -> Void) {
        mode = .single(onSelect)
        excluding = nil
    }

    /// Several: rows tick on and off (starting from `preselected`); Add hands back every ticked
    /// entry.
    init(preselected: Set<String>, excluding: String? = nil, onDone: @escaping ([AddressBookEntry]) -> Void) {
        mode = .multiple(Set(preselected.map(AddressBookManager.normalize)), onDone)
        self.excluding = excluding.map(AddressBookManager.normalize)
    }

    @ObservedObject private var book = AddressBookManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var ticked: Set<String> = []
    @State private var seeded = false

    private var isMultiple: Bool {
        if case .multiple = mode { return true }
        return false
    }

    private var shown: [AddressBookEntry] {
        book.search(search).filter { AddressBookManager.normalize($0.address) != excluding }
    }

    var body: some View {
        NavigationStack {
            Group {
                if book.entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.text.rectangle")
                            .font(.system(size: 36))
                            .foregroundColor(.secondary)
                        Text("No contacts yet")
                            .font(.headline)
                        Text("Add them in Contacts.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(shown) { entry in
                        // the other network's address can't be chatted with or added to a group
                        let otherNetwork = KaspaAddress.otherNetworkReason(entry.address)
                        Button {
                            tap(entry)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    AddressBookRow(entry: entry)
                                    if let otherNetwork {
                                        Text(verbatim: otherNetwork)
                                            .font(.caption)
                                            .foregroundColor(.orange)
                                    }
                                }
                                Spacer(minLength: 8)
                                if isMultiple {
                                    Image(systemName: ticked.contains(AddressBookManager.normalize(entry.address))
                                          ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundColor(ticked.contains(AddressBookManager.normalize(entry.address))
                                                         ? .accentColor : .secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(otherNetwork != nil)
                        .opacity(otherNetwork != nil ? 0.5 : 1)
                    }
                    .listStyle(.insetGrouped)
                    // Always showing: hidden until you pull the list down, it read as pull-to-refresh.
                    .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                                prompt: Text("Search names and addresses"))
                }
            }
            .navigationTitle("Contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if case .multiple(_, let onDone) = mode {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            onDone(book.entries.filter {
                                ticked.contains(AddressBookManager.normalize($0.address)) && KaspaAddress.isValidOnActiveNetwork($0.address)
                            })
                            dismiss()
                        } label: {
                            Text(ticked.isEmpty ? "Done" : "Add (\(ticked.count))")
                                .fontWeight(.semibold)
                        }
                    }
                }
            }
            .onAppear {
                guard !seeded else { return }
                seeded = true
                if case .multiple(let preselected, _) = mode {
                    let saved = Set(book.entries.map { AddressBookManager.normalize($0.address) })
                    ticked = preselected.intersection(saved)
                }
            }
        }
    }

    private func tap(_ entry: AddressBookEntry) {
        guard KaspaAddress.isValidOnActiveNetwork(entry.address) else { return }
        switch mode {
        case .single(let onSelect):
            onSelect(entry)
            dismiss()
        case .multiple:
            let key = AddressBookManager.normalize(entry.address)
            if ticked.contains(key) { ticked.remove(key) } else { ticked.insert(key) }
        }
    }
}

/// The system share sheet for an Address Book export (Files, AirDrop, Mail, ...).
private struct AddressBookShareSheet: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
