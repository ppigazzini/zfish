// Implement the NNUE accumulator SIMD row ops.
//
// The vectorized feature-transformer weight-row add/sub kernels split out of
// nnue_accumulator.zig. Fully self-contained: pure @Vector math over the FT
// weight rows, depending only on the two network dimensions (duplicated as tiny
// consts). No *anyopaque, no position_snapshot / nnue_feature, so no cycle. The
// accumulator core imports this and aliases the kernels. Bit-exact: the wrapping
// vector +%/-% is the same element-wise op as the scalar loop it replaces, and
// mirrors upstream's `_mm*_add/sub_epi16` (2's-complement wrap) (bench 2497913).

const std = @import("std");

const half_dimensions: usize = 1024;

/// Set the lane count for the FT weight-row add/sub tile. Sweep it as the only variable: on sse41
/// 64 beats 32 by +3.4%/+4.7%; on avx512 256 beats 128 (measured -3.6% instr / -2.5% cycles at
/// vnni512, perf_counters 10-round paired) -- it drops the 1024-wide row from 8 tiles to 4,
/// matching upstream SIMDTiling's 2-tile shape and cutting the inner-loop setup. Independent of
/// nnue_acc_layout's transform_vec_width.
// Lane count for the combined accumulator row apply. Target-aware, upstream's
// BestRegisterCount shape (8 native registers per tile at every x86 tier): 256 on
// avx512 (16 zmm hold the 4-register accumulator live across all four column loops),
// 128 on plain avx2 (8 ymm -- upstream's
// TileHeight; halves the per-tile row-list walks that a 64-lane tile pays twice),
// 64 on sse. A paired HW-counter check found 128 REGRESSES sse41 (+1.4% instr,
// +4.1% cycles): with only 16 xmm even 128 spills. aarch64 keeps 64, unmeasured.
//
// 256 is HALF upstream's avx512 TileHeight, which its SIMDTiling arithmetic puts at 512
// (NumRegs 16 -> two tiles of the 1024-wide row); zfish matches upstream at avx2 and sse
// and diverges only here. 512 was swept at avx512icl and is a real -3.4% instruction win
// that does NOT land: it needs 16 zmm (not 32) and does NOT spill, but removing the spare
// registers stops LLVM unrolling the row loop by 2, and the resulting body is +51% larger
// in applyCombined -- an instruction win paid for in instruction FETCH. Re-measure the
// front end, not just the instruction axis, before revisiting.
// Distinct from the transform's width knob (nnue_acc_layout).
const row_tile_width: usize = blk: {
    const b = @import("builtin");
    if (b.target.cpu.arch == .x86_64) {
        if (@import("std").Target.x86.featureSetHas(b.target.cpu.features, .avx512f)) break :blk 256;
        if (@import("std").Target.x86.featureSetHas(b.target.cpu.features, .avx2)) break :blk 128;
    }
    break :blk 64;
};
comptime {
    if (half_dimensions % row_tile_width != 0)
        @compileError("half_dimensions must be a multiple of row_tile_width");
}

/// Load one V-lane vector from `p + off` (elements), asserting alignment `A` (bytes) on the
/// load itself. Slicing a many-pointer at a runtime offset degrades the load to the element
/// alignment in Zig's type system, and the backend folds a load into a non-VEX SSE op's m128
/// operand only when >=16-byte alignment is provable -- an align(1) load costs a separate
/// movdqu per chunk on the sse41 tier. Every caller's offset is a multiple of A by layout
/// (row stride x element size), which ReleaseSafe's @alignCast check pins.
inline fn loadVec(comptime T: type, comptime V: usize, comptime A: usize, p: [*]const T, off: usize) @Vector(V, T) {
    const ap: *align(A) const [V]T = @ptrCast(@alignCast(p + off));
    return ap.*;
}

