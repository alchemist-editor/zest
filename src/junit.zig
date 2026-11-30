//! JUnit XML: the results file most CI systems and dashboards read. One
//! suite, named for the binary; every test is a case in it.

const std = @import("std");
const Io = std.Io;
const report = @import("report.zig");
const run = @import("run.zig");

/// The most of a failure's first line put in a `message` attribute.
const message_limit = 200;

pub fn write(w: *Io.Writer, document: report.Document) Io.Writer.Error!void {
    const counts: report.Counts = .of(document.chosen, document.results);
    const suite = std.fs.path.stem(std.fs.path.basename(document.binary));

    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    inline for (.{ "testsuites", "testsuite" }) |element| {
        try w.writeAll("<" ++ element ++ " name=\"");
        try writeEscaped(w, suite, .attribute);
        try w.print("\" tests=\"{d}\" failures=\"{d}\" errors=\"{d}\" skipped=\"{d}\" time=\"{d:.3}\">\n", .{
            document.chosen.len,
            counts.failed,
            // Tests with no verdict: the binary went down, was stopped, or
            // never got to them.
            counts.crashed + counts.timed_out + counts.not_run,
            counts.skipped,
            seconds(document.wall_nanoseconds),
        });
    }

    for (document.chosen) |index| {
        const result = &document.results[index];
        const name = split(document.names[index], suite);
        try w.writeAll("<testcase classname=\"");
        try writeEscaped(w, name.class, .attribute);
        try w.writeAll("\" name=\"");
        try writeEscaped(w, name.case, .attribute);
        try w.print("\" time=\"{d:.6}\"", .{seconds(result.nanoseconds)});

        const element: ?[]const u8 = switch (result.status) {
            .pass => null,
            .skip => {
                try w.writeAll("><skipped/></testcase>\n");
                continue;
            },
            .fail => "failure",
            .crash, .timeout, .not_run => "error",
        };
        if (element == null and result.output.len == 0) {
            try w.writeAll("/>\n");
            continue;
        }
        try w.writeAll(">\n");
        if (element) |tag| {
            try w.print("<{s} type=\"{t}\" message=\"", .{ tag, result.status });
            try writeEscaped(w, message(result), .attribute);
            try w.writeAll("\">");
            try writeEscaped(w, result.output, .text);
            try w.print("</{s}>\n", .{tag});
        } else {
            // What a passing test wrote, kept because the run asked for it.
            try w.writeAll("<system-err>");
            try writeEscaped(w, result.output, .text);
            try w.writeAll("</system-err>\n");
        }
        try w.writeAll("</testcase>\n");
    }
    try w.writeAll("</testsuite>\n</testsuites>\n");
}

/// One line on why a test has no pass: the leak or logged-error count for a
/// test that returned no error, else a line of what it wrote. A failed
/// expectation says what it expected first; a binary that went down has how
/// it ended last. The CTRF file gives the same line.
pub fn message(result: *const run.Result) []const u8 {
    const line = switch (result.status) {
        .fail => firstLine(result.output),
        else => lastLine(result.output),
    };
    if (result.status == .fail and line.len == 0) {
        if (result.leaks > 0) return "leaked memory";
        if (result.log_errors > 0) return "logged an error";
    }
    if (line.len == 0) return switch (result.status) {
        .fail => "failed",
        .crash => "the test binary exited",
        .timeout => "ran past the timeout",
        .not_run => "not run",
        .pass, .skip => unreachable,
    };
    return cut(line, message_limit);
}

fn firstLine(text: []const u8) []const u8 {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

fn lastLine(text: []const u8) []const u8 {
    var last: []const u8 = "";
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len > 0) last = trimmed;
    }
    return last;
}

