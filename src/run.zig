//! Drives a Zig test binary over Zig's own test protocol, the one `zig build
//! test` speaks: the binary is started with `--listen=-`, lists its tests,
//! and then runs the ones it is asked for, one at a time.
//!
//! A shard is one copy of the binary working through its list. When a test
//! takes the process down, or runs past the timeout, that one test is
//! recorded as crashed or timed out and a new process carries on with the
//! next, so one bad test costs one result, not the run.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const process = std.process;
const Server = std.zig.Server;
const Timestamp = Io.Clock.Timestamp;

pub const Status = enum {
    /// Not reached: its shard could not start or keep a test binary.
    not_run,
    pass,
    fail,
    skip,
    /// The test binary exited while the test ran.
    crash,
    /// The test ran past the timeout and the binary was stopped.
    timeout,

    pub fn label(status: Status) []const u8 {
        return switch (status) {
            .not_run => "NOT RUN",
            .pass => "PASS",
            .fail => "FAIL",
            .skip => "SKIP",
            .crash => "CRASH",
            .timeout => "TIMEOUT",
        };
    }

    pub fn failed(status: Status) bool {
        return switch (status) {
            .pass, .skip => false,
            .not_run, .fail, .crash, .timeout => true,
        };
    }
};

pub const Result = struct {
    status: Status = .not_run,
    nanoseconds: u64 = 0,
    /// Allocations `std.testing.allocator` found leaked. A test that passes
    /// and leaks is recorded as failed, as `zig build test` does.
    leaks: u32 = 0,
    /// `std.log.err` calls. Recorded as failed for the same reason.
    log_errors: u32 = 0,
    shard: u32 = 0,
    /// What the test wrote to stderr, kept when it failed or output was
    /// asked for, and why a test crashed, timed out or was not run.
    output: []const u8 = "",

    pub fn milliseconds(result: Result) f64 {
        return @as(f64, @floatFromInt(result.nanoseconds)) / std.time.ns_per_ms;
    }
};

pub const Launch = struct {
    /// The test binary, its own arguments, then `--listen=-` and `--seed=N`.
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
};

/// How long a test binary may take to answer when it is not inside a test:
/// to start, to list its tests, to begin the next one.
const answer_ns: u64 = 60 * std.time.ns_per_s;

/// How long a test binary may take to exit once asked to.
const exit_ns: u64 = 10 * std.time.ns_per_s;

/// The most stderr kept for one test: the end, where the failure is.
const output_limit = 64 * 1024;

