# Board

The board subsystem owns the chess representation and everything that can be
decided from it alone: the `Position` object, bitboard attack tables, legal move
generation, Zobrist hashing, draw detection, and FEN. It lives in
`src/engine/board/` at the bottom of the engine zone — it imports nothing outside
`engine/`, and nothing it ships reaches for the NNUE or the OS (its fuzz root,
`fuzz_targets.zig`, drives the evaluation as a test). Its edges upward reach the
state layer — `position.zig` and `move_do.zig` import `worker_histories`, and
`position.zig` `worker_layout` too — plus `position.zig`'s `@import("search")`,
declared at the top of the file and unused in its body. See
[architecture.md](architecture.md) for the zones and the module graph; the Zig
patterns behind the hot path are in [idiomatic-zig.md](idiomatic-zig.md);
build and gate commands are in [CONTRIBUTING](../CONTRIBUTING.md).

## Modules

`position.zig` is a **facade**: it re-exports the public surface and owns
`initRuntime()`, but the code lives in leaves below it. Every leaf depends only on
other leaves, so the board graph is a DAG with `position` at its root.

| File | Owns |
| --- | --- |
| **Types and primitives** | |
| `position_types.zig` | `Position`, `StateInfo`, `DirtyPiece`, `DirtyThreats`; the size/alignment asserts |
| `board_core.zig` | piece/color/file/move-type constants, move-word decoders, square helpers, the pawn-attack table |
| `score.zig` | `classify()` — score → non-decisive / tablebase / mate, in plies |
| **Bitboards** | |
| `bitboard_geom.zig` | pure square/file/rank math and the from-scratch attack generators used to build the tables |
| `bitboard.zig` | the runtime magic-bitboard slider tables, the `bothAttacks` dispatch and `bothAttacksMagic`, leaper and pseudo-attack tables, `between` / `line` / `rayPass` / `diag` / `antiDiag` |
| `bitboard_dual.zig` | the AVX2 dual-hyperbola-quintessence path: `DualMagic`, `dual_magics`, `rank_attacks`, `initDualMagics`, `bothAttacksAvx2`, and the `use_avx2` / `use_gfni_rank` tier gates |
| `move_do_pieces.zig` | the board mutators — `putPiece` / `removePiece` / `movePieceQuiet` / `swapPiece` and their `*Dts` threat-recording forms, with all four `updatePieceThreats` and both `updatePieceThreatsRays` call sites |
| `threats_rayspace_avx512.zig` | the avx512icl threat updates in ray space: `Focus`, `discoveries`, and the `updateOnPiece` / `updateOnMove` / `updateOnSwap` entry points |
| **Position** | |
| `position.zig` | the facade: re-exports, `initRuntime()`, self-registration of the snapshot hook |
| `position_query.zig` | read-only accessors (`sideToMove`, `gamePly`, `hasCheckers`, `wdlMaterial`) and the snapshot fills |
| `position_lifecycle.zig` | `create` / `destroy` / `setPositionState` / `doMoveState` — the graph-sized wrappers |
| `position_snapshot.zig` | `PositionSnapshot` plus the `fill_fn` hook seam |
| `state_setup.zig` | derived-state (re)computation: `setState`, `setExtraBitboards`, `updateSliderBlockers`, `setCastlingRight` |
| `state_list.zig` | `StateList` / `PendingStateStorage` — the pointer-stable `StateInfo` chain the engine holds |
| **Moves** | |
| `move_do.zig` | `doMove` / `undoMove` / `doNullMove` / `undoNullMove`, `adjustKey50`, `prefetchKey`; it re-exports `putPiece` from `move_do_pieces.zig` |
| `move_do_threats.zig` | `updatePieceThreats` — the dirty-threat deltas the NNUE threat features consume |
| `movegen.zig` | the staged legal generators plus `generateLegal` |
| `movegen_splat_avx512.zig` | `splatPawnMoves`/`splatMoves` — the AVX512VBMI+VBMI2 vector fast path for packing a destination bitboard into move words |
| `legality.zig` | `legal`, `givesCheck`, `seeGe`, `attackersTo` |
| **Hashing and draws** | |
| `zobrist.zig` | the process-global `zob_*` tables and the cuckoo tables, built by `init()` |
| `repetition.zig` | `isDraw`, `isRepetition`, `hasRepeated`, `upcomingRepetition` |
| **Text** | |
| `fen_parse.zig` | `setPosition` — FEN → live `Position` |
| `fen.zig` | `formatFen`, `flipFen`, `buildEndgameFen` — the encode side (pure, no `Position`) |
| `uci_move.zig` | UCI move text ↔ raw move word, including the Chess960 castling encoding |
| **Tests** | |
| `board_props.zig` | the property tests (perft, round-trips, cross-checks) |
| `fuzz_targets.zig` | the coverage-guided `std.testing.fuzz` targets |

