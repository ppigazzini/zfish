//! Load one Syzygy table file and parse its per-(side, file) PairsData records -- Stockfish's
//! `TBTable::MappedFile` construction plus `set` / `set_dtz_map` (tbprobe.cpp).
//!
//! Split from registry.zig on the 500-line lint, along the boundary that file already draws: the
//! registry owns the material-key -> TBTable MAP, built once from the same enumeration as file
//! discovery and holding nothing a file said; this half owns everything read out of a `.rtbw` /
//! `.rtbz`, which is untrusted input from a mirror. That is also the boundary the safety rules
//! follow -- every function here runs once per table, off the probe path, so it can afford
//! `@setRuntimeSafety(true)` and refuse a table, exactly as decode_header.zig does
//! against decode.zig. The dependency runs registry -> table_load; never the reverse.

const std = @import("std");
const builtin = @import("builtin");

const probe = @import("probe.zig");
const decode = @import("decode.zig");
const decode_header = @import("decode_header.zig");
const registry = @import("registry.zig");
const encode = @import("encode.zig");
const board_core = @import("board_core");
const thread_runtime = @import("thread_runtime");

const TBTable = registry.TBTable;
const arena = registry.arena;
const rdU16 = decode.rdU16;
const wdl_magic = registry.wdl_magic;
const dtz_magic = registry.dtz_magic;
const sep_char = registry.sep_char;

const pawn_pt = board_core.pawn_pt;

/// Print the file's name and end the process: a table was named in SyzygyPath and cannot be
/// used. Playing on without it would leave the user believing the engine probes it.
///
/// `_exit`, where upstream calls `exit` (tbprobe.cpp:283). The first probe opens the table, so
/// this may run on a search thread, and `exit` there runs the handlers under the UCI thread and
/// the other workers.
fn refuse(what: []const u8, path: []const u8) noreturn {
    @branchHint(.cold);
    std.debug.print("info string {s} {s}\n", .{ what, path });
    std.c._exit(1);
}

/// Read the table's WDL or DTZ file from the first SyzygyPath dir that has it into a
/// 64-byte-aligned buffer and parse it into `t`. Return the whole file (magic included), or null
/// when no dir has it. A file that is there and cannot be used ends the process (`refuse`). The
/// 64-alignment makes the data-section rounding in `set` match an mmap base. POSIX only (libc
/// open/read); Windows file mapping (a distinct CreateFileMapping path) is not yet implemented, so on
/// Windows this yields null and the probe reports "unavailable" -- the graceful missing-file path.
fn loadFile(t: *TBTable, comptime dtz: bool) ?[]const u8 {
    if (builtin.target.os.tag == .windows) return null;

    const ext = if (dtz) ".rtbz" else ".rtbw";
    const magic = if (dtz) &dtz_magic else &wdl_magic;
    var it = std.mem.splitScalar(u8, registry.searchPath(), sep_char);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        var zbuf: [4097]u8 = undefined;
        const full = std.mem.print(&zbuf, "{s}/{s}{s}\x00", .{ dir, t.stem[0..t.stem_len], ext }) catch continue;
        const path = full[0 .. full.len - 1];
        const z: [*:0]const u8 = @ptrCast(full.ptr);
        // Open close-on-exec (upstream 22dfb404), as std.Io.Dir.openFile already does for the
        // net: a table descriptor lives for the whole process, so anything this engine ever
        // execs would inherit every one of them. Nothing here execs today, which is exactly
        // why the raw std.c.open was the one file handle in the tree without the flag.
        const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) continue;
        defer _ = std.c.close(fd);

        // Read the whole file (glibc has no plain `fstat` symbol, so grow a buffer to EOF).
        var acc: std.ArrayList(u8) = .empty;
        var chunk: [1 << 16]u8 = undefined;
        while (true) {
            const r = std.c.read(fd, &chunk, chunk.len);
            if (r < 0) refuse("Could not read tablebase file", path);
            if (r == 0) break;
            acc.appendSlice(arena(), chunk[0..@intCast(r)]) catch refuse("Could not read tablebase file", path);
        }

        const size = acc.items.len;
        if (size % 64 != 16) refuse("Corrupt tablebase file", path);
        // Over-allocate + hand-align to 64 so base % 64 == 0 (mmap-equivalent).
        const raw = arena().alloc(u8, size + 63) catch refuse("Could not read tablebase file", path);
        const off = (64 - (@intFromPtr(raw.ptr) & 63)) & 63;
        const buf = raw[off .. off + size];
        @memcpy(buf, acc.items);
        if (!std.mem.eql(u8, buf[0..4], magic) or !set(t, dtz, buf)) refuse("Corrupt tablebase file", path);
        return buf;
    }
    return null;
}

