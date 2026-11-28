//! Tests that do everything a test can do to a runner: pass, fail, skip,
//! leak, log an error, write to stderr, take a while, bring the process down
//! and never return. zest's own tests run this binary and check what zest
//! makes of it; nothing else should.

const std = @import("std");
const testing = std.testing;

test "passes" {
    try testing.expectEqual(4, 2 + 2);
}

test "fails" {
    try testing.expectEqual(5, 2 + 2);
}

test "skips" {
    return error.SkipZigTest;
}

test "leaks" {
    _ = try testing.allocator.alloc(u8, 16);
}

test "logs an error" {
    std.log.err("logged on purpose", .{});
}

test "writes to stderr and passes" {
    std.debug.print("a note from a passing test\n", .{});
}

test "takes 60 ms" {
    try std.Io.sleep(testing.io, .fromMilliseconds(60), .awake);
}

test "crashes" {
    std.debug.print("about to go down\n", .{});
    std.process.exit(3);
}

test "runs after the crash" {
    try testing.expect(true);
}

test "hangs" {
    while (true) try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
}

test "runs after the hang" {
    try testing.expect(true);
}
