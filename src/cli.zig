//! The command line: what the arguments ask for. Reads no file and starts
//! nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const plan = @import("plan.zig");

pub const usage =
    \\Usage:
    \\  zest run [options] TEST_BINARY [-- arguments for the test binary]
    \\  zest list [options] TEST_BINARY [-- arguments for the test binary]
    \\  zest inputs [options] TEST_BINARY
    \\  zest stamp [options] TEST_BINARY --out FILE
    \\  zest fresh [options] STAMP
    \\  zest help | version
    \\
    \\TEST_BINARY is a test executable Zig built, such as the output of
    \\`zig test --test-no-exec -femit-bin=PATH` or an installed `b.addTest`.
    \\
    \\Which tests (run and list):
    \\  --filter TEXT     Only tests whose name contains TEXT. Repeat for more.
    \\  --only FILE       Only the tests FILE names, one name a line.
    \\  --skip FILE       Not the tests FILE names, one name a line.
    \\                    --only and --skip repeat; `#` starts a comment line.
    \\
    \\How they run:
    \\  --shards N|auto   Copies of the test binary to run at once. Default 1;
    \\                    auto is half the cores, 1 to 8.
    \\  --timings FILE    Balance shards by the times in FILE, and write this
    \\                    run's times back to it. The file need not exist yet.
    \\  --timeout SECONDS Stop a test that runs longer, record it as timed out
    \\                    and carry on with the next.
    \\  --seed N          The seed std.testing gets. Default 0.
    \\  --cwd DIR         Run the test binary in DIR.
    \\
    \\What is shown:
    \\  --quiet           No line for a test that passed or skipped.
    \\  --show-output     Show what passing tests wrote to stderr too.
    \\  --slowest N       List the N slowest tests at the end. Default 10.
    \\  --report FILE     Write every result to FILE as JSON.
    \\  --junit FILE      Write every result to FILE as JUnit XML, for what
    \\                    shows test results in CI.
    \\  --ctrf FILE       Write every result to FILE as CTRF JSON (ctrf.io),
    \\                    for test reporters that read any language's.
    \\
    \\Whether a binary has to run again:
    \\  inputs            Print the files TEST_BINARY was built from, as Zig's
    \\                    cache recorded them.
    \\  stamp             After its tests passed, write those files and a
    \\                    digest of each to --out FILE.
    \\  fresh             Exit 0 while every file STAMP names is as it was:
    \\                    nothing to build or run. Exit 1 when one changed or
    \\                    there is no stamp.
    \\  --stamp FILE      (run) When every test of the binary ran and passed,
    \\                    write its stamp to FILE, as `zest stamp --out FILE`
    \\                    would. When one did not pass, remove the stamp
    \\                    there. Takes the options of stamp below.
    \\  --cache-dir DIR   (inputs, stamp) The Zig cache TEST_BINARY was built
    \\                    in, for a copy outside it. Default: the nearest
    \\                    .zig-cache above the binary.
    \\  --build-root DIR  (inputs, stamp) Where the build ran. Default: the
    \\                    directory a .zig-cache is in, else the current one.
    \\  --root DIR        The directory paths are relative to. Default: the
    \\                    current directory.
    \\  --also PATH       (stamp) Record PATH too: a file, or every file in a
    \\                    directory, that the tests read. Repeat for more.
    \\  --key TEXT        (stamp, fresh) What else the result depends on, such
    \\                    as the compiler and the build's options. A stamp
    \\                    written under another key is stale.
    \\
    \\Exit status: 0 when every test passed or skipped, 1 when one failed,
    \\crashed, timed out or could not run, 2 when zest itself could not run.
    \\
;

pub const Command = union(enum) {
    help,
    version,
    list: Options,
    run: Options,
    inputs: Source,
    stamp: Stamp,
    fresh: Fresh,
};

