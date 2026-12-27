# Platform

`src/platform/` is the OS/HW runtime that **hosts** the engine library: threads,
huge-page memory, NUMA topology, Syzygy tablebases, and the monotonic clock. It is
not a layer beneath the engine — it depends **on** engine, because it builds,
drives, clears, and tears down the `Worker` objects the search runs in. The engine
reaches back the other way only through function-pointer seams it declares itself.
For the zones and the module graph, see [architecture.md](architecture.md).

## Modules

| File | Owns |
| --- | --- |
| `thread.zig` | the pool face: `reconfigure`, `startThinking`, `clear`, pool-wide counters |
| `thread_pool.zig` | the `ThreadPool` footprint: build/teardown of the thread vector, the bound-nodes slice |
| `thread_runtime.zig` | the OS primitives: the futex seam, `Mutex`, `Condition`, `ThreadRuntime` idle loop |
| `search_thread.zig` | the `SearchThread` vehicle: worker handle, job submission, the search job |
| `thread_vote.zig` | the Lazy-SMP vote picking the best thread's move |
| `memory.zig` | the aligned / huge-page allocator (uninitialized blocks; safe-mode 0xAA poison) |
| `os_path.zig` | `toWtf8Alloc` — a path the OS handed us, in the WTF-8 the file APIs take |
| `numa.zig` | the NUMA topology surface: the config, the node each thread is assigned to, the binding |
| `numa/config.zig` | `NumaConfig`: nodes, CPU sets, `toString`, thread distribution |
| `numa/policy.zig` | `parse` — the `NumaPolicy` string reader, over `str_to_size_t`'s rule |
| `numa/system.zig` | `topology` — the host's nodes, cut into L3 bundles; `systemNodes`, the nodes alone; `singleNode` |
| `numa/affinity.zig` | the calls that confine a thread to a CPU set and read the process's own |
| `numa/replication.zig` | `NumaReplicationContext` / `NumaReplicatedBase`: the replica registry |
| `tablebase.zig` | the Syzygy facade the engine's `tb_source` seam binds to |
| `syzygy/tables.zig` | file discovery: scan `SyzygyPath`, count `.rtbw`/`.rtbz`, report cardinality |
| `syzygy/registry.zig` | material key → `TBTable`, the record itself, and the arena — everything derived from the material configuration, and nothing a file said |
| `syzygy/table_load.zig` | the lazy `.rtbw`/`.rtbz` load and the `set` / `setDtzMap` parse of what the file says |
| `syzygy/probe.zig` | the probe data model (`PairsData`, `LR` btree) + `setGroups` / `setSymLen` |
| `syzygy/encode.zig` | position → index geometry (binomials, lead-pawn tables) |
| `syzygy/decode.zig` | the RE-PAIR / canonical-Huffman decoder (probe-time) |
| `syzygy/decode_header.zig` | the file header parse + bounded region carve (load-time) |
| `syzygy/probe_index.zig` | position -> unique table index (`doProbeTable`) + `mapScoreDtz` |
| `syzygy/wdl.zig` | the probe algorithm: `probeTable`, `searchWdl`, `probeDtz`, and the surfaces `probeFen` / `probeWdlPos` |
| `syzygy/fuzz_targets.zig` | the unit fuzz targets: `setSizes` over header bytes, `decompressPairs` over a fuzzer-built table |
| `syzygy/fuzz_probe.zig` | the end-to-end fuzz target: parse an image into a registered `TBTable` and probe it, with no file and no fixture |
| `clock.zig` | the monotonic millisecond clock |
| `libc.zig` | the thin libc binding (`malloc`, `free`, `exit`) |
| `runtime_hooks.zig` | the lifecycle hook registry (worker build/destroy/clear, setup-state handoff, `shared_state_clear_histories` / `shared_state_insert_history`, `verify_thread_graph`) |

## Threads

### The runtime

`thread_runtime.zig` is self-contained (std only) and holds the only OS-specific
code in the thread stack: a wait/wake-on-address seam —
`futexWait` / `futexWakeOne` / `futexWakeAll` — implemented per owned OS as Linux
`futex(2)`, Windows `RtlWaitOnAddress` / `RtlWakeAddress`, macOS `__ulock_wait` /
`__ulock_wake`. On top of that seam sit a three-state (Drepper) `Mutex` and a
sequence-counter `Condition`; both are platform-independent, and every caller
re-checks a predicate, so spurious wakeups are harmless.

A `ThreadRuntime` owns one `std.Thread` running `idleLoop` on top of that seam. The
idle loop, the job handshake, and the jobs that ride it are covered in
[multithreading.md](multithreading.md).

### The thread

