// Parse the "NumaPolicy" option string into a NumaConfig.
//
// Own the reader for the user-facing topology string ("a-b,c:d-e") and nothing else: the
// data structure, the system topology and the thread distribution stay in config.zig, so
// this file imports that one and nothing imports it back.
//
// Follow upstream's `from_string` + `indices_from_shortened_string` + `str_to_size_t`
// (numa.h, misc.cpp) shape for shape. The three disagree with a naive integer parse on
// more than the happy path -- a malformed element is dropped rather than fatal, a numeric
// prefix followed by whitespace is a value, and a repeated CPU rejects the whole string --
// so keeping the structure recognisable is what lets the two be read side by side.

const std = @import("std");

const config = @import("config.zig");
const NumaConfig = config.NumaConfig;

/// Parse a "NumaPolicy" string: nodes separated by ':', each a comma list of
/// CPU indices or ranges, e.g. "0-3,8:4-7" -> node0 {0,1,2,3,8}, node1 {4,5,6,7}.
///
/// Port upstream's `from_string` + `indices_from_shortened_string` (numa.h) shape for
/// shape, because the two disagree on more than the happy path:
///   * a MALFORMED element is skipped, not fatal -- "0,x,2" is node {0,2};
///   * a node string that yields no index leaves the node index unadvanced;
///   * a repeated CPU (`addCpuToNode` false), or one `system` does not hold, rejects the
///     whole string: no thread could run on it (upstream 42688830e);
///   * parsing nothing at all (no node advanced) rejects it too.
pub fn parse(allocator: std.mem.Allocator, s: []const u8, system: *const NumaConfig) error{ OutOfMemory, BadNuma }!NumaConfig {
    var cfg: NumaConfig = .empty(allocator);
    errdefer cfg.deinit();

    var node: usize = 0;
    var node_it = std.mem.splitScalar(u8, s, ':');
    while (node_it.next()) |node_str| {
        var any = false;
        var indices: Indices = .init(node_str);
        while (indices.next()) |cpu| {
            if (!system.isCpuAssigned(cpu) or !try cfg.addCpuToNode(node, cpu)) return error.BadNuma;
            any = true;
        }
        if (any) node += 1;
    }
    if (node == 0) return error.BadNuma; // parsed no node at all
    cfg.custom_affinity = true;
    return cfg;
}

/// Walk the indices a comma list names. Port `indices_from_shortened_string`: read each element
/// as one index or a `lo-hi` range, and DROP any element that does not parse instead of failing
/// the string. The kernel writes its CPU and node lists the same way (system.zig).
pub const Indices = struct {
    elements: std.mem.SplitIterator(u8, .scalar),
    index: usize = 0,
    left: usize = 0,

    /// Bound one range element, as upstream does verbatim ("prevent oom"). Without it
    /// `NumaPolicy 0-99999999999` walks 1e11 indices and the engine never answers.
    const max_indices: usize = 1 << 20;

    pub fn init(list: []const u8) Indices {
        return .{ .elements = std.mem.splitScalar(u8, list, ',') };
    }

    pub fn next(self: *Indices) ?usize {
        while (self.left == 0) self.open(self.elements.next() orelse return null);
        defer {
            self.index +%= 1; // a range may end at the last index there is
            self.left -= 1;
        }
        return self.index;
    }

    /// Point at the indices ELEMENT names, or leave none.
    fn open(self: *Indices, element: []const u8) void {
        // Split on '-' the way upstream does: exactly one part is a lone index, exactly
        // two a range, and anything else ("1-2-3") is dropped.
        var part_it = std.mem.splitScalar(u8, element, '-');
        const first = part_it.next().?;
        const last = part_it.next() orelse first;
        if (part_it.next() != null) return;

        const lo = strToSizeT(first) orelse return;
        const hi = strToSizeT(last) orelse return;
        // Compare with wrapping subtraction, as the C unsigned expression does: a
        // reversed range wraps past max_indices and is dropped, not an error.
        if (hi -% lo >= max_indices) return;
        self.index = lo;
        self.left = hi - lo + 1;
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn isSpaceByte(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == 0x0b or b == 0x0c or b == '\r';
}

fn strToSizeT(s: []const u8) ?usize {
    if (s.len == 0 or s[0] == '-') return null;

    var i: usize = 0;
    while (i < s.len and isSpaceByte(s[i])) i += 1;

    var negate = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        negate = s[i] == '-';
        i += 1;
    }

    var value: usize = 0;
    var digits: usize = 0;
    var overflow = false;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        digits += 1;
        const mul = @mulWithOverflow(value, 10);
        const add = @addWithOverflow(mul[0], s[i] - '0');
        if (mul[1] != 0 or add[1] != 0) overflow = true;
        value = add[0];
    }

    if (overflow) return null; // ERANGE
    // No digit converted: endptr stays at the original start, so test s[0], not s[i].
    const end = if (digits == 0) 0 else i;
    if (end < s.len and !isSpaceByte(s[end])) return null;
    if (digits == 0) return 0;

    return if (negate) 0 -% value else value;
}

/// Parse against a system of sixteen CPUs, 0-15, so no case depends on the host's own.
fn parseOnSixteen(allocator: std.mem.Allocator, s: []const u8) !NumaConfig {
    var system: NumaConfig = .empty(testing.allocator);
    defer system.deinit();
    for (0..16) |cpu| try testing.expect(try system.addCpuToNode(0, cpu));
    return parse(allocator, s, &system);
}