/// What `run` and `list` take.
pub const Options = struct {
    binary: []const u8 = "",
    binary_args: []const []const u8 = &.{},
    filters: []const []const u8 = &.{},
    only: []const []const u8 = &.{},
    skip: []const []const u8 = &.{},
    shards: plan.Shards = .{ .count = 1 },
    timings: ?[]const u8 = null,
    timeout_ns: ?u64 = null,
    seed: u32 = 0,
    cwd: ?[]const u8 = null,
    quiet: bool = false,
    show_output: bool = false,
    slowest: usize = 10,
    report: ?[]const u8 = null,
    junit: ?[]const u8 = null,
    ctrf: ?[]const u8 = null,
    /// From `--stamp FILE`: what `zest stamp` would be asked after a run of
    /// every test that passed. Its binary is `binary`.
    stamp: ?Stamp = null,
};

/// A test binary and where to find what it was built from: what `inputs`
/// takes, and part of what `stamp` does.
pub const Source = struct {
    binary: []const u8 = "",
    cache_dir: ?[]const u8 = null,
    build_root: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const Stamp = struct {
    source: Source = .{},
    out: []const u8 = "",
    key: []const u8 = "",
    also: []const []const u8 = &.{},
};

pub const Fresh = struct {
    stamp: []const u8 = "",
    key: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const Error = error{Usage} || Allocator.Error;

/// `args` are the arguments after the program's name. On `error.Usage`,
/// `diagnostic` says what is wrong.
pub fn parse(arena: Allocator, args: []const []const u8, diagnostic: *[]const u8) Error!Command {
    if (args.len == 0) return fail(arena, diagnostic, "no command; try `zest help`", .{});
    const command = args[0];
    if (isAny(command, &.{ "help", "--help", "-h" })) return .help;
    if (isAny(command, &.{ "version", "--version" })) return .version;

    var cursor: Cursor = .{ .arena = arena, .args = args[1..], .diagnostic = diagnostic };
    const parsed: ?Command = if (std.mem.eql(u8, command, "run"))
        if (try parseRun(&cursor, .run)) |options| .{ .run = options } else null
    else if (std.mem.eql(u8, command, "list"))
        if (try parseRun(&cursor, .list)) |options| .{ .list = options } else null
    else if (std.mem.eql(u8, command, "inputs"))
        if (try parseStamp(&cursor, .inputs)) |stamp| .{ .inputs = stamp.source } else null
    else if (std.mem.eql(u8, command, "stamp"))
        if (try parseStamp(&cursor, .stamp)) |stamp| .{ .stamp = stamp } else null
    else if (std.mem.eql(u8, command, "fresh"))
        if (try parseFresh(&cursor)) |fresh| .{ .fresh = fresh } else null
    else
        return fail(arena, diagnostic, "unknown command `{s}`; try `zest help`", .{command});
    // Null: `--help` among a command's arguments.
    return parsed orelse .help;
}

/// Walks a command's arguments. `--name value` and `--name=value` both work.
const Cursor = struct {
    arena: Allocator,
    args: []const []const u8,
    position: usize = 0,
    diagnostic: *[]const u8,

    const Item = union(enum) {
        positional: []const u8,
        option: Option,
        /// Everything after a `--`.
        rest: []const []const u8,
        help,
    };

    const Option = struct {
        name: []const u8,
        inline_value: ?[]const u8,

        fn is(option: Option, name: []const u8) bool {
            return std.mem.eql(u8, option.name, name);
        }
    };

    fn next(cursor: *Cursor) ?Item {
        if (cursor.position == cursor.args.len) return null;
        const arg = cursor.args[cursor.position];
        cursor.position += 1;
        if (std.mem.eql(u8, arg, "--")) {
            defer cursor.position = cursor.args.len;
            return .{ .rest = cursor.args[cursor.position..] };
        }
        if (!std.mem.startsWith(u8, arg, "-")) return .{ .positional = arg };
        if (isAny(arg, &.{ "--help", "-h" })) return .help;
        const equals = std.mem.indexOfScalar(u8, arg, '=');
        return .{ .option = .{
            .name = if (equals) |at| arg[0..at] else arg,
            .inline_value = if (equals) |at| arg[at + 1 ..] else null,
        } };
    }

    /// The value of an option that takes one.
    fn value(cursor: *Cursor, option: Option) Error![]const u8 {
        if (option.inline_value) |inline_value| return inline_value;
        if (cursor.position == cursor.args.len) return cursor.fail("{s} needs a value", .{option.name});
        cursor.position += 1;
        return cursor.args[cursor.position - 1];
    }

    /// An option that takes no value was given none.
    fn flag(cursor: *Cursor, option: Option) Error!void {
        if (option.inline_value != null) return cursor.fail("{s} takes no value", .{option.name});
    }

    fn unknown(cursor: *Cursor, option: Option) Error {
        return cursor.fail("unknown option `{s}`; try `zest help`", .{option.name});
    }

    /// Sets the one positional argument a command takes.
    fn only(cursor: *Cursor, slot: *?[]const u8, arg: []const u8, what: []const u8) Error!void {
        if (slot.*) |first| return cursor.fail("more than one {s}: `{s}` and `{s}`", .{ what, first, arg });
        slot.* = arg;
    }

    fn fail(cursor: *Cursor, comptime format: []const u8, args: anytype) Error {
        return cli.fail(cursor.arena, cursor.diagnostic, format, args);
    }
};

const cli = @This();

fn parseRun(cursor: *Cursor, command: enum { run, list }) Error!?Options {
    var options: Options = .{};
    var filters: std.ArrayList([]const u8) = .empty;
    var only: std.ArrayList([]const u8) = .empty;
    var skip: std.ArrayList([]const u8) = .empty;
    var binary: ?[]const u8 = null;
    // `--stamp FILE` and the options that only mean something with it.
    var stamp: Stamp = .{};
    var stamp_out: ?[]const u8 = null;
    var also: std.ArrayList([]const u8) = .empty;
    var for_stamp: ?[]const u8 = null;

    while (cursor.next()) |item| switch (item) {
        .help => return null,
        .rest => |rest| options.binary_args = rest,
        .positional => |arg| try cursor.only(&binary, arg, "test binary"),
        .option => |option| {
            if (option.is("--quiet")) {
                try cursor.flag(option);
                options.quiet = true;
            } else if (option.is("--show-output")) {
                try cursor.flag(option);
                options.show_output = true;
            } else if (option.is("--filter")) {
                try filters.append(cursor.arena, try cursor.value(option));
            } else if (option.is("--only")) {
                try only.append(cursor.arena, try cursor.value(option));
            } else if (option.is("--skip")) {
                try skip.append(cursor.arena, try cursor.value(option));
            } else if (option.is("--shards")) {
                const value = try cursor.value(option);
                options.shards = if (std.mem.eql(u8, value, "auto")) .auto else .{
                    .count = positive(usize, value) orelse
                        return cursor.fail("--shards takes a whole number above zero or `auto`, not `{s}`", .{value}),
                };
            } else if (option.is("--timings")) {
                options.timings = try cursor.value(option);
            } else if (option.is("--timeout")) {
                const value = try cursor.value(option);
                options.timeout_ns = seconds(value) orelse
                    return cursor.fail("--timeout takes seconds above zero, not `{s}`", .{value});
            } else if (option.is("--seed")) {
                const value = try cursor.value(option);
                options.seed = std.fmt.parseUnsigned(u32, value, 0) catch
                    return cursor.fail("--seed takes a whole number up to 4294967295, not `{s}`", .{value});
            } else if (option.is("--cwd")) {
                options.cwd = try cursor.value(option);
            } else if (option.is("--slowest")) {
                const value = try cursor.value(option);
                options.slowest = std.fmt.parseUnsigned(usize, value, 10) catch
                    return cursor.fail("--slowest takes a whole number, not `{s}`", .{value});
            } else if (option.is("--report")) {
                options.report = try cursor.value(option);
            } else if (option.is("--junit")) {
                options.junit = try cursor.value(option);
            } else if (option.is("--ctrf")) {
                options.ctrf = try cursor.value(option);
            } else if (command == .run and option.is("--stamp")) {
                stamp_out = try cursor.value(option);
            } else if (command == .run and option.is("--key")) {
                stamp.key = try cursor.value(option);
                for_stamp = for_stamp orelse option.name;
            } else if (command == .run and option.is("--also")) {
                try also.append(cursor.arena, try cursor.value(option));
                for_stamp = for_stamp orelse option.name;
            } else if (command == .run and option.is("--cache-dir")) {
                stamp.source.cache_dir = try cursor.value(option);
                for_stamp = for_stamp orelse option.name;
            } else if (command == .run and option.is("--build-root")) {
                stamp.source.build_root = try cursor.value(option);
                for_stamp = for_stamp orelse option.name;
            } else if (command == .run and option.is("--root")) {
                stamp.source.root = try cursor.value(option);
                for_stamp = for_stamp orelse option.name;
            } else return cursor.unknown(option);
        },
    };

    options.binary = binary orelse return cursor.fail("no test binary; try `zest help`", .{});
    if (stamp_out) |out| {
        stamp.source.binary = options.binary;
        stamp.out = out;
        stamp.also = try also.toOwnedSlice(cursor.arena);
        options.stamp = stamp;
    } else if (for_stamp) |name| {
        return cursor.fail("{s} is for a stamp: give `run` a --stamp FILE to write", .{name});
    }
    options.filters = try filters.toOwnedSlice(cursor.arena);
    options.only = try only.toOwnedSlice(cursor.arena);
    options.skip = try skip.toOwnedSlice(cursor.arena);
    return options;
}

/// `inputs` takes the options of `stamp` that say where the binary's record
/// is; `stamp` adds what to write and where.
fn parseStamp(cursor: *Cursor, command: enum { inputs, stamp }) Error!?Stamp {
    var stamp: Stamp = .{};
    var also: std.ArrayList([]const u8) = .empty;
    var binary: ?[]const u8 = null;
    var out: ?[]const u8 = null;

    while (cursor.next()) |item| switch (item) {
        .help => return null,
        .rest => return cursor.fail("`--` is for `run` and `list`: nothing here starts the test binary", .{}),
        .positional => |arg| try cursor.only(&binary, arg, "test binary"),
        .option => |option| {
            if (option.is("--cache-dir")) {
                stamp.source.cache_dir = try cursor.value(option);
            } else if (option.is("--build-root")) {
                stamp.source.build_root = try cursor.value(option);
            } else if (option.is("--root")) {
                stamp.source.root = try cursor.value(option);
            } else if (command == .stamp and option.is("--out")) {
                out = try cursor.value(option);
            } else if (command == .stamp and option.is("--key")) {
                stamp.key = try cursor.value(option);
            } else if (command == .stamp and option.is("--also")) {
                try also.append(cursor.arena, try cursor.value(option));
            } else return cursor.unknown(option);
        },
    };

    stamp.source.binary = binary orelse return cursor.fail("no test binary; try `zest help`", .{});
    if (command == .stamp) stamp.out = out orelse return cursor.fail("stamp needs --out FILE, the stamp to write", .{});
    stamp.also = try also.toOwnedSlice(cursor.arena);
    return stamp;
}

fn parseFresh(cursor: *Cursor) Error!?Fresh {
    var fresh: Fresh = .{};
    var stamp: ?[]const u8 = null;

    while (cursor.next()) |item| switch (item) {
        .help => return null,
        .rest => return cursor.fail("`--` is for `run` and `list`: nothing here starts the test binary", .{}),
        .positional => |arg| try cursor.only(&stamp, arg, "stamp"),
        .option => |option| {
            if (option.is("--key")) {
                fresh.key = try cursor.value(option);
            } else if (option.is("--root")) {
                fresh.root = try cursor.value(option);
            } else return cursor.unknown(option);
        },
    };

    fresh.stamp = stamp orelse return cursor.fail("no stamp; try `zest help`", .{});
    return fresh;
}

fn fail(arena: Allocator, diagnostic: *[]const u8, comptime format: []const u8, args: anytype) Error {
    diagnostic.* = try std.fmt.allocPrint(arena, format, args);
    return error.Usage;
}

fn isAny(arg: []const u8, names: []const []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, arg, name)) return true;
    }
    return false;
}

