// Score moves: the ScoreInput/SortEntry/MovePickerState/MovePickerContext types
// plus scoreValue/scoreList and the low-level move-bit / history-load helpers
// they use.

const std = @import("std");
const board_core = @import("board_core");
/// Single-source the move-word decoders; legality.zig aliases the same set.
const moveFrom = board_core.moveFrom;
const moveTo = board_core.moveTo;
const moveType = board_core.moveTypeOf;
const shared_history_types = @import("shared_history_types");
const SharedHistories = shared_history_types.SharedHistories;

const movepick_history = @import("movepick_history.zig");
const HistoryEntry = movepick_history.HistoryEntry;
const AtomicHistoryEntry = movepick_history.AtomicHistoryEntry;
const MainHistoryRow = movepick_history.MainHistoryRow;
const LowPlyHistoryRow = movepick_history.LowPlyHistoryRow;
const CaptureHistoryRow = movepick_history.CaptureHistoryRow;
const PieceToHistoryRow = movepick_history.PieceToHistoryRow;
const PawnHistoryRow = movepick_history.PawnHistoryRow;
const ContHistSlot = movepick_history.ContHistSlot;
const pawnHistoryBlock = movepick_history.pawnHistoryBlock;
const pawnHistoryRead = movepick_history.pawnHistoryRead;
const continuationHistoryRead = movepick_history.continuationHistoryRead;
const historyElemIndex = movepick_history.historyElemIndex;
const pawnHistoryReadAt = movepick_history.pawnHistoryReadAt;
const continuationHistoryReadAt = movepick_history.continuationHistoryReadAt;

const seeGe = @import("legality").seeGe;
const bitboard = @import("bitboard");
const position_types = @import("position_types");
const Position = position_types.Position;
const movegen = @import("movegen");

const captures: u8 = 0;
const quiets: u8 = 1;
const evasions: u8 = 2;

const file_a_bb: u64 = 0x0101010101010101;
const file_h_bb: u64 = file_a_bb << 7;

const no_piece_type: u8 = 0;
const pawn: u8 = 1;
const knight: u8 = 2;
const bishop: u8 = 3;
const rook: u8 = 4;
const queen: u8 = 5;
const king: u8 = 6;
const all_pieces = board_core.all_pieces;

const main_tt: i32 = 0;
const capture_init: i32 = 1;
const good_capture: i32 = 2;
const quiet_init: i32 = 3;
const good_quiet: i32 = 4;
const bad_capture: i32 = 5;
const bad_quiet: i32 = 6;

const evasion_tt: i32 = 7;
const evasion_init: i32 = 8;
const evasion: i32 = 9;

const probcut_tt: i32 = 10;
const probcut_init: i32 = 11;
const probcut: i32 = 12;

const qsearch_tt: i32 = 13;
const qcapture_init: i32 = 14;
const qcapture: i32 = 15;

const max_moves: usize = 256;
const good_quiet_threshold: i32 = -14000;
const min_sort_limit: i32 = std.math.minInt(i32);
const low_ply_history_size: i32 = 5;
const low_ply_history_entries: usize = 5;
const piece_nb: usize = 16;
const square_nb: usize = 64;
const piece_type_nb: usize = 8;

const north_east: i8 = 9;
const north_west: i8 = 7;
const south_east: i8 = -7;
const south_west: i8 = -9;

const normal_move: u16 = 0;
const promotion_move: u16 = 1 << 14;
const en_passant_move: u16 = 2 << 14;
const castling_move: u16 = 3 << 14;

const piece_values = [_]i32{
    0, 208, 781, 825, 1276, 2538, 0, 0,
    0, 208, 781, 825, 1276, 2538, 0, 0,
};

/// Fold a move-ordering weight into the piece values at compile time.
fn scaledPieceValues(comptime scale: i32) [16]i32 {
    var values = piece_values;
    for (&values) |*v| v.* *= scale;
    return values;
}
const captured_values = scaledPieceValues(7);
const threat_values = scaledPieceValues(20);

pub const ScoreInput = struct {
    raw_move: u16,
    check_bonus: u8,
    from_threatened: u8,
    to_threatened: u8,
    capture_stage: u8,
    capture_history: i32,
    captured_piece_value: i32,
    main_history: i32,
    pawn_history: i32,
    continuation_sum: i32,
    piece_value: i32,
    low_ply_bonus: i32,
};

/// extern to pin declaration order: raw_move+reserved form the 4-byte "move" lane at
/// offset 0, value the 4-byte lane at offset 4 -- matching upstream's ExtMove{move,value}
/// and what movepick_sort_avx512's vectorized reassembly assumes. A plain struct sorts by
/// descending alignment (i32 before u16), which put value at offset 0 -- harmless while
/// every reader used named fields, but wrong for the SIMD path, which loads/stores the
/// two 4-byte halves by position.
pub const SortEntry = extern struct {
    raw_move: u16,
    reserved: u16,
    value: i32,
};

