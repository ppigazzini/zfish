// Sort the leading run of qualifying moves in two 512-bit registers, as upstream's
// MoveSorter does (movepick.cpp:66, gated on USE_AVX512). Values and moves are held in
// SEPARATE lanes so an insertion is one masked expand each; write() reassembles the
// 8-byte SortEntries with a permute across the register pair. Up to `max` moves are
// sorted with no data-dependent branching, where the scalar loop
// (movepick.partialInsertionSort) shifts elements one at a time.
//
// The order this produces must be the scalar order EXACTLY -- a difference of one swap
// changes the move loop and therefore the search tree. See the cross-check test at the
// bottom, run against a reference scalar sort over thousands of random inputs.
//
// Gated on AVX512F + AVX512DQ, not AVX512F alone: `_kadd_mask16`'s underlying
// `llvm.x86.avx512.kadd.w` needs AVX512DQ specifically (verified by compiling a probe
// with clang and inspecting the emitted LLVM IR -- `-mavx512f` alone rejects it). Every
// x86-64-vnni512-or-above tier this repo defines already sets both.

const std = @import("std");
const builtin = @import("builtin");
const movepick_score = @import("movepick_score.zig");

const SortEntry = movepick_score.SortEntry;

pub const use_avx512_sort = builtin.target.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx512f) and
    std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx512dq);

pub const max: usize = 16;

/// Route the quiets in one pass (`routeQuiets`) where the byte permute (VBMI) and the byte
/// expand (VBMI2) exist: the x86-64-avx512icl tier upstream gates route_quiets to.
pub const use_route = use_avx512_sort and
    std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx512vbmi) and
    std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx512vbmi2);

/// Bound the list one byte map of 64 slots can route.
pub const route_max: usize = 64;

const V16i32 = @Vector(16, i32);
const V16mask = @Vector(16, bool);
/// Type the intrinsic's mask as a vector of u1, never of bool: LLVM declares it `<N x i1>`,
/// which a u1 lane lowers to, and Zig 0.17 lowers a bool vector to something else at an
/// extern boundary -- the verifier then rejects the module ("Intrinsic has incorrect
/// argument type") and the AVX-512 tiers stop building.
const V16bits = @Vector(16, u1);
const V64u8 = @Vector(64, u8);
const V64bits = @Vector(64, u1);

/// LLVM intrinsic names/argument orders verified empirically: compiled each upstream
/// intrinsic call with clang -O2 -mavx512f -mavx512dq -S -emit-llvm and read the
/// resulting `declare`/`call` lines, rather than assuming a signature from the C
/// intrinsic name. In particular `_mm512_mask_expand_epi32(src, k, a)` lowers to
/// `@llvm.x86.avx512.mask.expand.v16i32(a, src, mask)` -- note src and a SWAP position.
/// Declare each LLVM intrinsic with the SysV convention, not the target's C one: the Win64 C
/// ABI passes a vector argument by reference, and Zig 0.17 then emits a call LLVM rejects
/// ("Intrinsic has incorrect argument type"), so no x86 tier builds for Windows. SysV passes
/// vectors by value -- the shape the intrinsic's own signature has -- and is already the C
/// convention on Linux and macOS, where the declaration lowers exactly as before.
extern fn @"llvm.x86.avx512.mask.expand.v16i32"(a: V16i32, src: V16i32, mask: V16bits) callconv(.{ .x86_64_sysv = .{} }) V16i32;
extern fn @"llvm.x86.avx512.kadd.w"(a: V16bits, b: V16bits) callconv(.{ .x86_64_sysv = .{} }) V16bits;
extern fn @"llvm.x86.avx512.vpermi2var.d.512"(a: V16i32, idx: V16i32, b: V16i32) callconv(.{ .x86_64_sysv = .{} }) V16i32;

extern fn @"llvm.x86.avx512.mask.compress.v16i32"(a: V16i32, src: V16i32, mask: V16bits) callconv(.{ .x86_64_sysv = .{} }) V16i32;
extern fn @"llvm.x86.avx512.mask.expand.v64i8"(a: V64u8, src: V64u8, mask: V64bits) callconv(.{ .x86_64_sysv = .{} }) V64u8;
extern fn @"llvm.x86.avx512.permvar.qi.512"(a: V64u8, idx: V64u8) callconv(.{ .x86_64_sysv = .{} }) V64u8;

