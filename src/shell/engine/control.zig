// Control the engine runtime, split out of engine.zig: TT resize/clear plus the
// transposition-size / ponderhit / search-clear / hashfull entry points and
// their *Engine unwrappers. Operate on the ThreadPool / TranspositionTable /
// EngineObject graph through the tt/thread/option/tablebase ports; the leaf needs no
// engine.zig import, so the edge stays one-way (engine.zig re-exports these).

const std = @import("std");
const worker_layout = @import("worker_layout");
const engine_object = @import("engine_object");
const tt_port = @import("tt");
const thread_port = @import("thread");
const option_port = @import("option");
const tablebase = @import("tablebase");
const engine_nnue = @import("engine_nnue");

fn ttResize(tt_ptr: *worker_layout.TranspositionTable, mb: usize, threads: *worker_layout.ThreadPool) void {
    const tp = tt_ptr;
    tt_port.resizeState(&tp.table, &tp.cluster_count, &tp.generation8, mb, threads);
}
fn ttClear(tt_ptr: *worker_layout.TranspositionTable, threads: *worker_layout.ThreadPool) void {
    const tp = tt_ptr;
    tt_port.clearState(tp.table, tp.cluster_count, &tp.generation8, threads);
}

pub fn setTtSize(threads: *worker_layout.ThreadPool, tt: *worker_layout.TranspositionTable, mb: usize) void {
    thread_port.waitThread(threads, 0);
    ttResize(tt, mb, threads);
}

pub fn setTtSizeEngine(engine_ptr: *engine_object.EngineObject, mb: usize) void {
    setTtSize(engine_ptr.threadsPtr(), engine_ptr.ttPtr(), mb);
}

pub fn setPonderhit(threads: *worker_layout.ThreadPool, ponder: u8) void {
    if (threads.mainManager()) |m| m.setPonder(ponder != 0);
}

pub fn setPonderhitEngine(engine_ptr: *engine_object.EngineObject, ponder: u8) void {
    setPonderhit(engine_ptr.threadsPtr(), ponder);
}

/// (Re)initialize the tablebases and report the discovery, as upstream's
/// Tablebases::init does through TBTables.info() (tbprobe.cpp:1558): the info
/// string fires on EVERY init with a usable path -- setoption, ucinewgame and
/// Clear Hash alike -- and only the empty-path early return stays silent.
pub fn tbInit(path: []const u8) void {
    tablebase.init(path.ptr, path.len);
    if (path.len == 0) return;
    var buf: [96]u8 = undefined;
    const msg = std.mem.print(&buf, "Found {d} WDL and {d} DTZ tablebase files (up to {d}-man).", .{
        tablebase.foundWdl(), tablebase.foundDtz(), tablebase.discoveredMax(),
    }) catch return;
    engine_nnue.printInfoString(msg);
}

/// Forget the previous game. The tablebases re-initialize every time; the TT and the histories
/// are filled only when a search has written them since the last fill.
pub fn searchClearEngine(engine_ptr: *engine_object.EngineObject) void {
    const threads = engine_ptr.threadsPtr();
    // Wait on the MAIN thread, as upstream's Engine::search_clear does through
    // `threads.main_thread()->wait_for_search_finished()` (engine.cpp). The pool-level wait skips
    // thread 0 -- it is the "wait for the helpers" primitive -- and the main thread outlives them:
    // it stops the helpers, joins them, then emits the PV and bestmove. Clearing the TT while it
    // is still in that tail races its reads.
    finishSearchEngine(engine_ptr);

    // Borrow the model's own storage: setValue installs a new value before dispatching the
    // on-change callback, so a callback that lands here reads the installed one.
    tbInit(option_port.strByName("SyzygyPath"));

    if (!engine_ptr.dirty) return;
    ttClear(engine_ptr.ttPtr(), threads);
    thread_port.clear(threads);
    engine_ptr.dirty = false;
}

pub fn hashfullEngine(engine_ptr: *engine_object.EngineObject, max_age: i32) i32 {
    const tp = engine_ptr.ttPtr();
    const table = tp.table orelse return 0;
    return tt_port.hashfull(@ptrCast(@alignCast(table)), tp.cluster_count, tp.generation8, max_age);
}

pub fn stop(threads: *worker_layout.ThreadPool) void {
    threads.setStop(true);
}

pub fn stopEngine(engine_ptr: *engine_object.EngineObject) void {
    stop(engine_ptr.threadsPtr());
}

pub fn waitForSearchFinishedEngine(engine_ptr: *engine_object.EngineObject) void {
    thread_port.waitThread(engine_ptr.threadsPtr(), 0);
}

/// Wait for the running search, and first stop one that has no limit of its own. The caller is
/// on the thread that reads `stop`, so nothing else could end that search. A bounded search
/// runs to its end: a script that pipes `go depth 20` and then `ucinewgame` or another `go`
/// expects the depth it asked for.
pub fn finishSearchEngine(engine_ptr: *engine_object.EngineObject) void {
    const pondering = if (engine_ptr.threadsPtr().mainManager()) |m| m.pondering() else false;
    if (!engine_ptr.search_is_bounded or pondering) stopEngine(engine_ptr);
    waitForSearchFinishedEngine(engine_ptr);
}

test {
    @import("std").testing.refAllDecls(@This());
}
