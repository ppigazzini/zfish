const std = @import("std");

/// Re-export the history and correction-table update formulas, which live in search_stats.zig
/// (path-imported, so it stays inside this module). The seam is what a formula is for: the
/// margins a node prunes and reduces by stay here, the numbers written back to the tables
/// afterwards live there. Callers keep reading them off `search`.
const stats = @import("search_stats.zig");

pub const ttMoveHistoryDepthBonus = stats.ttMoveHistoryDepthBonus;
pub const ttMoveHistoryMatchBonus = stats.ttMoveHistoryMatchBonus;
pub const priorBonusScale = stats.priorBonusScale;
pub const priorScaledBonusBase = stats.priorScaledBonusBase;
pub const priorConthistScale = stats.priorConthistScale;
pub const priorMainhistScale = stats.priorMainhistScale;
pub const priorPawnhistScale = stats.priorPawnhistScale;
pub const captureStatScore = stats.captureStatScore;
pub const quietStatScore = stats.quietStatScore;
pub const correction_history_limit = stats.correction_history_limit;
pub const correctionHistoryBonus = stats.correctionHistoryBonus;
pub const multiCutCorrectionBonus = stats.multiCutCorrectionBonus;
pub const quietLowPlyScale = stats.quietLowPlyScale;
pub const quietContScale = stats.quietContScale;
pub const quietPawnScale = stats.quietPawnScale;
pub const conthist_steps = stats.conthist_steps;
pub const conthistDelta = stats.conthistDelta;
pub const correctionValue = stats.correctionValue;
pub const statBonus = stats.statBonus;
pub const statMalus = stats.statMalus;

/// Restate the value model rather than importing search_values.zig: Zig gives a file to ONE
/// module, and search_driver already path-imports that one. Keep the two in step by hand.
const value_draw: i32 = 0;
const value_inf: i32 = 32001;
const value_none: i32 = 32002;
const max_ply: i32 = 246;
const value_mate: i32 = 32000;
const value_mate_in_max_ply: i32 = value_mate - max_ply;
const value_mated_in_max_ply: i32 = -value_mate_in_max_ply;
const value_tb: i32 = value_mate_in_max_ply - 1;
const value_tb_win_in_max_ply: i32 = value_tb - max_ply;
const value_tb_loss_in_max_ply: i32 = -value_tb_win_in_max_ply;

fn isValid(v: i32) bool {
    return v != value_none;
}

fn isWin(v: i32) bool {
    return v >= value_tb_win_in_max_ply;
}

fn isLoss(v: i32) bool {
    return v <= value_tb_loss_in_max_ply;
}

fn isMate(v: i32) bool {
    return v >= value_mate_in_max_ply;
}

fn isMated(v: i32) bool {
    return v <= value_mated_in_max_ply;
}

pub fn toCorrectedStaticEval(v: i32, cv: i32) i32 {
    const adjusted = v + @divTrunc(cv, 131072);
    return std.math.clamp(adjusted, value_tb_loss_in_max_ply + 1, value_tb_win_in_max_ply - 1);
}

pub fn valueDraw(nodes: usize) i32 {
    return value_draw - 1 + @as(i32, @intCast(nodes & 0x2));
}

/// Adjust a mate or TB score to "plies to mate from the current position"
/// before storing it in the transposition table. Standard scores are unchanged.
pub fn valueToTt(v: i32, ply: i32) i32 {
    if (isWin(v)) return v + ply;
    if (isLoss(v)) return v - ply;
    return v;
}

/// Invert valueToTt(): adjust a mate/TB score read from the transposition
/// table back to plies-from-root, downgrading potentially false mate/TB scores
/// related to the 50-move rule and graph-history interaction.
pub fn valueFromTt(v: i32, ply: i32, r50c: i32) i32 {
    if (!isValid(v)) return value_none;

    // handle TB win or better
    if (isWin(v)) {
        // Downgrade a potentially false mate score.
        if (isMate(v) and value_mate - v > 100 - r50c)
            return value_tb_win_in_max_ply - 1;

        // Downgrade a potentially false TB score.
        if (value_tb - v > 100 - r50c)
            return value_tb_win_in_max_ply - 1;

        return v - ply;
    }

    // handle TB loss or worse
    if (isLoss(v)) {
        // Downgrade a potentially false mate score.
        if (isMated(v) and value_mate + v > 100 - r50c)
            return value_tb_loss_in_max_ply + 1;

        // Downgrade a potentially false TB score.
        if (value_tb + v > 100 - r50c)
            return value_tb_loss_in_max_ply + 1;

        return v + ply;
    }

    return v;
}

