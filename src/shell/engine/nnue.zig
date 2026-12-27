// Manage the engine NNUE network lifecycle.
//
// Provide the network verify / load / export operations, split out of engine.zig. Funnel
// goEngine, perftEngine, and the eval trace through the shared NNUE-load path
// (verifyNetwork), so extracting them into a leaf breaks that cross-cluster coupling --
// the trace cluster can then move out without reaching back into the engine core.
// Depend only on the network / option / uci_output modules + engine_object (for the
// engine-handle adapter, duplicated here); no import of engine, so no cycle. engine.zig
// re-exports the three (exportNetEngine is external port surface) and aliases
// printInfoString for its option-apply code.

const std = @import("std");
const c = @import("libc");
const option_port = @import("option");
const network_port = @import("network");
const uci_output = @import("uci_output");
const engine_object = @import("engine_object");
const thread_port = @import("thread");
const numa = @import("numa");

pub fn printInfoString(str: []const u8) void {
    var it = std.mem.splitScalar(u8, str, '\n');
    while (it.next()) |line| {
        var all_ws = true;
        for (line) |ch| {
            if (ch != ' ' and ch != '\t' and ch != '\r' and ch != '\n') {
                all_ws = false;
                break;
            }
        }
        if (all_ws) continue;
        var buf: [1024]u8 = undefined;
        const out = std.mem.print(&buf, "info string {s}", .{line}) catch continue;
        uci_output.printLine(out);
    }
}

/// Treat the external net as a RUNTIME input, not a build-time one: network.zig's
/// embedded net is an unconditional 1-byte stub, so the real net must come from disk.
/// `network.load` resolves EvalFile against the cwd and the binary directory, and
/// reports nothing when every candidate misses. The first pool then has no weights to hand
/// its workers. Report it here instead, at the site that requires the net: name the file
/// sought and every directory searched, and exit non-zero.
///
/// Write to stderr, not through uci_output: this is a fatal startup diagnostic, so
/// it must not be swallowed by `Quiet` (a bench/parity run is quiet) nor depend on
/// the output_sink hook being registered.
pub fn requireNetworkLoaded(engine_ptr: *engine_object.EngineObject) void {
    if (network_port.loaded() != null) return;

    const named = option_port.strByName("EvalFile");
    const evalfile: []const u8 = if (named.len != 0) named else network_port.default_eval_file_name;

    const bdir: []const u8 = engine_ptr.binary_directory orelse "";
    // Same cwd accessor misc.zig uses (its Io vtable wraps POSIX getcwd /
    // NT RtlGetCurrentDirectory); single-threaded blocking handle, no signal handlers.
    var threaded = std.Io.Threaded.init_single_threaded;
    var cwd_buf: [40000]u8 = undefined;
    const cwd: []const u8 = if (std.process.currentPath(threaded.io(), &cwd_buf)) |n|
        cwd_buf[0..n]
    else |_|
        "<unknown>";

    std.debug.print(
        \\ERROR: The network file {s} was not found.
        \\ERROR: Searched the current directory ({s}) and the binary directory ({s}).
        \\ERROR: The NNUE net is a required runtime input and is not embedded in this build.
        \\ERROR: Set the UCI option EvalFile to the full path of the network file, or run
        \\ERROR: the engine from a directory containing it.
        \\ERROR: The default net can be downloaded from: https://tests.stockfishchess.org/api/nn/{s}
        \\ERROR: The engine will be terminated now.
        \\
    , .{ evalfile, cwd, bdir, network_port.default_eval_file_name });
    c.exit(1);
}

/// Report where each node's copy of the net is, the lines upstream prints after the net
/// summary in `Engine::verify_network` (engine.cpp). A node no thread is bound to has none.
///
/// Upstream says `Shared memory.` where it maps the weights through shm. zfish has no mapping
/// shared between processes, so its copies are `Local memory.`: the count and the shape of the
/// lines are upstream's, the word is this engine's own.
fn printNetworkReplicaStatus(numa_context: *const numa.NumaReplicationContext) void {
    var buf: [64]u8 = undefined;
    for (0..numa.configNodeCount(numa_context)) |node| {
        const status = if (network_port.isOnNode(node)) "Local memory." else "No allocation.";
        printInfoString(std.mem.print(&buf, "Network replica {d}: {s}", .{ node + 1, status }) catch unreachable);
    }
}

pub fn verifyNetwork(engine_ptr: *engine_object.EngineObject) void {
    const evalfile = option_port.strByName("EvalFile");

    const result = network_port.verify(evalfile);
    if (result.message) |message| {
        defer std.heap.c_allocator.free(message);
        // Follow onVerifyNetwork: interactive -> print as "info string ..."; quiet -> no-op.
        if (!uci_output.isQuiet()) {
            printInfoString(message);
            printNetworkReplicaStatus(engine_ptr.numaContextPtr());
        }
    }

    if (result.should_exit != 0) {
        c.exit(1);
    }
}

/// Load a network from the given EvalFile path directly through the network module
/// the engine owns the network pointer + binary directory, so no C-ABI round
/// trip to main is needed. Mirror the startup load in engine_object.constructMembers.
pub fn loadNetworkEngine(engine_ptr: *engine_object.EngineObject, evalfile_path: []const u8) void {
    const e = engine_ptr;
    network_port.load(e.binary_directory orelse "", evalfile_path);
    // A different net invalidates every history table and the main thread's carried-over
    // scores, so drop them with the pool clear upstream performs here (engine.cpp:313-314).
    // `clear` returns immediately on an empty pool, which is what the startup load finds.
    const threads = e.threadsPtr();
    thread_port.clear(threads);
}

/// Answer `export_net` with upstream's line for a build that embeds no net, as a plain line
/// (upstream does not prefix it with `info string`).
pub fn exportNetEngine(filename_opt: ?[]const u8) void {
    uci_output.printLine(network_port.exportEmbedded(filename_opt));
}

test {
    @import("std").testing.refAllDecls(@This());
}