const Session = struct {
    io: Io,
    child: process.Child,
    streams: Io.File.MultiReader.Buffer(2),
    multi_reader: Io.File.MultiReader,
    stdin_writer: Io.File.Writer,
    client: std.zig.Client,

    /// `session` must not move afterwards: the client points into it.
    fn start(session: *Session, gpa: Allocator, io: Io, launch: Launch) process.SpawnError!void {
        session.io = io;
        session.child = try process.spawn(io, .{
            .argv = launch.argv,
            .cwd = if (launch.cwd) |path| .{ .path = path } else .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        session.multi_reader.init(gpa, io, session.streams.toStreams(), &.{
            session.child.stdout.?,
            session.child.stderr.?,
        });
        session.stdin_writer = session.child.stdin.?.writerStreaming(io, &.{});
        session.client = .{
            .in = session.multi_reader.reader(0),
            .out = &session.stdin_writer.interface,
        };
    }

    fn stderr(session: *Session) *Io.Reader {
        return session.multi_reader.reader(1);
    }

    const Message = struct {
        tag: Server.Message.Tag,
        /// Valid until the next `receive`.
        body: []const u8,
    };

    fn receive(session: *Session, timeout: Io.Timeout) !Message {
        const header = try session.client.receiveMessageWithMultiReader(&session.multi_reader, timeout);
        return .{
            .tag = header.tag,
            .body = session.client.in.take(header.bytes_len) catch unreachable,
        };
    }

    /// Reads the stderr the binary has already written. A test writes its
    /// stderr before its result, but the two arrive on different pipes, so
    /// when the result is in hand some of the stderr may still be in the
    /// pipe. Without this the end of a failure's output goes missing and
    /// turns up under the next test.
    fn drainStderr(session: *Session) void {
        // Bounded, so a thread that never stops writing cannot hold the run.
        for (0..256) |_| {
            session.multi_reader.fill(1, .{ .duration = duration(0) }) catch return;
        }
    }

    /// Stops the binary where it is.
    fn kill(session: *Session) void {
        session.child.kill(session.io);
        session.multi_reader.deinit();
    }

    /// For a binary that closed its pipes on its own: waits for it and says
    /// how it ended.
    fn reap(session: *Session) ?process.Child.Term {
        const io = session.io;
        if (session.child.stdin) |stdin| {
            stdin.close(io);
            session.child.stdin = null;
        }
        session.multi_reader.deinit();
        return session.child.wait(io) catch null;
    }

    /// Asks the binary to exit and waits for it; stops it if it will not.
    fn finish(session: *Session) void {
        const io = session.io;
        session.client.serveBodylessMessage(.exit) catch {};
        if (session.child.stdin) |stdin| {
            stdin.close(io);
            session.child.stdin = null;
        }
        session.multi_reader.fillRemaining(.{ .duration = duration(exit_ns) }) catch return session.kill();
        session.multi_reader.deinit();
        _ = session.child.wait(io) catch {};
    }
};

fn duration(nanoseconds: u64) Io.Clock.Duration {
    return .{ .clock = .awake, .raw = .fromNanoseconds(nanoseconds) };
}

fn elapsed(io: Io, since: Timestamp) u64 {
    return @intCast(@max(0, since.untilNow(io).raw.nanoseconds));
}

pub const Listing = struct {
    zig_version: []const u8,
    /// Every test in the binary, in its order; a test's position is the
    /// index the protocol runs it by.
    names: []const []const u8,
};

pub const ListError = error{ListFailed} || Allocator.Error;

/// Starts the binary once and asks which tests it has. On `error.ListFailed`,
/// `diagnostic` says why.
pub fn list(arena: Allocator, gpa: Allocator, io: Io, launch: Launch, diagnostic: *[]const u8) ListError!Listing {
    var session: Session = undefined;
    session.start(gpa, io, launch) catch |err| {
        diagnostic.* = try std.fmt.allocPrint(arena, "unable to start {s}: {t}", .{ launch.argv[0], err });
        return error.ListFailed;
    };

    var zig_version: []const u8 = "";
    session.client.serveBodylessMessage(.query_test_metadata) catch {};
    const since: Timestamp = .now(io, .awake);
    while (true) {
        const message = session.receive(.{ .deadline = since.addDuration(duration(answer_ns)) }) catch |err| {
            const said = try tail(arena, session.stderr().buffered());
            switch (err) {
                error.EndOfStream => {
                    const term = session.reap();
                    diagnostic.* = try std.fmt.allocPrint(
                        arena,
                        "{s} {f} before it listed its tests. Is it a Zig test binary?{s}{s}",
                        .{ launch.argv[0], fmtTerm(term), if (said.len > 0) "\n" else "", said },
                    );
                },
                else => {
                    session.kill();
                    diagnostic.* = try std.fmt.allocPrint(
                        arena,
                        "{s} did not list its tests ({t}){s}{s}",
                        .{ launch.argv[0], err, if (said.len > 0) "\n" else "", said },
                    );
                },
            }
            return error.ListFailed;
        };
        switch (message.tag) {
            .zig_version => zig_version = try arena.dupe(u8, message.body),
            .test_metadata => {
                const names = parseMetadata(arena, message.body) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.Malformed => {
                        session.kill();
                        diagnostic.* = try std.fmt.allocPrint(arena, "{s} sent a test list this zest cannot read", .{launch.argv[0]});
                        return error.ListFailed;
                    },
                };
                session.finish();
                return .{ .zig_version = zig_version, .names = names };
            },
            else => {},
        }
    }
}

/// The test names in a `test_metadata` body.
fn parseMetadata(arena: Allocator, body: []const u8) error{ OutOfMemory, Malformed }![]const []const u8 {
    var reader: Io.Reader = .fixed(body);
    const header = reader.takeStruct(Server.Message.TestMetadata, .little) catch return error.Malformed;
    const offsets = try arena.alloc(u32, header.tests_len);
    for (offsets) |*offset| offset.* = reader.takeInt(u32, .little) catch return error.Malformed;
    // The expected panic messages: unused by the test runner.
    reader.discardAll(@as(usize, header.tests_len) * @sizeOf(u32)) catch return error.Malformed;
    const strings = try arena.dupe(u8, reader.take(header.string_bytes_len) catch return error.Malformed);

    const names = try arena.alloc([]const u8, header.tests_len);
    for (names, offsets) |*name, offset| {
        if (offset >= strings.len) return error.Malformed;
        name.* = std.mem.sliceTo(strings[offset..], 0);
    }
    return names;
}

fn testCount(body: []const u8) ?u32 {
    var reader: Io.Reader = .fixed(body);
    const header = reader.takeStruct(Server.Message.TestMetadata, .little) catch return null;
    return header.tests_len;
}

/// The end of `text`, at most `output_limit` bytes, without the blank lines
/// around it.
fn tail(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, text, "\r\n");
    if (trimmed.len <= output_limit) return arena.dupe(u8, trimmed);
    return std.fmt.allocPrint(arena, "[earlier output left out]\n{s}", .{trimmed[trimmed.len - output_limit ..]});
}