/// Return the score a root line must clear to hunt a mate: 750 + 220000 / root_depth^2, a
/// curve that falls towards 750 as the iteration deepens (2950 at depth 10, 1609 at 16, 838
/// at 50). It replaced a step -- depth 16 or more and a score past 2000 -- that a line
/// evaluated just under 2000 could sit below for every iteration (upstream a35e229e). Compute
/// it once per iteration, as upstream does since 72d52bbec. Leave both constants alone when
/// tuning: they buy mate finding, not strength.
pub fn seekMateThreshold(root_depth: i32) i32 {
    std.debug.assert(root_depth > 0);
    return 750 + @divTrunc(220000, root_depth * root_depth);
}

/// Report whether the ROOT is already hunting a mate on a line: its PREVIOUS score clears
/// `threshold` (`seekMateThreshold`). The depth condition on Step 9 is what finds mates, so it
/// is not tunable -- but the question it was asked to answer, "is this line worth searching
/// deep", is answered better at the root than per node. A LUT over abs(eval) + abs(beta) used
/// to step the cutoff from 19 down to 13 (upstream fa8b6add); one root-level predicate that
/// swaps 19 for 6 finds the same mates through a far smaller tree, and it is the same
/// predicate that stops the singular extension re-searching a line the root has already
/// resolved.
///
/// Read the previous score, never the live one (upstream 72d52bbec, 2035dded2): a MultiPV
/// line past the first carries -VALUE_INFINITE after every fail low, which cleared the
/// threshold from depth 3 on, and on the first line the two are equal when this runs. A line
/// with no score yet never hunts a mate.
pub fn seekMate(threshold: i32, previous_score: i32) bool {
    return previous_score != -value_inf and absInt(previous_score) >= threshold;
}

fn absInt(v: i32) i32 {
    return if (v < 0) -v else v;
}

/// Bound Step 9's futility pruning: search to 6 while the root seeks a mate, 19 otherwise.
/// Leave BOTH bounds alone when tuning -- the depth condition is what lets the search find
/// mates at all, so a tuner that treats it as one more margin trades mates for Elo
/// (upstream 074b1eac).
pub fn futilityDepth(seek_mate: bool) i32 {
    return if (seek_mate) 6 else 19;
}

/// Prune child-node futility (Step 9): futilityMult = min(45 + depth*4, 87).
pub fn futilityMargin(
    depth: i32,
    tt_hit: bool,
    improving: bool,
    opponent_worsening: bool,
    correction_value: i32,
) i32 {
    var futility_mult: i32 = @min(45 + depth * 4, 87);
    futility_mult -= 20 * @as(i32, @intFromBool(!tt_hit));
    const imp: i32 = @intFromBool(improving);
    const opp: i32 = @intFromBool(opponent_worsening);
    const abs_corr = absInt(correction_value);
    return futility_mult * depth -
        @divTrunc((2790 * imp + 316 * opp) * futility_mult, 1024) +
        @divTrunc(abs_corr, 187260);
}

pub fn futilityReturn(beta: i32, eval: i32) i32 {
    return @divTrunc(702 * beta + 322 * eval, 1024);
}

/// Prune quiet moves in the move loop: continuation-history prune threshold,
/// parent-node futility value, and the negative-SEE margin.
pub fn historyPruneThreshold(depth: i32) i32 {
    return -4346 * depth;
}

pub fn quietFutilityValue(static_eval: i32, lmr_depth: i32, eval_gt_alpha: bool) i32 {
    return static_eval + 112 * lmr_depth + 86 * @as(i32, @intFromBool(eval_gt_alpha)) + 152;
}

pub fn quietSeeMargin(lmr_depth: i32) i32 {
    return 25 * lmr_depth * lmr_depth;
}

/// Scale the move-loop history into lmr_depth. (*Scaler): generally, lower divisors
/// scale well. The tuned 16-entry table this replaced was a parabola in disguise
/// (upstream ce330df8).
pub fn lmrDivisor(depth: i32) i32 {
    const d = @min(depth, 16);
    return 2989 + 6 * (d - 9) * (d - 8);
}