comptime {
    std.debug.assert(@offsetOf(SortEntry, "raw_move") == 0);
    std.debug.assert(@offsetOf(SortEntry, "value") == 4);
    std.debug.assert(@sizeOf(SortEntry) == 8);
}

pub const MovePickerState = struct {
    tt_move_raw: u16,
    stage: i32,
    threshold: i32,
    depth: i32,
    skip_quiets: u8,
    cur: usize,
    end_cur: usize,
    end_bad_captures: usize,
    end_captures: usize,
    end_generated: usize,
    bad_quiets: usize,
    moves: [*]SortEntry,
};

pub const MovePickerContext = struct {
    pos: *const Position,
    main_history: ?[*]const MainHistoryRow,
    low_ply_history: ?[*]const LowPlyHistoryRow,
    capture_history: ?[*]const CaptureHistoryRow,
    continuation_history: ?[]const ContHistSlot,
    shared_history: ?*const SharedHistories,
    ply: i32,
};

/// Compute the per-move score. Upstream's MovePicker::score() computes this straight into the
/// move's value in a single pass; keeping it a leaf over ScoreInput lets scoreList do
/// the same without materialising the inputs.
fn scoreValue(comptime kind: u8, input: ScoreInput) i32 {
    return switch (kind) {
        captures => input.capture_history + input.captured_piece_value,
        // Add the check bonus last, in upstream's term order (c1bca2896).
        quiets => 2 * input.main_history +
            2 * input.pawn_history +
            input.continuation_sum +
            input.piece_value * (@as(i32, input.from_threatened) - @as(i32, input.to_threatened)) +
            input.low_ply_bonus +
            @as(i32, input.check_bonus) * 16384,
        evasions => if (input.capture_stage != 0)
            input.captured_piece_value + (1 << 28)
        else
            input.main_history + input.continuation_sum,
        else => unreachable,
    };
}

