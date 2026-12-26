// Compute the dirty-threat updates in RAY SPACE, as upstream does under USE_AVX512ICL
// (geometry.h and position.cpp's update_piece_threats family, upstream fe7fd5b10).
//
// Permute the board around a focus square into eight rays of eight bytes: byte 0 of each ray
// is a knight square, bytes 1..7 are the ray's squares by distance. One 64-bit mask then holds
// a yes/no per slot, and the closest piece on every ray, the threats it makes and takes, and
// the sliders a vacated square discovers are each a few byte-mask operations, with no loop or
// branch per piece. The scalar walk in move_do_threats.zig stays the path below this tier.
//
// THE RECORDS ARE A SUPERSET of the scalar path's. The direct pairs are filtered the same way;
// the discovered ones are not, as upstream's are not: a rook's discovered threat on a queen,
// or a discovery the mover hides again on arrival, is recorded here and then dropped by the
// feature indexer or cancelled between its add and its remove.
//
// Gate on VBMI (the byte permute) and VBMI2 (the byte compress), together the
// x86-64-avx512icl tier upstream gates this to.

const std = @import("std");
const builtin = @import("builtin");
const board_core = @import("board_core");
const position_types = @import("position_types");

const DirtyThreats = position_types.DirtyThreats;
const Board = [64]u8;

const pawn_pt = board_core.pawn_pt;
const knight_pt = board_core.knight_pt;
const bishop_pt = board_core.bishop_pt;
const rook_pt = board_core.rook_pt;
const queen_pt = board_core.queen_pt;
const king_pt = board_core.king_pt;

pub const available = builtin.target.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx512vbmi) and
    std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx512vbmi2);

const V64u8 = @Vector(64, u8);
const V64mask = @Vector(64, bool);
/// Type the intrinsic's mask as a vector of u1, never of bool: LLVM declares it `<N x i1>`,
/// which a u1 lane lowers to, and Zig 0.17 lowers a bool vector to something else at an
/// extern boundary -- the verifier then rejects the module ("Intrinsic has incorrect
/// argument type") and the AVX-512 tiers stop building.
const V64bits = @Vector(64, u1);

/// Declare each LLVM intrinsic with the SysV convention, not the target's C one: the Win64 C
/// ABI passes a vector argument by reference, and Zig 0.17 then emits a call LLVM rejects
/// ("Intrinsic has incorrect argument type"), so no x86 tier builds for Windows. SysV passes
/// vectors by value -- the shape the intrinsic's own signature has -- and is already the C
/// convention on Linux and macOS, where the declaration lowers exactly as before.
extern fn @"llvm.x86.avx512.mask.compress.v64i8"(a: V64u8, src: V64u8, mask: V64bits) callconv(.{ .x86_64_sysv = .{} }) V64u8;
extern fn @"llvm.x86.avx512.permvar.qi.512"(a: V64u8, idx: V64u8) callconv(.{ .x86_64_sysv = .{} }) V64u8;
extern fn @"llvm.x86.avx512.pshuf.b.512"(a: V64u8, idx: V64u8) callconv(.{ .x86_64_sysv = .{} }) V64u8;

// ---- geometry ---------------------------------------------------------------

/// Mark a slot that leaves the board. The byte permute reads its low six bits and fetches a
/// real square, so `Focus.at` masks the piece it returns.
const square_none: u8 = 64;

/// Step each ray by (rank, file), in upstream's order: N, NE, E, SE, S, SW, W, NW. A ray's
/// opposite is four rays on, which is what lets `flipRays` be a rotate.
const ray_steps = [8][2]i8{ .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 }, .{ -1, 1 }, .{ -1, 0 }, .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 } };
/// Give the knight square that leads each ray, by (rank, file).
const knight_steps = [8][2]i8{ .{ 2, -1 }, .{ 2, 1 }, .{ 1, 2 }, .{ -1, 2 }, .{ -2, 1 }, .{ -2, -1 }, .{ -1, -2 }, .{ 1, -2 } };

