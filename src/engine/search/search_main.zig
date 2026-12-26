// COMPONENT: treat search_main.zig + search_back.zig as ONE component, deliberately.
//
// Form the file graph's only import cycle (searchImpl <-> runBack), and treat it as
// not a layering defect to be fixed: it IS the alpha-beta recursion. searchImpl runs
// a node's Steps 1-13, hands the node state to search_back's move loop (Steps 14-24),
// and that loop recurses back into searchImpl for each child. Read the cycle as the
// algorithm; splitting the file did not split the recursion. Per Lakos, answer a
// legitimate cycle by NAMING the component, not breaking it -- so do not "fix"
// this by inverting an import or threading a function pointer. That would buy nothing
// and cost an optimizer barrier on the hottest path in the engine.
//
// `zig build arch-report` lists this SCC as KNOWN, deliberately: a NEW file
// cycle shows up as UNDECLARED and fails the gate, instead of hiding behind the one
// everybody has learned to ignore.
//
// Run the main alpha-beta search. searchImpl recurses on itself and dives into
// qsearchImpl (search_qsearch) at depth 0; it never calls the
// iterative-deepening driver or the worker-start glue. iterativeDeepening
// (search_id_loop) imports it.

const std = @import("std");
const worker_layout = @import("worker_layout");
const tt = @import("tt");
const movepick = @import("movepick");
const search = @import("search");
const worker_histories = @import("worker_histories");
const position_types = @import("position_types");
const search_types = @import("search_types");
const NodeKind = search_types.NodeKind;
const search_ctx = @import("search_ctx");
const search_acc = @import("search_acc");
const tb_source = @import("tb_source");
const board_core = @import("board_core");
const legality = @import("legality");
const repetition = @import("repetition");
const move_do = @import("move_do");
const shared_history = @import("shared_history");
const search_common = @import("search_common");
const workerHistories = search_common.workerHistories;
const captureStage = search_common.captureStage;
const moveIsOk = search_common.moveIsOk;
const statsUpdate = search_common.statsUpdate;
const main_history_limit = search_common.main_history_limit;
const pawn_history_limit = search_common.pawn_history_limit;
const captVal = search_common.captVal;
const captEntry = search_common.captEntry;
const history_mod = @import("history");
pub const updateQuietHistoriesWorker = history_mod.updateQuietHistoriesWorker;
pub const setContHist = history_mod.setContHist;
pub const setContHistBasePlane = history_mod.setContHistBasePlane;
pub const updateContinuationHistories = history_mod.updateContinuationHistories;
pub const updateAllStats = history_mod.updateAllStats;
pub const updateCorrectionHistory = history_mod.updateCorrectionHistory;
const Position = position_types.Position;
const StateInfo = position_types.StateInfo;
const SearchStack = search_types.SearchStack;
const WorkerHistories = worker_histories.WorkerHistories;
const pawn_pt = board_core.pawn_pt;
const mt_promotion = board_core.mt_promotion;
const moveFrom = board_core.moveFrom;
const moveTo = board_core.moveTo;
const moveTypeOf = board_core.moveTypeOf;
const hist_uint16 = worker_histories.hist_uint16;
const doNullMove = move_do.doNullMove;
const undoNullMove = move_do.undoNullMove;
const upcomingRepetition = repetition.upcomingRepetition;
const isDraw = repetition.isDraw;
const legal = legality.legal;
const seeGe = legality.seeGe;
const givesCheck = legality.givesCheck;
const sq_none = board_core.sq_none;
comptime {
    // Assert the opaque byte regions worker_layout.WorkerLayout uses for these
    // position-module sub-blocks match the real struct sizes so worker_off stays correct.
    std.debug.assert(worker_layout.worker_histories_bytes == @sizeOf(WorkerHistories));
    std.debug.assert(worker_layout.position_size == @sizeOf(Position));
    std.debug.assert(worker_layout.state_info_size == @sizeOf(StateInfo));
}
const sharedOf = shared_history.sharedOf;
const pawnEntryRow = shared_history.pawnEntryRow;
const sv = @import("search_values.zig");
const q_value_draw = sv.value_draw;
const q_value_none = sv.value_none;
const q_value_inf = sv.value_inf;
const q_max_ply = sv.max_ply;
const q_depth_unsearched = sv.depth_unsearched;
const q_depth_none = sv.depth_none;
const q_bound_none = sv.bound_none;
const q_bound_upper = sv.bound_upper;
const q_bound_lower = sv.bound_lower;
const q_bound_exact = sv.bound_exact;
const q_mt_promotion = sv.mt_promotion;
const q_piece_value = sv.piece_value;
const qIsValid = sv.isValid;
const qIsWin = sv.isWin;
const qIsLoss = sv.isLoss;
const qIsDecisive = sv.isDecisive;
const qMatedIn = sv.matedIn;
const qMateIn = sv.mateIn;
pub const PVMoves = search_types.PVMoves;
const search_emit = @import("search_emit");
const searchCbRootOnIter = search_emit.searchCbRootOnIter;
const QCtx = search_ctx.QCtx;
const updateSelDepth = search_acc.updateSelDepth;
const evaluateAcc = search_acc.evaluateAcc;
const doMoveAcc = search_acc.doMoveAcc;
const undoMoveAcc = search_acc.undoMoveAcc;
const verifyDoMove = search_acc.verifyDoMove;
const verifyUndoMove = search_acc.verifyUndoMove;
const search_control = @import("search_control.zig");
const checkTime = search_control.checkTime;
const rootUpdate = search_control.rootUpdate;
const rootTtMove = search_control.rootTtMove;
const rootInList = search_control.rootInList;
const searchStopped = search_control.searchStopped;
const inLastIterPv = search_control.inLastIterPv;
const search_qsearch = @import("search_qsearch.zig");
pub const isShuffling = search_qsearch.isShuffling;
const pvClear = search_qsearch.pvClear;
const pvUpdate = search_qsearch.pvUpdate;
const qCorrectionValue = search_qsearch.qCorrectionValue;
const adjustKey50 = search_qsearch.adjustKey50;
const qsearchImpl = search_qsearch.qsearchImpl;
const posCapture = search_qsearch.posCapture;
const ssAdd = search_qsearch.ssAdd;
const ssSub = search_qsearch.ssSub;
const ttMoveHistoryUpdate = search_qsearch.ttMoveHistoryUpdate;
const contVal = search_qsearch.contVal;
const search_tb_probe = @import("search_tb_probe.zig");

