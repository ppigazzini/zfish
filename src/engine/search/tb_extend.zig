// Extend a tablebase-scored PV toward mate.
//
// Own upstream's syzygy_extend_pv (search.cpp:2096): hold the search PV while each move keeps the
// best available rank, truncate at the first move that does not, then walk toward mate on the
// top-ranked (minimal-DTZ) move. Borrow the scratch position and the DTZ ranking from
// root_move_build rather than restating them, and stay off the worker graph -- the reporter
// reaches this through the tb_extend_source seam, never by import.

const std = @import("std");
const board_core = @import("board_core");
const position_port = @import("position");
const movegen_port = @import("movegen");
const option_port = @import("option_source");
const time_source = @import("time_source");
const tb_extend_port = @import("tb_extend_source");
const root_move_build = @import("root_move_build");

const ScratchPosition = root_move_build.ScratchPosition;
const RankedRootMove = root_move_build.RankedRootMove;
const rankMovesAt = root_move_build.rankMovesAt;
const stableSortRankedMovesByTbRank = root_move_build.stableSortRankedMovesByTbRank;

const value_draw: i32 = 0;

/// Correct and extend the PV of a root move holding a tablebase score -- upstream
/// syzygy_extend_pv (search.cpp:2096). Hold the search PV while each move keeps the best available
/// rank, truncate at the first move that does not, then walk toward mate on the top-ranked
/// (minimal-DTZ) move. The mate is optimal only for simple endgames such as KRvK.
///
/// Write through the caller's ROOT PV list, which grows: a mate walk is bounded by mate, a draw
/// or the clock, never by a ply count.
///
/// Walk one live position forward from the root. `isDraw`/`isRepetition` read the state history,
/// so a position rebuilt from a FEN answers both wrongly.
pub const ExtendPvResult = tb_extend_port.ExtendPvResult;

/// Bound the walk to half the Move Overhead while a clock runs, so extending cannot spend the
/// move's time. Upstream: `2 * multiPV * elapsed >= moveOverhead`.
///
/// DIVIDE the budget by the number of PV lines rather than granting it to each: under MultiPV
/// every reported line is extended, so a per-line half-overhead let N lines spend N/2 of it and
/// lose on time. With the divisor, the whole report stays inside the same half.
///
/// `use_deadline` is FALSE under `nodestime` even with a clock running, because the walk's cost
/// there is do_move calls the global node counter never sees -- the clock cannot advance from
/// them, so aborting on wall time only makes the reported PV nondeterministic.
const ExtendDeadline = struct {
    start_ms: i64,
    move_overhead: i32,
    use_deadline: bool,
    multipv: usize,

    fn expired(self: ExtendDeadline) bool {
        if (!self.use_deadline) return false;
        const elapsed = time_source.now() - self.start_ms;
        return 2 * @as(i64, @intCast(self.multipv)) * elapsed >= @as(i64, self.move_overhead);
    }
};

/// Score a move by how much it restricts the opponent, breaking DTZ ties: charge 1 per reply and
/// 100 per reply that captures. Upstream folds this into tbRank before ranking.
fn opponentMobilityPenalty(scratch: *ScratchPosition, raw_move: u16) !i32 {
    try scratch.doMove(raw_move);
    defer position_port.undoMove(scratch.pos, raw_move);

    var replies: [256]u16 = undefined;
    const count = movegen_port.generateLegal(scratch.pos, replies[0..]);
    var penalty: i32 = 0;
    for (replies[0..count]) |reply| {
        penalty -= if (isCaptureMove(scratch.pos, reply)) 100 else 1;
    }
    return penalty;
}

fn isCaptureMove(pos: *const position_port.Position, raw_move: u16) bool {
    const move_type = board_core.moveTypeOf(raw_move);
    return (pos.board[board_core.moveTo(raw_move)] != 0 and move_type != board_core.mt_castling) or
        move_type == board_core.mt_en_passant;
}

