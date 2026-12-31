//! Allocation-free Kubernetes resource quantity parsing. Amounts are signed
//! decimal coefficients times powers of ten, never floating point values.

const std = @import("std");
const Str = []const u8;
const t = std.testing;
const decimal = [_]Str{ "n", "u", "m", "", "k", "M", "G", "T", "P", "E" };
const binary = [_]Str{ "", "Ki", "Mi", "Gi", "Ti", "Pi", "Ei" };

const Suffix = struct {
    family: enum { decimal_si, binary_si, exponent },
    power: i64 = 0,
    multiplier: u64 = 1,

    fn parse(s: Str) !Suffix {
        for (decimal, 0..) |suffix, i| {
            if (std.mem.eql(u8, suffix, s)) return .{ .family = .decimal_si, .power = @as(i64, @intCast(i)) * 3 - 9 };
        }
        for (binary, 0..) |suffix, i| {
            if (std.mem.eql(u8, suffix, s)) return .{ .family = .binary_si, .multiplier = @as(u64, 1) << @intCast(i * 10) };
        }
        if (s.len < 2 or (s[0] != 'E' and s[0] != 'e')) return error.InvalidSuffix;
        const start: usize = if (s[1] == '-' or s[1] == '+') 2 else 1;
        if (start == s.len or std.mem.findNone(u8, s[start..], "0123456789") != null) return error.InvalidSuffix;
        const exponent = std.fmt.parseInt(i64, s[1..], 10) catch return error.InvalidSuffix;
        return .{ .family = .exponent, .power = std.math.clamp(exponent, -2147483648, 4294967294) };
    }
};

/// Normalized coefficient and base-ten exponent. Create with parse and avoid
/// changing fields directly. All copies are independent and require no deinit.
pub const Quantity = struct {
    coefficient: i128,
    power: i64,
    family: @FieldType(Suffix, "family"),

    pub fn parse(input: Str) !Quantity {
        if (input.len == 0) return error.InvalidQuantity;
        const negative = input[0] == '-';
        const start: usize = if (negative or input[0] == '+') 1 else 0;
        var end = start;
        var dot: ?usize = null;
        var seen_digit = false;
        while (end < input.len) : (end += 1) {
            if (std.ascii.isDigit(input[end])) {
                seen_digit = true;
            } else if (input[end] == '.' and dot == null) {
                dot = end;
            } else break;
        }
        if (!seen_digit) return error.InvalidQuantity;
        const suffix = try Suffix.parse(input[end..]);
        const is_binary = suffix.family == .binary_si;
        const precision: usize = if (is_binary) 70 else 29;
        var power = suffix.power - @as(i64, @intCast(if (dot) |d| end - d - 1 else 0));
        // Reserve enough leading digits for a carry from multiplication by 2^60.
        var digits: [96]u8 = undefined;
        var len: usize = 0;
        var sticky = false;
        for (input[start..end]) |c| {
            if (c == '.' or (c == '0' and len == 0)) continue;
            if (len < precision) {
                digits[len] = c - '0';
                len += 1;
            } else {
                power += 1;
                sticky = sticky or c != '0';
            }
        }
        if (len == 0) return .{ .coefficient = 0, .power = 0, .family = suffix.family };
        power = std.math.clamp(power, -2147483647, 2147483647);
        std.mem.reverse(u8, digits[0..len]);
        var carry: u64 = if (sticky) suffix.multiplier else 0;
        for (digits[0..len]) |*d| {
            const product = @as(u64, d.*) * suffix.multiplier + carry;
            d.* = @intCast(product % 10);
            carry = product / 10;
        }
        while (carry != 0) : (carry /= 10) {
            digits[len] = @intCast(carry % 10);
            len += 1;
        }

        const order = @as(i64, @intCast(len)) + power;
        var amount: i128 = 0;
        if (is_binary and order > 19) {
            amount = std.math.maxInt(i64);
            power = 0;
        } else {
            const drop: usize = if (power < -9) @intCast(-9 - power) else 0;
            var i = len;
            while (i > drop) {
                i -= 1;
                amount = amount * 10 + digits[i];
            }
            if (drop != 0) {
                for (digits[0..@min(len, drop)]) |d| {
                    if (d != 0) {
                        amount += 1;
                        break;
                    }
                }
                power = -9;
            }
            if (is_binary and order == 19) {
                var scaled = amount;
                var scale = power;
                while (scale < 0) : (scale += 1) scaled = @divTrunc(scaled + 9, 10);
                while (scale > 0) : (scale -= 1) scaled *= 10;
                if (scaled > std.math.maxInt(i64)) {
                    amount = std.math.maxInt(i64);
                    power = 0;
                }
            }
        }
        while (@rem(amount, 10) == 0) {
            amount = @divExact(amount, 10);
            power += 1;
        }
        return .{ .coefficient = if (negative) -amount else amount, .power = power, .family = suffix.family };
    }

    /// Return integer multiples of 10^scale, rounding away from zero.
    /// Conversion reports overflow instead of silently wrapping a signed i64.
    pub fn scaledValue(self: Quantity, scale: i32) error{Overflow}!i64 {
        if (self.coefficient == 0) return 0;
        var power = self.power - scale;
        var result = self.coefficient;
        while (power > 0) : (power -= 1) {
            result = try std.math.mul(i128, result, 10);
        }
        while (power < 0 and @abs(result) > 1) : (power += 1) {
            result = @divTrunc(result + @as(i128, if (result > 0) 9 else -9), 10);
        }
        return std.math.cast(i64, result) orelse error.Overflow;
    }

    pub fn value(self: Quantity) !i64 {
        return self.scaledValue(0);
    }

    pub fn milliValue(self: Quantity) !i64 {
        return self.scaledValue(-3);
    }

    pub fn eql(self: Quantity, other: Quantity) bool {
        return self.coefficient == other.coefficient and self.power == other.power;
    }

    /// Canonical integer mantissa with an exact binary or decimal suffix.
    pub fn format(self: Quantity, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.coefficient == 0) return writer.writeByte('0');
        if (self.family == .binary_si and self.power >= 0) {
            var amount = self.value() catch unreachable;
            if (@abs(amount) >= 1024) {
                var i: usize = 0;
                while (@rem(amount, 1024) == 0 and i + 1 < binary.len) : (i += 1) amount = @divExact(amount, 1024);
                return writer.print("{d}{s}", .{ amount, binary[i] });
            }
        }
        var n = self.coefficient;
        var exp = self.power;
        while (@rem(exp, 3) != 0) : (exp -= 1) n *= 10;
        if (exp == 0) return writer.print("{d}", .{n});
        if (self.family == .exponent or exp > 18) return writer.print("{d}e{d}", .{ n, exp });
        return writer.print("{d}{s}", .{ n, decimal[@intCast(@divExact(exp + 9, 3))] });
    }
};

