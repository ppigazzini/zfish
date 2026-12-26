const std = @import("std");

/// Alias back the pure bitboard-math helpers, which live in a std-only leaf now
/// (Zig top-level decls are order-independent, so callers above are unaffected).
const nnue_feature_bb = @import("nnue_feature_bb.zig");
const makePiece = nnue_feature_bb.makePiece;
const shift = nnue_feature_bb.shift;
const attacksBb = nnue_feature_bb.attacksBb;
const popLsb = nnue_feature_bb.popLsb;
const squareBb = nnue_feature_bb.squareBb;

comptime {
    @setEvalBranchQuota(200000);
}

pub const HalfDiff = struct {
    from: u8,
    to: u8,
    pc: u8,
    remove_sq: u8,
    add_sq: u8,
    remove_pc: u8,
    add_pc: u8,
};

pub const DirtyThreatRaw = struct {
    data: u32,
};

pub const FullDiff = struct {
    us: u8,
    prev_ksq: u8,
    ksq: u8,
};

pub const HalfThreatParams = struct {
    perspective: u8,
    square: u8,
    piece: u8,
    king_square: u8,
};

/// Index a K32H3 feature WITHIN its block -- upstream K32H3::make_index: the square xor'd
/// with one entry of half_offsets, which folds the orientation, the piece-square base and
/// the king bucket into a single u16. The block is not in the index; it picks the run of
/// weight rows the index addresses (`nnue_ft.featureTransformerPsqWeights`).
pub fn halfMakeIndex(params: HalfThreatParams) u32 {
    const row = @as(usize, params.perspective) * 64 + params.king_square;
    return @as(u32, params.square) ^ half_offsets[row][params.piece];
}

/// Name the K32H3 piece-square block `perspective` evaluates in, in order of increasing
/// heavy material -- upstream K32H3::block: 2 while its opponent has a queen, else 1 while
/// any rook or queen is on the board, else 0. `nnue_dimensions.psq_blocks` counts them.
pub fn halfBlock(by_type: *const [8]u64, by_color: *const [2]u64, perspective: u8) u8 {
    if (by_color[perspective ^ 1] & by_type[queen_piece_type] != 0) return 2;
    return @intFromBool(by_type[rook_piece_type] | by_type[queen_piece_type] != 0);
}

/// Say whether a ply's piece diff forces a K32H3 refresh for `perspective` -- upstream
/// K32H3::requires_refresh. Every index is keyed on that side's king square and every row
/// on its block, so either one changing invalidates the whole accumulation: the king
/// moving, or the perspective's block before the ply differing from the block it is
/// evaluated in. The caller passes the live block as `block_after` for every slot it walks:
/// a slot it passes kept its block, so the first that did not is where it stops.
pub fn halfRequiresRefresh(diff: HalfDiff, perspective: u8, block_before: u8, block_after: u8) bool {
    return diff.pc == makePiece(perspective, king_piece_type) or block_before != block_after;
}

/// Index the threat a dirty-threat record names, once `threatRouteMask` has oriented it.
/// The record's low fifteen bits are its place in the attack table, and the byte above the
/// two squares is its row of the pair table. A pair that names no feature indexes at or past
/// `full_dimensions`, which every caller drops. Bit 31 is not read.
pub inline fn threatIndex(oriented: u32) u32 {
    const entry: u32 = threat_attack[oriented & 0x7fff];
    return threat_pair[(oriented >> 12) & 0xff][entry >> threat_less_shift] + (entry & threat_attack_mask);
}

/// Build the mask that orients a whole dirty-threat record in ONE xor: every
/// oriented operand of threatIndex is a per-field xor whose field never
/// crosses its own lane -- to^orientation (bits 0-5), from^orientation
/// (6-11), attacker^swap (12-15), attacked^swap (16-19) -- so broadcasting
/// orientation and swap onto their field offsets folds the per-entry work to
/// `record ^ mask`. Bit 31 carries the routing polarity: xor it with !forward
/// so a set sign bit always means "append to added" (upstream
/// append_changed_indices' `insert = add ? added : removed` becomes one sign
/// test). The mask is per (perspective, king square, direction) -- invariant
/// across one evaluateSide walk -- so the caller builds it once per walk, not
/// per ply.
pub fn threatRouteMask(perspective: u8, king_square: u8, forward: bool) u32 {
    const orientation: u32 = orient_tbl[king_square] ^ (56 * @as(u32, perspective));
    const swap: u32 = 8 * @as(u32, perspective);
    return orientation | (orientation << 6) | (swap << 12) | (swap << 16) |
        (if (forward) 0 else @as(u32, 0x8000_0000));
}