/// Adjust the LMR reduction (r) before the reduced search. `value_gt_alpha` must be false
/// when the TT holds no value: VALUE_NONE is above any alpha (upstream 5bdfd3e1f).
pub fn lmrTtpvReduction(pv_node: bool, value_gt_alpha: bool, depth_ge: bool, cut_node: bool) i32 {
    return 3188 + @as(i32, @intFromBool(pv_node)) * 986 +
        @as(i32, @intFromBool(value_gt_alpha)) * 889 +
        @as(i32, @intFromBool(depth_ge)) * (834 + @as(i32, @intFromBool(cut_node)) * 933);
}

pub fn lmrCorrReduction(correction_value: i32) i32 {
    const a = absInt(correction_value);
    return @divTrunc(a, 25622);
}

pub fn lmrStatScoreReduction(stat_score: i32) i32 {
    return @divTrunc(stat_score * 429, 4096);
}

/// Scale the reduction by how far alpha sits from the node's eval -- upstream 5f7348f0.
/// A larger r is a SHALLOWER search, so this reduces more when alpha is above the eval and
/// less when it is below, bounded at 3*96 and 3*64. Quiet moves only, and only while alpha
/// is non-decisive: inside the mate range the difference is not a margin.
pub fn lmrLooseAlphaReduction(alpha: i32, eval: i32) i32 {
    return 3 * std.math.clamp(alpha - eval, -64, 96);
}

pub fn lmrAllNodeScale(r: i32, depth: i32) i32 {
    return @divTrunc(r * 268, 256 * depth + 286);
}

/// Compute the singular extension margins. corrValAdj = abs(correctionValue)/201447 is
/// shared by both margins.
fn corrValAdj(correction_value: i32) i32 {
    const a = absInt(correction_value);
    return @divTrunc(a, 201447);
}

pub fn singularBeta(tt_value: i32, ttpv_and_not_pv: bool, depth: i32) i32 {
    return tt_value - @divTrunc(947 * depth + 970 * @as(i32, @intFromBool(ttpv_and_not_pv)) * depth, 1024);
}

pub fn singularDoubleMargin(pv_node: bool, not_tt_capture: bool, correction_value: i32, tt_move_history: i32, ply_gt_root: bool) i32 {
    return -2 + 191 * @as(i32, @intFromBool(pv_node)) - 161 * @as(i32, @intFromBool(not_tt_capture)) -
        corrValAdj(correction_value) - @divTrunc(383 * tt_move_history, 32768) -
        @as(i32, @intFromBool(ply_gt_root)) * 37;
}

pub fn singularTripleMargin(pv_node: bool, not_tt_capture: bool, ttpv: bool, correction_value: i32, ply_gt_root: bool) i32 {
    return 70 + 267 * @as(i32, @intFromBool(pv_node)) - 198 * @as(i32, @intFromBool(not_tt_capture)) +
        79 * @as(i32, @intFromBool(ttpv)) - corrValAdj(correction_value) -
        @as(i32, @intFromBool(ply_gt_root)) * 42;
}

/// Prune captures in the move loop: futility value (piece_value is the
/// piece-value lookup, passed in) and the SEE pruning margin.
pub fn captureFutilityValue(static_eval: i32, lmr_depth: i32, piece_value: i32, capt_hist: i32) i32 {
    return static_eval + 234 + 238 * lmr_depth + piece_value + @divTrunc(117 * capt_hist, 1024);
}

pub fn captureSeeMargin(depth: i32, capt_hist: i32) i32 {
    // upstream e4a635486: drop the max(..,0) clamp.
    return 173 * depth + @divTrunc(capt_hist * 33, 1024);
}

/// Prune by late move count: skip quiets once moveCount reaches this limit.
pub fn moveCountLimit(depth: i32, improving: bool) i32 {
    return @divTrunc(3 + depth * depth, 2 - @as(i32, @intFromBool(improving)));
}

/// Compute the Step 12 ProbCut beta thresholds (shallow probcut and the deep TT cutoff).
pub fn probCutBeta(beta: i32, improving: bool) i32 {
    return beta + 242 - 66 * @as(i32, @intFromBool(improving));
}

