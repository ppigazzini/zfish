//! std_compat: the one spelling, for the standalone tools, of a std API whose signature
//! differs between Zig 0.17 and the pinned Zig master.
//!
//! The build scripts keep theirs in `build/config.zig`; a tool is its own root module and
//! cannot import that, so the tools that need a shim import this file by relative path, the
//! way `arch_report.zig` imports `arch_graph.zig`. One owner means one edit when the next
//! compiler moves a signature again.

const std = @import("std");

/// Free a directory walker. Zig master (0.18.0-dev.1708) passes the `Io` to
/// `Io.Dir.Walker.deinit`; 0.17 takes the walker alone. Branch on the declared parameter
/// count at comptime so the other spelling is never analysed.
pub fn walkerDeinit(walker: *std.Io.Dir.Walker, io: std.Io) void {
    if (comptime @typeInfo(@TypeOf(std.Io.Dir.Walker.deinit)).@"fn".param_types.len == 2) {
        walker.deinit(io);
    } else {
        walker.deinit();
    }
}

/// The architecture's generic CPU model. 0.17 names aarch64's `cpu.generic` and returns the
/// model; Zig master renamed it `cpu.armv8a` and returns an optional, null for the arches
/// with no generic model. `Model.generic` is the spelling both have, so unwrap here.
pub fn genericCpuModel(comptime arch: std.Target.Cpu.Arch) *const std.Target.Cpu.Model {
    const model = std.Target.Cpu.Model.generic(arch);
    return if (comptime @typeInfo(@TypeOf(model)) == .optional) model.? else model;
}
