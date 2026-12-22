const std = @import("std");

/// Divide the move-loop history down to lmr_depth. (*Scaler): generally, lower divisors
/// scale well. The tuned 16-entry table this replaced was a parabola in disguise
/// (upstream ce330df8).
fn lmrDivisor(depth: i32) i32 {
    const d: i32 = @min(depth, 16);
    return 2989 + 6 * (d - 9) * (d - 8);
}

/// Hold 2^32 over each divisor, rounded up.
const lmr_multipliers: [17]i64 = blk: {
    var table: [17]i64 = undefined;
    for (&table, 0..) |*m, d| {
        const divisor: i64 = lmrDivisor(d);
        std.debug.assert(divisor > 1 and divisor < 1 << 14);
        m.* = @divFloor((1 << 32) + divisor - 1, divisor);
    }
    break :blk table;
};

/// Return `history / lmrDivisor(depth)` with a multiply in place of the divide. The sum of the
/// four histories stays below 2^18 in magnitude, so rounding the reciprocal up adds less than
/// 2^-14 to the quotient, less than one remainder unit of any divisor below 2^14. That
/// puts a negative quotient strictly below its exact value, so the shift floors it to one
/// less than the truncated quotient: add the sign bit back.
pub inline fn lmrHistory(history: i32, depth: i32) i32 {
    std.debug.assert(depth > 0 and @abs(history) < 1 << 18);
    const product = history * lmr_multipliers[@intCast(@min(depth, 16))];
    return @as(i32, @truncate(product >> 32)) + @intFromBool(history < 0);
}

test "lmrHistory equals the divide it replaces over every depth and history" {
    for (1..18) |d| {
        const depth: i32 = @intCast(d);
        const divisor = lmrDivisor(depth);
        var history: i32 = -(1 << 18) + 1;
        while (history < 1 << 18) : (history += 1) {
            if (lmrHistory(history, depth) != @divTrunc(history, divisor)) {
                std.debug.print("depth {d} history {d}\n", .{ depth, history });
                return error.TestUnexpectedResult;
            }
        }
    }
}