// ---- set: parse the file's PairsData records (SF `set`) ---------------------

/// Port SF `set`, generic over WDL/DTZ. `buf` is the whole file (64-aligned base); parsing starts
/// at offset 4 (after the magic). Fill every (side,file) PairsData. For DTZ, `set_dtz_map` reads
/// the value-remap table between the size headers and the sparse indices.
///
/// Return false when the file cannot be parsed within its own length. A `.rtbw`/`.rtbz` is an
/// untrusted external file and `pos` is advanced entirely by values read out of it, so a truncated
/// or hostile table can drive every offset past the end -- which ReleaseFast does not check. The
/// caller must then never publish the table: a half-parsed one left reachable hands the probe
/// empty regions.
/// `pub` for the fuzz target (fuzz_probe.zig), which parses an image into a registered TBTable and
/// publishes it by hand -- reaching the probe without a filesystem. `loadFile` above is the only
/// other caller, and the only one the shipped binary has.
pub fn set(t: *TBTable, comptime dtz: bool, buf: []const u8) bool {
    // Untrusted input, once per table, never on the probe path -- see decode.setSizes.
    @setRuntimeSafety(true);
    const e = t.info();
    var pos: usize = 4; // skip magic
    // Check the byte after the magic, which carries Split(1)/HasPawns(2), against the registry.
    // Both bits restate what the FILENAME already told it, and every group width below is
    // derived from the registry's answer -- so a header that disagrees is not the table this
    // call is about to index, and those widths would be read against the wrong geometry.
    // Upstream asserts both, which a release build compiles out; refuse instead.
    if (pos >= buf.len) return false;
    if (t.has_pawns != (buf[pos] & 2 != 0)) return false;
    if ((t.key != t.key2) != (buf[pos] & 1 != 0)) return false;
    pos += 1;

    // Treat DTZ tables as one-sided; WDL split tables (key != key2) store both sides.
    const sides: usize = if (dtz) 1 else t.sides;
    // Walk the sub-tables the table actually has: all four for a pawnful table, only the
    // first for a pawnless one. `TbFile.all` is the only enumeration of the space.
    const files: []const encode.TbFile = if (t.has_pawns) &encode.TbFile.all else encode.TbFile.all[0..1];
    const pp = t.has_pawns and t.pawn_count[1] != 0;

    for (files) |f| {
        var i: usize = 0;
        while (i < sides) : (i += 1) t.get(dtz, i, f).* = .{};

        var order: [2][2]i32 = undefined;
        if (buf.len - pos < @as(usize, 1) + @intFromBool(pp)) return false;
        order[0][0] = @intCast(buf[pos] & 0xF);
        order[0][1] = if (pp) @intCast(buf[pos + 1] & 0xF) else 0xF;
        order[1][0] = @intCast(buf[pos] >> 4);
        order[1][1] = if (pp) @intCast(buf[pos + 1] >> 4) else 0xF;
        pos += @as(usize, 1) + @intFromBool(pp);

        var k: usize = 0;
        while (k < @as(usize, @intCast(t.piece_count))) : (k += 1) {
            if (pos >= buf.len) return false;
            i = 0;
            while (i < sides) : (i += 1) {
                t.get(dtz, i, f).pieces[k] = if (i != 0) buf[pos] >> 4 else buf[pos] & 0xF;
            }
            pos += 1;
        }
        // A pawnful table LEADS with the lead colour's pawns, and do_probe_table picks that
        // colour straight off `entry->get(0, 0)->pieces[0]` (tbprobe.cpp:1174) -- the one view
        // the probe reads, whichever side or file it is really probing. The nibble is raw file
        // data, so a corrupt table can name a piece that is not a pawn, or a pawn of the colour
        // that has none: the leading group is then EMPTY, and the probe sorts `squares[1..0]`
        // and indexes LeadPawnIdx[0][squares[0]] with a square it never wrote. Refuse the file
        // here, at load, where the answer can still be "no table"; upstream reads the same byte
        // unchecked, its own writer having produced the file.
        if (t.has_pawns and f == .ah and
            t.get(dtz, 0, .ah).pieces[0] != (t.lead_color << 3) | pawn_pt) return false;
        i = 0;
        while (i < sides) : (i += 1) {
            if (!probe.setGroups(t.get(dtz, i, f), e, order[i], f)) return false;
        }
    }

    pos += pos & 1; // word alignment (base is 64-aligned, so pos parity == address parity)

    for (files) |f| {
        for (0..sides) |i| {
            decode_header.setSizes(arena(), t.get(dtz, i, f), buf, &pos) catch return false;
        }
    }

    // Refuse a symmetric DTZ table with pawns that claims to store black to move on any file.
    // doProbeTable maps every position of a symmetric table to stm 0, and the exemption that lets
    // a pawnless one answer either side excludes pawns, so such a file answers CHANGE_STM for
    // BOTH sides: probeDtz's one-ply search then recurses down every quiet line until the stack
    // is gone. Upstream reads the file the same way and segfaults. A real table carries the flag
    // clear -- KPvKP's four files read 0x02 -- because only white to move is stored.
    if (dtz and t.key == t.key2 and t.has_pawns) {
        for (files) |f| if (t.get(true, 0, f).flags & decode.flag_stm != 0) return false;
    }

    if (dtz and !setDtzMap(t, buf, &pos, files)) return false;

    // Carve the three file-backed regions with a bound each. Their sizes come from the header
    // fields parsed above, so each is a promise the file makes about itself; `take` refuses the
    // ones the file cannot keep instead of handing the probe a slice past the end. The widths
    // multiply SATURATINGLY: blocks_num is a full u32 from the file, so an ordinary `*` can wrap
    // usize and turn an absurd promise into a small, satisfiable one. Saturating keeps it absurd,
    // and `take` then rejects it.
    for (files) |f| {
        for (0..sides) |i| {
            const d = t.get(dtz, i, f);
            d.sparse_index = take(buf, &pos, d.sparse_index_size *| @sizeOf(probe.SparseEntry)) orelse
                return false;
        }
    }
    for (files) |f| {
        for (0..sides) |i| {
            const d = t.get(dtz, i, f);
            d.block_length = take(buf, &pos, @as(usize, d.block_length_size) *| 2) orelse
                return false;
        }
    }
    for (files) |f| {
        for (0..sides) |i| {
            pos = (pos + 0x3F) & ~@as(usize, 0x3F); // 64-byte alignment
            const d = t.get(dtz, i, f);
            d.data = takeAtMost(buf, &pos, @as(usize, d.blocks_num) *| d.sizeof_block) orelse
                return false;
        }
    }
    return true;
}

