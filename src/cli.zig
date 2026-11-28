//! The command line: what the arguments ask for. Reads no file and starts
//! nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const plan = @import("plan.zig");

pub const usage =
    \\Usage:
    \\  zest run [options] TEST_BINARY [-- arguments for the test binary]
    \\  zest list [options] TEST_BINARY [-- arguments for the test binary]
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
};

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
};

pub const Error = error{Usage} || Allocator.Error;

/// `args` are the arguments after the program's name. On `error.Usage`,
/// `diagnostic` says what is wrong.
pub fn parse(arena: Allocator, args: []const []const u8, diagnostic: *[]const u8) Error!Command {
    if (args.len == 0) return fail(arena, diagnostic, "no command; try `zest help`", .{});
    const command = args[0];
    if (isAny(command, &.{ "help", "--help", "-h" })) return .help;
    if (isAny(command, &.{ "version", "--version" })) return .version;
    const is_run = std.mem.eql(u8, command, "run");
    if (!is_run and !std.mem.eql(u8, command, "list")) {
        return fail(arena, diagnostic, "unknown command `{s}`; try `zest help`", .{command});
    }

    var options: Options = .{};
    var filters: std.ArrayList([]const u8) = .empty;
    var only: std.ArrayList([]const u8) = .empty;
    var skip: std.ArrayList([]const u8) = .empty;
    var binary: ?[]const u8 = null;

    var position: usize = 1;
    while (position < args.len) {
        const arg = args[position];
        position += 1;

        if (std.mem.eql(u8, arg, "--")) {
            options.binary_args = args[position..];
            break;
        }
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (binary != null) return fail(arena, diagnostic, "more than one test binary: `{s}` and `{s}`", .{ binary.?, arg });
            binary = arg;
            continue;
        }
        if (isAny(arg, &.{ "--help", "-h" })) return .help;

        // `--name value` and `--name=value` both work.
        const equals = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (equals) |at| arg[0..at] else arg;
        var inline_value: ?[]const u8 = if (equals) |at| arg[at + 1 ..] else null;

        if (std.mem.eql(u8, name, "--quiet")) {
            options.quiet = true;
        } else if (std.mem.eql(u8, name, "--show-output")) {
            options.show_output = true;
        } else if (isAny(name, &.{ "--filter", "--only", "--skip", "--shards", "--timings", "--timeout", "--seed", "--cwd", "--slowest", "--report" })) {
            const value = inline_value orelse value: {
                if (position == args.len) return fail(arena, diagnostic, "{s} needs a value", .{name});
                position += 1;
                break :value args[position - 1];
            };
            inline_value = null;

            if (std.mem.eql(u8, name, "--filter")) {
                try filters.append(arena, value);
            } else if (std.mem.eql(u8, name, "--only")) {
                try only.append(arena, value);
            } else if (std.mem.eql(u8, name, "--skip")) {
                try skip.append(arena, value);
            } else if (std.mem.eql(u8, name, "--shards")) {
                options.shards = if (std.mem.eql(u8, value, "auto")) .auto else .{
                    .count = positive(usize, value) orelse
                        return fail(arena, diagnostic, "--shards takes a whole number above zero or `auto`, not `{s}`", .{value}),
                };
            } else if (std.mem.eql(u8, name, "--timings")) {
                options.timings = value;
            } else if (std.mem.eql(u8, name, "--timeout")) {
                options.timeout_ns = seconds(value) orelse
                    return fail(arena, diagnostic, "--timeout takes seconds above zero, not `{s}`", .{value});
            } else if (std.mem.eql(u8, name, "--seed")) {
                options.seed = std.fmt.parseUnsigned(u32, value, 0) catch
                    return fail(arena, diagnostic, "--seed takes a whole number up to 4294967295, not `{s}`", .{value});
            } else if (std.mem.eql(u8, name, "--cwd")) {
                options.cwd = value;
            } else if (std.mem.eql(u8, name, "--slowest")) {
                options.slowest = std.fmt.parseUnsigned(usize, value, 10) catch
                    return fail(arena, diagnostic, "--slowest takes a whole number, not `{s}`", .{value});
            } else if (std.mem.eql(u8, name, "--report")) {
                options.report = value;
            } else unreachable;
            continue;
        } else {
            return fail(arena, diagnostic, "unknown option `{s}`; try `zest help`", .{name});
        }
        if (inline_value != null) return fail(arena, diagnostic, "{s} takes no value", .{name});
    }

    options.binary = binary orelse return fail(arena, diagnostic, "no test binary; try `zest help`", .{});
    options.filters = try filters.toOwnedSlice(arena);
    options.only = try only.toOwnedSlice(arena);
    options.skip = try skip.toOwnedSlice(arena);
    return if (is_run) .{ .run = options } else .{ .list = options };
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