/// At most `limit` bytes of `text`, ending between two characters.
fn cut(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

pub const Name = struct { class: []const u8, case: []const u8 };

/// Zig names a test `<where it is declared>.test.<its name>`, and a test of
/// a declaration `<where>.decltest.<the declaration>`. The first marker is
/// the one Zig wrote: what is before it is made of identifiers. A test with
/// no name is `<where>.test_<n>`, split at its last dot, and a name with no
/// dot at all goes under `fallback`.
pub fn split(name: []const u8, fallback: []const u8) Name {
    var at: ?usize = null;
    var marker_len: usize = 0;
    for ([_][]const u8{ ".test.", ".decltest." }) |marker| {
        const found = std.mem.find(u8, name, marker) orelse continue;
        if (at == null or found < at.?) {
            at = found;
            marker_len = marker.len;
        }
    }
    const position = at orelse {
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return .{ .class = fallback, .case = name };
        if (dot == 0 or dot + 1 == name.len) return .{ .class = fallback, .case = name };
        return .{ .class = name[0..dot], .case = name[dot + 1 ..] };
    };
    if (position + marker_len == name.len) return .{ .class = fallback, .case = name };
    return .{ .class = name[0..position], .case = name[position + marker_len ..] };
}

fn seconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_s;
}

const Where = enum { attribute, text };

/// The characters XML 1.0 allows in a document.
fn allowed(codepoint: u21) bool {
    return switch (codepoint) {
        '\t', '\n', '\r', 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF => true,
        else => false,
    };
}

/// Writes `text` as XML character data or an attribute's value. A test can
/// write anything to stderr: bytes that are not UTF-8, and characters XML
/// 1.0 has no way to hold (an escape sequence's ESC, a NUL), become U+FFFD,
/// so that one test's output cannot make the whole file unreadable.
fn writeEscaped(w: *Io.Writer, text: []const u8, where: Where) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const codepoint: ?u21 = if (len == 0 or i + len > text.len)
            null
        else
            std.unicode.utf8Decode(text[i..][0..len]) catch null;
        const bytes = text[i..][0..if (codepoint == null) 1 else len];
        i += bytes.len;

        switch (codepoint orelse 0) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll(if (where == .attribute) "&quot;" else "\""),
            // A parser turns a literal one in an attribute into a space, and
            // a carriage return anywhere into a line feed.
            '\n' => try w.writeAll(if (where == .attribute) "&#10;" else "\n"),
            '\t' => try w.writeAll(if (where == .attribute) "&#9;" else "\t"),
            '\r' => try w.writeAll("&#13;"),
            else => |c| try w.writeAll(if (allowed(c)) bytes else &std.unicode.replacement_character_utf8),
        }
    }
}

const testing = std.testing;

fn expectEscaped(expected: []const u8, text: []const u8, where: Where) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeEscaped(&out.writer, text, where);
    try testing.expectEqualStrings(expected, out.written());
}

test "markup, quotes and line ends are escaped where they would be read as XML" {
    try expectEscaped("a &lt; b &amp;&amp; c &gt; \"d\"\n\te", "a < b && c > \"d\"\n\te", .text);
    try expectEscaped("a &lt; b &amp;&amp; c &gt; &quot;d&quot;&#10;&#9;e", "a < b && c > \"d\"\n\te", .attribute);
    try expectEscaped("one&#13;\ntwo", "one\r\ntwo", .text);
    try expectEscaped("x = 1; 'y'", "x = 1; 'y'", .attribute);
}

test "what XML cannot hold becomes U+FFFD and the rest is kept" {
    // A colour escape, a NUL, a lone continuation byte, a cut-off sequence.
    try expectEscaped("\u{FFFD}[31mred\u{FFFD}[0m", "\x1b[31mred\x1b[0m", .text);
    try expectEscaped("a\u{FFFD}b", "a\x00b", .text);
    try expectEscaped("a\u{FFFD}b", "a\x80b", .attribute);
    try expectEscaped("caf\u{FFFD}", "caf\xc3", .text);
    // A surrogate half and a noncharacter, encoded as if they were text.
    try expectEscaped("\u{FFFD}\u{FFFD}\u{FFFD}", "\xed\xa0\x80", .text);
    try expectEscaped("\u{FFFD}", "\xef\xbf\xbe", .text);
    try expectEscaped("café 測試 🧪", "café 測試 🧪", .attribute);
}

