# Search

The search is the engine's decision procedure: given a root `Position` and a set of
limits, it returns a best move. It lives entirely in `src/engine/search/` — an
engine-zone subtree that imports no platform or shell module and reaches the clock,
the UCI options, the output stream, the tablebases, and the thread pool only through
function-pointer seams. For the zones and the module graph, see
[architecture.md](architecture.md); for the leaf evaluation, see
[engine-eval.md](engine-eval.md); for move generation and legality, see
[engine-board.md](engine-board.md).

## Modules

| File | Owns |
| --- | --- |
| **Driver / ID loop** | |
| `search_driver.zig` | `workerStartSearching` — the per-worker entry: prologue, main-thread time-management init, sibling start/wait, best-thread pick, final PV + bestmove emit. Re-exports the search surface |
| `search_id_loop.zig` | `iterativeDeepening` — the depth loop, aspiration windows, MultiPV walk, skill pick, per-iteration time decision |
| `search_id_tb.zig` | The root-move groups with the root in the tablebases: `sameTbGroup`, `promoteBestTbMove` |
| `search_id.zig` | The ID loop's primitives: `ssContext`/`searchIdState` snapshots, `ssTmInit`, thread start/wait/vote wrappers, root-move sort/move-to-front, `skillLevel`/`skillPickBest`, nodestime advance |
| `search_setup.zig` | `buildCtx` — fetches the stable per-search worker state once and assembles the `QCtx` threaded through the recursion |
| `search_emit.zig` | The UCI reporting side: `info` line building, the MultiPV walk (`searchPv`), `currmove`, `bestmove`, the no-moves line |
| `root_move_build.zig` | Builds the `go`-path root-move list and ranks it by DTZ/WDL when tablebases are loaded; produces the `TbConfig` the worker carries, and owns the scratch position and `rankMovesAt` — see [tablebases.md](tablebases.md) |
| `tb_extend.zig` | `syzygyExtendPv` — truncates a tablebase-scored PV to the part that holds the outcome, then walks it toward mate on minimal DTZ — see [tablebases.md](tablebases.md) |
| `tb_extend_source.zig` | The seam the reporter calls to reach `tb_extend`; defaults to returning the PV unchanged |
| `headless_search.zig` | An engine-zone-only "search this FEN at depth N" root: builds one worker, a one-thread pool, a small TT, and drives `iterativeDeepening` with no platform attached |
| **Alpha-beta** | |
| `search_main.zig` | `searchImpl` — a node's Steps 1–13: TT probe, TT cutoff, static eval, razoring, futility, null move, IIR, ProbCut |
| `search_tb_probe.zig` | Step 7's in-search WDL probe: the `tb_config` gate, the `VALUE_TB` scoring, the TT store on a cutoff, and the `Outcome` the node body applies — see [tablebases.md](tablebases.md). Path-imported by `search_main.zig` |
| `search_back.zig` | `runBack` — the move loop and node finalization, Steps 14–24: pruning, singular extensions, LMR, best-move update, TT store, correction-history update |
| `search_qsearch.zig` | `qsearchImpl` plus the primitives shared with the main search: `pvUpdate`, `qCorrectionValue`, `adjustKey50`, `ssAdd`/`ssSub`, `posCapture`, `isShuffling` |
| `search_control.zig` | `checkTime`, `rootUpdate`, `rootTtMove`, `rootInList`, `searchStopped`, `inLastIterPv` |
| `search_acc.zig` | The per-node accumulator/do-move/eval primitives: `doMoveAcc`, `undoMoveAcc`, `evaluateAcc`, `updateSelDepth` |
| `search.zig` | The tuned formulas a node prunes and reduces by: margins, the comptime `reductions` table and the `reduction` it feeds, singular thresholds, `seekMate`, aspiration deltas, `valueToTt`/`valueFromTt` |
| `lmr_history.zig` | `lmrHistory` — the move-loop history scaled into the LMR depth, by reciprocal instead of by divide |
| `search_stats.zig` | The formulas written back to the tables afterwards: the stat bonus/malus and their per-table scales, the prior-countermove fan-out, the LMR stat-score weighting, `correctionValue` and the correction bonuses with the limit they are a quarter of. Path-imported by `search.zig`, which re-exports it, so callers still read these off `search` |
| `search_common.zig` | Shared low-level helpers: `workerHistories`, `captureStage`, `moveIsOk`, the `statsUpdate` gravity update, capture-history indexing |
| **Move ordering** | |
| `movepick.zig` | The staged generator: `initMainStage`/`initProbcutStage`, `nextMove`, the stage selectors, `partialInsertionSort` |
| `movepick_score.zig` | `MovePickerState`/`MovePickerContext`/`SortEntry`, `scoreList`, `scoreValue` |
| `movepick_sort_avx512.zig` | `MoveSorter` — the AVX512F+AVX512DQ vector fast path for `partialInsertionSort`'s leading run — and `routeQuiets`, the one-pass quiet sort at avx512icl |
| `movepick_sort_avx2.zig` | the ranked sort `partialInsertionSort` takes for its leading run at the AVX2 tiers |
| `movepick_history.zig` | The typed row/page views over the history tables and their read helpers |
| **Tables** | |
| `history.zig` | The history *writers*: `updateAllStats`, `updateQuietHistories*`, `updateContinuationHistories`, `updateCorrectionHistory`, `setContHist`, and the per-iteration decay/clear |
| `shared_history.zig` | The shared-history *storage*: large-page arena construct/free/clear/verify and the `sharedOf`/`pawnEntryRow` accessors and the four `*CorrEntry` ones (`pawnCorrEntry`, `minorCorrEntry`, `whiteNonPawnCorrEntry`, `blackNonPawnCorrEntry`) |
| `shared_histories.zig` | The element-count math for the two shared arrays (pure `usize`, unit-tested standalone) |
| `shared_histories_map.zig` | The generic NUMA-index → entry map with construct/free hooks |
| `tt.zig` | The transposition table: `probeTable`, `entrySave`, `entryPenalize`, `hashfull`, resize/clear, generation |
| `timeman.zig` | `init` — the pure time-budget computation: optimum/maximum time from both clocks, increment, movestogo, ply |
| `uci_wdl.zig` | The win-rate polynomial, centipawn conversion, WDL, and the `info`/`bestmove` line formatters |
| **Types** | |
| `search_types.zig` | `SearchStack`; re-exports `PVMoves`, `RootPVMoves`, `RootMove`, `CorrectionBundle` |
| `search_ctx.zig` | `QCtx`, `SsCtx`, `SearchTimeState`, `ZfishIdState`, and the worker-graph accessors |
| `search_values.zig` | The value model: score sentinels, bound/depth enums, mate arithmetic, `isWin`/`isLoss`/`isDecisive` |
| **Seams** | |
| `option_source.zig` | UCI option reads (`intByName`, the Syzygy settings) |
| `output_sink.zig` | The UCI output sink (`printLine`, `isQuiet`, `setLastNodesSearched`) |
| `time_source.zig` | The monotonic clock (`now`) |
| `search_timing.zig` | The `speedtest` interval: `markStart` / `markBestmove` / `reset` / `totalMs` |
| `tb_source.zig` | The Syzygy probe (`probeWdlPos`, `probeFen`, `maxCardinality`) and `ProbeResult` |
| `thread_ops.zig` | The pool operations (`startSiblings`, `waitSiblings`, `waitThread`, `bestThreadWorker`) |

