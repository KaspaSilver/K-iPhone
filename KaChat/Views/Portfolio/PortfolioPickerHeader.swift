import SwiftUI

/// Per-card display data for the portfolio picker header — computed fresh from
/// `PortfolioViewModel` for every portfolio (not just the active one) since every card renders
/// simultaneously.
struct PortfolioCardModel: Identifiable {
    let id: UUID
    let name: String
    let currentValue: Double
    /// Both nil together when there isn't yet a 24h-old value-history sample for this portfolio
    /// (e.g. created today) — see `PortfolioViewModel.todayChange(for:)`.
    let todayChangeAmount: Double?
    let todayChangePercent: Double?
}

/// The portfolio whose gear was tapped, captured by value at that moment (id AND the name shown
/// on that card). The panel and its sheet are built from this snapshot, and the destructive action
/// only ever uses the snapshot's id, so the card whose gear was tapped is the card that gets acted on.
private struct PressedPortfolio: Identifiable, Equatable {
    let id: UUID
    let name: String
    /// What its sheet is for: the gear's panel picked it.
    var mode: PortfolioActionsSheet.Mode = .rename
}

/// Robinhood-style portfolio switcher: a horizontally-scrollable row of always-visible cards
/// (name, total balance, today's % change), one per portfolio. Also owns the add/rename/delete UI
/// for the up-to-5 portfolio list — small enough to not need a separate management screen.
struct PortfolioPickerHeader: View {
    let portfolios: [Portfolio]
    let activePortfolioId: UUID?
    let cardModel: (Portfolio) -> PortfolioCardModel
    let formatCurrency: (Double) -> String
    let onSelect: (UUID) -> Void
    let onAdd: (String) -> Void
    let onRename: (UUID, String) -> Void
    let onDelete: (UUID) -> Void
    /// Commits a drag-and-drop reorder; the argument is the full list of ids in their new order.
    let onReorder: ([UUID]) -> Void
    /// The gear's panel (2026-12-05; a half sheet before): Rename, Reorder Portfolios, Delete. The
    /// page draws it with `PanelMenuOverlay`.
    let menu: PanelMenu

    @State private var showAddSheet = false
    @State private var newPortfolioName = ""
    /// The card whose Rename or Reorder sheet is open, picked in its gear's panel.
    @State private var pressedPortfolio: PressedPortfolio?

    private var canAddMore: Bool { portfolios.count < PortfolioManager.maxPortfolios }

    var body: some View {
        cardsLayer
            // a route elsewhere closes these (audit 2026-12-08-4 M7)
            .closesOnRoute { showAddSheet = false; pressedPortfolio = nil }
            .sheet(isPresented: $showAddSheet) {
                portfolioNameSheet(title: "New Portfolio", text: $newPortfolioName, confirmTitle: "Create") {
                    onAdd(newPortfolioName)
                    newPortfolioName = ""
                    showAddSheet = false
                } onCancel: {
                    showAddSheet = false
                }
            }
            // Rename and Reorder, picked in the gear's panel. `.sheet(item:)` rather than a
            // boolean: the sheet is built FROM the tapped card's own snapshot, so it can never be
            // handed a different portfolio.
            .sheet(item: $pressedPortfolio) { target in
                PortfolioActionsSheet(
                    target: target,
                    portfolios: portfolios,
                    formatCurrency: formatCurrency,
                    cardModel: cardModel,
                    onRename: onRename,
                    onReorder: onReorder
                )
                .presentationDetents([.medium, .large])
            }
    }

    /// A card's gear: Rename, Reorder Portfolios (with another to order it among), and Delete, which
    /// asks in the same panel first. Built from the tapped card's own snapshot.
    private func menuItems(for target: PressedPortfolio, hasOthers: Bool) -> [FloatingActionMenu.Item] {
        var items: [FloatingActionMenu.Item] = [
            .init(title: "Rename", icon: "pencil") {
                var sheet = target
                sheet.mode = .rename
                pressedPortfolio = sheet
            }
        ]
        if hasOthers {
            items.append(.init(title: "Reorder Portfolios", icon: "arrow.up.arrow.down") {
                var sheet = target
                sheet.mode = .reorder
                pressedPortfolio = sheet
            })
        }
        let delete = String(format: AppLocalization.string("Delete '%@'"), locale: AppLocalization.locale, target.name)
        let warning = String(format: AppLocalization.string("'%@' and its transactions will be deleted. This can't be undone."),
                             locale: AppLocalization.locale, target.name)
        items.append(.init(title: delete, icon: "trash", isDestructive: true, next: [
            .init(title: "Delete Portfolio", icon: "trash", isDestructive: true) {
                // Last line of defence: only delete if that exact id is still in the list.
                guard PortfolioManager.shared.portfolios.contains(where: { $0.id == target.id }) else { return }
                onDelete(target.id)
            }
        ], nextNote: warning))
        return items
    }

    // MARK: - State A: expanded cards

