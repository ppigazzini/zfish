// Own the NNUE weight storage plus the loaded-net identity, split out of
// network.zig so the inference path and the file-I/O path share one owner
// without importing each other. The parse/load path writes the weights straight
// into these buffers; inference reads from the same memory. Owning them here
// (no dependency on network.zig) keeps that split acyclic.
//
// The feature transformer is ~106 MB of SIMD-permuted weights; each per-bucket
// affine layer stack has fc_0/fc_1/fc_2 biases+weights. Large-page allocations
// come from the memory port and are freed there on resize.

const std = @import("std");
const page_alloc = @import("page_alloc");

const layer_stacks_n = @import("nnue_dimensions").layer_stacks;
const raw_layer_stacks = @import("nnue_dimensions").raw_layer_stacks;
const layers_per_stack = 3;

/// Map every layer-stack key onto a stack the net stores -- upstream's
/// `layerStackFallback` / `layerStackIndex` / `storedLayerStacks` (SFNNv20). `fallback` is
/// the file's own table, a key per key; a key that maps to itself is a stored stack, and
/// `index` numbers the stored stacks in key order and sends every other key to its
/// fallback's number. The parse builds and validates one (`network_parse`) and installs it
/// with the loaded-net identity, once the whole file has parsed.
pub const LayerStackTable = struct {
    stored: usize,
    fallback: [raw_layer_stacks]u16,
    index: [raw_layer_stacks]u16,
};

var layer_stack_table: LayerStackTable = .{
    .stored = 0,
    .fallback = @splat(0),
    .index = @splat(0),
};

pub fn setLayerStackTable(table: *const LayerStackTable) void {
    layer_stack_table = table.*;
}

/// Name the stored stack a key evaluates with.
pub fn layerStackIndex(key: usize) usize {
    return layer_stack_table.index[key];
}

/// Count the stacks the loaded net stores -- what the parse reads, the trace prints and the
/// banner sizes.
pub fn storedLayerStacks() usize {
    return layer_stack_table.stored;
}

/// Track the loaded-net identity: the current EvalFile name and the initialized flag. The
/// load path owns these.
var nn_initialized: bool = false;
var nn_current: [256]u8 = undefined;
var nn_current_len: usize = 0;

pub fn nnCurrent() []const u8 {
    return nn_current[0..nn_current_len];
}

pub fn markInitialized() void {
    nn_initialized = true;
}

pub fn setLoadedState(current: []const u8) void {
    const cl = @min(current.len, nn_current.len);
    @memcpy(nn_current[0..cl], current[0..cl]);
    nn_current_len = cl;
}

pub fn equalCurrentName(target: []const u8) bool {
    return std.mem.eql(u8, nnCurrent(), target);
}

/// Name one copy of the net: the two blocks an evaluation reads. A worker holds its node's.
pub const Weights = struct {
    ft: [*]const u8,
    layers: [*]const u8,

    /// Return the feature transformer's biases, which open its block. The refresh cache starts
    /// from them.
    pub fn biases(self: Weights) [*]const i16 {
        return @ptrCast(@alignCast(self.ft));
    }

    pub fn layerStack(self: *const Weights, bucket: usize) LayerStack {
        std.debug.assert(bucket < layer_stacks_n);
        return .{ .base = self.layers + bucket * stack_stride };
    }
};

/// Name one bucket's affine layers by their one address, which is all an evaluation carries
/// across the transform.
pub const LayerStack = struct {
    base: [*]const u8,

    pub fn part(self: LayerStack, comptime idx: usize, comptime which: LayerPart) [*]const u8 {
        return self.base + part_offsets[idx][@backingInt(which)];
    }
};

/// Return the net the parse filled, or null before the first load.
pub fn loaded() ?Weights {
    return .{ .ft = ft_ptr_storage orelse return null, .layers = layer_arena orelse return null };
}

/// Hold the copy each NUMA node reads, by node. A pool that spans nodes makes them as it is
/// built and drops them when it goes; every other pool reads `loaded`.
var copies: std.ArrayList(?Weights) = .empty;

