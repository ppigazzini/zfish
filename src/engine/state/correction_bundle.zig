const std = @import("std");

/// Bundle the five correction StatsEntry<int16> fields, one [2] page per
/// correctionHistory index (indexed by color). The pawn counter is a pair indexed by whether
/// any queen is on the board (upstream 7f531dcd9), in upstream's field order.
pub const CorrectionBundle = struct {
    pawn: [2]i16,
    minor: i16,
    nonpawn_white: i16,
    nonpawn_black: i16,
};

test {
    @import("std").testing.refAllDecls(@This());
}
