// Read the host's own topology: which CPUs exist, which this process may use, and how they
// group into nodes.
//
// A node here is upstream's: the system's NUMA nodes, cut further into bundles of L3 domains,
// because a history shared across two L3s costs what one shared across two sockets does. macOS
// describes neither, so it gets one node.

const std = @import("std");
const builtin = @import("builtin");

const affinity = @import("affinity.zig");
const CpuMask = affinity.CpuMask;
const Indices = @import("policy.zig").Indices;
const NumaConfig = @import("config.zig").NumaConfig;

const Error = error{OutOfMemory};

/// Say whether a CPU outside the process's own mask counts.
pub const Affinity = enum { respect, ignore };

/// Bound the CPUs that L3 domains are merged up to, upstream's BundledL3Policy{32}.
const max_bundle = 32;

/// Build the topology the engine runs on. One that ignores the process affinity contradicts
/// the scheduler's, so it is custom and its threads are always bound.
pub fn topology(allocator: std.mem.Allocator, respect: Affinity) Error!NumaConfig {
    var cfg = try systemNodes(allocator, respect);
    errdefer cfg.deinit();
    if (builtin.target.os.tag == .linux) {
        if (try l3Bundles(allocator, &cfg, readFile)) |bundles| {
            cfg.deinit();
            cfg = bundles;
        }
    }
    cfg.custom_affinity = respect == .ignore;
    return cfg;
}

/// Build one node of as many CPUs as the process may use, numbered from zero.
pub fn singleNode(allocator: std.mem.Allocator) Error!NumaConfig {
    var cfg: NumaConfig = .empty(allocator);
    errdefer cfg.deinit();
    for (0..@max(std.Thread.getCpuCount() catch 1, 1)) |cpu| _ = try cfg.addCpuToNode(0, cpu);
    return cfg;
}

/// Build the system's own nodes, L3 domains left alone. Hold at least one CPU always.
pub fn systemNodes(allocator: std.mem.Allocator, respect: Affinity) Error!NumaConfig {
    const mask: ?CpuMask = if (respect == .respect) affinity.processMask() else null;
    const allowed: ?*const CpuMask = if (mask) |*m| m else null;
    switch (builtin.target.os.tag) {
        .linux => {
            if (try sysfsNodes(allocator, allowed, readFile)) |cfg| return cfg;
            if (try sysfsCpus(allocator, allowed, readFile)) |cfg| return cfg;
        },
        .windows => if (try windowsNodes(allocator, allowed)) |cfg| return cfg,
        else => {},
    }
    if (allowed) |m| {
        var cfg: NumaConfig = .empty(allocator);
        errdefer cfg.deinit();
        var cpus = m.iterator(.{});
        while (cpus.next()) |cpu| _ = try cfg.addCpuToNode(0, cpu);
        return cfg;
    }
    return singleNode(allocator);
}

fn isAllowed(allowed: ?*const CpuMask, cpu: usize) bool {
    const mask = allowed orelse return true;
    return cpu < CpuMask.bit_length and mask.isSet(cpu);
}

/// Return CFG, or free it and return null when it holds no CPU.
fn unlessEmpty(cfg: *NumaConfig) ?NumaConfig {
    if (cfg.numCpus() != 0) return cfg.*;
    cfg.deinit();
    return null;
}

// ---- Linux: sysfs -----------------------------------------------------------

/// Read a whole sysfs file into `buf`, or null when it is not there.
const Read = fn (path: [:0]const u8, buf: []u8) ?[]const u8;

/// Bound one sysfs list. The kernel's largest, a mask of 8192 CPUs with no two adjacent,
/// takes under 20 KiB.
const max_list = 1 << 15;