test "quantities normalize exact SI, binary, exponent, nano and large values" {
    const cases = [_][2]Str{
        .{ "0", "0" },                                                           .{ "-0.00", "0" },         .{ ".25", "250m" },                                  .{ "1.5Gi", "1536Mi" },
        .{ "+1.5", "1500m" },                                                    .{ "1.2345", "1234500u" }, .{ "1000m", "1" },                                   .{ "1e+6", "1e6" },
        .{ "1e-1000", "1e-9" },                                                  .{ "0.9n", "1n" },         .{ "-0.01n", "-1n" },                                .{ "8Ei", "9223372036854775807" },
        .{ "-8Ei", "-9223372036854775807" },                                     .{ "1000E", "1e21" },      .{ "18446744073709551616", "18446744073709551616" }, .{ "1.1Ki", "1126400m" },
        .{ "123456789012345678901234567891", "123456789012345678901234567900" },
    };
    for (cases) |pair| {
        const q = try Quantity.parse(pair[0]);
        var buf: [96]u8 = undefined;
        const canonical = try std.mem.print(&buf, "{f}", .{q});
        try t.expectEqualStrings(pair[1], canonical);
        try t.expect(q.eql(try Quantity.parse(canonical)));
    }
}

test "quantity checked integer scaling, equivalence and invalid input" {
    const half = try Quantity.parse("500m");
    try t.expect(half.eql(try Quantity.parse(".5")));
    try t.expectEqual(1, try half.value());
    try t.expectEqual(500, try half.milliValue());
    try t.expectEqual(-1, try (try Quantity.parse("-1n")).value());
    try t.expectEqual(1073741824, try (try Quantity.parse("1Gi")).value());
    try t.expectError(error.Overflow, (try Quantity.parse("1e50000")).value());
    for ([_]Str{ "", ".", "+", "1..2", "1K", "1e", "1e+", "1e1_0", "1MiB", " 1", "1 2" }) |s| {
        if (Quantity.parse(s)) |_| return error.InvalidAccepted else |_| {}
    }
}