pub fn probCutBetaDeep(beta: i32) i32 {
    return beta + 404;
}

/// Prune with the null move (Step 10): static-eval cutoff threshold, dynamic reduction R,
/// and the verification-search nmpMinPly.
pub fn nullMoveThreshold(beta: i32, depth: i32, improving: bool) i32 {
    return beta - 14 * depth - 46 * @as(i32, @intFromBool(improving)) + 368;
}

/// Credit the static eval with every null-move fail-high this ply has already scored
/// under the current parent: a ply that keeps cutting is admitted to Step 10 on a
/// staler eval than one that never has.
pub fn nullMoveEvalBonus(static_eval: i32, prior_nmp_fail_high: i32) i32 {
    return static_eval + 50 * prior_nmp_fail_high;
}

/// Deepen the null-move reduction when the static eval already towers over beta:
/// the more the position is winning, the less the null search needs to prove -- but never
/// by more than half the ply (upstream 3e8fde754), so a shallow node cannot hand the null
/// search away. C++ `(ss->staticEval - beta) / 261` truncates toward zero, so use
/// @divTrunc; the clamp to 0 makes the two rounding directions agree anyway. An
/// odd-numbered worker reduces one ply less (upstream 61c687178), so Lazy SMP's helpers
/// diverge further.
pub fn nullMoveReduction(depth: i32, static_eval: i32, beta: i32, ply: i32, thread_idx: usize) i32 {
    return 7 + @divTrunc(depth, 3) + std.math.clamp(@divTrunc(static_eval - beta, 261), 0, @divTrunc(ply, 2)) -
        @as(i32, @intCast(thread_idx & 1));
}

/// Gate Step 10 on beta being outside the decisive range. This margin is stricter
/// than `!is_loss(beta)` so that the static-eval-scaled reduction above cannot
/// cost a mate find.
pub fn nullMoveBetaOk(beta: i32) bool {
    return beta >= -2028;
}

pub fn nmpMinPly(ply: i32, depth: i32, r: i32) i32 {
    return ply + @divTrunc(3 * (depth - r), 4);
}

/// Compute the Step 8 razoring threshold subtracted from alpha (search()).
pub fn razorMargin(depth: i32) i32 {
    return 339 * depth;
}

/// Blend the qsearch beta-trend: when a non-decisive bestValue clears beta it is
/// pulled partway toward beta. Step 4 stand-pat uses 478/546; the pre-TT-store
/// fail-high path uses 482/542. Both divide by 1024 with toward-zero truncation.
pub fn qsearchStandPatBlend(best_value: i32, beta: i32) i32 {
    return @divTrunc(478 * best_value + 546 * beta, 1024);
}

pub fn qsearchFailHighBlend(best_value: i32, beta: i32) i32 {
    return @divTrunc(482 * best_value + 542 * beta, 1024);
}

/// Order quiets by static-eval difference (search(), after the moves_loop check
/// guard): clamp the negated sum of the previous and current static evals into
/// [-191, 177] and bias by 60. The caller scales it (*10, *14) into history.
pub fn evalDiff(prev_static_eval: i32, static_eval: i32) i32 {
    return @max(@as(i32, -191), @min(@as(i32, 177), -(prev_static_eval + static_eval))) + 60;
}

/// Compute the qsearch futility base = static eval plus a fixed margin. The move loop later
/// adds the captured piece value to this base.
pub fn qsearchFutilityBase(static_eval: i32) i32 {
    return static_eval + 316;
}

/// Size the aspiration window in iterative_deepening(). The starting half-width
/// mixes a base, a per-thread stagger, and the root move's mean-squared score;
/// on each fail high/low it grows by 49/128.
pub fn aspirationInitialDelta(thread_idx: usize, mean_squared_score: i32) i32 {
    const tmod: i32 = @intCast(thread_idx % 8);
    const abs_mss = absInt(mean_squared_score);
    return 5 + tmod + @divTrunc(abs_mss, 11172);
}

pub fn aspirationDeltaGrow(delta: i32) i32 {
    return delta + @divTrunc(49 * delta, 128);
}

