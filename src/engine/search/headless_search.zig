//! Run a headless single-worker shallow search.
//!
//! In production the platform ThreadPool constructs each Worker and `startThinking`
//! populates its root state before the engine-zone `search_driver.iterativeDeepening`
//! runs. That left the engine with no way to run one depth-capped search on one position
//! without the platform thread orchestrator -- the "search one position at depth N"
//! entry this module supplies. Stay pure engine-zone: build a single Worker plus a
//! one-thread ThreadPool, a SearchManager, a small TT, and a SharedHistories, then drive
//! `iterativeDeepening` directly. Every DI seam (option/output/time/tb) self-defaults
//! headless, so nothing needs installing; set the one seam, a deterministic option
//! source (Skill off, MultiPV 1) so a bounded search is reproducible.
//!
//! Run one search at a time (single-threaded): the heavy blocks are process-static and reused
//! across calls. Load the net (`network.load`) before calling.

const std = @import("std");
const worker_layout = @import("worker_layout");
const worker_construct = @import("worker_construct");
const search_driver = @import("search_driver");
const root_move_build = @import("root_move_build");
const network = @import("network");
const movegen = @import("movegen");
const position = @import("position");
const option_source = @import("option_source");
const nnue_acc = @import("nnue_accumulator");
const page_alloc = @import("page_alloc");
const tt_types = @import("tt_types");

const WorkerLayout = worker_layout.WorkerLayout;

pub const Result = struct {
    best_move: u16,
    score: i32,
    nodes: u64,
};

/// Hold the process-static search context (one search at a time). The ~4.5 MB Worker block is a
/// BSS static; the small scaffolding structs sit beside it. All are referenced by the
/// Worker via pointers, so they must outlive the search -- statics guarantee that.
var g_worker: [worker_layout.worker_size]u8 align(worker_layout.worker_align) = undefined;
var g_pool: worker_layout.ThreadPool = .{};
var g_thread: worker_layout.Thread = undefined;
var g_thread_addr: [1]*worker_layout.Thread = undefined;
var g_manager: worker_layout.SearchManager = .{};
var g_tt: worker_layout.TranspositionTable = .{};
var g_shared: search_driver.SharedHistories = undefined;
var g_ready = false;

/// Provide a deterministic option source: Skill Level 20 turns skill mode OFF
/// (skill_enabled = level < 20), MultiPV 1 keeps a single principal variation. Every
/// other option reads 0, which is the correct headless default for a depth-only search.
fn deterministicIntByName(name: []const u8) i32 {
    if (std.mem.eql(u8, name, "Skill Level")) return 20;
    if (std.mem.eql(u8, name, "MultiPV")) return 1;
    return 0;
}

/// Build the process-static context once. Return false when the net is not loaded or a
/// TT / shared-histories allocation fails; the caller then treats the search as skipped.
fn ensureReady() bool {
    if (g_ready) return true;
    if (network.ftPtr() == null) return false;

    g_shared = search_driver.constructSharedHistories(1) catch return false;

    // Allocate the TT clusters directly through the page_alloc default (64-aligned, no
    // libc / huge pages) and zero them here: page_alloc hands the block out
    // uninitialized, and an unzeroed TT is a garbage probe table. Bypass tt.resizeState
    // because it clears in parallel over a *ThreadPool; the store path only requires a
    // non-null table with cluster_count > 0.
    const tt_clusters: usize = 1 << 15; // ~1 MB of clusters; any positive count is valid
    const tt_bytes = tt_clusters * @sizeOf(tt_types.TtCluster);
    const raw = page_alloc.alloc(tt_bytes) orelse return false;
    @memset(@as([*]u8, @ptrCast(raw))[0..tt_bytes], 0);
    g_tt.table = @ptrCast(@alignCast(raw));
    g_tt.cluster_count = tt_clusters;
    g_tt.generation8 = 0;

    // Build a one-thread pool whose sole Thread points at the Worker block.
    g_thread = .{ .idle_region = 0, .worker = WorkerLayout.fromPtr(&g_worker) };
    g_thread_addr[0] = &g_thread;
    g_pool.threads = g_thread_addr[0..];

    // Construct the Worker: zero the block, wire the reference members, clear the
    // histories / reductions / refresh cache from the loaded net.
    worker_construct.constructFull(&g_worker, .{
        .shared_history = &g_shared,
        .threads = &g_pool,
        .tt = &g_tt,
        .manager = &g_manager,
        .thread_idx = 0, // 0 => main thread => the depth cap applies
        .numa_thread_idx = 0,
        .numa_total = 1,
        .numa_access_token = 0,
    });

    option_source.intByName = &deterministicIntByName;
    g_ready = true;
    return true;
}