test "a test name splits at the marker Zig wrote" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "parser.test.empty input", "parser", "empty input" },
        .{ "a.b.c.test.reads a.test.zig file", "a.b.c", "reads a.test.zig file" },
        .{ "math.decltest.add", "math", "add" },
        .{ "math.decltest.add.test.inner", "math", "add.test.inner" },
        .{ "root.sub.test_0", "root.sub", "test_0" },
        .{ "odd.test.", "the-bin", "odd.test." },
        .{ "bare", "the-bin", "bare" },
        .{ "ends.", "the-bin", "ends." },
    };
    for (cases) |case| {
        const name = split(case[0], "the-bin");
        try testing.expectEqualStrings(case[1], name.class);
        try testing.expectEqualStrings(case[2], name.case);
    }
}

test "a long message is cut between characters" {
    try testing.expectEqualStrings("abc", cut("abc", 3));
    try testing.expectEqualStrings("ab", cut("abc", 2));
    try testing.expectEqualStrings("caf", cut("café!", 4));
    try testing.expectEqualStrings("café", cut("café!", 5));
}

test "the JUnit file has a case for every test and says why one did not pass" {
    const names: []const []const u8 = &.{
        "a.test.fast",       "a.test.broken", "a.test.left out", "a.test.skipped",
        "b.decltest.leaks",  "b.test.down",   "b.test.stuck",    "b.test.chatty",
        "b.test.never came",
    };
    const results: []const run.Result = &.{
        .{ .status = .pass, .nanoseconds = 1_500_000 },
        .{ .status = .fail, .nanoseconds = 250_000, .output = "\nexpected 1, found 2\n/src/a.zig:3:5: 0x1 in test.broken (a.zig)\n    try expect(a < b);" },
        .{},
        .{ .status = .skip, .nanoseconds = 10_000 },
        .{ .status = .fail, .leaks = 2 },
        .{ .status = .crash, .nanoseconds = 3_000_000, .output = "about to go down\nthe test binary exited with code 3" },
        .{ .status = .timeout, .nanoseconds = 2_000_000_000 },
        .{ .status = .pass, .output = "a \"note\"" },
        .{ .status = .not_run, .output = "the test binary would not start: FileNotFound" },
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
    });
    try testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<testsuites name="my-tests" tests="8" failures="2" errors="3" skipped="1" time="2.346">
        \\<testsuite name="my-tests" tests="8" failures="2" errors="3" skipped="1" time="2.346">
        \\<testcase classname="a" name="fast" time="0.001500"/>
        \\<testcase classname="a" name="broken" time="0.000250">
        \\<failure type="fail" message="expected 1, found 2">
        \\expected 1, found 2
        \\/src/a.zig:3:5: 0x1 in test.broken (a.zig)
        \\    try expect(a &lt; b);</failure>
        \\</testcase>
        \\<testcase classname="a" name="skipped" time="0.000010"><skipped/></testcase>
        \\<testcase classname="b" name="leaks" time="0.000000">
        \\<failure type="fail" message="leaked memory"></failure>
        \\</testcase>
        \\<testcase classname="b" name="down" time="0.003000">
        \\<error type="crash" message="the test binary exited with code 3">about to go down
        \\the test binary exited with code 3</error>
        \\</testcase>
        \\<testcase classname="b" name="stuck" time="2.000000">
        \\<error type="timeout" message="ran past the timeout"></error>
        \\</testcase>
        \\<testcase classname="b" name="chatty" time="0.000000">
        \\<system-err>a "note"</system-err>
        \\</testcase>
        \\<testcase classname="b" name="never came" time="0.000000">
        \\<error type="not_run" message="the test binary would not start: FileNotFound">the test binary would not start: FileNotFound</error>
        \\</testcase>
        \\</testsuite>
        \\</testsuites>
        \\
    , out.written());
}