fn positive(comptime T: type, text: []const u8) ?T {
    const n = std.fmt.parseUnsigned(T, text, 10) catch return null;
    return if (n == 0) null else n;
}

/// Seconds, whole or decimal, as nanoseconds.
fn seconds(text: []const u8) ?u64 {
    const value = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(value) or value <= 0) return null;
    const nanoseconds = value * std.time.ns_per_s;
    if (nanoseconds < 1 or nanoseconds > 1e18) return null;
    return @trunc(nanoseconds);
}

const testing = std.testing;

fn parseForTest(arena: Allocator, args: []const []const u8) Error!Command {
    var diagnostic: []const u8 = "";
    return parse(arena, args, &diagnostic);
}

fn expectUsage(arena: Allocator, args: []const []const u8, expected: []const u8) !void {
    var diagnostic: []const u8 = "";
    try testing.expectError(error.Usage, parse(arena, args, &diagnostic));
    try testing.expectEqualStrings(expected, diagnostic);
}

test "help and version in every spelling" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "help", "--help", "-h" }) |arg| try testing.expect(try parseForTest(a, &.{arg}) == .help);
    for ([_][]const u8{ "version", "--version" }) |arg| try testing.expect(try parseForTest(a, &.{arg}) == .version);
    try testing.expect(try parseForTest(a, &.{ "run", "--help" }) == .help);
}

