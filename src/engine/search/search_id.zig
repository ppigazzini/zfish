// Orchestrate iterative deepening. Provide the per-search worker-graph reads +
// time-management / thread-pool / skill / vote primitives the search root loop
// (workerStartSearching / iterativeDeepening, which stay in search_driver because
// they call the node recursion) drives. Touch none of the qsearch/search
// recursion, so form a std-free leaf over the worker/board POD leaves + the
// option/timeman/tt/thread runtimes. Find the context types + shared worker
// accessors in the search_ctx leaf both sides import.

const std = @import("std");
const worker_layout = @import("worker_layout");
const option_port = @import("option_source");
const timeman_port = @import("timeman");
const tt = @import("tt");
const thread_ops = @import("thread_ops");
const nnue_acc = @import("nnue_accumulator");
const position_query = @import("position_query");
const time_source = @import("time_source");
const search_timing = @import("search_timing");
const search_ctx = @import("search_ctx");

const SsCtx = search_ctx.SsCtx;
const ZfishIdState = search_ctx.ZfishIdState;
const RootMove = worker_layout.RootMove;

/// Define the value bounds the ID loop's mate/TB checks read (search.h constants).
const q_value_inf: i32 = 32001;
const q_value_mate_in_max: i32 = 31754; // q_value_mate(32000) - q_max_ply(246)
const q_value_tb_win: i32 = 31507; // q_value_tb(31753) - q_max_ply(246)
const workerThreadsPool = search_ctx.workerThreadsPool;
const workerManager = search_ctx.workerManager;
const workerRootMove0 = search_ctx.workerRootMove0;
const workerTT = search_ctx.workerTT;
const sideToMove = position_query.sideToMove;
const gamePly = position_query.gamePly;

comptime {
    // Pin the Worker's embedded arena size to the eval zone's layout, so the
    // constructor's size-sentinel write (arena end - 64) lands on the arena's live
    // size field.
    if (worker_layout.accumulator_stack_size != nnue_acc.arena_bytes)
        @compileError("worker_layout.accumulator_stack_size must equal nnue_acc_layout.arena_bytes");
    // Pin the refresh cache the same way: the Worker embeds refresh_table_bytes of it and the
    // eval-trace and fuzz arenas size theirs by accumulator_caches_size, and clearRefreshCache
    // writes every entry the layout implies -- a grown entry would overrun all three silently.
    if (worker_layout.refresh_table_bytes != nnue_acc.refresh_table_bytes)
        @compileError("worker_layout.refresh_table_bytes must equal nnue_refresh_cache.table_bytes");
    if (worker_layout.accumulator_caches_size != nnue_acc.refresh_table_bytes)
        @compileError("worker_layout.accumulator_caches_size must equal nnue_refresh_cache.table_bytes");
}

pub fn ssPrologue(wl: *worker_layout.WorkerLayout) void {
    nnue_acc.stackReset(@ptrCast(&wl.accumulator_stack));
    wl.last_iteration_pv.length = 0;
}

/// Sum and reset each thread's worker bestMoveChanges (atomic u64), as a double.
pub fn searchIdCollectBmc(wl: *const worker_layout.WorkerLayout) f64 {
    const tp = wl.threads;
    const count = tp.numThreads();
    var tot: f64 = 0;
    for (0..count) |i| {
        const wkr = tp.threadTyped(i).worker.?;
        // Read and clear another worker's counter while it is running, as upstream does through
        // RelaxedAtomic (search.cpp:563-564).
        const bmc = &wkr.best_move_changes;
        tot += @floatFromInt(@atomicLoad(u64, bmc, .monotonic));
        @atomicStore(u64, bmc, 0, .monotonic);
    }
    return tot;
}

pub fn ssSetStop(wl: *const worker_layout.WorkerLayout) void {
    @atomicStore(u8, &workerThreadsPool(wl).stop, 1, .monotonic);
}

/// !threads.stop && (manager->ponder || limits.infinite).
///
/// Load both flags atomically: the caller spins on this in an empty loop, where a plain load is
/// loop-invariant and hoists out of the loop into `jmp .`.
pub fn ssShouldBusywait(wl: *const worker_layout.WorkerLayout) u8 {
    if (@atomicLoad(u8, &workerThreadsPool(wl).stop, .monotonic) != 0) return 0;
    const ponder = @atomicLoad(u8, &workerManager(wl).?.ponder, .monotonic);
    const infinite = wl.limits.infinite;
    return if (ponder != 0 or infinite != 0) 1 else 0;
}