/// Apply one feature list to ONE accumulator tile -- upstream's `apply_psq_features` and
/// `apply_threat_features`, which since SFNNv18 differ only in the list and the sign: every
/// weight row is int8, widened to i16 on load the way upstream's `apply_feature_single`
/// (`vec_convert_8_16`) does. `IT` is the list's element type, and says what a row is named by:
/// u16 for a K32H3 index (upstream d96c183f), u32 for a threat or pawn-pair row's byte offset
/// (`nnue_dimensions.threatRowOffset`).
inline fn tileRows(
    comptime IT: type,
    comptime add: bool,
    acc: *@Vector(row_tile_width, i16),
    rows: []const IT,
    weights: [*]align(64) const i8,
    tile_off: usize,
) void {
    if (!add and apple_tuned) {
        // Sum the rows, then take the sum out once: the same wrapping i16 value, but an add
        // recurrence, which LLVM 22 recombines correctly. See apple_tuned.
        var sum: @Vector(row_tile_width, i16) = @splat(0);
        for (rows) |row| tileRow(true, &sum, rowAt(IT, row, weights), tile_off);
        acc.* -%= sum;
        return;
    }
    for (rows) |row| tileRow(add, acc, rowAt(IT, row, weights), tile_off);
}

/// Mark an Apple CPU model, which Zig's `.baseline` picks on aarch64-macos (apple_m1). LLVM 22
/// (Zig 0.17) unrolls a loop subtracting widened i8 rows into four zero-started partial
/// accumulators for these models only, then recombines them with the wrong signs: the tile
/// comes out near the NEGATED source once a list holds 4+ rows. LLVM 21 (Zig 0.16) and every
/// other aarch64 model (generic, cortex, neoverse, oryon, ampere) compile it correctly, and
/// every add is unaffected. Since SFNNv18 the K32H3 rows are int8 too, so the refresh's
/// removed list takes this path as well. Linux aarch64 built with an apple model
/// reproduces it under qemu-aarch64; drop this once that repro passes on the pinned Zig.
const apple_tuned = blk: {
    const b = @import("builtin");
    break :blk b.target.cpu.arch == .aarch64 and std.mem.startsWith(u8, b.target.cpu.model.name, "apple_");
};

const WeightRow = [*]align(64) const i8;

/// Address the row a list names. See `tileRows` for the two element types.
inline fn rowAt(comptime IT: type, row: IT, weights: WeightRow) WeightRow {
    const offset: usize = if (IT == u32) row else @as(usize, row) * half_dimensions;
    return @alignCast(weights + offset);
}

/// Add or subtract ONE weight row into the tile -- the body of upstream's
/// `apply_feature_single<sign>`.
inline fn tileRow(
    comptime add: bool,
    acc: *@Vector(row_tile_width, i16),
    row: WeightRow,
    tile_off: usize,
) void {
    const V = row_tile_width;
    const Vi16 = @Vector(V, i16);
    const wraw: @Vector(V, i8) = loadVec(i8, V, 64, row, tile_off);
    const w: Vi16 = wraw; // i8 -> i16 widen
    acc.* = if (add) acc.* +% w else acc.* -% w;
}

/// Hold the one or two rows of a K32H3 list of KNOWN length, addressed before the first tile. A
/// tile's store may alias the list as far as LLVM can tell, so an index left in it is read and
/// scaled again in every tile.
///
/// The precondition is upstream's own `assert(list.size() == 1 || list.size() == 2)`, and
/// it holds for the same reason -- a null move pushes no accumulator state on either side,
/// so nothing reaches here with an empty list. In ReleaseFast the assert is gone and
/// `rows[0]` is unguarded, exactly as upstream's unguarded `list[0]` is; ReleaseSafe and
/// the test builds are what check it.
const IncrementalRows = struct {
    first: WeightRow,
    last: WeightRow,
    len: usize,

    inline fn init(rows: []const u16, weights: WeightRow) IncrementalRows {
        std.debug.assert(rows.len == 1 or rows.len == 2);
        return .{
            .first = rowAt(u16, rows[0], weights),
            .last = rowAt(u16, rows[rows.len - 1], weights),
            .len = rows.len,
        };
    }
};

