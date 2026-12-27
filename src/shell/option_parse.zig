// Parse UCI option strings, split out of option.zig. Provide case-insensitive
// name compare, the setoption parser (allocating + wrapper forms), and the
// int/whitespace helpers plus the OOM-unwind gate.
// Depend only on std -- no OptionsModel and no global state -- so the
// model/facade side imports this leaf without a cycle.

const std = @import("std");

pub const ParsedSetOption = struct {
    name: ?[]u8,
    value: ?[]u8,
};

pub fn caseInsensitiveLess(left: []const u8, right: []const u8) bool {
    const limit = @min(left.len, right.len);
    for (0..limit) |index| {
        const lhs = asciiLower(left[index]);
        const rhs = asciiLower(right[index]);
        if (lhs != rhs) {
            return lhs < rhs;
        }
    }

    return left.len < right.len;
}

pub fn parseSetOption(input: []const u8) ParsedSetOption {
    return parseSetOptionAlloc(std.heap.c_allocator, input) catch .{ .name = null, .value = null };
}

fn parseSetOptionAlloc(allocator: std.mem.Allocator, input: []const u8) !ParsedSetOption {
    var token_iter = std.mem.tokenizeAny(u8, input, " \t\r\n");
    _ = token_iter.next(); // "setoption"

    // Consume the next token WITHOUT checking it, exactly as upstream's
    // `OptionsMap::setoption` does: its `is >> token;  // Consume the "name" token`
    // (ucioption.cpp) discards whatever is there. Testing for a literal "name" instead
    // looks tidier and is a different parser -- it makes `setoption Hash value 4` set Hash
    // where upstream reports `No such option: ` (it discarded "Hash", then stopped the name
    // loop at "value" with an empty name), makes `setoption value 4` report an empty name
    // where upstream reports `4`, and rejects `setoption nAmE Hash value 4` which upstream
    // accepts. The blind consume is the behaviour, not an oversight to correct.
    _ = token_iter.next();

    var name: std.ArrayList(u8) = .empty;
    defer name.deinit(allocator);

    while (token_iter.next()) |token| {
        // Case-sensitive, and checked at EVERY name position -- upstream's name loop runs
        // `while (is >> token && token != "value")`.
        if (std.mem.eql(u8, token, "value")) break;
        if (name.items.len != 0) {
            try name.append(allocator, ' ');
        }
        try name.appendSlice(allocator, token);
    }

    // Take the rest of the line as it stands, a further "value" and every run of blanks
    // inside it included: a path may hold either (upstream 93ac7fd5f).
    const value = trimAsciiWhitespace(token_iter.rest());

    // Allocate both result strings; if the second fails, the first must be freed
    // (it isn't owned by anything yet) -- else it leaks on OOM.
    const name_c = try allocCString(allocator, name.items);
    errdefer if (name_c) |n| allocator.free(n);
    const value_c = try allocCString(allocator, value);
    return .{ .name = name_c, .value = value_c };
}

pub fn parseSignedInt(input: []const u8) ?i32 {
    const trimmed = trimAsciiWhitespace(input);
    return std.fmt.parseInt(i32, trimmed, 10) catch null;
}

/// Copy `value` into an owned slice; injecting the allocator makes the parsers' OOM
/// paths reachable by checkAllAllocationFailures.
fn allocCString(allocator: std.mem.Allocator, value: []const u8) !?[]u8 {
    return try allocator.dupe(u8, value);
}

fn trimAsciiWhitespace(input: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = input.len;
    while (start < end and isSpaceByte(input[start])) : (start += 1) {}
    while (end > start and isSpaceByte(input[end - 1])) {
        end -= 1;
    }
    return input[start..end];
}

fn asciiLower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + ('a' - 'A') else byte;
}

fn isSpaceByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0b or byte == 0x0c;
}

pub fn nameEquals(left: []const u8, right: []const u8) bool {
    return !caseInsensitiveLess(left, right) and !caseInsensitiveLess(right, left);
}

// Note the pure UCI parsers now take an injected allocator (was a hardcoded
// std.heap.c_allocator), so their OOM paths are testable. Each builds ArrayList
// scratch (freed via defer) then allocCStrings the result -- gate every allocation
// failure and free the result with the same allocator.
test "parseSetOptionAlloc unwinds leak-free on every allocation failure" {
    const T = struct {
        fn run(a: std.mem.Allocator) !void {
            const parsed = try parseSetOptionAlloc(a, "name Threads value 8");
            if (parsed.name) |n| a.free(n);
            if (parsed.value) |v| a.free(v);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, T.run, .{});
}

test {
    @import("std").testing.refAllDecls(@This());
}

test "parseSetOption keeps the blanks inside a value and drops those around it" {
    const parsed = parseSetOption("setoption name  Debug   Log File value  a  b \t c value d \t\r");
    defer freeCStr(parsed.name);
    defer freeCStr(parsed.value);
    try testing.expectEqualStrings("Debug Log File", parsed.name.?);
    try testing.expectEqualStrings("a  b \t c value d", parsed.value.?);
}

// ---- property fuzz--------------------------------------------------
// Treat the pure UCI parsers as the most fuzz-appropriate surface in the engine (a
// tokenizer bolted to a validator). Until coverage-guided `-ffuzz` is wired,
// hammer them with these PRNG property tests on random + adversarial input
// and assert the only universal invariant: no crash / no UB, and results freed.

const testing = std.testing;

fn freeCStr(p: ?[]u8) void {
    if (p) |slice| std.heap.c_allocator.free(slice);
}

test "fuzz: parseSetOption survives random and adversarial input" {
    var prng: std.Random.DefaultPrng = .init(0xF00D_CAFE);
    const rand = prng.random();
    var buf: [160]u8 = undefined;
    for (0..20000) |_| {
        const len = rand.uintLessThan(usize, buf.len + 1);
        for (buf[0..len]) |*b| b.* = rand.int(u8);
        const parsed = parseSetOption(buf[0..len]);
        freeCStr(parsed.name);
        freeCStr(parsed.value);
    }
    const cases = [_][]const u8{
        "",                                                      "setoption",
        "setoption name",                                        "setoption name  value ",
        "setoption value x name y",                              "setoption name value",
        "\x00\xff\x00",                                          "   \t\r\n  ",
        "setoption name Hash value 999999999999999999999999999", "setoption name " ++ @as([300]u8, @splat('A')) ++ " value " ++ @as([300]u8, @splat('B')),
    };
    for (cases) |case| {
        const parsed = parseSetOption(case);
        freeCStr(parsed.name);
        freeCStr(parsed.value);
    }
}

test "fuzz: caseInsensitiveLess is a strict weak ordering" {
    var prng: std.Random.DefaultPrng = .init(0x1234_5678);
    const rand = prng.random();
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    for (0..50000) |_| {
        const la = rand.uintLessThan(usize, a.len + 1);
        const lb = rand.uintLessThan(usize, b.len + 1);
        for (a[0..la]) |*x| x.* = rand.int(u8);
        for (b[0..lb]) |*x| x.* = rand.int(u8);
        const sa = a[0..la];
        const sb = b[0..lb];
        // Assert irreflexivity: never a < a
        try testing.expect(!caseInsensitiveLess(sa, sa));
        // Assert asymmetry: not both a < b and b < a
        try testing.expect(!(caseInsensitiveLess(sa, sb) and caseInsensitiveLess(sb, sa)));
    }
}
