//! What a run prints and writes: the line for each test, the summary, and
//! the JSON results file. Everything goes to a writer, so it is tested as
//! text.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const run = @import("run.zig");

pub const Counts = struct {
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    crashed: usize = 0,
    timed_out: usize = 0,
    not_run: usize = 0,

    pub fn of(chosen: []const u32, results: []const run.Result) Counts {
        var counts: Counts = .{};
        for (chosen) |index| switch (results[index].status) {
            .pass => counts.passed += 1,
            .fail => counts.failed += 1,
            .skip => counts.skipped += 1,
            .crash => counts.crashed += 1,
            .timeout => counts.timed_out += 1,
            .not_run => counts.not_run += 1,
        };
        return counts;
    }

    pub fn ok(counts: Counts) bool {
        return counts.failed + counts.crashed + counts.timed_out + counts.not_run == 0;
    }
};

/// One test's line, and under it what it wrote when that was kept.
pub fn writeResult(w: *Io.Writer, name: []const u8, result: *const run.Result, shard_count: usize) Io.Writer.Error!void {
    try w.print("{s:<7} ", .{result.status.label()});
    if (shard_count > 1) try w.print("[{d}] ", .{result.shard + 1});
    try w.print("{d:>9.1} ms  {s}", .{ result.milliseconds(), name });
    if (result.leaks > 0) try w.print("  (leaked {d})", .{result.leaks});
    if (result.log_errors > 0) try w.print("  (logged {d} {s})", .{ result.log_errors, if (result.log_errors == 1) "error" else "errors" });
    try w.writeAll("\n");
    if (result.output.len > 0) try w.print("{s}\n", .{result.output});
}

pub const Summary = struct {
    names: []const []const u8,
    /// The tests of this run, in the binary's order.
    chosen: []const u32,
    /// By test index.
    results: []const run.Result,
    shard_count: usize,
    wall_nanoseconds: u64,
    /// How many of the slowest tests to list.
    slowest: usize,
};

pub fn writeSummary(arena: Allocator, w: *Io.Writer, summary: Summary) (Allocator.Error || Io.Writer.Error)!void {
    const results = summary.results;
    const counts: Counts = .of(summary.chosen, results);

    if (!counts.ok()) {
        try w.writeAll("\nFailed:\n");
        for (summary.chosen) |index| {
            if (!results[index].status.failed()) continue;
            try w.print("  {s:<7}  {s}\n", .{ results[index].status.label(), summary.names[index] });
        }
    }

    if (summary.slowest > 0 and summary.chosen.len > 1) {
        const order = try arena.dupe(u32, summary.chosen);
        std.mem.sort(u32, order, results, slowerThan);
        try w.writeAll("\nSlowest:\n");
        for (order[0..@min(order.len, summary.slowest)]) |index| {
            if (results[index].status == .not_run) continue;
            try w.print("  {d:>9.1} ms  {s}\n", .{ results[index].milliseconds(), summary.names[index] });
        }
    }

    try w.writeAll("\n");
    try w.print("{d} passed", .{counts.passed});
    if (counts.failed > 0) try w.print(", {d} failed", .{counts.failed});
    if (counts.crashed > 0) try w.print(", {d} crashed", .{counts.crashed});
    if (counts.timed_out > 0) try w.print(", {d} timed out", .{counts.timed_out});
    if (counts.not_run > 0) try w.print(", {d} not run", .{counts.not_run});
    if (counts.skipped > 0) try w.print(", {d} skipped", .{counts.skipped});
    try w.print(" in {d:.1} s", .{seconds(summary.wall_nanoseconds)});

    if (summary.shard_count > 1) {
        const busy = try arena.alloc(u64, summary.shard_count);
        @memset(busy, 0);
        for (summary.chosen) |index| busy[results[index].shard] += results[index].nanoseconds;
        try w.print(" ({d} shards; in tests", .{summary.shard_count});
        for (busy, 0..) |nanoseconds, shard| try w.print("{s} {d:.1} s", .{ if (shard == 0) "" else ",", seconds(nanoseconds) });
        try w.writeAll(")");
    }
    try w.writeAll("\n");
}

fn slowerThan(results: []const run.Result, a: u32, b: u32) bool {
    if (results[a].nanoseconds != results[b].nanoseconds) return results[a].nanoseconds > results[b].nanoseconds;
    return a < b;
}

fn seconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_s;
}

pub const Document = struct {
    zest_version: []const u8,
    zig_version: []const u8,
    binary: []const u8,
    names: []const []const u8,
    chosen: []const u32,
    results: []const run.Result,
    shard_count: usize,
    wall_nanoseconds: u64,
    /// When the run started, in milliseconds since the Unix epoch.
    started_milliseconds: i64 = 0,
};