/// Map each focus square to the board square of its 64 slots.
const permutations: [64]V64u8 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [64][64]u8 = undefined;
    for (0..64) |focus| {
        for (0..64) |slot| {
            const ray = slot / 8;
            const dist = slot % 8;
            const step = if (dist == 0) knight_steps[ray] else ray_steps[ray];
            const scale: i32 = @max(dist, 1);
            const rank = @as(i32, focus / 8) + step[0] * scale;
            const file = @as(i32, focus % 8) + step[1] * scale;
            table[focus][slot] = if (rank < 0 or rank > 7 or file < 0 or file > 7) square_none else @intCast(rank * 8 + file);
        }
    }
    var vectors: [64]V64u8 = undefined;
    for (&vectors, table) |*v, row| v.* = row;
    break :blk vectors;
};

/// Give each piece kind one bit, so a byte test selects a set of kinds. Only the pawns are
/// told apart by colour: only their attacks depend on it.
const bit_white_pawn: u8 = 0x01;
const bit_black_pawn: u8 = 0x02;
const bit_pawn: u8 = bit_white_pawn | bit_black_pawn;
const bit_knight: u8 = 0x04;
const bit_bishop: u8 = 0x08;
const bit_rook: u8 = 0x10;
const bit_queen: u8 = 0x20;
const bit_king: u8 = 0x40;
/// Match no piece at all.
const bit_none: u8 = 0x80;

/// Build a table indexed by piece from a rule over (type, is_black). Indices that name no
/// piece read zero.
fn byPiece(comptime T: type, comptime rule: fn (pt: u8, black: bool) T) [16]T {
    var table: [16]T = @splat(0);
    for ([_]bool{ false, true }) |black| {
        for (pawn_pt..king_pt + 1) |pt| table[(@as(usize, @intFromBool(black)) << 3) | pt] = rule(pt, black);
    }
    return table;
}

const kind_bit: [16]u8 = byPiece(u8, struct {
    fn rule(pt: u8, black: bool) u8 {
        return switch (pt) {
            pawn_pt => if (black) bit_black_pawn else bit_white_pawn,
            knight_pt => bit_knight,
            bishop_pt => bit_bishop,
            rook_pt => bit_rook,
            queen_pt => bit_queen,
            else => bit_king,
        };
    }
}.rule);
/// Repeat the table in every 128-bit lane, which is the reach of one byte shuffle.
const kind_bit_lanes: V64u8 = blk: {
    var lanes: [64]u8 = undefined;
    for (&lanes, 0..) |*b, i| b.* = kind_bit[i % 16];
    break :blk lanes;
};

/// Select the slots each piece attacks from the focus square: byte 0 of a ray is its knight
/// slot, bit 1 the adjacent square. A king emits no threat, so it selects none.
const outgoing_slots: [16]u64 = byPiece(u64, struct {
    fn rule(pt: u8, black: bool) u64 {
        const orthogonal: u64 = 0x00FE00FE00FE00FE;
        return switch (pt) {
            pawn_pt => if (black) 0x0000020002000000 else 0x0200000000000200,
            knight_pt => 0x0101010101010101,
            bishop_pt => orthogonal << 8,
            rook_pt => orthogonal,
            queen_pt => orthogonal | (orthogonal << 8),
            else => 0,
        };
    }
}.rule);

/// Name the victims an attacker's threats are recorded against: the pairs the threat feature
/// set encodes (move_do_threats.zig's threat_targets).
const outgoing_victims: [16]u8 = byPiece(u8, struct {
    fn rule(pt: u8, _: bool) u8 {
        return switch (pt) {
            pawn_pt => bit_knight | bit_rook,
            bishop_pt, rook_pt => bit_pawn | bit_knight | bit_bishop | bit_rook,
            knight_pt, queen_pt => bit_pawn | bit_knight | bit_bishop | bit_rook | bit_queen,
            else => bit_none,
        };
    }
}.rule);

