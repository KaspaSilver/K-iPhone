import Foundation

// The arcade (owner's call, 2026-11-23): Snake, 2048 and Blocks (2026-12-25), native to K. Every game is seeded and
// deterministic, so a finished game's stamp (its seed and its moves, `ArcadeStamp`) replays to the
// same score anywhere: the indexer checks a score by playing it again (ARCADE.md). Nothing here
// knows about time or the screen: the views drive these engines and draw them.

/// The arcade's games.
enum ArcadeGame: String, CaseIterable, Identifiable, Codable {
    case snake
    case g2048 = "2048"
    case blocks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .snake: return "Snake"
        case .g2048: return "2048"
        case .blocks: return "Blocks"
        }
    }

    /// On its card in Arcade, short enough for three lines in every language.
    var blurb: String {
        switch self {
        case .snake: return "Eat, grow, don't hit the walls."
        case .g2048: return "Merge tiles to reach 2048."
        case .blocks: return "Fill rows to clear them."
        }
    }

    /// On its own screen.
    var detail: String {
        switch self {
        case .snake: return "Eat, grow, don't hit the walls or yourself. Scores go on Kaspa."
        case .g2048: return "Swipe to merge tiles and reach 2048. Scores go on Kaspa."
        case .blocks: return "Fill rows to clear them, before the stack reaches the top. Scores go on Kaspa."
        }
    }

    var systemImage: String {
        switch self {
        case .snake: return "scribble.variable"
        case .g2048: return "square.grid.2x2.fill"
        case .blocks: return "square.stack.3d.up.fill"
        }
    }
}

/// SplitMix64: the arcade's only source of chance. The same seed gives the same game, on any
/// device and in the indexer (ARCADE.md §2).
struct ArcadeRandom {
    private(set) var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// 0 ..< n (n > 0), as `next() % n`.
    mutating func below(_ n: Int) -> Int {
        Int(next() % UInt64(n))
    }

    /// A fresh seed for a new game.
    static func newSeed() -> UInt64 {
        var generator = SystemRandomNumberGenerator()
        return generator.next()
    }

    static func hex(_ seed: UInt64) -> String { String(format: "%016llx", seed) }
}

enum ArcadeDirection: Character, CaseIterable {
    case up = "U", down = "D", left = "L", right = "R"

    var dx: Int {
        switch self {
        case .left: return -1
        case .right: return 1
        case .up, .down: return 0
        }
    }

    var dy: Int {
        switch self {
        case .up: return -1
        case .down: return 1
        case .left, .right: return 0
        }
    }

    var opposite: ArcadeDirection {
        switch self {
        case .up: return .down
        case .down: return .up
        case .left: return .right
        case .right: return .left
        }
    }
}

// MARK: - Snake (ARCADE.md §3)

/// A 16 by 16 board. The snake starts three long at (6,8), (5,8), (4,8), heading right. Each tick
/// it takes the turn queued for that tick (if any), moves one cell, and either eats the apple
/// (grows by one, score +1, a new apple) or moves its tail along. Hitting a wall or its own body
/// ends the game (the tail cell it is leaving doesn't count, unless it is eating).
struct SnakeEngine {
    static let width = 16
    static let height = 16

    struct Cell: Hashable {
        let x: Int
        let y: Int
    }

    private(set) var body: [Cell] = [Cell(x: 6, y: 8), Cell(x: 5, y: 8), Cell(x: 4, y: 8)]
    private(set) var heading: ArcadeDirection = .right
    private(set) var food: Cell?
    private(set) var score = 0
    private(set) var ticks = 0
    private(set) var isOver = false
    /// The turns taken, as the stamp writes them: "12R 30U" (the tick it was taken on, then the
    /// direction).
    private(set) var turns: [(tick: Int, direction: ArcadeDirection)] = []
    private var random: ArcadeRandom

    init(seed: UInt64) {
        random = ArcadeRandom(seed: seed)
        placeFood()
    }

    var head: Cell { body[0] }

    /// Whether `direction` would be taken now: not the way it is already going, nor straight back.
    func canTurn(_ direction: ArcadeDirection) -> Bool {
        direction != heading && direction != heading.opposite
    }