fn fmtTerm(term: ?process.Child.Term) std.fmt.Alt(?process.Child.Term, formatTerm) {
    return .{ .data = term };
}

fn formatTerm(term: ?process.Child.Term, w: *Io.Writer) Io.Writer.Error!void {
    if (term) |t| try t.format(w) else try w.writeAll("ended");
}

/// What every shard of a run shares.
pub const Run = struct {
    /// Long-lived and threadsafe: results keep their output here.
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    launch: Launch,
    names: []const []const u8,
    /// By test index. A shard writes only the entries of its own tests.
    results: []Result,
    /// The longest one test may run. Null: no limit.
    timeout_ns: ?u64 = null,
    /// Keep stderr for tests that pass too.
    keep_output: bool = false,
    /// Called from the shard's task as each result lands.
    reporter: Reporter,

    pub const Reporter = struct {
        context: *anyopaque,
        report: *const fn (context: *anyopaque, index: u32, result: *const Result) void,
    };

    /// Runs `tests` (indexes into `names`, in order) in copies of the binary,
    /// one after another only when one dies. Returns when each has a result.
    pub fn shard(run: *const Run, shard_index: u32, tests: []const u32) void {
        var position: usize = 0;
        while (position < tests.len) position = run.session(shard_index, tests, position);
    }

    /// One process: runs tests from `from` until the list or the process
    /// ends. Returns the position of the next test without a result, always
    /// past `from`.
    fn session(run: *const Run, shard_index: u32, tests: []const u32, from: usize) usize {
        const io = run.io;
        var s: Session = undefined;
        s.start(run.gpa, io, run.launch) catch |err| {
            run.abandon(shard_index, tests[from..], "unable to start {s}: {t}", .{ run.launch.argv[0], err });
            return tests.len;
        };

        var position = from;
        var listed = false;
        // When the binary was last asked for something, and when it said the
        // test began.
        var asked: Timestamp = .now(io, .awake);
        var began: ?Timestamp = null;

        var sent = s.client.serveBodylessMessage(.query_test_metadata);
        while (true) {
            const message_or_error = if (sent) |_| s.receive(run.deadline(asked, began)) else |_| error.EndOfStream;
            const message = message_or_error catch |err| {
                const nanoseconds = elapsed(io, began orelse asked);
                const said = tail(run.arena, s.stderr().buffered()) catch "";
                switch (err) {
                    error.EndOfStream => {
                        const term = s.reap();
                        if (!listed) {
                            run.abandon(shard_index, tests[position..], "the test binary {f} before it listed its tests{s}{s}", .{
                                fmtTerm(term), if (said.len > 0) "\n" else "", said,
                            });
                            return tests.len;
                        }
                        run.record(shard_index, tests[position], .{
                            .status = .crash,
                            .nanoseconds = nanoseconds,
                            .output = std.fmt.allocPrint(run.arena, "{s}{s}the test binary {f}", .{
                                said, if (said.len > 0) "\n" else "", fmtTerm(term),
                            }) catch said,
                        });
                        return position + 1;
                    },
                    error.Timeout => {
                        s.kill();
                        if (!listed or began == null) {
                            run.abandon(shard_index, tests[position..], "the test binary did not answer for {d} s{s}{s}", .{
                                nanoseconds / std.time.ns_per_s, if (said.len > 0) "\n" else "", said,
                            });
                            return tests.len;
                        }
                        run.record(shard_index, tests[position], .{
                            .status = .timeout,
                            .nanoseconds = nanoseconds,
                            .output = said,
                        });
                        return position + 1;
                    },
                    else => {
                        s.kill();
                        run.abandon(shard_index, tests[position..], "lost the test binary: {t}", .{err});
                        return tests.len;
                    },
                }
            };

            switch (message.tag) {
                .test_metadata => {
                    const count = testCount(message.body);
                    if (count == null or count.? != run.names.len) {
                        s.kill();
                        run.abandon(shard_index, tests[position..], "the test binary listed {?d} tests, then {d}", .{ count, run.names.len });
                        return tests.len;
                    }
                    listed = true;
                    asked = .now(io, .awake);
                    sent = s.client.serveRunTest(tests[position]);
                },
                .test_started => began = .now(io, .awake),
                .test_results => {
                    var reader: Io.Reader = .fixed(message.body);
                    const answer = reader.takeStruct(Server.Message.TestResults, .little) catch {
                        s.kill();
                        run.abandon(shard_index, tests[position..], "the test binary sent a result this zest cannot read", .{});
                        return tests.len;
                    };
                    if (!listed or answer.index != tests[position]) {
                        s.kill();
                        run.abandon(shard_index, tests[position..], "the test binary answered for test {d}, not the one asked for", .{answer.index});
                        return tests.len;
                    }

                    const leaks = answer.flags.leak_count;
                    const log_errors = answer.flags.log_err_count;
                    const status: Status = switch (answer.flags.status) {
                        .pass => if (leaks > 0 or log_errors > 0) .fail else .pass,
                        .fail => .fail,
                        .skip => .skip,
                    };
                    s.drainStderr();
                    const stderr = s.stderr();
                    const output = if (status.failed() or run.keep_output) tail(run.arena, stderr.buffered()) catch "" else "";
                    stderr.tossBuffered();
                    run.record(shard_index, tests[position], .{
                        .status = status,
                        .nanoseconds = elapsed(io, began orelse asked),
                        .leaks = leaks,
                        .log_errors = log_errors,
                        .output = output,
                    });

                    position += 1;
                    if (position == tests.len) {
                        s.finish();
                        return position;
                    }
                    began = null;
                    asked = .now(io, .awake);
                    sent = s.client.serveRunTest(tests[position]);
                },
                else => {},
            }
        }
    }

    fn deadline(run: *const Run, asked: Timestamp, began: ?Timestamp) Io.Timeout {
        if (began) |start| {
            const limit = run.timeout_ns orelse return .none;
            return .{ .deadline = start.addDuration(duration(limit)) };
        }
        return .{ .deadline = asked.addDuration(duration(@max(answer_ns, run.timeout_ns orelse 0))) };
    }

    fn record(run: *const Run, shard_index: u32, index: u32, result: Result) void {
        const slot = &run.results[index];
        slot.* = result;
        slot.shard = shard_index;
        run.reporter.report(run.reporter.context, index, slot);
    }

    /// Gives the rest of a shard's list the same reason for not running.
    fn abandon(run: *const Run, shard_index: u32, tests: []const u32, comptime format: []const u8, args: anytype) void {
        const reason = std.fmt.allocPrint(run.arena, format, args) catch "out of memory";
        for (tests) |index| run.record(shard_index, index, .{ .status = .not_run, .output = reason });
    }
};