/// Return `node`'s copy, made here if it has none: called on a thread bound to the node, it puts
/// the pages there. Node 0's copy takes the place of the loaded net, whose own pages sit
/// wherever the loader ran, so one node costs no second net.
pub fn onNode(node: usize) error{OutOfMemory}!Weights {
    while (copies.items.len <= node) try copies.append(std.heap.page_allocator, null);
    if (copies.items[node]) |copy| return copy;

    const source = loaded().?;
    const ft: [*]u8 = @ptrCast(page_alloc.alloc(ft_len) orelse return error.OutOfMemory);
    errdefer page_alloc.free(ft);
    const layers: [*]u8 = @ptrCast(page_alloc.alloc(layers_bytes) orelse return error.OutOfMemory);
    @memcpy(ft[0..ft_len], source.ft);
    @memcpy(layers[0..layers_bytes], source.layers);
    if (node == 0) {
        page_alloc.free(ft_ptr_storage);
        page_alloc.free(layer_arena);
        ft_ptr_storage = ft;
        layer_arena = layers;
    }
    const copy: Weights = .{ .ft = ft, .layers = layers };
    copies.items[node] = copy;
    return copy;
}

/// Say whether `node` has the net in its own memory. The loaded one counts as node 0's.
pub fn isOnNode(node: usize) bool {
    return node == 0 or (node < copies.items.len and copies.items[node] != null);
}

/// Free every copy but node 0's, which is the loaded net. No worker may still hold one.
pub fn dropCopies() void {
    for (copies.items, 0..) |copy, node| if (node != 0) if (copy) |c| {
        page_alloc.free(@constCast(c.ft));
        page_alloc.free(@constCast(c.layers));
    };
    copies.clearRetainingCapacity();
}

/// Rewrite every copy from a net loaded since, in place: the workers keep their pointers, and
/// the pages stay on the node that first wrote them.
pub fn refreshCopies() void {
    const source = loaded() orelse return;
    for (copies.items, 0..) |copy, node| if (node != 0) if (copy) |c| {
        @memcpy(@constCast(c.ft)[0..ft_len], source.ft);
        @memcpy(@constCast(c.layers)[0..layers_bytes], source.layers);
    };
}

/// Hold the inference storage. The parse writes the weights straight here;
/// inference reads from the same memory.
var ft_ptr_storage: ?[*]u8 = null;
var ft_len: usize = 0;

pub fn ftStorage(n: usize) ?[*]u8 {
    if (n == 0) return null;
    if (ft_ptr_storage != null and ft_len != n) {
        page_alloc.free(ft_ptr_storage);
        ft_ptr_storage = null;
    }
    if (ft_ptr_storage == null) {
        ft_ptr_storage = @ptrCast(page_alloc.alloc(n) orelse return null);
        ft_len = n;
    }
    // Take both blocks before either is parsed, so a net refused halfway still has its two.
    _ = layerArena() orelse return null;
    return ft_ptr_storage.?;
}

/// Name the two arrays an affine layer stores, so a call site reads as `.biases` rather than 0.
pub const LayerPart = enum { biases, weights };

/// Fix the affine-layer byte sizes by the NNUE architecture (SFNNv15)
/// (fc_0 1024->32, fc_1 64->32, fc_2 128->1; biases int32 linear, weights int8 SSSE3-scrambled).
/// sizeof(AffineTransform.biases/weights): {128,128,4} / {32768,2048,128}.
pub const layer_biases_bytes = [layers_per_stack]usize{ 128, 128, 4 };
pub const layer_weights_bytes = [layers_per_stack]usize{ 32768, 2048, 128 };