    /// One step. `turn`, if it can be taken, is taken first and recorded.
    @discardableResult
    mutating func tick(turn: ArcadeDirection? = nil) -> Bool {
        guard !isOver else { return false }
        if let turn, canTurn(turn) {
            heading = turn
            turns.append((ticks, turn))
        }
        ticks += 1
        let next = Cell(x: head.x + heading.dx, y: head.y + heading.dy)
        let eating = next == food
        guard next.x >= 0, next.x < Self.width, next.y >= 0, next.y < Self.height else {
            isOver = true
            return false
        }
        let blocking = eating ? body : Array(body.dropLast())
        if blocking.contains(next) {
            isOver = true
            return false
        }
        body.insert(next, at: 0)
        if eating {
            score += 1
            placeFood()
        } else {
            body.removeLast()
        }
        return true
    }

    /// The apple goes on one of the empty cells, counted row by row from the top left.
    private mutating func placeFood() {
        let taken = Set(body)
        var empty: [Cell] = []
        empty.reserveCapacity(Self.width * Self.height)
        for y in 0..<Self.height {
            for x in 0..<Self.width {
                let cell = Cell(x: x, y: y)
                if !taken.contains(cell) { empty.append(cell) }
            }
        }
        food = empty.isEmpty ? nil : empty[random.below(empty.count)]
        if empty.isEmpty { isOver = true }
    }

    var movesText: String {
        turns.map { "\($0.tick)\($0.direction.rawValue)" }.joined(separator: " ")
    }
}

// MARK: - 2048 (ARCADE.md §4)

/// A 4 by 4 board. Two tiles to start, then one after every move that changes the board: on one
/// of the empty cells (counted row by row from the top left), a 4 one time in ten, else a 2. A move
/// slides every tile as far as it goes and merges equal pairs once each, nearest the wall first;
/// each merge adds the new tile to the score. A move that changes nothing isn't a move. The game
/// is over when no move changes the board.
struct Game2048Engine {
    static let size = 4

    /// Row by row: `tiles[y * 4 + x]`, 0 for empty.
    private(set) var tiles: [Int] = Array(repeating: 0, count: 16)
    private(set) var score = 0
    private(set) var moves = ""
    private(set) var isOver = false
    /// Where the last tile appeared, for the view's pop.
    private(set) var lastSpawn: Int?
    private var random: ArcadeRandom

    init(seed: UInt64) {
        random = ArcadeRandom(seed: seed)
        spawn()
        spawn()
    }

    var bestTile: Int { tiles.max() ?? 0 }

    /// Plays `direction`; false (and nothing recorded) when it changes nothing.
    @discardableResult
    mutating func move(_ direction: ArcadeDirection) -> Bool {
        guard !isOver else { return false }
        var changed = false
        var gained = 0
        for line in 0..<Self.size {
            let indices = Self.lineIndices(line, direction)
            let values = indices.map { tiles[$0] }
            let (merged, points) = Self.slide(values)
            if merged != values {
                changed = true
                for (index, value) in zip(indices, merged) { tiles[index] = value }
            }
            gained += points
        }
        guard changed else { return false }
        score += gained
        moves.append(direction.rawValue)
        spawn()
        if !canMove { isOver = true }
        return true
    }

    var canMove: Bool {
        if tiles.contains(0) { return true }
        for y in 0..<Self.size {
            for x in 0..<Self.size {
                let value = tiles[y * Self.size + x]
                if x + 1 < Self.size, tiles[y * Self.size + x + 1] == value { return true }
                if y + 1 < Self.size, tiles[(y + 1) * Self.size + x] == value { return true }
            }
        }
        return false
    }

    /// The cells of one line, from the wall the tiles move toward. (The view follows each tile
    /// along these to slide it.)
    static func lineIndices(_ line: Int, _ direction: ArcadeDirection) -> [Int] {
        (0..<size).map { step in
            switch direction {
            case .left: return line * size + step
            case .right: return line * size + (size - 1 - step)
            case .up: return step * size + line
            case .down: return (size - 1 - step) * size + line
            }
        }
    }