/// Carve `n` bytes out of `buf` at `pos.*`, advancing it, or null if the file is too short. The
/// 64-byte alignment rounding above can push `pos` past the end on a corrupt file, so test the
/// cursor as well as the width.
fn take(buf: []const u8, pos: *usize, n: usize) ?[]const u8 {
    if (pos.* > buf.len or buf.len - pos.* < n) return null;
    const out = buf[pos.*..][0..n];
    pos.* += n;
    return out;
}

/// Carve up to `n` bytes, stopping at the end of the file, or null if the cursor is already past
/// it. The compressed data region is the one region a WELL-FORMED table declares longer than it
/// stores: `blocks_num * sizeof_block` counts whole blocks, and the file holds only the used bytes
/// of the final one -- upstream reads the tail out of the mmap's page padding, which zfish does not
/// have (loadFile allocates exactly `size` bytes). Requiring the full declared width here rejected
/// real 5-man tables and moved tb-cursed's node counts, so bound the region by the file instead;
/// decompressPairs checks each block start against this length before reading it.
fn takeAtMost(buf: []const u8, pos: *usize, n: usize) ?[]const u8 {
    if (pos.* > buf.len) return null;
    const avail = @min(n, buf.len - pos.*);
    const out = buf[pos.*..][0..avail];
    pos.* += n;
    return out;
}