pub fn ssSetPrevScores(wl: *const worker_layout.WorkerLayout, best: *const worker_layout.WorkerLayout) void {
    const rmv = workerRootMove0(best);
    const sm = workerManager(wl).?;
    sm.best_previous_score = rmv.score;
    sm.best_previous_average_score = rmv.average_score;
}

pub fn optInt(name: []const u8) i32 {
    return option_port.intByName(name);
}

/// Read the per-search context flags off the worker graph + the OptionsModel.
pub fn ssContext(wl: *const worker_layout.WorkerLayout, out: *SsCtx) void {
    const limit_strength = optInt("UCI_LimitStrength") != 0;
    const uci_elo: i32 = if (limit_strength) optInt("UCI_Elo") else 0;
    const skill_level = optInt("Skill Level");
    const skill_enabled = uci_elo != 0 or skill_level < 20;

    out.is_mainthread = @intFromBool(wl.thread_idx == 0);
    out.root_moves_empty = @intFromBool(wl.root_moves.len == 0);
    out.limits_depth = wl.limits.depth;
    out.skill_enabled = @intFromBool(skill_enabled);
}

/// Init per-search TimeManagement + TT new-search (main thread). Build the timeman
/// input from the worker's limits/rootPos + the manager's tm, read nodestime/Move
/// Overhead/Ponder from the OptionsModel, write the outputs back, and bump the TT
/// generation.
pub fn ssTmInit(wl: *worker_layout.WorkerLayout) void {
    const lim = &wl.limits;
    const smgr = wl.manager.?;
    const tm = &smgr.tm;
    const root_pos = &wl.root_pos;

    const us: usize = sideToMove(root_pos);

    const input = timeman_port.TimemanInput{
        .time_ms = lim.time[us],
        .opp_time_ms = lim.time[us ^ 1],
        .inc_ms = lim.inc[us],
        .start_time = lim.start_time,
        .npmsec = optInt("nodestime"),
        .movetime_ms = lim.movetime,
        .move_overhead = optInt("Move Overhead"),
        .available_nodes = tm.available_nodes,
        .cyclic_budget = tm.cyclic_budget,
        .previous_movestogo = tm.previous_movestogo,
        .current_optimum_time = tm.optimum_time,
        .current_maximum_time = tm.maximum_time,
        .movestogo = lim.movestogo,
        .ply = gamePly(root_pos),
        .original_time_adjust = smgr.original_time_adjust,
        .ponder = @intFromBool(optInt("Ponder") != 0),
    };

    const out = timeman_port.init(input);

    tm.start_time = out.start_time;
    tm.optimum_time = out.optimum_time;
    tm.maximum_time = out.maximum_time;
    tm.available_nodes = out.available_nodes;
    tm.cyclic_budget = out.cyclic_budget;
    tm.previous_movestogo = out.previous_movestogo;
    tm.use_nodes_time = out.use_nodes_time;
    smgr.original_time_adjust = out.original_time_adjust;
    lim.time[us] = out.time_ms;
    lim.inc[us] = out.inc_ms;
    lim.npmsec = out.npmsec;
    lim.movetime = out.movetime_ms;

    const gen = &wl.tt.generation8;
    gen.* = tt.generationNext(gen.*);

    // Open the speedtest interval here, past time-management init and the TT generation
    // bump: everything upstream of this point is per-command setup (UCI parse, thread
    // wakeup, lazy net verification) that would otherwise be charged to the search.
    search_timing.markStart(time_source.now());
}

/// Compute the skill level as a float: from UCI_Elo (interpolated) when UCI_LimitStrength is set,
/// else the raw Skill Level option.
pub fn skillLevel() f64 {
    const limit_strength = optInt("UCI_LimitStrength") != 0;
    const uci_elo: i32 = if (limit_strength) optInt("UCI_Elo") else 0;
    if (uci_elo != 0) {
        const e = @as(f64, @floatFromInt(uci_elo - 1320)) / @as(f64, 3190 - 1320);
        const raw = (((37.2473 * e - 40.8525) * e + 22.2943) * e - 0.311438);
        return std.math.clamp(raw, 0.0, 19.0);
    }
    return @floatFromInt(optInt("Skill Level"));
}