/// Mirror upstream `template<NodeType> search<Root>/<PV>/<NonPV>(..., bool cutNode)`: the node
/// type is comptime, `cut_node` is runtime. Carry the comptime fields into `search_back.runBack`
/// through its `nd: anytype`, specialising it per node type as well.
pub fn searchImpl(ctx: *const QCtx, pos_ptr: *Position, ss_ptr: *SearchStack, alpha_in: i32, beta_in: i32, depth_in: i32, cut_node: bool, comptime kind: NodeKind) i32 {
    // Unpack the kind once. Both are comptime-known, so the ~40 uses below and the
    // node-state literal handed to runBack are unchanged and fold exactly as before;
    // what the kind buys is at the BOUNDARY, where a non-PV root can no longer be named.
    const pv_node = comptime kind.isPv();
    const root_node = comptime kind.isRoot();
    const all_node = !(pv_node or cut_node);

    // Dive into qsearch at depth 0.
    if (depth_in <= 0) return qsearchImpl(ctx, pos_ptr, ss_ptr, alpha_in, beta_in, comptime kind.quiescent());

    // Read whether the ROOT is hunting a mate -- the iterative-deepening loop answers it once
    // per root line. Steps 8, 9, 10, 13, 16 and the LMR all read it, so the tree collapses
    // onto forcing lines instead of re-proving the moves around them.
    const seek_mate = ctx.seek_mate;

    const w: *WorkerHistories = workerHistories(ctx.worker);
    const pos = pos_ptr;
    const ss = ss_ptr;
    const ss1 = ssSub(ss, 1);
    const ss2 = ssSub(ss, 2);

    var alpha = alpha_in;
    var beta = beta_in;
    var depth = @min(depth_in, q_max_ply - 1);

    // Detect the upcoming-repetition draw (non-root).
    if (!root_node and alpha < q_value_draw and upcomingRepetition(pos_ptr, ss.ply)) {
        alpha = search.valueDraw(ctx.nodes.*);
        if (alpha >= beta) return alpha;
    }

    // Share one StateInfo and one move-sort buffer across the whole node: the
    // step-4 verify / null-move / ProbCut uses each finish (do..undo) before the
    // move loop begins, so runBack reuses the same slots. Two live copies doubled
    // the frame (6328 vs upstream's 2936 bytes) and with it the recursion's stack
    // working set; upstream gets the same sharing from block-scope stack coloring.
    var st: StateInfo = undefined;
    var mp_moves: [256]movepick.SortEntry = undefined;

    // Step 1. Initialize node.
    ss.in_check = pos.st.checkers_bb != 0;
    const prior_capture = pos.st.captured_piece != 0;
    const us = pos.side_to_move;
    ss.move_count = 0;
    var best_value: i32 = -q_value_inf;
    var max_value: i32 = q_value_inf;

    ss.follow_pv = root_node or (ss1.follow_pv and inLastIterPv(ctx, ss.ply - 1, ss1.current_move));

    checkTime(ctx);

    if (pv_node) updateSelDepth(ctx, ss.ply);

    if (!root_node) {
        // Step 2. Bail on aborted search / immediate draw / max ply.
        if (searchStopped(ctx) or isDraw(pos_ptr, ss.ply) or ss.ply >= q_max_ply) {
            if (ss.ply >= q_max_ply and !ss.in_check) return evaluateAcc(ctx, pos_ptr);
            return search.valueDraw(ctx.nodes.*);
        }

        // Step 3. Prune by mate distance.
        alpha = @max(qMatedIn(ss.ply), alpha);
        beta = @min(qMateIn(ss.ply + 1), beta);
        if (alpha >= beta) return alpha;
    }

    const prev_sq: i32 = if (moveIsOk(ss1.current_move)) @intCast(moveTo(ss1.current_move)) else @as(i32, sq_none);
    const prior_reduction = ss1.reduction;
    ss1.reduction = 0;
    ss.stat_score = 0;
    ssAdd(ss, 2).cutoff_cnt = 0;
    ssAdd(ss, 1).prior_nmp_fail_high = 0;
    ss.eval_record = q_value_none;

    // Step 4. Look up the transposition table.
    const excluded_move = ss.excluded_move;
    const pos_key = adjustKey50(pos);
    const probe = tt.probeTable(ctx.table, ctx.cluster_count, pos_key, ctx.generation, q_depth_none);
    const tt_hit = probe.found != 0;
    ss.tt_hit = tt_hit;
    std.debug.assert(tt_hit or (probe.data.move16 == 0 and probe.data.value16 == q_value_none));
    const tt_move: u16 = if (root_node) rootTtMove(ctx) else probe.data.move16;
    const tt_value: i32 = search.valueFromTt(probe.data.value16, ss.ply, pos.st.rule50);
    const tt_depth: i32 = probe.data.depth;
    const tt_bound: u8 = probe.data.bound;
    const tt_eval: i32 = probe.data.eval16;
    ss.tt_pv = if (excluded_move != 0) ss.tt_pv else (pv_node or probe.data.is_pv != 0);
    const tt_capture = tt_move != 0 and captureStage(pos, tt_move);
    const writer = probe.writer_ptr;

    // Step 5. Compute the static evaluation.
    var unadjusted_static_eval: i32 = q_value_none;
    const correction_value = qCorrectionValue(w, pos, ss);
    var eval: i32 = undefined;
    if (ss.in_check) {
        ss.static_eval = ss2.static_eval;
        eval = ss2.static_eval;
    } else if (excluded_move != 0) {
        unadjusted_static_eval = ss.static_eval;
        eval = ss.static_eval;
    } else if (ss.tt_hit) {
        unadjusted_static_eval = tt_eval;
        if (!qIsValid(unadjusted_static_eval)) unadjusted_static_eval = evaluateAcc(ctx, pos_ptr);
        ss.static_eval = search.toCorrectedStaticEval(unadjusted_static_eval, correction_value);
        eval = ss.static_eval;
        if (qIsValid(tt_value) and (tt_bound & (if (tt_value > eval) q_bound_lower else q_bound_upper)) != 0)
            eval = tt_value;
    } else {
        unadjusted_static_eval = evaluateAcc(ctx, pos_ptr);
        ss.static_eval = search.toCorrectedStaticEval(unadjusted_static_eval, correction_value);
        eval = ss.static_eval;
        tt.entrySave(writer, pos_key, q_value_none, @intFromBool(ss.tt_pv), q_bound_none, q_depth_unsearched, q_depth_none, 0, unadjusted_static_eval, ctx.generation);
    }

    // Sum the two evals only when both are set: near a root in check the sentinel would
    // otherwise be summed as a huge eval (upstream db13f9631).
    const static_eval_diff: i32 = if (qIsValid(ss1.static_eval) and qIsValid(ss.static_eval)) ss1.static_eval + ss.static_eval else 0;
    var improving = ss.static_eval > ss2.static_eval;
    const opponent_worsening = static_eval_diff > 0;

    // Apply the hindsight reduction adjustments.
    if (prior_reduction >= 3 and !opponent_worsening) depth += 1;
    if (prior_reduction >= 2 and depth >= 2 and static_eval_diff > 166) depth -= 1;

    // Give a ply back to a reduced move whose static-eval gain beats that of every reduced
    // sibling searched before it. Leave a singular search out: it would fill the record
    // before the move loop proper starts (upstream 468ae11e4).
    if (prior_reduction >= 1 and !ss.in_check and !ss1.in_check and ss1.excluded_move == 0) {
        const gain = -static_eval_diff;
        if (!qIsValid(ss1.eval_record)) {
            ss1.eval_record = gain;
        } else if (gain > ss1.eval_record) {
            ss1.eval_record = gain;
            depth += 1;
        }
    }

    // Step 6. Cut off early on the TT (non-PV). Test the value for validity on every
    // path, not just on a miss: probeTable reads a cluster no lock protects, so a
    // concurrent write can hand back an entry whose value never belonged to this key
    // (upstream 074b1eac).
    if (!pv_node and excluded_move == 0 and qIsValid(tt_value) and
        tt_depth > depth - @as(i32, @intFromBool(tt_value <= beta)))
    {
        // Case A: the entry's bound can produce a cutoff.
        if ((tt_bound & (if (tt_value >= beta) q_bound_lower else q_bound_upper)) != 0 and
            (cut_node == (tt_value >= beta) or depth > 4))
        {
            if (tt_move != 0 and tt_value >= beta) {
                if (!tt_capture)
                    updateQuietHistoriesWorker(ctx.worker, pos_ptr, ss_ptr, tt_move, 142 * depth); // upstream e52ea9ac
                if (prev_sq != @as(i32, sq_none) and ss1.move_count < 5 and !prior_capture)
                    updateContinuationHistories(ss1, pos.board[@intCast(prev_sq)], @intCast(prev_sq), -2240);
            }
            if (pos.st.rule50 < 96) {
                if (depth >= 7 and tt_move != 0 and legal(pos_ptr, tt_move) and !qIsDecisive(tt_value)) {
                    verifyDoMove(pos_ptr, tt_move, &st);
                    const next_key = adjustKey50(pos);
                    const probe_next = tt.probeTable(ctx.table, ctx.cluster_count, next_key, ctx.generation, q_depth_none);
                    verifyUndoMove(pos_ptr, tt_move);
                    const next_value: i32 = probe_next.data.value16;
                    if (!qIsValid(next_value)) return tt_value;
                    if ((tt_value >= beta) == (-next_value >= beta)) return tt_value;
                } else return tt_value;
            }
        }
        // Case B: the depth was deep enough, so the bound points the wrong way -- Case A
        // failed on its bound test alone, since depth > 5 already clears its `depth > 4`.
        // upstream 319d61eff: if that mismatch is the only reason the cutoff failed,
        // penalize the now-useless tte (decrement its stored depth). (*Scaler) This is very
        // close to secondary aging, a known antiscaler; the depth and window conditions seem
        // to be what keeps it scaling.
        else if (depth > 5) {
            std.debug.assert((tt_bound & (if (tt_value >= beta) q_bound_lower else q_bound_upper)) == 0);
            tt.entryPenalize(writer, 1);
        }
    }

    // Step 7. Probe the tablebases -- search_tb_probe owns the whole block (cold: a default
    // build has cardinality 0, so bench never enters it).
    if (!root_node and excluded_move == 0) {
        switch (search_tb_probe.probeAtNode(ctx, pos_ptr, ss, pv_node, depth, alpha, beta, pos_key, writer)) {
            .none => {},
            .cutoff => |v| return v,
            .raise_alpha => |v| {
                best_value = v;
                alpha = @max(alpha, best_value);
            },
            .cap_max => |v| max_value = v,
        }
    }

    if (!ss.in_check) {
        // Order quiets by static-eval difference.
        if (moveIsOk(ss1.current_move) and !ss1.in_check and !prior_capture) {
            const eval_diff = search.evalDiff(static_eval_diff);
            statsUpdate(&w.main_history[@as(usize, us ^ 1) * hist_uint16 + ss1.current_move], eval_diff * 10, main_history_limit);
            if (!tt_hit and (pos.board[@intCast(prev_sq)] & 7) != pawn_pt and moveTypeOf(ss1.current_move) != q_mt_promotion) {
                const psq: u8 = @intCast(prev_sq);
                const row = pawnEntryRow(sharedOf(w), pos);
                statsUpdate(&row[@as(usize, pos.board[psq]) * 64 + psq], eval_diff * 14, pawn_history_limit);
            }
        }

        // Step 8. Apply razoring. Razoring is a fail-low cutoff, so take it only at allNodes --
        // the mirror of null-move pruning, which is a fail-high cutoff taken only at cutNodes.
        if (all_node and eval < alpha - search.razorMargin(depth) and !seek_mate)
            return qsearchImpl(ctx, pos_ptr, ss_ptr, alpha, beta, .non_pv);

        // Step 9. Prune by futility, below a cutoff depth that tightens while the root seeks
        // a mate so the mating lines stay searched.
        if (!ss.tt_pv and depth < search.futilityDepth(seek_mate) and eval >= beta and
            (tt_move == 0 or tt_capture) and !qIsLoss(beta) and !qIsWin(eval))
        {
            const fm = search.futilityMargin(depth, ss.tt_hit, improving, opponent_worsening, correction_value);
            if (eval - fm >= beta) return search.futilityReturn(beta, eval);
        }

        // Step 10. Search the null move.
        if (cut_node and search.nullMoveEvalBonus(ss.static_eval, ss.prior_nmp_fail_high) >= search.nullMoveThreshold(beta, depth, improving) and
            excluded_move == 0 and pos.st.non_pawn_material[us] != 0 and ss.ply >= ctx.nmp_min_ply.* and search.nullMoveBetaOk(beta))
        {
            var r = search.nullMoveReduction(depth, ss.static_eval, beta, ss.ply, ctx.worker.thread_idx);
            // Halve the reduction while hunting a mate (upstream 513ce0752).
            r -= @divTrunc(@as(i32, @intFromBool(seek_mate)) * r, 2);
            // Touch no accumulator for null moves: call pos.do_null_move, mark the
            // stack move as null (65), and set the all-NO_PIECE
            // continuation-history pointer.
            doNullMove(pos_ptr, &st);
            ss.current_move = 65;
            setContHistBasePlane(ctx.worker, ss_ptr);
            const null_value = -searchImpl(ctx, pos_ptr, ssAdd(ss, 1), -beta, -beta + 1, depth - r, false, .non_pv);
            undoNullMove(pos_ptr);
            if (null_value >= beta and !qIsWin(null_value)) {
                if (ctx.nmp_min_ply.* != 0 or depth < 16) {
                    ss.prior_nmp_fail_high += 1;
                    return null_value;
                }
                ctx.nmp_min_ply.* = search.nmpMinPly(ss.ply, depth, r);
                const v = searchImpl(ctx, pos_ptr, ss_ptr, beta - 1, beta, depth - r, false, .non_pv);
                ctx.nmp_min_ply.* = 0;
                if (v >= beta) {
                    ss.prior_nmp_fail_high += 1;
                    return null_value;
                }
            } else if (null_value >= beta - 57 and depth >= 2) {
                // The null move only just failed low, so a real move is likely to hold
                // beta: search the rest of the node one ply shallower (upstream 96b1f64ec).
                // A won score at or above beta lands here too (upstream 358d19486).
                depth -= 1;
            }
        }

        if (ss.static_eval >= beta) improving = true;

        // Step 11. Apply internal iterative reductions.
        if (!all_node and depth >= 6 and tt_move == 0) depth -= 1;

        // Step 12. Run ProbCut.
        const probcut_beta = search.probCutBeta(beta, improving);
        if (depth >= 3 and !qIsDecisive(beta) and !(qIsValid(tt_value) and tt_value < probcut_beta)) {
            var pc_state = movepick.MovePickerState{
                .tt_move_raw = tt_move,
                .stage = movepick.initProbcutStage(tt_move != 0 and captureStage(pos, tt_move) and legal(pos_ptr, tt_move)),
                .threshold = probcut_beta - ss.static_eval,
                .depth = 0,
                .skip_quiets = 0,
                .cur = 0,
                .end_cur = 0,
                .end_bad_captures = 0,
                .end_captures = 0,
                .end_generated = 0,
                .bad_quiets = 0,
                .moves = &mp_moves,
            };
            const pc_ctx = movepick.MovePickerContext{
                .pos = pos_ptr,
                .main_history = null,
                .low_ply_history = null,
                .capture_history = @ptrCast(&w.capture_history),
                .continuation_history = null,
                .shared_history = null,
                .ply = 0,
            };
            const probcut_depth = depth - (if (improving) @as(i32, 5) else 3); // upstream d64835051
            while (true) {
                const move = movepick.nextMove(&pc_state, &pc_ctx);
                if (move == 0) break;
                if (move == excluded_move) continue;
                // The probcut picker yields captures only (upstream asserts it at this site).
                const capture = captureStage(pos, move);
                std.debug.assert(capture);
                doMoveAcc(ctx, pos_ptr, move, &st, @intFromBool(givesCheck(pos_ptr, move)), capture, ss_ptr);
                var value = -qsearchImpl(ctx, pos_ptr, ssAdd(ss, 1), -probcut_beta, -probcut_beta + 1, .non_pv);
                if (value >= probcut_beta and probcut_depth > 0)
                    value = -searchImpl(ctx, pos_ptr, ssAdd(ss, 1), -probcut_beta, -probcut_beta + 1, probcut_depth, !cut_node, .non_pv);
                undoMoveAcc(ctx, pos_ptr, move);
                if (value >= probcut_beta) {
                    tt.entrySave(writer, pos_key, search.valueToTt(value, ss.ply), @intFromBool(ss.tt_pv), q_bound_lower, probcut_depth + 1, q_depth_none, move, unadjusted_static_eval, ctx.generation);
                    if (!qIsDecisive(value)) return value - (probcut_beta - beta);
                }
            }
        }
    }

    // moves_loop:
    // Step 13. Apply the deep-probcut TT idea.
    const probcut_beta2 = search.probCutBetaDeep(beta);
    if ((tt_bound & q_bound_lower) != 0 and tt_depth >= depth - 4 and tt_value >= probcut_beta2 and
        !qIsDecisive(beta) and qIsValid(tt_value) and !qIsDecisive(tt_value) and !seek_mate) return probcut_beta2;

    return @import("search_back.zig").runBack(.{
        .ctx = ctx,
        .pos_ptr = pos_ptr,
        .ss_ptr = ss_ptr,
        .st_ptr = &st,
        .mp_moves = &mp_moves,
        .pos = pos,
        .ss = ss,
        .ss1 = ss1,
        .w = w,
        .us = us,
        .alpha = alpha,
        .beta = beta,
        .depth = depth,
        .best_value = best_value,
        .excluded_move = excluded_move,
        .tt_move = tt_move,
        .tt_value = tt_value,
        .tt_depth = tt_depth,
        .tt_bound = tt_bound,
        .tt_capture = tt_capture,
        .correction_value = correction_value,
        .cut_node = cut_node,
        .pv_node = pv_node,
        .root_node = root_node,
        .all_node = all_node,
        .improving = improving,
        .unadjusted_static_eval = unadjusted_static_eval,
        // Carry the TT-refined `eval`, not ss.static_eval: step 6 replaces it with a
        // ttValue that beat it, and step 18's reduction reads the refined one.
        .eval = eval,
        .writer = writer,
        .pos_key = pos_key,
        .max_value = max_value,
        .prev_sq = prev_sq,
        .prior_capture = prior_capture,
        .seek_mate = seek_mate,
    });
}