    private var cardsLayer: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                // Explicit `id:` + `.id(...)` pins each card's view identity to its portfolio id,
                // so SwiftUI can't reuse one card's context menu (and its captured portfolio) for
                // a neighbouring card when the list reorders or a portfolio is added/removed.
                ForEach(portfolios, id: \.id) { portfolio in
                    card(for: portfolio)
                        .id(portfolio.id)
                }
                if canAddMore {
                    addCard
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func card(for portfolio: Portfolio) -> some View {
        let model = cardModel(portfolio)

        return PortfolioCardView(
            portfolio: portfolio,
            valueText: formatCurrency(model.currentValue),
            changePercent: model.todayChangePercent,
            isActive: portfolio.id == activePortfolioId,
            // Stays lifted while ITS sheet is open, the way a home-screen icon stays raised under
            // its context menu - the sheet only covers the lower half, so the card it belongs to
            // is still on screen and worth identifying.
            isMenuTarget: pressedPortfolio?.id == portfolio.id,
            hasOtherPortfolios: portfolios.count > 1,
            menu: menu,
            onTap: {
                Haptics.impact(.light)
                onSelect(portfolio.id)
            },
            menuItems: {
                menuItems(for: PressedPortfolio(id: portfolio.id, name: portfolio.name), hasOthers: portfolios.count > 1)
            }
        )
        // Lets SwiftUI skip the cards whose inputs did not change when one card's press state does.
        .equatable()
    }

    private var addCard: some View {
        Button {
            newPortfolioName = ""
            showAddSheet = true
        } label: {
            VStack(spacing: 6) {
                Image(systemName: "plus.circle.fill")
                    .font(.title2)
                    .foregroundColor(.accentColor)
                Text("Add")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(width: 80, height: 84)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4]))
                    .foregroundColor(.secondary.opacity(0.4))
            )
        }
        .buttonStyle(.plain)
    }

    private func portfolioNameSheet(
        title: LocalizedStringKey,
        text: Binding<String>,
        confirmTitle: LocalizedStringKey,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        PortfolioNameSheet(title: title, text: text, confirmTitle: confirmTitle, onConfirm: onConfirm, onCancel: onCancel)
    }
}

/// A portfolio's name in a half sheet as tall as it is (audit 2026-12-10-6 L9: a Form at a fixed
/// height before): Cancel, the title and the confirm button over the field, an optional line under it.
struct PortfolioNameSheet: View {
    let title: LocalizedStringKey
    @Binding var text: String
    var footer: LocalizedStringKey? = nil
    let confirmTitle: LocalizedStringKey
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 14) {
            ZStack {
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 84)
                HStack {
                    Button("Cancel", action: onCancel)
                    Spacer()
                    Button(confirmTitle, action: onConfirm)
                        .fontWeight(.semibold)
                        .disabled(isEmpty)
                }
            }
            .frame(minHeight: 44)
            TextField("Portfolio Name", text: $text)
                .textInputAutocapitalization(.words)
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.secondarySystemBackground)))
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .fittedSheetDetents(150, scrolls: false)
    }
}

/// Rename or Reorder, picked in a portfolio card's gear panel (Delete asks in the panel itself).
///
/// Built from the tapped card's own snapshot, so what it does acts on that portfolio, with nothing
/// in between that could resolve to another one.
private struct PortfolioActionsSheet: View {
    let target: PressedPortfolio
    let portfolios: [Portfolio]
    let formatCurrency: (Double) -> String
    let cardModel: (Portfolio) -> PortfolioCardModel
    let onRename: (UUID, String) -> Void
    let onReorder: ([UUID]) -> Void

    @Environment(\.dismiss) private var dismiss

    enum Mode {
        case rename, reorder
    }

    @State private var renameText: String
    /// Working copy for the drag. Seeded on appear - re-seeding every render would fight the drag.
    @State private var reorderDraft: [Portfolio]

    init(
        target: PressedPortfolio,
        portfolios: [Portfolio],
        formatCurrency: @escaping (Double) -> String,
        cardModel: @escaping (Portfolio) -> PortfolioCardModel,
        onRename: @escaping (UUID, String) -> Void,
        onReorder: @escaping ([UUID]) -> Void
    ) {
        self.target = target
        self.portfolios = portfolios
        self.formatCurrency = formatCurrency
        self.cardModel = cardModel
        self.onRename = onRename
        self.onReorder = onReorder
        _renameText = State(initialValue: target.name)
        _reorderDraft = State(initialValue: portfolios)
    }