/// The results file. `tests` has the shape of a timings file, so a results
/// file can be given to `--timings`.
pub fn writeJson(w: *Io.Writer, document: Document) Io.Writer.Error!void {
    const counts: Counts = .of(document.chosen, document.results);
    try w.writeAll("{\"zest\":");
    try std.json.Stringify.value(document.zest_version, .{}, w);
    try w.writeAll(",\"zig_version\":");
    try std.json.Stringify.value(document.zig_version, .{}, w);
    try w.writeAll(",\"binary\":");
    try std.json.Stringify.value(document.binary, .{}, w);
    try w.print(",\"shards\":{d},\"seconds\":{d}", .{
        document.shard_count,
        @round(seconds(document.wall_nanoseconds) * 1000) / 1000,
    });
    try w.print(",\"counts\":{{\"passed\":{d},\"failed\":{d},\"skipped\":{d},\"crashed\":{d},\"timed_out\":{d},\"not_run\":{d}}}", .{
        counts.passed, counts.failed, counts.skipped, counts.crashed, counts.timed_out, counts.not_run,
    });
    try w.writeAll(",\"tests\":[");
    for (document.chosen, 0..) |index, position| {
        const result = &document.results[index];
        try w.writeAll(if (position == 0) "\n" else ",\n");
        try w.writeAll("{\"name\":");
        try std.json.Stringify.value(document.names[index], .{}, w);
        try w.print(",\"status\":\"{t}\",\"milliseconds\":{d},\"shard\":{d},\"leaks\":{d},\"log_errors\":{d}", .{
            result.status,
            @round(result.milliseconds() * 1000) / 1000,
            result.shard + 1,
            result.leaks,
            result.log_errors,
        });
        if (result.output.len > 0) {
            try w.writeAll(",\"output\":");
            try std.json.Stringify.value(result.output, .{}, w);
        }
        try w.writeAll("}");
    }
    try w.writeAll("\n]}\n");
}

const testing = std.testing;

const sample_names: []const []const u8 = &.{ "a.test.fast", "a.test.broken", "a.test.slow", "a.test.left out", "a.test.skipped" };
const sample_results: []const run.Result = &.{
    .{ .status = .pass, .nanoseconds = 1_500_000, .shard = 0 },
    .{ .status = .fail, .nanoseconds = 250_000, .shard = 1, .leaks = 2, .output = "expected 1, found 2" },
    .{ .status = .pass, .nanoseconds = 2_000_000_000, .shard = 1 },
    .{},
    .{ .status = .skip, .nanoseconds = 10_000, .shard = 0 },
};

test "a result line names the shard only when there are several" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeResult(&out.writer, sample_names[0], &sample_results[0], 1);
    try writeResult(&out.writer, sample_names[1], &sample_results[1], 2);
    try writeResult(&out.writer, "a.test.logs", &.{ .status = .fail, .log_errors = 1, .nanoseconds = 0 }, 1);
    try testing.expectEqualStrings(
        \\PASS          1.5 ms  a.test.fast
        \\FAIL    [2]       0.3 ms  a.test.broken  (leaked 2)
        \\expected 1, found 2
        \\FAIL          0.0 ms  a.test.logs  (logged 1 error)
        \\
    , out.written());
}

test "the summary lists failures, the slowest tests and the counts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeSummary(arena.allocator(), &out.writer, .{
        .names = sample_names,
        .chosen = &.{ 0, 1, 2, 4 },
        .results = sample_results,
        .shard_count = 2,
        .wall_nanoseconds = 2_100_000_000,
        .slowest = 2,
    });
    try testing.expectEqualStrings(
        \\
        \\Failed:
        \\  FAIL     a.test.broken
        \\
        \\Slowest:
        \\     2000.0 ms  a.test.slow
        \\        1.5 ms  a.test.fast
        \\
        \\2 passed, 1 failed, 1 skipped in 2.1 s (2 shards; in tests 0.0 s, 2.0 s)
        \\
    , out.written());
}

test "a clean single-shard run is one line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeSummary(arena.allocator(), &out.writer, .{
        .names = sample_names,
        .chosen = &.{ 0, 2 },
        .results = sample_results,
        .shard_count = 1,
        .wall_nanoseconds = 2_040_000_000,
        .slowest = 0,
    });
    try testing.expectEqualStrings("\n2 passed in 2.0 s\n", out.written());
}

test "counts tell a clean run from one with a test that did not run" {
    try testing.expect(Counts.of(&.{ 0, 2, 4 }, sample_results).ok());
    try testing.expect(!Counts.of(&.{ 0, 3 }, sample_results).ok());
    try testing.expect(!Counts.of(&.{1}, sample_results).ok());
    try testing.expectEqual(Counts{ .passed = 2, .failed = 1, .skipped = 1, .not_run = 1 }, Counts.of(&.{ 0, 1, 2, 3, 4 }, sample_results));
}

test "the results file is JSON a timings reader accepts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJson(&out.writer, .{
        .zest_version = "0.1.0",
        .zig_version = "0.17.0",
        .binary = "zig-out/bin/test",
        .names = sample_names,
        .chosen = &.{ 0, 1 },
        .results = sample_results,
        .shard_count = 2,
        .wall_nanoseconds = 1_234_567_890,
    });
    try testing.expectEqualStrings(
        \\{"zest":"0.1.0","zig_version":"0.17.0","binary":"zig-out/bin/test","shards":2,"seconds":1.235,"counts":{"passed":1,"failed":1,"skipped":0,"crashed":0,"timed_out":0,"not_run":0},"tests":[
        \\{"name":"a.test.fast","status":"pass","milliseconds":1.5,"shard":1,"leaks":0,"log_errors":0},
        \\{"name":"a.test.broken","status":"fail","milliseconds":0.25,"shard":2,"leaks":2,"log_errors":0,"output":"expected 1, found 2"}
        \\]}
        \\
    , out.written());

    const timings = try @import("timings.zig").parse(arena.allocator(), out.written());
    try testing.expectEqual(2, timings.count());
    try testing.expectEqual(0.25, timings.get("a.test.broken").?);
}
