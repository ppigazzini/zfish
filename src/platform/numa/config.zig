// Model the NUMA topology the engine's numaContext holds: a
// list of NUMA nodes, each an ascending, unique set of CPU indices, plus a
// cpu->node index and the customAffinity flag.
//
// Cover the data structure, the queries, distributeThreads, and suggestsBindingThreads (the
// bind/no-bind decision). Two readers fill it: policy.zig from the user's string, system.zig
// from the host.

const std = @import("std");

const Node = std.ArrayList(usize); // hold ascending, unique CPU indices

pub const NumaConfig = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayList(Node),
    node_by_cpu: std.AutoHashMapUnmanaged(usize, usize),
    /// Flag that the topology came from a user "NumaPolicy" string rather than the
    /// system; force thread binding.
    custom_affinity: bool,

    pub fn empty(allocator: std.mem.Allocator) NumaConfig {
        return .{
            .allocator = allocator,
            .nodes = .empty,
            .node_by_cpu = .empty,
            .custom_affinity = false,
        };
    }

    pub fn deinit(self: *NumaConfig) void {
        for (self.nodes.items) |*node| node.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.node_by_cpu.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn numNodes(self: *const NumaConfig) usize {
        return self.nodes.items.len;
    }

    pub fn numCpusInNode(self: *const NumaConfig, node: usize) usize {
        return self.nodes.items[node].items.len;
    }

    pub fn numCpus(self: *const NumaConfig) usize {
        return self.node_by_cpu.count();
    }

    pub fn isCpuAssigned(self: *const NumaConfig, cpu: usize) bool {
        return self.node_by_cpu.contains(cpu);
    }

    /// Add `cpu` to NUMA node `node`: a CPU belongs to at most one node, the node's
    /// set stays ascending+unique, and missing lower nodes are created. Port upstream's
    /// `add_cpu_to_node` (numa.h): return false when the CPU is ALREADY ASSIGNED — to any
    /// node, the same one included — which `fromString` treats as fatal. Accepting a
    /// same-node repeat would make "0,0" a one-CPU node here where upstream rejects the
    /// whole policy string.
    pub fn addCpuToNode(self: *NumaConfig, node: usize, cpu: usize) error{OutOfMemory}!bool {
        if (self.isCpuAssigned(cpu)) return false;
        while (self.nodes.items.len <= node) {
            try self.nodes.append(self.allocator, .empty);
        }
        try insertSorted(&self.nodes.items[node], self.allocator, cpu);
        try self.node_by_cpu.put(self.allocator, cpu, node);
        return true;
    }

    /// Render the topology the way the "NumaPolicy" string that would produce it is
    /// written: nodes joined by ':', each an ascending comma list whose runs of
    /// consecutive CPUs collapse to `first-last`. Port upstream's `NumaConfig::to_string`
    /// (numa.h) -- it is what the engine reports as "Available processors", so a
    /// divergence here is a divergence in the UCI transcript. Hand the caller an owned
    /// slice.
    pub fn toString(self: *const NumaConfig, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        for (self.nodes.items, 0..) |cpus, node_index| {
            if (node_index != 0) try out.append(gpa, ':');

            var i: usize = 0;
            var first_set = true;
            while (i < cpus.items.len) {
                // Extend the run while the next CPU is exactly one higher.
                var last = i;
                while (last + 1 < cpus.items.len and
                    cpus.items[last + 1] == cpus.items[last] + 1) : (last += 1)
                {}

                if (!first_set) try out.append(gpa, ',');
                first_set = false;

                if (last != i) {
                    try out.print(gpa, "{d}-{d}", .{ cpus.items[i], cpus.items[last] });
                } else {
                    try out.print(gpa, "{d}", .{cpus.items[i]});
                }
                i = last + 1;
            }
        }

        return out.toOwnedSlice(gpa);
    }

    /// Assign each of `num_threads` threads to a NUMA node, balancing by fill ratio:
    /// single node -> all node 0; otherwise greedily place each thread on the node
    /// with the lowest (occupation+1)/size. Let the caller own the returned slice.
    pub fn distributeThreads(self: *const NumaConfig, allocator: std.mem.Allocator, num_threads: usize) error{OutOfMemory}![]usize {
        const ns = try allocator.alloc(usize, num_threads);
        errdefer allocator.free(ns);
        if (self.nodes.items.len <= 1) {
            @memset(ns, 0);
            return ns;
        }
        const occupation = try allocator.alloc(usize, self.nodes.items.len);
        defer allocator.free(occupation);
        @memset(occupation, 0);
        for (ns) |*slot| {
            var best: usize = 0;
            var best_fill: f32 = std.math.floatMax(f32);
            for (self.nodes.items, 0..) |node, n| {
                const fill = @as(f32, @floatFromInt(occupation[n] + 1)) /
                    @as(f32, @floatFromInt(node.items.len));
                if (fill < best_fill) {
                    best = n;
                    best_fill = fill;
                }
            }
            slot.* = best;
            occupation[best] += 1;
        }
        return ns;
    }

    /// Decide whether to bind threads to NUMA nodes: bind if the affinity is user-set;
    /// never bind a single thread; otherwise bind only if the threads cannot fit
    /// the largest node.
    // Advise binding when the threads cannot reasonably be contained by the OS within the
    // first NUMA node: unbound threads can only use replicated objects from node 0, so we
    // lose performance once the OS schedules elsewhere. Also advise it when there are
    // enough threads to spread across nodes with minimal disparity. Ignore small nodes,
    // in particular empty ones. Mirror upstream numa.h:756-794 exactly.
    pub fn suggestsBindingThreads(self: *const NumaConfig, num_threads: usize) bool {
        // A mismatch between the user's affinity and the OS's means binding is required
        // to keep threads on the correct processors.
        if (self.custom_affinity) return true;

        // A single thread cannot be distributed, so never bind it.
        if (num_threads <= 1) return false;

        var largest_node_size: usize = 0;
        for (self.nodes.items) |node| {
            if (node.items.len > largest_node_size) largest_node_size = node.items.len;
        }

        // Treat a node holding <= 60% of the largest node's CPUs as small.
        const small_node_threshold: f64 = 0.6;
        var num_not_small_nodes: usize = 0;
        for (self.nodes.items) |node| {
            const ratio = @as(f64, @floatFromInt(node.items.len)) /
                @as(f64, @floatFromInt(largest_node_size));
            if (!(ratio <= small_node_threshold)) num_not_small_nodes += 1;
        }

        return (num_threads > largest_node_size / 2 or
            num_threads >= num_not_small_nodes * 4) and
            self.nodes.items.len > 1;
    }
};