`search_thread.zig` is the vehicle, not the search body. `SearchThread` holds a tag
at offset 0, the `worker` handle at **offset 8**, the heap `ThreadRuntime` pointer,
and the thread index. `worker@8` is the one field other code reads off a live
thread by offset (`worker_layout.Thread`), and an `@offsetOf` test guards it.

`startSearching` and `clearWorker` submit jobs to the runtime. The worker lifecycle
those jobs drive is covered in [multithreading.md](multithreading.md).

### The pool and the worker lifecycle

`thread_pool.zig` owns the `worker_layout.ThreadPool` footprint, `thread.reconfigure`
is the sizing path, and `thread.startThinking` dispatches a search across the pool.
Those, the `worker_build` / `worker_clear` / `worker_destroy` lifecycle hooks, and
what the workers share are covered in [multithreading.md](multithreading.md).

## Memory

`memory.zig` is the aligned / huge-page allocator, written with no `@cImport` — the
C entry points are declared directly, since `sys/mman.h` does not exist on Windows
and the macOS SDK headers do not cross-compile. `stdAlignedAlloc` is
`posix_memalign` on macOS and `_aligned_malloc` on Windows (whose blocks must
be released with `_aligned_free`, never plain `free`).

`alignedLargePagesAlloc` rounds the request up to a 2 MiB multiple, allocates it
2 MiB-aligned, hands it out **uninitialized**, and on Linux hints transparent huge pages
via `madvise(MADV_HUGEPAGE)` (skipped on WSL kernels, which accept the advisory without
ever backing it). macOS and Windows have no equivalent advisory call; the alignment alone
lets the OS back the block with large pages. The blanket zero-fill this paragraph once
described was removed — see [Invariants](#invariants) below for what replaced it and why.

**On Linux the block comes from `mmap`, not from the libc allocator.** glibc would serve a
request this size out of an arena, and an arena OUTLIVES the thread it was created for: a
later thread bound to a different NUMA node reuses it, and the engine silently runs on
remote memory — which is why setting `Threads` twice measured slower than setting it once
(upstream 7ab49b9b). There is no aligned `mmap`, so `mmapHugeAligned` over-reserves by one
alignment `PROT_NONE`, `MAP_FIXED`s the real mapping onto the aligned base inside that
reservation, and gives the prefix and suffix back; a failure anywhere falls back to a plain
unaligned `mmap`. `munmap` needs a length the caller does not carry, so a mutex-guarded
registry maps base → mapped length and `alignedLargePagesFree` consults it first — a
pointer it does not know is a `stdAlignedAlloc` block (the zero-size request), not a bug.

That registry is also the leak gate for these blocks. `parity-valgrind` reports a missed
free as a definite leak only for allocations memcheck tracks, and it does not track an
`mmap`, so a dropped `alignedLargePagesFree` no longer reddens it. `liveLargePageBlocks()`
is what says so instead, and `memory.zig`'s own unit test drives the three size classes
through alloc/free and requires the count back at zero.

### Paths

`os_path.toWtf8Alloc` owns upstream's `path_from_utf8`. On POSIX a path is bytes and it is a
`dupe`. On Windows a path is UTF-16 and Zig's file APIs reach it by transcoding the WTF-8
they are given, so a byte sequence that is not valid WTF-8 is refused with
`error.BadPathName` before any file is opened — which is how an old GUI (Arena) sending an
ANSI path in the system code page got the net reported as missing on a path that exists
(upstream 7d9276c6). A path that fails WTF-8 validation is re-read through
`MultiByteToWideChar(CP_ACP)`; one that fails to convert is handed back unchanged, so the
fallback can never make an already-working path worse.

`option_model.normalize` is the single caller, because every string option this engine has
but `NumaPolicy` is a path (`EvalFile`, `SyzygyPath`, `Debug Log File`) and the model
already owns the storage — converting there covers all of them without any consumer growing
a lifetime, and the topology string passes through the same conversion harmlessly.
Upstream instead converts at each open, which is the same set of paths reached one call
site at a time.

**Say which half is gated.** The pass-through, the validation predicate and the whole file's
cross-build for windows and macos are. The ANSI branch is **not**: it is unreachable off
Windows by construction and no box here runs Windows, so it is compile-verified and nothing
more. That is the honest state, and writing it down is what stops the next reader treating a
green `zig build test` as evidence the fallback works. A sibling port reached the same limit
from the other side — with no Win32 call available at all, it could only keep the SESSION
alive past a non-UTF-8 line rather than open the path; the engine here survives that input
too (the option takes the bytes, `isready` answers, the search returns a move), because a
path is bytes on this platform and Zig's reader never decodes the line.

The engine never calls this directly — that would stop it being a standalone
library. It declares the `page_alloc` seam (`src/engine/state/page_alloc.zig`) for
its big long-lived arenas (transposition table, shared-history stats, NNUE storage),
and the composition root registers the platform allocator over it at startup. The
seam's default is a real page-backed allocator honouring the same contract, so a
headless engine build allocates correctly and loses only the huge pages.

## NUMA

`numa.zig` is the topology surface, and it delegates: every function takes the typed
`*NumaReplicationContext` that owns the `NumaConfig` and asks it.
`suggestsBindingThreads` evaluates the real rule, `configNodeCount` and `contextCpusInNode`
report the config's node count and per-node CPU count, `distributeThreadsAmongNodes` calls
`NumaConfig.distributeThreads`, and `contextSetSystem`/`Hardware`/`None` plus `setFromString`
install a new topology through `setNumaConfig` (which re-notifies replicated objects).
`setFromString` returns whether the string parsed: an unparseable `NumaPolicy` is refused and
the previous config stays live, matching upstream.
`contextConfigString` renders the live topology — the config, not the affinity mask, because
once a `NumaPolicy` string installs a topology the mask no longer describes what the engine
runs on. It is what the engine reports as `Available processors`.

`numa/config.zig` is the model it drives. `NumaConfig` is a list of nodes, each an ascending
unique CPU set, plus a CPU→node index and the `custom_affinity` flag. `toString` renders a
config back to the `NumaPolicy` syntax, collapsing consecutive runs. `distributeThreads`
balances threads across nodes by fill ratio.

`numa/policy.zig` reads the user `NumaPolicy` syntax (`"0-3,8:4-7"`) into a config and forces
binding. It follows upstream element for element: a malformed element is dropped rather than
fatal, an index is read by `str_to_size_t`'s rule (leading whitespace skipped, a numeric
prefix ending at whitespace accepted), a range span is bounded so a huge one cannot be walked,
and a CPU claimed twice, or one the system does not have, rejects the whole string.
`systemNodes(.ignore)` supplies that list with the process affinity ignored, as upstream does: a
process pinned to `0-3` may still name CPU 4, and none may name one that is not there.
`suggestsBindingThreads` mirrors upstream: bind on user-set affinity; never for a single
thread; otherwise bind when the thread count exceeds half the largest node **or** reaches
four per not-small node (a node holding ≤60% of the largest is ignored as small) — **and only
when there is more than one node**.

