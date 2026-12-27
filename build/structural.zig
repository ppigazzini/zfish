//! Own the gates that are "run a shell script and check its exit code".
//!
//! Six of them shared one shape -- addSystemCommand(bash, tools/x.sh), optionally hand it
//! the engine binary, optionally set a cwd or one env var, register a step -- written out
//! longhand in `build()`. Same reasoning as build/gates.zig: a table plus one loop, because
//! build.zig is just Zig and twenty lines repeated seven times is data wearing code.
//!
//! The four axes are exactly what the seven differ by, and nothing more: whether the script
//! needs the built engine (artifact arg + install + net dependency), whether it must run from
//! resources/ (where the net and the fetched tablebases resolve), and whether it takes one
//! ratchet baseline through the environment. A gate needing a fifth axis does not belong in
//! this table -- add it to build.zig longhand rather than growing an option nobody reads.
//!
//! `upstream-parity` is the worked example of that rule and the reason it is written down.
//! It looked like a seventh row and is not: it passes the upstream base sha as a SECOND
//! argument, which no other gate does. Table-driving it silently dropped that argument --
//! the script would still have run, and still exited 0, against the wrong base. It stays
//! longhand in build.zig.

const std = @import("std");
const config = @import("config.zig");

pub const ScriptGate = struct {
    step: []const u8,
    script: []const u8,
    desc: []const u8,
    /// Pass the engine binary and depend on install + the net fetch.
    needs_engine: bool = false,
    /// Run from resources/ -- required for anything that loads the net.
    cwd_resources: bool = false,
    env_name: ?[]const u8 = null,
    env_value: ?[]const u8 = null,
    in_parity: bool = false,
    in_portable: bool = false,
};