/// Index the LMR reductions table by depth or move number: reductions[i] = int(2872/128.0 * ln i),
/// and reductions[0] = 0. One table serves every worker -- nothing in it depends on the
/// thread -- so it is built at comptime rather than refilled on each worker clear (upstream
/// 186d6a41c).
///
/// Comptime `@log` need not round as upstream's libm does, and need not: every entry sits at
/// least 0.0027 from an integer (index 69), far outside any last-ulp disagreement, so the
/// truncation lands the same everywhere. The test below holds comptime against runtime.
///
/// The entry is u16 rather than i32 because the table is a SCALED LOGARITHM and so has no
/// negative entry -- 22.4375 * ln(255) is 124, and there is nothing below it. Stored signed,
/// that range is a fact no backend can use, and `reduction`'s divide by 512 then had to
/// allow for a negative dividend on every reduced move. See the comment there.
pub const reductions: [256]u16 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [256]u16 = undefined;
    table[0] = 0;
    for (1..table.len) |i| table[i] = reductionEntry(i);
    break :blk table;
};

fn reductionEntry(i: usize) u16 {
    return @intFromFloat(2872.0 / 128.0 * @log(@as(f64, @floatFromInt(i))));
}

/// Compute the LMR reduction step: the base reduction from the reductions table and the
/// improving flag. Use truncating integer division.
///
/// Hold the product and the improving term UNSIGNED. Both factors come from the reductions
/// table, which is a scaled logarithm with no negative entry, so the product and everything
/// built from it are non-negative -- but stored as i32 that is a fact the backend cannot use,
/// and `/ 512` then carries the round-toward-zero correction on every move the search
/// reduces: the dividend materialised twice, biased, sign-tested and selected by a cmov,
/// where an unsigned shift stands alone. The widths are the bound: 124 * 124 * 193 is
/// 2,967,568, well inside u32.
pub inline fn reduction(i: bool, d: i32, mn: i32) i32 {
    const reduction_scale: u32 =
        @as(u32, reductions[@intCast(d)]) * @as(u32, reductions[@intCast(mn)]);
    const improving_term: u32 = @as(u32, @intFromBool(!i)) * reduction_scale * 193 / 512;
    return @as(i32, @intCast(reduction_scale + improving_term)) + 961;
}

// --- tests --------------------------------------------------------------
test "valueToTt / valueFromTt: mid-range scores pass through unchanged" {
    try std.testing.expectEqual(@as(i32, 500), valueToTt(500, 7));
    try std.testing.expectEqual(@as(i32, -500), valueToTt(-500, 7));
    try std.testing.expectEqual(@as(i32, 500), valueFromTt(500, 7, 50));
}

test "toCorrectedStaticEval: correction is a >>17 add, then clamp" {
    try std.testing.expectEqual(@as(i32, 300), toCorrectedStaticEval(300, 0));
    try std.testing.expectEqual(@as(i32, 301), toCorrectedStaticEval(300, 131072)); // +1
    try std.testing.expectEqual(@as(i32, 300), toCorrectedStaticEval(300, 131071)); // <131072 -> +0
}

// Pin the two Step 10 / Step 16 margins at the boundaries their formulas turn on. Both are
// pure integer functions carrying upstream's tuned constants, and until now the only thing
// holding either was the bench node count -- which moves when they move, but cannot say
// WHICH term moved, and cannot tell a transcription slip from an intended retune at all.
test "nullMoveReduction: the excess is measured from beta and steps every 261" {
    // R = 7 + depth/3 + max((static_eval - beta) / 261, 0); depth 9 -> 7 + 3 = 10.
    try std.testing.expectEqual(@as(i32, 10), nullMoveReduction(9, 0, 0, 20, 0));
    try std.testing.expectEqual(@as(i32, 10), nullMoveReduction(9, 260, 0, 20, 0)); // under the step
    try std.testing.expectEqual(@as(i32, 11), nullMoveReduction(9, 261, 0, 20, 0)); // exactly one step

    // The excess is relative to beta, not to zero: 700 - 100 = 600 -> +2.
    try std.testing.expectEqual(@as(i32, 12), nullMoveReduction(9, 700, 100, 20, 0));

    // A static eval BELOW beta must never shorten R. @divTrunc would hand back a negative
    // term here, so the @max(.., 0) is what stops a losing node from being searched deeper
    // than an equal one.
    try std.testing.expectEqual(@as(i32, 10), nullMoveReduction(9, -5000, 0, 20, 0));

    // The static-eval term stops at half the ply: 3000 over beta is 11 steps, but ply 6
    // allows 3 and ply 7 allows 3 too (C++ int division), ply 0 none at all.
    try std.testing.expectEqual(@as(i32, 13), nullMoveReduction(9, 3000, 0, 6, 0));
    try std.testing.expectEqual(@as(i32, 13), nullMoveReduction(9, 3000, 0, 7, 0));
    try std.testing.expectEqual(@as(i32, 10), nullMoveReduction(9, 3000, 0, 0, 0));

    // An odd worker reduces one ply less; an even one, the main thread included, does not.
    try std.testing.expectEqual(@as(i32, 9), nullMoveReduction(9, 0, 0, 20, 1));
    try std.testing.expectEqual(@as(i32, 10), nullMoveReduction(9, 0, 0, 20, 2));
}

