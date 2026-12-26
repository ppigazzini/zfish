//! Assert that a KNOWN-BAD tablebase file still stops the engine, with the file's name.
//!
//! EVERY OTHER GATE IN THIS TREE MEASURES THE ENGINE COMPUTING THE RIGHT ANSWER FROM
//! WELL-FORMED INPUT. `signature` is the anchor and it stays green with every parser bound in
//! this file reverted, because the bench reads no file the engine did not ship with. The fuzz
//! targets (src/platform/syzygy/fuzz_targets.zig) look for input that is bad in a way nobody
//! has described yet -- a different job, on a nightly budget, and explicitly not a merge gate.
//! Neither asks whether a file that was refused yesterday is refused today, so nothing did:
//! the whole of decode_header.zig's refusal set, table_load.zig's region carving and
//! decode.zig's two probe-time bounds were pinned by unit tests on the DECODER and by nothing
//! at all on the shipped loader. A unit test that calls setSizes directly cannot see a loader
//! that stopped calling it.
//!
//! WHAT A REFUSAL MEANS HERE, and all three parts are checked on every fixture:
//!
//!   * stderr names the file. The user put it in SyzygyPath, so the engine says which one it is;
//!   * the process exits 1 -- not 0, not a signal, not a Zig panic -- and sends no bestmove. It is
//!     awaited with stdin still open, so an exit on end-of-input cannot pass for a refusal;
//!   * it does not hang. A cyclic btree is a HANG rather than a crash, which is the one failure
//!     class a crash-oriented fuzzer reports as a timeout instead of a bug -- so the search is
//!     bounded and a wedge fails the run through the aggregate's own timeout.
//!
//! THE CONTROL IS THE SAME TABLE UNTOUCHED, and it has to answer: an engine that refused every
//! table, or died at `go`, would otherwise pass the whole battery.
//!
//! THE BATTERY IS A MUTATION OF A REAL TABLE, NOT A CRAFTED BLOB, and that is what keeps it
//! from rotting. An 80-byte hand-built file reaches the header parse and stops; a real table
//! mutated in one byte reaches the block walk, the symbol decode and the btree descent, which
//! is where the bounds that matter live. The edits are a committed LIST rather than a seed,
//! because a seed reproduces the harness and a byte list reproduces the defect.
//!
//! A VALUE THE FORMAT CANNOT CONTRADICT IS OUT OF SCOPE. The Syzygy format records nothing that
//! says which value was meant, so a mutated `lowestSym` that still describes a table is not
//! refused. The fuzz targets hold that such a file stays inside the arrays.

const std = @import("std");
const Io = std.Io;
const run = @import("run.zig");
const session = @import("session.zig");

const Interactive = session.Interactive;
const runSearch = session.runSearch;
const wellFormedMove = session.wellFormedMove;
const fail = run.fail;

/// Name the working directory the fixtures are written into, relative to the harness cwd
/// (resources/). Kept out of syzygy/ so a mutated table can never be mistaken for a fetched one.
const fixture_dir = "malformed-fixtures";
const stderr_file = "stderr.txt";

/// Probe one 3-man position per stem, so the mutated table is the one the search actually reads.
const Stem = struct {
    name: []const u8,
    fen: []const u8,
};

const stems = [_]Stem{
    .{ .name = "KQvK", .fen = "4k3/8/8/8/8/8/8/3QK3 w - - 0 1" },
    .{ .name = "KRvK", .fen = "4k3/8/8/8/8/8/8/3RK3 w - - 0 1" },
};

/// Meet the table in the search instead of at the root: no table holds these four men, so a
/// search thread opens KQvK's when the queen takes the rook.
const worker_fen = "4k2r/8/8/8/8/8/8/3QK3 w - - 0 1";

