// Hold the two accumulator steps that start from a REFRESH-CACHE ENTRY rather than from
// the previous slot: the entry diff itself, and the hybrid step built on two of them. Split out of nnue_acc_update.zig, which the god-file gate put over its line when
// the hybrid step landed. One-way: nnue_acc_update imports this, never the reverse.

const std = @import("std");
const position_types = @import("position_types");
const Position = position_types.Position;
const nnue_feature = @import("nnue_feature");

const nnue_acc_rowops = @import("nnue_acc_rowops");
const applyHybridDelta = nnue_acc_rowops.applyHybridDelta;

const nnue_ft = @import("nnue_ft");
const FeatureTransformer = nnue_ft.FeatureTransformer;
const featureTransformerPsqWeights = nnue_ft.featureTransformerPsqWeights;
const featureTransformerThreatWeights = nnue_ft.featureTransformerThreatWeights;

const nnue_refresh_cache = @import("nnue_refresh_cache");
const RefreshCache = nnue_refresh_cache.RefreshCache;
const cacheEntry = nnue_refresh_cache.cacheEntry;
const cacheEntryAccumulationMut = nnue_refresh_cache.cacheEntryAccumulationMut;
const cacheEntryPiecesMut = nnue_refresh_cache.cacheEntryPiecesMut;
const cacheEntryPieceBb = nnue_refresh_cache.cacheEntryPieceBb;
const setCacheEntryPieceBb = nnue_refresh_cache.setCacheEntryPieceBb;

const layout = @import("nnue_acc_layout.zig");
const psq_feature = layout.psq_feature;
const threat_feature = layout.threat_feature;
const sq_none = layout.sq_none;
const no_piece = layout.no_piece;
const psq_index_capacity = layout.psq_index_capacity;
const PsqIndex = layout.PsqIndex;
const threat_index_capacity = layout.threat_index_capacity;
const AccumulatorStack = layout.AccumulatorStack;
const computed_offset = layout.computed_offset;
const stateComputed = layout.stateComputed;
const stateBytesConst = layout.stateBytesConst;
const stateBytesMut = layout.stateBytesMut;
const stateAccumulationConst = layout.stateAccumulationConst;
const stateAccumulationMut = layout.stateAccumulationMut;
const psqDiff = layout.psqDiff;
const threatDiff = layout.threatDiff;

/// Diff a refresh-cache entry against a board and write the K32H3 removed/added index
/// lists -- upstream's append_changed_psq_indices (6706f98a8). The refresh needs it once
/// and update_accumulator_hybrid twice, against two different (entry, board) pairs, and
/// neither of the hybrid's is `pos` for the old bucket. The indices are relative to the
/// block; the caller hands the kernels that block's rows.
pub fn entryDiffIndices(
    entry_pieces: []const u8,
    entry_piece_bb: u64,
    board: *const [64]u8,
    board_piece_bb: u64,
    perspective: u8,
    king_square: u8,
    removed: *[psq_index_capacity]PsqIndex,
    added: *[psq_index_capacity]PsqIndex,
) struct { removed_len: usize, added_len: usize } {
    // Build the changed-square bitboard upstream's way (get_changed_pieces): compare 32
    // board bytes at a time against the cached pieces, movemask each compare into 32 mask
    // bits, and OR the two halves into one u64 -- no per-square loop touches an unchanged
    // square. On x86 the <32 x i1> compare result maps to pmovmskb, so bitcasting it to
    // u32 IS the movemask (lane i -> bit i); other backends keep the defined-ops
    // @select + @reduce form (vector memory layout is target-defined -- see the nnz mask
    // note in nnue_accumulator.zig).
    var changed_bb: u64 = 0;
    inline for (0..2) |chunk| {
        const off = chunk * 32;
        const old_v: @Vector(32, u8) = entry_pieces[off..][0..32].*;
        const new_v: @Vector(32, u8) = board[off..][0..32].*;
        const differs = old_v != new_v;
        const mask: u32 = if (comptime @import("builtin").target.cpu.arch == .x86_64)
            @bitCast(differs)
        else blk: {
            const lane_bits: @Vector(32, u32) = comptime bits: {
                var w: [32]u32 = undefined;
                for (&w, 0..) |*bit, i| bit.* = @as(u32, 1) << @intCast(i);
                break :bits w;
            };
            break :blk @reduce(.Or, @select(u32, differs, lane_bits, @as(@Vector(32, u32), @splat(0))));
        };
        changed_bb |= @as(u64, mask) << (chunk * 32);
    }

    // Split changed into removed/added by occupancy -- upstream's
    // `removedBB = changedBB & entry.pieceBB` / `addedBB = changedBB & pos.pieces()` --
    // then pop only the set bits: no piece-vs-no_piece branch per square, and a square
    // whose piece changed type or color lands in both lists. Each pop_lsb loop visits
    // squares in ascending order, so both lists match the retired per-square scan
    // byte-for-byte.
    const removed_bb = changed_bb & entry_piece_bb;
    const added_bb = changed_bb & board_piece_bb;
    var removed_len: usize = 0;
    var added_len: usize = 0;
    if (comptime nnue_feature.use_avx512_nnue_feature) {
        const result = nnue_feature.writeIndicesAvx512(
            entry_pieces,
            board,
            removed_bb,
            added_bb,
            perspective,
            king_square,
            removed,
            added,
        );
        removed_len = result.removed_len;
        added_len = result.added_len;
    } else {
        var removed_scan = removed_bb;
        var added_scan = added_bb;
        while (removed_scan != 0) : (removed_scan &= removed_scan - 1) {
            const sq: u8 = @intCast(@ctz(removed_scan));
            removed[removed_len] = @intCast(nnue_feature.halfMakeIndex(.{
                .perspective = perspective,
                .square = sq,
                .piece = entry_pieces[sq],
                .king_square = king_square,
            }));
            removed_len += 1;
        }
        while (added_scan != 0) : (added_scan &= added_scan - 1) {
            const sq: u8 = @intCast(@ctz(added_scan));
            added[added_len] = @intCast(nnue_feature.halfMakeIndex(.{
                .perspective = perspective,
                .square = sq,
                .piece = board[sq],
                .king_square = king_square,
            }));
            added_len += 1;
        }
    }
    return .{ .removed_len = removed_len, .added_len = added_len };
}

