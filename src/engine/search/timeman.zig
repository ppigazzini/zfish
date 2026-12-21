//! Port Stockfish's TimeManagement::init.
//!
//! EVERY time quantity here is MILLISECONDS, the unit upstream uses and the unit both ends of
//! this call already speak: `limits.time`/`limits.inc` come straight off the UCI `go wtime`/
//! `winc` tokens (uci.zig:59), `Move Overhead` is a spin option in ms, and clock.now() reports
//! ms. That matters because the formula below compares against BARE CONSTANTS that only hold in
//! ms -- `scaled_time < 1000` means "under one second", and `log10(scaled_time / 1000.0)` means
//! "log10 of the seconds remaining". Feed this microseconds and neither line means what it says:
//! the moves-to-go reduction would stop firing and the log would sit three decades off, with the
//! engine silently mis-budgeting every move. No gate in this repo would notice -- bench, parity
//! and every perf harness are node-limited, so they never execute a line of time management.
//! Keep the `_ms` suffixes; they are the only place that invariant is written down.

const std = @import("std");

pub const TimemanInput = struct {
    time_ms: i64,
    // Carry the OPPONENT's clock too: the time-disadvantage scaling below is the one
    // formula that reads both sides. Unused when `movestogo == 1` or under nodestime.
    opp_time_ms: i64,
    inc_ms: i64,
    start_time: i64,
    npmsec: i64,
    movetime_ms: i64,
    move_overhead: i64,
    available_nodes: i64,
    // Carry the two cyclic-nodestime members across searches: the budget one cycle is worth,
    // and the `movestogo` the previous search saw. Both are meaningless off nodestime.
    cyclic_budget: i64,
    previous_movestogo: i32,
    current_optimum_time: i64,
    current_maximum_time: i64,
    movestogo: i32,
    ply: i32,
    original_time_adjust: f64,
    ponder: u8,
};

/// Stand for "no time bound" in the two budget members. Half of i64's range rather than all of
/// it, so the comparisons that add to a budget (`elapsed > maximum`, and the sums
/// search_id_loop forms from it) cannot overflow the way an actual maxInt would.
pub const no_bound: i64 = std.math.maxInt(i64) / 2;

pub const TimemanOutput = struct {
    time_ms: i64,
    inc_ms: i64,
    start_time: i64,
    npmsec: i64,
    movetime_ms: i64,
    available_nodes: i64,
    cyclic_budget: i64,
    previous_movestogo: i32,
    optimum_time: i64,
    maximum_time: i64,
    original_time_adjust: f64,
    use_nodes_time: u8,
};

