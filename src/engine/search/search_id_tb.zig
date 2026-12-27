// Order the root moves when the root is in the tablebases, as upstream's same_tb_group and
// promote_best_tb_move do (search.cpp, upstream d3d967756).
//
// A tablebase rank orders by distance to zeroing, which is not distance to mate. So the wins
// are searched as one group and the losses as another, whatever their ranks, and the search
// orders each by score; only the draws keep one group per rank. The rank decides again at the
// end of the iteration, unless the best move has an exact mate score: playing the search's
// favourite without one could shuffle a won ending into the fifty-move rule.

const std = @import("std");
const search_types = @import("search_types");
const sv = @import("search_values.zig");

const RootMove = search_types.RootMove;

inline fn isMate(v: i32) bool {
    return v >= sv.value_mate_in_max;
}
/// Count -VALUE_INFINITE as mated, as upstream's is_mated does.
inline fn isMated(v: i32) bool {
    return v != -sv.value_inf and v <= -sv.value_mate_in_max;
}

/// Say whether two root moves are searched together.
pub fn sameTbGroup(a: *const RootMove, b: *const RootMove) bool {
    return a.tb_rank == b.tb_rank or (sv.isDecisive(a.tb_score) and a.tb_score == b.tb_score);
}

/// Bring the group's best-ranked move to the front, unless an exact mate score leads it.
/// `pv_idx` is the last line searched and `stopped` says the search was cut off in it.
pub fn promoteBestTbMove(root_moves: []RootMove, pv_idx: usize, stopped: bool) void {
    const best_move = &root_moves[0];
    // A stopped first line has proven no loss, so a mated-in score there decides nothing.
    if (!best_move.isInexact() and
        (isMate(best_move.score) or (isMated(best_move.score) and (pv_idx != 0 or !stopped)))) return;

    var last: usize = 1;
    while (last < root_moves.len and sameTbGroup(&root_moves[last], best_move)) last += 1;

    // Never promote a proven mated-in on its rank. The searched lines are sorted by score, so
    // whatever follows the first one is mated too.
    if (best_move.tb_score < 0) {
        for (root_moves[1..@min(pv_idx + 1, last)], 1..) |*rm, i| {
            if (isMated(rm.score) and rm.isExactLoss(sv.isLoss(rm.score))) {
                last = i;
                break;
            }
        }
    }

    // Take the first of equals, which the search ordered best.
    var best: usize = 0;
    for (root_moves[1..last], 1..) |*rm, i| {
        if (rm.tb_rank > root_moves[best].tb_rank) best = i;
    }
    if (best == 0) return;
    std.mem.rotate(RootMove, root_moves[0 .. best + 1], best);

    // The promoted move may be unsearched, or searched only in part.
    const promoted = &root_moves[0];
    if (promoted.score == -sv.value_inf or isMated(promoted.score)) {
        promoted.score = promoted.tb_score;
        promoted.uci_score = promoted.tb_score;
        promoted.unsetInexact();
    }
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const win = sv.value_tb;
const mate_in_5 = sv.value_mate - 5;

/// Build a move named by `id`; no PV is allocated, so nothing needs a deinit.
fn line(id: u16, rank: i32, tb_score: i32, score: i32) RootMove {
    return .{ .sel_depth = id, .tb_rank = rank, .tb_score = tb_score, .score = score, .uci_score = score };
}

fn expectOrder(root_moves: []const RootMove, comptime ids: []const i32) !void {
    for (root_moves, ids) |*rm, id| try testing.expectEqual(id, rm.sel_depth);
}

test "sameTbGroup joins the wins and the losses, and keeps the draws by rank" {
    const a = line(1, 1000, win, 0);
    const b = line(2, 900, win, 0);
    const loss = line(3, -900, -win, 0);
    const cursed = line(4, 10, 1, 0);
    const drawn = line(5, 0, 0, 0);
    const drawn_twin = line(6, 0, 1, 0);
    const drawn_apart = line(7, 5, 0, 0);
    try testing.expect(sameTbGroup(&a, &b));
    try testing.expect(!sameTbGroup(&a, &loss));
    try testing.expect(!sameTbGroup(&a, &cursed));
    try testing.expect(sameTbGroup(&drawn, &drawn_twin));
    try testing.expect(!sameTbGroup(&drawn, &drawn_apart));
}

test "promoteBestTbMove: the rank leads again unless an exact mate does" {
    // The search prefers move 1; the tables prefer 3, then 2. Rotate, never swap.
    const start = [_]RootMove{ line(1, 900, win, 700), line(2, 950, win, 600), line(3, 1000, win, 500), line(4, 0, 0, 0) };
    var rms = start;
    promoteBestTbMove(&rms, 2, false);
    try expectOrder(&rms, &.{ 3, 1, 2, 4 });
    try testing.expectEqual(@as(i32, 500), rms[0].score);

    // An exact mate stays where the search put it, but a mate bound does not.
    rms = start;
    rms[0].score = mate_in_5;
    promoteBestTbMove(&rms, 2, false);
    try expectOrder(&rms, &.{ 1, 2, 3, 4 });
    rms[0].inexact_lower = true;
    promoteBestTbMove(&rms, 2, false);
    try expectOrder(&rms, &.{ 3, 1, 2, 4 });

    // Moves of equal rank keep the search's order.
    rms = start;
    for (rms[0..3]) |*rm| rm.tb_rank = 1000;
    promoteBestTbMove(&rms, 2, false);
    try expectOrder(&rms, &.{ 1, 2, 3, 4 });

    // An unsearched move takes its tablebase score, exactly.
    rms = start;
    rms[2].score = -sv.value_inf;
    rms[2].inexact_upper = true;
    promoteBestTbMove(&rms, 0, false);
    try expectOrder(&rms, &.{ 3, 1, 2, 4 });
    try testing.expectEqual(@as(i32, win), rms[0].score);
    try testing.expectEqual(@as(i32, win), rms[0].uci_score);
    try testing.expect(!rms[0].isInexact());
}

test "promoteBestTbMove: a proven mated-in line is not promoted, nor is one past it" {
    const start = [_]RootMove{ line(1, -900, -win, -win), line(2, -700, -win, -mate_in_5 - 2), line(3, -600, -win, -mate_in_5) };
    var rms = start;
    promoteBestTbMove(&rms, 2, false);
    try expectOrder(&rms, &.{ 1, 2, 3 });

    // A bound proves nothing, so the rank decides and the mated score gives way.
    rms[1].inexact_lower = true;
    rms[2].inexact_lower = true;
    promoteBestTbMove(&rms, 2, false);
    try expectOrder(&rms, &.{ 3, 1, 2 });
    try testing.expectEqual(@as(i32, -win), rms[0].score);

    // A mated-in first line decides when it is complete, and not when the search stopped in it.
    rms = start;
    rms[0].score = -mate_in_5;
    promoteBestTbMove(&rms, 0, false);
    try expectOrder(&rms, &.{ 1, 2, 3 });
    promoteBestTbMove(&rms, 0, true);
    try expectOrder(&rms, &.{ 3, 1, 2 });

    // A stopped first line that never finished stands at -VALUE_INFINITE.
    rms = start;
    rms[0].score = -sv.value_inf;
    promoteBestTbMove(&rms, 0, true);
    try expectOrder(&rms, &.{ 3, 1, 2 });
}