    private var trimmedRename: String {
        renameText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbarContent }
        }
    }

    private var title: Text {
        switch target.mode {
        case .rename: return Text("Rename")
        case .reorder: return Text("Reorder")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch target.mode {
        case .rename: renameForm
        case .reorder: reorderList
        }
    }

    // MARK: - Modes

    private var renameForm: some View {
        Form {
            Section {
                TextField("Portfolio Name", text: $renameText)
            } footer: {
                Text("Only the name changes. Transactions stay where they are.")
            }
        }
    }

    private var reorderList: some View {
        List {
            Section {
                ForEach(reorderDraft, id: \.id) { portfolio in
                    HStack(spacing: 12) {
                        Text(portfolio.name)
                            .font(.body.weight(portfolio.id == target.id ? .semibold : .regular))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(formatCurrency(cardModel(portfolio).currentValue))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .onMove { indices, destination in
                    reorderDraft.move(fromOffsets: indices, toOffset: destination)
                    Haptics.impact(.light)
                }
            } footer: {
                Text("Drag a portfolio to change the order its card appears in.")
            }
        }
        // Always-on edit mode: this mode exists only to reorder, so making the user tap Edit
        // first would be a step with no other purpose.
        .environment(\.editMode, .constant(.active))
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
            switch target.mode {
            case .rename:
                Button("Save") {
                    onRename(target.id, trimmedRename)
                    dismiss()
                }
                .disabled(trimmedRename.isEmpty)
            case .reorder:
                Button("Done") {
                    onReorder(reorderDraft.map(\.id))
                    dismiss()
                }
            }
        }
    }
}

/// One portfolio card, as its own `Equatable` view.
///
/// Equatable so that opening one card's sheet does not rebuild the others: that state lives on the
/// header, so any change to it re-evaluates the header's body and with it every card, even though
/// only one card's inputs actually changed.
private struct PortfolioCardView: View, Equatable {
    let portfolio: Portfolio
    let valueText: String
    let changePercent: Double?
    let isActive: Bool
    let isMenuTarget: Bool
    /// Its gear's panel offers Reorder Portfolios: compared, since its choices are built from it.
    let hasOtherPortfolios: Bool
    /// The gear's panel, drawn over the page (`PanelMenuOverlay`).
    let menu: PanelMenu
    let onTap: () -> Void
    let menuItems: () -> [FloatingActionMenu.Item]

    /// The closures are excluded deliberately: they are rebuilt every time the header renders and
    /// would never compare equal, which would defeat the comparison entirely. They only ever read
    /// the header's `@State`, whose storage is stable across renders, and what is compared here.
    static func == (lhs: PortfolioCardView, rhs: PortfolioCardView) -> Bool {
        lhs.portfolio == rhs.portfolio
            && lhs.valueText == rhs.valueText
            && lhs.changePercent == rhs.changePercent
            && lhs.isActive == rhs.isActive
            && lhs.isMenuTarget == rhs.isMenuTarget
            && lhs.hasOtherPortfolios == rhs.hasOtherPortfolios
            && lhs.menu === rhs.menu
    }

    private var isPositive: Bool { (changePercent ?? 0) >= 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The gear shares the title row rather than floating over it, so a long name is
            // truncated by the layout instead of running underneath the button.
            HStack(spacing: 4) {
                Text(portfolio.name)
                    .font(.subheadline)
                    .fontWeight(.bold)
                    .foregroundColor(isActive ? .primary : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                // The app's panel (2026-12-05; a half sheet before): tap it, or hold it and slide
                // to a choice.
                Image(systemName: "gearshape.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    // A deliberately generous target: the glyph alone is far below the
                    // comfortable minimum on a card this size.
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .accessibilityLabel(Text("Edit \(portfolio.name)"))
                    .accessibilityAddTraits(.isButton)
                    .panelMenuPress(menu, placement: .card, items: menuItems)
            }
            // Cancels the button's own frame padding so the title still sits where it did.
            .padding(.trailing, -6)
            .padding(.top, -4)
            Text(valueText)
                .font(.title3)
                .fontWeight(.bold)
                .foregroundColor(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let changePercent {
                HStack(spacing: 2) {
                    Image(systemName: isPositive ? "arrow.up" : "arrow.down")
                        .font(.caption2)
                    Text("\(String(format: "%.2f", abs(changePercent)))%")
                        .font(.caption)
                        .fontWeight(.semibold)
                }
                .foregroundColor(isPositive ? .green : .red)
            } else {
                Text("—")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(12)
        .frame(width: 140, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(
                            isMenuTarget || isActive ? Color.accentColor : KPalette.hairline,
                            lineWidth: isMenuTarget ? 2 : (isActive ? 1.5 : 0.8)
                        )
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        // Lifts while ITS sheet is open - the sheet covers only the lower half, so the card it
        // belongs to is still on screen and worth identifying.
        .scaleEffect(isMenuTarget ? 1.04 : 1)
        // Applied only when there is a shadow to draw. A shadow forces an offscreen pass, and
        // leaving a transparent one installed on every card pays for it on all of them.
        .modifier(LiftShadow(active: isMenuTarget))
        .animation(.spring(response: 0.34, dampingFraction: 0.7), value: isMenuTarget)
        .onTapGesture(perform: onTap)
    }
}

/// Adds the lifted shadow only when it is actually visible.
private struct LiftShadow: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content.shadow(color: Color.black.opacity(0.35), radius: 14, x: 0, y: 6)
        } else {
            content
        }
    }
}