// Compose and decompose the two 4-byte lanes field by field rather than @bitCast'ing
// the struct: raw_move+reserved (offset 0) is the "move" lane, value (offset 4) the
// "value" lane, and SortEntry is extern to pin exactly that order. Zig 0.17 rejects
// @bitCast on an extern struct outright -- its padding bits are not defined by the
// language even where a comptime assert proves the layout has none -- so the explicit
// form is what compiles on both supported compilers. It costs nothing: the shift/or
// pair folds into the same 8-byte move the bitcast emitted.
comptime {
    // The lane packing below is the little-endian byte order; every tier this file
    // gates on is x86-64, but assert it rather than leave it implied.
    std.debug.assert(builtin.target.cpu.arch.endian() == .little);
}

inline fn entryLanes(e: SortEntry) [2]i32 {
    const move_lane: u32 = @as(u32, e.raw_move) | (@as(u32, e.reserved) << 16);
    return .{ @bitCast(move_lane), e.value };
}

inline fn entryFromPair(pair: u64) SortEntry {
    return .{
        .raw_move = @truncate(pair),
        .reserved = @truncate(pair >> 16),
        .value = @bitCast(@as(u32, @truncate(pair >> 32))),
    };
}

pub const MoveSorter = struct {
    sorted_values: V16i32,
    sorted_moves: V16i32,

    /// Start with no move: every lane sorts below any real move (upstream acfa0bb74).
    pub const empty: MoveSorter = .{
        .sorted_values = @splat(std.math.minInt(i32)),
        .sorted_moves = @splat(0),
    };

    pub fn init(first: SortEntry) MoveSorter {
        const lanes = entryLanes(first);
        const moves: V16i32 = @splat(lanes[0]);
        const values: V16i32 = @splat(lanes[1]);
        // Every lane but the first sorts below any real move (upstream's
        // `_mm512_mask_set1_epi32(sorted_values, ~1, INT32_MIN)`).
        var keep_first: [16]bool = @splat(false);
        keep_first[0] = true;
        const keep_first_v: V16mask = keep_first;
        const min_v: V16i32 = @splat(std.math.minInt(i32));
        return .{
            .sorted_values = @select(i32, keep_first_v, values, min_v),
            .sorted_moves = moves,
        };
    }

    pub fn insert(self: *MoveSorter, m: SortEntry) void {
        const lanes = entryLanes(m);
        const move: V16i32 = @splat(lanes[0]);
        const value: V16i32 = @splat(lanes[1]);

        // Mask of every element except the insertion point: sorted_values is
        // maintained in descending order with unused tail lanes at INT32_MIN, so
        // "sorted_values[i] < value" is always a contiguous suffix; kadd (== -1,
        // i.e. subtract 1 from that suffix-as-integer) flips it to "every bit except
        // the insertion point".
        const cmplt: V16bits = @intFromBool(self.sorted_values < value);
        const all_ones: V16bits = @splat(1);
        const expand = @"llvm.x86.avx512.kadd.w"(cmplt, all_ones);

        self.sorted_values = @"llvm.x86.avx512.mask.expand.v16i32"(self.sorted_values, value, expand);
        self.sorted_moves = @"llvm.x86.avx512.mask.expand.v16i32"(self.sorted_moves, move, expand);
    }

    /// Reassemble up to `count` (<= 16) SortEntries from the two parallel lane
    /// registers and write them to entries[0..count). Upstream reassembles with a
    /// single masked 64-bit vector store per half; this does the same permute (the
    /// part that must match bit-for-bit) but writes the result with a plain bounded
    /// scalar loop instead of a masked store intrinsic -- fewer instructions saved,
    /// zero correctness difference, and one fewer intrinsic signature to get exactly
    /// right.
    pub fn write(self: *const MoveSorter, entries: [*]SortEntry, count: usize) void {
        const lo: V16i32 = .{ 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23 };
        const hi: V16i32 = .{ 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31 };
        var offset: usize = 0;
        while (offset < max and offset < count) : (offset += 8) {
            const idx = if (offset == 0) lo else hi;
            const ext = @"llvm.x86.avx512.vpermi2var.d.512"(self.sorted_moves, idx, self.sorted_values);
            const packed_pairs: [8]u64 = @bitCast(ext);
            const store_count = @min(count - offset, 8);
            for (0..store_count) |j| {
                entries[offset + j] = entryFromPair(packed_pairs[j]);
            }
        }
    }
};