test "run takes its defaults from a bare binary" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const options = (try parseForTest(arena.allocator(), &.{ "run", "zig-out/bin/test" })).run;
    try testing.expectEqualStrings("zig-out/bin/test", options.binary);
    try testing.expectEqual(plan.Shards{ .count = 1 }, options.shards);
    try testing.expectEqual(null, options.timeout_ns);
    try testing.expectEqual(10, options.slowest);
    try testing.expectEqual(0, options.seed);
    try testing.expectEqual(0, options.filters.len);
    try testing.expect(!options.quiet);
    try testing.expectEqual(null, options.junit);
    try testing.expectEqual(null, options.ctrf);
    try testing.expectEqual(null, options.stamp);
}

test "run reads every option, spaced or with an equals sign" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const options = (try parseForTest(arena.allocator(), &.{
        "run",           "--filter",      "timeline",    "--filter=a=b", "--only",  "only.txt",
        "--skip=a.txt",  "--skip",        "b.txt",       "--shards",     "auto",    "--timings=t.json",
        "--timeout",     "2.5",           "--seed=0x10", "--cwd",        "work",    "--quiet",
        "--show-output", "--slowest=0",   "--report",    "r.json",       "the-bin", "--",
        "--gpu",         "--listen=else",
    })).run;
    try testing.expectEqualStrings("the-bin", options.binary);
    try testing.expectEqual(2, options.filters.len);
    try testing.expectEqualStrings("timeline", options.filters[0]);
    try testing.expectEqualStrings("a=b", options.filters[1]);
    try testing.expectEqual(1, options.only.len);
    try testing.expectEqual(2, options.skip.len);
    try testing.expectEqualStrings("b.txt", options.skip[1]);
    try testing.expectEqual(plan.Shards.auto, options.shards);
    try testing.expectEqualStrings("t.json", options.timings.?);
    try testing.expectEqual(2_500_000_000, options.timeout_ns.?);
    try testing.expectEqual(16, options.seed);
    try testing.expectEqualStrings("work", options.cwd.?);
    try testing.expect(options.quiet);
    try testing.expect(options.show_output);
    try testing.expectEqual(0, options.slowest);
    try testing.expectEqualStrings("r.json", options.report.?);
    try testing.expectEqual(2, options.binary_args.len);
    try testing.expectEqualStrings("--listen=else", options.binary_args[1]);
}

