// Name every CPU this system has online, whatever the process may be scheduled on.
//
// Answer one question, for one caller: does a CPU the user named in "NumaPolicy" exist?
// config.zig's `fromSystem` answers a different one -- which CPUs this process may run on
// -- so its affinity mask is the wrong list here: a policy may name a CPU outside the mask,
// and upstream accepts it (`from_system(SystemNumaPolicy{}, false)`, numa.h).

const std = @import("std");
const builtin = @import("builtin");

const NumaConfig = @import("config.zig").NumaConfig;
const policy = @import("policy.zig");

/// Build one node holding every online CPU. Upstream reads the same set node by node; the
/// caller only asks whether an index is in it, so the grouping is not kept.
pub fn onlineCpus(allocator: std.mem.Allocator) error{OutOfMemory}!NumaConfig {
    var cfg: NumaConfig = .empty(allocator);
    errdefer cfg.deinit();

    switch (builtin.target.os.tag) {
        .linux => {
            var buf: [4096]u8 = undefined; // sysfs answers at most one page
            if (readOnlineList(&buf)) |list| {
                // The kernel names no CPU twice, so BadNuma leaves the list unusable.
                const named = policy.addShortenedIndices(&cfg, 0, list, null) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadNuma => false,
                };
                if (named) return cfg;
            }
        },
        .windows => {
            // Number a CPU by its processor group, as upstream does: getCpuCount sees one
            // group, so it would call every CPU past the first 64 absent.
            for (0..GetActiveProcessorGroupCount()) |group| {
                for (0..GetActiveProcessorCount(@intCast(group))) |number|
                    _ = try cfg.addCpuToNode(0, group * processors_per_group + number);
            }
            if (cfg.numCpus() != 0) return cfg;
        },
        else => {},
    }

    for (0..@max(std.Thread.getCpuCount() catch 1, 1)) |cpu| _ = try cfg.addCpuToNode(0, cpu);
    return cfg;
}

const processors_per_group = 64; // upstream's WIN_PROCESSOR_GROUP_SIZE
extern "kernel32" fn GetActiveProcessorGroupCount() callconv(.winapi) u16;
extern "kernel32" fn GetActiveProcessorCount(group: u16) callconv(.winapi) u32;

/// Read the kernel's own `first-last,...` list of online CPUs, or null when sysfs is not
/// mounted (a minimal container).
fn readOnlineList(buf: []u8) ?[]const u8 {
    const linux = std.os.linux;
    const opened = linux.open("/sys/devices/system/cpu/online", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);

    const got = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(got) != .SUCCESS or got == 0) return null;
    return buf[0..got];
}

test "onlineCpus holds every CPU this process may run on" {
    const testing = std.testing;
    var online = try onlineCpus(testing.allocator);
    defer online.deinit();
    var allowed = try NumaConfig.fromSystem(testing.allocator);
    defer allowed.deinit();

    try testing.expectEqual(@as(usize, 1), online.numNodes());
    for (allowed.nodes.items[0].items) |cpu| try testing.expect(online.isCpuAssigned(cpu));
}
