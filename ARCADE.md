# Arcade: Snake, 2048 and Blocks on Kaspa

Native games in K's Arcade (Snake and 2048 since 2026-11-23, Blocks since 2026-12-25, K 5.6.1), next to Chess. Each finished game is
stamped on Kaspa, the indexer checks every stamp by replaying it, and the boards rank the best
checked score per address. A score shared as a post carries a challenge link.

App code: `KaChat/Services/ArcadeEngines.swift` (the games, pure and deterministic),
`KaChat/Services/ArcadeServices.swift` (stamp, own scores, boards, challenge links),
`KaChat/Views/Games/ArcadeViews.swift` (screens).

## 1. The stamp

A plaintext broadcast in the hidden room **`#kplay-arcade`**, sent by the player's chatting
address (the same broadcast transaction a public room message is), once when a game ends with a
score above 0:

```json
{"g":"<game id>","game":"snake","m":"12R 30U 41L","score":7,"seed":"9f2c41d07a3b55e1","type":"arcade","v":1}
```

| field | meaning |
|---|---|
| `type` | `"arcade"` |
| `v` | `1` |
| `game` | `"snake"`, `"2048"` or `"blocks"` |
| `g` | game id, a lowercase UUID chosen by the phone; one stamp per id |
| `seed` | the game's seed, 16 lowercase hex digits (a `UInt64`) |
| `score` | the score the game reached |
| `m` | the moves: Snake's turns (§3), 2048's swipes (§4), where each piece of Blocks went (§4b) |

Keys are sorted, no extra whitespace. The sender of the transaction is the player.

## 2. Chance: SplitMix64

All chance comes from SplitMix64 seeded with `seed`:

```
state = state + 0x9E3779B97F4A7C15        (wrapping)
z = state
z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9  (wrapping)
z = (z ^ (z >> 27)) * 0x94D049BB133111EB  (wrapping)
next = z ^ (z >> 31)
below(n) = next % n
```

Test vector: seed 42 gives `13679457532755275413`, then `2949826092126892291`.

## 3. Snake

- Board 16 x 16, x right, y down. The snake starts as (6,8) head, (5,8), (4,8), heading right.
- The apple: the empty cells listed row by row from the top left (y, then x), the apple on
  `empty[below(count)]`. Placed at the start and after every apple eaten.
- A tick: if a turn is recorded for this tick (the tick count before it), the heading becomes
  that direction (it is never the current heading or its opposite). Then the head moves one cell.
  - Off the board: game over.
  - Onto the apple: the snake grows (the tail stays), score + 1, a new apple.
  - Onto its body: game over. The tail cell counts only when eating (otherwise it moves away).
  - Otherwise the tail moves along.
- `m`: the turns, space separated, each the tick it was taken on followed by `U`, `D`, `L` or
  `R`, ticks strictly increasing: `"12R 30U 41L"`. Empty when it never turned.
- Replay: play ticks, taking the recorded turns, until game over. A turn that is the current
  heading or its opposite is invalid; a game that hasn't ended after 1,000,000 ticks is invalid.
- Test vector: seed `0000000000000001`, `m` = `"1D 3L"`: first apple (0,9), game over after
  11 ticks with score 0.

## 4. 2048

- Board 4 x 4, `tiles[y*4+x]`, 0 empty. Two tiles to start.
- A new tile: the empty cells row by row from the top left, the cell `empty[below(count)]`,
  value 4 when `below(10) == 0`, else 2.
- A move `U`, `D`, `L` or `R` slides every line toward that wall; equal neighbours merge once
  each, nearest the wall first; each merge adds the new tile's value to the score. A move that
  changes no tile is not a move: it is never recorded, and a stamp containing one is invalid.
  After every move a new tile appears. The game is over when no move changes the board.
- `m`: the moves as one string of letters, `"LURD..."`.
- Replay: play the moves; the score must equal `score`.
- Test vector: seed `0000000000000001` starts `[2,2,0,...0]`; `m` = `"LURDLURDLURD"` gives
  score 48 and tiles `[0,0,0,0, 0,0,0,4, 0,0,2,16, 2,2,4,2]`.

## 4b. Blocks