/// Take a slot that forces a refresh incrementally off the slot below it -- the step of
/// upstream's try_hybrid_update (d1579d706). The caller has checked that the king stayed
/// on its half and that the slot below is computed.
///
///   target = computed - <old entry> + <new entry> + <this ply's thr/pp delta>
///
/// Each entry is the refresh cache's K32H3 accumulation for one (block, king square):
/// the OLD one, under the block and king square the slot below was computed with, read
/// against the board before this ply; the NEW one, under this slot's, read against the
/// board after it. Neither board need be `pos`: the slot can sit below the top, so the
/// later plies are taken back on a copy of the piece array first. The threat and pawn-pair
/// orientation depends only on the king's half, which is why the computed accumulation
/// carries them across.
///
/// The new entry is brought up to date and stored, as the refresh does. The old entry's
/// diff is folded into the target unstored -- the same value as storing the old entry
/// first, since every step is a wrapping i16 add or subtract.
pub fn updateHybrid(
    perspective: u8,
    king_square: u8,
    block: u8,
    old_king_square: u8,
    old_block: u8,
    stack: *AccumulatorStack,
    pos: *const Position,
    feature_transformer: *const FeatureTransformer,
    cache: *RefreshCache,
    index: usize,
) void {
    // Recover the board at this slot, then the one before its ply.
    var pieces: [64]u8 align(64) = pos.board;
    var piece_bb = pos.by_type_bb[0];
    var later = layout.stackSize(stack) - 1;
    while (later > index) : (later -= 1) {
        layout.undoDirtyPiece(psqDiff(stateBytesConst(psq_feature, later, stack)), &pieces, &piece_bb);
    }
    var previous_pieces: [64]u8 align(64) = pieces;
    var previous_piece_bb = piece_bb;
    layout.undoDirtyPiece(psqDiff(stateBytesConst(psq_feature, index, stack)), &previous_pieces, &previous_piece_bb);

    const old_entry_ptr = cacheEntry(cache, old_block, old_king_square, perspective);
    const new_entry_ptr = cacheEntry(cache, block, king_square, perspective);

    // "Removed" is what must come OUT of the cache entry, "added" what must go IN, to turn
    // that entry into the accumulator we want -- for each entry against its own board.
    var old_removed: [psq_index_capacity]PsqIndex = undefined;
    var old_added: [psq_index_capacity]PsqIndex = undefined;
    const old_diff = entryDiffIndices(
        cacheEntryPiecesMut(old_entry_ptr),
        cacheEntryPieceBb(old_entry_ptr),
        &previous_pieces,
        previous_piece_bb,
        perspective,
        old_king_square,
        &old_removed,
        &old_added,
    );

    var new_removed: [psq_index_capacity]PsqIndex = undefined;
    var new_added: [psq_index_capacity]PsqIndex = undefined;
    const new_diff = entryDiffIndices(
        cacheEntryPiecesMut(new_entry_ptr),
        cacheEntryPieceBb(new_entry_ptr),
        &pieces,
        piece_bb,
        perspective,
        king_square,
        &new_removed,
        &new_added,
    );

    // This ply's threat + pawn-pair change, oriented at the NEW king square, forward.
    const thr_diff = threatDiff(stateBytesConst(threat_feature, index, stack));
    const route_mask = nnue_feature.threatRouteMask(perspective, king_square, true);
    var thr_removed: [threat_index_capacity]u32 = undefined;
    var thr_added: [threat_index_capacity]u32 = undefined;
    const thr_lens = nnue_feature.fullAppendChanged(
        @as([*]const u32, @ptrCast(&thr_diff.list.values))[0..thr_diff.list.size_],
        route_mask,
        &thr_removed,
        &thr_added,
    );
    const pp = nnue_feature.ppAppendChanged(perspective, king_square, &thr_diff.pp_before, &thr_diff.pp_after, &thr_removed, thr_lens.removed, &thr_added, thr_lens.added);

    applyHybridDelta(
        stateAccumulationMut(psq_feature, index, stack, perspective),
        stateAccumulationConst(psq_feature, index - 1, stack, perspective),
        cacheEntryAccumulationMut(new_entry_ptr),
        cacheEntryAccumulationMut(old_entry_ptr),
        new_removed[0..new_diff.removed_len],
        new_added[0..new_diff.added_len],
        old_removed[0..old_diff.removed_len],
        old_added[0..old_diff.added_len],
        thr_removed[0..pp.removed],
        thr_added[0..pp.added],
        featureTransformerPsqWeights(feature_transformer, block),
        featureTransformerPsqWeights(feature_transformer, old_block),
        featureTransformerThreatWeights(feature_transformer),
    );

    @memcpy(cacheEntryPiecesMut(new_entry_ptr), pieces[0..]);
    setCacheEntryPieceBb(new_entry_ptr, piece_bb);

    stateBytesMut(psq_feature, index, stack)[computed_offset + perspective] = 1;
}
