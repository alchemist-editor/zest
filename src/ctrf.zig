//! CTRF, the Common Test Report Format (https://ctrf.io): a JSON results
//! file that test reporters and dashboards read whatever the language. One
//! suite, named for the binary, as in the JUnit file; spec version 0.3.0.

const std = @import("std");
const Io = std.Io;
const junit = @import("junit.zig");
const report = @import("report.zig");
const run = @import("run.zig");

pub const spec_version = "0.3.0";

pub fn write(w: *Io.Writer, document: report.Document) Io.Writer.Error!void {
    const counts: report.Counts = .of(document.chosen, document.results);
    const suite = std.fs.path.stem(std.fs.path.basename(document.binary));
    const wall = milliseconds(document.wall_nanoseconds);

    try w.writeAll("{\"reportFormat\":\"CTRF\",\"specVersion\":\"" ++ spec_version ++ "\",\"generatedBy\":\"zest\",\"results\":{\n");
    try w.writeAll("\"tool\":{\"name\":\"zest\",\"version\":");
    try writeString(w, document.zest_version);
    try w.writeAll(",\"extra\":{\"zigVersion\":");
    try writeString(w, document.zig_version);
    try w.writeAll("}},\n");
    try w.print("\"summary\":{{\"tests\":{d},\"passed\":{d},\"failed\":{d},\"skipped\":{d},\"pending\":0,\"other\":{d},\"suites\":1,\"start\":{d},\"stop\":{d},\"duration\":{d}}},\n", .{
        document.chosen.len,
        counts.passed,
        counts.failed,
        counts.skipped,
        // Tests with no verdict: the binary went down, was stopped, or
        // never got to them. rawStatus says which.
        counts.crashed + counts.timed_out + counts.not_run,
        document.started_milliseconds,
        document.started_milliseconds + @as(i64, @intCast(wall)),
        wall,
    });
    try w.writeAll("\"tests\":[");

    for (document.chosen, 0..) |index, position| {
        const result = &document.results[index];
        const full_name = document.names[index];
        const name = junit.split(full_name, "");
        try w.writeAll(if (position == 0) "\n" else ",\n");
        try w.writeAll("{\"name\":");
        try writeString(w, name.case);
        // The name Zig gave the test is what is unique in a binary, and
        // what `--test-filter` and a timings file take.
        try w.writeAll(",\"testId\":");
        try writeString(w, full_name);
        try w.print(",\"status\":\"{s}\",\"rawStatus\":\"{t}\",\"duration\":{d},\"suite\":[", .{
            status(result.status), result.status, milliseconds(result.nanoseconds),
        });
        try writeString(w, suite);
        if (name.class.len > 0) {
            try w.writeAll(",");
            try writeString(w, name.class);
        }
        try w.writeAll("]");

        switch (result.status) {
            .pass, .skip => if (result.output.len > 0) {
                // What a test that did not fail wrote, kept because the run
                // asked for it.
                try w.writeAll(",\"stderr\":");
                try writeLines(w, result.output);
            },
            .fail, .crash, .timeout, .not_run => {
                try w.writeAll(",\"message\":");
                try writeString(w, junit.message(result));
                if (result.output.len > 0) {
                    try w.writeAll(",\"trace\":");
                    try writeString(w, result.output);
                }
            },
        }
        if (document.shard_count > 1) try w.print(",\"threadId\":\"shard {d}\"", .{result.shard + 1});
        if (result.leaks > 0 or result.log_errors > 0) {
            try w.print(",\"extra\":{{\"leaks\":{d},\"logErrors\":{d}}}", .{ result.leaks, result.log_errors });
        }
        try w.writeAll("}");
    }
    try w.writeAll("\n],\n\"extra\":{\"binary\":");
    try writeString(w, document.binary);
    try w.print(",\"shards\":{d}}}\n}}}}\n", .{document.shard_count});
}

fn status(s: run.Status) []const u8 {
    return switch (s) {
        .pass => "passed",
        .fail => "failed",
        .skip => "skipped",
        .crash, .timeout, .not_run => "other",
    };
}

/// Whole milliseconds, rounded: CTRF times are integers.
fn milliseconds(nanoseconds: u64) u64 {
    return (nanoseconds + std.time.ns_per_ms / 2) / std.time.ns_per_ms;
}

/// Output as CTRF's one string per line, with no empty last line for the
/// line end that closes the text.
fn writeLines(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try w.writeAll("[");
    const body = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    var lines = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try w.writeAll(",");
        first = false;
        try writeString(w, std.mem.trimEnd(u8, line, "\r"));
    }
    try w.writeAll("]");
}

/// Writes `text` as a JSON string. A test can write anything to stderr, and
/// JSON is UTF-8: bytes that are not become U+FFFD, so that one test's
/// output cannot make the whole file unreadable. Control characters, an
/// escape sequence's ESC among them, are kept as `\u` escapes.
fn writeString(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try w.writeAll("\"");
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const valid = len != 0 and i + len <= text.len and
            if (std.unicode.utf8Decode(text[i..][0..len])) |_| true else |_| false;
        const bytes = text[i..][0..if (valid) len else 1];
        i += bytes.len;

        if (!valid) {
            try w.writeAll(&std.unicode.replacement_character_utf8);
            continue;
        }
        switch (bytes[0]) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 0x0B, 0x0C, 0x0E...0x1F => |c| try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeAll(bytes),
        }
    }
    try w.writeAll("\"");
}