`numa/system.zig` reads the host. Linux names its nodes in `/sys/devices/system/node`, and each
CPU's L3 in `cache/index3/shared_cpu_list`; Windows names them through
`GetNumaProcessorNodeEx`, cut at processor groups because a thread is scheduled inside one.
`topology` starts from those nodes and splits each into L3 domains, merged while they hold 32
CPUs or fewer, which is upstream's `BundledL3Policy{32}`. A node with no CPU of ours takes no
index. The options map to it so:

| `NumaPolicy` | topology | binds |
| --- | --- | --- |
| `auto` (default) | `topology(.respect)` | when `suggestsBindingThreads` says so |
| `system` | `topology(.respect)` | always |
| `hardware` | `topology(.ignore)`: every CPU the host has, outside the process's mask too | always |
| `none` | `singleNode`: CPUs `0..n-1` | never |
| `0-7:8-15` | the string's own nodes | always |

`numa/affinity.zig` makes the binding. `bindCurrentThread` is `sched_setaffinity` on Linux and
`SetThreadGroupAffinity` on Windows; macOS has no such call, so a binding there succeeds and
moves nothing. A refused binding ends the process, as upstream's does: the search would run on
the wrong node and say nothing.

Two limits are Windows' alone. L3 domains are not read there, so its nodes are the system's own,
and a process confined through CPU sets rather than `SetProcessAffinityMask` is read as
unconfined. No lane runs a host with two nodes: the readers are unit-tested against described
hosts, and `parity-numa` drives real pools over nodes the policy string names.

`numa/replication.zig` is the replica registry. `NumaReplicationContext` owns a
`NumaConfig` and tracks `NumaReplicatedBase` hooks — a plain function pointer
embedded in each replicated wrapper, no vtable. `setNumaConfig` swaps the config and
notifies every tracked object to re-replicate. Nothing attaches to the registry yet: only
its own unit tests do. `EngineObject` owns the live
`NumaReplicationContext`: `constructMembers` builds one over `systemTopology(.respect)`, and the
teardown `deinit`s and frees it. See [multithreading.md](multithreading.md).

## Tablebases