pub fn init(input: TimemanInput) TimemanOutput {
    var output = TimemanOutput{
        .time_ms = input.time_ms,
        .inc_ms = input.inc_ms,
        .start_time = input.start_time,
        // The LIMIT, not the option: it is set below only once there is a clock to convert,
        // as upstream sets `limits.npmsec` past its no-clock return. Two readers act on it --
        // the post-search node-budget advance and the tablebase PV deadline -- and a search
        // with no clock of its own, `go depth N` under nodestime, must reach neither.
        .npmsec = 0,
        .movetime_ms = input.movetime_ms,
        .available_nodes = input.available_nodes,
        .cyclic_budget = input.cyclic_budget,
        .previous_movestogo = input.previous_movestogo,
        .optimum_time = input.current_optimum_time,
        .maximum_time = input.current_maximum_time,
        .original_time_adjust = input.original_time_adjust,
        .use_nodes_time = if (input.npmsec != 0) 1 else 0,
    };

    // Convert `movetime` into the unit the search compares it in. Under `nodestime`
    // checkTime's `elapsed` is a NODE count, so an unconverted figure stops the search after
    // N nodes rather than after N milliseconds' worth of them. Convert BEFORE the no-clock
    // early return, so `go movetime N` carrying no clock is converted too.
    if (output.use_nodes_time != 0) output.movetime_ms *= input.npmsec;

    // No clock for the SIDE TO MOVE. Write both budgets anyway.
    //
    // The readers are gated by `use_time_management`, which is `time[WHITE] or time[BLACK]`
    // (search_setup.zig) -- so it is true whenever EITHER side has a clock, and `go btime N`
    // with White to move passes the guard while taking this early return. Leaving the two
    // members alone is therefore not "no time management", it is the PREVIOUS search's:
    // `go wtime 200 btime 200` followed by `go btime 1000` stopped at depth 6 in about a
    // millisecond, spending a budget that belonged to the move before it. On the first search
    // of a process they are still zero, which is an instant move at depth 3. Neither is a
    // decision anybody made.
    //
    // NO_BOUND RATHER THAN ZERO, because the value chosen IS the behaviour on this input.
    // Zero makes the case an instant move; no_bound makes it a search that runs until
    // something else stops it -- `stop`, a node limit, or the caller -- and that is the answer
    // that cannot lose a game on a clock the caller never sent. A real GUI sends both clocks;
    // this states once what the malformed case means instead of letting it fall out of
    // whatever the last search left behind.
    //
    // Upstream reads two uninitialised members here (memcheck reports both, at `check_time`'s
    // `elapsed > tm.maximum()` and at iterative_deepening's `min(totalTime, tm.maximum())`),
    // so there is no upstream behaviour to be faithful TO on this input -- which is why this
    // costs the bench nothing: it is a path no bench, golden or differential reaches.
    if (input.time_ms == 0) {
        output.optimum_time = no_bound;
        output.maximum_time = no_bound;
        return output;
    }

    var move_overhead = input.move_overhead;

    if (output.use_nodes_time != 0) {
        if (output.available_nodes == -1) {
            // Only once at game start. The first limit includes the increment (both in ms),
            // so a cycle is worth the clock MINUS it.
            output.available_nodes = input.npmsec * input.time_ms;
            output.cyclic_budget = input.npmsec * (input.time_ms - input.inc_ms);
        } else if (input.movestogo > 0 and input.movestogo > input.previous_movestogo and output.cyclic_budget > 0) {
            // A cyclic control (40/10 and friends) tops the clock up when movestogo climbs
            // back rather than counting down; under nodestime nothing else grants that
            // top-up, so the engine budgeted the whole session as one cycle and flagged.
            output.available_nodes += output.cyclic_budget;
        }
        output.previous_movestogo = input.movestogo;

        output.time_ms = output.available_nodes;
        output.inc_ms *= input.npmsec;
        output.npmsec = input.npmsec;
        move_overhead *= input.npmsec;
    }

    const scale_factor: i64 = if (output.use_nodes_time != 0) input.npmsec else 1;
    // Floor the scaled clock at 1. Under nodestime a budget smaller than `npmsec` divides to
    // zero, and zero feeds `log10` below as -inf, which carries through `opt_constant` into an
    // infinite `opt_scale` and an unrepresentable `@intFromFloat`.
    const scaled_time = @max(@as(i64, 1), @divTrunc(output.time_ms, scale_factor));

    var mtg: i64 = if (input.movestogo != 0)
        @min(@as(i64, input.movestogo), 50)
    else
        50;

    // Reduce the horizon gradually under one second. Leave it alone in a CYCLIC time
    // control: there `movestogo` is the real number of moves left before the clock is
    // topped up, and shrinking it below that budgets each move as if the whole session
    // ended at the next control -- which is how the engine flagged.
    if (scaled_time < 1000 and input.movestogo == 0) {
        mtg = @intFromFloat(@as(f64, @floatFromInt(scaled_time)) * 0.05);
    }

    const time_left = @max(
        @as(i64, 1),
        output.time_ms + output.inc_ms * (mtg - 1) - move_overhead * (2 + mtg),
    );

    var opt_scale: f64 = undefined;
    var max_scale: f64 = undefined;
    var original_time_adjust = output.original_time_adjust;

    if (input.movestogo == 0) {
        if (original_time_adjust < 0) {
            // Divide a nodestime budget back to milliseconds first: the constants are fitted
            // to those, and a node count reads as a far longer clock (upstream a5b0d449b).
            const time_left_ms = @as(f64, @floatFromInt(time_left)) / @as(f64, @floatFromInt(scale_factor));
            original_time_adjust = 0.3272 * @log10(time_left_ms) - 0.4141;
        }

        const log_time_in_sec =
            @log10(@as(f64, @floatFromInt(scaled_time)) / 1000.0);
        const opt_constant = @min(0.0029869 + 0.00033554 * log_time_in_sec, 0.004905);
        const max_constant = @max(3.3744 + 3.0608 * log_time_in_sec, 3.1441);

        opt_scale = @min(
            0.012112 + std.math.pow(f64, @as(f64, @floatFromInt(input.ply)) + 3.22713, 0.46866) * opt_constant,
            0.19404 * @as(f64, @floatFromInt(output.time_ms)) / @as(f64, @floatFromInt(time_left)),
        ) * original_time_adjust;

        max_scale = @min(6.873, max_constant + @as(f64, @floatFromInt(input.ply)) / 12.352);
    } else {
        opt_scale = @min(
            (0.88 + @as(f64, @floatFromInt(input.ply)) / 116.4) / @as(f64, @floatFromInt(mtg)),
            0.88 * @as(f64, @floatFromInt(output.time_ms)) / @as(f64, @floatFromInt(time_left)),
        );
        max_scale = 1.3 + 0.11 * @as(f64, @floatFromInt(mtg));
    }

    // Spend less when behind on the clock. Skipped in two cases, and upstream marks both
    // load-bearing:
    //   - under `nodestime` the opponent's node budget is not derivable deterministically,
    //     and `time_ms` has already been rewritten to a node count above;
    //   - on the last move of a cyclic control (`movestogo == 1`) the advantage reads wildly
    //     wrong, because an opponent who has already moved carries the next cycle's increment
    //     and we do not -- the resulting cut favours blunders.
    if (output.use_nodes_time == 0 and input.movestogo != 1) {
        const ours: f64 = @floatFromInt(output.time_ms);
        const theirs: f64 = @floatFromInt(input.opp_time_ms);
        const time_advantage = (ours - theirs) / (1.0 + ours + theirs);
        opt_scale *= 1 + 0.9 * @min(time_advantage, 0.0);
    }

    output.optimum_time = @intFromFloat(@max(
        1.0,
        opt_scale * @as(f64, @floatFromInt(time_left)),
    ));
    output.maximum_time = @intFromFloat(@max(
        @as(f64, @floatFromInt(output.optimum_time)),
        @min(
            0.8097 * @as(f64, @floatFromInt(output.time_ms)) - @as(f64, @floatFromInt(move_overhead)),
            max_scale * @as(f64, @floatFromInt(output.optimum_time)),
        ),
    ));

    if (input.ponder != 0) {
        output.optimum_time += @divTrunc(output.optimum_time, 4);
    }

    output.original_time_adjust = original_time_adjust;
    return output;
}