/// Route one ply's dirty-threat records into removed/added feature-index lists
/// -- upstream FullThreats::append_changed_indices, and like upstream's it
/// stays OUT of line: inlining this loop into the caller's SIMD apply pass
/// measurably re-shuffles the whole function's register allocation (+35.6 M
/// no-line-info glue Ir at d11), costing more than the call.
///
/// Tables, sum and walk order match the decode-then-index form exactly (see
/// threatRouteMask for the one-xor orientation), so both output lists are
/// byte-identical to it.
pub noinline fn fullAppendChanged(
    values: []const u32,
    route_mask: u32,
    removed_out: [*]u32,
    added_out: [*]u32,
) FullAppendChangedLens {
    const mask = route_mask;
    var removed_len: usize = 0;
    var added_len: usize = 0;
    for (values) |raw| {
        const x = raw ^ mask;
        const index = threatIndex(x);
        if (index >= full_dimensions) continue;
        if ((x >> 31) != 0) {
            added_out[added_len] = index;
            added_len += 1;
        } else {
            removed_out[removed_len] = index;
            removed_len += 1;
        }
    }
    return .{ .removed = removed_len, .added = added_len };
}

/// Decode each dirty-threat record ONCE and index it for both perspectives --
/// FullThreats::append_changed_indices_both. The record's fields (from, to, attacker,
/// attacked) and its add/remove polarity are perspective-independent; only the
/// orientation each is read under is not, which is exactly what the two route masks
/// carry. So load `raw` once and xor it twice.
///
/// The routing bit is shared and that is not an accident: bit 31 of a mask is set only
/// for a BACKWARD walk, and the shared walk is forward-only, so `x >> 31 == raw >> 31`
/// on both sides. Each index still gets its OWN bound test -- one perspective can drop
/// a record the other keeps, so the two lists need not be the same length.
pub noinline fn fullAppendChangedBoth(
    values: []const u32,
    white_mask: u32,
    black_mask: u32,
    w_removed_out: [*]u32,
    w_added_out: [*]u32,
    b_removed_out: [*]u32,
    b_added_out: [*]u32,
) struct { w: FullAppendChangedLens, b: FullAppendChangedLens } {
    // Index the two destination lists instead of branching to them. The added/removed flag
    // is the record's sign bit and it is near-random across a ply's threat diff, so the two
    // `if (to_added)` below were an UNPREDICTABLE branch taken twice per record. Selecting
    // `{removed, added}[k]` makes the destination a load, and the flag stops reaching the
    // predictor at all. The bound test on each index is a DIFFERENT branch and stays: one
    // perspective can drop a record the other keeps.
    var w_out = [2][*]u32{ w_removed_out, w_added_out };
    var w_len = [2]usize{ 0, 0 };
    var b_out = [2][*]u32{ b_removed_out, b_added_out };
    var b_len = [2]usize{ 0, 0 };
    for (values) |raw| {
        const k: usize = raw >> 31;

        const w_index = threatIndex(raw ^ white_mask);
        if (w_index < full_dimensions) {
            w_out[k][w_len[k]] = w_index;
            w_len[k] += 1;
        }

        const b_index = threatIndex(raw ^ black_mask);
        if (b_index < full_dimensions) {
            b_out[k][b_len[k]] = b_index;
            b_len[k] += 1;
        }
    }
    return .{
        .w = .{ .removed = w_len[0], .added = w_len[1] },
        .b = .{ .removed = b_len[0], .added = b_len[1] },
    };
}