/// Snapshot the iterative-deepening state (worker/pool member pointers + scalars) for
/// the search root loop. Read only the graph + the OptionsModel.
pub fn searchIdState(wl: *worker_layout.WorkerLayout, out: *ZfishIdState) void {
    const thread_idx = wl.thread_idx;
    const is_main = thread_idx == 0;
    const tp = wl.threads;

    out.root_pos = &wl.root_pos;
    out.root_moves = wl.root_moves.ptr;
    out.pv_idx = &wl.pv_idx;
    out.pv_last = &wl.pv_last;
    out.sel_depth = &wl.sel_depth;
    out.root_depth = &wl.root_depth;
    out.nodes = &wl.nodes;
    out.threads = tp;
    out.stop = &tp.stop;
    out.increase_depth = &tp.increase_depth;
    // Coerce mut->const without a cast: wl.last_iteration_pv and ZfishIdState's field
    // are the one canonical PVMoves.
    out.last_iter_pv = &wl.last_iteration_pv;
    out.root_moves_count = wl.root_moves.len;
    out.thread_idx = thread_idx;
    out.threads_size = tp.numThreads();
    out.multipv_option = @intCast(@max(optInt("MultiPV"), 0));
    out.limits_depth = wl.limits.depth;
    out.limits_mate = wl.limits.mate;
    out.use_time_management = @intFromBool(wl.limits.time[0] != 0 or wl.limits.time[1] != 0);
    out.is_main = @intFromBool(is_main);

    const sl = skillLevel();
    out.skill_level = sl;
    out.skill_enabled = @intFromBool(sl < 20.0);

    if (is_main) {
        const smgr = wl.manager.?;
        out.stop_on_ponderhit = &smgr.stop_on_ponderhit;
        out.ponder = &smgr.ponder;
        out.iter_value = &smgr.iter_value;
        out.previous_time_reduction = &smgr.previous_time_reduction;
        out.tm_optimum = smgr.tm.optimum_time;
        out.tm_maximum = smgr.tm.maximum_time;
        out.tm_start_time = smgr.tm.start_time;
        out.tm_use_nodes_time = smgr.tm.use_nodes_time;
        out.best_previous_score = smgr.best_previous_score;
        out.best_previous_average_score = smgr.best_previous_average_score;
    } else {
        // Leave time management null for a helper: it has no SearchManager and bails at
        // `if (!main_thread) continue;` before any of these is read.
        out.stop_on_ponderhit = null;
        out.ponder = null;
        out.iter_value = null;
        out.previous_time_reduction = null;
        out.tm_optimum = 0;
        out.tm_maximum = 0;
        out.tm_start_time = 0;
        out.tm_use_nodes_time = 0;
        out.best_previous_score = 0;
        out.best_previous_average_score = 0;
    }
}

/// Start / wait the sibling search threads.
pub fn ssThreadsStart(wl: *const worker_layout.WorkerLayout) void {
    thread_ops.startSiblings(wl.threads);
}
pub fn ssWaitFinished(wl: *const worker_layout.WorkerLayout) void {
    thread_ops.waitSiblings(wl.threads);
}

/// Return the worker of the vote-winning thread (Lazy-SMP best-thread selection via
/// the leaf thread_vote model).
pub fn ssGetBestThread(wl: *const worker_layout.WorkerLayout) ?*worker_layout.WorkerLayout {
    const pool = wl.threads;
    return thread_ops.bestThreadWorker(pool);
}

/// Advance the nodestime available-nodes (tm.advance_nodes_time).
pub fn ssNpmsecAdvance(wl: *const worker_layout.WorkerLayout) void {
    const avail = &wl.manager.?.tm.available_nodes;
    const us: usize = sideToMove(&wl.root_pos);
    const inc = wl.limits.inc[us];
    const nodes: i64 = @intCast(worker_layout.poolNodesSearched(wl.threads));
    avail.* = @max(@as(i64, 0), avail.* - (nodes - inc));
}

// ---- ID-loop root-move / skill / mate helpers ----------------------
// Operate purely over RootMove / ZfishIdState + the value bounds above; the depth loop
// (iterativeDeepening, which stays in search_driver because it calls the node
// recursion) uses them via search_driver aliases.

