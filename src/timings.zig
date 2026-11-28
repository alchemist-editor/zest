//! The timings file: how long each test took the last time it ran.
//!
//! JSON, `{"tests":[{"name":"…","milliseconds":1.5}]}`. Other fields are
//! ignored on reading, so a fuller results file works as timings too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const plan = @import("plan.zig");

pub const Entry = struct {
    name: []const u8,
    milliseconds: ?f64 = null,
};

const Document = struct {
    tests: []const Entry = &.{},
};

pub fn parse(arena: Allocator, text: []const u8) !plan.Timings {
    const document = try std.json.parseFromSliceLeaky(Document, arena, text, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
    });
    var timings: plan.Timings = .empty;
    try timings.ensureTotalCapacity(arena, @intCast(document.tests.len));
    for (document.tests) |entry| {
        const ms = entry.milliseconds orelse continue;
        if (!std.math.isFinite(ms) or ms < 0) continue;
        timings.putAssumeCapacity(entry.name, ms);
    }
    return timings;
}

/// The file to write after a run: this run's time for every test that ran,
/// and the old time for one that did not, so a filtered run does not forget
/// the rest. A test the binary no longer has is dropped. Tests are in the
/// binary's order, one a line, so the file diffs well.
pub fn render(
    arena: Allocator,
    names: []const []const u8,
    /// By test index; null where the test did not run to an answer.
    measured: []const ?f64,
    old: ?*const plan.Timings,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write(w, names, measured, old) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(w: *std.Io.Writer, names: []const []const u8, measured: []const ?f64, old: ?*const plan.Timings) !void {
    try w.writeAll("{\"tests\":[");
    var first = true;
    for (names, measured) |name, now| {
        const ms = now orelse (if (old) |o| o.get(name) else null) orelse continue;
        try w.writeAll(if (first) "\n" else ",\n");
        first = false;
        try w.writeAll("{\"name\":");
        try std.json.Stringify.value(name, .{}, w);
        try w.print(",\"milliseconds\":{d}}}", .{@round(ms * 1000) / 1000});
    }
    try w.writeAll("\n]}\n");
}

const testing = std.testing;

test "parse reads names and milliseconds and ignores the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const timings = try parse(arena.allocator(),
        \\{"version":1,"tests":[
        \\  {"name":"a.test.one","status":"pass","milliseconds":12.5},
        \\  {"name":"a.test.two","milliseconds":0},
        \\  {"name":"a.test.no time"},
        \\  {"name":"a.test.negative","milliseconds":-4}
        \\]}
    );
    try testing.expectEqual(2, timings.count());
    try testing.expectEqual(12.5, timings.get("a.test.one").?);
    try testing.expectEqual(0, timings.get("a.test.two").?);
}

test "parse fails on something that is not a timings file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(std.meta.isError(parse(arena.allocator(), "not json")));
    try testing.expect(std.meta.isError(parse(arena.allocator(), "{\"tests\":3}")));
}

test "render keeps old times for tests that did not run and drops removed tests" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var old: plan.Timings = .empty;
    try old.put(a, "kept", 7.25);
    try old.put(a, "rerun", 100);
    try old.put(a, "removed from the binary", 3);

    const names: []const []const u8 = &.{ "rerun", "kept", "new \"quoted\"", "never timed" };
    const text = try render(a, names, &.{ 1.23456, null, 0.5, null }, &old);
    try testing.expectEqualStrings(
        \\{"tests":[
        \\{"name":"rerun","milliseconds":1.235},
        \\{"name":"kept","milliseconds":7.25},
        \\{"name":"new \"quoted\"","milliseconds":0.5}
        \\]}
        \\
    , text);

    const again = try parse(a, text);
    try testing.expectEqual(3, again.count());
    try testing.expectEqual(1.235, again.get("rerun").?);
}

test "render with nothing to write is still a timings file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try render(a, &.{"a"}, &.{null}, null);
    try testing.expectEqualStrings("{\"tests\":[\n]}\n", text);
    try testing.expectEqual(0, (try parse(a, text)).count());
}
