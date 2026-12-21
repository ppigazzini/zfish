// Construct root moves + Syzygy tablebase root-ranking.
//
// Build the `go`-path root moves: rank the legal / searchmoves by DTZ then WDL when
// tablebases are loaded, build the RootMoves array the workers bind to, and own
// the scratch position + root-FEN helpers it needs. Pure over position / state_list /
// movegen plus the injected tb_source / option_source seams -- NO thread or worker-pool
// dependency, so the OOM paths here are unit-testable in isolation.

const std = @import("std");
const tb_config_types = @import("tb_config");
const position_port = @import("position");
const search_types = @import("search_types");
const state_list = @import("state_list");
const tb_source = @import("tb_source");
const option_port = @import("option_source");
const movegen_port = @import("movegen");
const position_snapshot = @import("position_snapshot");

const PositionSnapshot = position_snapshot.PositionSnapshot;
const PendingStateStorage = state_list.PendingStateStorage;

const value_draw: i32 = 0;
const value_mate: i32 = 32000;
const value_none: i32 = 32002;
const value_infinite: i32 = 32001;
const value_tb_win_in_max_ply: i32 = 31507;
const value_tb_loss_in_max_ply: i32 = -31507;
const max_ply: i32 = 246;
/// Upstream's VALUE_TB, the score a proven tablebase win carries (bd7666cf4 names it in the probe).
const value_tb: i32 = value_mate - max_ply - 1;
const max_dtz: i32 = 1 << 18;
const square_count: usize = 64;
const white_oo: u8 = 1;
const white_ooo: u8 = 2;
const black_oo: u8 = 4;
const black_ooo: u8 = 8;
const pawn_value: i32 = 208;
const probe_fail: i32 = 0;
const wdl_loss: i32 = -2;
const wdl_blessed_loss: i32 = -1;
const wdl_draw: i32 = 0;
const wdl_cursed_win: i32 = 1;
const wdl_win: i32 = 2;

const wdl_to_rank = [_]i32{
    -max_dtz,
    -max_dtz + 101,
    0,
    max_dtz - 101,
    max_dtz,
};

const wdl_to_value = [_]i32{
    -value_tb,
    value_draw - 2,
    value_draw,
    value_draw + 2,
    value_tb,
};

/// Re-export TbConfig from its std-only leaf: the Worker embeds one, this module
/// produces it, and neither should own the definition the other reads.
pub const TbConfig = tb_config_types.TbConfig;

const TablebaseProbe = tb_source.ProbeResult;

pub const RankedRootMove = struct {
    raw_move: u16,
    reserved: u16,
    tb_rank: i32,
    tb_score: i32,
};

/// Build/destroy the RootMoves array: a plain `count`-element []RootMove, each
/// element zeroed then initialised to the RootMove default (scores at -VALUE_INFINITE)
/// with the ranked tb fields and the single-move PV. The worker copies it into its own
/// slice-header buffer (workerSetRootMoves reads src.ptr/src.len).
///
/// Each element OWNS its two PV buffers, so this is the allocation site for them too, and
/// rootMovesDestroy below is the one release. Reserve `1 + pv_capacity`: that is the longest PV
/// `rootUpdate` can assemble -- its own move plus a full PVMoves from the child -- so the search
/// path never allocates. Only the tablebase walk, which runs at emit time, can ask for more.
fn rootMovesCreateRanked(items: [*]const RankedRootMove, count: usize) ?[]search_types.RootMove {
    if (count == 0) return &[_]search_types.RootMove{};
    const elems = std.heap.c_allocator.alloc(search_types.RootMove, count) catch return null;
    for (elems, 0..) |*rm, i| {
        rm.* = std.mem.zeroes(search_types.RootMove);
        rm.score = -value_infinite;
        rm.previous_score = -value_infinite;
        rm.average_score = -value_infinite;
        rm.mean_squared_score = -(value_infinite * value_infinite);
        rm.uci_score = -value_infinite;
        rm.tb_rank = items[i].tb_rank;
        rm.tb_score = items[i].tb_score;
        rm.pv.reserve(1 + search_types.pv_capacity);
        rm.previous_pv.reserve(1 + search_types.pv_capacity);
        rm.pv.pushBack(items[i].raw_move);
        // Seed the previous line too: a stop before the first iteration reports it, and an
        // empty one ends the info line in a bare `pv` (upstream 7924889cb).
        rm.previous_pv.pushBack(items[i].raw_move);
    }
    return elems;
}
pub fn rootMovesDestroy(rm: []search_types.RootMove) void {
    if (rm.len == 0) return;
    for (rm) |*elem| elem.deinit();
    std.heap.c_allocator.free(rm);
}

