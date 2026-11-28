const std = @import("std");
const testing = std.testing;

pub const words = @import("words.zig");

test "adds" {
    try testing.expectEqual(4, 2 + 2);
}

// Reads a file when it runs: the compiler never saw it, so the build names
// `data` to the stamp, and runs the tests there.
test "reads the greeting beside it" {
    var buffer: [64]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(testing.io, "greeting.txt", &buffer);
    try testing.expectEqualStrings("hello from a file\n", text);
}

test {
    _ = words;
}