test "list is the same options under another command" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const options = (try parseForTest(arena.allocator(), &.{ "list", "bin", "--shards", "3" })).list;
    try testing.expectEqualStrings("bin", options.binary);
    try testing.expectEqual(plan.Shards{ .count = 3 }, options.shards);
}

test "what is wrong with the arguments is said plainly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectUsage(a, &.{}, "no command; try `zest help`");
    try expectUsage(a, &.{"test"}, "unknown command `test`; try `zest help`");
    try expectUsage(a, &.{"run"}, "no test binary; try `zest help`");
    try expectUsage(a, &.{ "run", "a", "b" }, "more than one test binary: `a` and `b`");
    try expectUsage(a, &.{ "run", "a", "--fast" }, "unknown option `--fast`; try `zest help`");
    try expectUsage(a, &.{ "run", "a", "--filter" }, "--filter needs a value");
    try expectUsage(a, &.{ "run", "a", "--quiet=yes" }, "--quiet takes no value");
    try expectUsage(a, &.{ "run", "a", "--shards", "0" }, "--shards takes a whole number above zero or `auto`, not `0`");
    try expectUsage(a, &.{ "run", "a", "--shards=many" }, "--shards takes a whole number above zero or `auto`, not `many`");
    try expectUsage(a, &.{ "run", "a", "--timeout", "-1" }, "--timeout takes seconds above zero, not `-1`");
    try expectUsage(a, &.{ "run", "a", "--timeout", "soon" }, "--timeout takes seconds above zero, not `soon`");
    try expectUsage(a, &.{ "run", "a", "--seed", "-3" }, "--seed takes a whole number up to 4294967295, not `-3`");
    try expectUsage(a, &.{ "run", "a", "--slowest", "x" }, "--slowest takes a whole number, not `x`");
}