`tablebase.zig` and `syzygy/` hold the Syzygy prober: discovery and cardinality, the
lazy table load, and the WDL/DTZ probe path. The load half splits on what a claim comes
FROM — `registry.zig` owns what the material configuration implies, `table_load.zig` owns
what the file says, and the second is validated against the first. The engine reaches it through the
`tb_source` seam. The whole vertical — the tables, the probe path, root and in-search
probing, and the UCI options that gate it — is covered in
[tablebases.md](tablebases.md).

## The clock

`clock.zig` returns monotonic time in milliseconds: `QueryPerformanceCounter` /
`QueryPerformanceFrequency` on Windows, `clock_gettime(MONOTONIC)` elsewhere. It
feeds time management and the skill-level RNG seed.

Reading an OS clock is a syscall, so the engine cannot do it and stay portable. It
declares `src/engine/search/time_source.zig` — `pub var now: *const fn () i64` —
and the composition root points it at `clock.now`. The default is a per-call
monotonic counter: a valid clock in the wrong unit, which keeps a headless build
deterministic and is read by no time-limited root.

`libc.zig` is the companion: the entry points the code calls (`malloc`, `free`,
`exit`), declared directly as `extern "c"`. Stdio is
deliberately excluded — file reads, stdout/stderr writes, the stdin loop, the cwd
lookup, and every numeric format go through `std.Io` / `std.fmt`.

## runtime_hooks.zig

`runtime_hooks.zig` is the **lifecycle** hook registry: worker build, destroy, and
clear; the setup-state handoff; the shared-history clear/insert; and the thread-graph
verifier. The implementations live in the composition root because they need
`position` / `engine` / `network` / `search` — modules that already import their
callers (`thread`, `search_thread`, `thread_pool`), so the callers cannot import
back to reach them. The root installs the pointers at startup and the callers invoke
through here. See
[the composition root and the cycle-break hooks](architecture.md#the-composition-root-and-the-cycle-break-hooks).

The fields are non-optional, each defaulting to a named panic stub, so callers
invoke them directly with no null-unwrap and a hook that was never registered fails
fast **by name**. `zig build hook-lint` bounds the mechanism: it ratchets the hook
count and requires each hook to declare its failure mode when unregistered. Lifecycle
hooks are structurally safe — they cannot become per-query without the design
changing shape — unlike the service seams (`page_alloc`, `time_source`, `tb_source`),
whose `//! hook-class:` headers state the same contract from the engine side. See
[tooling-ci.md](tooling-ci.md) for the gate itself.

## Invariants

**`FUTEX_WAIT` takes the 4-argument form.** In `thread_runtime.zig` the Linux wait
must pass the timeout argument explicitly as null. `FUTEX_WAIT` reads that argument;
the 3-arg form leaves the register undefined, the kernel dereferences garbage and
returns `EFAULT`, the wait returns immediately, and the predicate loop busy-spins.
The engine still produces correct results, so no unit test catches it — only the
CPU burn shows.

**Large-page blocks arrive uninitialized — consumers own their fill.**
`alignedLargePagesAlloc` matches upstream's `aligned_large_pages_alloc`: no zero-fill
(in the **safe modes** it poisons the block with 0xAA so a read-before-write consumer
fails loudly instead of riding heap history). ReleaseSafe is in that set on purpose and
is the half that actually runs: `zig build -Doptimize=debug` SEGVs the Zig compiler
itself (0.16, 0.17.0 and 0.17.1 alike), so a Debug-only poison could never execute inside the engine — it lived only in
unit tests. `memory.poison_uninitialized` names the predicate, `page_alloc.zig` restates
it (engine code cannot import platform), and the shipped ReleaseFast binary prunes both
branches at comptime. The audit is therefore a runnable claim: a ReleaseSafe engine with
every arena poisoned still **benches the anchor**, and survives a 4-thread search plus a
`Hash` resize and `ucinewgame` churn. The historic blanket zero existed for the Worker's
two read-before-write slice headers (`root_moves`, `limits.searchmoves`); those are
now initialized explicitly by `worker_construct.writeConstructorFields`, and
`construct` zeroes the whole Worker block itself — proven by a 0xAA poison-fill
audit that held bench and every deterministic mode. Every other consumer initializes
what it reads: the TT via `clearState`, the shared-history arenas via the worker
stripe fills, the NNUE arenas via the gapless parse (comptime-asserted in
`nnue_parse`) plus a one-time layer-arena zero. Do not add a `page_alloc` consumer
that assumes a zeroed block.

**The platform imports nothing from the shell.** `reconfigure` is passed the requested
thread count and the `numa.BindPolicy`; a call from here into the shell goes through a hook
in `runtime_hooks.zig`. `arch-report` fails on a declared edge that points up. See
[architecture.md](architecture.md).