pub fn scoreList(comptime kind: u8, context: *const MovePickerContext, outputs: [*]SortEntry) usize {
    var move_list: [max_moves]u16 = undefined;
    const count = switch (kind) {
        captures => movegen.generateCaptures(context.pos, move_list[0..]),
        quiets => movegen.generateQuiets(context.pos, move_list[0..]),
        evasions => movegen.generateEvasions(context.pos, move_list[0..]),
        else => unreachable,
    };

    const pos = context.pos;
    const side_to_move = pos.side_to_move;

    // Hoist every loop-invariant scalar and table base into locals BEFORE the scoring
    // loop: Zig has no type-based alias analysis, so the outputs[] store forces LLVM to
    // re-load anything still read through context/pos on every iteration, while a local
    // cannot alias the store and stays in a register. Upstream's compiler hoists the
    // same loads via TBAA. Each kind unwraps only the tables it reads — ProbCut passes
    // null for everything but the capture history.
    const capture_base: [*]const CaptureHistoryRow = if (kind == captures)
        context.capture_history.?
    else
        undefined;

    const need_main = kind == quiets or kind == evasions;
    const main_row: *const MainHistoryRow = if (need_main)
        &context.main_history.?[@as(usize, side_to_move)]
    else
        undefined;
    const cont_slots: []const ContHistSlot = if (need_main)
        context.continuation_history.?
    else
        undefined;
    const cont0: [*]const PieceToHistoryRow = if (need_main)
        cont_slots[0].?
    else
        undefined;

    const ply = context.ply;
    var cont1: [*]const PieceToHistoryRow = undefined;
    var cont2: [*]const PieceToHistoryRow = undefined;
    var cont3: [*]const PieceToHistoryRow = undefined;
    var cont5: [*]const PieceToHistoryRow = undefined;
    var pawn_block: ?[*]const PawnHistoryRow = null;
    var lowply_row: *const LowPlyHistoryRow = undefined;
    var threat_by_lesser: [7]u64 = @splat(0);
    // Hoist the check-square planes BESIDE the threat ones. The per-move read is
    // `pos.st.check_squares[piece_type]`, behind an `st` the loop has no register left to
    // hold -- the six history planes, the board, the move list and the trip count are
    // already more live pointers than the machine has -- so `st` comes back off the stack
    // once a move and the plane load hangs off it. Copied into a local, the read is one
    // stack-relative load, which is what the neighbouring `threat_by_lesser` read already
    // costs. The copy is paid once per generated list against one instruction saved per
    // move in it, and a quiet list is dozens of moves.
    var check_squares: [8]u64 = @splat(0);
    if (kind == quiets) {
        cont1 = cont_slots[1].?;
        cont2 = cont_slots[2].?;
        cont3 = cont_slots[3].?;
        cont5 = cont_slots[5].?;
        pawn_block = pawnHistoryBlock(context.shared_history, pos.st.pawn_key);
        if (ply < low_ply_history_size)
            lowply_row = &context.low_ply_history.?[@as(usize, @intCast(ply))];

        // Read the other side's threats (upstream 400c23f97), filled on first read
        // (6a9ec5c33). They ray through our own king, which changes nothing here: a quiet
        // list is never generated in check, so no enemy ray reaches that king.
        threat_by_lesser[pawn] = 0;
        threat_by_lesser[knight] = movegen.threatsBy(pos, pawn);
        threat_by_lesser[bishop] = threat_by_lesser[knight];
        threat_by_lesser[rook] = movegen.threatsBy(pos, knight) | movegen.threatsBy(pos, bishop) | threat_by_lesser[knight];
        threat_by_lesser[queen] = movegen.threatsBy(pos, rook) | threat_by_lesser[rook];
        threat_by_lesser[king] = 0;
        check_squares = pos.st.check_squares;
    }

    // Read the other side's threats once for a capture list, filled on first read; an
    // empty list never pays for them (upstream eb0403f1d).
    const threats: u64 = if (kind == captures and count != 0) movegen.threatsBy(pos, all_pieces) else 0;

    for (0..count) |index| {
        const raw_move = move_list[index];
        const from = moveFrom(raw_move);
        const to = moveTo(raw_move);
        const piece = pieceAt(pos, from);
        const piece_type = typeOf(piece);
        const captured_piece = pieceAt(pos, to);

        var input = ScoreInput{
            .raw_move = raw_move,
            .check_bonus = 0,
            .from_threatened = 0,
            .to_threatened = 0,
            .capture_stage = 0,
            .capture_history = 0,
            .captured_piece_value = 0,
            .main_history = 0,
            .pawn_history = 0,
            .continuation_sum = 0,
            .piece_value = 0,
            .low_ply_bonus = 0,
        };

        switch (kind) {
            captures => {
                input.capture_history =
                    capture_base[@as(usize, piece)][@as(usize, to)][@intFromBool(threats & (@as(u64, 1) << @intCast(to)) != 0)][@as(usize, typeOf(captured_piece))].value;
                input.captured_piece_value = captured_values[@as(usize, captured_piece)];
            },
            quiets => {
                // One element index for all six planes read at [piece][to]. Each of them is
                // a base displaced by `piece * 64` plus a scaled `to`, so the subscript pair
                // costs an add per plane per move; named once it costs one.
                const hi = historyElemIndex(piece, to);
                input.main_history = main_row[@as(usize, raw_move)].value;
                input.pawn_history = pawnHistoryReadAt(pawn_block, hi);
                input.continuation_sum =
                    continuationHistoryReadAt(cont0, hi) +
                    continuationHistoryReadAt(cont1, hi) +
                    continuationHistoryReadAt(cont2, hi) +
                    continuationHistoryReadAt(cont3, hi) +
                    continuationHistoryReadAt(cont5, hi);
                input.check_bonus = @intFromBool(
                    // Read the cached enemy-king check rings (state_setup.setExtraBitboards)
                    // instead of rebuilding the slider rings from magics on every quiet move --
                    // the recompute also carried a per-type switch (an indirect-branch mispredictor).
                    (check_squares[piece_type] & squareMask(to)) != 0 and
                        seeGe(pos, raw_move, -75),
                );
                // Test the bit by its POSITION, not against a mask. `bb & (1 << s)` hands the
                // backend a value and it materialises the mask in a register; `(bb >> s) & 1`
                // hands it a bit position and it emits a `bt`. Both squares are tested against
                // the same bitboard, so the mask form also kept a live register per square.
                input.from_threatened = @truncate(
                    (threat_by_lesser[piece_type] >> @intCast(from)) & 1,
                );
                input.to_threatened = @truncate(
                    (threat_by_lesser[piece_type] >> @intCast(to)) & 1,
                );
                input.piece_value = threat_values[@as(usize, piece_type)];

                if (ply < low_ply_history_size) {
                    input.low_ply_bonus = @divTrunc(
                        8 * @as(i32, lowply_row[@as(usize, raw_move)].value),
                        1 + ply,
                    );
                }
            },
            evasions => {
                input.main_history = main_row[@as(usize, raw_move)].value;
                input.continuation_sum = continuationHistoryRead(cont0, piece, to);
                input.captured_piece_value = piece_values[@as(usize, captured_piece)];
                input.capture_stage = @intFromBool(captureStage(pos, raw_move));
            },
            else => unreachable,
        }

        outputs[index] = .{ .raw_move = raw_move, .reserved = 0, .value = scoreValue(kind, input) };
    }

    return count;
}

fn typeOf(piece: u8) u8 {
    return piece & 7;
}

fn squareMask(square: u8) u64 {
    return @as(u64, 1) << @intCast(square);
}

fn captureStage(pos: *const Position, raw_move: u16) bool {
    return isCapture(pos, raw_move) or promotionType(raw_move) == queen;
}

fn isCapture(pos: *const Position, raw_move: u16) bool {
    return (pieceAt(pos, moveTo(raw_move)) != 0 and moveType(raw_move) != castling_move) or
        moveType(raw_move) == en_passant_move;
}

fn pieceAt(pos: *const Position, square: u8) u8 {
    return pos.board[@as(usize, square)];
}

fn promotionType(raw_move: u16) u8 {
    return @intCast(((raw_move >> 12) & 0x3) + knight);
}

test {
    @import("std").testing.refAllDecls(@This());
}