/// Walk the list in the file at the path, or answer null when the file is not there. An empty
/// node's file is one newline, which strtoull's rule reads as CPU 0, so trim before walking.
fn readList(comptime read: Read, buf: []u8, comptime path: []const u8, args: anytype) ?Indices {
    var path_buf: [96]u8 = undefined;
    const name = std.mem.printSentinel(&path_buf, "/sys/devices/system/" ++ path, args, 0) catch unreachable;
    return .init(std.mem.trim(u8, read(name, buf) orelse return null, " \t\r\n"));
}

/// Read the kernel's NUMA nodes. Null when sysfs does not describe them: it is not mounted, or
/// the kernel was built without NUMA. A node with no CPU of ours takes no index.
fn sysfsNodes(allocator: std.mem.Allocator, allowed: ?*const CpuMask, comptime read: Read) Error!?NumaConfig {
    var cfg: NumaConfig = .empty(allocator);
    errdefer cfg.deinit();
    var node_buf: [max_list]u8 = undefined;
    var cpu_buf: [max_list]u8 = undefined;

    var ids = readList(read, &node_buf, "node/online", .{}) orelse return null;
    while (ids.next()) |id| {
        var cpus = readList(read, &cpu_buf, "node/node{d}/cpulist", .{id}) orelse {
            cfg.deinit();
            return null;
        };
        const node = cfg.numNodes();
        while (cpus.next()) |cpu| if (isAllowed(allowed, cpu)) {
            _ = try cfg.addCpuToNode(node, cpu);
        };
    }
    return unlessEmpty(&cfg);
}

/// Read the online CPUs onto one node, for a kernel that names no nodes.
fn sysfsCpus(allocator: std.mem.Allocator, allowed: ?*const CpuMask, comptime read: Read) Error!?NumaConfig {
    var cfg: NumaConfig = .empty(allocator);
    errdefer cfg.deinit();
    var buf: [max_list]u8 = undefined;
    var cpus = readList(read, &buf, "cpu/online", .{}) orelse return null;
    while (cpus.next()) |cpu| if (isAllowed(allowed, cpu)) {
        _ = try cfg.addCpuToNode(0, cpu);
    };
    return unlessEmpty(&cfg);
}

/// Group the CPUs of `system` by the L3 they share, then merge neighbours of one system node
/// while they fit `max_bundle`. Null when no CPU names an L3.
fn l3Bundles(allocator: std.mem.Allocator, system: *const NumaConfig, comptime read: Read) Error!?NumaConfig {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var cpus: std.ArrayList(usize) = .empty;
    for (system.nodes.items) |node| try cpus.appendSlice(a, node.items);
    std.mem.sort(usize, cpus.items, {}, std.sort.asc(usize));

    const Domains = std.ArrayList(std.ArrayList(usize));
    const by_node = try a.alloc(Domains, system.numNodes());
    @memset(by_node, .empty);

    var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
    var buf: [max_list]u8 = undefined;
    for (cpus.items) |first| {
        if (seen.contains(first)) continue;
        var siblings = readList(read, &buf, "cpu/cpu{d}/cache/index3/shared_cpu_list", .{first}) orelse continue;
        var domain: std.ArrayList(usize) = .empty;
        // An L3 can span two system nodes; upstream files it under its last CPU's.
        var home: usize = 0;
        while (siblings.next()) |cpu| {
            try seen.put(a, cpu, {});
            home = system.node_by_cpu.get(cpu) orelse continue;
            try domain.append(a, cpu);
        }
        if (domain.items.len != 0) try by_node[home].append(a, domain);
    }

    var cfg: NumaConfig = .empty(allocator);
    errdefer cfg.deinit();
    for (by_node) |*domains| {
        // One pass merges disjoint pairs, so the bundles grow evenly instead of the first
        // taking everything.
        var changed = true;
        while (changed) {
            changed = false;
            var i: usize = 0;
            while (i + 1 < domains.items.len) : (i += 1) {
                if (domains.items[i].items.len + domains.items[i + 1].items.len > max_bundle) continue;
                const merged = domains.orderedRemove(i + 1);
                try domains.items[i].appendSlice(a, merged.items);
                changed = true;
            }
        }
        for (domains.items) |bundle| {
            const node = cfg.numNodes();
            for (bundle.items) |cpu| _ = try cfg.addCpuToNode(node, cpu);
        }
    }
    return unlessEmpty(&cfg);
}