fn insertSorted(node: *Node, allocator: std.mem.Allocator, cpu: usize) error{OutOfMemory}!void {
    // Append when the CPU is already the highest, which is what a `lo-hi` range element and
    // the kernel's own CPU lists both produce. Scanning from the front instead costs O(n) per
    // insert, so a node built in ascending order was quadratic: `NumaPolicy 0-1048575` --
    // ONE element, sized exactly at upstream's own MaxIndices bound -- took over 30 s and
    // left the engine unable to answer `isready`. Upstream holds a node in a
    // `std::set<CpuIndex>`, a tree, and pays O(log n); this must not be worse.
    if (node.items.len == 0 or cpu > node.items[node.items.len - 1]) {
        try node.append(allocator, cpu);
        return;
    }

    // Otherwise binary-search the slot, so an out-of-order insert also costs O(log n) to
    // locate. The list stays ascending and unique, which toString's run-collapsing needs.
    var lo: usize = 0;
    var hi: usize = node.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (node.items[mid] < cpu) lo = mid + 1 else hi = mid;
    }
    if (lo < node.items.len and node.items[lo] == cpu) return; // keep unique
    try node.insert(allocator, lo, cpu);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "addCpuToNode keeps nodes ascending/unique and one node per cpu" {
    var cfg: NumaConfig = .empty(testing.allocator);
    defer cfg.deinit();

    try testing.expect(try cfg.addCpuToNode(0, 5));
    try testing.expect(try cfg.addCpuToNode(0, 1));
    // Reject a repeat even onto the SAME node, as upstream's is_cpu_assigned test does.
    try testing.expect(!(try cfg.addCpuToNode(0, 5)));
    try testing.expect(try cfg.addCpuToNode(1, 9));

    try testing.expectEqual(@as(usize, 2), cfg.numNodes());
    try testing.expectEqual(@as(usize, 2), cfg.numCpusInNode(0));
    try testing.expectEqualSlices(usize, &.{ 1, 5 }, cfg.nodes.items[0].items);
    try testing.expectEqual(@as(usize, 3), cfg.numCpus());
    try testing.expect(cfg.isCpuAssigned(9));
    try testing.expect(!cfg.isCpuAssigned(2));

    // reject re-adding cpu 5 to a different node
    try testing.expect(!(try cfg.addCpuToNode(1, 5)));
}