    /// One line, slid toward its start: equal neighbours merge once each, the first pair first.
    private static func slide(_ values: [Int]) -> ([Int], Int) {
        let tiles = values.filter { $0 != 0 }
        var out: [Int] = []
        var points = 0
        var index = 0
        while index < tiles.count {
            if index + 1 < tiles.count, tiles[index] == tiles[index + 1] {
                let merged = tiles[index] * 2
                out.append(merged)
                points += merged
                index += 2
            } else {
                out.append(tiles[index])
                index += 1
            }
        }
        while out.count < size { out.append(0) }
        return (out, points)
    }

    private mutating func spawn() {
        let empty = tiles.indices.filter { tiles[$0] == 0 }
        guard !empty.isEmpty else { lastSpawn = nil; return }
        let cell = empty[random.below(empty.count)]
        tiles[cell] = random.below(10) == 0 ? 4 : 2
        lastSpawn = cell
    }
}

// MARK: - Blocks (ARCADE.md §4b)

/// A board 10 wide and 18 high. Pieces of four squares come one at a time from the top, dealt from shuffled bags of the
/// seven shapes; a full row goes, and the game ends when a new piece has no room. Called Blocks, never by the well-known
/// trademark (owner, 2026-12-25), with K's own look.
///
/// Time isn't part of it: the view decides when a piece falls (`fall`), and the stamp keeps only where each piece went.
struct BlocksEngine {
    static let width = 10
    static let height = 18

    struct Cell: Hashable {
        let x: Int
        let y: Int
    }

    struct Piece: Equatable {
        let kind: Int
        var rotation: Int
        /// The top left corner of the shape's box on the board; the box can hang over the side.
        var x: Int
        var y: Int

        var cells: [Cell] { BlocksEngine.shapes[kind][rotation].map { Cell(x: $0.x + x, y: $0.y + y) } }
    }

    /// The four turns of each shape in its own box, each a quarter turn clockwise of the one before.
    static let shapes: [[[Cell]]] = {
        let first: [(box: Int, cells: [(Int, Int)])] = [
            (4, [(0, 1), (1, 1), (2, 1), (3, 1)]),
            (2, [(0, 0), (1, 0), (0, 1), (1, 1)]),
            (3, [(1, 0), (0, 1), (1, 1), (2, 1)]),
            (3, [(1, 0), (2, 0), (0, 1), (1, 1)]),
            (3, [(0, 0), (1, 0), (1, 1), (2, 1)]),
            (3, [(0, 0), (0, 1), (1, 1), (2, 1)]),
            (3, [(2, 0), (0, 1), (1, 1), (2, 1)])
        ]
        return first.map { shape in
            var turns = [shape.cells.map { Cell(x: $0.0, y: $0.1) }]
            for _ in 1..<4 {
                turns.append(turns[turns.count - 1].map { Cell(x: shape.box - 1 - $0.y, y: $0.x) })
            }
            return turns
        }
    }()
    private static let startX = [3, 4, 3, 3, 3, 3, 3]
    /// Where a turn that doesn't fit is tried next, in this order.
    private static let nudges = [(0, 0), (-1, 0), (1, 0), (0, -1), (-2, 0), (2, 0)]
    /// Points for 1, 2, 3 and 4 rows at once, times the level.
    private static let rowPoints = [0, 10, 30, 60, 100]
    /// A straight drop in the stamp: one character for the turn and the leftmost column.
    private static let dropAlphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcd")
    /// The stamp has to fit in one transaction: a game this long ends with the piece that reaches it.
    static let movesLimit = 12_000

    /// Row by row: `cells[y * 10 + x]`, 0 for empty, else the shape's number + 1.
    private(set) var cells: [Int] = Array(repeating: 0, count: width * height)
    private(set) var piece: Piece
    private(set) var nextKind: Int
    private(set) var score = 0
    private(set) var rows = 0
    private(set) var pieces = 0
    private(set) var moves = ""
    private(set) var isOver = false
    /// This piece's own moves so far, kept only when a straight drop doesn't lead to the same place.
    private var steps = ""
    private var bag: [Int] = []
    private var random: ArcadeRandom

    init(seed: UInt64) {
        random = ArcadeRandom(seed: seed)
        let first = Self.deal(&bag, &random)
        nextKind = Self.deal(&bag, &random)
        piece = Self.start(first)
    }