## The move word

A move is a bare `u16` everywhere in the tree — never a struct. `board_core.zig` owns the
encoding and every accessor is `inline`:

| Bits | Field | Accessor |
| --- | --- | --- |
| 0–5 | destination square | `moveTo` — `m & 0x3F` |
| 6–11 | origin square | `moveFrom` — `(m >> 6) & 0x3F` |
| 12–13 | promotion piece | `movePromotionType` — `((m >> 12) & 3) + 2`, biased so 0 reads as knight |
| 14–15 | move type | `moveTypeOf` — `mt_normal`, `mt_promotion`, `mt_en_passant`, `mt_castling` |

Two values are reserved and are **not** moves. `0` is "none" and `65` is the null move;
`search_common.moveIsOk` rejects exactly those two. Neither can collide with a real move,
because both encode `from == to`, which no legal move does — that is what lets the search
store a null move in `ss.current_move` and still have the ancestor walk read it correctly.
The promotion bias is why a `mt_normal` move's bits 12–13 are meaningless rather than
wrong: nothing reads them unless the type says promotion.

**Castling is encoded king-to-own-rook, not king-to-destination.** `movegen` emits
`makeSpecialMove(castling, ksq, castlingRookSquare(...))`, so `moveTo` on a castling move
returns the **rook's** square. This is upstream's Chess960-general form — in a shuffled
start position the king's destination is not derivable from a direction, but the rook it
castles with is unambiguous. `doCastlingDo` rewrites `to` to the king's real destination
during the make. Any code that reads `moveTo` without first checking `moveTypeOf` will
therefore be wrong on exactly castling moves, and only in Chess960 will the error be
visible as an illegal move rather than a merely odd one.

## Position and state

`Position` is the whole board object: the 64-square piece `board`, the
`by_type_bb` / `by_color_bb` bitboards, `piece_count`, the castling tables, a
pointer `st` to the current `StateInfo`, `game_ply`, `side_to_move`, `chess960`,
and the trailing NNUE scratch (`scratch_dp`, `scratch_dts`). `Position` is
`extern`, pinning declaration order: `board` is Piece[64], exactly one cache
line, and it is declared first so `piece_on()` — read by movepick scoring, SEE,
`givesCheck`, legality and every make/unmake — touches a single line, matching
upstream's layout. A plain struct would let Zig sort fields by descending
alignment instead, which pushes `board` well past offset 0 and off a single
line. `StateInfo`'s field order is still Zig's to choose; only its footprint is
contractual.

`StateInfo` carries the per-ply state: the Zobrist keys (`key`, `pawn_key`,
`material_key`, `minor_piece_key`, `non_pawn_key`), `non_pawn_material`,
`castling_rights`, `rule50`, `rep_window`, `ep_square`, `checkers_bb`,
`blockers_for_king`, `pinners`, `check_squares`, `threats`, `captured_piece`,
`repetition`, and `previous`. `rep_window` is how far back a repetition can lie:
it resets wherever `rule50` does and at a null move, so the repetition walks read
it rather than taking the min of two counters.

### The pinned footprints

`position_types.zig` asserts `@sizeOf(Position) == 1064`, `@alignOf(Position) == 8`,
`@sizeOf(StateInfo) == 232`, `@alignOf(StateInfo) == 8`. These are not cosmetic:
`src/engine/state/worker_layout.zig` pins the two widths as `position_size` /
`state_info_size` — the slot widths `setPosition` is handed — and embeds `root_pos` /
`root_state` as typed fields in the `Worker` block. `src/engine/state/position_storage.zig`
owns the engine's `pos` member as one aligned, zeroed block, sized with
`@sizeOf(position_types.Position)` rather than a literal so the block cannot end up
narrower than the object it holds. `position.zig` re-asserts
`@sizeOf(Position) <= worker_layout.position_size`;
`legality.zig` and `state_setup.zig` each re-assert the `StateInfo` width so a
layout change is caught where the type is read and written, not only where it is
defined.

