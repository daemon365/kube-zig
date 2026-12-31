//! Retry policies receive the number of *previous* failures and a monotonic
//! timestamp in nanoseconds. A queue serializes calls on its own policy.

const std = @import("std");

/// A doubling delay, capped before integer overflow.
pub const ItemExponentialFailureRateLimiter = struct {
    base_ns: u64 = 5 * std.time.ns_per_ms,
    max_ns: u64 = 1000 * std.time.ns_per_s,

    /// Return the delay for the next retry, in nanoseconds.
    pub fn when(self: ItemExponentialFailureRateLimiter, previous: u32, _: i96) u64 {
        if (self.base_ns == 0) return 0;
        if (previous >= 64) return self.max_ns;
        return @min(self.base_ns <<| @as(u6, @intCast(previous)), self.max_ns);
    }
};

/// Use a short delay for the first attempts and a longer delay afterwards.
pub const ItemFastSlowRateLimiter = struct {
    fast_ns: u64,
    slow_ns: u64,
    fast_attempts: u32,

    pub fn when(self: ItemFastSlowRateLimiter, previous: u32, _: i96) u64 {
        return if (previous < self.fast_attempts) self.fast_ns else self.slow_ns;
    }
};

/// Global token bucket. A call reserves one token, including future debt.
/// A new bucket starts full. Both qps and burst must be positive.
pub const BucketRateLimiter = struct {
    qps: u32 = 10,
    burst: u32 = 100,
    last: ?i96 = null,
    balance: i128 = 0,

    /// Use integer nanosecond credits to avoid cumulative rounding errors.
    pub fn when(self: *BucketRateLimiter, _: u32, now: i96) u64 {
        std.debug.assert(self.qps > 0 and self.burst > 0);
        const unit: i128 = std.time.ns_per_s;
        const cap = unit * self.burst;
        if (self.last) |last| {
            const elapsed = @max(@as(i128, now) - last, 0);
            self.balance = @min(cap, self.balance +| (@as(i128, elapsed) *| self.qps));
        } else {
            self.balance = cap;
        }
        self.last = now;
        self.balance -|= unit;
        if (self.balance >= 0) return 0;
        const debt: u128 = @abs(self.balance);
        return @intCast(@min(std.math.maxInt(u64), (debt + self.qps - 1) / self.qps));
    }
};

/// Reserve against both policies. Nest for more than two.
pub fn MaxOfRateLimiter(comptime A: type, comptime B: type) type {
    return struct {
        a: A,
        b: B,

        pub fn when(self: *@This(), previous: u32, now: i96) u64 {
            const first = self.a.when(previous, now);
            return @max(first, self.b.when(previous, now));
        }
    };
}

/// Cap the returned wait. The underlying policy still records the reservation.
pub fn WithMaxWaitRateLimiter(comptime Child: type) type {
    return struct {
        child: Child,
        max_ns: u64,

        pub fn when(self: *@This(), previous: u32, now: i96) u64 {
            return @min(self.max_ns, self.child.when(previous, now));
        }
    };
}

/// Client-go's default per-item exponential policy and global retry bucket.
pub const DefaultControllerRateLimiter = MaxOfRateLimiter(ItemExponentialFailureRateLimiter, BucketRateLimiter);

test "limiter saturation and fast/slow cutoff" {
    const exp: ItemExponentialFailureRateLimiter = .{ .base_ns = 3, .max_ns = 30 };
    try std.testing.expectEqual(3, exp.when(0, 0));
    try std.testing.expectEqual(24, exp.when(3, 0));
    try std.testing.expectEqual(30, exp.when(63, 0));
    try std.testing.expectEqual(30, exp.when(std.math.maxInt(u32), 0));
    const fast: ItemFastSlowRateLimiter = .{ .fast_ns = 5, .slow_ns = 500, .fast_attempts = 2 };
    try std.testing.expectEqual(5, fast.when(1, 0));
    try std.testing.expectEqual(500, fast.when(2, 0));
}

test "bucket reservations accumulate debt, refill and cap the burst" {
    var b: BucketRateLimiter = .{ .qps = 3, .burst = 1 };
    try std.testing.expectEqual(0, b.when(0, 0));
    try std.testing.expectEqual(333333334, b.when(0, 0));
    try std.testing.expectEqual(666666667, b.when(0, 0));
    try std.testing.expectEqual(500000000, b.when(0, 500000000));
    try std.testing.expectEqual(0, b.when(0, 9000000000));
    try std.testing.expectEqual(333333334, b.when(0, 9000000000));
}

test "composed limiter honors both bucket reservations and outer cap" {
    var l: WithMaxWaitRateLimiter(DefaultControllerRateLimiter) = .{
        .child = .{ .a = .{}, .b = .{ .burst = 1 } },
        .max_ns = 150000000,
    };
    try std.testing.expectEqual(5000000, l.when(0, 0));
    try std.testing.expectEqual(100000000, l.when(0, 0));
    try std.testing.expectEqual(150000000, l.when(0, 0));
}
