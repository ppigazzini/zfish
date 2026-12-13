// Lay out the NNUE accumulator-stack memory, split out of nnue_accumulator.zig: the
// per-state byte offsets/strides, the diff-view record types, the opaque
// AccumulatorStack handle, and every byte/offset accessor that reinterprets the
// stack buffer. Pure layout math over std + the position snapshot; both the
// accumulator update algorithm and the transform/stack facade import this
// foundation, so the split stays acyclic.

const std = @import("std");
const dims = @import("nnue_dimensions");
const position_snapshot = @import("position_snapshot");
const position_types = @import("position_types");
const Position = position_types.Position;
const nnue_feature = @import("nnue_feature");

pub const psq_feature: u8 = 0;
pub const threat_feature: u8 = 1;
pub const white: u8 = 0;
pub const black: u8 = 1;
pub const king_piece: u8 = 6;
pub const pawn_piece_type: u8 = 1;
pub const no_piece: u8 = 0;
pub const sq_none: u8 = 64;
pub const square_count: usize = 64;
/// Match PieceType.king.
const king_piece_type: u8 = 6;
pub const max_stack_size: usize = 247;
/// Align the accumulator arena on the same cache line the weight blob's regions use,
/// for the same SIMD reason. Derived, not restated: two independent spellings of 64
/// is the shape the feature-transformer layout was just pulled out of.
pub const nnue_align: usize = dims.cache_line_bytes;
pub const color_count: usize = 2;
pub const half_dimensions: usize = 1024;
/// Set the lane count for transform's clipped-ReLU pass. Independent of nnue_acc_rowops's
/// row_tile_width -- they touch different loops, and a sweep of each finds different optima. Do
/// not fold them into one knob.
///
/// 64 on x86-64, from a paired hardware-counter sweep of {16, 32, 64} over the identical tree
/// on each arm: 64 beats 32 by 1.4% instructions on avx512icl and 1.0% on sse41; 16 loses 4.1%.
/// What makes the ratio meaningful is that both arms searched the SAME tree, not which tree --
/// naming the then-current anchor here only guarantees a false sentence after the next sync.
/// Non-x86 keeps 32, the value it has always run -- no aarch64 measurement exists, and a width
/// is tuned for the tier it was measured on, not a property of the algorithm.
pub const transform_vec_width: usize = blk: {
    const b = @import("builtin");
    if (b.target.cpu.arch == .x86_64) {
        // 128 on avx512 (measured -1.1% cycles, IPC flat) and on AVX2; 64 on the rest of x86
        // (the {16,32,64} sweep's winner; 16 loses 4.1%). aarch64 keeps 32, unmeasured.
        //
        // The AVX2 value was 64 until the pair was re-run on an IDLE box, which is what the
        // earlier note here asked for: the first AVX2 sweep read 128 at instructions 0.999 but
        // sat under a cycles reading of 1.019 taken at load 6+, above this box's serial-cycle
        // floor, so it was held. Re-measured at load 0.2 over 15 interleaved paired rounds:
        // instructions 0.998583, cycles 0.998, IPC 1.000, branches 0.995 -- the deterministic
        // axis doubled and the cycle reading came back flat, which was the stated condition.
        // sse41 keeps 64: 128 has never been measured there, and a width is tuned for the tier
        // it was measured on.
        const has = @import("std").Target.x86.featureSetHas;
        break :blk if (has(b.target.cpu.features, .avx512f) or has(b.target.cpu.features, .avx2)) 128 else 64;
    }
    break :blk 32;
};
pub const dirty_threat_capacity: usize = 96;
pub const psq_index_capacity: usize = 32;
/// K32H3 changed/active index element type. u16 the way upstream's
/// `K32H3::IndexList` is (d96c183f), which is what lets the AVX-512 writer store its
/// 32 index words with one unmasked 512-bit store instead of widening them to u32 first.
/// The comptime assert below is what keeps the narrowing honest.
pub const PsqIndex = u16;
/// Holds the per-ply threat AND pawn-pair changed-feature indices (both index the shared
/// threatAndPp weight rows). Upstream's IndexList is ValueList<u16, 256>.
pub const threat_index_capacity: usize = 256;
/// FullThreats::Dimensions (SFNNv16); also PP_3Wide's IndexBase.
pub const threat_dimensions: u32 = dims.threat_dimensions;
pub const psq_feature_dimensions: usize = dims.psq_feature_dimensions;
comptime {
    // Every K32H3 index is < psq_block_dimensions by construction (halfMakeIndex sums an
    // oriented square, a piece-square base and a king bucket, relative to its block), so
    // narrowing the lists to PsqIndex is lossless only while one block's index space fits.
    // The whole feature count is past 65536 since SFNNv19 and need not fit: no index spans
    // blocks. A future arch that grows a block past 65536 must widen PsqIndex with it.
    if (dims.psq_block_dimensions > std.math.maxInt(PsqIndex) + 1)
        @compileError("PsqIndex is too narrow for psq_block_dimensions");
}