Supporting state lives in `src/engine/state/`: `worker_layout.zig` (the `WorkerLayout`
object graph, `ThreadPool`, `Thread`), `worker_histories.zig` (the per-worker tables),
`root_move.zig` (`RootMove`, `PVMoves`, `RootPVMoves`), `tt_types.zig` (`TtEntry`, `TtCluster`), and
`correction_bundle.zig` (`CorrectionBundle`).

## The pipeline

```mermaid
flowchart TD
    W["search_driver.workerStartSearching<br/>prologue · TM init · start siblings"]
    ID["search_id_loop.iterativeDeepening<br/>depth loop · aspiration · MultiPV"]
    SI["search_main.searchImpl<br/>Steps 1–13"]
    RB["search_back.runBack<br/>Steps 14–24 (move loop)"]
    MP["movepick.nextMove"]
    QS["search_qsearch.qsearchImpl"]
    EV["search_acc.evaluateAcc → NNUE"]
    EM["search_emit<br/>info · bestmove"]

    W --> ID
    ID -->|"searchImpl(root, α, β, depth)"| SI
    SI -->|"depth ≤ 0"| QS
    SI -->|node state| RB
    RB -->|moves| MP
    RB -->|"recurse (child)"| SI
    QS --> MP
    SI --> EV
    QS --> EV
    ID --> EM
    W --> EM
```

`workerStartSearching` runs on every worker. Helper threads go straight into
`iterativeDeepening` and return. The main thread additionally initializes time
management (`ssTmInit`, which also bumps the TT generation), starts the siblings,
runs its own `iterativeDeepening`, busy-waits while pondering or on `go infinite`,
sets the stop flag, waits for the siblings, picks the vote-winning thread (only when
no depth limit is set and skill is disabled — otherwise it keeps its own result), and
emits the final PV and `bestmove`.

`iterativeDeepening` allocates the `SearchStack` array on the Zig stack — sized
`max_ply + 10`, with the root at index 7 and **seven sentinel frames beneath it** — then
loops on depth. The sentinels are not padding: a node reads its ancestors unconditionally,
without a ply test. `updateContinuationHistories` reaches back to `ss-6`, and the correction
path reads `ss-2`, `ss-4` and `ss-6`, so a node at ply 0 or 1 would index below the array if
the frames were not there. Each sentinel is initialized the way a real frame would be if
nothing had been played — `setContHist` with all-`NO_PIECE` indices, which resolves to the
table bases, and `static_eval = value_none` — so the reads return a defined "no prior move"
rather than whatever the stack happened to hold. Removing a frame does not crash; it
silently reads a neighbouring `SearchStack`, which moves the node count. Each depth runs the MultiPV lines; each line runs an
aspiration window around the root move's `average_score`, widening on every fail
high/low (`search.aspirationDeltaGrow`) until the score lands inside the window.

