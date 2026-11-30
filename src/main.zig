//! zest: runs the tests in a Zig test binary, chosen by name, spread over
//! shards and timed one by one, and says whether a binary has to run again.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("cli.zig");
const ctrf = @import("ctrf.zig");
const junit = @import("junit.zig");
const plan = @import("plan.zig");
const report = @import("report.zig");
const run = @import("run.zig");
const select = @import("select.zig");
const timings = @import("timings.zig");

pub const version = @import("build_options").version;

/// The largest list, timings or results file read.
const file_limit = 256 * 1024 * 1024;

const Exit = enum(u8) {
    ok = 0,
    /// Also `fresh` finding a stamp stale: the tests have to run.
    tests_failed = 1,
    could_not_run = 2,

    fn of(outcome: select.Outcome) Exit {
        return switch (outcome) {
            .ok => .ok,
            .stale => .tests_failed,
            .failed => .could_not_run,
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    const args = try init.minimal.args.toSlice(arena);
    var diagnostic: []const u8 = "";
    const command = cli.parse(arena, @ptrCast(args[@min(1, args.len)..]), &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Usage => {
            std.debug.print("zest: {s}\n", .{diagnostic});
            std.process.exit(@backingInt(Exit.could_not_run));
        },
    };

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const env: select.Env = .{
        .arena = arena,
        .gpa = init.gpa,
        .io = io,
        .out = stdout,
        .err = &stderr_writer.interface,
    };

    const exit: Exit = switch (command) {
        .help => exit: {
            try stdout.writeAll(cli.usage);
            break :exit .ok;
        },
        .version => exit: {
            try stdout.print("zest {s} (built with Zig {s})\n", .{ version, builtin.zig_version_string });
            break :exit .ok;
        },
        .list => |options| try listTests(init, stdout, options),
        .run => |options| try runTests(init, env, options),
        .inputs => |source| .of(try select.inputs(env, source)),
        .stamp => |options| .of(try select.record(env, options)),
        .fresh => |options| .of(try select.fresh(env, options)),
    };
    try stdout.flush();
    try stderr_writer.interface.flush();
    std.process.exit(@backingInt(exit));
}

/// The test binary's path for a child that starts in another directory than
/// zest is in, `here`: a path relative to `here` would not be found from
/// there. A bare name is left for the system to look up.
fn binaryFrom(arena: std.mem.Allocator, here: []const u8, binary: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(binary) or std.fs.path.dirname(binary) == null) return binary;
    return std.fs.path.resolveAlloc(arena, &.{ here, binary });
}

test "a relative test binary is found from where zest is, whatever --cwd says" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const here = try std.process.currentPathAlloc(std.testing.io, arena);
    const relative = try std.fs.path.join(arena, &.{ ".", "out", "tests" });
    const expected = try std.fs.path.join(arena, &.{ here, "out", "tests" });
    try std.testing.expectEqualStrings(expected, try binaryFrom(arena, here, relative));
    try std.testing.expectEqualStrings(expected, try binaryFrom(arena, here, expected));
    try std.testing.expectEqualStrings("tests", try binaryFrom(arena, here, "tests"));
}

/// The tests a command works on: what the binary has, and which of them the
/// options choose.
const Chosen = struct {
    launch: run.Launch,
    listing: run.Listing,
    /// Indexes into `listing.names`, in order.
    tests: []const u32,
};

fn choose(init: std.process.Init, options: cli.Options) !?Chosen {
    const arena = init.arena.allocator();
    const io = init.io;

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, if (options.cwd == null)
        options.binary
    else
        try binaryFrom(arena, try std.process.currentPathAlloc(io, arena), options.binary));
    try argv.appendSlice(arena, options.binary_args);
    try argv.append(arena, "--listen=-");
    try argv.append(arena, try std.fmt.allocPrint(arena, "--seed={d}", .{options.seed}));
    const launch: run.Launch = .{ .argv = argv.items, .cwd = options.cwd };

    var diagnostic: []const u8 = "";
    const listing = run.list(arena, init.gpa, io, launch, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ListFailed => {
            std.debug.print("zest: {s}\n", .{diagnostic});
            return null;
        },
    };
    if (!sameRelease(listing.zig_version, builtin.zig_version_string)) {
        std.debug.print(
            "zest: warning: {s} was built with Zig {s} and this zest with Zig {s}; the test protocol may differ\n",
            .{ options.binary, listing.zig_version, builtin.zig_version_string },
        );
    }

    const only = try readNames(arena, io, options.only, "--only", listing.names) orelse return null;
    const skip = try readNames(arena, io, options.skip, "--skip", listing.names) orelse return null;
    const tests = try plan.choose(arena, listing.names, .{
        .filters = options.filters,
        .only = if (options.only.len > 0) &only else null,
        .skip = if (options.skip.len > 0) &skip else null,
    });
    return .{ .launch = launch, .listing = listing, .tests = tests };
}