pub fn fullAppendActive(
    result: *FullAppendResult,
    perspective: u8,
    king_square: u8,
    piece_array: [*]const u8,
    by_type: *const [8]u64,
    by_color: *const [2]u64,
) void {
    // Read the Position's cached bitboards instead of rebuilding ~10 of them with 64-square
    // board[] scans on every refresh: the nnue piece/square encoding matches the engine's, so
    // all-pieces == by_type[0], all-pawns == by_type[PAWN], and (color,type) sets ==
    // by_color[color] & by_type[type]. board[] is still read for the per-target attacked piece.
    const pieces = piece_array[0..square_count];
    const occupied = by_type[0];
    const pawns = by_type[pawn_piece_type];

    // Restrict each attacker's targets to the piece types its full_map row can
    // ever index in range -- upstream append_active_indices' pawnTargets /
    // minorSliderTargets / queenTargets -- so no threatIndex call is spent on
    // a target the `< full_dimensions` filter would discard (kings are never
    // targets; pawns now threaten only knights and rooks -- pawn-pawn pairs moved
    // to the PP_3Wide feature set; bishops and rooks never threaten queens). The
    // filter still catches the pair-specific exclusions.
    const pawn_targets = by_type[knight_piece_type] | by_type[rook_piece_type];
    const minor_slider_targets = pawns | by_type[knight_piece_type] | by_type[bishop_piece_type] | by_type[rook_piece_type];
    const queen_targets = minor_slider_targets | by_type[queen_piece_type];

    result.len = 0;
    const mask = threatRouteMask(perspective, king_square, true);

    // Both colours' pawn attacks first, one call per direction -- upstream 68f7925d. The
    // colour loop below is absolute (WHITE, BLACK) rather than perspective-relative: the
    // accumulator SUMS the rows this list names, so the order it names them in is not an
    // observable.
    appendActivePawnThreats(result, pieces, pawn_targets, by_color[white] & pawns, mask, white, north_east);
    appendActivePawnThreats(result, pieces, pawn_targets, by_color[white] & pawns, mask, white, north_west);
    appendActivePawnThreats(result, pieces, pawn_targets, by_color[black] & pawns, mask, black, south_west);
    appendActivePawnThreats(result, pieces, pawn_targets, by_color[black] & pawns, mask, black, south_east);

    var color: u8 = 0;

    while (color < 2) : (color += 1) {
        // Unroll the piece types at comptime so each attacksBb call resolves to its own
        // attack kernel directly -- the runtime-typed form dispatched through a jump
        // table once per attacker, an indirect branch the predictor keeps missing.
        inline for ([_]u8{ knight_piece_type, bishop_piece_type, rook_piece_type, queen_piece_type }) |piece_type| {
            const attacker = makePiece(color, piece_type);
            const targets = if (piece_type == knight_piece_type or piece_type == queen_piece_type) queen_targets else minor_slider_targets;
            var attackers = by_color[color] & by_type[piece_type];
            while (attackers != 0) {
                const from = popLsb(&attackers);
                var attacks = attacksBb(piece_type, from, occupied) & targets;
                while (attacks != 0) {
                    const to = popLsb(&attacks);
                    appendFullActiveIndex(result, mask, attacker, from, to, pieces[to]);
                }
            }
        }
    }
}

pub fn fullRequiresRefresh(diff: FullDiff, perspective: u8) bool {
    return perspective == diff.us and (((@as(i8, @bitCast(diff.ksq)) & 0b100) != (@as(i8, @bitCast(diff.prev_ksq)) & 0b100)));
}

/// Emit one colour's pawn threats in ONE direction. Only the two diagonal attacks exist now: the
/// pusher (pawn-in-front) input was removed with SFNNv16 -- pawn-pawn relationships live in the
/// PP_3Wide feature set.
fn appendActivePawnThreats(
    result: *FullAppendResult,
    pieces: []const u8,
    pawn_targets: u64,
    color_pawns: u64,
    mask: u32,
    color: u8,
    attack_dir: i8,
) void {
    const attacker = makePiece(color, pawn_piece_type);
    processPawnAttacks(result, mask, attacker, pieces, shift(attack_dir, color_pawns) & pawn_targets, attack_dir);
}

fn processPawnAttacks(
    result: *FullAppendResult,
    mask: u32,
    attacker: u8,
    pieces: []const u8,
    attacks: u64,
    attack_dir: i8,
) void {
    var pending = attacks;
    while (pending != 0) {
        const to = popLsb(&pending);
        const from: usize = @intCast(@as(i32, @intCast(to)) - @as(i32, attack_dir));
        appendFullActiveIndex(result, mask, attacker, from, to, pieces[to]);
    }
}

fn appendFullActiveIndex(
    result: *FullAppendResult,
    mask: u32,
    attacker: u8,
    from_sq: usize,
    to_sq: usize,
    attacked: u8,
) void {
    const record = (@as(u32, attacked) << 16) | (@as(u32, attacker) << 12) |
        (@as(u32, @intCast(from_sq)) << 6) | @as(u32, @intCast(to_sq));
    const index = threatIndex(record ^ mask);

    if (index < full_dimensions) {
        std.debug.assert(result.len < result.indices.len);
        result.indices[result.len] = index;
        result.len += 1;
    }
}