fn makeLimits(depth: i32) worker_layout.LimitsType {
    return .{
        .searchmoves = &.{},
        .time = .{ 0, 0 }, // {0,0} => use_time_management = 0 => no clock, depth cap governs
        .inc = .{ 0, 0 },
        .npmsec = 0,
        .movetime = 0,
        .start_time = 0,
        .movestogo = 0,
        .depth = depth,
        .mate = 0,
        .perft = 0,
        .infinite = 0,
        .nodes = 0,
        .ponder_mode = 0,
    };
}

fn resetManager() void {
    g_manager.resetBestPreviousScore();
    g_manager.resetBestPreviousAverageScore();
    g_manager.resetCallsCount();
    g_manager.resetPreviousTimeReduction();
    g_manager.resetOriginalTimeAdjust();
    g_manager.clearTimeman();
    g_manager.setPonder(false);
    g_manager.setStopOnPonderhit(false);
}

/// Search one position (given as a FEN) to a fixed depth, headless and single-threaded.
/// Return null when the net is not loaded, the FEN is illegal, or the root has no legal
/// move (mate/stalemate). Otherwise return the best root move, its score, and the node
/// count. Not reentrant (process-static Worker); one search at a time.
pub fn searchFen(fen: []const u8, chess960: u8, depth: i32) ?Result {
    if (!ensureReady()) return null;
    const wl = WorkerLayout.fromPtr(&g_worker);

    // Set the root position into the Worker's own root Position / StateInfo.
    if (position.setPosition(
        &wl.root_pos,
        fen.ptr,
        fen.len,
        chess960,
        &wl.root_state,
        worker_layout.position_size,
        worker_layout.state_info_size,
    )) |msg| {
        std.heap.c_allocator.free(msg);
        return null; // illegal FEN
    }
    return searchCore(wl, fen, chess960, depth);
}

/// Search a live Position to a fixed depth, headless and single-threaded. Copy the position
/// into the Worker's own root slot as a fresh root (its StateInfo copied, the
/// `previous` chain cut -- the same shape a FEN-parsed root has, so repetition detection
/// starts clean). Return null on not-ready / no legal move. Not reentrant.
pub fn searchPosition(pos: *const position.Position, chess960: u8, depth: i32) ?Result {
    if (!ensureReady()) return null;
    const wl = WorkerLayout.fromPtr(&g_worker);
    wl.root_pos = pos.*;
    wl.root_state = pos.st.*;
    // Make a fresh root: no known pre-root history, exactly like a FEN-parsed root. Cut the
    // `previous` chain and zero rep_window / repetition -- otherwise the search's
    // repetition walk (rep_window states back through `previous`) would run
    // off the truncated chain into the null root->previous and crash.
    wl.root_state.previous = null;
    wl.root_state.rep_window = 0;
    wl.root_state.repetition = 0;
    wl.root_pos.st = &wl.root_state; // repoint at the Worker's own StateInfo
    // Pass no FEN; buildRootMoves only reads root_fen on the TB-ranking path, which is
    // off headless (tb_source defaults to no tablebases), so "" is safe.
    return searchCore(wl, "", chess960, depth);
}