/// Name the attackers a victim's threats are recorded from: the same pairs read the other way.
const incoming_attackers: [16]u8 = byPiece(u8, struct {
    fn rule(pt: u8, _: bool) u8 {
        return switch (pt) {
            pawn_pt, bishop_pt => bit_knight | bit_bishop | bit_rook | bit_queen,
            knight_pt, rook_pt => bit_pawn | bit_knight | bit_bishop | bit_rook | bit_queen,
            queen_pt => bit_knight | bit_queen,
            else => bit_none,
        };
    }
}.rule);

/// Fill a ray-space vector from a rule over (slot distance, ray).
fn bySlot(comptime rule: fn (dist: usize, ray: usize) u8) V64u8 {
    var table: [64]u8 = undefined;
    for (&table, 0..) |*b, slot| b.* = rule(slot % 8, slot / 8);
    return table;
}

/// Name the kinds that threaten the focus square from each slot. A pawn does so from the
/// adjacent diagonal square alone: a black one from above, a white one from below.
const incoming_kinds: V64u8 = bySlot(struct {
    fn rule(dist: usize, ray: usize) u8 {
        if (dist == 0) return bit_knight;
        if (ray % 2 == 0) return bit_queen | bit_rook;
        if (dist > 1) return bit_queen | bit_bishop;
        return bit_queen | bit_bishop | (if (ray_steps[ray][0] > 0) bit_black_pawn else bit_white_pawn);
    }
}.rule);

/// Name the sliders that look down each ray; the knight slots hold none.
const slider_kinds: V64u8 = bySlot(struct {
    fn rule(dist: usize, ray: usize) u8 {
        if (dist == 0) return bit_none;
        return if (ray % 2 == 0) bit_queen | bit_rook else bit_queen | bit_bishop;
    }
}.rule);

/// Exclude the knight slot of every ray.
const ray_slots: u64 = 0xFEFEFEFEFEFEFEFE;

inline fn splat(b: u8) V64u8 {
    return @splat(b);
}

inline fn nonZero(v: V64u8) u64 {
    return @bitCast(v != splat(0));
}

/// Swap each ray's mask byte with its opposite's.
inline fn flipRays(slots: u64) u64 {
    return std.math.rotl(u64, slots, 32);
}

/// Fill slots 0..6 of every ray holding a bit in 1..7. Slot 7 is never needed: a piece seven
/// squares out leaves no square on the opposite ray.
inline fn fillRays(slots: u64) u64 {
    const set = (slots +% 0x7E7E7E7E7E7E7E7E) & 0x8080808080808080;
    return set -% (set >> 7);
}

/// Hold the board as one focus square sees it.
const Focus = struct {
    squares: V64u8,
    pieces: V64u8,
    kinds: V64u8,
    /// Mark every occupied knight slot and the nearest piece on every ray.
    closest: u64,

    inline fn at(s: u8, board: V64u8) Focus {
        const squares = permutations[s];
        const pieces = @"llvm.x86.avx512.permvar.qi.512"(board, squares);
        const looked_up = @"llvm.x86.avx512.pshuf.b.512"(kind_bit_lanes, pieces);
        const kinds = @select(u8, squares != splat(square_none), looked_up, splat(0));
        // Set each ray's knight slot and its slot 7 as sentinels, then subtract from slots 0
        // and 1: the borrow clears every bit up to the first piece, and only what it cleared
        // and was occupied survives.
        const occupied = nonZero(kinds);
        const sentinels = occupied | 0x8181818181818181;
        const closest = occupied & ~(sentinels -% 0x0303030303030303);
        return .{ .squares = squares, .pieces = pieces, .kinds = kinds, .closest = closest };
    }

    inline fn outgoing(f: *const Focus, pc: u8) u64 {
        return outgoing_slots[pc] & nonZero(f.kinds & splat(outgoing_victims[pc])) & f.closest;
    }

    inline fn incoming(f: *const Focus, pc: u8) u64 {
        return nonZero(f.kinds & incoming_kinds & splat(incoming_attackers[pc])) & f.closest;
    }

    /// Pair each slider with the piece it sees across the focus square, on the opposite ray.
    /// A king is never the victim.
    inline fn discoveries(f: *const Focus) Discoveries {
        const victims = flipRays(f.closest & nonZero(f.kinds & splat(~bit_king)) & ray_slots);
        const sliders = f.closest & nonZero(f.kinds & slider_kinds);
        const both = fillRays(victims) & fillRays(sliders);
        return .{ .sliders = sliders & both, .victims = victims & both };
    }
};