const testing = std.testing;

fn metadataBody(gpa: Allocator, names: []const []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    var strings: std.ArrayList(u8) = .empty;
    defer strings.deinit(gpa);
    try strings.append(gpa, 0);
    var offsets: std.ArrayList(u32) = .empty;
    defer offsets.deinit(gpa);
    for (names) |name| {
        try offsets.append(gpa, @intCast(strings.items.len));
        try strings.appendSlice(gpa, name);
        try strings.append(gpa, 0);
    }
    try w.writeStruct(Server.Message.TestMetadata{
        .string_bytes_len = @intCast(strings.items.len),
        .tests_len = @intCast(names.len),
    }, .little);
    for (offsets.items) |offset| try w.writeInt(u32, offset, .little);
    for (offsets.items) |_| try w.writeInt(u32, 0, .little);
    try w.writeAll(strings.items);
    return out.toOwnedSlice();
}

test "parseMetadata reads the names in order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const body = try metadataBody(testing.allocator, &.{ "a.test.one", "b.test.two words", "" });
    defer testing.allocator.free(body);

    const names = try parseMetadata(arena.allocator(), body);
    try testing.expectEqual(3, names.len);
    try testing.expectEqualStrings("a.test.one", names[0]);
    try testing.expectEqualStrings("b.test.two words", names[1]);
    try testing.expectEqualStrings("", names[2]);
    try testing.expectEqual(3, testCount(body).?);
}

test "parseMetadata refuses a body that is cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const body = try metadataBody(testing.allocator, &.{ "a.test.one", "b.test.two" });
    defer testing.allocator.free(body);

    try testing.expectError(error.Malformed, parseMetadata(arena.allocator(), body[0 .. body.len - 15]));
    try testing.expectError(error.Malformed, parseMetadata(arena.allocator(), body[0..3]));
    try testing.expectEqual(null, testCount(body[0..3]));
}

test "tail keeps the end of long output" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("one\ntwo", try tail(a, "\n\none\ntwo\r\n\n"));

    const long = try a.alloc(u8, output_limit + 100);
    @memset(long, 'x');
    long[long.len - 1] = 'y';
    const kept = try tail(a, long);
    try testing.expect(std.mem.startsWith(u8, kept, "[earlier output left out]\n"));
    try testing.expect(std.mem.endsWith(u8, kept, "xy"));
    try testing.expectEqual("[earlier output left out]\n".len + output_limit, kept.len);
}

test "a pass that leaked or logged an error is a failure" {
    try testing.expect(Status.fail.failed());
    try testing.expect(Status.crash.failed());
    try testing.expect(Status.timeout.failed());
    try testing.expect(Status.not_run.failed());
    try testing.expect(!Status.pass.failed());
    try testing.expect(!Status.skip.failed());
}