// ---- quiet routing ----------------------------------------------------------

/// Compare-exchange every lane with its partner `step` lanes away, then at half that step
/// down to one: merge runs of `length / 2`, alternately descending and ascending, into runs
/// of `length` (upstream's merge_quiet_keys).
inline fn mergeKeys(comptime length: usize, keys: V16i32) V16i32 {
    var x = keys;
    comptime var step = length / 2;
    inline while (step > 0) : (step /= 2) {
        const partner = comptime blk: {
            var lanes: [16]i32 = undefined;
            for (&lanes, 0..) |*lane, i| lane.* = @intCast(i ^ step);
            break :blk lanes;
        };
        // Keep the maximum in the lanes that agree on both bits: runs with the length bit
        // clear come out descending, the others ascending, ready for the next merge.
        const maxima: V16mask = comptime blk: {
            var lanes: [16]bool = undefined;
            for (&lanes, 0..) |*lane, i| lane.* = (i & length != 0) == (i & step != 0);
            break :blk lanes;
        };
        const y = @shuffle(i32, x, undefined, partner);
        x = @select(i32, maxima, @max(x, y), @min(x, y));
    }
    return x;
}

/// Read the 32-bit lanes `slots` names, by their low six bits, from the four-register table.
inline fn gatherLanes(table: *const [4]V16i32, slots: V16i32, count: usize) V16i32 {
    const low = @"llvm.x86.avx512.vpermi2var.d.512"(table[0], slots, table[1]);
    if (count <= 32) return low;
    const high = @"llvm.x86.avx512.vpermi2var.d.512"(table[2], slots, table[3]);
    const upper = (slots & @as(V16i32, @splat(32))) != @as(V16i32, @splat(0));
    return @select(i32, upper, high, low);
}

