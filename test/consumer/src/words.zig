const std = @import("std");

pub fn count(text: []const u8) usize {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    var n: usize = 0;
    while (words.next()) |_| n += 1;
    return n;
}

test "counts words" {
    try std.testing.expectEqual(3, count("one two\tthree\n"));
    try std.testing.expectEqual(0, count("  "));
}