test "run writes JUnit XML and a stamp when asked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const options = (try parseForTest(a, &.{
        "run",         "--junit=results.xml", "--key",        "zig 0.17.0 Debug", "bin",
        "--stamp",     "bin.stamp.json",      "--also",       "test/data",        "--root=..",
        "--cache-dir", "c",                   "--build-root", "apps/editor",      "--ctrf",
        "ctrf.json",
    })).run;
    try testing.expectEqualStrings("results.xml", options.junit.?);
    try testing.expectEqualStrings("ctrf.json", options.ctrf.?);
    const stamp = options.stamp.?;
    try testing.expectEqualStrings("bin", stamp.source.binary);
    try testing.expectEqualStrings("bin.stamp.json", stamp.out);
    try testing.expectEqualStrings("zig 0.17.0 Debug", stamp.key);
    try testing.expectEqual(1, stamp.also.len);
    try testing.expectEqualStrings("..", stamp.source.root.?);
    try testing.expectEqualStrings("c", stamp.source.cache_dir.?);
    try testing.expectEqualStrings("apps/editor", stamp.source.build_root.?);

    // A stamp's options without a stamp to write would be dropped silently.
    try expectUsage(a, &.{ "run", "bin", "--key", "k" }, "--key is for a stamp: give `run` a --stamp FILE to write");
    try expectUsage(a, &.{ "run", "bin", "--root=.", "--also", "x" }, "--root is for a stamp: give `run` a --stamp FILE to write");
    // `list` runs nothing, so there is nothing for it to stamp.
    try expectUsage(a, &.{ "list", "bin", "--stamp", "s.json" }, "unknown option `--stamp`; try `zest help`");
    try testing.expectEqualStrings("r.xml", (try parseForTest(a, &.{ "list", "bin", "--junit", "r.xml" })).list.junit.?);
    try testing.expectEqualStrings("r.json", (try parseForTest(a, &.{ "list", "bin", "--ctrf=r.json" })).list.ctrf.?);
}