pub const HalfDiff = struct {
    pc: u8,
    from: u8,
    to: u8,
    remove_sq: u8,
    add_sq: u8,
    remove_pc: u8,
    add_pc: u8,
};

pub const DirtyThreatRaw = extern struct {
    data: u32,
};

pub const DirtyThreatListView = extern struct {
    values: [dirty_threat_capacity]DirtyThreatRaw,
    size_: usize,
};

/// The per-ply threat diff plus the pawn-pair diff (before/after pawn bitboards per color),
/// upstream's Dirties.dirtyThreats + Dirties.dirtyPawnPairs stored together in the threat
/// slot (both feature sets refresh as a unit). Byte-layout-identical to
/// position_types.DirtyThreats -- do_move writes through that alias; keep the two in sync.
/// extern (C declaration-order layout), byte-identical to position_types.DirtyThreats -- see
/// the note there. A cross-struct comptime assert below re-checks the two agree.
pub const ThreatDiffView = extern struct {
    list: DirtyThreatListView,
    pp_before: [2]u64,
    pp_after: [2]u64,
    us: u8,
    prev_ksq: u8,
    ksq: u8,
};

/// Expose an opaque handle to the per-Worker accumulator stack arena. A raw
/// 64-aligned byte buffer of arena_bytes bytes (embedded in the Worker /
/// malloc'd for the eval trace); the state/diff byte-offset accessors below
/// reinterpret it. A distinct handle type, not a bare *anyopaque, so it can't be
/// confused with the FT / refresh-cache handles.
pub const AccumulatorStack = opaque {};

pub const BridgePositionSnapshot = position_snapshot.PositionSnapshot;

pub const accumulator_bytes = color_count * half_dimensions * @sizeOf(i16) + color_count * @sizeOf(bool);
pub const computed_offset = color_count * half_dimensions * @sizeOf(i16);
pub const accumulator_state_bytes = roundUp(accumulator_bytes, nnue_align);
pub const psq_diff_offset = accumulator_bytes;
/// Record each perspective's K32H3 block as the board stood BEFORE this slot's ply --
/// upstream's `AccumulatorState::blockBefore`, one byte per colour, written by stackPush
/// off the position it is handed. It rides directly after the psq diff, in the slack the
/// stride already pads out, so the slot does not grow.
pub const psq_block_offset = psq_diff_offset + @sizeOf(HalfDiff);
/// The combined accumulator lives in the psq_feature slot (see nnue_acc_update.zig), so the
/// threat slot holds ONLY its per-ply diff -- there is no threat accumulator to reserve a
/// prefix for. Place the diff at offset 0: that sheds ~4160 B of dead padding per slot (threat
/// stride ~4608 -> ~448), halving the per-thread accumulator arena and shrinking the DTLB reach
/// of the N-ply incremental-replay walk. The threat `computed` flags that used to sit in that
/// prefix are write-only (nothing reads stateComputed(threat_feature)), so their clears are
/// dropped with it (stackReset/stackPush). Port of mcfish 9596fd4. 0 satisfies any alignment,
/// and the slot base is nnue_align'd, so the ThreatDiffView load stays aligned.
pub const threat_diff_offset = 0;
pub const psq_state_stride = accumulator_state_bytes;
pub const threat_state_stride = roundUp(threat_diff_offset + @sizeOf(ThreatDiffView), nnue_align);
pub const psq_array_bytes = psq_state_stride * max_stack_size;
pub const threat_array_offset = psq_array_bytes;
pub const threat_array_bytes = threat_state_stride * max_stack_size;
pub const stack_size_offset = threat_array_offset + threat_array_bytes;
/// The arena's total footprint: both state arrays plus the trailing size field, rounded
/// to the arena alignment. The Worker embeds a buffer of exactly this many bytes;
/// search_id comptime-asserts worker_layout.accumulator_stack_size against this.
pub const arena_bytes = roundUp(stack_size_offset + @sizeOf(usize), nnue_align);
/// Derive the us/prev_ksq/ksq offset from the field itself, not from @sizeOf(list): the added
/// align-8 pp_before/pp_after fields may sort ahead of the u8 scalars, so the scalars no
/// longer sit immediately after the list.
pub const threat_refresh_diff_offset = threat_diff_offset + @offsetOf(ThreatDiffView, "us");