/// One fixture: a stem, a name, and the byte edits to apply to a copy of its .rtbw.
///
/// Offsets are into the REAL table, so they land on whatever field lives there -- which is the
/// point. Naming a field would make this a claim about the format that the next format change
/// falsifies silently; naming an offset makes it a claim about the engine, which is what is
/// being gated. The `why` text records what the edit was AIMED at when it was written.
const Fixture = struct {
    name: []const u8,
    stem: []const u8,
    edits: []const [2]u32 = &.{}, // {offset, value}
    /// Drop this many bytes from the end, or null to leave nothing.
    cut: ?usize = 0,
    /// Probe `worker_fen` on four threads instead of the stem's own position on one.
    worker: bool = false,
    why: []const u8,
};

/// Both 3-man stems are pawnless split WDL tables and share one header layout, DERIVED by
/// walking table_load.set() rather than assumed -- the first version of this file guessed and
/// negative_control.sh caught every header fixture landing on the piece list instead, green:
///
///   0..3   magic 71 E8 23 5D          4      flags: Split=1, HasPawns=0
///   5      order nibbles              6..8   the three piece nibbles
///   9      -> 10 after `pos += pos & 1`
///   10     side 0 PairsData flags = 0x80, SINGLE VALUE -- two bytes and done
///   12     side 1 PairsData flags = 0    13   sizeof_block log    14  span log
///   15     padding                       16..19  blocks_num (u32)
///   20     max_sym_len                   21   min_sym_len
///
/// So the compressed PairsData -- the one with every bound worth gating -- is side 1, at 12.
/// Re-derive these if the corpus or the format changes; the `why` text says what each aims at,
/// and negative_control.sh's `parity-malformed` row is what proves they still land.
const fixtures = [_]Fixture{
    .{
        .name = "block-shift",
        .stem = "KQvK",
        .edits = &.{.{ 13, 200 }},
        .why = "sizeof_block log >= 64 -- a raw file byte used as a shift width",
    },
    .{
        .name = "span-shift",
        .stem = "KQvK",
        .edits = &.{.{ 14, 255 }},
        .why = "span log >= 64 -- the same shift width, one field along",
    },
    .{
        .name = "symlen-inverted",
        .stem = "KQvK",
        .edits = &.{ .{ 20, 1 }, .{ 21, 9 } },
        .why = "max_sym_len < min_sym_len -- underflows the u8 subtraction sizing base64",
    },
    .{
        .name = "symlen-zero",
        .stem = "KQvK",
        .edits = &.{.{ 21, 0 }},
        .why = "min_sym_len == 0 -- makes the k == 0 right-pad shift exactly 64",
    },
    .{
        .name = "symlen-oversized",
        .stem = "KQvK",
        .edits = &.{.{ 20, 70 }},
        .why = "max_sym_len >= 64 -- drives the right-pad shift width negative",
    },
    .{
        .name = "blocks-overflow",
        .stem = "KQvK",
        .edits = &.{ .{ 15, 1 }, .{ 16, 0xFF }, .{ 17, 0xFF }, .{ 18, 0xFF }, .{ 19, 0xFF } },
        .why = "blocks_num = u32 max, padding = 1 -- blocks_num + padding must not wrap",
    },
    // Deep mutations. These reach past the header into the btree and the compressed payload,
    // where the bound is decode.zig's probe-time symbol test and its btree-descent variant.
    .{
        .name = "btree-and-payload",
        .stem = "KQvK",
        .edits = &.{ .{ 35, 189 }, .{ 66, 15 }, .{ 108, 212 }, .{ 144, 1 } },
        .why = "btree children and stream bytes -- the decoded symbol must stay in the alphabet",
    },
    .{
        .name = "cyclic-btree",
        .stem = "KRvK",
        .edits = &.{ .{ 53, 183 }, .{ 100, 132 }, .{ 119, 76 }, .{ 183, 198 } },
        .why = "a btree that closes a loop -- a HANG, not a crash, unless symlen must shrink",
    },
    .{
        .name = "sparse-block",
        .stem = "KRvK",
        .edits = &.{ .{ 29, 250 }, .{ 32, 220 }, .{ 65, 158 }, .{ 109, 40 } },
        .why = "sparse-index block field -- the walk must not leave blockLength[]",
    },
    // Whole-file shapes the outer loader owns rather than the header parse.
    .{
        .name = "bad-magic",
        .stem = "KQvK",
        .edits = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 } },
        .why = "the one field the format DOES let a reader check",
    },
    .{
        .name = "worker-refusal",
        .stem = "KQvK",
        .edits = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 } },
        .worker = true,
        .why = "the same file, opened by a search thread while the others run",
    },
    .{ .name = "cut-by-one", .stem = "KQvK", .cut = 1, .why = "an interrupted download" },
    .{ .name = "empty", .stem = "KQvK", .cut = null, .why = "a file with nothing in it is there, not missing" },
};