pub const script_gates = [_]ScriptGate{
    // Gate memory errors / leaks: run Valgrind memcheck
    // over short multi-thread sessions, asserting no invalid access / bad free /
    // definite leak (uninit-value checking off -- NNUE SIMD makes it false-noisy).
    // Provide the ASan/LSan-equivalent net for the Worker/large-page lifecycle. Keep out of the
    // core `parity` aggregate (slow).
    .{ .step = "parity-valgrind", .script = "tools/valgrind.sh", .desc = "Valgrind memcheck (leak / invalid-access / bad-free) across thread counts", .needs_engine = true, .cwd_resources = true },
    // Gate leaks for the searchmoves / rootMoves vector lifecycle:
    // run Valgrind memcheck over a `go searchmoves` + ucinewgame churn, asserting no
    // definite leak / bad free of limits.searchmoves and worker.rootMoves -- the
    // path bench never exercises. Read the verdict from valgrind's summary and
    // tolerate the known post-exit thread-join hang under memcheck. Keep out of the
    // core `parity` aggregate (slow).
    .{ .step = "parity-teardown", .script = "tools/teardown.sh", .desc = "Valgrind leak gate for searchmoves/rootMoves vector lifecycle + Worker clear", .needs_engine = true, .cwd_resources = true },
    // Assert via the src-free / TU=0 structural gate that the
    // shipped binary contains zero C++ TUs (no Stockfish:: / libc++ runtime symbols) and still
    // benches 2753196. Keep it a permanent invariant in the `parity` aggregate below, guarding
    // against any C++ TU being reintroduced into the default binary.
    .{ .step = "src-free", .script = "tools/src_free.sh", .desc = "src-free structural gate: zero C++ Stockfish/libc++ symbols in the shipped binary", .needs_engine = true, .cwd_resources = true, .in_parity = true },
    // Gate the headless engine structurally: src/engine/ must import only engine/ modules,
    // never platform/ or shell/. The seams are injected one at a time, so the up-edge
    // count only ratchets down; the baseline is the currently-allowed maximum and the
    // gate fails if the real count exceeds it. Lower it as each seam is severed; at 0
    // the engine is a standalone search+eval library.
    .{ .step = "headless", .script = "tools/headless_lint.sh", .desc = "headless-engine structural gate: engine/ imports only engine/ (ratchets to 0)", .env_name = "HEADLESS_BASELINE", .env_value = "0", .in_parity = true },
    // Gate god-files structurally: ratchet on the count of .zig files >= 500 lines across ALL
    // repo-owned code (src/ + build.zig + tools/), so the "no god-files" property is enforced
    // repo-wide, not just claimed. An earlier src/-only scan was blind to the two largest files,
    // build.zig and tools/parity_harness.zig -- the build script and the gate driver. Both have
    // since come under the line into packages the scan still reaches (`find tools -name '*.zig'`
    // is recursive, so a subdirectory hides nothing), and the baseline ratcheted 2 -> 1 -> 0
    // rather than either being waived. At 0 the gate is absolute: ANY file reaching 500 lines
    // fails it, which is the state to defend rather than the one to argue an exception into.
    .{ .step = "loc", .script = "tools/loc_lint.sh", .desc = "god-file structural gate: no .zig file >= 500 lines", .env_name = "LOC_BASELINE", .env_value = "0", .in_parity = true },
    // Gate docs/ against the tree it describes. Docs are accurate when written and rot where
    // the code moves under them: a hostile audit found a path pointing at a split-away module,
    // the bench anchor quoted as 2067208 in five places while build.zig said otherwise, and link
    // targets that broke on a renumber. All three are mechanical, and all three shipped because
    // nothing checked. This does NOT check whether a sentence is true -- "numa_config is a
    // never-dereferenced stub handle" parsed, linked, and was false for weeks; only reading the
    // code finds that. It buys the cheap half so review can spend attention on the expensive half.
    // Watch the compiler refuse the mistakes docs/type-design.md says are unrepresentable.
    // That page has already been WRONG about exactly this once: it recorded the statsUpdate
    // clamp as safe because the parameter is comptime, and the transposition turned out to be
    // expressible whenever the bonus was a literal too -- it type-checked, and the gravity
    // curve reshaped with nothing refusing it. A type meant to make a mistake unrepresentable
    // is an assumption until something writes the mistake and the compiler is watched
    // rejecting it. Two-sided (the legal form must still build) and the error TEXT is matched,
    // because a snippet can fail for a rig reason that reads exactly like a detection.
    .{ .step = "type-refusal", .script = "tools/type_refusal.sh", .desc = "type gate: each documented illegal form is refused, and each legal one still compiles", .in_parity = true },
    // Gate the one defect class every other gate here is blind to: an engine that stops
    // ANSWERING. Each golden gate compares a result, so a wedged engine reads to it as the
    // harness timing out -- a rig fault, not a detection -- and four defects on this tree's
    // register were exactly that: a `setoption` during `go infinite`, the same during ponder,
    // `go movetime 0`, and `bench <tt> <thr> 0 default movetime`, which held the UCI thread
    // inside its own wait where neither `stop` nor `quit` could reach it.
    //
    // The deadline lives HERE and not in tools/parity/session.zig, whose no-watchdog argument
    // stands: a deadline on the shared driver would turn a slow runner red on gates whose whole
    // subject is how long a search takes. These cases answer in milliseconds when they answer at
    // all, so seconds of deadline is headroom rather than a race. Every case is mutation-proven
    // to go red without its fix; one that could not was removed rather than kept as decoration.
    .{ .step = "liveness", .script = "tools/liveness.sh", .desc = "hang gate: every mid-search command and self-limiting search still yields a bestmove", .needs_engine = true, .cwd_resources = true, .in_parity = true },
    .{ .step = "docs-lint", .script = "tools/docs_lint.sh", .desc = "docs rot gate: every link resolves, every named src/tools path exists, no page pins the bench anchor", .in_parity = true },
    // Read the commit messages: the subject, the width of the body, no credit line. A clone without
    // the commit-msg hook writes them unread, and nothing else in the tree looks at one.
    .{ .step = "commit-lint", .script = "tools/commit_lint.sh", .desc = "message gate: every commit since the rule got a gate keeps the form docs/writing.md states", .in_parity = true },
    // Gate the version-dependent std.Build fields structurally. `build/config.zig` owns every
    // read of one; the rest of the build is supposed to call it. A field one supported
    // compiler lacks is a CONFIGURE error under that compiler, so every step of its lane dies
    // at once and the log names files nobody edited. A shim only has one owner if something
    // says so.
    .{ .step = "build-version-lint", .script = "tools/build_version_lint.sh", .desc = "cross-version gate: the std.Build field shims in build/config.zig have no bypass", .in_parity = true },
};