### The state list

`state_list.zig` holds the engine's `states` member. Its contract:

- the list starts non-empty, with one zeroed root `StateInfo`;
- `reset()` drops to a single fresh root, `push()` appends one, `back()` returns
  the latest;
- **pointer stability is mandatory** — `doMove` writes into the newest record
  while earlier ones stay referenced through the `previous` chain, so every
  `StateInfo` is its own heap allocation and no address ever moves.

`PendingStateStorage` wraps a `StateList` with move semantics: the engine builds
the chain during position setup, then `moveOut()` hands ownership to the thread
pool and nulls the wrapper, so a later `destroy()` frees nothing.

### do_move / undo_move

`doMove(pos, m, new_st, gives_check, dp, dts, bank)` copies the carried prefix of the
current `StateInfo` into `new_st` field by field (not as a byte prefix), links
`new_st.previous = pos.st`, and re-points `pos.st` at it. It then incrementally
updates the keys and material, mutates the bitboards and board through the
threat-recording mutators, sets `ep_square` only when a double push is actually
capturable, recomputes `checkers_bb` and the check info, flips `side_to_move`,
and walks the `previous` chain to fill `st.repetition`. The trailing block
(`checkers_bb`, `blockers_for_king`, `pinners`, `check_squares`, `repetition`) is
recomputed, never copied.

The optional `bank: ?PrefetchBank` is issued right after every key this move touches
is final, before the checkers scan / `setExtraBitboards` / repetition walk that follow
it — so those give the five prefetch lines (the four correction bundles and the
pawn-history entry) free lead time before anything reads them. The child's TT cluster is
not among them: the search hints it once, before the make (upstream ed2f9bdce removed the
exact-key repeat as a duplicate). The
pawn-history line is the specific `[pc][to]` **slot** the next node's quiet-history
update reads, not the row base: a row is 1024 entries (2 KiB, 32 lines), so prefetching
offset 0 lands on the wrong line for any `(pc, to)` whose slot is past the first one.
`null` for every caller that is not the real search move-maker (see
[engine-search.md](engine-search.md)).

`undoMove(pos, m)` reverses the board mutation and then simply pops
`pos.st = pos.st.previous`. The popped record is still owned by the state list, so
the chain remains walkable.

```mermaid
flowchart LR
    R["root StateInfo<br/>previous = null"]
    S1["StateInfo (ply 1)"]
    S2["StateInfo (ply 2)"]
    P["Position.st"]

    S1 -->|previous| R
    S2 -->|previous| S1
    P -.->|points at the top| S2
```

`doNullMove` follows the same shape but copies the whole record, clears
`ep_square`, resets `rep_window`, clears `captured_piece` (a null move
captures nothing, so a copied stale value would corrupt prior-capture detection),
and flips the side.

`position_lifecycle.doMoveState` is the setup/perft entry point: it supplies fresh
`DirtyPiece` / `DirtyThreats` scratch and computes `gives_check` itself, for
callers that thread no accumulator delta.

### Dirty threats

`move_do_threats.updatePieceThreats` records the (attacker, attacked) pairs a
piece landing on or leaving a square changes, as packed `u32` `DirtyThreat` words
(`DirtyThreats.list_values`) the NNUE threat features later consume: bit 31 is
the add/remove flag, bits 16-19 the attacked piece, bits 12-15 the attacker's piece,
bits 6-11 the attacker's square, bits 0-5 the attacked square. The fields lie where the
threat tables want them, so the oriented word is the table index
([engine-eval.md](engine-eval.md)). Two calls per update — outgoing (PC on S threatens each square in `threatened`) and
incoming (each square in `sliders`/`incoming` threatens PC on S) — plus
`processSliders` for the discovered-threat half when `compute_ray` is set.