/// Re-export the AVX512VBMI+VBMI2 vector fast path for the refresh-time K32H3
/// index write (nnue_feature_write_avx512.zig), so nnue_acc_update.zig -- which
/// already imports this module by name -- reaches it without a second relative import
/// of the same file: nnue_feature_write_avx512.zig also relative-imports
/// nnue_feature_luts.zig below, and Zig requires every relative-imported file belong
/// to exactly one module, so nnue_acc_update.zig (a different module, "nnue_accumulator")
/// cannot import it directly without that file ending up claimed by two modules at once.
/// Re-export the PP_3Wide (pawn-pair) feature set, which lives in its own leaf now
/// (nnue_feature_pp.zig). Callers reach it through this module exactly as before.
const nnue_feature_pp = @import("nnue_feature_pp.zig");
pub const ppMakeIndex = nnue_feature_pp.ppMakeIndex;
pub const ppAppendActive = nnue_feature_pp.ppAppendActive;
pub const ppAppendChanged = nnue_feature_pp.ppAppendChanged;
pub const ppAppendChangedBoth = nnue_feature_pp.ppAppendChangedBoth;

const nnue_feature_write_avx512 = @import("nnue_feature_write_avx512.zig");
pub const use_avx512_nnue_feature = nnue_feature_write_avx512.use_avx512_nnue_feature;
pub const writeIndicesAvx512 = nnue_feature_write_avx512.writeIndices;

/// Re-import the split-out LUT tables and shared constants (nnue_feature_luts.zig).
const luts = @import("nnue_feature_luts.zig");
const piece_square_index = luts.piece_square_index;
const king_buckets = luts.king_buckets;
const orient_tbl = luts.orient_tbl;
const half_offsets = luts.half_offsets;
const threat_pair = luts.threat_pair;
const threat_attack = luts.threat_attack;
const threat_less_shift = luts.threat_less_shift;
const threat_attack_mask = luts.threat_attack_mask;
const full_dimensions = luts.full_dimensions;
pub const FullAppendResult = luts.FullAppendResult;
pub const FullAppendChangedLens = luts.FullAppendChangedLens;
const pp_index_base = luts.pp_index_base;
const pawn_pair_bb = luts.pawn_pair_bb;
const white = luts.white;
const black = luts.black;
const pawn_piece_type = luts.pawn_piece_type;
const knight_piece_type = luts.knight_piece_type;
const bishop_piece_type = luts.bishop_piece_type;
const rook_piece_type = luts.rook_piece_type;
const queen_piece_type = luts.queen_piece_type;
const king_piece_type = luts.king_piece_type;
const square_count = luts.square_count;
const sq_none = luts.sq_none;
const sq_a2 = luts.sq_a2;
const north_east = luts.north_east;
const north_west = luts.north_west;
const south_east = luts.south_east;
const south_west = luts.south_west;

test "halfMakeIndex: the offset table agrees with the unfolded formula everywhere" {
    for (0..2) |p| for (0..64) |ksq| for (0..64) |sq| for (0..16) |pc| {
        const flip: u32 = 56 * @as(u32, @intCast(p));
        const unfolded = (@as(u32, @intCast(sq)) ^ orient_tbl[ksq] ^ flip) +
            piece_square_index[p][pc] + king_buckets[ksq ^ (p * 56)];
        try std.testing.expectEqual(unfolded, halfMakeIndex(.{
            .perspective = @intCast(p),
            .square = @intCast(sq),
            .piece = @intCast(pc),
            .king_square = @intCast(ksq),
        }));
    };
}

test "halfRequiresRefresh: the own king, or the perspective's block changing" {
    const quiet: HalfDiff = .{ .from = 12, .to = 28, .pc = 1, .remove_sq = sq_none, .add_sq = sq_none, .remove_pc = 13, .add_pc = 13 };
    try std.testing.expect(!halfRequiresRefresh(quiet, white, 2, 2));
    var king_move = quiet;
    king_move.pc = 6;
    try std.testing.expect(halfRequiresRefresh(king_move, white, 1, 1));
    try std.testing.expect(!halfRequiresRefresh(king_move, black, 1, 1));
    // The block is the whole test of a capture or a promotion now: the diff's captured and
    // promoted bytes are not read at all.
    var takes_queen = quiet;
    takes_queen.remove_sq = 28;
    takes_queen.remove_pc = 13; // black queen
    try std.testing.expect(halfRequiresRefresh(takes_queen, white, 2, 1));
    try std.testing.expect(!halfRequiresRefresh(takes_queen, white, 2, 2)); // a second queen remains
    try std.testing.expect(halfRequiresRefresh(quiet, black, 1, 0));
    try std.testing.expect(halfRequiresRefresh(quiet, black, 0, 2));
}

test {
    @import("std").testing.refAllDecls(@This());
}