/// Apply a K32H3 list of KNOWN length one or two -- upstream's
/// `apply_psq_features<sign, Incremental = true>` (8bc5caa2). A single ply's piece diff
/// names at most two changed K32H3 squares per direction and always at least one (the
/// moved piece leaves `from` and arrives at `to`; a capture or a promotion adds the second),
/// so the counted loop's trip test is knowledge the caller already has. Peeling the first
/// row hands it over: one unconditional apply, then one predicated one.
inline fn tileRowsIncremental(
    comptime add: bool,
    acc: *@Vector(row_tile_width, i16),
    rows: IncrementalRows,
    tile_off: usize,
) void {
    tileRow(add, acc, rows.first, tile_off);
    if (rows.len > 1) tileRow(add, acc, rows.last, tile_off);
}

/// Refresh in ONE tiled pass -- upstream update_accumulator_refresh_cache's loop shape:
/// load the finny-cache tile, apply the K32H3 removed/added rows, store the psq-only
/// tile back to `cache`, then KEEP ADDING the active Threat rows in the same registers
/// and store the combined tile to `state`. Replaces the dual-store pass plus a separate
/// accumulate pass, which reloaded and rewrote the whole 2 KB row it had just
/// stored. Per element the wrapping-add order (psq removed, psq added, threat active)
/// and both stored values are unchanged, so cache and state hold byte-identical results
/// and ReleaseSafe sees the identical run.
pub fn applyRefreshFused(
    cache: []i16,
    state: []i16,
    removed: []const u16,
    added: []const u16,
    active: []const u32,
    psq_weights: [*]align(64) const i8,
    thr_weights: [*]align(64) const i8,
) void {
    const V = row_tile_width;
    const Vi16 = @Vector(V, i16);
    var d: usize = 0;
    while (d < half_dimensions) : (d += V) {
        var acc: Vi16 = cache.ptr[d..][0..V].*;
        tileRows(u16, false, &acc, removed, psq_weights, d);
        tileRows(u16, true, &acc, added, psq_weights, d);
        cache.ptr[d..][0..V].* = acc;
        tileRows(u32, true, &acc, active, thr_weights, d);
        state.ptr[d..][0..V].* = acc;
    }
}

/// Take a refresh point incrementally -- upstream's try_hybrid_update (nnue_accumulator.cpp).
/// A king move rebuckets every K32H3 index and a block change moves it onto other rows, but
/// the threat and pawn-pair orientation depends only on which HALF of the board the king
/// stands on, so while the king keeps its half that whole accumulation carries across. Only
/// the K32H3 half changes, and both entries are reachable from the refresh cache, each
/// under its own block's rows:
///
///   target = computed - <old entry> + <new entry> + <this ply's thr/pp delta>
///
/// One register per tile carries the destination-entry refresh, the bucket swap and the
/// threat delta, so the 2 KB row is loaded once. `new_entry` is refreshed in place
/// mid-pass (it is the bucket the next ply will read), exactly as the refresh kernel
/// stores its own entry back.
///
/// Order matters for the entry store, not for the value: every step is a wrapping i16
/// add/sub, which commutes -- but `new_entry` must be stored BEFORE `computed` is folded
/// in, or the cache entry keeps the accumulated position instead of the bucket.
pub fn applyHybridDelta(
    target: []i16,
    computed: []const i16,
    new_entry: []i16,
    old_entry: []const i16,
    new_removed: []const u16,
    new_added: []const u16,
    old_removed: []const u16,
    old_added: []const u16,
    thr_removed: []const u32,
    thr_added: []const u32,
    psq_weights: [*]align(64) const i8,
    old_psq_weights: [*]align(64) const i8,
    thr_weights: [*]align(64) const i8,
) void {
    const V = row_tile_width;
    const Vi16 = @Vector(V, i16);
    var d: usize = 0;
    while (d < half_dimensions) : (d += V) {
        // Refresh the DESTINATION bucket from its cache entry.
        var acc: Vi16 = new_entry.ptr[d..][0..V].*;
        tileRows(u16, false, &acc, new_removed, psq_weights, d);
        tileRows(u16, true, &acc, new_added, psq_weights, d);
        new_entry.ptr[d..][0..V].* = acc;

        // Fold in the computed accumulator -- which brings (most of) the threat and pawn-pair
        // weights along -- then take back the psq accumulation it carries for the OLD bucket.
        acc +%= @as(Vi16, computed.ptr[d..][0..V].*);
        acc -%= @as(Vi16, old_entry.ptr[d..][0..V].*);

        // The old entry is a cache state, not the pre-move position, so undo its own diff:
        // its removed rows are re-added and its added rows taken back out.
        tileRows(u16, true, &acc, old_removed, old_psq_weights, d);
        tileRows(u16, false, &acc, old_added, old_psq_weights, d);

        // This ply's threat/pawn-pair change, at the new king square.
        tileRows(u32, false, &acc, thr_removed, thr_weights, d);
        tileRows(u32, true, &acc, thr_added, thr_weights, d);
        target.ptr[d..][0..V].* = acc;
    }
}

