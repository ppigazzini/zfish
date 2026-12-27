//! arch_edges: hold each declared module edge to the two rules the compiler does not.
//!
//! An edge in `build/modules.zig` is a permission to import. It must point to the same
//! zone or to one below it, in the order shell, platform, engine. And some file of the
//! module must use it: an unused one lets a stray `@import` compile with nobody asked. An
//! import bound to a private name that the file never mentions again is not a use.
//!
//! Split from arch_report.zig on the 500-line lint. That file parses the build files and
//! hands the edges here.

const std = @import("std");
const Graph = @import("arch_graph.zig").Graph;

/// One `addImport`, by module index into the graph arch_report built.
pub const Edge = struct {
    from: usize,
    to: usize,
    /// The name the importing file spells, which the table keeps apart from the target.
    name: []const u8,
};

/// Order the zones from the bottom. A module outside `src/` belongs to none.
fn zoneRank(path: []const u8) ?u8 {
    if (std.mem.startsWith(u8, path, "src/engine/")) return 0;
    if (std.mem.startsWith(u8, path, "src/platform/")) return 1;
    if (std.mem.startsWith(u8, path, "src/shell/")) return 2;
    return null;
}

fn isComment(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//");
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Say whether BODY names WORD on a code line other than OWN, which is a slice of it.
fn namesElsewhere(body: []const u8, own: []const u8, word: []const u8) bool {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (line.ptr == own.ptr or isComment(line)) continue;
        var from: usize = 0;
        while (std.mem.findPos(u8, line, from, word)) |at| {
            from = at + word.len;
            const starts = at == 0 or !isWordByte(line[at - 1]);
            if (starts and (from == line.len or !isWordByte(line[from]))) return true;
        }
    }
    return false;
}

/// Return the name a private `const NAME = ...` line binds, null for any other line.
fn privateName(line: []const u8) ?[]const u8 {
    const key = "const ";
    const text = std.mem.trimStart(u8, line, " ");
    if (!std.mem.startsWith(u8, text, key)) return null;
    var end = key.len;
    while (end < text.len and isWordByte(text[end])) end += 1;
    return text[key.len..end];
}

/// Say whether BODY imports NAME and uses what it imported.
fn usesName(body: []const u8, name: []const u8) bool {
    const key = "@import(\"";
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (isComment(line)) continue;
        var rest = line;
        while (std.mem.find(u8, rest, key)) |at| {
            rest = rest[at + key.len ..];
            const end = std.mem.findScalar(u8, rest, '"') orelse break;
            if (!std.mem.eql(u8, rest[0..end], name)) continue;
            const bound = privateName(line) orelse return true;
            if (namesElsewhere(body, line, bound)) return true;
        }
    }
    return false;
}

/// Print each edge that breaks a rule and return how many do. `paths` holds the root file
/// of each module, empty for one that has none; `bodies` holds the text of each file of
/// `files`. A module is its root and every file the root reaches by a relative import.
pub fn check(
    gpa: std.mem.Allocator,
    modules: *const Graph,
    paths: []const []const u8,
    edges: []const Edge,
    files: *const Graph,
    bodies: []const []const u8,
) !usize {
    var broken: usize = 0;
    const seen = try gpa.alloc(bool, files.names.len);
    defer gpa.free(seen);
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(gpa);

    for (edges) |edge| {
        const from = modules.names[edge.from];
        const to = modules.names[edge.to];
        const low = zoneRank(paths[edge.from]);
        const high = zoneRank(paths[edge.to]);
        if (low != null and high != null and low.? < high.?) {
            std.debug.print("    UPWARD: {s} ({s}) may import {s} ({s})\n", .{ from, paths[edge.from], to, paths[edge.to] });
            broken += 1;
        }

        const root = files.idx(paths[edge.from]) orelse continue;
        @memset(seen, false);
        seen[root] = true;
        stack.clearRetainingCapacity();
        try stack.append(gpa, root);
        const used = while (stack.pop()) |f| {
            if (usesName(bodies[f], edge.name)) break true;
            for (files.adj[f].items) |next| if (!seen[next]) {
                seen[next] = true;
                try stack.append(gpa, next);
            };
        } else false;
        if (!used) {
            std.debug.print("    UNUSED: {s} may import {s}, and no file of it uses it\n", .{ from, edge.name });
            broken += 1;
        }
    }
    return broken;
}