// --- tests--------------------------------------------------------------
// Mirror Stockfish's TimeManagement::init. The exact float outputs are not
// pinned (they track upstream constants); these assert the structural invariants.
const base = TimemanInput{
    .time_ms = 60_000, // 60s + 0.1s, the classic bullet TC -- in MILLISECONDS, as the engine
    .inc_ms = 100, // feeds it. The old values were these three scaled by 1000, i.e. read as
    .start_time = 0, // microseconds; they described a 16-hour game and exercised a branch of the
    .npmsec = 0, // formula (scaled_time >= 1000) that a real bullet TC never takes.
    .movetime_ms = 0,
    .move_overhead = 10,
    .available_nodes = -1,
    .cyclic_budget = 0,
    .previous_movestogo = 0,
    .current_optimum_time = 0,
    .current_maximum_time = 0,
    .movestogo = 0,
    .ply = 20,
    .original_time_adjust = -1,
    .ponder = 0,
    // Leave the opponent on zero so the time-disadvantage scaling is a no-op for every test
    // that only moves OUR clock: the scaling never spends MORE, so an opponent with no time
    // cannot perturb an assertion about the rest of the formula. It has its own test below.
    .opp_time_ms = 0,
};

test "timeman: no clock for the side to move yields no bound, not the last search's budget" {
    // This test used to assert the pass-through -- that 111 and 222 came back out -- which
    // PINNED the defect rather than the behaviour. The readers are gated by
    // `use_time_management`, which is `time[WHITE] or time[BLACK]`, so `go btime N` with White
    // to move passes the guard and takes this path; carrying the incoming values then spends
    // the PREVIOUS search's budget on this one. Measured before the fix: `go wtime 200 btime
    // 200` followed by `go btime 1000` stopped at depth 6 in about a millisecond.
    var in = base;
    in.time_ms = 0;
    in.current_optimum_time = 111; // the previous search's budget, which must NOT survive
    in.current_maximum_time = 222;
    const out = init(in);
    try std.testing.expectEqual(no_bound, out.optimum_time);
    try std.testing.expectEqual(no_bound, out.maximum_time);
    try std.testing.expectEqual(@as(u8, 0), out.use_nodes_time);

    // A fresh process carries zeros rather than a stale budget, and zero is the other wrong
    // answer: an instant move at depth 3. The path must not distinguish the two.
    var fresh = base;
    fresh.time_ms = 0;
    const out_fresh = init(fresh);
    try std.testing.expectEqual(no_bound, out_fresh.optimum_time);
    try std.testing.expectEqual(no_bound, out_fresh.maximum_time);

    // no_bound must survive the arithmetic that reads it. search_id_loop forms sums against
    // `maximum`, so half the range rather than all of it is what keeps those from overflowing.
    try std.testing.expect(out.maximum_time > 0);
    try std.testing.expect(out.maximum_time < std.math.maxInt(i64) - out.maximum_time);

    // The side-to-move DOES have a clock: the ordinary path, which must still compute a real
    // budget rather than the sentinel.
    var real = base;
    real.time_ms = 1000;
    const out_real = init(real);
    try std.testing.expect(out_real.maximum_time < no_bound);
    try std.testing.expect(out_real.optimum_time > 0);
}

