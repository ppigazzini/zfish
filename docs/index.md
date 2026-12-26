# zfish Developer Documentation

## Overview

zfish is a **pure-Zig port of the Stockfish chess engine**. The default `zig build`
compiles zero C++ translation units, and the shipped binary is **bit-exact** to
upstream Stockfish: it reproduces the identical `bench` node signature. zfish is a
UCI engine, not a GUI, and adds no chess features — it reproduces upstream's search
and evaluation behaviour.

The repository holds three things:

- **The engine** — the whole runtime in Zig, split into three zones: `engine/` (the
  chess library: board, search, NNUE evaluation), `platform/` (the OS/HW runtime:
  threads, memory, NUMA, Syzygy), and `shell/` (the process: UCI, options, `main`).
  The NNUE feature transformer is portable `@Vector` SIMD that LLVM lowers per
  target; the affine layers add comptime x86 intrinsic specializations, all
  bit-identical.
- **The tooling** — `build.zig` is a hand-declared module graph, and `tools/` holds
  the pure-Zig gate battery (the bench signature, golden-diff, metamorphic and
  liveness gates), the structural linters, and the upstream-sync tooling. No
  Stockfish C++ is vendored; the differential check against real upstream builds
  vanilla Stockfish from a `git archive` of the pinned commit
  (`tools/upstream/upstream_oracle.sh`).
- **The CI** — every push to `main` runs the parity battery across Linux x86-64/aarch64,
  Windows, and macOS, plus valgrind, formatting, and a non-blocking Zig-master
  compatibility lane; fuzzing and upstream-drift detection run on a schedule.

## Where zfish diverges from Stockfish

zfish reproduces Stockfish's *behaviour* exactly — same nodes, same move, on every
target — but is built on a different engineering principle. State it plainly:

**One portable source, lowered per target — not a per-architecture fork.** The hot
path (the NNUE feature transformer, the accumulator row ops, the activations) is
written once as portable Zig `@Vector` code that LLVM lowers to SSE, AVX2, AVX-512,
or NEON. Stockfish keeps hand-written intrinsic blocks per ISA — its `simd.h` carries
separate `_mm_…`, `_mm256_…`, and `_mm512_…` paths behind `#if defined(USE_AVX2)` and
friends. zfish selects the tier with `comptime` from one body of code, and the bench
signature is bit-identical on every tier: the portability is *proven by a
gate*, not asserted. `zig build signature` is what says so, and `build.zig` holds the
number.

**But portable does not mean less hand-work — here it means the opposite.** Zig does
**not auto-vectorize integer loops**; the C++ compiler does. The wide integer SIMD
that Stockfish gets for free from `-O3` on a plain `for` loop, zfish must write by
hand as an explicit `@Vector`. Most of zfish's performance work is exactly that:
find a hot scalar integer loop and hand-widen it to the vector the C auto-vectorizer
would have produced. The portability lives in the *source* — one `@Vector` runs
everywhere — not in the *effort*.

**Where LLVM will not lower a portable pattern, zfish still reaches per-arch
intrinsics — tiered at `comptime`.** A few instructions (the NNUE int8 dot:
`vpdpbusd` on AVX-512 VNNI, `vpmaddubsw` on AVX2, `pmaddubsw` on SSSE3) LLVM will not
synthesize from a portable `@Vector`. There zfish declares the LLVM intrinsic
directly and dispatches on the target at `comptime` — the same per-ISA shape as
Stockfish's `simd.h`, chosen by `comptime` rather than `#if`. So the divergence is a
*default*, not an absolute: one portable source first, explicit intrinsics only where
the compiler cannot deliver the instruction.

The consequences run through the whole tree — bit-exactness is a hard invariant one
gate enforces on every arch, performance work reads as "hand-write the `@Vector` Zig
would not auto-generate" rather than "add another `#if` block", and the measurement
discipline in [idiomatic-zig.md](idiomatic-zig.md) exists because the gap to
close is precisely the auto-vectorization Zig withholds.

## Documents

