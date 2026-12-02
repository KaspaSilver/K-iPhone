import SwiftUI

/// A game against a bot. Play again starts a fresh game (and a fresh `ChessBotGame`) in place.
struct ChessBotGameView: View {
    let bot: ChessBot
    let side: ChessBotSidePreference
    @State private var round = 0

    var body: some View {
        ChessBotMatchView(bot: bot, playerColor: side.resolve()) { round += 1 }
            .id(round)
    }
}

/// A bot game on screen, for `ArcadeLinkRouter.isBusy`: cleared when the screen is gone
/// (audit 2026-11-24 #11).
private final class ChessBotBusyToken: ObservableObject {
    let id = UUID().uuidString

    deinit {
        let id = id
        Task { @MainActor in ArcadeLinkRouter.shared.botGame(id, running: false) }
    }
}

/// The board against the bot, laid out like the online board: who you play and where the game
/// stands, the board, then where the game's stamp on chain stands and the moves so far.
private struct ChessBotMatchView: View {
    @StateObject private var game: ChessBotGame
    /// Marks a bot game in progress for `ArcadeLinkRouter` while this screen lives.
    @StateObject private var busy = ChessBotBusyToken()
    let onPlayAgain: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedSquare: ChessSquare?
    @State private var pendingPromotion: ChessMove?
    @State private var showResignConfirm = false
    /// The back button while the game is on: leaving means resigning, and it asks.
    @State private var showLeaveWarning = false
    @State private var showEnd = false
    /// Done, Play again or Back with a win whose stamp failed: leaving loses the stamp, so it asks.
    @State private var pendingLeave: LeaveAction?
    /// Share to KaPost: KaPost's composer over the board, with the post written (owner,
    /// 2026-11-24: you stay in KaPlay).
    @State private var shareText: ShareText?
    /// Where Share to KaPost stands: posting, shared or not confirmed keep it off, so the win is
    /// never posted twice (audit 2026-11-24 #8).
    @State private var share: ShareState = .none
    @State private var notice: String?
    @State private var noticeStyle: ToastStyle = .success

    private enum LeaveAction { case playAgain, done }

    private enum ShareState: Equatable {
        case none, posting, shared
        /// The post may have gone out: no second Share.
        case unconfirmed
        /// It definitely didn't go: Share is on again.
        case failed(String)
    }

    private struct ShareText: Identifiable {
        let text: String
        var id: String { text }
    }

    private var winStampFailed: Bool {
        guard case .won? = game.result, case .failed = game.stamp else { return false }
        return true
    }

    private func leave(_ action: LeaveAction) {
        if winStampFailed { pendingLeave = action } else { perform(action) }
    }

    private func perform(_ action: LeaveAction) {
        switch action {
        case .playAgain: onPlayAgain()
        case .done: dismiss()
        }
    }

    init(bot: ChessBot, playerColor: ChessColor, onPlayAgain: @escaping () -> Void) {
        _game = StateObject(wrappedValue: ChessBotGame(bot: bot, playerColor: playerColor))
        self.onPlayAgain = onPlayAgain
    }

    private var bot: ChessBot { game.bot }
    /// Drawn from the player's side: playing black puts black at the bottom.
    private var flipped: Bool { game.playerColor == .black }
    private var isLockedIn: Bool { !game.isOver }