fn searchCore(wl: *WorkerLayout, root_fen: []const u8, chess960: u8, depth: i32) ?Result {
    // Build the root moves from the legal moves at the root (no `go searchmoves` filter).
    var legal: [256]u16 = undefined;
    const n = movegen.generateLegal(&wl.root_pos, &legal);
    if (n == 0) return null; // mate / stalemate -- nothing to search

    const built = root_move_build.buildRootMoves(
        std.heap.c_allocator,
        &wl.root_pos,
        root_fen,
        chess960,
        legal[0..n],
    ) catch return null;
    defer root_move_build.rootMovesDestroy(built.root_moves);
    wl.root_moves = built.root_moves;

    // Reset the Worker per search, mirroring applyRootSetup + startThinking.
    const worker = worker_layout.Worker{ .base = wl };
    worker.resetRootSetupState();
    worker.setTbConfig(built.tb_config);
    wl.limits = makeLimits(depth);
    wl.thread_idx = 0;
    g_pool.stop = 0;
    g_pool.increase_depth = 1;
    resetManager();

    // ssPrologue: reset the accumulator stack + clear the last-iteration PV.
    nnue_acc.stackReset(@ptrCast(&wl.accumulator_stack));
    wl.last_iteration_pv.length = 0;

    // Drive iterative deepening directly. thread_idx 0 makes it the main thread, so the
    // depth cap in the ID loop stops it; bypass the ThreadPool glue in
    // workerStartSearching (sibling start/wait, best-thread vote, bestmove emit).
    _ = search_driver.iterativeDeepening(wl);

    // Read the root moves, now sorted best-first after the search.
    const best = &wl.root_moves[0];
    return .{
        .best_move = best.pv.at(0),
        .score = best.score,
        .nodes = wl.nodes,
    };
}

test "headless search: startpos to a shallow depth yields a legal move + finite score" {
    position.initRuntime();
    // Load the net from the repo (cwd is the build root; "resources/" is where build.zig
    // fetches it -- net_cmd.setCwd(b.path("resources"))).
    // Skip cleanly if the weights are unavailable in this environment.
    if (network.ftPtr() == null) {
        const dir = "resources/";
        network.load(dir, "");
    }
    if (network.ftPtr() == null) return error.SkipZigTest; // net unavailable -> skip cleanly

    const start_fen = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1";
    const r = searchFen(start_fen, 0, 6) orelse return error.SearchReturnedNull;

    // Require the best move to be one of the 20 legal opening moves, and the score finite.
    var legal: [256]u16 = undefined;
    var p: position.Position align(64) = undefined;
    var st: position.StateInfo align(16) = undefined;
    _ = position.setPosition(&p, start_fen, start_fen.len, 0, &st, worker_layout.position_size, worker_layout.state_info_size);
    const n = movegen.generateLegal(&p, &legal);
    var found = false;
    for (legal[0..n]) |m| {
        if (m == r.best_move) found = true;
    }
    try std.testing.expect(found);
    try std.testing.expect(r.score > -32000 and r.score < 32000);
    try std.testing.expect(r.nodes > 0);

    // Require searchPosition on the same live board to agree that the move is legal + score finite.
    const r2 = searchPosition(&p, 0, 4) orelse return error.SearchReturnedNull;
    var found2 = false;
    for (legal[0..n]) |m| {
        if (m == r2.best_move) found2 = true;
    }
    try std.testing.expect(found2);
    try std.testing.expect(r2.score > -32000 and r2.score < 32000);
    try std.testing.expect(r2.nodes > 0);
}

