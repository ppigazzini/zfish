// Sort up to 32 qualifying quiets by rank at AVX2, as upstream's generic-vector
// MoveSorter does (movepick.cpp, 88fe5abc3): gather the moves at or above the limit four
// at a time, then write each to the slot its rank names, the count of moves that go
// before it.
//
// The order this produces must be the scalar order EXACTLY: one swap of difference moves the
// move loop and with it the search tree. The test at the bottom holds it to the scalar sort.

const std = @import("std");
const builtin = @import("builtin");
const movepick_score = @import("movepick_score.zig");
const movepick_sort_avx512 = @import("movepick_sort_avx512.zig");

const SortEntry = movepick_score.SortEntry;

/// Take the ranked sort at the AVX2 tiers: below them a block of the scan is two moves.
pub const use_avx2_sort = builtin.target.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx2) and
    !movepick_sort_avx512.use_avx512_sort;

pub const max: usize = 32;
const lanes = 8;
const Vec = @Vector(lanes, i32);
/// Count the moves one register of the scan holds.
const block = lanes / 2;

/// Bound the scores, so that no key overflows, and pad the unused lanes below every key.
const padding: i32 = -(1 << 25);
const pad: [block]SortEntry = @splat(.{ .raw_move = 0, .reserved = 0, .value = padding });

/// Gather the moves of `entries` scoring at least `limit`, up to `max` of them, and write them
/// to the front in order. A rejected move behind the front takes the slot of a kept one, as in
/// the scalar sort. Return where the scan stopped and how many moves are in place.
///
/// The scan tests `block` moves at a time, and a block's mask survives the walk over it: the
/// walk only writes slots it has already passed.
pub fn sortRun(entries: [*]SortEntry, count: usize, limit: i32) struct { scan: usize, sorted: usize } {
    var moves: [max + 2 * block]SortEntry = undefined;
    var sorted: usize = 0;
    var scan: usize = 0;
    scanning: while (scan < count) : (scan += block) {
        // The list has room for `max_moves`, so a last short block loads and drops its tail.
        const words: Vec = @as(*align(4) const [lanes]i32, @ptrCast(entries + scan)).*;
        var hits: u32 = @as(u8, @bitCast(words >= @as(Vec, @splat(limit)))) & 0xaa;
        if (count - scan < block) hits &= (@as(u32, 1) << @intCast(2 * (count - scan))) - 1;
        while (hits != 0) : (hits &= hits - 1) {
            const at = scan + (@ctz(hits) >> 1);
            if (sorted == max) {
                scan = at;
                break :scanning;
            }
            moves[sorted] = entries[at];
            entries[at] = entries[sorted];
            sorted += 1;
        }
    }

    moves[sorted..][0..block].* = pad;
    moves[sorted + block ..][0..block].* = pad;
    if (sorted <= 8) {
        write(1, &moves, sorted, entries);
    } else if (sorted <= 16) {
        write(2, &moves, sorted, entries);
    } else {
        var at = sorted + 2 * block;
        while (at < max) : (at += block) moves[at..][0..block].* = pad;
        write(4, &moves, sorted, entries);
    }
    return .{ .scan = @min(scan, count), .sorted = sorted };
}

/// Write each move to its rank. The key is `value * max - index`: no two are equal and a tie
/// keeps its order, so one compare a lane ranks a move.
inline fn write(comptime chunks: usize, moves: *const [max + 2 * block]SortEntry, count: usize, out: [*]SortEntry) void {
    const Keys = @Vector(chunks * lanes, i32);
    var keys: [chunks * lanes]i32 = undefined;
    inline for (0..chunks) |k| {
        const words: @Vector(2 * lanes, i32) = @as(*align(4) const [2 * lanes]i32, @ptrCast(moves[k * lanes ..])).*;
        const values = @shuffle(i32, words, undefined, [lanes]i32{ 1, 3, 5, 7, 9, 11, 13, 15 });
        keys[k * lanes ..][0..lanes].* = values * @as(Vec, @splat(max)) - std.simd.iota(i32, lanes) - @as(Vec, @splat(k * lanes));
    }
    const all: Keys = keys;
    for (moves[0..count], keys[0..count]) |move, key| {
        std.debug.assert(move.value > padding and move.value < -padding);
        const above: @Int(.unsigned, chunks * lanes) = @bitCast(all > @as(Keys, @splat(key)));
        out[@popCount(above)] = move;
    }
}

test "the ranked run is the scalar sort's" {
    if (comptime !use_avx2_sort) return;
    var prng = std.Random.DefaultPrng.init(0x9e3779b97f4a7c15);
    const random = prng.random();
    for (0..4000) |round| {
        var want: [64]SortEntry = undefined;
        const count = random.uintLessThan(usize, want.len + 1 - 3); // the last block loads past the end
        const spread: i32 = if (round % 2 == 0) 6 else 400_000;
        for (want[0..count], 0..) |*entry, i| entry.* = .{
            .raw_move = @intCast(i),
            .reserved = 0,
            .value = random.intRangeAtMost(i32, -spread, spread),
        };
        var got = want;
        const limit = random.intRangeAtMost(i32, -spread, spread);
        const run = sortRun(&got, count, limit);
        // A run that fills stops early, and what it has scanned is sorted.
        try std.testing.expect(run.scan == count or run.sorted == max);
        // referenceSort seeds its run with the first entry whatever that scores, so hand it one
        // that qualifies.
        var padded: [want.len + 1]SortEntry = undefined;
        padded[0] = .{ .raw_move = 0, .reserved = 0, .value = std.math.maxInt(i32) };
        @memcpy(padded[1..][0..run.scan], want[0..run.scan]);
        movepick_sort_avx512.referenceSort(padded[0 .. run.scan + 1], limit);
        @memcpy(want[0..run.scan], padded[1..][0..run.scan]);
        try std.testing.expectEqualSlices(SortEntry, want[0..count], got[0..count]);
    }
}