pub const Context = struct {
    b: *std.Build,
    stockfish: *std.Build.Step.Compile,
    install_step: *std.Build.Step,
    net_step: *std.Build.Step,
    repoPath: *const fn (*std.Build, []const u8) []const u8,
};

/// Register every script gate; return step-name -> its run, for the aggregates to wire.
pub fn register(ctx: Context) std.StringHashMapUnmanaged(*std.Build.Step.Run) {
    var runs: std.StringHashMapUnmanaged(*std.Build.Step.Run) = .empty;
    for (script_gates) |g| {
        const cmd = ctx.b.addSystemCommand(&.{ "bash", ctx.repoPath(ctx.b, g.script) });
        if (g.needs_engine) {
            cmd.addArtifactArg2(ctx.stockfish, .{});
            cmd.step.dependOn(ctx.install_step);
            cmd.step.dependOn(ctx.net_step);
        }
        if (g.cwd_resources) cmd.setCwd(ctx.b.path("resources"));
        if (g.env_name) |n| cmd.setEnvironmentVariable(n, g.env_value.?);
        const step = ctx.b.step(g.step, g.desc);
        step.dependOn(&cmd.step);
        runs.put(ctx.b.allocator, g.step, cmd) catch @panic("OOM registering script gates");
    }
    return runs;
}

/// A lint written in Zig rather than bash: build it for the HOST and run it from the repo
/// root. Both are built .Debug on purpose -- they run in ~0.03s so the optimizer buys
/// nothing, while Debug's checking allocator catches allocator misuse in every lane. Built
/// ReleaseFast, arch_report once shipped a size-mismatched double free that Linux and
/// Windows tolerated silently and macOS trapped on, AFTER printing "OK".
pub const LintTool = struct {
    step: []const u8,
    source: []const u8,
    desc: []const u8,
    in_parity: bool = true,
    in_portable: bool = false,
};

pub const lint_tools = [_]LintTool{
    // Run the cycle-break mechanism's ratchet + classifier (hook-lint; G2).
    // The module DAG is a DESIGN outcome, not a language guarantee -- Zig compiles and
    // runs import cycles at both granularities -- and it is bought with 30 function-
    // pointer hooks. Nothing counted them, recorded which fail loud vs answer silently,
    // or noticed a hook the composition root forgot to register. The last is the one
    // that matters: an unregistered hook does not crash, it ANSWERS, so a wiring bug
    // ships as a wrong bench rather than a signal. Run it as a source lint (no engine needed), so
    // it runs on the host and joins the portable aggregate.
    // Choose .Debug on purpose: these lints run in ~0.03s, so the optimizer buys nothing --
    // but Debug's checking allocator catches allocator misuse in EVERY lane. Built
    // ReleaseFast, arch_report shipped a size-mismatched double free that Linux and
    // Windows tolerated silently and macOS trapped on, AFTER printing "OK". A lint that
    // corrupts the heap while reporting success is worse than no lint.
    .{ .step = "hook-lint", .source = "tools/hook_lint.zig", .desc = "Cycle-break hooks: ratcheted, each declaring a failure mode + class, all registered", .in_portable = true },
    // Report Lakos coupling at BOTH granularities + the two tripwires the
    // compiler will not give (arch-report; G1). REPORT the numbers, never gate them -- Lakos's
    // NCCD ~1.0 assumes cycles cost compile time, and zfish compiles as one LLVM
    // module where they cost nothing measurable. The GATEABLE properties are binary:
    // the module graph is a DAG (Zig permits cycles -- spike), and every file SCC is
    // a declared component. Report unused declared edges, do not gate them.
    // Choose .Debug: see hook_lint_exe above -- the checking allocator is the point.
    .{ .step = "arch-report", .source = "tools/arch_report.zig", .desc = "Coupling report (module + file graphs) + DAG / undeclared-SCC / unreachable-source / upward-edge / unused-edge tripwires", .in_portable = true },
};