// Stress searchPosition deterministically over diverse reached boards -- the same class
// the fuzz target explores, but in the always-run `zig build test` gate (RF+RS), so a
// setup regression that only bites non-startpos positions (e.g. the repetition-walk crash
// this originally caught: a fresh root must zero rep_window or the walk runs off the
// truncated `previous` chain) fails CI without needing `--fuzz`.
test "headless search: searchPosition over many random legal lines stays crash-free" {
    position.initRuntime();
    if (network.ftPtr() == null) {
        const dir = "resources/";
        network.load(dir, "");
    }
    if (network.ftPtr() == null) return error.SkipZigTest;

    const start_fen = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1";
    var prng: std.Random.DefaultPrng = .init(0xC0FFEE);
    const rand = prng.random();
    for (0..500) |_| {
        var p: position.Position align(64) = undefined;
        var st: position.StateInfo align(16) = undefined;
        _ = position.setPosition(&p, start_fen, start_fen.len, 0, &st, worker_layout.position_size, worker_layout.state_info_size);
        var chain: [24]position.StateInfo align(16) = undefined;
        const line_len = rand.intRangeAtMost(usize, 0, 24);
        for (0..line_len) |ply| {
            var moves: [256]u16 = undefined;
            const cnt = movegen.generateLegal(&p, &moves);
            if (cnt == 0) break;
            const pick = moves[rand.uintLessThan(usize, cnt)];
            position.doMoveState(&p, pick, &chain[ply]);
        }
        const depth: i32 = @intCast(rand.intRangeAtMost(usize, 1, 4));
        _ = searchPosition(&p, 0, depth);
    }
}

// Assert each accumulator update route RUNS, not only that the routes agree.
//
// The accumulator has five ways to bring the top slot up to date -- the shared
// both-perspectives walk, a per-side forward walk, a refresh from the board, the
// backward fill below a refreshed top, and the hybrid step at a refresh point -- and they
// all produce the same numbers. That is precisely what makes a dead one invisible: a
// route that stops running is answered correctly by the route that replaces it, so no
// value moves, the tree is identical, and the node count does not budge. bench, every
// UCI golden, arch-determinism and the upstream node differential are all VALUE gates;
// none of them can see a whole branch go unreachable.
//
// A real search is what exercises all of them: the shared walk is the common case, the
// per-side forward walk covers a lagging perspective, and the refresh, its backward fill
// and the hybrid step happen when a king move invalidates a bucket. So drive one deep
// enough to contain king moves and assert every counter moved. The counters exist only under `builtin.is_test` -- the shipped binary
// carries no increment in the engine's hottest function.
test "headless search: every accumulator update route is exercised" {
    position.initRuntime();
    if (network.ftPtr() == null) {
        const dir = "resources/";
        network.load(dir, "");
    }
    if (network.ftPtr() == null) return error.SkipZigTest;

    nnue_acc.resetPathCounts();

    // A middlegame position with both kings free to move, so the hybrid step is reached
    // rather than merely possible. Depth 8 puts king moves well inside the tree.
    const fen = "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 10";
    const r = searchFen(fen, 0, 8) orelse return error.SearchReturnedNull;
    try std.testing.expect(r.nodes > 0);

    // A fourteen-piece pawn ending: below MIN_PC_COUNT_HYBRID every king move refreshes,
    // and one whose slot sits below the top is what the backward fill exists for. Since the
    // hybrid step took the refresh points below the top (upstream d1579d706), the
    // middlegame search alone no longer reaches it.
    const ending = "8/5k2/3p4/1p1Pp2p/pP2Pp1P/P4P1K/8/8 b - - 0 50";
    const e = searchFen(ending, 0, 8) orelse return error.SearchReturnedNull;
    try std.testing.expect(e.nodes > 0);

    const counts = nnue_acc.path_counts.*;
    try std.testing.expect(counts.forward > 0);
    try std.testing.expect(counts.refresh > 0);
    try std.testing.expect(counts.backward > 0);
    try std.testing.expect(counts.hybrid > 0);
    try std.testing.expect(counts.shared > 0);
}