/// Hold the sliders, and each one's victim in the SLIDER's ray, so both masks compress in the
/// same order.
const Discoveries = struct { sliders: u64, victims: u64 };

// ---- records ----------------------------------------------------------------

// Place the packed DirtyThreat's fields (move_do_threats.addDirtyThreat).
const shift_victim_sq = 0;
const shift_attacker_sq = 6;
const shift_attacker = 12;
const shift_victim = 16;
const shift_add = 31;

/// Compress the bytes `slots` selects to the front and widen the first `n`, shifted into place.
inline fn gather(comptime n: comptime_int, v: V64u8, slots: u64, comptime shift: u5) @Vector(n, u32) {
    const front = @"llvm.x86.avx512.mask.compress.v64i8"(v, splat(0), @as(V64bits, @bitCast(slots)));
    const low: @Vector(n, u8) = @shuffle(u8, front, undefined, std.simd.iota(i32, n));
    return @as(@Vector(n, u32), low) << @splat(shift);
}

/// Append `count` records from a full register. The store is UNMASKED, as upstream's is; the
/// list keeps a 16-slot tail past its bound for it, and only `list_size` says what is live.
inline fn append(comptime n: comptime_int, dts: *DirtyThreats, records: @Vector(n, u32), slots: u64) void {
    const count: usize = @popCount(slots);
    std.debug.assert(count <= n and dts.list_size + n <= dts.list_values.len);
    dts.list_values[dts.list_size..][0..n].* = records;
    dts.list_size += count;
}

const Direction = enum { outgoing, incoming };

/// Record one direct threat per slot: `pc` on `s` against the piece there, or the reverse.
inline fn writeDirect(
    comptime direction: Direction,
    comptime add: bool,
    f: *const Focus,
    slots: u64,
    pc: u8,
    s: u8,
    dts: *DirtyThreats,
) void {
    const fixed: u32 = (@as(u32, @intFromBool(add)) << shift_add) | switch (direction) {
        .outgoing => (@as(u32, pc) << shift_attacker) | (@as(u32, s) << shift_attacker_sq),
        .incoming => (@as(u32, pc) << shift_victim) | (@as(u32, s) << shift_victim_sq),
    };
    const squares = gather(16, f.squares, slots, if (direction == .outgoing) shift_victim_sq else shift_attacker_sq);
    const pieces = gather(16, f.pieces, slots, if (direction == .outgoing) shift_victim else shift_attacker);
    append(16, dts, @as(@Vector(16, u32), @splat(fixed)) | squares | pieces, slots);
}

/// Record both directions of `pc` standing on the focus square.
inline fn writePiece(comptime add: bool, f: *const Focus, pc: u8, s: u8, dts: *DirtyThreats) void {
    writeDirect(.outgoing, add, f, f.outgoing(pc), pc, s, dts);
    writeDirect(.incoming, add, f, f.incoming(pc), pc, s, dts);
}

/// Record what the focus square uncovers when vacated, or covers when filled.
inline fn writeDiscovered(comptime add: bool, f: *const Focus, d: Discoveries, dts: *DirtyThreats) void {
    const opposite = comptime blk: {
        var lanes: [64]i32 = undefined;
        for (&lanes, 0..) |*lane, i| lane.* = @intCast((i + 32) % 64);
        break :blk lanes;
    };
    const facing_pieces = @shuffle(u8, f.pieces, undefined, opposite);
    const facing_squares = @shuffle(u8, f.squares, undefined, opposite);
    const fixed: @Vector(8, u32) = @splat(@as(u32, @intFromBool(add)) << shift_add);
    append(8, dts, fixed |
        gather(8, f.pieces, d.sliders, shift_attacker) |
        gather(8, f.squares, d.sliders, shift_attacker_sq) |
        gather(8, facing_pieces, d.victims, shift_victim) |
        gather(8, facing_squares, d.victims, shift_victim_sq), d.sliders);
}

