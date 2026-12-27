//! Hold the thread pool to the topology it announces.
//!
//! The runner has one NUMA node, so nothing else here builds a pool over more: every golden
//! and every other gate runs unbound. This one names the nodes itself, one CPU each, and reads
//! where each thread may run from the kernel rather than from the engine's own report.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const run = @import("run.zig");
const session = @import("session.zig");

const fail = run.fail;
const Interactive = session.Interactive;

const max_nodes = 4;

/// numa: for one node to `max_nodes`, put one thread on each and a second on the first, search,
/// and require a copy of the net on each node, and each node's CPU to hold exactly the threads
/// the report gives it. A pool that
/// indexes one node's history bank with another's thread count dies in the build instead.
pub fn runNuma(gpa: std.mem.Allocator, io: Io, bin: []const u8) noreturn {
    const cpus = std.Thread.getCpuCount() catch 1;
    const most = @min(cpus, max_nodes);
    var buf: [256]u8 = undefined;
    for (1..most + 1) |nodes| {
        var s: Interactive = undefined;
        s.init(io, gpa, bin) catch fail("numa: spawn failed", .{});
        s.send("setoption name NumaPolicy value 0");
        for (1..nodes) |cpu| s.send(std.mem.print(&buf, ":{d}", .{cpu}) catch unreachable);
        s.send(std.mem.print(&buf, "\nsetoption name Threads value {d}\nisready\n", .{nodes + 1}) catch unreachable);
        if (!s.fillUntil("readyok")) fail("numa: the engine died building a pool over {d} nodes", .{nodes});

        const want = std.mem.print(&buf, "info string Using {d} threads with NUMA node thread binding: 2/1", .{nodes + 1}) catch unreachable;
        if (std.mem.find(u8, s.buffered(), want) == null) fail("numa: no '{s}' in: {s}", .{ want, s.buffered() });

        s.send("position startpos\ngo depth 8\n");
        if (!s.fillUntil("\nbestmove ")) fail("numa: no bestmove from a pool over {d} nodes", .{nodes});
        const copies = std.mem.count(u8, s.buffered(), ": Local memory.");
        if (copies != nodes) fail("numa: {d} copies of the net for a pool over {d} nodes", .{ copies, nodes });
        if (builtin.target.os.tag == .linux) {
            const held = threadsPerCpu(gpa, io, s.child.id.?) catch |err| fail("numa: cannot read the engine's threads: {s}", .{@errorName(err)});
            for (held, 0..) |count, cpu| {
                const expected: usize = if (cpu >= nodes) 0 else if (cpu == 0) 2 else 1;
                if (count != expected) fail("numa: {d} threads confined to CPU {d} of a pool over {d} nodes, expected {d}", .{ count, cpu, nodes, expected });
            }
        }
        if (!s.finish()) fail("numa: unclean exit after a pool over {d} nodes", .{nodes});
    }
    std.debug.print("numa: OK (pools over 1 to {d} nodes search, a net on each, {s})\n", .{ most, if (builtin.target.os.tag == .linux) "each thread confined to its node" else "affinity not readable here" });
    std.process.exit(0);
}

/// Count the threads of process `pid` that may run on one CPU alone, by that CPU.
fn threadsPerCpu(gpa: std.mem.Allocator, io: Io, pid: std.process.Child.Id) ![max_nodes]usize {
    var path: [64]u8 = undefined;
    var dir = try Io.Dir.cwd().openDir(io, try std.mem.print(&path, "/proc/{d}/task", .{pid}), .{ .iterate = true });
    defer dir.close(io);

    var held: [max_nodes]usize = @splat(0);
    var tasks = dir.iterate();
    while (try tasks.next(io)) |task| {
        // procfs gives every file a size of zero, which readFileAlloc takes at its word.
        const file = try dir.openFile(io, try std.mem.print(&path, "{s}/status", .{task.name}), .{});
        defer file.close(io);
        var chunk: [1024]u8 = undefined;
        var reader = file.readerStreaming(io, &chunk);
        const status = try reader.interface.allocRemaining(gpa, .unlimited);
        defer gpa.free(status);
        const key = "Cpus_allowed_list:";
        const at = std.mem.find(u8, status, key) orelse return error.NoAffinityLine;
        const line = std.mem.sliceTo(status[at + key.len ..], '\n');
        // A range or a list is a thread left free, the one that reads UCI among them.
        const cpu = std.fmt.parseInt(usize, std.mem.trim(u8, line, " \t"), 10) catch continue;
        if (cpu < held.len) held[cpu] += 1;
    }
    return held;
}