// Assert the K32H3 block survives every update route. A ply that changes a perspective's
// block moves its whole accumulation onto another block's rows, so the stack either
// refreshes or takes the hybrid step, which reads the old entry under the old block and
// the new one under the new. Each case evaluates the ply through the stack, whatever route
// the update picks, and requires the score a from-scratch rebuild of the same board gives.
// The bench does not reach every shape: no bench position has a king change its block by a
// capture with fifteen pieces left.
var walk_stack_buf: [worker_layout.accumulator_stack_size]u8 align(64) = undefined;
var walk_cache_buf: [worker_layout.accumulator_caches_size]u8 align(64) = undefined;
var fresh_stack_buf: [worker_layout.accumulator_stack_size]u8 align(64) = undefined;
var fresh_cache_buf: [worker_layout.accumulator_caches_size]u8 align(64) = undefined;

fn rebuiltEval(pos: *const position.Position, biases: [*]const i16) i32 {
    const stack: *nnue_acc.AccumulatorStack = @ptrCast(&fresh_stack_buf);
    const cache: *nnue_acc.RefreshCache = @ptrCast(&fresh_cache_buf);
    nnue_acc.stackReset(stack);
    nnue_acc.clearRefreshCache(cache, biases);
    return network.evaluate(pos, stack, cache);
}

test "headless search: a K32H3 block change evaluates incrementally as it does rebuilt" {
    position.initRuntime();
    if (network.ftPtr() == null) {
        const dir = "resources/";
        network.load(dir, "");
    }
    const ft = network.ftPtr() orelse return error.SkipZigTest;
    const biases: [*]const i16 = @ptrCast(@alignCast(ft));

    const promotion: u16 = 1 << 14;
    const to_queen: u16 = (5 - 2) << 12;
    const cases = [_]struct { fen: []const u8, from: u8, to: u8, flags: u16 }{
        // Kxf2: the king takes the queen and stays on its half -- the hybrid step's shape,
        // block 2 -> 1 for white.
        .{ .fen = "rnb1kbnr/pppp1ppp/8/4p3/8/8/PPPPPqPP/RNBQKBNR w KQkq - 0 3", .from = 4, .to = 13, .flags = 0 },
        // exd5: a pawn takes the queen, block 2 -> 1 for white.
        .{ .fen = "rnb1kbnr/ppp1pppp/8/3q4/4P3/8/PPPP1PPP/RNBQKBNR w KQkq - 0 3", .from = 28, .to = 35, .flags = 0 },
        // h8=Q: the first queen of its side arrives by promotion, block 1 -> 2 for black.
        .{ .fen = "rnbqkbn1/pppppppP/8/8/8/8/PPPPPPP1/RNB1KBNR w KQq - 0 5", .from = 55, .to = 63, .flags = promotion | to_queen },
        // bxc3: a pawn takes the last rook on the board, block 1 -> 0 for both sides, with
        // no king move and no queen anywhere.
        .{ .fen = "4k3/pppppppp/8/8/8/2r5/PP1PPPPP/4K3 w - - 0 1", .from = 9, .to = 18, .flags = 0 },
        // Kxf2: the king takes the last rook and stays on its half with fifteen pieces left
        // -- the hybrid step's shape again, block 1 -> 0 for white.
        .{ .fen = "4k3/pppppppp/8/8/8/8/PPPPPr2/4K3 w - - 0 1", .from = 4, .to = 13, .flags = 0 },
    };
    const stack: *nnue_acc.AccumulatorStack = @ptrCast(&walk_stack_buf);
    const cache: *nnue_acc.RefreshCache = @ptrCast(&walk_cache_buf);
    for (cases) |c| {
        var p: position.Position align(64) = undefined;
        var st: position.StateInfo align(16) = undefined;
        var next: position.StateInfo align(16) = undefined;
        _ = position.setPosition(&p, c.fen.ptr, c.fen.len, 0, &st, worker_layout.position_size, worker_layout.state_info_size);

        nnue_acc.stackReset(stack);
        nnue_acc.clearRefreshCache(cache, biases);
        _ = network.evaluate(&p, stack, cache); // compute the root slot for both sides

        const wanted: u16 = c.flags | (@as(u16, c.from) << 6) | c.to;
        var legal: [256]u16 = undefined;
        const n = movegen.generateLegal(&p, &legal);
        try std.testing.expect(std.mem.findScalar(u16, legal[0..n], wanted) != null);

        const out = nnue_acc.stackPush(stack, &p);
        position.doMove(&p, wanted, &next, @intFromBool(position.givesCheck(&p, wanted)), out.dirty_piece, out.dirty_threats, null);
        try std.testing.expectEqual(rebuiltEval(&p, biases), network.evaluate(&p, stack, cache));
    }
}