**All of its flag parameters are `comptime`.** `exclude_rays` is true only where a move
slides a piece, because only there can the other square of the move lie on the ray; every
other caller compiles the discovered-threat test without it. All six call sites in
`move_do_pieces.zig` — four of `updatePieceThreats`, two of `updatePieceThreatsRays` —
pass a literal — `putPiece` true, `removePiece` false, `movePiece` and
`swapPiece` false then true — and the parameter is read where it costs: inside
`processSliders`' loop where both records take it, again in each of the two trailing
loops, and stored into the template of every `DirtyThreat`, so it occupied a register
across a function already holding the occupancy, both attack sets and the ray masks. A
`comptime` parameter occupies none ([type-design.md](type-design.md): the cost rule
is about what a function *holds*, not what it is *parameterised by*). Measured on
`x86-64-sse41-popcnt` with both arms md5-pinned and the node counts identical: callgrind
8,811,385,603 → 8,795,907,833 instructions (−0.176%), and nine interleaved core-pinned
rounds of hardware counters agreeing at 0.998. Callgrind's branch simulator read
mispredicts as +1.80% on the same pair and the hardware read them flat — miss rate 3.770%
against 3.769% — which is the standing warning that a simulated branch model does not
decide a prediction question.

At `use_rayspace` (AVX512VBMI + AVX512VBMI2 — `threats_rayspace_avx512.zig`) none of that
walk runs. The updates are computed in **ray space**, as upstream's `geometry.h` does. One
byte permute turns the mailbox around a focus square into eight rays of eight bytes: byte 0
is a knight square, bytes 1 to 7 are the ray's squares by distance. A 64-bit mask then
answers a question for every slot at once:

* **the closest piece on each ray** is one subtraction per ray and one and-not
  (`Focus.at`);
* **the direct threats** are that mask intersected with what the piece attacks and with the
  pairs the feature set encodes, one table lookup each way (`outgoing`, `incoming`);
* **the discovered threats** pair a slider with the piece it sees across the focus square,
  which sits on the opposite ray, four rays on, so the pairing is a rotate (`discoveries`).

`vpcompressb` packs the selected squares and pieces, which shift into place as records and
are stored unmasked, up to 16 words at a time. `DirtyThreats.list_values` keeps a 16-slot
tail past ordinary usage precisely so this cannot run off the end; only `list_size` says
what is live.

The entry points follow the board edit, not the square. `updateOnMove` scans the origin and
the destination and makes the move on the mailbox; `updateOnSwap` serves both pieces from one
scan, since the occupancy does not change; `updateOnPiece` serves a lone put or remove.

The records are a **superset** of the scalar walk's. The direct pairs are filtered alike, but
a rook's discovered threat on a queen is recorded and then dropped by the feature indexer, and
a line the mover opens and closes again is recorded twice and cancels. The unit test therefore
applies the records to the threats an independent walk lists before the edit and requires the
threats after it, rather than comparing the two lists.

## Bitboards

A bitboard is a `u64`, one bit per square, index 0 = a1. `by_type_bb[0]` is total
occupancy; `by_type_bb[pt]` and `by_color_bb[c]` are intersected to select pieces.

`initRuntime()` in `position.zig` builds every table, in order, before any
position setup or search runs:

1. `board_core.initPawnAttacks()` — the `[2][64]` pawn attack table.
2. `bitboard.initSliderMagics()` — the magics, leaper tables, then derived tables.
3. `zobrist.init()` — the Zobrist and cuckoo tables (the cuckoo build calls
   `bitboard.attacks()`, so it must come last).

Everything built here is read-only afterwards; the single-threaded startup init is
the only writer.

### Magic bitboards

`initMagics` searches, per square and per slider type, a magic multiplier such
that `((occupied & mask) * magic) >> shift` indexes a collision-free slot in a
shared attack table (`rook_magic_attacks`, `bishop_magic_attacks`). Each entry is
filled from the `slidingAttack` ray-cast reference, so the table holds the same
attack sets the ray-cast reference computes, reached by one
mask/multiply/shift/load. `attacks(pt, sq, occupied)` dispatches: knights and
kings read a leaper table, bishops and rooks go through the magics, queens OR the
two.

`computeMagicIndex` has two forms, chosen at comptime by the BMI2 target feature.
On BMI2 targets it drops the multiply and per-square shift for a single
`@pext(occupied, mask)` — the mask bits compact into a dense `[0, 2^popcount)`
index directly. `initMagics` fills the table by that same
index, so both forms are collision-free and return the bit-identical attack set;
the fixed-shift multiply/shift form stays for non-BMI2 targets. Because the pext
fill never collides, the magic search on a BMI2 build validates on its first
candidate, so it costs almost nothing at startup.