pub fn buildRootFen(pos: *const position_port.Position) ?[]u8 {
    var pieces: [square_count]u8 = undefined;
    position_port.accumulatorSnapshot(pos, &pieces);
    const snapshot = loadPositionSnapshot(pos);

    return position_port.formatFen(
        &pieces,
        snapshot.side_to_move,
        snapshot.is_chess960,
        snapshot.castling_rights,
        snapshot.castling_rook_square[white_oo],
        snapshot.castling_rook_square[white_ooo],
        snapshot.castling_rook_square[black_oo],
        snapshot.castling_rook_square[black_ooo],
        snapshot.ep_square,
        snapshot.rule50_count,
        snapshot.game_ply,
    );
}

pub const ScratchPosition = struct {
    pos: *position_port.Position,
    storage: *PendingStateStorage,

    pub fn init(root_fen: []const u8, chess960: u8) !ScratchPosition {
        const pos = position_port.create() orelse return error.OutOfMemory;
        errdefer position_port.destroy(pos);

        const storage = state_list.storageCreate() orelse return error.OutOfMemory;
        errdefer state_list.storageDestroy(storage);

        var scratch = ScratchPosition{ .pos = pos, .storage = storage };
        try scratch.reset(root_fen, chess960);
        return scratch;
    }

    pub fn deinit(self: *ScratchPosition) void {
        state_list.storageDestroy(self.storage);
        position_port.destroy(self.pos);
    }

    pub fn reset(self: *ScratchPosition, root_fen: []const u8, chess960: u8) error{OutOfMemory}!void {
        const root_state = try state_list.storageReset(self.storage);
        if (position_port.setPositionState(self.pos, root_fen.ptr, root_fen.len, chess960, root_state)) |err| {
            defer std.heap.c_allocator.free(err);
            @panic("scratch position set failed");
        }
    }

    pub fn doMove(self: *ScratchPosition, raw_move: u16) error{OutOfMemory}!void {
        const next_state = try state_list.storagePush(self.storage);
        position_port.doMoveState(self.pos, raw_move, next_state);
    }
};

fn countPieces(pos: *const position_port.Position) usize {
    var pieces: [square_count]u8 = undefined;
    position_port.accumulatorSnapshot(pos, &pieces);

    var count: usize = 0;
    for (pieces) |piece| {
        if (piece != 0)
            count += 1;
    }
    return count;
}

fn loadTbConfig(pos: *const position_port.Position) TbConfig {
    // Read syzygy options from the global option model (option_port.*), not a
    // handle -- so no `options` param is threaded here.
    _ = pos;
    var config = TbConfig{
        .cardinality = option_port.syzygyProbeLimit(),
        .root_in_tb = false,
        .use_rule50 = option_port.syzygy50MoveRule(),
        .probe_depth = option_port.syzygyProbeDepth(),
    };

    const max_cardinality: i32 = @intCast(tb_source.maxCardinality());
    if (config.cardinality > max_cardinality) {
        config.cardinality = max_cardinality;
        config.probe_depth = 0;
    }
    // NOTE: SF does NOT zero cardinality for positions larger than the TB -- it keeps it so the
    // in-search Step 7 probe fires at smaller (in-tree) positions. Whether the ROOT itself is
    // ranked is a separate `cardinality >= pieceCount && !castling` gate in buildRootMoves.
    return config;
}

fn probePosition(pos: *const position_port.Position) !TablebaseProbe {
    const snapshot = loadPositionSnapshot(pos);
    const fen_text = buildRootFen(pos) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.free(fen_text);
    return tb_source.probeFen(fen_text.ptr, fen_text.len, snapshot.is_chess960);
}

fn dtzBeforeZeroing(wdl: i32) i32 {
    return switch (wdl) {
        wdl_win => 1,
        wdl_cursed_win => 101,
        wdl_blessed_loss => -101,
        wdl_loss => -1,
        else => 0,
    };
}

const DtzRankResult = enum {
    success,
    fallback_to_wdl,
};

/// Mirror SF Position::dtz_is_dtm: pawnless && (3-men || 4-men-minors-only). When true the DTZ tables rank
/// exactly like DTM, so the root ranking uses the exact DTZ (rankDTZ); otherwise all winning moves
/// tie at MAX_DTZ and the tie-break is the (movegen) order.
fn dtzIsDtm(pos: *const position_port.Position) bool {
    var pieces: [square_count]u8 = undefined;
    position_port.accumulatorSnapshot(pos, &pieces);
    var total: usize = 0;
    var pawns: usize = 0;
    var queens_rooks: usize = 0;
    for (pieces) |p| {
        if (p == 0) continue;
        total += 1;
        const t = p & 7;
        if (t == 1) pawns += 1;
        if (t == 4 or t == 5) queens_rooks += 1;
    }
    return pawns == 0 and (total == 3 or (total == 4 and queens_rooks == 0));
}