    /// Every ten rows is a level: faster, and worth more.
    var level: Int { 1 + rows / 10 }

    /// Nothing under it to fall into.
    var isResting: Bool { !fits(moved(0, 1)) }

    /// Where it would land straight down from here.
    var landing: Piece { dropped(piece) }

    @discardableResult
    mutating func shift(_ dx: Int) -> Bool {
        guard !isOver, dx == 1 || dx == -1, fits(moved(dx, 0)) else { return false }
        piece.x += dx
        steps.append(dx < 0 ? "L" : "R")
        return true
    }

    /// A quarter turn clockwise, nudged aside when there's no room for it where it is.
    @discardableResult
    mutating func turn() -> Bool {
        guard !isOver else { return false }
        var turned = piece
        turned.rotation = (piece.rotation + 1) % 4
        for (dx, dy) in Self.nudges {
            var tried = turned
            tried.x += dx
            tried.y += dy
            if fits(tried) {
                piece = tried
                steps.append("C")
                return true
            }
        }
        return false
    }

    /// One row down, or fixed where it is when it can't: true when it was fixed.
    @discardableResult
    mutating func fall() -> Bool {
        guard !isOver else { return false }
        if fits(moved(0, 1)) {
            piece.y += 1
            steps.append("D")
            return false
        }
        fix()
        return true
    }

    /// Straight down, and fixed there.
    mutating func drop() {
        guard !isOver else { return }
        while fits(moved(0, 1)) {
            piece.y += 1
            steps.append("D")
        }
        fix()
    }

    // MARK: Inside

    private static func start(_ kind: Int) -> Piece { Piece(kind: kind, rotation: 0, x: startX[kind], y: 0) }

    /// The next shape: from the bag, a new one shuffled when it's empty.
    private static func deal(_ bag: inout [Int], _ random: inout ArcadeRandom) -> Int {
        if bag.isEmpty {
            bag = Array(0..<7)
            for i in stride(from: 6, to: 0, by: -1) { bag.swapAt(i, random.below(i + 1)) }
        }
        return bag.removeFirst()
    }

    private func moved(_ dx: Int, _ dy: Int) -> Piece {
        var to = piece
        to.x += dx
        to.y += dy
        return to
    }

    private func fits(_ piece: Piece) -> Bool {
        for square in Self.shapes[piece.kind][piece.rotation] {
            let x = square.x + piece.x, y = square.y + piece.y
            guard x >= 0, x < Self.width, y >= 0, y < Self.height, cells[y * Self.width + x] == 0 else { return false }
        }
        return true
    }

    private func dropped(_ from: Piece) -> Piece {
        var to = from
        var below = from
        below.y += 1
        while fits(below) {
            to = below
            below.y += 1
        }
        return to
    }

    /// What the stamp keeps of this piece: one character when dropping it straight down from the top, turned as it is,
    /// lands it in the same place; else its own moves in brackets.
    private var record: String {
        let left = Self.shapes[piece.kind][piece.rotation].map(\.x).min() ?? 0
        let top = Piece(kind: piece.kind, rotation: piece.rotation, x: piece.x, y: 0)
        if fits(top), dropped(top) == piece {
            return String(Self.dropAlphabet[piece.rotation * Self.width + piece.x + left])
        }
        return "(" + steps + ")"
    }

    private mutating func fix() {
        moves += record
        steps = ""
        pieces += 1
        for cell in piece.cells { cells[cell.y * Self.width + cell.x] = piece.kind + 1 }
        let kept = (0..<Self.height)
            .map { Array(cells[($0 * Self.width)..<(($0 + 1) * Self.width)]) }
            .filter { $0.contains(0) }
        let cleared = Self.height - kept.count
        if cleared > 0 {
            // at the level it was cleared on
            score += Self.rowPoints[cleared] * level
            rows += cleared
            cells = Array(repeating: 0, count: cleared * Self.width) + kept.flatMap { $0 }
        }
        piece = Self.start(nextKind)
        nextKind = Self.deal(&bag, &random)
        if !fits(piece) || moves.count >= Self.movesLimit { isOver = true }
    }
}