pub fn syzygyExtendPv(
    pos: *const position_port.Position,
    pv: *tb_extend_port.RootPVMoves,
    value_in: i32,
    use_deadline: bool,
    multipv: usize,
) ExtendPvResult {
    var result = ExtendPvResult{ .value = value_in, .timed_out = false };
    if (pv.isEmpty()) return result;

    const deadline = ExtendDeadline{
        .start_ms = time_source.now(),
        .move_overhead = option_port.intByName("Move Overhead"),
        .use_deadline = use_deadline,
        .multipv = multipv,
    };

    // Refuse before any work when the budget is already spent -- `Move Overhead 0` under a
    // clock, where every later check would abort anyway and the walk would only pay to be
    // thrown away.
    if (deadline.expired()) return result;

    const rule50 = option_port.syzygy50MoveRule();

    var scratch = ScratchPosition.init(pos) catch return result;
    defer scratch.deinit();

    // Step 0: play the root move uncorrected; MultiPV in TB requires it kept.
    scratch.doMove(pv.at(0)) catch return result;
    var ply: usize = 1;

    var ranked: [256]RankedRootMove = undefined;

    // Step 1: walk the PV while each move still holds the best available rank.
    while (ply < pv.length) {
        const pv_move = pv.at(ply);

        var legal: [256]u16 = undefined;
        const legal_count = movegen_port.generateLegal(scratch.pos, legal[0..]);
        if (legal_count == 0) break;
        for (legal[0..legal_count], 0..) |m, i| {
            ranked[i] = .{ .raw_move = m, .reserved = 0, .tb_rank = 0, .tb_score = 0 };
        }
        const config = rankMovesAt(scratch.pos, false, ranked[0..legal_count]) catch break;

        // rankMovesAt sorted the moves, so ranked[0] carries the best rank.
        var pv_rank: ?i32 = null;
        for (ranked[0..legal_count]) |m| {
            if (m.raw_move == pv_move) pv_rank = m.tb_rank;
        }
        if (pv_rank == null or ranked[0].tb_rank != pv_rank.?) break;

        ply += 1;
        scratch.doMove(pv_move) catch break;

        // Reject a repetition or drawing move inside the TB regime.
        if (config.root_in_tb and
            ((rule50 and position_port.isDraw(scratch.pos, @intCast(ply))) or
                position_port.isRepetition(scratch.pos, @intCast(ply))))
        {
            position_port.undoMove(scratch.pos, pv_move);
            ply -= 1;
            break;
        }

        // Report a full PV only when all of it validated within the deadline.
        if (config.root_in_tb and deadline.expired()) break;
    }

    pv.resize(ply);

    // Step 2: extend toward mate by always taking the top-ranked move. The list grows, so the
    // only bounds are the walk's own: no legal move (mate), a draw, the deadline, or a position
    // DTZ does not rank. THAT IT TERMINATES rests on DTZ: it plays only from positions DTZ
    // ranked, and with Syzygy50MoveRule off only from decisive ones, so DTZ falls along the
    // line. There is no length cap behind that argument.
    while (!(rule50 and position_port.isDraw(scratch.pos, 0))) {
        if (deadline.expired()) break;

        var legal: [256]u16 = undefined;
        const legal_count = movegen_port.generateLegal(scratch.pos, legal[0..]);
        if (legal_count == 0) break; // mate found

        for (legal[0..legal_count], 0..) |m, i| {
            const penalty = opponentMobilityPenalty(&scratch, m) catch 0;
            ranked[i] = .{ .raw_move = m, .reserved = 0, .tb_rank = penalty, .tb_score = 0 };
        }

        // Pre-sort on the mobility tie-break; rankMovesAt's stable sort then keeps it as the
        // secondary key among moves of equal DTZ.
        stableSortRankedMovesByTbRank(ranked[0..legal_count]);

        const config = rankMovesAt(scratch.pos, true, ranked[0..legal_count]) catch break;

        if (!config.root_in_tb) break;

        // When the best move only draws, so does the PV. Without DTZ the walk cannot follow it,
        // and with the 50-move rule off nothing would end it, so stop here (upstream 5898814ff).
        if (ranked[0].tb_score == value_draw and (!config.dtz_ranked or !rule50)) {
            result.value = value_draw;
            break;
        }

        // Without DTZ there may be no mate to reach.
        if (!config.dtz_ranked) break;

        const pv_move = ranked[0].raw_move;
        pv.pushBack(pv_move);
        scratch.doMove(pv_move) catch break;
    }

    // A draw here is exceptional: it requires rule50 on and a position reached with a non-optimal
    // 50-move counter, which DTZ rounding cannot rank correctly (Stockfish issue 5175). Report the
    // score of the PV actually found. With the rule off only a repetition draws.
    if (if (rule50) position_port.isDraw(scratch.pos, 0) else position_port.isRepetition(scratch.pos, 0))
        result.value = value_draw;

    // Take the warning from one final reading of the clock, as upstream does after undoing the PV
    // (search.cpp:2223). A walk that never tripped a break can still end over budget, and that
    // case must warn too: the condition is "the extension ran out of time", not "a loop stopped".
    result.timed_out = deadline.expired();

    return result;
}

test "isCaptureMove reads the destination, not the origin" {
    var pos: position_port.Position = undefined;
    pos.board = @splat(0);
    const e1 = 4;
    const h1 = 7;
    const e2 = 12;
    const e7 = 52;
    pos.board[e1] = 6; // white king
    pos.board[h1] = 4; // white rook
    pos.board[e2] = 1; // white pawn
    pos.board[e7] = 9; // black pawn
    const make = struct {
        fn move(from: u16, to: u16) u16 {
            return (from << 6) | to;
        }
    }.move;
    try std.testing.expect(!isCaptureMove(&pos, make(e2, 20)));
    try std.testing.expect(isCaptureMove(&pos, make(e2, e7)));
    // Castling lands on the king's own rook, and en passant on an empty square.
    try std.testing.expect(!isCaptureMove(&pos, make(e1, h1) | board_core.mt_castling));
    try std.testing.expect(isCaptureMove(&pos, make(e2, 20) | board_core.mt_en_passant));
}