test "seekMate: the threshold falls with root depth, and the score is read by magnitude" {
    // The curve upstream's commit message quotes, each point read either side of it:
    // 750 + 220000 / d^2 at d = 10, 16, 20, 50.
    try std.testing.expect(seekMate(seekMateThreshold(10), 2950));
    try std.testing.expect(!seekMate(seekMateThreshold(10), 2949));
    try std.testing.expect(seekMate(seekMateThreshold(16), 1609));
    try std.testing.expect(!seekMate(seekMateThreshold(16), 1608));
    try std.testing.expect(seekMate(seekMateThreshold(20), 1300));
    try std.testing.expect(!seekMate(seekMateThreshold(20), 1299));
    try std.testing.expect(seekMate(seekMateThreshold(50), 838));
    try std.testing.expect(!seekMate(seekMateThreshold(50), 837));

    // The division truncates: 220000 / 49 is 4489.79, so depth 7 asks for 5239, not 5240.
    try std.testing.expectEqual(@as(i32, 5239), seekMateThreshold(7));

    // A root move being MATED counts the same as mating: the sign must not matter.
    try std.testing.expect(seekMate(seekMateThreshold(16), -1609));
    try std.testing.expectEqual(seekMate(1300, 3000), seekMate(1300, -3000));

    // A line with no score yet (-VALUE_INFINITE, 32001) never hunts a mate, though from
    // depth 3 (25194) the threshold sits under its magnitude: a MultiPV line carries that
    // score after every fail low (upstream 72d52bbec).
    try std.testing.expect(seekMateThreshold(3) < value_inf);
    try std.testing.expect(!seekMate(seekMateThreshold(3), -value_inf));
    try std.testing.expect(seekMate(seekMateThreshold(3), value_inf - 1));

    // The two cutoffs Step 9 chooses between.
    try std.testing.expectEqual(@as(i32, 19), futilityDepth(false));
    try std.testing.expectEqual(@as(i32, 6), futilityDepth(true));
}

test "reductions: log-scaled, zero at 0 and 1, monotonic, comptime == runtime" {
    const r = &reductions;
    try std.testing.expectEqual(@as(u16, 0), r[0]);
    try std.testing.expectEqual(@as(u16, 0), r[1]); // log(1) == 0
    try std.testing.expectEqual(@as(u16, 15), r[2]);
    for (2..r.len) |i| try std.testing.expect(r[i] >= r[i - 1]);
    // The table is folded by the compiler's float arithmetic; recompute every entry with the
    // runtime `@log` and require the same integers.
    var probe: usize = 1;
    std.mem.doNotOptimizeAway(&probe);
    for (probe..r.len) |i| try std.testing.expectEqual(reductionEntry(i), r[i]);
}

test "reductions: no entry leaves u16, over the whole indexable range" {
    // The retype rests on the table having no negative entry AND no entry past 65535: it is
    // 2872/128 * ln(i), so the largest index the search can reach decides -- the bound that
    // matters is the one at MAX_MOVES.
    try std.testing.expectEqual(@as(u16, 124), reductions[255]);
    // ... and that reduction's product stays inside u32, which is what lets the
    // improving term be an unsigned shift rather than a rounded signed divide.
    const widest: u32 = @as(u32, reductions[255]) * @as(u32, reductions[255]) * 193;
    try std.testing.expect(widest < std.math.maxInt(u32));
}