fn rankRootMovesDtz(
    root_fen: []const u8,
    chess960: u8,
    rule50: bool,
    rank_dtz: bool,
    root_rule50: i32,
    root_has_repeated: bool,
    ranked_moves: []RankedRootMove,
) !DtzRankResult {
    var scratch: ScratchPosition = try .init(root_fen, chess960);
    defer scratch.deinit();

    const bound: i32 = if (rule50) @divTrunc(max_dtz, 2) - 100 else 1;

    for (ranked_moves) |*ranked_move| {
        try scratch.reset(root_fen, chess960);
        try scratch.doMove(ranked_move.raw_move);

        var dtz: i32 = 0;
        if (loadPositionSnapshot(scratch.pos).rule50_count == 0) {
            const probe = try probePosition(scratch.pos);
            if (probe.wdl_state == probe_fail)
                return .fallback_to_wdl;
            dtz = dtzBeforeZeroing(-probe.wdl);
        } else if ((rule50 and position_port.isDraw(scratch.pos, 1)) or
            position_port.isRepetition(scratch.pos, 1))
        {
            dtz = 0;
        } else {
            const probe = try probePosition(scratch.pos);
            if (probe.dtz_state == probe_fail)
                return .fallback_to_wdl;

            dtz = -probe.dtz;
            dtz = if (dtz > 0)
                dtz + 1
            else if (dtz < 0)
                dtz - 1
            else
                0;
        }

        if (loadPositionSnapshot(scratch.pos).checkers != 0 and dtz == 2) {
            var legal_moves: [256]u16 = undefined;
            if (movegen_port.generateLegal(scratch.pos, legal_moves[0..]) == 0)
                dtz = 1;
        }

        const rank_term: i32 = if (rank_dtz) dtz else 0; // SF (rankDTZ ? dtz : 0)
        const rank: i32 = if (dtz > 0)
            if (dtz + root_rule50 <= 99 and !root_has_repeated)
                max_dtz - rank_term
            else
                @divTrunc(max_dtz, 2) - (dtz + root_rule50)
        else if (dtz < 0)
            if (-dtz * 2 + root_rule50 < 100)
                -max_dtz - rank_term
            else
                -@divTrunc(max_dtz, 2) + (-dtz + root_rule50)
        else
            0;

        ranked_move.tb_rank = rank;
        ranked_move.tb_score = if (rank >= bound)
            value_tb
        else if (rank > 0)
            @divTrunc(@max(@as(i32, 3), rank - (@divTrunc(max_dtz, 2) - 200)) * pawn_value, 200)
        else if (rank == 0)
            value_draw
        else if (rank > -bound)
            @divTrunc(@min(@as(i32, -3), rank + (@divTrunc(max_dtz, 2) - 200)) * pawn_value, 200)
        else
            -value_tb;
    }

    return .success;
}

pub fn loadPositionSnapshot(pos: *const position_port.Position) PositionSnapshot {
    var snapshot = std.mem.zeroes(PositionSnapshot);
    position_port.fillSnapshot(pos, &snapshot);
    return snapshot;
}

fn rankRootMovesWdl(
    root_fen: []const u8,
    chess960: u8,
    rule50: bool,
    ranked_moves: []RankedRootMove,
) !bool {
    var scratch: ScratchPosition = try .init(root_fen, chess960);
    defer scratch.deinit();

    for (ranked_moves) |*ranked_move| {
        try scratch.reset(root_fen, chess960);
        try scratch.doMove(ranked_move.raw_move);

        var wdl: i32 = undefined;
        // Take `rule50` on the CLOCK half of the draw test, exactly as rankRootMovesDtz above
        // spells it. This test used to ignore the option, so with Syzygy50MoveRule false --
        // the setting whose whole meaning is that the halfmove clock does not end the game --
        // every root move became a draw the moment that clock crossed 99. rankMovesAt then
        // sees every tb_rank equal with tb_score <= draw, zeroes the cardinality, and the
        // search stops probing the tables at all: a won position, ranked as drawn, with the
        // tablebases switched off under it.
        //
        // A repetition is a draw under EITHER setting, which is why only the clock half takes
        // the flag. With the option on the two forms agree -- isDraw already covers
        // repetition -- so nothing changes at the default.
        if ((rule50 and position_port.isDraw(scratch.pos, 1)) or
            position_port.isRepetition(scratch.pos, 1))
        {
            wdl = wdl_draw;
        } else {
            const probe = try probePosition(scratch.pos);
            if (probe.wdl_state == probe_fail)
                return false;
            wdl = -probe.wdl;
        }

        ranked_move.tb_rank = wdl_to_rank[@intCast(wdl + 2)];

        var score_wdl = wdl;
        if (!rule50) {
            score_wdl = if (wdl > 0)
                wdl_win
            else if (wdl < 0)
                wdl_loss
            else
                wdl_draw;
        }
        ranked_move.tb_score = wdl_to_value[@intCast(score_wdl + 2)];
    }

    return true;
}