/// Register the Zig lint tools; return step-name -> run.
pub fn registerLints(b: *std.Build) std.StringHashMapUnmanaged(*std.Build.Step.Run) {
    var runs: std.StringHashMapUnmanaged(*std.Build.Step.Run) = .empty;
    for (lint_tools) |t| {
        const exe = b.addExecutable(.{
            .name = std.Io.Dir.path.stem(t.source),
            .root_module = b.createModule(.{
                .root_source_file = b.path(t.source),
                .target = b.graph.host,
                .optimize = .debug,
            }),
        });
        const cmd = b.addRunArtifact(exe);
        cmd.setCwd(b.path("."));
        const step = b.step(t.step, t.desc);
        step.dependOn(&cmd.step);
        runs.put(b.allocator, t.step, cmd) catch @panic("OOM registering lint tools");
    }
    return runs;
}

/// Register the two upstream-differential gates. NOT rows in either table above: the map
/// audit takes a ratchet baseline path AND an exceptions file, and the walk builds its
/// argv from a caller-supplied option string in a loop. Both are bespoke argument shapes,
/// which is exactly the case the ScriptGate header says to keep longhand rather than grow
/// an axis for -- so they are a function, not data.
pub fn registerUpstream(
    b: *std.Build,
    install_step: *std.Build.Step,
    net_step: *std.Build.Step,
    walk_args: ?[]const u8,
    repoPath: *const fn (*std.Build, []const u8) []const u8,
) void {
    // Audit the upstream blast-radius map against the comment-derived correspondence
    // (rot = declared owner missing from the tree, which fails outright) and ratchet two
    // counts, each from its own baseline file under tools/upstream/: the uncovered surface
    // (upstream_map.baseline) and the drift, rows whose derived owners the declared rule
    // omits (upstream_map.drift_baseline). Lower either as citations are added, never
    // raise it. Drift is ratcheted rather than failed so adding a citation never blocks
    // the commit that adds it; an unratcheted drift count is a blast radius that
    // understates the tree and a router that routes around it. Not in the parity aggregate:
    // it reads the pinned upstream tree from git objects a plain CI checkout of
    // origin does not carry. The weekly upstream-check workflow runs it after
    // fetching the upstream remote, which brings those objects in.
    const upstream_map_cmd = b.addSystemCommand(&.{
        "python3",
        repoPath(b, "tools/upstream_map_derive.py"),
        "--audit",
    });
    const upstream_map_step = b.step(
        "upstream-map",
        "upstream map gate: declared-map rot fails, uncovered surface + drift ratcheted",
    );
    upstream_map_step.dependOn(&upstream_map_cmd.step);

    // Assert AUTHORS is still upstream's own file, byte for byte, at the pinned commit.
    // It is a licence obligation carried as a verbatim copy, so "verbatim" is a claim a diff
    // can settle -- and one nothing settled until it had drifted fifteen names over several
    // syncs. Outside the parity aggregate for the same reason as upstream-map: it reads the
    // pinned upstream tree from git objects a plain checkout of origin does not carry, and
    // the weekly upstream-check workflow fetches them.
    const authors_cmd = b.addSystemCommand(&.{
        "bash",
        repoPath(b, "tools/authors_lint.sh"),
    });
    const authors_step = b.step(
        "authors-lint",
        "attribution gate: AUTHORS must be upstream's file verbatim at the pinned commit",
    );
    authors_step.dependOn(&authors_cmd.step);

    // Diff node counts against the pristine oracle over a RANDOM WALK from the start
    // position, per depth. The bench anchor covers a fixed position list, so a port can
    // be nudged toward that number without becoming faithful; `upstream_nodes.sh` narrows
    // that hole but only over a FEN suite it is handed. This closes it by reaching
    // positions that appear in no bench list, no golden and no test. Outside the parity
    // aggregate for the same reason as upstream-map -- it needs the pinned upstream tree,
    // and it builds the oracle. Depend on the exe and the net: it drives the built binary
    // from resources/.
    // Take the tool's flags through a -D option rather than `zig build ... -- args`: std.Build
    // has no `b.args` since 0.17, so the passthrough has no spelling. A -D option is stable
    // across compilers and `zig build --help` lists it, where `--` args are invisible.
    const upstream_walk_cmd = b.addSystemCommand(&.{
        "python3",
        repoPath(b, "tools/upstream_walk.py"),
    });
    if (walk_args) |wa| {
        var it = std.mem.tokenizeScalar(u8, wa, ' ');
        while (it.next()) |tok| upstream_walk_cmd.addArg(tok);
    }
    upstream_walk_cmd.step.dependOn(install_step);
    upstream_walk_cmd.step.dependOn(net_step);
    const upstream_walk_step = b.step(
        "upstream-walk",
        "upstream random-walk gate: node counts == pristine oracle, per depth, on unchosen positions",
    );
    upstream_walk_step.dependOn(&upstream_walk_cmd.step);
}