Falling pieces of four squares; a full row goes. Called Blocks, never by the well-known trademark.

- Board 10 wide, 18 high, x right, y down, `cells[y*10+x]`, all empty to start.
- Seven shapes, each in its own square box (squares as x,y), turn 0:

| # | box | squares | starts at x |
|---|---|---|---|
| 0 | 4 | 0,1 1,1 2,1 3,1 | 3 |
| 1 | 2 | 0,0 1,0 0,1 1,1 | 4 |
| 2 | 3 | 1,0 0,1 1,1 2,1 | 3 |
| 3 | 3 | 1,0 2,0 0,1 1,1 | 3 |
| 4 | 3 | 0,0 1,0 1,1 2,1 | 3 |
| 5 | 3 | 0,0 0,1 1,1 2,1 | 3 |
| 6 | 3 | 2,0 0,1 1,1 2,1 | 3 |

- A quarter turn clockwise in a box of n: (x,y) becomes (n-1-y, x). Turns are numbered 0 to 3.
- A piece's place is its box's top left corner; the box may hang over the side, its squares may not. It fits when every
  square is on the board and on an empty cell. A piece starts at turn 0, y 0.
- The order: a bag of `[0,1,2,3,4,5,6]` shuffled with `for i = 6 down to 1: swap(bag[i], bag[below(i+1)])`, dealt from
  the front; when it's empty, a new one. The piece falling and the one after it are both dealt at the start, and one more
  each time a piece is fixed. Chance is used for nothing else.
- Fixed: its squares fill, then every full row goes at once and what's above comes down. 1, 2, 3 or 4 rows at once score
  10, 30, 60 or 100, times the level before they went: `level = 1 + rows / 10` (whole number; rows cleared so far).
- Over when the next piece doesn't fit where it starts, or `m` has reached 12,000 characters.
- `m`: each piece in order, with nothing between them, as one of:
  - **One character**, a straight drop: its place in `0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcd` is
    `turn * 10 + the column of its leftmost square`. The piece is put there at y 0, must fit, and goes straight down as
    far as it can.
  - **Its moves in brackets**, when a straight drop wouldn't end there: from its start, `L` and `R` one column, `D` one
    row down, `C` a quarter turn clockwise. A turn that doesn't fit is tried moved by (-1,0), (1,0), (0,-1), (-2,0),
    (2,0), the first that fits. Every move must be possible, and the piece must have nothing under it to fall into at
    the end.
- Replay: play every piece; none may come after the game is over, the game must be over at the end, and the score must
  equal `score`.
- Test vector: seed `0000000000000157`, `m` = `"114I2AEHUX7BWWEYbXJ3HG3HBHbbAD1BHVFZ(CRDDDDDC)F24"` gives score 70, 4 rows,
  40 pieces, over.

## 5. The boards (indexer)

`GET /arcade/leaderboard?game=snake|2048|blocks&period=month|all&limit=100`

```json
{"game":"snake","period":"month","since":1793000000000,"games":412,
 "players":[{"address":"kaspa:...","score":57,"at":1793123456789,"tx":"<txid>"}]}
```

- Counts only stamps that replay to their `score` (§3, §4, §4b), one per `g`, from the transaction's
  sender. `month` is the calendar month (UTC) the chess boards use; `all` is everything.
- One row per address: its best score in the period, the earlier stamp on a tie. Highest first.
- `games`: checked stamps in the period.
- The app falls back to the player's own stamped scores when this isn't served yet.

## 6. Challenge links

`kachatarcade://<game>?score=<n>&by=<address>&game=<game id>`

The game-over sheet's Share as a Post writes "I scored 1,240 in Snake on K. Think you can beat
it?" and this link; a post shows it as a card (`KaPostArcadeChallengeCard`) whose Play opens the
game in Arcade with "<who> scored 1,240 in Snake. Can you beat it?". Only the game has to be
valid; a bad score or address is dropped. The scheme is registered by the app.

## Known limits

- The phone picks the seed, so a player could look for a kind seed before playing.
- A bot can play perfectly; as with chess bots, a stamp proves the game was played as recorded,
  not by whom.
- Each stamp costs a network fee from the chatting address; a game with no KAS there isn't
  stamped (the sheet says why).