test "timeman: a real budget yields 0 < optimum <= maximum" {
    const out = init(base);
    try std.testing.expect(out.optimum_time > 0);
    try std.testing.expect(out.maximum_time >= out.optimum_time);
    // and with an explicit movestogo
    var mtg = base;
    mtg.movestogo = 30;
    const out2 = init(mtg);
    try std.testing.expect(out2.optimum_time > 0);
    try std.testing.expect(out2.maximum_time >= out2.optimum_time);
}

test "timeman: ponder boosts optimum by exactly 25%" {
    var in = base;
    in.original_time_adjust = 1.0;
    const no_ponder = init(in);
    in.ponder = 1;
    const with_ponder = init(in);
    try std.testing.expectEqual(
        no_ponder.optimum_time + @divTrunc(no_ponder.optimum_time, 4),
        with_ponder.optimum_time,
    );
}

// Pin the MILLISECOND contract at the three TCs the Elo matrix actually plays. Sub-second
// budgets are the only ones that take the `scaled_time < 1000` moves-to-go reduction, so they
// are what a unit slip breaks first: read as microseconds, 0.4s leaves mtg at 50 instead of 20,
// `time_left` collapses from 256 to 76, and `optimum_time` bottoms out at the max(1.0, ...)
// floor -- the engine budgets 1ms per move and plays the rest of the game on the increment.
// Assert the floor is NOT hit, which is the symptom, rather than the internal mtg.
// Pin the time-disadvantage scaling: a clock deficit shrinks the optimum budget, an equal or
// winning clock leaves it alone, and the two documented escapes -- nodestime and the last move
// of a cyclic control -- put it back. Upstream marks both escapes load-bearing.
test "timeman: a clock deficit shrinks the optimum budget, and its two escapes restore it" {
    var even = base;
    even.opp_time_ms = even.time_ms;
    const even_opt = init(even).optimum_time;

    var behind = base;
    behind.opp_time_ms = 10 * behind.time_ms;
    try std.testing.expect(init(behind).optimum_time < even_opt);

    var ahead = base;
    ahead.opp_time_ms = @divTrunc(ahead.time_ms, 10);
    try std.testing.expectEqual(even_opt, init(ahead).optimum_time);

    // movestogo == 1: the opponent who has already moved carries the next cycle's increment,
    // so the deficit reads wildly wrong and the scaling stands down.
    var last_of_cycle = behind;
    last_of_cycle.movestogo = 1;
    var even_cycle = even;
    even_cycle.movestogo = 1;
    try std.testing.expectEqual(init(even_cycle).optimum_time, init(last_of_cycle).optimum_time);
}

test "timeman: sub-second budgets take the moves-to-go reduction (ms, not us)" {
    for ([_]struct { t: i64, i: i64 }{ .{ .t = 100, .i = 1 }, .{ .t = 400, .i = 4 }, .{ .t = 700, .i = 7 } }) |tc| {
        var in = base;
        in.time_ms = tc.t;
        in.inc_ms = tc.i;
        const out = init(in);
        // Never hand out more than the whole clock, and keep the pair ordered.
        try std.testing.expect(out.maximum_time <= tc.t);
        try std.testing.expect(out.optimum_time <= out.maximum_time);
    }
    // 0.4s is the discriminating case: 2ms on the ms reading, the 1ms floor on the us reading.
    var in = base;
    in.time_ms = 400;
    in.inc_ms = 4;
    try std.testing.expect(init(in).optimum_time > 1);
}

// Pin the cyclic-time-control horizon: with `movestogo` set, a sub-second budget must keep
// the caller's move count instead of the `scaled_time * 0.05` reduction. Discriminate on two
// different movestogo values at one clock -- the reduction ignores movestogo, so before the
// fix both landed on the same mtg and produced the SAME optimum.
test "timeman: a cyclic TC keeps movestogo as the horizon under one second" {
    var few = base;
    few.time_ms = 400;
    few.inc_ms = 0;
    few.movestogo = 2;
    var many = few;
    many.movestogo = 40;
    try std.testing.expect(init(few).optimum_time > init(many).optimum_time);
}