test "parse refuses a cpu the system does not have" {
    // The whole string goes, whichever node or element names the absent CPU.
    for ([_][]const u8{ "16", "0-3:65535", "0-16", "0-3,16:4-7", "18446744073709551615" }) |bad|
        try testing.expectError(error.BadNuma, parseOnSixteen(testing.allocator, bad));
    var last = try parseOnSixteen(testing.allocator, "15");
    defer last.deinit();
    try testing.expectEqualSlices(usize, &.{15}, last.nodes.items[0].items);
}

test "parse parses ranges and lists into ordered nodes" {
    var cfg = try parseOnSixteen(testing.allocator, "0-3,8:4-7");
    defer cfg.deinit();

    try testing.expectEqual(@as(usize, 2), cfg.numNodes());
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 8 }, cfg.nodes.items[0].items);
    try testing.expectEqualSlices(usize, &.{ 4, 5, 6, 7 }, cfg.nodes.items[1].items);
    try testing.expectEqual(@as(usize, 9), cfg.numCpus());
    try testing.expect(cfg.custom_affinity);
}

test "parse skips empty node segments without advancing the node index" {
    var cfg = try parseOnSixteen(testing.allocator, "0-1::2-3");
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 2), cfg.numNodes());
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, cfg.nodes.items[0].items);
    try testing.expectEqualSlices(usize, &.{ 2, 3 }, cfg.nodes.items[1].items);
}

test "strToSizeT reproduces strtoull, including the no-conversion endptr rule" {
    // Plain, and the trailing whitespace b4ea9205 allowed (the sysfs "\n" shape).
    try testing.expectEqual(@as(?usize, 7), strToSizeT("7"));
    try testing.expectEqual(@as(?usize, 7), strToSizeT("7 "));
    try testing.expectEqual(@as(?usize, 7), strToSizeT("7\n"));
    try testing.expectEqual(@as(?usize, 7), strToSizeT(" 7"));
    try testing.expectEqual(@as(?usize, 7), strToSizeT("+7"));
    // A numeric prefix followed by whitespace is the value; followed by anything else it
    // is a reject -- this is the pair the old parseInt call collapsed into one reject.
    try testing.expectEqual(@as(?usize, 7), strToSizeT("7 8"));
    try testing.expectEqual(@as(?usize, null), strToSizeT("7x"));
    // No conversion: endptr stays at byte 0, so the accept test reads s[0].
    try testing.expectEqual(@as(?usize, 0), strToSizeT(" x"));
    try testing.expectEqual(@as(?usize, null), strToSizeT("x"));
    // Rejected up front, before strtoull ever runs.
    try testing.expectEqual(@as(?usize, null), strToSizeT(""));
    try testing.expectEqual(@as(?usize, null), strToSizeT("-5"));
    // Overflow is ERANGE.
    try testing.expectEqual(@as(?usize, null), strToSizeT("99999999999999999999999"));
}

test "parse drops a malformed element instead of failing the whole string" {
    // Upstream keeps parsing past an element str_to_size_t rejects.
    var cfg = try parseOnSixteen(testing.allocator, "0,x,2");
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 1), cfg.numNodes());
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, cfg.nodes.items[0].items);

    // Interior whitespace: upstream reads the numeric prefix, so "0 1" is 0.
    var interior = try parseOnSixteen(testing.allocator, "0 1,2");
    defer interior.deinit();
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, interior.nodes.items[0].items);

    // Three or more '-' parts is neither an index nor a range: dropped.
    var three = try parseOnSixteen(testing.allocator, "0,1-2-3");
    defer three.deinit();
    try testing.expectEqualSlices(usize, &.{0}, three.nodes.items[0].items);
}

test "parse rejects a repeated cpu, an all-malformed string, and a reversed range" {
    // A repeat is fatal even onto the same node (upstream's is_cpu_assigned test).
    try testing.expectError(error.BadNuma, parseOnSixteen(testing.allocator, "0,0"));
    // Nothing parsed at all -> no node advanced -> reject.
    try testing.expectError(error.BadNuma, parseOnSixteen(testing.allocator, "x"));
    try testing.expectError(error.BadNuma, parseOnSixteen(testing.allocator, "1-2-3"));
    // hi < lo wraps past max_indices, so the element is dropped and nothing is parsed.
    try testing.expectError(error.BadNuma, parseOnSixteen(testing.allocator, "3-0"));
}

test "parse bounds a huge range instead of walking it" {
    // Upstream's `constexpr usize MaxIndices = 1 << 20;  // prevent oom`. Without it this
    // call walks 1e11 indices and never returns -- the engine stops answering `isready`.
    try testing.expectError(error.BadNuma, parseOnSixteen(testing.allocator, "0-99999999999"));
    // The bound is on the SPAN, so a large-but-in-range window still parses.
    var system: NumaConfig = .empty(testing.allocator);
    defer system.deinit();
    for (1000000..1000004) |cpu| try testing.expect(try system.addCpuToNode(0, cpu));
    var ok = try parse(testing.allocator, "1000000-1000003", &system);
    defer ok.deinit();
    try testing.expectEqualSlices(usize, &.{ 1000000, 1000001, 1000002, 1000003 }, ok.nodes.items[0].items);
}

test "parse rejects malformed input" {
    try testing.expectError(error.BadNuma, parseOnSixteen(testing.allocator, "3-1")); // reject hi<lo
    try testing.expectError(error.BadNuma, parseOnSixteen(testing.allocator, "x"));
}

test "parse unwinds leak-free on every allocation failure" {
    const T = struct {
        fn run(a: std.mem.Allocator) !void {
            var cfg = try parseOnSixteen(a, "0-3,8:4-7");
            cfg.deinit();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, T.run, .{});
}