// Assert what the accessors' @alignCasts assume. Every state base is reached as
// `base + stride * index`, so each stride must carry the arena's 64-byte alignment forward or
// the typed views below are unaligned -- which x86 tolerates and aarch64 does not. These are
// arithmetic facts today; pin them so a change to half_dimensions or max_stack_size fails
// the build instead of the target.
comptime {
    if (psq_state_stride % nnue_align != 0)
        @compileError("psq_state_stride must keep the arena's nnue_align");
    if (threat_state_stride % nnue_align != 0)
        @compileError("threat_state_stride must keep the arena's nnue_align");
    if (threat_array_offset % nnue_align != 0)
        @compileError("threat_array_offset must keep the arena's nnue_align");
    if (threat_diff_offset % @alignOf(ThreatDiffView) != 0)
        @compileError("threat_diff_offset must satisfy ThreatDiffView's alignment");
    // psq_diff_offset is deliberately NOT rounded: HalfDiff is all-u8, so it needs no
    // alignment. Pin that, since rounding it would silently move every psq diff.
    if (@alignOf(HalfDiff) != 1)
        @compileError("HalfDiff must stay alignment-free for the unrounded psq_diff_offset");
    // The psq diff rides in the padding after the computed flags, inside the stride: it must
    // end before the next state's accumulation begins.
    if (psq_diff_offset + @sizeOf(HalfDiff) > psq_state_stride)
        @compileError("the psq diff must fit inside psq_state_stride");
    // So must the two block bytes behind it.
    if (psq_block_offset + color_count > psq_state_stride)
        @compileError("the K32H3 block record must fit inside psq_state_stride");
    // threatRequiresRefresh reads us/prev_ksq/ksq at threat_refresh_diff_offset + 0/1/2, so
    // that offset must land on ThreatDiffView's trailing scalars, not inside its list.
    if (threat_refresh_diff_offset - threat_diff_offset != @offsetOf(ThreatDiffView, "us"))
        @compileError("threat_refresh_diff_offset must address ThreatDiffView.us");
    // The threat records are read at the slot's diff offset as the raw list -- list must lead.
    if (@offsetOf(ThreatDiffView, "list") != 0)
        @compileError("ThreatDiffView.list must be at offset 0");
    // us/prev_ksq/ksq must stay a contiguous 3-byte run (threatRequiresRefresh reads +0/1/2).
    if (@offsetOf(ThreatDiffView, "prev_ksq") != @offsetOf(ThreatDiffView, "us") + 1 or
        @offsetOf(ThreatDiffView, "ksq") != @offsetOf(ThreatDiffView, "us") + 2)
        @compileError("ThreatDiffView us/prev_ksq/ksq must be contiguous");
    // ThreatDiffView must be byte-layout-identical to position_types.DirtyThreats -- do_move
    // writes the pawn-pair diff through that alias, applyCombined reads it back through this
    // view. If Zig lays the two out differently the pp diff is silently corrupted (refresh is
    // unaffected, so only the incremental path would diverge).
    if (@sizeOf(ThreatDiffView) != @sizeOf(position_types.DirtyThreats))
        @compileError("ThreatDiffView / DirtyThreats size mismatch");
    if (@offsetOf(ThreatDiffView, "pp_before") != @offsetOf(position_types.DirtyThreats, "pp_before") or
        @offsetOf(ThreatDiffView, "pp_after") != @offsetOf(position_types.DirtyThreats, "pp_after") or
        @offsetOf(ThreatDiffView, "us") != @offsetOf(position_types.DirtyThreats, "us") or
        @offsetOf(ThreatDiffView, "list") != @offsetOf(position_types.DirtyThreats, "list_values"))
        @compileError("ThreatDiffView / DirtyThreats field offsets mismatch");
}