test "toString collapses consecutive runs and joins nodes with ':'" {
    // Build each shape by hand rather than through the policy parser: this file owns the
    // renderer, and policy.zig imports it, so a fixture that parsed would put the two in
    // a cycle. Each case pairs the node layout with the string it must render as.
    const Case = struct { nodes: []const []const usize, want: []const u8 };
    const cases = [_]Case{
        .{ .nodes = &.{&.{ 0, 1, 2, 3 }}, .want = "0-3" }, // one run
        .{ .nodes = &.{&.{ 0, 2, 4, 6 }}, .want = "0,2,4,6" }, // all singletons
        .{ .nodes = &.{&.{ 5, 7, 9 }}, .want = "5,7,9" },
        .{ .nodes = &.{&.{7}}, .want = "7" }, // a lone cpu is not a range
        .{ .nodes = &.{ &.{ 0, 1 }, &.{ 2, 3 } }, .want = "0-1:2-3" }, // two nodes
        .{ .nodes = &.{ &.{ 0, 1, 2, 3, 8 }, &.{ 4, 5, 6, 7 } }, .want = "0-3,8:4-7" }, // run + gap
    };
    for (cases) |case_entry| {
        var cfg: NumaConfig = .empty(testing.allocator);
        defer cfg.deinit();
        for (case_entry.nodes, 0..) |cpus, node| {
            for (cpus) |cpu| try testing.expect(try cfg.addCpuToNode(node, cpu));
        }
        const rendered = try cfg.toString(testing.allocator);
        defer testing.allocator.free(rendered);
        try testing.expectEqualStrings(case_entry.want, rendered);
    }

    // Render an empty config as the empty string, as upstream's loop does.
    var none: NumaConfig = .empty(testing.allocator);
    defer none.deinit();
    const empty_str = try none.toString(testing.allocator);
    defer testing.allocator.free(empty_str);
    try testing.expectEqualStrings("", empty_str);
}

test "insertSorted stays fast on an ascending node, not quadratic" {
    // Build a node the way a `lo-hi` range element does -- ascending, at upstream's own
    // MaxIndices bound. A front-scanning insert makes this ~5e11 comparisons; the append
    // fast path makes it linear. The assertion is the CONTENTS; the point of the case is
    // that it completes at all, which a quadratic insert does not within a test run.
    const n = 1 << 20;
    var cfg: NumaConfig = .empty(testing.allocator);
    defer cfg.deinit();
    for (0..n) |cpu| try testing.expect(try cfg.addCpuToNode(0, cpu));

    try testing.expectEqual(@as(usize, n), cfg.numCpus());
    try testing.expectEqual(@as(usize, 1), cfg.numNodes());
    const cpus = cfg.nodes.items[0].items;
    try testing.expectEqual(@as(usize, 0), cpus[0]);
    try testing.expectEqual(@as(usize, n - 1), cpus[n - 1]);

    // Insert out of order too, so the binary-search path is exercised and the list stays
    // ascending and unique -- which is what toString's run-collapsing depends on.
    var mixed: NumaConfig = .empty(testing.allocator);
    defer mixed.deinit();
    for ([_]usize{ 9, 3, 7, 1, 3, 5 }) |cpu| _ = try mixed.addCpuToNode(0, cpu);
    try testing.expectEqualSlices(usize, &.{ 1, 3, 5, 7, 9 }, mixed.nodes.items[0].items);
}

test "suggestsBindingThreads: custom affinity binds; a single node never does" {
    // bind always for user-set affinity
    var custom: NumaConfig = .empty(testing.allocator);
    defer custom.deinit();
    for (0..4) |c| try testing.expect(try custom.addCpuToNode(0, c));
    custom.custom_affinity = true;
    try testing.expect(custom.suggestsBindingThreads(1)); // let custom affinity override the <=1 rule

    // build a system-style single node of 4 cpus
    var sys: NumaConfig = .empty(testing.allocator);
    defer sys.deinit();
    for (0..4) |c| _ = try sys.addCpuToNode(0, c);
    try testing.expect(!sys.suggestsBindingThreads(1)); // never bind a single thread
    try testing.expect(!sys.suggestsBindingThreads(4));
    // Upstream ends the rule with `&& nodes.size() > 1` (numa.h:793): with ONE node there
    // is nothing to distribute across, so binding is never suggested at any thread count.
    try testing.expect(!sys.suggestsBindingThreads(5));
    try testing.expect(!sys.suggestsBindingThreads(64));
}