const testing = std.testing;

fn expectString(expected: []const u8, text: []const u8) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeString(&out.writer, text);
    try testing.expectEqualStrings(expected, out.written());
}

test "a string is escaped for JSON and what is not UTF-8 becomes U+FFFD" {
    try expectString("\"a \\\"b\\\" \\\\ c\\n\\td\\r\"", "a \"b\" \\ c\n\td\r");
    try expectString("\"\\u001b[31mred\\u001b[0m \\u0000\"", "\x1b[31mred\x1b[0m \x00");
    try expectString("\"a\u{FFFD}b caf\u{FFFD}\"", "a\x80b caf\xc3");
    // A surrogate half, encoded as if it were text.
    try expectString("\"\u{FFFD}\u{FFFD}\u{FFFD}\"", "\xed\xa0\x80");
    try expectString("\"café 測試 🧪\"", "café 測試 🧪");
}

test "output is one string per line" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeLines(&out.writer, "one\r\ntwo\n\nfour\n");
    try writeLines(&out.writer, "only");
    try testing.expectEqualStrings("[\"one\",\"two\",\"\",\"four\"][\"only\"]", out.written());
}

test "the CTRF file has every test, its suite and why one did not pass" {
    const names: []const []const u8 = &.{
        "a.test.fast",      "a.test.broken", "a.test.left out", "a.test.skipped",
        "b.decltest.leaks", "b.test.down",   "b.test.stuck",    "b.test.chatty",
        "bare",
    };
    const results: []const run.Result = &.{
        .{ .status = .pass, .nanoseconds = 1_500_000 },
        .{ .status = .fail, .nanoseconds = 250_000, .shard = 1, .output = "\nexpected 1, found 2\n    try expect(a < b);" },
        .{},
        .{ .status = .skip, .nanoseconds = 10_000 },
        .{ .status = .fail, .leaks = 2, .shard = 1 },
        .{ .status = .crash, .nanoseconds = 3_000_000, .output = "about to go down\nthe test binary exited with code 3" },
        .{ .status = .timeout, .nanoseconds = 2_000_000_000, .shard = 1 },
        .{ .status = .pass, .output = "a \"note\"\n" },
        .{ .status = .not_run },
    };

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, .{
        .zest_version = "0.1.0",
        .zig_version = "0.17.0",
        .binary = "zig-out/bin/my-tests.exe",
        .names = names,
        .chosen = &.{ 0, 1, 3, 4, 5, 6, 7, 8 },
        .results = results,
        .shard_count = 2,
        .wall_nanoseconds = 2_345_678_900,
        .started_milliseconds = 1_764_460_800_000,
    });
    try testing.expectEqualStrings(
        \\{"reportFormat":"CTRF","specVersion":"0.3.0","generatedBy":"zest","results":{
        \\"tool":{"name":"zest","version":"0.1.0","extra":{"zigVersion":"0.17.0"}},
        \\"summary":{"tests":8,"passed":2,"failed":2,"skipped":1,"pending":0,"other":3,"suites":1,"start":1764460800000,"stop":1764460802346,"duration":2346},
        \\"tests":[
        \\{"name":"fast","testId":"a.test.fast","status":"passed","rawStatus":"pass","duration":2,"suite":["my-tests","a"],"threadId":"shard 1"},
        \\{"name":"broken","testId":"a.test.broken","status":"failed","rawStatus":"fail","duration":0,"suite":["my-tests","a"],"message":"expected 1, found 2","trace":"\nexpected 1, found 2\n    try expect(a < b);","threadId":"shard 2"},
        \\{"name":"skipped","testId":"a.test.skipped","status":"skipped","rawStatus":"skip","duration":0,"suite":["my-tests","a"],"threadId":"shard 1"},
        \\{"name":"leaks","testId":"b.decltest.leaks","status":"failed","rawStatus":"fail","duration":0,"suite":["my-tests","b"],"message":"leaked memory","threadId":"shard 2","extra":{"leaks":2,"logErrors":0}},
        \\{"name":"down","testId":"b.test.down","status":"other","rawStatus":"crash","duration":3,"suite":["my-tests","b"],"message":"the test binary exited with code 3","trace":"about to go down\nthe test binary exited with code 3","threadId":"shard 1"},
        \\{"name":"stuck","testId":"b.test.stuck","status":"other","rawStatus":"timeout","duration":2000,"suite":["my-tests","b"],"message":"ran past the timeout","threadId":"shard 2"},
        \\{"name":"chatty","testId":"b.test.chatty","status":"passed","rawStatus":"pass","duration":0,"suite":["my-tests","b"],"stderr":["a \"note\""],"threadId":"shard 1"},
        \\{"name":"bare","testId":"bare","status":"other","rawStatus":"not_run","duration":0,"suite":["my-tests"],"message":"not run","threadId":"shard 1"}
        \\],
        \\"extra":{"binary":"zig-out/bin/my-tests.exe","shards":2}
        \\}}
        \\
    , out.written());
}