/// Port SF `set_dtz_map`: read the per-file DTZ value-remap tables. `map_idx[i]` records the offset of
/// each of the four WDL-class maps from `dtz_map` (u16 units when Wide, bytes otherwise, +1 as SF).
/// Return false when a map runs past the file. Each map's width is read from the file immediately
/// before it is skipped, so the cursor is entirely file-driven here too.
fn setDtzMap(t: *TBTable, buf: []const u8, pos: *usize, files: []const encode.TbFile) bool {
    @setRuntimeSafety(true); // untrusted input, once per table -- see decode.setSizes
    // Test the cursor on ENTRY, before anything derives a width from it. setSizes word-aligns
    // past the btree (`p += symlen_size & 1`) without demanding that pad byte exist, so a
    // successful parse can leave the cursor exactly one past the end -- deliberately, since
    // requiring the byte would reject a table whose btree ends on the last one, which upstream
    // accepts. Every path out of this function happens to reject such a table anyway, but that
    // is a property of the control flow, not of the value, and the value is what bounds
    // wdl.mapScoreDtz (mcfish cd0b0981).
    if (pos.* > buf.len) return false;
    const map_base = pos.*;
    for (files) |f| {
        const d = t.get(true, 0, f);
        if (d.flags & decode.flag_mapped != 0) {
            if (d.flags & decode.flag_wide != 0) {
                pos.* += pos.* & 1; // word align
                var i: usize = 0;
                while (i < 4) : (i += 1) {
                    if (pos.* + 2 > buf.len) return false;
                    d.map_idx[i] = @intCast((pos.* - map_base) / 2 + 1);
                    pos.* += 2 * @as(usize, rdU16(buf[pos.*..])) + 2;
                }
            } else {
                for (0..4) |i| {
                    if (pos.* >= buf.len) return false;
                    d.map_idx[i] = @intCast(pos.* - map_base + 1);
                    pos.* += @as(usize, buf[pos.*]) + 1;
                }
            }
        }
    }
    pos.* += pos.* & 1; // word align
    if (pos.* > buf.len) return false;
    // Bound the map region by what the cursor actually consumed: wdl.zig indexes it by the
    // map_idx offsets recorded above, which are all inside [map_base, pos.*).
    t.dtz_map = buf[map_base..pos.*];
    return true;
}

/// Serialise the one-time load of every table, as upstream does with a function-local
/// `static std::mutex` shared by both probes (tbprobe.cpp:1271).
var table_load_mutex: thread_runtime.Mutex = .{};

/// Load and publish the WDL or DTZ file of `t`, once. Kept out of line: inlined, it takes
/// registers from the probe.
noinline fn load(t: *TBTable, comptime dtz: bool) bool {
    @branchHint(.cold);
    const ready = if (dtz) &t.dtz_ready else &t.ready;
    table_load_mutex.lock();
    defer table_load_mutex.unlock();
    // Re-check under the lock: another thread may have loaded it while this one waited.
    const base = if (dtz) &t.dtz_base else &t.base;
    if (!@atomicLoad(bool, ready, .monotonic)) {
        base.* = loadFile(t, dtz);
        @atomicStore(bool, ready, true, .release);
    }
    return base.* != null;
}

/// Load + parse lazily on first probe. Return true if the WDL table is usable.
///
/// Publish `ready` with a RELEASE store only after `set()` has filled the PairsData, and read it
/// with ACQUIRE, so a thread taking the fast path either sees no table or sees one fully parsed.
/// Announcing readiness before the load lets a concurrent probe read a null base as "table absent"
/// or walk half-written PairsData. Upstream's mutex plus release-after-set forbids both.
pub fn mapped(t: *TBTable) bool {
    if (@atomicLoad(bool, &t.ready, .acquire)) return t.base != null;
    return load(t, false);
}

/// Load + parse the DTZ (.rtbz) file lazily on first DTZ probe. Same publication order as mapped().
pub fn mappedDtz(t: *TBTable) bool {
    if (@atomicLoad(bool, &t.dtz_ready, .acquire)) return t.dtz_base != null;
    return load(t, true);
}

test {
    std.testing.refAllDecls(@This());
}