test "inputs takes a binary and where its record is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bare = (try parseForTest(a, &.{ "inputs", "zig-out/bin/test" })).inputs;
    try testing.expectEqualStrings("zig-out/bin/test", bare.binary);
    try testing.expectEqual(null, bare.cache_dir);
    try testing.expectEqual(null, bare.build_root);
    try testing.expectEqual(null, bare.root);

    const full = (try parseForTest(a, &.{ "inputs", "--cache-dir", "c", "bin", "--build-root=apps/editor", "--root", "." })).inputs;
    try testing.expectEqualStrings("bin", full.binary);
    try testing.expectEqualStrings("c", full.cache_dir.?);
    try testing.expectEqualStrings("apps/editor", full.build_root.?);
    try testing.expectEqualStrings(".", full.root.?);

    try testing.expect(try parseForTest(a, &.{ "inputs", "bin", "-h" }) == .help);
}

test "stamp adds where to write, a key and more paths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stamp = (try parseForTest(arena.allocator(), &.{
        "stamp",  "bin",       "--out=s.json", "--key",         "zig 0.17.0 Debug",
        "--also", "test/data", "--also",       "build.zig.zon", "--root",
        "..",
    })).stamp;
    try testing.expectEqualStrings("bin", stamp.source.binary);
    try testing.expectEqualStrings("..", stamp.source.root.?);
    try testing.expectEqualStrings("s.json", stamp.out);
    try testing.expectEqualStrings("zig 0.17.0 Debug", stamp.key);
    try testing.expectEqual(2, stamp.also.len);
    try testing.expectEqualStrings("build.zig.zon", stamp.also[1]);
}

test "fresh takes a stamp, and a key and a root when given" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bare = (try parseForTest(a, &.{ "fresh", "s.json" })).fresh;
    try testing.expectEqualStrings("s.json", bare.stamp);
    try testing.expectEqual(null, bare.key);
    try testing.expectEqual(null, bare.root);

    const full = (try parseForTest(a, &.{ "fresh", "--key=", "s.json", "--root", "repo" })).fresh;
    try testing.expectEqualStrings("", full.key.?);
    try testing.expectEqualStrings("repo", full.root.?);
}

test "inputs, stamp and fresh say what is wrong with their arguments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectUsage(a, &.{"inputs"}, "no test binary; try `zest help`");
    try expectUsage(a, &.{ "inputs", "a", "b" }, "more than one test binary: `a` and `b`");
    try expectUsage(a, &.{ "inputs", "a", "--out", "s.json" }, "unknown option `--out`; try `zest help`");
    try expectUsage(a, &.{ "inputs", "a", "--shards", "2" }, "unknown option `--shards`; try `zest help`");
    try expectUsage(a, &.{ "inputs", "a", "--", "x" }, "`--` is for `run` and `list`: nothing here starts the test binary");
    try expectUsage(a, &.{ "stamp", "a" }, "stamp needs --out FILE, the stamp to write");
    try expectUsage(a, &.{ "stamp", "--out", "s.json" }, "no test binary; try `zest help`");
    try expectUsage(a, &.{ "stamp", "a", "--out" }, "--out needs a value");
    try expectUsage(a, &.{"fresh"}, "no stamp; try `zest help`");
    try expectUsage(a, &.{ "fresh", "a.json", "b.json" }, "more than one stamp: `a.json` and `b.json`");
    try expectUsage(a, &.{ "fresh", "a.json", "--also", "x" }, "unknown option `--also`; try `zest help`");
}