fn readFile(path: [:0]const u8, buf: []u8) ?[]const u8 {
    const linux = std.os.linux;
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);

    var len: usize = 0;
    while (len < buf.len) {
        const got = linux.read(fd, buf[len..].ptr, buf.len - len);
        if (linux.errno(got) != .SUCCESS) return null;
        if (got == 0) break;
        len += got;
    }
    return buf[0..len];
}

// ---- Windows ----------------------------------------------------------------

/// Read the system's nodes, one per processor group a node touches: a thread is scheduled
/// inside one group, so upstream cuts a node that spans two.
fn windowsNodes(allocator: std.mem.Allocator, allowed: ?*const CpuMask) Error!?NumaConfig {
    var cfg: NumaConfig = .empty(allocator);
    errdefer cfg.deinit();
    var highest: u32 = 0;
    if (GetNumaHighestNodeNumber(&highest) == 0) return null;
    for (0..highest + 1) |id| for (0..GetActiveProcessorGroupCount()) |group| {
        const node = cfg.numNodes();
        for (0..affinity.processors_per_group) |number| {
            var at: u16 = no_node;
            const processor: ProcessorNumber = .{ .group = @intCast(group), .number = @intCast(number) };
            if (GetNumaProcessorNodeEx(&processor, &at) == 0 or at == no_node or at != id) continue;
            const cpu = group * affinity.processors_per_group + number;
            if (isAllowed(allowed, cpu)) _ = try cfg.addCpuToNode(node, cpu);
        }
    };
    return unlessEmpty(&cfg);
}

const no_node = std.math.maxInt(u16);
const ProcessorNumber = extern struct { group: u16, number: u8, reserved: u8 = 0 };
extern "kernel32" fn GetActiveProcessorGroupCount() callconv(.winapi) u16;
extern "kernel32" fn GetNumaHighestNodeNumber(highest: *u32) callconv(.winapi) c_int;
extern "kernel32" fn GetNumaProcessorNodeEx(processor: *const ProcessorNumber, node: *u16) callconv(.winapi) c_int;

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// Answer for a host described as path-tail, text pairs. A path it does not name is absent.
fn Host(comptime files: []const [2][]const u8) type {
    return struct {
        fn read(path: [:0]const u8, buf: []u8) ?[]const u8 {
            for (files) |file| if (std.mem.eql(u8, path["/sys/devices/system/".len..], file[0])) {
                @memcpy(buf[0..file[1].len], file[1]);
                return buf[0..file[1].len];
            };
            return null;
        }
    };
}