/// Walk back from the top for the nearest slot that is computed or that forces a refresh
/// -- upstream's find_last_usable_accumulator. Only the K32H3 condition is tested: a threat
/// refresh (the king crossing the centre file) is a subset of it, so the combined
/// accumulator always refreshes as a unit. `block` is the perspective's LIVE block, and
/// every slot is judged against it rather than against the slot above (upstream
/// 4d829bf8a): a slot the walk passes kept its block, so each one it reaches was left in
/// the live block, and the two tests stop on the same slot.
pub fn findLastUsable(stack: *const AccumulatorStack, perspective: u8, block: u8) usize {
    return findLastUsableFrom(stack, perspective, block, stackSize(stack) - 1);
}

/// Walk back from `index` rather than from the top, judging every slot against `block`
/// -- upstream's three-argument find_last_usable_accumulator (d1579d706). The hybrid step
/// uses it to reach a computed slot below an uncomputed parent under the OLD block.
pub fn findLastUsableFrom(stack: *const AccumulatorStack, perspective: u8, block: u8, index: usize) usize {
    var current = index;

    while (current > 0) : (current -= 1) {
        if (stateComputed(stack, psq_feature, current, perspective))
            return current;

        if (psqRequiresRefresh(stackBytes(stack), current, perspective, block))
            return current;
    }

    return 0;
}

pub fn roundUp(value: usize, alignment: usize) usize {
    return @divCeil(value, alignment) * alignment;
}

pub fn stackBytes(stack: *const AccumulatorStack) [*]const u8 {
    return @ptrCast(stack);
}

pub fn stackBytesMut(stack: *AccumulatorStack) [*]u8 {
    return @ptrCast(stack);
}

pub fn stackSize(stack: *const AccumulatorStack) usize {
    const bytes = stackBytes(stack);
    return std.mem.readInt(usize, bytes[stack_size_offset..][0..@sizeOf(usize)], .little);
}

pub fn setStackSize(bytes: [*]u8, size: usize) void {
    std.mem.writeInt(usize, bytes[stack_size_offset..][0..@sizeOf(usize)], size, .little);
}

pub fn stateComputed(stack: *const AccumulatorStack, feature_kind: u8, index: usize, perspective: u8) bool {
    const bytes = stackBytes(stack);
    return bytes[stateOffset(feature_kind, index) + computed_offset + perspective] != 0;
}

pub fn clearComputed(bytes: [*]u8, feature_kind: u8, index: usize) void {
    @memset(bytes[stateOffset(feature_kind, index) + computed_offset ..][0..color_count], 0);
}

pub fn stateOffset(feature_kind: u8, index: usize) usize {
    return switch (feature_kind) {
        psq_feature => index * psq_state_stride,
        threat_feature => threat_array_offset + index * threat_state_stride,
        else => unreachable,
    };
}

pub fn diffOffset(feature_kind: u8) usize {
    return switch (feature_kind) {
        psq_feature => psq_diff_offset,
        threat_feature => threat_diff_offset,
        else => unreachable,
    };
}

pub fn stateBytesConst(feature_kind: u8, index: usize, stack: *const AccumulatorStack) [*]const u8 {
    return stackBytes(stack) + stateOffset(feature_kind, index);
}

pub fn stateBytesMut(feature_kind: u8, index: usize, stack: *AccumulatorStack) [*]u8 {
    return stackBytesMut(stack) + stateOffset(feature_kind, index);
}

/// Compute upstream's `pos.square<KING>(c)`.
pub fn kingSquare(pos: *const Position, color: u8) u8 {
    return @intCast(@ctz(pos.by_color_bb[color] & pos.by_type_bb[king_piece_type]));
}

/// Compute upstream's `K32H3::block(pos, perspective)` off the live position.
pub fn psqBlock(pos: *const Position, perspective: u8) u8 {
    return nnue_feature.halfBlock(&pos.by_type_bb, &pos.by_color_bb, perspective);
}

/// Record both perspectives' blocks for the board a ply is about to leave -- upstream's
/// `blockBefore = K32H3::block_state(pos)` in AccumulatorStack::push.
pub fn setBlockBefore(bytes: [*]u8, index: usize, pos: *const Position) void {
    const at = stateOffset(psq_feature, index) + psq_block_offset;
    bytes[at + white] = psqBlock(pos, white);
    bytes[at + black] = psqBlock(pos, black);
}

/// Read the block `perspective` stood in before this slot's ply.
pub fn blockBefore(bytes: [*]const u8, index: usize, perspective: u8) u8 {
    return bytes[stateOffset(psq_feature, index) + psq_block_offset + perspective];
}