// Pin the cyclic top-up under nodestime. A cyclic control tops the clock up when `movestogo`
// climbs back instead of counting down; nothing else grants that under nodestime, so before
// this the engine budgeted a whole 40/10 session as one cycle and flagged.
test "timeman: a cyclic control tops the node budget up when movestogo climbs" {
    var first = base;
    first.npmsec = 600;
    first.time_ms = 10_000;
    first.inc_ms = 0;
    first.movestogo = 40;
    const after_first = init(first);
    try std.testing.expectEqual(@as(i64, 600 * 10_000), after_first.available_nodes);
    try std.testing.expectEqual(@as(i64, 600 * 10_000), after_first.cyclic_budget);
    try std.testing.expectEqual(@as(i32, 40), after_first.previous_movestogo);

    // Counting DOWN inside the cycle grants nothing.
    var mid = first;
    mid.movestogo = 39;
    mid.available_nodes = 5_000_000;
    mid.cyclic_budget = after_first.cyclic_budget;
    mid.previous_movestogo = 40;
    try std.testing.expectEqual(@as(i64, 5_000_000), init(mid).available_nodes);

    // Climbing back to the top of the next cycle grants exactly one cycle.
    var wrap = mid;
    wrap.movestogo = 40;
    wrap.previous_movestogo = 1;
    try std.testing.expectEqual(@as(i64, 5_000_000 + 600 * 10_000), init(wrap).available_nodes);

    // The increment is already inside the first limit, so a cycle is worth the clock minus it.
    var with_inc = first;
    with_inc.inc_ms = 100;
    try std.testing.expectEqual(@as(i64, 600 * (10_000 - 100)), init(with_inc).cyclic_budget);
}

// Pin the nodestime floor: `available_nodes` below `npmsec` scales to a zero clock, and the
// budget must stay a finite, ordered pair rather than the max(1.0, inf) the log10 produced.
test "timeman: a scaled clock under 1 node-ms still yields a finite budget" {
    var in = base;
    in.npmsec = 600;
    in.available_nodes = 100; // fewer nodes left than one node-millisecond buys
    const out = init(in);
    try std.testing.expect(out.optimum_time >= 1);
    try std.testing.expect(out.maximum_time >= out.optimum_time);
}

test "timeman: nodestime and the wall clock take the same time adjustment" {
    const clock = init(base);
    var in = base;
    in.npmsec = 600;
    try std.testing.expectEqual(clock.original_time_adjust, init(in).original_time_adjust);
}

test "timeman: nodestime converts movetime into nodes" {
    // checkTime compares `movetime` against a NODE count under nodestime, so the limit has to
    // be scaled here or `go movetime N` stops after N nodes. Converted before the no-clock
    // early return, so `go movetime N` with no clock at all is converted too.
    var in = base;
    in.npmsec = 600;
    in.movetime_ms = 500;
    try std.testing.expectEqual(@as(i64, 300_000), init(in).movetime_ms);

    var no_clock = in;
    no_clock.time_ms = 0;
    try std.testing.expectEqual(@as(i64, 300_000), init(no_clock).movetime_ms);

    // Without nodestime the figure passes through as the millisecond count it is.
    var off = base;
    off.movetime_ms = 500;
    try std.testing.expectEqual(@as(i64, 500), init(off).movetime_ms);
}

// Pin where the limit is set. With no clock of its own the search must leave `npmsec` at zero:
// the main thread then skips the node-budget advance, and `available_nodes` stays -1 for the
// next clocked search to initialise. Setting it anyway advanced -1 to 0, so a clocked search
// after `go depth N` under nodestime read a zero budget and moved at depth 1.
test "timeman: the npmsec limit is set only past the no-clock return" {
    var in = base;
    in.npmsec = 600;
    try std.testing.expectEqual(@as(i64, 600), init(in).npmsec);

    var no_clock = in;
    no_clock.time_ms = 0;
    try std.testing.expectEqual(@as(i64, 0), init(no_clock).npmsec);
    try std.testing.expectEqual(@as(u8, 1), init(no_clock).use_nodes_time);

    try std.testing.expectEqual(@as(i64, 0), init(base).npmsec);
}

test "timeman: npmsec != 0 enables nodes-time mode" {
    var in = base;
    in.npmsec = 600;
    in.time_ms = 1000;
    in.movestogo = 40;
    try std.testing.expectEqual(@as(u8, 1), init(in).use_nodes_time);
    try std.testing.expectEqual(@as(u8, 0), init(base).use_nodes_time);
}