| Document | Audience | Description |
|---|---|---|
| [architecture.md](architecture.md) | All contributors | The three zones, the module graph, the composition root and cycle-break hooks, how a search flows |
| [engine-board.md](engine-board.md) | Engine contributors | Position and state, bitboards and magics, move generation, legality, Zobrist, repetition, FEN |
| [engine-search.md](engine-search.md) | Engine contributors | Iterative deepening, alpha-beta and qsearch, move ordering, the transposition table and history, time management |
| [engine-eval.md](engine-eval.md) | Engine contributors | NNUE: the network and its load path, the feature transformer, the incremental accumulator, inference |
| [multithreading.md](multithreading.md) | Engine and platform contributors | Lazy-SMP: the pool and worker lifecycle, shared vs per-worker state, thread voting, NUMA replication, determinism |
| [tablebases.md](tablebases.md) | Engine and platform contributors | Syzygy: WDL and DTZ, the registry and probe path, root and in-search probing, the UCI options |
| [platform.md](platform.md) | Platform contributors | Memory and NUMA, the thread runtime primitives, the clock, the lifecycle hooks |
| [shell.md](shell.md) | Shell contributors | `main` as the composition root, the UCI surface, the option model, the engine object and session, bench |
| [idiomatic-zig.md](idiomatic-zig.md) | Hot-path and build contributors | Portable `@Vector` SIMD and the C++-intrinsic-to-Zig translation, comptime ISA dispatch, register-resident unrolled accumulators, vector-width choice, static allocation, dependency injection, cross-version shims, the measurement discipline |
| [type-design.md](type-design.md) | Anyone adding a type or an index space | What each quantity denotes, the six maps of the value domain, why there is no `Depth`, the cost rule, and — stated as plainly — what a compile error here does NOT stop |
| [tooling-ci.md](tooling-ci.md) | All developers | The build targets, the gate battery, the structural linters, upstream tracking, the CI lanes — and the gates on the gates: what runs each check, and whether each check can fail |
| [references.md](references.md) | All developers | Stockfish, Zig, chess-domain, measurement, CI and design references |
| [writing.md](writing.md) | Anyone editing these docs | How the set is organised, the writing rules, what `docs-lint` does and does not check |
| [glossary.md](glossary.md) | All developers | The words this set uses without defining them, in four tiers: upstream's vocabulary and the symbol carrying it, this repository's, the ones that mean two things here, and the testing field's |

Every page above is a live claim about code someone is about to touch, and it describes the
tree **as it is** — where something is unimplemented, its page says so and says what the hole
costs.

## Docs are part of the change, not after it

Change a zone, re-read its page and fix it **in the same commit**: a doc is wrong from the
moment the code lands, and every false claim ever found in this set got there that way.
[writing.md](writing.md) has the rules, says which pages run hot, and states what
`zig build docs-lint` does and does not settle — it catches a dead link, a path or a symbol
the tree no longer carries; it **cannot** tell you a sentence has become false.

For building, the bench gate, and the contribution workflow, see the root
[README](../README.md) and [CONTRIBUTING](../CONTRIBUTING.md).

## Quick start

Requires **Zig 0.17.1**; there are no other dependencies.

```bash
zig build          # build the engine (ReleaseFast) -> zig-out/bin/stockfish
zig build net      # download the external NNUE network into resources/
zig build bench    # run bench and print the node signature
zig build parity   # the full in-repo gate battery
```

`zig build --help` lists every step. The NNUE network is an external runtime input,
not embedded in the binary.

## Technology

| Layer | Technology |
|---|---|
| Language | Zig 0.17.1 (a non-blocking CI lane tracks Zig master) |
| Build | `build.zig` — a hand-declared module graph; no external Zig dependencies |
| SIMD | Portable `@Vector`, lowered by LLVM to AVX-512/AVX2/SSE and NEON |
| Targets | Linux, Windows, macOS on x86-64 and aarch64; ISA tiers via `-Darch` |
| Evaluation | NNUE, external network file |
| Endgames | Syzygy tablebases |
| Protocol | UCI |
| C surface | no exported C ABI — no `export fn`, `callconv(.c)`, `extern var`, or `[*c]`; the `libc` module (`src/platform/libc.zig`) declares `malloc`/`free`/`exit`, and the rest of the libc it calls (`posix_memalign`, `mmap`, `open`/`read`, `clock_gettime`, …) goes through `std.c` |

## Project layout

```
zfish/
|-- build.zig            -- the hand-declared module graph and the build entry point
|-- build/               -- the gate, lane, arch and cross-version step tables
|-- build.zig.zon        -- package manifest (no external dependencies)
|-- src/
|   |-- engine/          -- the chess library; imports nothing outside engine/
|   |   |-- board/       -- position, bitboards, movegen, legality, FEN, Zobrist
|   |   |-- search/      -- the search pipeline, move ordering, TT, history, seams
|   |   |-- eval/        -- NNUE: network, feature transformer, accumulator, inference
|   |   `-- state/       -- worker layout, shared state, per-worker histories
|   |-- platform/        -- threads, memory, NUMA, Syzygy, clock; hosts the engine
|   `-- shell/           -- main (composition root), UCI, options, the engine object
|-- tools/               -- the gate harness, structural linters, upstream tooling
|-- docs/                -- this documentation
|-- resources/          -- the fetched NNUE network and Syzygy tablebases (untracked)
|-- .github/workflows/   -- CI: parity matrix, fuzz, deep perft, upstream drift, docs site
`-- Copying.txt, AUTHORS -- GPL v3; Stockfish attribution
```

Everything in the tree is zfish-owned; there are no upstream mirrors to leave alone.