/// Register `upstream-parity`: assert the default (Zig) bench == the PRISTINE upstream
/// Stockfish at UPSTREAM_BASE, the build every port shares, with ZERO vendored C++.
///
/// NOT a table row, deliberately: it takes a SECOND argument -- the upstream base sha -- that
/// no other script gate does, and the table has no axis for it. Table-driving it dropped that
/// argument silently; the script still ran, still exited 0, against the wrong base. Longhand
/// keeps the extra arg visible at the call.
pub fn registerUpstreamParity(
    b: *std.Build,
    stockfish: *std.Build.Step.Compile,
    install_step: *std.Build.Step,
    net_step: *std.Build.Step,
    repoPath: *const fn (*std.Build, []const u8) []const u8,
) void {
    // Read the pin with std, not by spawning `cat`: there is no `cat` on Windows, and the read
    // FAILS SOFT to "" -- an empty base runs the differential against the wrong upstream and
    // still exits 0, the same silent-wrong-argument failure the note above records.
    //
    // Declare the read, or the configure cache keeps the previous base after a resync edits
    // only this file: 0.17 caches the configure phase on its sources and flags, not on what
    // it opens.
    b.dependOnFileContents(b.path("tools/upstream/UPSTREAM_BASE"));
    const base_sha = blk: {
        const raw = config.repoDir(b).readFileAlloc(
            b.graph.io,
            "tools/upstream/UPSTREAM_BASE",
            b.allocator,
            .limited(64),
        ) catch break :blk "";
        break :blk std.mem.trim(u8, raw, &std.ascii.whitespace);
    };
    const cmd = b.addSystemCommand(&.{ "bash", repoPath(b, "tools/upstream_parity.sh") });
    // The engine binary is an artifact arg (the build supplies its path), so it cannot live in
    // the string array above; the base sha follows it.
    cmd.addArtifactArg2(stockfish, .{});
    cmd.addArg(base_sha);
    cmd.step.dependOn(install_step);
    cmd.step.dependOn(net_step);
    const step = b.step(
        "upstream-parity",
        "Assert default (Zig) bench == pristine upstream@UPSTREAM_BASE (the shared oracle, no vendored C++)",
    );
    step.dependOn(&cmd.step);
}

/// Register `tsan-race`. Needs -Dtsan (which forces -Dlto=false): the engine races its TT,
/// shared history and per-Worker counters BY DESIGN, and upstream keeps that defined by typing
/// those fields RelaxedAtomic. A missed atomic is undefined behaviour no node-count gate can
/// see, so TSan is the only instrument that covers it. OUT of the `parity` aggregate -- it
/// needs its own instrumented build.
pub fn registerTsanRace(
    b: *std.Build,
    stockfish: *std.Build.Step.Compile,
    install_step: *std.Build.Step,
    net_step: *std.Build.Step,
    tb_step: *std.Build.Step,
    repoPath: *const fn (*std.Build, []const u8) []const u8,
) void {
    const cmd = b.addSystemCommand(&.{ "bash", repoPath(b, "tools/tsan_race.sh") });
    cmd.addArtifactArg2(stockfish, .{});
    cmd.step.dependOn(install_step);
    cmd.step.dependOn(net_step);
    cmd.step.dependOn(tb_step);
    const step = b.step("tsan-race", "ThreadSanitizer race gate over 4 concurrency workloads (build with -Dtsan)");
    step.dependOn(&cmd.step);
}