pub fn stableSortRankedMovesByTbRank(ranked_moves: []RankedRootMove) void {
    var index: usize = 1;
    while (index < ranked_moves.len) : (index += 1) {
        const current = ranked_moves[index];
        var insert_at = index;

        while (insert_at > 0 and ranked_moves[insert_at - 1].tb_rank < current.tb_rank) : (insert_at -= 1) {
            ranked_moves[insert_at] = ranked_moves[insert_at - 1];
        }
        ranked_moves[insert_at] = current;
    }
}

/// Rank `ranked_moves` at `pos` -- upstream Tablebases::rank_root_moves (tbprobe.cpp:1780). Serve
/// any position, not just the root, so the PV extender ranks each step of its walk.
///
/// Own the sort and the failure cleanup. Zeroing every tbRank on a failed probe is required, not
/// tidiness: a DTZ pass that bails to WDL has already written ranks for the moves it reached, and
/// a WDL pass that then fails leaves those ranks describing a probe that did not succeed.
pub fn rankMovesAt(
    pos: *const position_port.Position,
    pos_fen: []const u8,
    chess960: u8,
    rank_dtz_in: bool,
    ranked_moves: []RankedRootMove,
) !TbConfig {
    var config = loadTbConfig(pos);
    if (ranked_moves.len == 0) return config;

    var dtz_available = true;
    const snapshot = loadPositionSnapshot(pos);

    if (config.cardinality >= @as(i32, @intCast(countPieces(pos))) and snapshot.castling_rights == 0) {
        // SF: rankDTZ = rankDTZ || pos.dtz_is_dtm()
        const rank_dtz = rank_dtz_in or dtzIsDtm(pos);
        switch (try rankRootMovesDtz(
            pos_fen,
            chess960,
            config.use_rule50,
            rank_dtz,
            snapshot.rule50_count,
            position_port.hasRepeated(pos),
            ranked_moves,
        )) {
            .success => config.root_in_tb = true,
            .fallback_to_wdl => {
                dtz_available = false;
                if (try rankRootMovesWdl(pos_fen, chess960, config.use_rule50, ranked_moves))
                    config.root_in_tb = true;
            },
        }
    }

    if (config.root_in_tb) {
        config.dtz_ranked = dtz_available;
        stableSortRankedMovesByTbRank(ranked_moves);
        if (dtz_available or ranked_moves[0].tb_score <= value_draw)
            config.cardinality = 0;
    } else {
        for (ranked_moves) |*m| m.tb_rank = 0;
    }
    return config;
}

pub fn buildRootMoves(
    allocator: std.mem.Allocator,
    pos: *const position_port.Position,
    root_fen: []const u8,
    chess960: u8,
    move_raws: []const u16,
) !struct { root_moves: []search_types.RootMove, tb_config: TbConfig } {
    const ranked_moves = try allocator.alloc(RankedRootMove, move_raws.len);
    defer allocator.free(ranked_moves);

    for (move_raws, 0..) |raw_move, index| {
        ranked_moves[index] = .{
            .raw_move = raw_move,
            .reserved = 0,
            .tb_rank = 0,
            .tb_score = 0,
        };
    }

    // Rank the root moves only when the root fits the TB and cannot castle; otherwise search the
    // root normally, keeping cardinality so Step 7 still probes smaller in-tree positions.
    // rankMovesAt ORs `pos.dtz_is_dtm()` into the rankDTZ passed here.
    const tb_config = try rankMovesAt(pos, root_fen, chess960, false, ranked_moves);

    const root_moves = rootMovesCreateRanked(ranked_moves.ptr, ranked_moves.len) orelse
        return error.OutOfMemory;
    return .{
        .root_moves = root_moves,
        .tb_config = tb_config,
    };
}