pub inline fn idIsLoss(v: i32) bool {
    return v <= -q_value_tb_win;
}
pub inline fn idIsMate(v: i32) bool {
    return v >= q_value_mate_in_max;
}
pub inline fn idIsMated(v: i32) bool {
    return v <= -q_value_mate_in_max;
}
/// Order RootMoves descending by (score, previousScore).
pub inline fn rootLess(a: *const RootMove, b: *const RootMove) bool {
    return if (a.score != b.score) a.score > b.score else a.previous_score > b.previous_score;
}
/// Order RootMoves descending by tablebase rank first, then by rootLess -- upstream's
/// MultiPV sort with the root in the tablebases (4c3a14e8d).
pub inline fn rootLessTb(a: *const RootMove, b: *const RootMove) bool {
    return if (a.tb_rank != b.tb_rank) a.tb_rank > b.tb_rank else rootLess(a, b);
}
/// Insertion-sort root_moves[lo, hi) stably by the RootMove
/// ordering (equal elements keep their relative order).
pub fn stableSortRoot(rm: [*]RootMove, lo: usize, hi: usize) void {
    stableSortRootBy(rootLess, rm, lo, hi);
}
/// Insertion-sort root_moves[lo, hi) stably by `less`.
pub fn stableSortRootBy(comptime less: fn (*const RootMove, *const RootMove) callconv(.@"inline") bool, rm: [*]RootMove, lo: usize, hi: usize) void {
    if (hi <= lo) return;
    var i: usize = lo + 1;
    while (i < hi) : (i += 1) {
        const key = rm[i];
        var j: usize = i;
        while (j > lo and less(&key, &rm[j - 1])) : (j -= 1) rm[j] = rm[j - 1];
        rm[j] = key;
    }
}
/// Rotate the first RootMove whose pv[0]==target to front (move-to-front).
pub fn moveToFront(rm: [*]RootMove, count: usize, target: u16) void {
    var fi: usize = 0;
    while (fi < count and rm[fi].pv.at(0) != target) : (fi += 1) {}
    if (fi >= count) return;
    const tmp = rm[fi];
    var z: usize = fi;
    while (z > 0) : (z -= 1) rm[z] = rm[z - 1];
    rm[0] = tmp;
}
pub inline fn idElapsed(id: *const ZfishIdState) i64 {
    if (id.tm_use_nodes_time == 0) return time_source.now() - id.tm_start_time;
    // Read the POOL's node count, not this worker's -- upstream Worker::elapsed() gates
    // nodestime on threads.nodes_searched() (search.cpp:1863), the same rule checkTime uses.
    const pool_nodes: u64 = if (id.threads) |tp| worker_layout.poolNodesSearched(tp) else id.nodes.*;
    return @intCast(pool_nodes);
}
pub inline fn fclamp(v: f64, lo: f64, hi: f64) f64 {
    return @max(lo, @min(v, hi));
}

