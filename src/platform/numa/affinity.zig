// Confine a thread to a set of CPUs, and read the set the process may run on.
//
// Own the calls and nothing else: which CPUs make a node is config.zig's answer. macOS has no
// such call, so a binding there succeeds and moves nothing, as upstream's does.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// Bound the CPU index a mask holds. The kernel's own type stops at 1024 and answers EINVAL on
/// a host with more, so the calls take this array instead. Upstream reads up to the same bound.
const max_cpus = 1 << 16;
pub const CpuMask = std.bit_set.Array(usize, max_cpus);

/// Confine the calling thread to `cpus`. Answer false when the system refuses, which it does
/// for a CPU outside the container's own set.
pub fn bindCurrentThread(cpus: []const usize) bool {
    if (cpus.len == 0) return false;
    switch (builtin.target.os.tag) {
        .linux => {
            var mask: CpuMask = .empty;
            for (cpus) |cpu| {
                if (cpu >= max_cpus) return false;
                mask.set(cpu);
            }
            const rc = linux.syscall3(.sched_setaffinity, 0, @sizeOf(@TypeOf(mask.masks)), @intFromPtr(&mask.masks));
            if (linux.errno(rc) != .SUCCESS) return false;
            // The thread may still be on a CPU it no longer holds. Give the scheduler the turn
            // that moves it, before it touches the memory it is bound for.
            _ = linux.sched_yield();
            return true;
        },
        .windows => {
            // One group is all this call takes, so a node that spans two keeps its first.
            // system.zig splits the system's nodes on that line; only a policy string can
            // name such a node.
            var affinity: GroupAffinity = .{ .group = @intCast(cpus[0] / processors_per_group) };
            for (cpus) |cpu| if (cpu / processors_per_group == affinity.group) {
                affinity.mask |= @as(usize, 1) << @intCast(cpu % processors_per_group);
            };
            return SetThreadGroupAffinity(GetCurrentThread(), &affinity, null) != 0;
        },
        else => return true,
    }
}

/// Read the CPUs the calling thread may run on, or null where no mask confines it or none can
/// be read (macOS, or a sandbox that refuses the call).
pub fn processMask() ?CpuMask {
    var mask: CpuMask = .empty;
    switch (builtin.target.os.tag) {
        .linux => {
            const rc = linux.syscall3(.sched_getaffinity, 0, @sizeOf(@TypeOf(mask.masks)), @intFromPtr(&mask.masks));
            if (linux.errno(rc) != .SUCCESS or mask.count() == 0) return null;
        },
        .windows => {
            // A process confined with SetProcessAffinityMask sits in one group. One that sits
            // in more is confined, if at all, by a call this one does not report.
            var groups: [max_cpus / processors_per_group]u16 align(4) = undefined;
            var count: u16 = groups.len;
            if (GetProcessGroupAffinity(GetCurrentProcess(), &count, &groups) == 0 or count != 1) return null;
            var process: usize = 0;
            var system: usize = 0;
            if (GetProcessAffinityMask(GetCurrentProcess(), &process, &system) == 0 or process == 0) return null;
            for (0..processors_per_group) |number| {
                if ((process >> @intCast(number)) & 1 != 0) mask.set(@as(usize, groups[0]) * processors_per_group + number);
            }
        },
        else => return null,
    }
    return mask;
}

/// Count the CPUs in one Windows processor group, upstream's WIN_PROCESSOR_GROUP_SIZE.
pub const processors_per_group = 64;

const GroupAffinity = extern struct { mask: usize = 0, group: u16, reserved: [3]u16 = @splat(0) };
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
extern "kernel32" fn GetProcessGroupAffinity(process: *anyopaque, count: *u16, groups: [*]align(4) u16) callconv(.winapi) c_int;
extern "kernel32" fn GetProcessAffinityMask(process: *anyopaque, process_mask: *usize, system_mask: *usize) callconv(.winapi) c_int;
extern "kernel32" fn GetCurrentThread() callconv(.winapi) *anyopaque;
extern "kernel32" fn SetThreadGroupAffinity(thread: *anyopaque, affinity: *const GroupAffinity, previous: ?*GroupAffinity) callconv(.winapi) c_int;

test "bindCurrentThread confines the thread that calls it, and no other" {
    const testing = std.testing;
    const before = processMask() orelse return error.SkipZigTest;
    const cpu = before.findLastSet().?;

    const Bound = struct {
        fn run(target: usize, bound: *bool, seen: *?CpuMask) void {
            bound.* = bindCurrentThread(&.{target});
            seen.* = processMask();
        }
    };
    var bound = false;
    var seen: ?CpuMask = null;
    const thread = try std.Thread.spawn(.{}, Bound.run, .{ cpu, &bound, &seen });
    thread.join();

    try testing.expect(bound);
    try testing.expectEqual(@as(usize, 1), seen.?.count());
    try testing.expect(seen.?.isSet(cpu));
    try testing.expect(processMask().?.eql(before));
}

test "bindCurrentThread refuses a set no thread can run on" {
    try std.testing.expect(!bindCurrentThread(&.{}));
    if (builtin.target.os.tag == .linux) try std.testing.expect(!bindCurrentThread(&.{max_cpus}));
}