/// One crafted pair: a whole `.rtbw` and `.rtbz`, written verbatim.
///
/// THE ONE EXCEPTION TO "MUTATE A REAL TABLE", and it is bounded by what it exists for. A
/// symmetric table with pawns is not in the 3-man corpus CI fetches, and the defect below is a
/// HEADER contradiction -- the side-to-move flag of a file that no position can ever be probed
/// against -- so a file that is nothing but a valid header reaches it. Each sub-table is
/// single-valued, which is what lets 80 bytes load at all: no btree, no blocks, no payload.
const Crafted = struct {
    name: []const u8,
    stem: []const u8,
    fen: []const u8,
    wdl: []const u8,
    dtz: []const u8,
    why: []const u8,
};

/// KPvKP's own first 30 bytes of each file: magic, the flags byte (HasPawns, not Split -- the
/// table is symmetric), and four files of order and piece nibbles, word-aligned.
const kpvkp_wdl_header = [30]u8{
    0x71, 0xe8, 0x23, 0x5d, 0x42, 0x33, 0x22, 0x11, 0x99, 0x66, 0xee, 0x33, 0x11, 0x11, 0x99,
    0x66, 0xee, 0x22, 0x11, 0x11, 0x99, 0xee, 0x66, 0x33, 0x22, 0x11, 0x99, 0xee, 0x66, 0x00,
};
const kpvkp_dtz_header = [30]u8{
    0xd7, 0x66, 0x0c, 0xa5, 0x42, 0x01, 0x03, 0x01, 0x09, 0x06, 0x0e, 0x03, 0x02, 0x01, 0x09,
    0x06, 0x0e, 0x03, 0x01, 0x01, 0x09, 0x06, 0x0e, 0x03, 0x01, 0x01, 0x09, 0x06, 0x0e, 0x00,
};

/// Pad a crafted file to 80 bytes, the shortest length `size % 64 == 16` admits, after one
/// single-valued sub-table per file: its flags byte, then the stored value.
fn craftedFile(comptime header: [30]u8, comptime flags: u8, comptime value: u8) [80]u8 {
    var b: [80]u8 = @splat(0);
    b[0..30].* = header;
    for (0..4) |f| {
        b[30 + 2 * f] = flags;
        b[31 + 2 * f] = value;
    }
    return b;
}

const crafted = [_]Crafted{
    .{
        .name = "symmetric-dtz-black",
        .stem = "KPvKP",
        .fen = "8/8/8/3p4/8/2K5/3P4/7k w - - 0 1",
        // WDL: won for the side to move everywhere (stored 4 = win), so no pawn move ever
        // keeps the result and the DTZ probe is always reached. DTZ: single-valued and flagged
        // black to move (0x81) on every file.
        .wdl = &craftedFile(kpvkp_wdl_header, 0x80, 4),
        .dtz = &craftedFile(kpvkp_dtz_header, 0x81, 1),
        .why = "a symmetric pawn DTZ table storing black -- probeDtz recursed until the stack ran out",
    },
};