// ---- entry points -----------------------------------------------------------

/// Record `pc` put on, or lifted from, `s`. What `board` holds on `s` is never read.
pub fn updateOnPiece(comptime put: bool, board: *const Board, pc: u8, s: u8, dts: *DirtyThreats) void {
    const focus: Focus = .at(s, board.*);
    if (pc & 7 != king_pt) writePiece(put, &focus, pc, s, dts);
    writeDiscovered(!put, &focus, focus.discoveries(), dts);
}

/// Record `pc` moving from `from` to the empty square `to`, and make the move on `board`.
/// Scan each square once, against the board with the mover on it, so the other square is empty
/// in both scans: upstream's exclusion of it from the discoveries masks nothing here.
pub fn updateOnMove(board: *Board, pc: u8, from: u8, to: u8, dts: *DirtyThreats) void {
    const before: V64u8 = board.*;
    const lifted = @select(u8, @as(V64mask, @bitCast(board_core.sqBb(from))), splat(0), before);
    const after = @select(u8, @as(V64mask, @bitCast(board_core.sqBb(to))), splat(pc), lifted);
    board.* = after;

    const src: Focus = .at(from, before);
    const dst: Focus = .at(to, after);
    if (pc & 7 != king_pt) {
        writePiece(false, &src, pc, from, dts);
        writePiece(true, &dst, pc, to, dts);
    }
    writeDiscovered(true, &src, src.discoveries(), dts);
    writeDiscovered(false, &dst, dst.discoveries(), dts);
}

/// Record `pc` replacing `old` on `s`, and make the swap on `board`. The occupancy does not
/// change, so one scan serves both pieces and no line opens or closes.
pub fn updateOnSwap(board: *Board, old: u8, pc: u8, s: u8, dts: *DirtyThreats) void {
    const focus: Focus = .at(s, board.*);
    board[s] = pc;
    writePiece(false, &focus, old, s, dts);
    writePiece(true, &focus, pc, s, dts);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// List every threat the feature set encodes on a board, by walking each attacker's lines. It
/// shares nothing with the code above, so the two cannot agree on a common mistake.
fn listThreats(board: *const Board, out: *std.ArrayList(u32)) void {
    for (board, 0..) |pc, s| {
        const pt = pc & 7;
        if (pc == 0 or pt == king_pt) continue;
        const forward: i32 = if (pc >> 3 == 0) 1 else -1;
        const pawn_steps = [_][2]i32{ .{ forward, -1 }, .{ forward, 1 } };
        const steps: []const [2]i32 = switch (pt) {
            pawn_pt => &pawn_steps,
            knight_pt => &.{ .{ 1, 2 }, .{ 2, 1 }, .{ 2, -1 }, .{ 1, -2 }, .{ -1, -2 }, .{ -2, -1 }, .{ -2, 1 }, .{ -1, 2 } },
            bishop_pt => &.{ .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 }, .{ -1, -1 } },
            rook_pt => &.{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } },
            else => &.{ .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } },
        };
        for (steps) |step| {
            var rank: i32 = @as(i32, @intCast(s / 8)) + step[0];
            var file: i32 = @as(i32, @intCast(s % 8)) + step[1];
            while (rank >= 0 and rank < 8 and file >= 0 and file < 8) : ({
                rank += step[0];
                file += step[1];
            }) {
                const to: u32 = @intCast(rank * 8 + file);
                const victim = board[to];
                if (victim == 0 and pt != pawn_pt and pt != knight_pt) continue;
                const record = (@as(u32, victim) << shift_victim) | (@as(u32, pc) << shift_attacker) | (@as(u32, @intCast(s)) << shift_attacker_sq) | (to << shift_victim_sq);
                if (victim != 0 and isEncoded(record)) out.appendAssumeCapacity(record);
                break;
            }
        }
    }
}