pub fn stateAccumulationConst(feature_kind: u8, index: usize, stack: *const AccumulatorStack, perspective: u8) []const i16 {
    const offset = perspective * half_dimensions * @sizeOf(i16);
    const ptr: [*]const i16 = @ptrCast(@alignCast(stateBytesConst(feature_kind, index, stack) + offset));
    return ptr[0..half_dimensions];
}

pub fn stateAccumulationMut(feature_kind: u8, index: usize, stack: *AccumulatorStack, perspective: u8) []i16 {
    const offset = perspective * half_dimensions * @sizeOf(i16);
    const ptr: [*]i16 = @ptrCast(@alignCast(stateBytesMut(feature_kind, index, stack) + offset));
    return ptr[0..half_dimensions];
}

pub fn diffBytesMut(feature_kind: u8, index: usize, stack: *AccumulatorStack) [*]u8 {
    return stateBytesMut(feature_kind, index, stack) + diffOffset(feature_kind);
}

pub fn psqDiff(bytes: [*]const u8) HalfDiff {
    return @as(*const HalfDiff, @ptrCast(@alignCast(bytes + psq_diff_offset))).*;
}

/// Take one ply's piece moves back off a board -- upstream's undo_dirty_piece (d1579d706).
/// The order is load-bearing for Chess960 castling, where the king's destination can be
/// the rook's origin and the rook's destination the king's: clear both destinations, then
/// put the captured or castling piece back, then the mover.
pub fn undoDirtyPiece(d: HalfDiff, pieces: *[64]u8, piece_bb: *u64) void {
    if (d.to != sq_none) {
        pieces[d.to] = no_piece;
        piece_bb.* &= ~(@as(u64, 1) << @intCast(d.to));
    }
    if (d.add_sq != sq_none) {
        pieces[d.add_sq] = no_piece;
        piece_bb.* &= ~(@as(u64, 1) << @intCast(d.add_sq));
    }
    if (d.remove_sq != sq_none) {
        pieces[d.remove_sq] = d.remove_pc;
        piece_bb.* |= @as(u64, 1) << @intCast(d.remove_sq);
    }
    pieces[d.from] = d.pc;
    piece_bb.* |= @as(u64, 1) << @intCast(d.from);
}

/// Return a POINTER into the (stable) accumulator state bytes, not a by-value copy: the view
/// embeds a [96]DirtyThreatRaw list (~392 B), so `.*` was a per-node compiler_rt memcpy (776k/
/// search). Callers only read, and the state bytes outlive the read, so the pointer is safe.
pub fn threatDiff(bytes: [*]const u8) *const ThreatDiffView {
    return @ptrCast(@alignCast(bytes + threat_diff_offset));
}

pub fn zeroDiff(bytes: [*]u8, feature_kind: u8, index: usize, len: usize) void {
    @memset(bytes[stateOffset(feature_kind, index) + diffOffset(feature_kind) ..][0..len], 0);
}

/// Ask the feature set whether this slot forces a refresh -- the own king moved, or the
/// perspective's block before the ply is not `block` (K32H3::requires_refresh). The
/// predicate has one owner, nnue_feature; this only reads the diff and the recorded block
/// out of the slot.
pub fn psqRequiresRefresh(bytes: [*]const u8, index: usize, perspective: u8, block: u8) bool {
    const d = psqDiff(bytes + stateOffset(psq_feature, index));
    return nnue_feature.halfRequiresRefresh(.{
        .from = d.from,
        .to = d.to,
        .pc = d.pc,
        .remove_sq = d.remove_sq,
        .add_sq = d.add_sq,
        .remove_pc = d.remove_pc,
        .add_pc = d.add_pc,
    }, perspective, blockBefore(bytes, index, perspective), block);
}

pub fn threatRequiresRefresh(bytes: [*]const u8, index: usize, perspective: u8) bool {
    const offset = stateOffset(threat_feature, index) + threat_refresh_diff_offset;
    return perspective == bytes[offset] and
        (((@as(i8, @bitCast(bytes[offset + 2])) & 0b100) != (@as(i8, @bitCast(bytes[offset + 1])) & 0b100)));
}

pub fn kingPiece(perspective: u8) u8 {
    return king_piece + 8 * perspective;
}

test {
    @import("std").testing.refAllDecls(@This());
}