/// Lay every bucket's layer stack out in ONE arena, mirroring upstream's in-line
/// `NetworkArchitecture network[LayerStacks]` member: consecutive buckets adjacent,
/// parts in traversal order (fc_0 b/w, fc_1 b/w, fc_2 b/w), each part rounded up to a
/// cache line so the SIMD kernels keep their 64-byte alignment. One allocation is the
/// point, not a convenience: 48 separate huge-page blocks put every part at the same
/// address bits modulo 2 MiB, so the whole layer stack aliased a handful of LL cache
/// sets and paid ~5 LL misses per eval that upstream does not.
const part_align = 64;
fn alignPart(n: usize) usize {
    return (n + part_align - 1) & ~@as(usize, part_align - 1);
}
const stack_stride = blk: {
    var total: usize = 0;
    for (0..layers_per_stack) |idx| {
        total += alignPart(layer_biases_bytes[idx]) + alignPart(layer_weights_bytes[idx]);
    }
    break :blk total;
};
/// Precompute each part's offset inside a bucket's stack at comptime; Weights.layer runs
/// on the per-eval path, so keep it a table read plus one multiply.
const part_offsets: [layers_per_stack][2]usize = blk: {
    var offsets: [layers_per_stack][2]usize = undefined;
    var off: usize = 0;
    for (0..layers_per_stack) |idx| {
        offsets[idx][@backingInt(LayerPart.biases)] = off;
        off += alignPart(layer_biases_bytes[idx]);
        offsets[idx][@backingInt(LayerPart.weights)] = off;
        off += alignPart(layer_weights_bytes[idx]);
    }
    break :blk offsets;
};

var layer_arena: ?[*]u8 = null;
const layers_bytes = stack_stride * layer_stacks_n;

fn layerArena() ?[*]u8 {
    if (layer_arena == null) {
        layer_arena = @ptrCast(page_alloc.alloc(layers_bytes) orelse return null);
        // Zero the arena once: page_alloc hands it out uninitialized, the parse writes
        // only the exact bias/weight part lengths, and alignPart opens padding gaps
        // between parts (fc_2's 4-byte biases in a 64-byte slot). The zero keeps the
        // gap bytes deterministic. One fill at the first load, sized for every stack a net
        // may store (upstream's `network[LayerStacks]` holds them all too), vs the FT arena
        // the parse tiles gaplessly (comptime-asserted in nnue_parse) and needs no fill for.
        @memset(layer_arena.?[0..layers_bytes], 0);
    }
    return layer_arena;
}

pub fn layerStorage(bucket: usize, idx: usize, part: LayerPart, n: usize) ?[*]u8 {
    if (bucket >= layer_stacks_n or idx >= layers_per_stack or n == 0) return null;
    // Reject a size that disagrees with the architecture's layout table; the arena
    // slot cannot hold it.
    const expected = switch (part) {
        .biases => layer_biases_bytes[idx],
        .weights => layer_weights_bytes[idx],
    };
    if (n != expected) return null;
    const arena = layerArena() orelse return null;
    return arena + bucket * stack_stride + part_offsets[idx][@backingInt(part)];
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// Load a net of VALUE bytes, short in its first block, as the parse would.
fn fillLoaded(value: u8) !void {
    const n = 4096;
    @memset((ftStorage(n) orelse return error.OutOfMemory)[0..n], value);
    @memset(layerArena().?[0..layers_bytes], value);
}

fn expectFilled(value: u8, net: Weights) !void {
    for (net.ft[0..ft_len]) |b| try testing.expectEqual(value, b);
    for (net.layers[0..layers_bytes]) |b| try testing.expectEqual(value, b);
}

test "a node's copy is made once, follows a new net in place, and goes with the pool" {
    try fillLoaded(1);
    const one = try onNode(1);
    try testing.expectEqual(one, try onNode(1));
    try testing.expect(one.ft != loaded().?.ft and one.layers != loaded().?.layers);
    try testing.expect(isOnNode(0) and isOnNode(1) and !isOnNode(2));
    try expectFilled(1, one);

    // Node 0's copy is the loaded net from here on, and the next load lands in it.
    const zero = try onNode(0);
    try testing.expectEqual(zero, loaded().?);
    try expectFilled(1, zero);
    try fillLoaded(2);
    try testing.expectEqual(zero, loaded().?);
    refreshCopies();
    try expectFilled(2, one);

    dropCopies();
    try testing.expect(isOnNode(0) and !isOnNode(1));
    try expectFilled(2, loaded().?);
}

test {
    @import("std").testing.refAllDecls(@This());
}