fn isEncoded(record: u32) bool {
    const victim = (record >> 16) & 7;
    return switch ((record >> shift_attacker) & 7) {
        pawn_pt => victim == knight_pt or victim == rook_pt,
        bishop_pt, rook_pt => victim != queen_pt and victim != king_pt,
        else => victim != king_pt,
    };
}

/// Apply the records to the threats before the edit, and require the threats after it.
fn expectDelta(before: *const Board, after: *const Board, dts: *const DirtyThreats) !void {
    var have_buf: [1024]u32 = undefined;
    var want_buf: [1024]u32 = undefined;
    var have: std.ArrayList(u32) = .initBuffer(&have_buf);
    var want: std.ArrayList(u32) = .initBuffer(&want_buf);
    listThreats(before, &have);
    listThreats(after, &want);
    const records = dts.list_values[0..dts.list_size];
    // Only a slider's discovered queen may be recorded for the feature indexer to drop.
    for (records) |r| if (!isEncoded(r)) try testing.expectEqual(queen_pt, (r >> 16) & 7);
    for (records) |r| if (r >> 31 == 1 and isEncoded(r)) have.appendAssumeCapacity(r & 0x7FFFFFFF);
    for (records) |r| if (r >> 31 == 0 and isEncoded(r)) {
        const at = std.mem.findScalar(u32, have.items, r) orelse return error.RemovedAThreatThatWasNotThere;
        _ = have.swapRemove(at);
    };
    std.mem.sort(u32, have.items, {}, std.sort.asc(u32));
    std.mem.sort(u32, want.items, {}, std.sort.asc(u32));
    try testing.expectEqualSlices(u32, want.items, have.items);
}

test "the ray-space records turn one board's threats into the next's" {
    if (comptime !available) return error.SkipZigTest;
    var rng: std.Random.DefaultPrng = .init(0xFE7F_D5B1_0000_0001);
    const random = rng.random();
    const any_piece = [_]u8{ 1, 2, 3, 4, 5, 9, 10, 11, 12, 13 };

    for (0..20000) |_| {
        // Spread the density: an open board stresses the long rays, a full one the near slots.
        var board: Board = @splat(0);
        for (0..random.intRangeAtMost(usize, 2, 48)) |_| {
            board[random.uintLessThan(usize, 64)] = any_piece[random.uintLessThan(usize, any_piece.len)];
        }
        board[random.uintLessThan(usize, 64)] = king_pt;
        const s = random.uintLessThan(u8, 64);
        var to = random.uintLessThan(u8, 63);
        if (to >= s) to += 1;
        const pc = if (random.uintLessThan(u8, 8) == 0) king_pt | 8 else any_piece[random.uintLessThan(usize, any_piece.len)];

        var dts: DirtyThreats = undefined;
        var empty = board;
        empty[s] = 0;
        var filled = empty;
        filled[s] = pc;

        dts.list_size = 0;
        updateOnPiece(true, &filled, pc, s, &dts);
        try expectDelta(&empty, &filled, &dts);

        dts.list_size = 0;
        updateOnPiece(false, &filled, pc, s, &dts);
        try expectDelta(&filled, &empty, &dts);

        var moved = filled;
        moved[to] = 0;
        const unmoved = moved;
        dts.list_size = 0;
        updateOnMove(&moved, pc, s, to, &dts);
        try testing.expectEqual(@as(u8, 0), moved[s]);
        try testing.expectEqual(pc, moved[to]);
        try expectDelta(&unmoved, &moved, &dts);

        // A swap puts down a mover on a captured piece, and a king is never captured.
        var swapped = empty;
        swapped[s] = any_piece[random.uintLessThan(usize, any_piece.len)];
        const old = swapped;
        dts.list_size = 0;
        updateOnSwap(&swapped, old[s], pc, s, &dts);
        try testing.expectEqual(pc, swapped[s]);
        try expectDelta(&old, &swapped, &dts);
    }
}

test {
    // Gate refAllDecls too, not just the test above: it forces analysis of every declaration
    // whatever its reachability, and a target without these features cannot lower the
    // intrinsic calls.
    if (comptime available) std.testing.refAllDecls(@This());
}