/// Produce the partial insertion sort's order for up to `route_max` quiets in one pass, as
/// upstream's route_quiets does (movepick.cpp, 84420a41c).
///
/// Moves at or above the limit are the PREFIX. Each becomes the key 64 * score - index, so
/// sorting the keys descending is the insertion sort's order, ties included, and a bitonic
/// network sorts them. The rest are the SUFFIX: the scalar pass drops the entry at the sorted
/// end into each slot it takes a qualifying move from, so a slot's source is found by
/// following that chain, and six compositions of the byte map follow it through 64 slots.
/// Gather both from registers, so no write clobbers what is still to be read.
///
/// Read and write whole blocks of 16, UNMASKED: the caller's list needs 15 entries of headroom
/// past `count`. The picker's 256-entry buffer always has them, since no position yields more
/// than 218 moves. A quiet scores at most 624000, so a key fits 32 bits.
pub fn routeQuiets(entries: [*]SortEntry, count: usize, limit: i32) void {
    std.debug.assert(count > 1 and count <= route_max);
    const unused: V16i32 = @splat(std.math.minInt(i32));
    const lanes = comptime std.simd.iota(i32, 16);
    const move_lanes = comptime lanes * @as(V16i32, @splat(2)); // the odd lanes hold the scores

    var scores: [4]V16i32 = @splat(@splat(0));
    var moves: [4]V16i32 = @splat(@splat(0));
    var keys: [route_max + 16]i32 align(64) = undefined;
    var selected: u64 = 0;
    var qualified: usize = 0;

    var i: usize = 0;
    while (i < count) : (i += 16) {
        const block: @Vector(32, i32) = @as(*align(4) const [32]i32, @ptrCast(entries + i)).*;
        moves[i / 16] = @shuffle(i32, block, undefined, move_lanes);
        const score = @shuffle(i32, block, undefined, move_lanes + @as(V16i32, @splat(1)));
        scores[i / 16] = score;

        const index = lanes + @as(V16i32, @splat(@intCast(i)));
        const live: u16 = @bitCast(index < @as(V16i32, @splat(@intCast(count))));
        const keep = live & @as(u16, @bitCast(score >= @as(V16i32, @splat(limit))));
        selected |= @as(u64, keep) << @intCast(i);

        const key = (score << @splat(6)) - index;
        keys[qualified..][0..16].* = @"llvm.x86.avx512.mask.compress.v16i32"(key, @splat(0), @bitCast(keep));
        qualified += @popCount(keep);
    }
    keys[qualified..][0..16].* = unused;

    // Map each slot to the slot its entry comes from.
    const identity = std.simd.iota(u8, 64);
    var source = @"llvm.x86.avx512.mask.expand.v64i8"(identity, identity, @bitCast(selected));
    inline for (0..6) |_| source = @"llvm.x86.avx512.permvar.qi.512"(source, source);

    // Sort each block of keys, and merge it into the blocks before it.
    var sorted: [4]V16i32 = @splat(unused);
    i = 0;
    while (i < qualified) : (i += 16) {
        var first: V16i32 = keys[i..][0..16].*;
        inline for (.{ 2, 4, 8, 16 }) |length| first = mergeKeys(length, first);
        var j = i / 16;
        while (j > 0) : (j -= 1) {
            const last = std.simd.reverseOrder(first);
            const prev = sorted[j - 1];
            sorted[j] = mergeKeys(16, @min(prev, last));
            first = mergeKeys(16, @max(prev, last));
        }
        sorted[0] = first;
    }

    // Take the source slot from the key's low six bits where a sorted move lands, and from the
    // map everywhere else.
    i = 0;
    while (i < count) : (i += 16) {
        const suffix: V16i32 = @as(@Vector(16, u8), @shuffle(u8, source, undefined, lanes));
        source = std.simd.rotateElementsLeft(source, 16);
        const prefix = sorted[i / 16];
        const slots = @select(i32, prefix > unused, @as(V16i32, @splat(0)) -% prefix, suffix);
        const out_moves = gatherLanes(&moves, slots, count);
        const out_scores = gatherLanes(&scores, slots, count);
        const lo = @shuffle(i32, out_moves, out_scores, [16]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 2, ~@as(i32, 2), 3, ~@as(i32, 3), 4, ~@as(i32, 4), 5, ~@as(i32, 5), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });
        const hi = @shuffle(i32, out_moves, out_scores, [16]i32{ 8, ~@as(i32, 8), 9, ~@as(i32, 9), 10, ~@as(i32, 10), 11, ~@as(i32, 11), 12, ~@as(i32, 12), 13, ~@as(i32, 13), 14, ~@as(i32, 14), 15, ~@as(i32, 15) });
        const out: *align(4) [32]i32 = @ptrCast(entries + i);
        out[0..16].* = lo;
        out[16..32].* = hi;
    }
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// A pure-scalar reference, independent of movepick.partialInsertionSort's own
/// (possibly vectorized) implementation, so this test cannot pass by both sides
/// sharing a bug.
pub fn referenceSort(entries: []SortEntry, limit: i32) void {
    if (entries.len == 0) return;
    var sorted_end: usize = 0;
    var scan: usize = 1;
    while (scan < entries.len) : (scan += 1) {
        if (entries[scan].value >= limit) {
            const current = entries[scan];
            sorted_end += 1;
            entries[scan] = entries[sorted_end];
            var insert_at = sorted_end;
            while (insert_at != 0 and entries[insert_at - 1].value < current.value) : (insert_at -= 1) {
                entries[insert_at] = entries[insert_at - 1];
            }
            entries[insert_at] = current;
        }
    }
}

fn vectorSort(entries: []SortEntry, limit: i32) void {
    if (entries.len == 0) return;
    var sorted_end: usize = 0;
    var scan: usize = 1;
    var sorter: MoveSorter = .init(entries[0]);
    while (scan < entries.len) : (scan += 1) {
        if (entries[scan].value >= limit) {
            if (sorted_end + 1 >= max) break;
            sorter.insert(entries[scan]);
            sorted_end += 1;
            entries[scan] = entries[sorted_end];
        }
    }
    sorter.write(entries.ptr, sorted_end + 1);
    while (scan < entries.len) : (scan += 1) {
        if (entries[scan].value >= limit) {
            const current = entries[scan];
            sorted_end += 1;
            entries[scan] = entries[sorted_end];
            var insert_at = sorted_end;
            while (insert_at != 0 and entries[insert_at - 1].value < current.value) : (insert_at -= 1) {
                entries[insert_at] = entries[insert_at - 1];
            }
            entries[insert_at] = current;
        }
    }
}