/// Build a three-man KPvK entry and the first nine bytes of its `.rtbw`: the magic, the
/// split/has-pawns flags byte, the group order, and one nibble pair per man. Upstream's own file
/// carries `11 66 ee` there -- pawn, king, king -- for both side views.
fn kpvkStub(pieces0: u8) struct { table: TBTable, buf: [64]u8 } {
    var buf: [64]u8 = @splat(0);
    @memcpy(buf[0..4], &wdl_magic);
    buf[4] = 0x03; // Split | HasPawns
    buf[5] = 0x21; // group order
    buf[6] = pieces0;
    buf[7] = 0x66; // K
    buf[8] = 0xEE; // k
    return .{
        .table = .{
            .key = 0,
            // Split: the flags byte above sets it, and set() now refuses a header that
            // disagrees with the entry it was opened for. A real KPvK is split -- one side has
            // the pawn -- so distinct keys are what the file describes. `sides` stays 1 so the
            // stub only has to carry side 0's nine bytes.
            .key2 = 1,
            .piece_count = 3,
            .has_pawns = true,
            .has_unique_pieces = true,
            .pawn_count = .{ 1, 0 },
            .lead_color = 0, // white leads: it is the side with the pawn
            .sides = 1,
        },
        .buf = buf,
    };
}

test "set refuses a pawnful table whose leading piece is not the lead colour's pawn" {
    registry.reset(""); // the arena setSizes allocates from, and the encoding geometry setGroups reads
    // 0x99 is a BLACK pawn where the lead colour is white, so the leading group would be empty
    // and the probe would sort `squares[1..0]` and index LeadPawnIdx[0] with a square it never
    // wrote. One flipped nibble in a downloaded file reaches it.
    var corrupt = kpvkStub(0x99);
    try std.testing.expect(!set(&corrupt.table, false, &corrupt.buf));
    // Refused BEFORE the groups were built, which is what says the leading-piece check fired
    // rather than one of the length checks further down.
    try std.testing.expectEqual(@as(i32, 0), corrupt.table.items[0][0].group_len[0]);

    // The control: upstream's own nibble is accepted and the leading pawn becomes group 0. The
    // parse still fails later -- these 64 bytes carry no symbol tables -- so only the group
    // state distinguishes the two.
    var good = kpvkStub(0x11);
    _ = set(&good.table, false, &good.buf);
    try std.testing.expectEqual(@as(i32, 1), good.table.items[0][0].group_len[0]);
}

/// Build a KPvKP entry -- symmetric (key == key2) and with pawns on both sides -- and a whole
/// `.rtbz` for it: KPvKP's own 30 header bytes, then one single-valued sub-table per file whose
/// flags byte is `0x80 | stm`. Single-valued, so the file needs no symbol tables to load.
fn kpvkpDtz(stm: u8) struct { table: TBTable, buf: [80]u8 } {
    var buf: [80]u8 = @splat(0);
    const header = [30]u8{
        0xd7, 0x66, 0x0c, 0xa5, 0x42, 0x01, 0x03, 0x01, 0x09, 0x06, 0x0e, 0x03, 0x02, 0x01, 0x09,
        0x06, 0x0e, 0x03, 0x01, 0x01, 0x09, 0x06, 0x0e, 0x03, 0x01, 0x01, 0x09, 0x06, 0x0e, 0x00,
    };
    @memcpy(buf[0..30], &header);
    for (0..4) |f| {
        buf[30 + 2 * f] = decode.flag_single_value | stm;
        buf[31 + 2 * f] = 1; // the stored DTZ
    }
    return .{
        .table = .{
            .key = 7,
            .key2 = 7,
            .piece_count = 4,
            .has_pawns = true,
            .has_unique_pieces = false,
            .pawn_count = .{ 1, 1 },
            .lead_color = 0,
            .sides = 1,
        },
        .buf = buf,
    };
}

test "set refuses a symmetric pawn DTZ table that stores black to move" {
    registry.reset(""); // the arena setSizes allocates from, and the encoding geometry setGroups reads
    // Black to move on every file: no position of a symmetric table is ever probed as black, so
    // the file can only answer "the other side" and probeDtz would recurse without end.
    var black = kpvkpDtz(decode.flag_stm);
    try std.testing.expect(!set(&black.table, true, &black.buf));

    // The control, flagged white as every real table is: the same file loads, so the refusal is
    // about the flag and not about symmetric pawn tables.
    var white = kpvkpDtz(0);
    try std.testing.expect(set(&white.table, true, &white.buf));
}