### Dual hyperbola quintessence

`bothAttacks(sq, occupied)` returns a `DualAttacks{ bishop, rook }` in one call, for
the five sites that want both ray sets from the same square/occupancy: `attackersTo`
(board), `setExtraBitboards` (board), `updatePieceThreats` (board), `givesCheck`'s
en-passant case and `seeGe`'s queen branch (both legality). Sites that want only one
ray — `seeGe`'s pawn/bishop/rook branches, movegen's slider loop, `legal`'s slider test,
`movegen.computeThreats`' walk — call plain `attacks()`, as upstream's `see_ge` and
its threat bitboards call a single `attacks_bb`. That call is a
magic/PEXT lookup on EVERY tier, and that is a deliberate divergence on every tier:
upstream's `attacks_bb(pt, s, occupied)` runs `both_attacks_bb` — the vector dual pass
at AVX2, three scalar hyperbolas and a rank table below it — and keeps the lane asked
for. The two are value-identical, and upstream's form measured more instructions here on
an identical tree at every AVX2+ tier and at sse41 and ssse3 (the `d8f77ce4` and
`821e0960b` rows in `tools/upstream/README.md`), so this tree does not carry it.

At `use_avx2` (comptime, tracking the `#ifdef USE_AVX2` branch of upstream's
`both_attacks_bb`) `bothAttacks` runs upstream's dual hyperbola quintessence
instead of two magic lookups. Per square, `DualMagic` holds the file, the two
diagonals and the rank as one `@Vector(4, u64)`, in the order {file, diagonal, rank,
antidiagonal} — the RANK lane (index 2) is the zero one below `use_gfni_rank`, not the
fourth, plus `r = 2*squareBb(s)`
and `rr = 2*squareBb(63-s)`. One pass computes all three rays together:
`fwd = (occupied & masks) - r`, `rev = byteSwap(byteSwap(occupied & masks) - rr)`,
`result = (fwd ^ rev) & masks` — the classic o-2r hyperbola-quintessence identity,
run on 3 lanes at once instead of one ray at a time. The bishop set is `result[1] |
result[3]`, which LLVM lowers to `vextracti128` + `vpor`. Upstream's lanes are
{diagonal, antidiagonal, file, square} — the square rides in the lane this tree gives the
rank (`6d8ba9517`), a layout that cannot exist at `avx512icl`, where the GFNI rank fills
that lane — so it is not carried (`tools/upstream/README.md`). Below `use_gfni_rank` the rank ray is the one
direction the trick cannot fold in (a rank's 8 squares share a byte under a
per-lane byte-reversal), so it comes from `rank_attacks[file][inner_occupancy]`, a
64-entry-per-file `comptime` table built from `slidingAttack(ROOK, file, occ6 << 1)` —
`occ` zero-extends past bit 7, so the north/south rays run unblocked off the top of the
`u64` and the `u8` truncation drops them, leaving only the rank bits.

At `use_gfni_rank` — one tier, `x86-64-avx512icl` — it does fold in: `@bitReverse` on a
`@Vector(4, u64)` lowers to `vpshufb` plus `vgf2p8affineqb`, which is the real 64-bit
reversal, so the rank moves into the empty lane and the table, the shift and the scalar
load beside every call all go. `DualMagic.rank_file` and `.shift` become `void` there.

The index is the **6 inner bits** of the rank's occupancy, not all 8: a blocker on the
a- or h-file cannot shorten a ray that already stops at the board edge, so the two outer
bits never change the answer. Dropping them is what makes the table 512 B rather than
2 KB, and the lookup shifts one bit further (`occupied >> (shift + 1) & 0x3f`) while the
result still shifts back by the original per-rank `shift`. Widening the index back to 8
bits without also rebuilding the table from `occ` instead of `occ6 << 1` returns a ray
for the wrong occupancy.

Below `use_avx2`, `bothAttacks` is exactly `{ attacksBb(bishop), attacksBb(rook) }` — two
magic lookups, where upstream runs its scalar `both_attacks_bb`, which measured more
instructions here (the `821e0960b` row). Both forms are asserted bit-identical
by a dedicated cross-check test (every square, every single-bit occupancy, 10 000
random ones) and by the bench signature and `perft`, which are unchanged on every
ISA tier: `dual_magics` is built unconditionally (not just at `use_avx2`) so that test
can call the AVX2 form directly on any tier, and `rank_attacks` needs no runtime init
at all.