test "vectorSort matches referenceSort, random inputs up to and beyond the 16-move sorter cap" {
    if (comptime !use_avx512_sort) return error.SkipZigTest;
    var rng: std.Random.DefaultPrng = .init(0x5EED_C0FF_EE00_1234);
    const random = rng.random();
    for (0..20000) |trial| {
        const count = 1 + random.uintLessThan(usize, 40); // exercise below, at, and above max=16
        const limit_kind = random.uintLessThan(u8, 3);
        const limit: i32 = switch (limit_kind) {
            0 => std.math.minInt(i32), // every entry qualifies
            1 => 0,
            else => random.intRangeAtMost(i32, -50, 50),
        };

        var a: [64]SortEntry = undefined;
        var b: [64]SortEntry = undefined;
        for (0..count) |i| {
            const raw_move: u16 = @intCast(random.uintLessThan(u32, 4096));
            // Bias values into a small range so ties (equal value, order-sensitive) are
            // exercised often, not just as a rare edge case.
            const value: i32 = random.intRangeAtMost(i32, -20, 20);
            a[i] = .{ .raw_move = raw_move, .reserved = 0, .value = value };
            b[i] = a[i];
        }

        referenceSort(a[0..count], limit);
        vectorSort(b[0..count], limit);

        for (0..count) |idx| {
            testing.expectEqual(a[idx].raw_move, b[idx].raw_move) catch |err| {
                std.debug.print("trial {d} count {d} limit {d} mismatch at {d}\n", .{ trial, count, limit, idx });
                return err;
            };
            try testing.expectEqual(a[idx].value, b[idx].value);
        }
    }
}

test "routeQuiets matches referenceSort for every routable length" {
    if (comptime !use_route) return error.SkipZigTest;
    var rng: std.Random.DefaultPrng = .init(0x8442_0A41_C000_0001);
    const random = rng.random();
    for (0..30000) |trial| {
        const count = 2 + trial % (route_max - 1);
        // Range the scores over clusters of ties and over the full quiet scale, and place the
        // limit from "admits none" to "admits all".
        const scale: i32 = switch (random.uintLessThan(u8, 3)) {
            0 => 4,
            1 => 5000,
            else => 624000,
        };
        const limit = random.intRangeAtMost(i32, -scale - 1, scale + 1);
        var want: [route_max + 16]SortEntry = @splat(.{ .raw_move = 0, .reserved = 0, .value = 0 });
        for (want[0..count]) |*e| e.* = .{
            .raw_move = random.int(u16),
            .reserved = 0,
            .value = random.intRangeAtMost(i32, -scale, scale),
        };
        var got = want;

        // Gather the qualifying moves to the front in their insertion order, as
        // partialInsertionSort does: referenceSort seeds its run with the first entry
        // whatever that entry scores, so hand it one that qualifies.
        var padded: [route_max + 1]SortEntry = undefined;
        padded[0] = .{ .raw_move = 0, .reserved = 0, .value = std.math.maxInt(i32) };
        @memcpy(padded[1..][0..count], want[0..count]);
        referenceSort(padded[0 .. count + 1], limit);
        @memcpy(want[0..count], padded[1..][0..count]);

        routeQuiets(&got, count, limit);
        for (want[0..count], got[0..count], 0..) |w, g, at| {
            if (w.raw_move != g.raw_move or w.value != g.value) {
                std.debug.print("trial {d} count {d} limit {d} mismatch at {d}\n", .{ trial, count, limit, at });
                return error.TestExpectedEqual;
            }
        }
    }
}

test {
    // Gate refAllDecls too, not just the cross-check test above: refAllDecls forces
    // analysis of every declaration in this file regardless of runtime reachability,
    // which would still try to codegen the AVX-512 intrinsic calls inside MoveSorter's methods on
    // a target that can't lower them -- a comptime guard on the call site alone (the
    // test above) does not stop that.
    if (comptime use_route) std.testing.refAllDecls(@This());
}