/// Whether two Zig version strings are the same major.minor.
fn sameRelease(a: []const u8, b: []const u8) bool {
    const va = std.SemanticVersion.parse(a) catch return false;
    const vb = std.SemanticVersion.parse(b) catch return false;
    return va.major == vb.major and va.minor == vb.minor;
}

/// The names in every file of `paths`. Null after saying why a file could
/// not be read. A name no test has is warned about: a list written for
/// another build of the binary otherwise changes nothing, silently.
fn readNames(arena: Allocator, io: Io, paths: []const []const u8, option: []const u8, names: []const []const u8) !?plan.NameSet {
    var all: plan.NameSet = .empty;
    for (paths) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(file_limit)) catch |err| {
            std.debug.print("zest: unable to read {s} {s}: {t}\n", .{ option, path, err });
            return null;
        };
        const set = try plan.parseNames(arena, text);
        var it = set.keyIterator();
        while (it.next()) |name| try all.put(arena, name.*, {});

        const missing = try plan.unknown(arena, names, &set);
        if (missing.len > 0) {
            std.debug.print("zest: warning: {d} of the {d} names in {s} {s} match no test, such as `{s}`\n", .{
                missing.len, set.count(), option, path, missing[0],
            });
        }
    }
    return all;
}

fn listTests(init: std.process.Init, stdout: *Io.Writer, options: cli.Options) !Exit {
    const chosen = try choose(init, options) orelse return .could_not_run;
    for (chosen.tests) |index| try stdout.print("{s}\n", .{chosen.listing.names[index]});
    return .ok;
}

/// Prints each result as its shard reports it. Shards run at once, so the
/// writer is behind a lock.
const Printer = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    stdout: *Io.Writer,
    names: []const []const u8,
    shard_count: usize,
    quiet: bool,

    fn print(context: *anyopaque, index: u32, result: *const run.Result) void {
        const printer: *Printer = @ptrCast(@alignCast(context));
        if (printer.quiet and !result.status.failed()) return;
        printer.mutex.lockUncancelable(printer.io);
        defer printer.mutex.unlock(printer.io);
        report.writeResult(printer.stdout, printer.names[index], result, printer.shard_count) catch {};
        printer.stdout.flush() catch {};
    }
};