Upstream compiles no magic tables on any tier: hyperbola quintessence is its only slider
path. This tree keeps the magic tables at every tier (`initDerivedTables` below
bootstraps `line`/`between`/`rayPass` through the magic path), and every single-ray
`attacks()` site reads them at search time (above) — so both the footprint and the
single-ray dispatch differ from upstream on every tier, and only the both-rays dispatch
at `use_avx2` is upstream's algorithm.

### Derived geometry

`initDerivedTables` builds three square-pair tables from the magics:

| Table | Accessor | Meaning |
| --- | --- | --- |
| `line_bb` | `line(s1, s2)` | the full line through both squares extended to the edges, or 0 if unaligned |
| `between_bb` | `between(s1, s2)` | the squares strictly between, plus `s2` |
| `ray_pass_bb` | `rayPass(s1, s2)` | from `s1`'s attacks along the `s1`–`s2` line, the squares at or beyond `s2` |

`pseudoAttacks(pt, sq)` reads the occupancy-free attack set — a slider's
empty-board reach depends only on its square, so it is a table read rather than a
trip through the magic pipeline.

## Move generation and legality

`movegen.zig` generates into a caller-supplied `[]u16` slice — deliberately a slice and not
`[*]u16`, so a ReleaseSafe build can trap a generator that over-emits — and returns a count. Moves
are 16-bit words: `to` in bits 0–5, `from` in bits 6–11, the promotion piece in
bits 12–13, the move type in bits 14–15 (`normal` / `promotion` / `en_passant` /
`castling`). Castling is encoded king-captures-rook.

| Generator | Target |
| --- | --- |
| `generateCaptures` | enemy pieces |
| `generateQuiets` | empty squares |
| `generateEvasions` | the squares between the king and the single checker (king moves only, under double check) |
| `generateLegal` | the evasions in check, otherwise the captures followed by the quiets — upstream's `generate<ALL>` |

Every generator emits LEGAL moves only (upstream `400c23f97`); nothing filters a list
afterwards. `generateAll` is instantiated per color and per `GenType` at comptime, so
the color and kind branches vanish. It emits pawn moves, then knight/bishop/rook/queen
moves, then king moves, then castling (quiets only). The order is observable — root
moves are built from `generateLegal`'s list, and list order is the tiebreak between
equal-scoring moves — so it follows upstream's exactly, down to emitting each piece
type's unpinned pieces before its pinned ones.

`splatPawnMoves`/`splatMoves` pack a destination bitboard into move words. At
`use_avx512_movegen` (AVX512VBMI + AVX512VBMI2 — `movegen_splat_avx512.zig`) both do
it in one vector pass, as upstream's `splat_pawn_moves`/`splat_moves` do
(movegen.cpp:36-82): `compress` (the same `llvm.x86.avx512.mask.compress.v64i8` call
`threats_rayspace_avx512.zig` uses) turns the destination bitboard into a packed square
list, widened to `i16`, packed into `Move` words with a saturating subtract (pawn
pushes, `to - offset` for every destination) or a fixed `from` (piece moves), and
stored unmasked (8 or 32 words) — `MoveWriter`'s shared `[256]u16` scratch buffer
always has the headroom (true legal-move max is 218) the unmasked store needs past
the true count. Below that tier, both fall back to the scalar `pop_lsb`-then-pack
loop, upstream's own non-vector path.

### Legality

The generators build legality in, from three things the make already derived:

- **pins** — a pinned knight does not move, a pinned slider keeps to `line(ksq, from)`,
  and a pinned pawn pushes only when pinned on the king's file and captures only along
  the king's `diag` / `antiDiag`;
- **king safety** — the king steps only onto squares outside `threats[0]`, the squares
  the other side attacks with rays running THROUGH our king, so stepping back along a
  checking line is refused;
- **castling** — every square between the king and its destination must be outside
  `threats[0]`, and the castling rook must not be one of our king's blockers. The rook
  test runs whatever `UCI_Chess960` says: a `K`/`Q` token adopts the first rook it meets,
  so a standard-option game can still hold a 960 geometry, and a corner rook in standard
  geometry is never a blocker, so the test always passes there.