fn expectNodes(want: []const u8, cfg: *const NumaConfig) !void {
    const got = try cfg.toString(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

const two_sockets = [_][2][]const u8{
    .{ "node/online", "0-2\n" },
    .{ "node/node0/cpulist", "0-3,8-11\n" },
    .{ "node/node1/cpulist", "\n" }, // memory and no CPU
    .{ "node/node2/cpulist", "4-7,12-15\n" },
};

test "sysfsNodes reads each node, and gives one without a CPU no index" {
    var cfg = (try sysfsNodes(testing.allocator, null, Host(&two_sockets).read)).?;
    defer cfg.deinit();
    try expectNodes("0-3,8-11:4-7,12-15", &cfg);
}

test "sysfsNodes keeps to the process affinity" {
    var mask: CpuMask = .empty;
    for ([_]usize{ 4, 5, 12 }) |cpu| mask.set(cpu);
    var cfg = (try sysfsNodes(testing.allocator, &mask, Host(&two_sockets).read)).?;
    defer cfg.deinit();
    try expectNodes("4-5,12", &cfg);

    mask = .empty;
    mask.set(99);
    try testing.expect(try sysfsNodes(testing.allocator, &mask, Host(&two_sockets).read) == null);
}

test "sysfsNodes answers nothing where a node's file is missing, and sysfsCpus steps in" {
    const host = Host(two_sockets[0..2] ++ [_][2][]const u8{.{ "cpu/online", "0-5\n" }});
    try testing.expect(try sysfsNodes(testing.allocator, null, host.read) == null);
    var cfg = (try sysfsCpus(testing.allocator, null, host.read)).?;
    defer cfg.deinit();
    try expectNodes("0-5", &cfg);
    try testing.expect(try sysfsCpus(testing.allocator, null, Host(&.{}).read) == null);
}

/// Answer for a host of `count` CPUs, each run of `size` behind one L3.
fn L3Host(comptime count: usize, comptime size: usize) type {
    return struct {
        fn read(path: [:0]const u8, buf: []u8) ?[]const u8 {
            const name = path["/sys/devices/system/cpu/cpu".len..];
            const cpu = std.fmt.parseInt(usize, name[0..std.mem.findScalar(u8, name, '/').?], 10) catch unreachable;
            if (cpu >= count) return null;
            const first = cpu / size * size;
            return std.mem.print(buf, "{d}-{d}\n", .{ first, first + size - 1 }) catch unreachable;
        }
    };
}

fn twoNodesOf(allocator: std.mem.Allocator, size: usize) !NumaConfig {
    var cfg: NumaConfig = .empty(allocator);
    errdefer cfg.deinit();
    for (0..2 * size) |cpu| _ = try cfg.addCpuToNode(cpu / size, cpu);
    return cfg;
}

test "l3Bundles merges the L3s of one node up to the bound, and never two nodes'" {
    var system = try twoNodesOf(testing.allocator, 48);
    defer system.deinit();

    // Six L3s of 8 a node: pairs, then the first two pairs, and 16 left over.
    var eights = (try l3Bundles(testing.allocator, &system, L3Host(96, 8).read)).?;
    defer eights.deinit();
    try expectNodes("0-31:32-47:48-79:80-95", &eights);

    // 24 and 24 pass the bound, so each L3 stays a node.
    var wide = (try l3Bundles(testing.allocator, &system, L3Host(96, 24).read)).?;
    defer wide.deinit();
    try expectNodes("0-23:24-47:48-71:72-95", &wide);
}

test "l3Bundles leaves out a CPU the system config does not hold" {
    var system: NumaConfig = .empty(testing.allocator);
    defer system.deinit();
    for (6..10) |cpu| _ = try system.addCpuToNode(0, cpu);
    var cfg = (try l3Bundles(testing.allocator, &system, L3Host(16, 8).read)).?;
    defer cfg.deinit();
    try expectNodes("6-9", &cfg);
    try testing.expect(try l3Bundles(testing.allocator, &system, Host(&.{}).read) == null);
}

test "l3Bundles unwinds leak-free on every allocation failure" {
    const T = struct {
        fn run(a: std.mem.Allocator) !void {
            var system = try twoNodesOf(a, 8);
            defer system.deinit();
            var cfg = (try l3Bundles(a, &system, L3Host(16, 4).read)).?;
            cfg.deinit();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, T.run, .{});
}

test "topology holds the CPUs this process may run on, and hardware holds the rest too" {
    var ours = try topology(testing.allocator, .respect);
    defer ours.deinit();
    try testing.expect(ours.numCpus() != 0);
    try testing.expect(!ours.custom_affinity);
    if (affinity.processMask()) |mask| {
        for (ours.nodes.items) |node| for (node.items) |cpu| try testing.expect(mask.isSet(cpu));
    }

    var all = try topology(testing.allocator, .ignore);
    defer all.deinit();
    try testing.expect(all.custom_affinity);
    for (ours.nodes.items) |node| for (node.items) |cpu| try testing.expect(all.isCpuAssigned(cpu));
}