fn runTests(init: std.process.Init, env: select.Env, options: cli.Options) !Exit {
    const arena = init.arena.allocator();
    const io = init.io;
    const stdout = env.out;

    const chosen = try choose(init, options) orelse return .could_not_run;
    const names = chosen.listing.names;
    const tests = chosen.tests;

    var old_timings: ?plan.Timings = null;
    if (options.timings) |path| {
        if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(file_limit))) |text| {
            old_timings = timings.parse(arena, text) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => none: {
                    std.debug.print("zest: warning: {s} is not a timings file ({t}); balancing without it\n", .{ path, err });
                    break :none null;
                },
            };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                std.debug.print("zest: unable to read --timings {s}: {t}\n", .{ path, err });
                return .could_not_run;
            },
        }
    }

    const cpu_count = std.Thread.getCpuCount() catch 1;
    const shard_count = plan.shardCount(options.shards, cpu_count, tests.len);
    const lists = try plan.partition(arena, names, tests, shard_count, if (old_timings) |*t| t else null);

    try stdout.print("zest: {d} of {d} tests in {s} (Zig {s})", .{ tests.len, names.len, options.binary, chosen.listing.zig_version });
    if (shard_count > 1) try stdout.print(", {d} shards", .{shard_count});
    try stdout.writeAll("\n");
    try stdout.flush();

    const results = try arena.alloc(run.Result, names.len);
    @memset(results, .{});

    var printer: Printer = .{
        .io = io,
        .stdout = stdout,
        .names = names,
        .shard_count = shard_count,
        .quiet = options.quiet,
    };
    const the_run: run.Run = .{
        .arena = arena,
        .gpa = init.gpa,
        .io = io,
        .launch = chosen.launch,
        .names = names,
        .results = results,
        .timeout_ns = options.timeout_ns,
        .keep_output = options.show_output,
        .reporter = .{ .context = &printer, .report = Printer.print },
    };

    const started_milliseconds = Io.Timestamp.now(io, .real).toMilliseconds();
    const started: Io.Clock.Timestamp = .now(io, .awake);
    var group: Io.Group = .init;
    for (lists, 0..) |list, shard| {
        if (list.len == 0) continue;
        // Without a way to run shards at once, they run one after another.
        group.concurrent(io, run.Run.shard, .{ &the_run, @as(u32, @intCast(shard)), list }) catch
            the_run.shard(@intCast(shard), list);
    }
    group.await(io) catch {};
    const wall_nanoseconds: u64 = @intCast(@max(0, started.untilNow(io).raw.nanoseconds));

    try report.writeSummary(arena, stdout, .{
        .names = names,
        .chosen = tests,
        .results = results,
        .shard_count = shard_count,
        .wall_nanoseconds = wall_nanoseconds,
        .slowest = options.slowest,
    });
    try stdout.flush();

    var wrote_files = true;
    if (options.timings) |path| {
        const measured = try arena.alloc(?f64, names.len);
        for (measured, results) |*slot, result| slot.* = switch (result.status) {
            .pass, .fail, .skip => result.milliseconds(),
            // No answer: the time says nothing about the test.
            .crash, .timeout, .not_run => null,
        };
        const text = try timings.render(arena, names, measured, if (old_timings) |*t| t else null);
        wrote_files = writeFile(io, path, text) and wrote_files;
    }
    const document: report.Document = .{
        .zest_version = version,
        .zig_version = chosen.listing.zig_version,
        .binary = options.binary,
        .names = names,
        .chosen = tests,
        .results = results,
        .shard_count = shard_count,
        .wall_nanoseconds = wall_nanoseconds,
        .started_milliseconds = started_milliseconds,
    };
    if (options.report) |path| {
        var out: Io.Writer.Allocating = .init(arena);
        report.writeJson(&out.writer, document) catch return error.OutOfMemory;
        wrote_files = writeFile(io, path, out.written()) and wrote_files;
    }
    if (options.junit) |path| {
        var out: Io.Writer.Allocating = .init(arena);
        junit.write(&out.writer, document) catch return error.OutOfMemory;
        wrote_files = writeFile(io, path, out.written()) and wrote_files;
    }
    if (options.ctrf) |path| {
        var out: Io.Writer.Allocating = .init(arena);
        ctrf.write(&out.writer, document) catch return error.OutOfMemory;
        wrote_files = writeFile(io, path, out.written()) and wrote_files;
    }

    const passed = report.Counts.of(tests, results).ok();
    if (options.stamp) |stamp| {
        // A stamp says the binary's tests pass on the files it names. Only
        // a run of all of them, all passing, has shown that, and a run with
        // a failure has shown otherwise.
        if (!passed) {
            try select.discard(env, stamp.out);
        } else if (tests.len != names.len) {
            try env.err.print("zest: note: {s} is not written: this run had {d} of the binary's {d} tests, and a stamp speaks for all of them\n", .{
                stamp.out, tests.len, names.len,
            });
        } else if (try select.record(env, stamp) != .ok) {
            wrote_files = false;
        }
    }

    if (!passed) return .tests_failed;
    return if (wrote_files) .ok else .could_not_run;
}

fn writeFile(io: Io, path: []const u8, text: []const u8) bool {
    select.writeFile(io, path, text) catch |err| {
        std.debug.print("zest: unable to write {s}: {t}\n", .{ path, err });
        return false;
    };
    return true;
}

test {
    _ = cli;
    _ = ctrf;
    _ = junit;
    _ = plan;
    _ = report;
    _ = run;
    _ = select;
    _ = timings;
}

test "sameRelease compares major and minor only" {
    try std.testing.expect(sameRelease("0.17.0", "0.17.1"));
    try std.testing.expect(sameRelease("0.17.0-dev.2375+d8aab4878", "0.17.0"));
    try std.testing.expect(!sameRelease("0.16.0", "0.17.0"));
    try std.testing.expect(!sameRelease("", "0.17.0"));
}