    var body: some View {
        VStack(spacing: 12) {
            header
            board
                .padding(.horizontal)
                .layoutPriority(1)
            chainBar
                .padding(.horizontal)
            moveList
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Level \(bot.level)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { ScreenTitleToolbarLabel(title: Text("Level \(bot.level)")) }
            if isLockedIn {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showLeaveWarning = true
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("Back")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showResignConfirm = true
                    } label: {
                        Text("Resign")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.red)
                    }
                }
            }
            if winStampFailed {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        leave(.done)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("Back")
                }
            }
        }
        .alert("Your win isn't on Kaspa yet", isPresented: Binding(
            get: { pendingLeave != nil },
            set: { if !$0 { pendingLeave = nil } }
        ), presenting: pendingLeave) { action in
            Button("Retry the stamp") { game.retry() }
            Button("Leave anyway", role: .destructive) { perform(action) }
            Button("Stay", role: .cancel) {}
        } message: { _ in
            Text("The stamp failed. If you leave now it can't be sent again, and this win won't count on the leaderboard.")
        }
        .navigationBarBackButtonHidden(isLockedIn || winStampFailed)
        .toolbar(isLockedIn ? .hidden : .visible, for: .tabBar)
        .sheet(isPresented: $showResignConfirm) {
            resignSheet(leaving: false)
                .fittedSheetDetent(estimate: 300)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showLeaveWarning) {
            resignSheet(leaving: true)
                .fittedSheetDetent(estimate: 300)
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $pendingPromotion) { move in
            promotionSheet(move)
        }
        .fullScreenCover(item: $shareText) { share in
            KaPostQuickComposer(text: share.text, onPosting: {
                self.share = .posting
                showNotice(AppLocalization.string("Posting to KaPost…"), style: .success)
            }, onResult: { result in
                switch result {
                case .success:
                    self.share = .shared
                    showNotice(AppLocalization.string("Posted to KaPost"), style: .success)
                case .failure(let error) where error is SendOutcomeUnknownError:
                    self.share = .unconfirmed
                    showNotice(SendOutcomeUnknownError.message, style: .error)
                case .failure(let error):
                    let message = PublicChatService.friendlySendErrorMessage(for: error)
                    self.share = .failed(message)
                    showNotice(message, style: .error)
                }
            })
            // torn down without its dismissal (an account switch): it holds nothing any more
            .onDisappear { GameCoverPresence.set("chess-bot-compose-\(busy.id)", up: false, holding: 1) }
        }
        .toast(message: notice, style: noticeStyle)
        // The board, and KaPost's composer over it, hold Explorer links until the board is left
        // (audit 2026-12-01 L27). The composer is part of the game: it's up from the moment it's
        // asked for (before the board's onDisappear) and goes a second after its cover closes,
        // once the board is back (L26).
        // Through onScreenPresence, not onAppear / onDisappear: Kaspa Hub keeps Arcade alive
        // (hidden) once left, and a hidden board gets no onDisappear, so it held every K Explorer
        // link in other sections until Arcade came back (audit 2026-12-01-3 P2).
        .onScreenPresence(appear: { GameCoverPresence.set("chess-bot-\(busy.id)", up: true) },
                          disappear: { GameCoverPresence.set("chess-bot-\(busy.id)", up: false) })
        .onChange(of: shareText != nil) { composing in
            GameCoverPresence.set("chess-bot-compose-\(busy.id)", up: composing, holding: 1)
        }
        // While the bot's board is up, an arcade challenge link waits instead of popping it
        // (audit 2026-11-24 #11): through the game, and past its end too, so a win isn't
        // swept away while its stamp goes out or its result is read. Done or Back lets it
        // through. Not cleared in onDisappear, which a hidden Kaspa Hub section can fire with
        // the game still on: the token's deinit clears it when the screen goes.
        .onAppear {
            game.start()
            ArcadeLinkRouter.shared.botGame(busy.id, running: true)
        }
        .onChange(of: game.result) { result in
            guard let result else { return }
            selectedSquare = nil
            switch result {
            case .won: Haptics.success()
            case .lost: Haptics.error()
            case .drawn: Haptics.impact(.medium)
            }
            withAnimation(.easeOut(duration: 0.25)) { showEnd = true }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                ChessBotAvatar(bot: bot, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bot.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text(verbatim: game.playerColor == .white
                         ? ChessText.format("Level %lld · %@ · You play white", bot.level, ChessText.string(bot.title))
                         : ChessText.format("Level %lld · %@ · You play black", bot.level, ChessText.string(bot.title)))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if game.isThinking {
                    ProgressView()
                }
            }
            Text(verbatim: statusText)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(game.isOver ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal)
    }

    /// One whole sentence per way the game can end (`ChessBotGame.finish`'s reasons).
    private var statusText: String {
        if let result = game.result {
            switch result {
            case .won:
                // The player wins only by checkmate.
                return game.playerMoveCount == 1
                    ? ChessText.string("You won by checkmate in 1 move.")
                    : ChessText.format("You won by checkmate in %lld moves.", game.playerMoveCount)
            case .lost(let why):
                return why == "resignation"
                    ? ChessText.format("You resigned. %@ wins.", bot.name)
                    : ChessText.format("%@ won by checkmate.", bot.name)
            case .drawn(let why):
                switch why {
                case "stalemate": return ChessText.string("Draw by stalemate.")
                case "insufficient material": return ChessText.string("Draw by insufficient material.")
                case "the fifty-move rule": return ChessText.string("Draw by the fifty-move rule.")
                case "threefold repetition": return ChessText.string("Draw by threefold repetition.")
                default: return ChessText.string("Draw.")
                }
            }
        }
        if game.isThinking { return ChessText.format("%@ is thinking…", bot.name) }
        if game.board.sideToMove == game.playerColor {
            return ChessText.string(ChessEngine.isKingInCheck(color: game.playerColor, board: game.board) ? "Check. Your move." : "Your move")
        }
        return ChessText.format("%@ to move", bot.name)
    }

    // MARK: - Board

    private var legalDestinations: [ChessSquare] {
        guard let selectedSquare, game.canPlayerMove else { return [] }
        return ChessEngine.legalMoves(from: selectedSquare, board: game.board).map { $0.to }
    }

    /// The king of the side to move, when it is in check - tinted red.
    private var checkedKing: ChessSquare? {
        let side = game.board.sideToMove
        guard ChessEngine.isKingInCheck(color: side, board: game.board) else { return nil }
        for rank in 0..<8 {
            for file in 0..<8 {
                let square = ChessSquare(file: file, rank: rank)
                if let piece = game.board.piece(at: square), piece.type == .king, piece.color == side { return square }
            }
        }
        return nil
    }

    private var board: some View {
        GeometryReader { proxy in
            let size = proxy.size.width / 8
            let ranks = flipped ? Array(0..<8) : Array((0..<8).reversed())
            let files = flipped ? Array((0..<8).reversed()) : Array(0..<8)
            let destinations = legalDestinations
            let checked = checkedKing
            ZStack {
                VStack(spacing: 0) {
                    ForEach(ranks, id: \.self) { rank in
                        HStack(spacing: 0) {
                            ForEach(files, id: \.self) { file in
                                square(ChessSquare(file: file, rank: rank), size: size, destinations: destinations, checked: checked)
                            }
                        }
                    }
                }
                if showEnd, let result = game.result {
                    endOverlay(result)
                        .transition(.opacity)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func square(_ sq: ChessSquare, size: CGFloat, destinations: [ChessSquare], checked: ChessSquare?) -> some View {
        let isLight = !(sq.file + sq.rank).isMultiple(of: 2)
        let last = game.moves.last?.move
        let isLast = last.map { $0.from == sq || $0.to == sq } ?? false
        return ZStack {
            Rectangle().fill(isLight ? ChessBoardThumbnail.lightSquareColor : ChessBoardThumbnail.darkSquareColor)
            if isLast { Rectangle().fill(Color.yellow.opacity(0.35)) }
            if checked == sq { Rectangle().fill(Color.red.opacity(0.45)) }
            if selectedSquare == sq { Rectangle().fill(Color.accentColor.opacity(0.35)) }
            if let piece = game.board.piece(at: sq) {
                ChessPieceGlyphView(piece: piece, fontSize: size * 0.7)
            }
            if destinations.contains(sq) {
                Circle().fill(Color.accentColor.opacity(0.55)).frame(width: size * 0.3, height: size * 0.3)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .onTapGesture { tap(sq) }
    }

    private func tap(_ sq: ChessSquare) {
        guard game.canPlayerMove else { return }
        let mine = game.playerColor
        if let from = selectedSquare {
            if legalDestinations.contains(sq) {
                let move = ChessMove(from: from, to: sq, promotion: nil)
                selectedSquare = nil
                if game.board.piece(at: from)?.type == .pawn, sq.rank == (mine == .white ? 7 : 0) {
                    pendingPromotion = move
                } else {
                    Haptics.impact(.light)
                    game.play(move)
                }
                return
            }
            selectedSquare = game.board.piece(at: sq)?.color == mine ? sq : nil
            return
        }
        if game.board.piece(at: sq)?.color == mine { selectedSquare = sq }
    }

    private func promotionSheet(_ move: ChessMove) -> some View {
        VStack(spacing: 12) {
            Text("Promote to").font(.headline).padding(.top, 20)
            HStack(spacing: 18) {
                ForEach([ChessPieceType.queen, .rook, .bishop, .knight], id: \.self) { type in
                    Button {
                        pendingPromotion = nil
                        Haptics.impact(.light)
                        game.play(ChessMove(from: move.from, to: move.to, promotion: type))
                    } label: {
                        ChessPieceGlyphView(piece: ChessPiece(type: type, color: game.playerColor), fontSize: 44)
                            .frame(width: 60, height: 60)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: ChessText.pieceName(type)))
                }
            }
        }
        .padding(.bottom, 16)
        .fittedSheetDetent(estimate: 180)
    }

    // MARK: - End of game

    private func endOverlay(_ result: ChessBotProgress.Result) -> some View {
        let (icon, headline, tint): (String, LocalizedStringKey, Color) = {
            switch result {
            case .won: return ("trophy.fill", "You won!", .orange)
            case .lost: return ("flag.fill", "You lost", .red)
            case .drawn: return ("equal.circle.fill", "Draw", .secondary)
            }
        }()
        let unlocked: ChessBot? = {
            guard case .won = result else { return nil }
            return ChessBot.all.first { $0.level == bot.level + 1 }
        }()
        return ZStack {
            Color.black.opacity(0.55)
            VStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.scaled(size: 40))
                    .foregroundColor(tint)
                Text(headline)
                    .font(.title2.weight(.bold))
                    .foregroundColor(.white)
                Text(verbatim: statusText)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                if let unlocked, ChessBotProgress.shared.record(for: bot).wins == 1 {
                    Text("\(unlocked.name) is unlocked!")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.orange)
                }
                // Posts off: no Share to KaPost once stamped; stamping and its retry still show
                // (audit 2026-12-01-2 L13).
                if case .won = result, KaPostsFeature.isEnabled || game.stamp != .stamped {
                    shareButton
                        .padding(.top, 6)
                }
                HStack(spacing: 10) {
                    Button {
                        leave(.playAgain)
                    } label: {
                        Text("Play again")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.accentColor)
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    Button {
                        leave(.done)
                    } label: {
                        Text("Done")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.white.opacity(0.2))
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
                Button {
                    withAnimation { showEnd = false }
                } label: {
                    Text("See the board")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
            .padding(16)
        }
    }

    private var isUnconfirmed: Bool {
        if case .unconfirmed = game.stamp { return true }
        return false
    }

    /// Share to KaPosts, once the win is on chain: what the post shows off can be looked up.
    private var shareButton: some View {
        let title: LocalizedStringKey = {
            switch game.stamp {
            case .stamped:
                switch share {
                case .posting: return "Posting to KaPost…"
                case .shared: return "Shared to KaPost"
                case .unconfirmed: return "Not confirmed"
                case .none, .failed: return "Share to KaPost"
                }
            case .failed: return "Retry the stamp"
            case .unconfirmed: return "Not confirmed"
            case .none, .sending: return "Stamping the result…"
            }
        }()
        return Button {
            switch game.stamp {
            case .stamped:
                guard KaPostsFeature.isEnabled else { break }
                Haptics.impact(.light)
                shareText = ChessBotLinks.shareText(bot: bot, moves: game.playerMoveCount, gameId: game.id).map(ShareText.init)
            case .failed:
                game.retry()
            case .none, .sending, .unconfirmed:
                break
            }
        } label: {
            Label(title, systemImage: "square.and.arrow.up")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.orange)
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(game.stamp == .sending || game.stamp == .none || isUnconfirmed || !shareAvailable)
    }

    private var shareAvailable: Bool {
        switch share {
        case .none, .failed: return true
        case .posting, .shared, .unconfirmed: return false
        }
    }

    private func showNotice(_ text: String, style: ToastStyle) {
        noticeStyle = style
        notice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if notice == text { notice = nil }
        }
    }

    // MARK: - Resign

    private func resignSheet(leaving: Bool) -> some View {
        // One whole text per case, so a translation can order it as its language needs.
        let consequence = leaving
            ? ChessText.format("If you leave, you resign the game. It counts as a loss against %@, and the result goes on Kaspa in one transaction.", bot.name)
            : ChessText.format("It counts as a loss against %@, and the result goes on Kaspa in one transaction.", bot.name)
        return VStack(spacing: 16) {
            Image(systemName: leaving ? "rectangle.portrait.and.arrow.right" : "flag.fill")
                .font(.scaled(size: 34))
                .foregroundColor(.red)
                .padding(.top, 28)
            Text(leaving ? "Leave the game?" : "Resign this game?")
                .font(.title3.weight(.bold))
            Text(verbatim: consequence)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Spacer(minLength: 0)
            VStack(spacing: 10) {
                Button {
                    showResignConfirm = false
                    showLeaveWarning = false
                    game.resign()
                    if leaving { dismiss() }
                } label: {
                    Text(leaving ? "Resign and leave" : "Resign")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.red)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                Button {
                    showResignConfirm = false
                    showLeaveWarning = false
                } label: {
                    Text(leaving ? "Stay" : "Keep playing")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.secondary.opacity(0.15))
                        .foregroundColor(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
    }

    // MARK: - On chain, and the moves

    /// Where the stamp stands: a spinner while it goes out, a check once it is on chain, Retry
    /// when it failed.
    private var chainBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "link")
                    .foregroundColor(.accentColor)
                Text(chainText)
                    .font(.caption.weight(.semibold))
                Spacer()
                switch game.stamp {
                case .none:
                    EmptyView()
                case .sending:
                    ProgressView()
                        .scaleEffect(0.8)
                case .stamped:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                case .failed:
                    Button("Retry") { game.retry() }
                        .font(.caption.weight(.bold))
                case .unconfirmed:
                    Image(systemName: "questionmark.circle.fill")
                        .foregroundColor(.orange)
                }
            }
            if case .failed(let error) = game.stamp {
                Text(verbatim: AppLocalization.string(error))
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(3)
            }
            if case .unconfirmed(let note) = game.stamp {
                Text(verbatim: AppLocalization.string(note))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(3)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
    }

    private var chainText: LocalizedStringKey {
        switch game.stamp {
        case .none: return "The result goes on Kaspa when the game ends"
        case .sending: return "Stamping the result on Kaspa…"
        case .stamped: return "Result stamped on Kaspa"
        case .failed: return "Couldn't stamp the result on Kaspa"
        case .unconfirmed: return "The stamp may have gone through"
        }
    }

    private struct MovePair: Identifiable {
        let number: Int
        let white: String
        let black: String?
        var id: Int { number }
    }

    /// The moves in short notation, numbered in pairs, following the newest.
    private var moveList: some View {
        let moves = game.moves
        let pairs: [MovePair] = stride(from: 0, to: moves.count, by: 2).map { index in
            MovePair(
                number: index / 2 + 1,
                white: notation(moves[index]),
                black: index + 1 < moves.count ? notation(moves[index + 1]) : nil
            )
        }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    if pairs.isEmpty {
                        Text(game.playerColor == .white ? "You move first." : "\(bot.name) moves first.")
                            .foregroundColor(.secondary)
                    }
                    ForEach(pairs) { pair in
                        HStack(spacing: 5) {
                            Text(verbatim: "\(pair.number).").foregroundColor(.secondary)
                            Text(verbatim: pair.white)
                            if let black = pair.black { Text(verbatim: black) }
                        }
                        .id(pair.number)
                    }
                }
                .font(.system(.footnote, design: .monospaced).weight(.semibold))
                .padding(.horizontal)
            }
            .onChange(of: game.moves.count) { _ in
                if let last = pairs.last { withAnimation { proxy.scrollTo(last.number, anchor: .trailing) } }
            }
        }
    }

    private func notation(_ played: ChessBotGame.PlayedMove) -> String {
        let move = played.move
        if played.piece == .king && abs(move.to.file - move.from.file) == 2 {
            return move.to.file == 6 ? "O-O" : "O-O-O"
        }
        let letter: String
        switch played.piece {
        case .pawn: letter = played.captured != nil ? String(move.from.algebraic.prefix(1)) : ""
        case .knight: letter = "N"
        case .bishop: letter = "B"
        case .rook: letter = "R"
        case .queen: letter = "Q"
        case .king: letter = "K"
        }
        let promotion = move.promotion.map { "=" + ($0.promotionLetter ?? "q").uppercased() } ?? ""
        return letter + (played.captured != nil ? "x" : "") + move.to.algebraic + promotion
    }
}