/// Write both files of a crafted pair into the fixture directory.
fn writeCrafted(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, c: Crafted) !void {
    const w = try gpa.print("{s}.rtbw", .{c.stem});
    defer gpa.free(w);
    const z = try gpa.print("{s}.rtbz", .{c.stem});
    defer gpa.free(z);
    try dir.writeFile(io, .{ .sub_path = w, .data = c.wdl });
    try dir.writeFile(io, .{ .sub_path = z, .data = c.dtz });
}

/// Copy `stem`.rtbw out of syzygy/, apply the edits, and write it into the fixture directory.
/// Return false when the source table is absent, which is a SKIP rather than a pass.
fn writeFixture(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, f: Fixture) !bool {
    var src_buf: [64]u8 = undefined;
    const src = try std.mem.print(&src_buf, "syzygy/{s}.rtbw", .{f.stem});
    const bytes = Io.Dir.cwd().readFileAlloc(io, src, gpa, .unlimited) catch return false;
    defer gpa.free(bytes);

    for (f.edits) |e| {
        const off: usize = e[0];
        // An offset past this table is a rig fault, not a finding: the fixture would then test
        // nothing while reporting a pass.
        if (off >= bytes.len)
            fail("malformed: fixture '{s}' edits offset {d} of a {d}-byte {s}.rtbw", .{ f.name, off, bytes.len, f.stem });
        bytes[off] = @intCast(e[1]);
    }

    var dst_buf: [64]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}.rtbw", .{f.stem});
    const kept = if (f.cut) |n| bytes.len - n else 0;
    try dir.writeFile(io, .{ .sub_path = dst, .data = bytes[0..kept] });
    return true;
}

/// Point SyzygyPath at the fixture directory and search `fen`, in a caller-owned script.
///
/// Depth-limited on one thread, on purpose. This gate exists to prove a PARSER refuses a file; a
/// deep search would trade that signal for wall clock.
///
/// On several threads a fixed depth is not one tree: the main thread can finish depth 6 before any
/// thread meets the table, and an engine that never opened it answers, rightly. Bound that search
/// by time, which a refusal ends within milliseconds.
fn searchScript(gpa: std.mem.Allocator, fen: []const u8, threads: usize) ![]u8 {
    const limit = if (threads == 1) "depth 6" else "movetime 10000";
    return gpa.print(
        \\setoption name Threads value {d}
        \\setoption name SyzygyPath value {s}
        \\position fen {s}
        \\go {s}
        \\
    , .{ threads, fixture_dir, fen, limit });
}

/// Drive one bad table: the engine must name the file on stderr and exit 1, with no bestmove.
fn driveRefused(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, bin: []const u8, name: []const u8, why: []const u8, fen: []const u8, threads: usize) !void {
    const script = try searchScript(gpa, fen, threads);
    defer gpa.free(script);

    const log = try dir.createFile(io, stderr_file, .{});
    var s: Interactive = undefined;
    try s.initStderr(io, gpa, bin, .{ .file = log });
    s.send(script);
    const answered = s.fillUntil("\nbestmove");
    const code = s.reap();
    log.close(io);

    if (answered)
        fail("malformed: fixture '{s}' ({s}) was played on -- the engine answered with a bestmove", .{ name, why });
    if (code != 1)
        fail("malformed: fixture '{s}' ({s}) ended with {?d}, expected exit 1 (null is a signal)", .{ name, why, code });

    const said = try dir.readFileAlloc(io, stderr_file, gpa, .unlimited);
    defer gpa.free(said);
    if (std.mem.find(u8, said, "Corrupt tablebase file " ++ fixture_dir ++ "/") == null)
        fail("malformed: fixture '{s}' ({s}) was refused without the file's name", .{ name, why });
}

/// Drive the control, the untouched table: a well-formed bestmove and a clean exit.
fn driveControl(gpa: std.mem.Allocator, io: Io, bin: []const u8, fen: []const u8) !void {
    const script = try searchScript(gpa, fen, 1);
    defer gpa.free(script);
    const o = try runSearch(io, gpa, bin, script);
    if (!o.got_bestmove or !wellFormedMove(o.bestmove()) or !o.exited_clean)
        fail("malformed: the control, an untouched table, did not play -- the refusals above prove nothing", .{});
}