test "distributeThreads: single node -> all node 0" {
    var cfg: NumaConfig = .empty(testing.allocator);
    defer cfg.deinit();
    for (0..4) |c| _ = try cfg.addCpuToNode(0, c);
    const ns = try cfg.distributeThreads(testing.allocator, 5);
    defer testing.allocator.free(ns);
    try testing.expectEqualSlices(usize, &.{ 0, 0, 0, 0, 0 }, ns);
}

test "distributeThreads: multi-node places every thread and favors the larger node" {
    var cfg: NumaConfig = .empty(testing.allocator);
    defer cfg.deinit();
    for (0..2) |c| _ = try cfg.addCpuToNode(0, c); // build node0: 2 cpus
    for (2..6) |c| _ = try cfg.addCpuToNode(1, c); // build node1: 4 cpus

    const ns = try cfg.distributeThreads(testing.allocator, 6);
    defer testing.allocator.free(ns);
    try testing.expectEqual(@as(usize, 6), ns.len);
    var n0: usize = 0;
    var n1: usize = 0;
    for (ns) |n| {
        try testing.expect(n < 2);
        if (n == 0) n0 += 1 else n1 += 1;
    }
    try testing.expectEqual(@as(usize, 6), n0 + n1);
    try testing.expect(n1 > n0); // expect the larger node to take more threads
}

// Gate allocation failures: checkAllAllocationFailures fails each successive
// allocation and asserts every unwind returns error.OutOfMemory leak-free -- covering
// the ArrayList/HashMap growth inside addCpuToNode (reached via fromString) and the
// two-slice distributeThreads, whose errdefer/deinit chains must hold on any partial
// failure. Confirm the container-owned allocations here need no per-item errdefer
// (the state_list gate found a real leak this way).

test "NumaConfig.distributeThreads unwinds leak-free on every allocation failure" {
    const T = struct {
        fn run(a: std.mem.Allocator) !void {
            // Force the alloc path with two nodes.
            var cfg: NumaConfig = .empty(a);
            defer cfg.deinit();
            for (0..2) |c| _ = try cfg.addCpuToNode(0, c);
            for (2..6) |c| _ = try cfg.addCpuToNode(1, c);
            const ns = try cfg.distributeThreads(a, 4);
            a.free(ns);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, T.run, .{});
}

test "numa: suggestsBindingThreads matches upstream's rule" {
    const a = std.testing.allocator;
    var cfg: NumaConfig = .empty(a);
    defer cfg.deinit();

    // Two equal 8-CPU nodes: largest=8, not-small=2.
    // Upstream: (n > 8/2 || n >= 2*4) && nodes>1  ->  binds from n=5.
    // The old `n > largest` rule needed n=9: a whole node's worth, so `auto` never bound.
    for (0..2) |node| {
        var cpu: usize = 0;
        while (cpu < 8) : (cpu += 1) _ = try cfg.addCpuToNode(node, node * 8 + cpu);
    }
    try std.testing.expectEqual(true, cfg.nodes.items.len == 2);

    try std.testing.expectEqual(false, cfg.suggestsBindingThreads(1)); // never bind one
    try std.testing.expectEqual(false, cfg.suggestsBindingThreads(4)); // 4 > 4 is false
    try std.testing.expectEqual(true, cfg.suggestsBindingThreads(5)); // 5 > 4  -> bind
    try std.testing.expectEqual(true, cfg.suggestsBindingThreads(8)); // 8 >= 2*4 -> bind
}

test "numa: a single node never suggests binding" {
    const a = std.testing.allocator;
    var cfg: NumaConfig = .empty(a);
    defer cfg.deinit();
    var cpu: usize = 0;
    while (cpu < 16) : (cpu += 1) _ = try cfg.addCpuToNode(0, cpu);
    // `&& nodes.size() > 1` -- the guard the old rule lacked entirely.
    try std.testing.expectEqual(false, cfg.suggestsBindingThreads(16));
}