En passant needs nothing extra: `doMove` and the FEN parser set `ep_square` only when the
capture is legal.

`legal(pos, m)` answers the same question for a move the generators did not hand over —
a TT move, which SMP races or key aliasing can corrupt, or a ponder candidate. A
non-normal move falls back to `generateLegal` membership; otherwise it checks the piece,
its geometry and, for a king, `threats[0]`, and for anything else the check and the pin.
`board_props` holds the two answers together in both directions on every child of five
positions.

The other predicates in `legality.zig`:

| Function | Answers |
| --- | --- |
| `givesCheck(pos, m)` | does `m` check, without playing it: direct via `check_squares[pt]`, discovered via `blockers_for_king[them]`, plus the promotion / en-passant / castling special cases |
| `seeGe(pos, m, t)` | is the static exchange evaluation of `m` at least `t` — the swap-off loop, skipping attackers pinned against their own king |
| `attackersTo(pos, s, occ)` | the bitboard of all pieces attacking `s` |

`state_setup.updateSliderBlockers` maintains the pin data both sides read: for
each enemy sniper aligned with our king, if exactly one piece stands between, that
piece is a blocker, and if it is ours the sniper is a pinner. `setExtraBitboards` runs
it for both colors and refills `check_squares[pt]` — the squares from which each piece
type would check the side not to move. All of it runs on every `doMove` and
`doNullMove`, and on `setState` after a FEN parse. It leaves `threats` — what the side not
to move attacks, by piece type through rook, and all of it in `threats[0]` — UNFILLED,
marked by an empty `threats[0]`, and `movegen.threatsBy` fills them on first read
(upstream's lazy `threats_by`, 6a9ec5c33): an empty total is never a real one, since the
side not to move always has a king. A node that never generates a king move, tests one
for legality, scores a move list or reads a capture-history entry never pays for them -- and the generators ask only once the
king has a target square to mask (upstream 6572ff80a), so a capture list whose king has
nothing to take does not fill them either.

## Zobrist, repetition, FEN

`zobrist.zig` holds the process-global tables, built by `init()` from a
fixed-seed xorshift64\* PRNG: `zob_psq` (piece × square), `zob_enpassant` (by
file), `zob_castling` (by rights mask), and the cuckoo tables. Every drawn key is shifted
up one bit, and `zob_side_val` is the constant 1, so bit 0 of `st.key` IS the side to move
(upstream 20584a026) — `setState` starts the key at `side_to_move` and an empty pawn
structure keys to 0. The pawn, minor-piece and non-pawn keys are stored without the side;
their readers fold it in (`shared_history`). Pawn entries on the promotion ranks are
zeroed — a pawn cannot stand there.

`doMove` maintains `key` and the auxiliary keys incrementally; `state_setup.setState`
recomputes all of them from the board after a FEN parse. The two must agree. The
fuzz targets assert only that a make/unmake restores the key; no gate compares the
incremental key against a `setState` recomputation.

`repetition.zig`:

| Function | Detects |
| --- | --- |
| `isDraw(pos, ply)` | `rule50 > 99` with a legal continuation, or a repetition |
| `isRepetition(pos, ply)` | `st.repetition` is set and within the current search |
| `hasRepeated(pos)` | any repetition in the live chain |
| `upcomingRepetition(pos, ply)` | a reversible move exists that *would* repeat — the cuckoo hash test, used for cycle detection before playing it |

The cuckoo tables index every reversible move by the Zobrist delta it produces, so
`upcomingRepetition` can test for a no-progress cycle with two hash probes per
candidate ply rather than a move-by-move search.

`fen_parse.setPosition` zeroes the `Position` and its root `StateInfo`, then walks
the six FEN fields: placement (rejecting >32 pieces, pawns on the first or eighth
rank, and any king count other than one per side), active color, castling
availability (both `KQkq` and Chess960 file letters: `K`/`Q` scan from the corner for the
actual rook and king, a file letter names the rook and takes the king's square, which must
sit on the first rank between files B and G), the en-passant square (kept only if a pawn
can *legally* capture there), and the two counters. It finishes with `setState` and rejects a
position where the side not to move can be captured. It returns `null` on success
or an owned error string.

`fen.zig` is the encode side and takes raw primitives rather than a `Position`, so
it stays a pure std leaf: `formatFen` renders placement, side, castling (Chess960
rook files when enabled), en passant, and the counters; `flipFen` mirrors ranks
and swaps all case, an involution; `buildEndgameFen` synthesizes a board from an
endgame code such as `KQvK`.

## The snapshot hook

`uci_move.zig` asks the board to *fill me a snapshot* of the position it parses a move
against. The `position` module declares an edge to `search_driver`, which imports
`uci_move`, so importing the facade back would cycle the module graph.

`position_snapshot.zig` is a shared leaf both already import, so it declares the seam:

```zig
pub var fill_fn: *const fn (pos: *const Position, out: *PositionSnapshot) void = …stub;
```

`position.initRuntime()` registers the real implementation
(`position_query.fillSnapshot`) before anything else runs. It is the **only hook in the
tree not registered by the composition root** — every other one is installed by
`main.zig`; see
[the composition root and the cycle-break hooks](architecture.md#the-composition-root-and-the-cycle-break-hooks).

The hook is non-optional and defaults to a named panic stub rather than `null`, so an
unregistered hook fails fast naming itself instead of tripping an opaque null-unwrap.
Its declared failure mode is *loud*, which is what `zig build hook-lint` checks.

## Invariants

`board_props.zig` runs in `zig build test` — no engine binary, no golden file,
just the board path (`initRuntime` → `setPosition` → `generateLegal` →
`doMoveState` / `undoMove`).

| Invariant | Check |
| --- | --- |
| **Perft** | node counts to published Stockfish/CPW references, from the start position, Kiwipete, and CPW positions 3–5 — an end-to-end property over movegen *and* make/unmake together. Shallow, like the `perft` golden gate: the depths that catch a rare pin/en-passant/under-promotion interaction cost minutes, so they live in the nightly lane ([tooling-ci](tooling-ci.md)) |
| **Make/unmake round-trip** | do then immediately undo every legal move; `key`, both bitboard arrays, `board`, and `piece_count` must be identical |
| **Null-move round-trip** | side and key change, then both restore exactly |
| **FEN round-trip** | `setPosition` then `formatFen` returns the input string |
| **FEN rejection** | malformed input is rejected with a message, never accepted or crashed |
| **movegen ↔ legality** | at the root and every child, every move `generateLegal` emits satisfies the standalone `legal()`, and every normal from-to move `legal()` accepts is in the list — catches drift perft can hide when two errors cancel in the count |
| **givesCheck** | the prediction must match ground truth (play the move, ask `hasCheckers`, undo) for every legal move |
| **SEE** | `seeGe` classifies a pawn taking an undefended queen as winning at increasing thresholds, and a queen taking a pawn-defended pawn as losing |
| **Repetition** | a knights-out-and-back line returns to the start key and `hasRepeated` fires exactly when the cycle closes |
| **50-move** | `isDraw` fires once `rule50` exceeds 99 in a non-mate position |
| **Parser robustness** | a fixed-seed PRNG fuzz over a FEN-shaped alphabet: `setPosition` must reject the input or accept it without crashing, and any accepted position must survive movegen plus one make/unmake; nothing checks an accepted position for consistency |
| **Compilation** | `refAllDecls` over `position`, `movegen`, and `worker_layout` |

`fuzz_targets.zig` is a separate artifact wired to `zig build fuzz`, deliberately
outside `zig build test`. It is built in the safe mode whatever `-Doptimize` says
(`build/tests.zig` forces it), so a discovered crash trips a Zig safety check. Its
targets are coverage-guided rather than random:

| Target | Asserts |
| --- | --- |
| `fuzzSetPosition` | the parser tolerates arbitrary input |
| `fuzzRandomGame` | deep legal-move lines make and unwind cleanly |
| `fuzzKeyStability` | the incremental Zobrist key is restored byte-exactly after a deep line unwinds |
| `fuzzAllMovesKeyStability` | *every* legal move at a reached board restores the key on undo, so no move category can hide behind a quiet leading move |
| `fuzzLegalMoveWellFormedness` | no `from == to` and no duplicates in the legal list |
| `fuzzMoveCountStability` | make/unmake of every move leaves the legal-move count unchanged — catches corruption that restores the key but not the board |
| `fuzzNnueEval` | the NNUE evaluation of a reached position is finite |
| `fuzzShallowSearch` | a shallow headless search returns a root-legal move and a finite score |