`searchImpl` handles one node's pre-loop work and then hands `runBack` the node
state as an `anytype` struct. `runBack` is an `inline fn`, so the pair compiles to
one function per node type — upstream's single `search<NodeType>` shape — instead
of re-loading the node-state struct across a real call. `runBack`'s move loop
recurses back into `searchImpl` for every child. The two files form a declared SCC — the cycle *is* the
alpha-beta recursion — and `zig build arch-report` lists it as known, so a *new* file
cycle shows up as undeclared instead of hiding behind this one. See
[architecture.md](architecture.md#the-module-graph).

`qsearchImpl` is a call-graph leaf: it self-recurses and never calls `searchImpl`.
`searchImpl` dives into it at `depth <= 0`, on razoring, and from Step 12's ProbCut
verification.

## The node

Three modules define what a node is.

`search_types.SearchStack` is the per-ply state, one array element per ply, addressed
relative to the current ply through `ssAdd`/`ssSub` (`search_qsearch.zig`):

| Field | Role |
| --- | --- |
| `pv` | This node's PV buffer (`?*PVMoves`); non-null only on a PV search |
| `continuation_history` | The `[16][64]` page for this move, set by `setContHist` |
| `continuation_correction_history` | The correction-history page, same indexing |
| `ply`, `current_move`, `excluded_move` | Position in the tree; the move made; the singular-extension exclusion |
| `static_eval`, `stat_score` | The corrected static eval; the move's history score |
| `move_count`, `cutoff_cnt`, `reduction` | Loop and reduction bookkeeping the parent reads back |
| `in_check`, `tt_pv`, `tt_hit`, `follow_pv` | Node predicates |
| `eval_record` | The best static-eval gain among this node's reduced children so far; a child that beats it searches a ply deeper |
| `capture_entry` | The capture-history entry of this ply's capture, keyed on the board before the move, which the stat score and the prior-capture bonus read back |

`search_ctx.QCtx` is the hot context threaded by pointer through the whole recursion.
It is built once per search by `search_setup.buildCtx`, which snapshots the worker's
live member pointers — the accumulator stack, the node counter, the refresh cache,
`nmp_min_ply`, `sel_depth`, `root_depth`, the last-iteration PV, the shared
stop flag, the root-move array — plus a `SearchTimeState`, whose main-thread-only fields
are null on helper threads. Nothing in the recursion re-walks the worker graph.

`search_values.zig` is the value model both search bodies alias: `value_mate`,
`value_inf`, `value_none`, `max_ply`, `value_tb`/`value_tb_win`, the `depth_qs` /
`depth_unsearched` / `depth_none` sentinels, the four `bound_*` flags, `mateIn` /
`matedIn`, and the `isValid`/`isWin`/`isLoss`/`isDecisive`/`isUndecided` predicates.
`-value_inf` marks a move no search has scored, so it is no loss and not decisive;
`isUndecided` leaves out both the decisive values and the infinite ones, and `isLossOrInf`
is the one comparison the node steps make where a loss and `-value_inf` answer alike. Both search
bodies alias it. `search.zig` cannot: a Zig file belongs to exactly one module and
`search_driver` already path-imports this one, so `search.zig` restates the same
constants privately and the two are kept in step by hand.

Bounds are the usual fail-soft alpha-beta: `alpha`/`beta` narrow through the tree,
`best_value` may fall outside the window, and mate-distance pruning clamps them to
`matedIn(ply)` / `mateIn(ply+1)`. The node type is **comptime** — `searchImpl` takes one
`comptime kind: NodeKind` (`.root` / `.pv` / `.non_pv`), which is upstream's
`template<NodeType>` made unwriteable: the two-boolean form admitted a non-PV root, a
fourth combination the search does not have. `pv_node` and `root_node` are derived from
it; only `cut_node` is runtime, and `all_node` is derived. `runBack`
takes its node state as `anytype`, so it specializes per node type too.

The PV is a fixed `PVMoves` buffer per node. A child's PV is spliced into the parent's
by `pvUpdate` only when that move ran a real PV search; the child pointer is optional
and null means "the PV is just this move".

A **root** move's PV is a different carrier. `RootPVMoves` grows and owns its buffer,
because `syzygyExtendPv` walks a tablebase line toward mate and that walk ends at mate, a
draw or the clock — never at a ply count ([tablebases.md](tablebases.md)). Each
`RootMove` holds its own, so the three permutations of the root-move list in
`search_id.zig` (`stableSortRoot`, `moveToFront`, `skillSwapBest`) carry ownership with
the element and need no special case; a copy is `copyFrom`, never a struct assignment. The
two carriers meet in exactly one place: `PVMoves.assignTruncated` takes a root PV clamped
at `max_ply` for the follow-PV memory, which is upstream's
`PVMoves::operator=(const RootPVMoves&)`.

### The steps

Upstream numbers a node's work Step 1–24 and the port keeps the numbering in comments, so
a step is greppable across both trees. Steps 1–13 are `searchImpl`, 14–24 `runBack`.

| Step | Does |
| --- | --- |
| 1–3 | Initialize the node; bail on an aborted search, an immediate draw, or `max_ply`; clamp `alpha`/`beta` by mate distance |
| 4 | Probe the TT |
| 5 | Compute the static eval, correct it (below), and derive `improving` / `opponent_worsening`; then adjust the depth in hindsight, from the reduction the parent applied and what the eval did since |
| 6 | Cut off early at a non-PV node on a stored value whose bound covers the window and whose depth suffices; a window-bound mismatch that was the cutoff's only obstacle penalizes the now-useless entry instead |
| 7 | Probe the tablebases — gated on `worker.tb_config.cardinality`, see [tablebases.md](tablebases.md) |
| 8 | **Razoring**: an allNode whose eval sits below `alpha - razorMargin(depth)` drops straight into qsearch — a fail-low cutoff, so it is taken at the node type opposite to null-move pruning's cutNode — stood down while `seekMate` holds, so a mate hunt is not razored away |
| 9 | **Futility**: return early when `eval - futilityMargin(...) >= beta`, off the TT-PV path, below `futilityDepth(seek_mate)` — 19 normally, 6 while `seekMate` holds, so mating lines stay searched |
| 10 | **Null move** (below); its reduction halves while `seekMate` holds |
| 11 | **Internal iterative reduction**: with no TT move, not an all-node, at depth ≥ 6, shed one ply rather than searching a badly ordered node at full depth |
| 12–13 | **ProbCut**: a shallow search at a raised beta to prove a capture refutes the node; then the deep-ProbCut TT idea, stood down while `seekMate` holds |
| 14 | The move loop — `movepick.nextMove` per move (below) |
| 15 | Prune at shallow depth: late-move, futility, SEE and history pruning per move |
| 16 | **Singular extension**: re-search excluding the TT move to test whether it is the only move that holds; a probe that instead fails high over beta multi-cuts the node (below). Skipped while `seekMate` holds |
| 17–21 | Make; compute and apply LMR — while `seekMate` holds, a quarter more for a non-checking move and a quarter less for a checking one — then a full-depth search on a fail-high and a full-window PV search on the first move; unmake |
| 22–24 | Record a new best move; resolve mate/stalemate and the fail-high bookkeeping; write the entry to the TT |

**`seekMate`** is the one predicate read from the ROOT rather than from the node. The
iterative-deepening loop asks `search.seekMate(threshold, root_moves[pv_idx].previous_score)`
once per root line, before its aspiration searches, and leaves the answer in
`QCtx.seek_mate`, so every re-search of the line reads the same value however the root
move's score moves in between. It reads the PREVIOUS score because a MultiPV line past the
first carries `-VALUE_INFINITE` after a fail low, and that value never seeks a mate. It
holds once the line scored past `search.seekMateThreshold`, `750 + 220000 / root_depth²`,
computed once per iteration — a curve
that falls from 2950 at depth 10 through 1609 at 16 towards 750, so a decisive win or a
mate, in either direction, triggers it sooner the deeper the root has gone. It replaced a
step (depth 16 and a flat 2000) that a line evaluated just under 2000 could sit beneath
for every iteration. While it holds the search narrows onto forcing lines: razoring
(Step 8) and the deep-ProbCut return (Step 13) stand down, futility (Step 9) cuts off at
depth 6 instead of 19, the null move (Step 10) halves its reduction, the singular
extension (Step 16) stands down, and LMR reduces a non-checking move a quarter more and a
checking move a quarter less — so the tree stops re-proving the moves around a line the
root has already resolved and collapses onto the line itself.

**Null move** (Step 10) is the one step whose mechanics differ visibly from an ordinary
child. It runs only on a cut-node whose static eval clears `nullMoveThreshold`, with no
excluded move, with non-pawn material for the side to move, at or above
`ctx.nmp_min_ply`, and with `nullMoveBetaOk(beta)` — a flat `beta >= -2000` floor rather
than the `!isLossOrInf(beta)` test the other steps use. The stricter floor is load-bearing:
`nullMoveReduction` scales `R` with how far the static eval clears beta — one ply per 256,
capped at half the node's ply (upstream 3e8fde754) — and without it
that deeper reduction costs mate finds when beta is already in decisive territory. An
odd-numbered worker reduces one ply less, so Lazy SMP's helpers search different trees. While
`seekMate` holds, `R` is halved after it is computed.
`doNullMove` touches **no accumulator** — passing is not a move, so
there is no feature delta to apply — and the stack records the move as `65` with the
all-`NO_PIECE` continuation-history page, so `ss-1` resolves to the table base rather than
to a real `(piece, to)` page. At depth 16 or above a fail-high is not trusted directly: the code
arms `nmp_min_ply`, re-searches at the reduced depth without null move, and only returns
the null value if that verification also fails high. `nmp_min_ply` is what stops the
verification search from recursing into another null move.

The **aspiration window** wraps each MultiPV line. `delta` starts from
`aspirationInitialDelta(thread_idx, mean_squared_score)` — seeded per thread, so helper
threads search different windows — and the window opens around the root move's
`average_score`, not its last score. A fail low pulls `alpha` down and resets
`failed_high_cnt`; a fail high pushes `beta` up and increments it, and `adjusted_depth`
sheds a ply per failed-high so a node that keeps failing high is not re-searched at full
depth. The shortening ends with the line: the next iteration starts at full depth.
`aspirationDeltaGrow` widens `delta` each time round. The window's width reaches no
node: LMR discounts a PV node by a flat 512 instead of scaling with it, so a failing
aspiration no longer shrinks the search effort beneath it.

## Quiescence

`search_qsearch.qsearchImpl` resolves the tactics at a leaf so the eval is never taken in
the middle of a capture sequence. It is a **call-graph leaf**: it self-recurses and never
re-enters `searchImpl`, which is why the pair `searchImpl ↔ runBack` is the only file
cycle in the tree. `searchImpl` enters it at `depth <= 0`, from razoring, and from Step 12's ProbCut probe.

Its own steps are numbered 1–10, and the shape differs from the main search in four ways
that matter:

- **One depth, not many.** Every qsearch node runs at the `depth_qs` sentinel, so the TT
  cutoff at Step 3 tests `tt_depth >= depth_qs` rather than a real depth, and the Step-10
  store writes `depth_qs` itself — never a real depth, which is what keeps a qsearch entry
  from ever satisfying a main-search probe. `depth_unsearched` belongs to the stand-pat
  early return, which searched nothing at all.
- **Stand pat.** Not in check, the static eval is a lower bound on the node — the side to
  move may simply decline every capture. If it already clears `beta` the node returns
  immediately, blended by `qsearchStandPatBlend` — the value is the clamped static eval or a
  TT value already refused when decisive, so the blend always applies — and stores the raw
  eval with no value and no bound when the probe missed. Otherwise it raises `alpha`. **In check there
  is no stand pat**: `best_value` starts at `-value_inf`, because declining is not legal
  and every evasion must be searched or the node would claim a bound it has not proved.
- **Captures only, evasions when in check.** `initMainStage` is handed `depth_qs`, which
  selects the qsearch entry stage (`qsearch_tt` → `qcapture_init` → `qcapture`) or the
  evasion chain when there are checkers.
- **Futility per move.** With `futility_base` set from the static eval, a non-checking
  move that neither recaptures on `prev_sq` nor promotes is dropped once `move_count > 2`,
  or when `futility_base + piece_value[captured] <= alpha` — the capture cannot lift the
  node into the window even if it wins the piece outright.

Step 9 resolves mate: with no legal move found **and in check**, the node is mate and
returns `matedIn(ply)`. Outside check it normally cannot conclude stalemate, having generated only captures — so
it returns `best_value`, which stand pat has already made a valid lower bound. The one
exception is the case it can prove cheaply: no non-pawn material, every pawn push blocked
and a captured piece of at least knight value on the previous ply, where Step 9 runs
`movegen.generateLegal` once and returns `value_draw` on an empty list.

## Move ordering

`movepick.nextMove` is a staged generator: it never builds one big sorted list, and it
generates a category only when the stage that consumes it is reached. `state.stage`
starts at `initMainStage(has_checkers, has_tt_move, depth)` — which selects the main,
evasion, or qsearch entry stage and skips the TT stage when there is no TT move — or
at `initProbcutStage` for ProbCut.

```mermaid
flowchart LR
    subgraph main["main (depth > 0)"]
        A[main_tt] --> B[capture_init] --> C[good_capture] --> D[quiet_init] --> E[good_quiet] --> F[bad_capture] --> G[bad_quiet]
    end
    subgraph ev["in check"]
        H[evasion_tt] --> I[evasion_init] --> J[evasion]
    end
    subgraph qs["qsearch"]
        K[qsearch_tt] --> L[qcapture_init] --> M[qcapture]
    end
    subgraph pc["ProbCut"]
        N[probcut_tt] --> O[probcut_init] --> P[probcut]
    end
```

The TT stage returns the TT move unchecked (the caller has already tested it with
`legal`, and skips the stage when that fails). Every later stage emits only legal moves,
so the search loops take what the picker hands them without re-testing a move.
`capture_init` generates captures, scores them, and fully sorts them;
`good_capture` re-tests each with `seeGe` against a threshold derived from its own
score and demotes the failures into the bad-capture region in place. `quiet_init`
generates quiets and *partially* sorts them — `partialInsertionSort` only inserts
entries at or above a depth-scaled limit, leaving the tail unordered — so
`good_quiet` walks the sorted head and `bad_quiet` sweeps the remainder after the bad
captures. Where the limit lies at or below the good-quiet threshold, every move behind the
first loser is a loser, so the sweep starts where the good walk stopped; above it a loser may
sit anywhere and the sweep starts at the first quiet. `skip_quiets`, set by the caller's move-count pruning, short-circuits both
quiet stages.

At `use_avx512_sort` (AVX512F + AVX512DQ — `movepick_sort_avx512.zig`),
`partialInsertionSort` sorts its leading run of up to 16 qualifying moves in two
parallel 512-bit registers (`MoveSorter.sorted_moves` / `.sorted_values`) instead of
shifting elements one at a time: each insertion is one masked-expand instruction per
register (`llvm.x86.avx512.mask.expand.v16i32`, gated by a mask built from
`llvm.x86.avx512.kadd.w`), and `write` reassembles the 8-byte `SortEntry` pairs with
`llvm.x86.avx512.vpermi2var.d.512`. The scalar loop finishes anything past the
16-move cap or below the AVX512DQ tier, and the two must agree bit-for-bit — a
different tie-break order changes the move loop and therefore the search tree, which
is why `SortEntry` is `extern` (pinning `raw_move`+`reserved` as the 4-byte "move"
lane at offset 0, `value` as the lane at offset 4 — a plain struct sorts by
descending alignment and puts `value` first) and why the module carries its own
cross-check test against an independent scalar reference, not just against
`partialInsertionSort` itself. A list of two skips the registers: compare and swap.

At `use_avx2_sort` (AVX2 without that pair — `movepick_sort_avx2.zig`) the leading run is up
to 32 qualifying moves. The limit test takes four moves a vector, and the walk visits only the
moves whose bit is set. Each move is then written to the slot its rank names: the count of keys
above its own, where the key is `32 * score - index`, so no two are equal and one compare a lane
settles ties. The scalar loop finishes a longer run.

At `use_route` (VBMI + VBMI2 as well, so avx512icl) a quiet list of 3 to 64 moves skips
both and goes through `routeQuiets`, upstream's `route_quiets`. It works out where every
entry ends up before writing any. The moves at or above the limit become keys
`64 * score - index`, which a bitonic network sorts into the insertion sort's order, ties
included. The rest follow the chain of slots the scalar pass drags them along, which six
compositions of a 64-byte map resolve. Moves and scores then come from registers, in blocks
of 16 stored unmasked: like the move generator's, the store relies on the 256-entry buffer
always having headroom past the 218 moves a position can yield.

`movepick_score.scoreList` scores a whole generated list in one pass, specialized at
comptime on the kind (`captures` / `quiets` / `evasions`):

| Kind | Score |
| --- | --- |
| captures | capture history + 7 × captured piece value |
| quiets | 2 × main history + 2 × pawn history + the continuation sum + a threat term + the low-ply bonus + a check bonus |
| evasions | capturing evasions by captured value above a large offset; others by main history + continuation history |

The quiet score reads the continuation history at slots 0, 1, 2, 3 and 5; the threat
term uses per-piece-type "attacked by a lesser piece" bitboards built once per list
from the `threats` in `StateInfo` (`movegen.threatsBy`, filled on first read); the
low-ply bonus applies only below `low_ply_history_size` (the constant the scorer reads is
`movepick_score.zig`'s; `movepick.zig` carries a second copy); the check bonus requires
both a check square and `seeGe`. Every table base is hoisted out of the per-move loop,
which is the shape upstream c1bca2896 converged on, and the constant weights on the piece
values are folded into the tables at comptime.

The tables come from the `MovePickerContext` the caller fills in — main, low-ply,
capture, up to six continuation pages, and the shared pawn history
(`movepick_history.zig` holds the typed row/page views and read helpers).
`scoreList` unwraps each kind's tables into locals once per list, before the scoring
loop: Zig has no type-based alias analysis, so anything still read through the
context would be re-loaded on every iteration after the `outputs` store. The ProbCut
context deliberately passes only capture history; the rest are null.

## Heuristics and tables

**Per-worker** (`state/worker_histories.zig`, embedded in `WorkerLayout.histories`, a
contiguous `i16` prefix):

| Table | Shape | Indexed by |
| --- | --- | --- |
| `main_history` (butterfly) | `[2][65536]` | side to move, raw move |
| `low_ply_history` | `[5][65536]` | ply, raw move — refilled every search by `fillLowPlyHistory` |
| `capture_history` | `[16][64][2][8]` | moved piece, to-square, to-square attacked, captured type |
| `continuation_correction_history` | `[16][64] → [16][64]` | (piece, to) → (piece, to) |
| `tt_move_history` | scalar | — |

**Shared per NUMA node** (`shared_history.zig`, `state/shared_history_types.zig`),
allocated from large pages and pointed to by `WorkerHistories.shared_history`:

| Table | Element | Indexed by |
| --- | --- | --- |
| `correctionHistory` | `[2]CorrectionBundle` (pawn pair / minor / non-pawn white / non-pawn black) | Zobrist key `>> 1` & mask, then colour; the pawn pair by whether any queen is on the board |
| `pawnHistory` | a `[16][64]` `i16` page | pawn key `>> 1` & mask |
| `continuationHistory` | `[2][2]` of `[16][64] → [16][64]`, relaxed-atomic entries | in-check, capture, then (piece, to) → (piece, to). A fixed-size block, not key-masked — and **shared**, so an edit to it needs `tsan-race`, not just `parity` |

Both are power-of-two sized — `shared_histories.sharedHistoriesSizes` scales each base
size by `nextPowerOfTwo(threads on the node)` — so indexing is `key >> 1 & mask`. The shift
is upstream's, since 20584a026 put the side to move in bit 0 of every key: upstream reads
the pawn, minor-piece and non-pawn keys with the side folded into bit 0 and indexes ONE
bundle in a table twice the rows; the stored keys here keep bit 0 clear, so that bit picks
between the two bundles of row `key >> 1` — the `[row][colour]` pair this table holds.
`shared_histories_map.zig` maps NUMA index → block with construct/free hooks, and
`clearSharedHistory` clears only this thread's partition of the arrays.

Every one of these tables but the scalar `tt_move_history` resets to a **non-zero** `i16`
default — `-5`, `105`, `-731`, `5`, `-1292`, `-553` — so none of the clears is a byte-pattern `@memset` and a scalar
store loop would stay scalar (see [the hand-vectorization rule](idiomatic-zig.md#vectorize-integer-hot-loops-by-hand--the-toolchain-will-not)).
`shared_history.fillI16` broadcast-stores them instead, and both the shared clear and the
per-worker clears in `history.zig` go through it, so there is one width to tune. The
per-iteration `ageMainHistory` decay is hand-widened the same way: sign-extend a block of
`i16`, scale, and truncate-divide in registers. Each clear runs in an exclusive phase —
per-worker, or striped disjointly by `thread_idx` — so the plain stores need no atomics.

All history entries update by the same gravity rule, `search_common.statsUpdate`:
`v += clamped - v * |clamped| / D`, which pulls the entry toward `[-D, D]`.
`history.zig` owns every write. `updateAllStats` credits the best move and debits the
searched-but-rejected quiets and captures, with a running malus decay;
`updateContinuationHistories` walks the `ss-1 .. ss-4` and `ss-6` pages with
per-distance weights, stopping after `ss-2` when in check. `ss-5` is not walked: move
ordering stopped reading it first, and the update followed.

**Correction history** adjusts the raw NNUE eval into `ss.static_eval`.
`qCorrectionValue` gathers the four shared correction values plus the `ss-2`, `ss-4` and
`ss-6` continuation-correction entries and applies `search.correctionValue`;
`search.toCorrectedStaticEval` folds the result into the eval. After the move loop,
`updateCorrectionHistory` nudges all seven back toward the observed search/static-eval
delta — only when the node is not in check, the best move is not a capture, and the sign
of the eval error agrees with whether a best move was found.

There are **two** writers, not one. The Step 16 multi-cut return (`search_back.zig`)
writes as well: when the singular probe fails high over beta the node returns
immediately, and that return would otherwise discard a proof that the static eval was
too low, so it nudges the same tables by `search.multiCutCorrectionBonus` first — again
only off-check, and only when the probe's value actually exceeds `ss.static_eval`. Both
writers clamp into ±`CORRECTION_HISTORY_LIMIT/4`.

**The transposition table** (`tt.zig`, layout in `state/tt_types.zig`) is a flat array
of `TtCluster`, each holding a `keys` word and `cluster_size` `TtEntry` records. Both structs
are `extern`, and that is load-bearing twice over: a plain Zig struct leaves field order
unspecified and this toolchain *does* reorder it, which would break upstream's stated
"fields in the order `probe()` accesses them" property, and would let a future compiler
change the cluster stride that the table sizing arithmetic depends on. A comptime block
asserts every `@offsetOf` plus upstream's own `sizeof(Cluster) == 32`.

The cluster's `keys` word packs the three entries' **tags** — the low `key_bits` (21) bits
of each position key, entry `i` at bit `21 * i` — since upstream ff3a6c508 widened them from
16 bits inside each entry; the cluster is found by the key's *high* bits, so the tag is what
disambiguates within it. Each entry is then eight bytes:

| Field | Width | Holds |
| --- | --- | --- |
| `depth8` | `u8` | the depth, **biased** by the `depth_none` offset so the unsearched value maps to 0 |
| `gen_bound8` | `u8` | three fields in one byte: generation in bits 0–4, bound in bits 5–6, is-PV in bit 7 |
| `move16`, `value16`, `eval16` | | the stored move, the mate-corrected value, the raw static eval |

`depth8` being biased is what makes `depth8 != 0` the occupancy test, and that single fact
is why the saturating subtraction below is not optional.

`probeTable` compares the key's tag with all three at once — xor it into every block, and
upstream's borrow trick `(x - lsb) & ~x & msb` sets bit 20 of the first block that matched,
exactly, since nothing below a match can borrow — and returns the hit data *and* a writer
pointer, so a node probes once and stores through the same slot, rather than re-deriving
the address. Upstream's writer is a (cluster, index) pair, because a store rewrites the
tag word as well as the entry; zfish keeps one pointer and `entrySave` recovers both
halves from the address, which is why `TtCluster` is aligned to its own 32 bytes. On a miss the writer is the **replacement victim**, chosen by minimising
`depth8 - 8 * relativeAge`: depth is worth keeping, but each generation of staleness is
worth eight plies of it, so a deep entry from an old search loses to a shallow fresh one.
`entryRelativeAge` subtracts modulo the 5-bit generation field, so the counter wrapping is
correct rather than merely tolerated.

**Every field is read and written as a relaxed atomic.** Upstream states that racy
concurrent updates between threads are intended; relaxed is what makes that race *defined*
instead of undefined, and it forbids the compiler tearing a field or rematerialising a
load after the key comparison it was checked against. It is not ordering — no field is
ordered against any other, exactly as upstream. A torn entry is therefore possible and
harmless: the key check rejects it, and a move that is wrong for the position is refused
by `legal` before it is ever played.

`hashfull` samples the first 1000 clusters and counts entries that are occupied *and*
within `max_age` generations, so the figure reports the table's useful occupancy rather
than how much of it has ever been touched. `adjustKey50` (`board/move_do.zig`, re-exported as `search_qsearch.adjustKey50`
for its existing callers) perturbs the key near the 50-move boundary so positions
differing only in rule50 hash apart; it lives in the board zone because `doMove` needs it
too (below), matching upstream keeping `adjust_key50` on `Position` itself.

One TT prefetch precedes every move. `doMoveAcc` issues a `tt.prefetch` for the child
cluster *before* making the move — keyed by `move_do.prefetchKey`, an approximate post-move
key (from/to/captured psq toggles, side flip, and the rule50 mix; castling/en-passant/
promotion left wrong, so those rare moves prefetch an unused line) reached through the same
`firstEntryIndex` the probe uses. `doMove` used to hint the same cluster again on the exact
key; for every other move that is the same line, and upstream ed2f9bdce removed it as a
duplicate. Beside it, and equally approximate, go the three continuation-correction entries
the child will read: its `(ss-2)`, `(ss-4)` and `(ss-6)` are this node's `ss-1`, `ss-3` and
`ss-5`, addressed
by `history.contCorrIndex` — the same derivation `setContHist` pages with, so the hint
cannot drift from the load — off the pre-move moved piece, which castling and promotion
make approximate the same way. `doMove` itself then issues a second, EXACT round of prefetches once the
child's correction-history keys are all final — the four correction bundles (`pawn_key`,
`minor_piece_key`, `non_pawn_key[0]`, `non_pawn_key[1]`) and the specific `[pc][to]` slot of the pawn-history
row (`pawn_key` into `SharedHistories.pawn_data`, then `pc * hist_square_nb + to` within
that row — the exact slot `history.zig`'s quiet-history update reads, not the row base;
`pc`/`to` are the mover's identity and destination, matching upstream's own locals at the
same point, including their reassignment to the king's square for castling) — with the
checkers scan, `setExtraBitboards` and the repetition walk still to run as free lead
time before any of these lines are read. This second round
takes an optional `move_do.PrefetchBank` (the shared-history pointer): `null` for every
non-search make (`doMoveState` — perft, root building,
tablebase walks, tests — and `search_acc.verifyDoMove`'s TT-move verification make, which
is unmade before any node runs on it); only `doMoveAcc`, the real search move-maker,
builds one. **Mate scores are re-based across the table boundary** (`search.valueToTt` /
`valueFromTt`). A mate score in the search means "mate in N plies **from the root**", but
an entry is reachable at a different ply than the one that stored it, so storing that
number directly would make the mate appear nearer or further the second time the position
is reached. `valueToTt` converts to plies-from-*this node* on the way in (`v + ply` for a
win, `v - ply` for a loss) and `valueFromTt` converts back on the way out. The read
direction additionally takes `rule50`, because a mate score is only true if the 50-move
counter does not intervene first — a stored win near the boundary is downgraded rather
than believed. The generation advances once per search in `ssTmInit`; `entryPenalize`
decrements a stored depth when a TT entry's window bound is the only reason a cutoff was
refused. That decrement — and the secondary aging in `entrySave` — **saturates at zero**
(`depthSaturatingSub`), never wraps. The table is shared across all workers and accessed
without locks, so the subtraction is racy by design: `depth8` is a `u8` and `depth8 != 0`
is the occupancy test, so a wrapping decrement would turn a penalised shallow entry into
the deepest entry in the table and make a cleared slot read as occupied. The clamp is what
makes the lock-free write safe.

## Time management and stopping

`timeman.init` is pure: given BOTH clocks, the increment, `movestogo`, ply, move overhead,
and the ponder flag, it returns `optimum_time` and `maximum_time`. `ssTmInit`
(`search_id.zig`) builds its input from the worker's limits and root position plus the
`nodestime`, `Move Overhead`, and `Ponder` options, and writes the outputs back into
the manager's `tm`.

**Every budget a reader can reach carries a value this search wrote**, including on the
early return. `init` returns early when `time[us]` is zero, and the readers are gated by
`use_time_management` — which is `time[WHITE] or time[BLACK]` (`search_setup.zig`), so it
is true whenever *either* side has a clock. `go btime N` with White to move therefore
passes the guard and takes that return. Leaving the two members alone there is not "no
time management", it is the **previous search's**: `go wtime 200 btime 200` followed by
`go btime 1000` stopped at depth 6 in about a millisecond, spending a budget that belonged
to the move before it, and on the first search of a process they were still zero — an
instant move at depth 3. Neither is a decision anybody made, so the path writes
`timeman.no_bound` (half of `i64`'s range, so the sums formed against `maximum` cannot
overflow). The value chosen *is* the behaviour on that input: zero is an instant move,
`no_bound` is a search that runs until something else stops it, and that is the answer
that cannot lose a game on a clock the caller never sent. Upstream reads two
*uninitialised* members here, so there is no upstream behaviour to be faithful to.

The **move horizon** `mtg` falls toward `scaled_time * 0.05` under one second, but only
when the caller sent no `movestogo`: in a cyclic time control that token is the real
number of moves before the clock is topped up, so shrinking the horizon below it budgets
each move as though the session ended at the next control, and the engine flags.

A **clock deficit** shrinks the optimum budget: `opt_scale` is scaled by
`1 + 0.9 * min(time_advantage, 0)`, where `time_advantage` is the signed clock difference over
their sum, so being ahead changes nothing and being far behind cuts the budget toward a
tenth. Two cases escape it, and both are load-bearing rather than tidy: under `nodestime`
the opponent's node budget is not derivable deterministically (and `time[us]` has already
been rewritten to a node count), and on `movestogo == 1` an opponent who has already moved
carries the next cycle's increment while we do not, so the deficit reads far larger than it
is and the cut would favour blunders.

The **scaled clock** the horizon and the `log10` terms both read is floored at 1, because
under `nodestime` a budget smaller than `npmsec` divides to zero, which reaches `log10` as
`-inf` and leaves `optimum_time` an unrepresentable float.

Neither path is reachable by any gate in this repo — the bench and every differential are
node-limited, so nothing here runs a clock — which is why `timeman.zig`'s own unit tests
are what hold them.

`nodestime` and `movetime` reach the same return — both leave `time[us]` zero — and
neither reads these members: `use_time_management` is false without a clock, and
`lim_movetime` is compared separately in `checkTime`. `movetime` is nevertheless
*converted* before that return: under `nodestime` `checkTime`'s `elapsed` is a node count,
so `init` scales `limits.movetime` by `npmsec` beside the clock and the increment it
already scales, and `go movetime N` stops after N milliseconds' worth of nodes rather than
after N of them.

Two mechanisms stop a search.

**The per-node check.** `search_control.checkTime` runs at the top of every
`searchImpl` node but is a no-op off the main thread (`calls_cnt` is null there). It
decrements a counter and only does real work when it hits zero, then re-arms it —
scaled down from 512 when a node limit is set, so a node-limited search overshoots by
a bounded amount. `startThinking` zeroes the counter, so the first node of every search
does that work and a limit smaller than what the last search left in it still holds. It raises the shared stop flag when `use_time_management` is on and
either the elapsed time exceeds `maximum_time` or `stop_on_ponderhit` is set, when a
`movetime` limit is reached, or when the node limit is hit. It never stops while
pondering. A Step-7 tablebase probe zeroes the counter (`tbForceTimeCheck`, upstream
search.cpp:917), forcing the next `checkTime` to do real work — probes touch disk, so
elapsed time is re-read promptly after each one.

**The per-iteration decision.** At the end of each depth the main thread looks at `movetime`
again, since extending a tablebase PV takes time and no nodes for `checkTime` to count, and
under a clock computes
whether to start another iteration, from the falling-eval trend, the depth since the
best move last changed, the summed cross-thread `best_move_changes`, and the best
move's node effort share. Under MultiPV both the trend and the share read the FIRST line:
the falling eval compares `root_moves[0].score`, not the last line's search result, against
`SearchManager.iter_value`, which the last search fills with the score it ended on, and the
effort share divides by the nodes searched when that line finished (upstream afc3e378c);
over budget it either sets `stop` or, when pondering, arms
`stop_on_ponderhit`. Otherwise it sets `threads.increase_depth`, which the next
iteration reads to soften the aspiration depth reduction. The mate limit stops the
search once a mate within `limits.mate` is proven.

The stop flag itself is one byte in the `ThreadPool`, read and written with monotonic
atomics (`searchStopped`, `ssSetStop`). Every node checks it; `runBack` returns
`value_draw` immediately when it is set, and the ID loop discards the aborted line.

**nodestime** replaces the clock with the node counter. When `tm.use_nodes_time` is
set, both `checkTime` and `idElapsed` read the **pool's** node count
(`poolNodesSearched`, summed across the node's workers — upstream's
`threads.nodes_searched()`) instead of `time_source.now()`, `timeman.init` converts the
time budget into a node budget, and `ssNpmsecAdvance` debits that pool node count from
`tm.available_nodes` after the search. This makes a time-limited search reproducible.
The debit reads `limits.npmsec`, which `init` sets only past its no-clock return, as
upstream sets it: a `go depth N` or `go movetime N` leaves `available_nodes` at -1 for the
next clocked search to initialise. Debiting there turned -1 into 0, and the clocked search
after it moved at depth 1 on an empty budget (the `nodestime` gate's `after-depth` row).

A **cyclic** control (40/10 and friends) tops the clock up every N moves, which a real clock
gets for free and a node budget does not: `timeman.init` therefore records what one cycle is
worth (`tm.cyclic_budget`, the first limit MINUS the increment already inside it) and the
`movestogo` the previous search saw (`tm.previous_movestogo`, reset by `clearTimeman`). When
`movestogo` climbs back instead of counting down, one cycle is added to `available_nodes`.
Without it the whole session was budgeted as a single cycle and the engine flagged.

All wall-clock reads go through `time_source.now`, so the engine never calls an OS
clock directly.

## Parallel search

Every worker searches the same root independently, sharing the transposition table
and the per-NUMA-node histories; the engine drives the pool only through the
`thread_ops` seam, and the reported move is chosen by thread voting. The pool, the
worker lifecycle, the shared-vs-per-worker split, NUMA replication, and what is
deterministic under threads are covered in
[multithreading.md](multithreading.md).

## The engine seams

`engine/` is a library: the transitive closure of every engine module stays inside
`engine/`, and `zig build engine` compiles and tests it with no platform or shell
linked. But a search must read UCI options, print `info` lines, probe tablebases, read
a clock, and start threads — all of which live *above* it. Importing them would invert
the zone stack and create a cycle.

Each is instead a **hook**: a `pub var` function pointer in an engine leaf, defaulted
to a headless-correct implementation, that the composition root overwrites at startup.
See [architecture.md](architecture.md#the-composition-root-and-the-cycle-break-hooks).

| Seam | Reached for | Default when unregistered |
| --- | --- | --- |
| `option_source.zig` | `MultiPV`, `Skill Level`, `UCI_Elo`, `UCI_LimitStrength`, `nodestime`, `Move Overhead`, `Ponder`, `UCI_ShowWDL`, the Syzygy settings | 0 / false — **search-affecting** |
| `output_sink.zig` | every `info` and `bestmove` line | drop the line — **degraded**: right move, no answer |
| `tb_source.zig` | Step 7's WDL probe, root ranking — see [tablebases.md](tablebases.md) | "no tablebases" — genuinely safe |
| `time_source.zig` | time management, elapsed, the skill RNG seed | a monotonic counter — safe, but in ticks |
| `thread_ops.zig` | start/wait siblings, best-thread vote | single-threaded — **search-affecting** |

The failure modes differ, and each hook declares its own in its `//!` header rather
than being blanket-panicked: `tb_source`'s and `time_source`'s defaults are the
*correct* answer with the subsystem absent, while `option_source`'s and
`thread_ops`'s are correct only because every root is accounted for — the shipped
`main.zig` registers them before the engine is reachable, and the headless roots are
genuinely single-threaded with no option model. `zig build hook-lint` bounds the set:
it ratchets the count and requires each hook to declare a failure mode. See
[CONTRIBUTING](../CONTRIBUTING.md) for the gates.

`headless_search.zig` is what the seams buy. It builds a worker, a one-thread pool, a
manager, a small TT, and a shared-history block, registers a deterministic option
source (skill off, MultiPV 1), and drives `iterativeDeepening` — a complete
depth-limited search rooted entirely in `engine/`, with no platform attached, usable
from unit tests and fuzzers.