// Assert each reach the hybrid step gained in upstream d1579d706 is TAKEN, and agrees with a
// rebuild. Every line evaluates its root, then plays its moves with no evaluation between
// them, so the refresh point the hybrid step starts from sits wherever the line puts it:
// a castling at the top, a king move below the top, and a king move over two uncomputed
// slots, which the step first walks forward under the old king square.
test "headless search: the hybrid step takes castling, a lower refresh point and an uncomputed parent" {
    position.initRuntime();
    if (network.ftPtr() == null) {
        const dir = "resources/";
        network.load(dir, "");
    }
    const ft = network.ftPtr() orelse return error.SkipZigTest;
    const biases: [*]const i16 = @ptrCast(@alignCast(ft));

    const castling: u16 = 3 << 14;
    const fen = "r3k2r/pppqbppp/2np1n2/4p3/4P3/2NP1N2/PPPQBPPP/R3K2R w KQkq - 0 8";
    const Move = struct { from: u8, to: u8, flags: u16 = 0 };
    const lines = [_][]const Move{
        // O-O: the king e1 -> g1 keeps its half, and the rook moves with it.
        &.{.{ .from = 4, .to = 7, .flags = castling }},
        // Kf1, then ...a6: the king move is a refresh point one slot below the top.
        &.{ .{ .from = 4, .to = 5 }, .{ .from = 48, .to = 40 } },
        // a3, ...a6, Kf1: the king move sits on two slots nobody computed.
        &.{ .{ .from = 8, .to = 16 }, .{ .from = 48, .to = 40 }, .{ .from = 4, .to = 5 } },
    };
    const stack: *nnue_acc.AccumulatorStack = @ptrCast(&walk_stack_buf);
    const cache: *nnue_acc.RefreshCache = @ptrCast(&walk_cache_buf);
    for (lines) |line| {
        var p: position.Position align(64) = undefined;
        var states: [4]position.StateInfo align(16) = undefined;
        _ = position.setPosition(&p, fen.ptr, fen.len, 0, &states[0], worker_layout.position_size, worker_layout.state_info_size);

        nnue_acc.stackReset(stack);
        nnue_acc.clearRefreshCache(cache, biases);
        _ = network.evaluate(&p, stack, cache); // compute the root slot for both sides

        for (line, 1..) |m, ply| {
            const wanted: u16 = m.flags | (@as(u16, m.from) << 6) | m.to;
            var legal: [256]u16 = undefined;
            const n = movegen.generateLegal(&p, &legal);
            try std.testing.expect(std.mem.findScalar(u16, legal[0..n], wanted) != null);
            const out = nnue_acc.stackPush(stack, &p);
            position.doMove(&p, wanted, &states[ply], @intFromBool(position.givesCheck(&p, wanted)), out.dirty_piece, out.dirty_threats, null);
        }

        const hybrid_before = nnue_acc.path_counts.hybrid;
        try std.testing.expectEqual(rebuiltEval(&p, biases), network.evaluate(&p, stack, cache));
        try std.testing.expect(nnue_acc.path_counts.hybrid > hybrid_before);
    }
}