/// Handicap strength (skill). Treat 0 as the none-move. Match misc.h's
/// xorshift* for the PRNG, seeded once from now() on first use (non-deterministic by design).
const skill_pawn_value: i32 = 208;
var skill_rng_state: u64 = 0;
fn skillRand64() u64 {
    if (skill_rng_state == 0) skill_rng_state = @bitCast(time_source.now());
    var s = skill_rng_state;
    s ^= s >> 12;
    s ^= s << 25;
    s ^= s >> 27;
    skill_rng_state = s;
    return s *% 2685821657736338717;
}
pub inline fn skillTimeToPick(level: f64, depth: i32) bool {
    return depth == 1 + @as(i32, @intFromFloat(level));
}
/// Pick the skill best move by a statistical rule over the (descending-sorted) rootMoves.
pub fn skillPickBest(id: *const ZfishIdState, multi_pv: usize) u16 {
    // Scan for the score range explicitly rather than assuming rootMoves[0] and
    // rootMoves[multiPV-1] bracket it. With tablebases at the root the moves are ordered
    // by tbRank, not by score, so the ends are not the extremes and the span can go
    // negative -- which drives `delta` negative and corrupts the push. Mirror upstream
    // search.cpp Skill::pick_best.
    var top_score = id.root_moves[0].score;
    var min_score = id.root_moves[0].score;
    {
        var k: usize = 1;
        while (k < multi_pv) : (k += 1) {
            top_score = @max(top_score, id.root_moves[k].score);
            min_score = @min(min_score, id.root_moves[k].score);
        }
    }
    const span = top_score - min_score;
    const delta: i32 = if (span < skill_pawn_value) span else skill_pawn_value;
    const weakness: f64 = 120.0 - 2.0 * id.skill_level;
    const modw: u32 = @intFromFloat(weakness);
    var max_score: i32 = -q_value_inf;
    var best: u16 = 0;
    for (0..multi_pv) |i| {
        const r: u32 = @truncate(skillRand64());
        const term1 = weakness * @as(f64, @floatFromInt(top_score - id.root_moves[i].score));
        const term2: i32 = delta * @as(i32, @intCast(r % modw));
        const push = @divTrunc(@as(i32, @intFromFloat(term1 + @as(f64, @floatFromInt(term2)))), 128);
        if (id.root_moves[i].score + push >= max_score) {
            max_score = id.root_moves[i].score + push;
            best = id.root_moves[i].pv.at(0);
        }
    }
    return best;
}
/// Swap rootMoves[0] with the RootMove whose pv[0]==move, and report whether anything moved:
/// a move already first, or one not in the list, leaves the order as it was. The promoted
/// line's bounds are then settled by `skillPickBounds`.
pub fn skillSwapBest(id: *const ZfishIdState, move: u16) bool {
    var i: usize = 0;
    while (i < id.root_moves_count and id.root_moves[i].pv.at(0) != move) : (i += 1) {}
    if (i >= id.root_moves_count or i == 0) return false;
    const best_score = id.root_moves[0].score;
    const tmp = id.root_moves[0];
    id.root_moves[0] = id.root_moves[i];
    id.root_moves[i] = tmp;
    skillPickBounds(&id.root_moves[0], best_score);
    return true;
}

/// Never show a skill pick's mated-in score as exact when it is too short. A losing pick
/// scored below the line it displaced was searched only far enough to lose to it, so it
/// is a lower bound (upstream c5452e1f8), and the bound replaces any upper bound the line
/// carried: two bounds trip output_pv's assert. A pick the aborted last iteration never
/// searched still reads -VALUE_INFINITE, which is_loss would also call a loss: it takes
/// its previous score and PV instead when that is a loss below the best, and stays as it
/// was otherwise (upstream ee8891730).
pub fn skillPickBounds(rm: *RootMove, best_score: i32) void {
    if (rm.score == -q_value_inf) {
        if (rm.previous_score != -q_value_inf and idIsLoss(rm.previous_score) and rm.previous_score < best_score) {
            rm.score = rm.previous_score;
            rm.uci_score = rm.previous_score;
            rm.pv.copyFrom(&rm.previous_pv);
            rm.inexact_lower = true;
            rm.inexact_upper = false;
        }
    } else if (idIsLoss(rm.score) and rm.score < best_score) {
        rm.inexact_lower = true;
        rm.inexact_upper = false;
    }
}

test "skillPickBounds: an unsearched pick takes its previous losing line as a lower bound" {
    const lost = -q_value_inf + 100;
    var rm = RootMove.init(0x0123);
    defer rm.deinit();
    rm.previous_score = lost;
    rm.previous_pv.pushBack(0x0123);
    rm.previous_pv.pushBack(0x0456);
    rm.inexact_upper = true;
    skillPickBounds(&rm, 0);
    try std.testing.expectEqual(lost, rm.score);
    try std.testing.expectEqual(lost, rm.uci_score);
    try std.testing.expectEqual(@as(u16, 0x0456), rm.pv.at(1));
    try std.testing.expect(rm.inexact_lower and !rm.inexact_upper);

    // An unsearched pick whose previous score is no loss stays as it was.
    var kept = RootMove.init(0x0123);
    defer kept.deinit();
    kept.previous_score = 50;
    kept.inexact_upper = true;
    skillPickBounds(&kept, 100);
    try std.testing.expectEqual(@as(i32, -q_value_inf), kept.score);
    try std.testing.expect(!kept.inexact_lower and kept.inexact_upper);

    // A searched losing pick below the best is a lower bound, and only that.
    var searched = RootMove.init(0x0123);
    defer searched.deinit();
    searched.score = lost;
    searched.inexact_upper = true;
    skillPickBounds(&searched, 0);
    try std.testing.expect(searched.inexact_lower and !searched.inexact_upper);
}