/// Port (hand-vectorized) upstream Stockfish's `apply_combined` (nnue_accumulator.cpp):
/// one combined accumulator (K32H3 + Threats), loaded per tile ONCE into a register,
/// with both feature sets' removed/added weight rows applied in-register (every row int8,
/// widened to i16), then stored ONCE. Replaces the two
/// separate load/store round-trips (one per feature) of the split-accumulator design.
/// Integer +%/-% commute under 2's-complement i16 wrap (upstream `_mm*_add/sub_epi16`), so
/// the final tile value equals
/// source + Σpsq_added − Σpsq_removed + Σthr_added − Σthr_removed regardless of order:
/// bit-exact with the prior two-accumulator path (signature 2497913).
pub fn applyCombinedDelta(
    target: []i16,
    source: []const i16,
    psq_removed: []const u16,
    psq_added: []const u16,
    thr_removed: []const u32,
    thr_added: []const u32,
    psq_weights: [*]align(64) const i8,
    thr_weights: [*]align(64) const i8,
) void {
    const args = .{ target, source, psq_removed, psq_added, thr_removed, thr_added, psq_weights, thr_weights };
    // Give each pair of K32H3 counts its own body, upstream's 428d7c76b: 1 and 1 for a quiet
    // move or a promotion, 2 and 1 for a capture, 1 and 2 for a capture walked backward, 2 and
    // 2 for castling. A tile of 256 lanes leaves so few tests that the extra bodies cost more
    // than they save.
    if (comptime row_tile_width > 128) return @call(.auto, combinedDelta, .{null} ++ args);
    if (psq_removed.len == 1) {
        if (psq_added.len == 1) return @call(.auto, combinedDelta, .{[2]usize{ 1, 1 }} ++ args);
        return @call(.auto, combinedDelta, .{[2]usize{ 1, 2 }} ++ args);
    }
    if (psq_added.len == 1) return @call(.auto, combinedDelta, .{[2]usize{ 2, 1 }} ++ args);
    return @call(.auto, combinedDelta, .{[2]usize{ 2, 2 }} ++ args);
}

/// Sweep the tiles for `applyCombinedDelta`. `counts` holds the lengths of the two K32H3 lists,
/// removed then added, when the caller has tested them; no tile tests them again.
fn combinedDelta(
    comptime counts: ?[2]usize,
    target: []i16,
    source: []const i16,
    psq_removed: []const u16,
    psq_added: []const u16,
    thr_removed: []const u32,
    thr_added: []const u32,
    psq_weights: [*]align(64) const i8,
    thr_weights: [*]align(64) const i8,
) void {
    const removed: IncrementalRows = .init(if (counts) |n| psq_removed[0..n[0]] else psq_removed, psq_weights);
    const added: IncrementalRows = .init(if (counts) |n| psq_added[0..n[1]] else psq_added, psq_weights);
    const V = row_tile_width;
    const Vi16 = @Vector(V, i16);
    var d: usize = 0;
    while (d < half_dimensions) : (d += V) {
        var acc: Vi16 = source.ptr[d..][0..V].*;
        tileRowsIncremental(false, &acc, removed, d);
        tileRowsIncremental(true, &acc, added, d);
        tileRows(u32, false, &acc, thr_removed, thr_weights, d);
        tileRows(u32, true, &acc, thr_added, thr_weights, d);
        target.ptr[d..][0..V].* = acc;
    }
}

test {
    @import("std").testing.refAllDecls(@This());
}