pub fn runMalformed(gpa: std.mem.Allocator, io: Io, bin: []const u8) noreturn {
    const cwd = Io.Dir.cwd();

    // A missing corpus narrows the gate to the crafted family, loudly: the mutations need real
    // tables to mutate, the crafted pairs need none. The run then reports what it skipped rather
    // than an OK over a set it never checked.
    var corpus = true;
    for (stems) |s| {
        var buf: [64]u8 = undefined;
        const p = std.mem.print(&buf, "syzygy/{s}.rtbw", .{s.name}) catch unreachable;
        cwd.access(io, p, .{}) catch {
            corpus = false;
        };
    }

    cwd.deleteTree(io, fixture_dir) catch {};
    cwd.createDirPath(io, fixture_dir) catch
        fail("malformed: could not create {s}/", .{fixture_dir});
    defer cwd.deleteTree(io, fixture_dir) catch {};

    var dir = cwd.openDir(io, fixture_dir, .{}) catch
        fail("malformed: could not open {s}/", .{fixture_dir});
    defer dir.close(io);

    var done: usize = 0;
    if (!corpus) std.debug.print("malformed: the {d} mutated-table fixtures SKIPPED -- no 3-man corpus in syzygy/ (run `zig build tb`)\n", .{fixtures.len});
    for (fixtures) |f| {
        if (!corpus) break;
        // Start each fixture from an empty directory: a table left behind by the previous one
        // would be the one the engine refuses.
        for (stems) |s| {
            var buf: [64]u8 = undefined;
            const p = std.mem.print(&buf, "{s}.rtbw", .{s.name}) catch unreachable;
            dir.deleteFile(io, p) catch {};
        }
        if (!(writeFixture(gpa, io, dir, f) catch
            fail("malformed: fixture '{s}' could not be written", .{f.name})))
            fail("malformed: {s}.rtbw vanished from syzygy/ mid-run", .{f.stem});
        var fen: []const u8 = "";
        for (stems) |s| if (std.mem.eql(u8, s.name, f.stem)) {
            fen = s.fen;
        };
        if (fen.len == 0) fail("malformed: fixture '{s}' names an unknown stem '{s}'", .{ f.name, f.stem });
        driveRefused(gpa, io, dir, bin, f.name, f.why, if (f.worker) worker_fen else fen, if (f.worker) 4 else 1) catch
            fail("malformed: fixture '{s}' ({s}) -- the harness could not drive it", .{ f.name, f.why });
        done += 1;
    }

    if (corpus) {
        const control: Fixture = .{ .name = "control", .stem = stems[0].name, .why = "" };
        const wrote = writeFixture(gpa, io, dir, control) catch false;
        if (!wrote) fail("malformed: the control table could not be written", .{});
        driveControl(gpa, io, bin, stems[0].fen) catch
            fail("malformed: the harness could not drive the control", .{});
    }

    for (crafted) |c| {
        // Alone in the directory, so the pair is the only table the probe can read.
        for (stems) |s| {
            var buf: [64]u8 = undefined;
            const p = std.mem.print(&buf, "{s}.rtbw", .{s.name}) catch unreachable;
            dir.deleteFile(io, p) catch {};
        }
        writeCrafted(gpa, io, dir, c) catch
            fail("malformed: crafted pair '{s}' could not be written", .{c.name});
        driveRefused(gpa, io, dir, bin, c.name, c.why, c.fen, 1) catch
            fail("malformed: crafted pair '{s}' ({s}) -- the harness could not drive it", .{ c.name, c.why });
        done += 1;
    }

    if (!corpus) {
        std.debug.print("malformed: NARROWED ({d} crafted tables refused; the mutated family did not run)\n", .{done});
        std.process.exit(0);
    }
    std.debug.print("malformed: OK ({d} bad tables, each one named and exit 1; the untouched table plays)\n", .{done});
    std.process.exit(0);
}
