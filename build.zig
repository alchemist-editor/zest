const std = @import("std");

const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addOptions("build_options", options);

    const exe = b.addExecutable(.{ .name = "zest", .root_module = root });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run zest").dependOn(&run.step);

    const test_step = b.step("test", "Run zest's unit tests, then zest against the fixture test binary");
    const unit_tests = b.addTest(.{ .name = "zest-test", .root_module = root });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    const fixture = b.addTest(.{
        .name = "fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/fixture.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    addFixtureRuns(b, test_step, exe, fixture);
    addSelectionRuns(b, test_step, exe, fixture);
    addWholeRun(b, test_step, exe, unit_tests);
}

/// What `addRun` takes: `zest run`'s options, with paths as a build script
/// has them.
pub const RunOptions = struct {
    /// The name zest has in the caller's `build.zig.zon`.
    dependency: []const u8 = "zest",
    /// How zest itself is built. Its tests are built as the caller made them.
    optimize: std.builtin.OptimizeMode = .ReleaseSafe,

    /// Only tests whose name contains one of these.
    filters: []const []const u8 = &.{},
    /// Lists of test names, one a line: only these tests, and not these.
    only: []const std.Build.LazyPath = &.{},
    skip: []const std.Build.LazyPath = &.{},

    shards: Shards = .{ .count = 1 },
    timeout_seconds: ?f64 = null,
    seed: ?u32 = null,
    quiet: bool = false,
    show_output: bool = false,
    slowest: ?usize = null,
    /// Where the test binary runs, for tests that read files by a path
    /// relative to somewhere else, such as a repository's root above this
    /// build root. Default: the caller's build root. zest itself stays in
    /// the build root, so the paths below do not move with it.
    cwd: ?std.Build.LazyPath = null,

    /// Files zest writes, and for `timings` reads first. Each is a path
    /// relative to the caller's build root, where the run starts.
    timings: ?[]const u8 = null,
    report: ?[]const u8 = null,
    junit: ?[]const u8 = null,
    ctrf: ?[]const u8 = null,
    stamp: ?Stamp = null,

    /// Arguments for the test binary itself.
    binary_args: []const []const u8 = &.{},
    /// Whether `zig build STEP -- --filter parser` reaches zest.
    passthru: bool = true,

    pub const Shards = union(enum) {
        count: usize,
        /// Half the cores, 1 to 8.
        auto,
    };

    /// Written when every test of the binary ran and passed. Its paths are
    /// relative to the caller's build root unless `root` says otherwise.
    pub const Stamp = struct {
        path: []const u8,
        /// What else the result depends on: the compiler, the target, the
        /// build's options. `zest fresh` is asked with the same one.
        key: []const u8 = "",
        /// Files and directories the tests read when they run, relative to
        /// the build root.
        also: []const []const u8 = &.{},
        /// The directory recorded paths are relative to, for a build root
        /// that is not the repository's.
        root: ?std.Build.LazyPath = null,
    };
};

/// For a `build.zig` that has zest as a dependency: a step that runs
/// `tests`, an `addTest` artifact, through zest. It runs every time it is
/// asked for, in the caller's build root.
///
///     const zest = @import("zest");
///     const run = zest.addRun(b, tests, .{ .shards = .auto });
///     b.step("zest", "Run the tests through zest").dependOn(&run.step);
pub fn addRun(b: *std.Build, tests: *std.Build.Step.Compile, options: RunOptions) *std.Build.Step.Run {
    const run = b.addRunArtifact(artifact(b, options));
    // What it prints is the point, and the files it writes are not outputs
    // the build knows of: never a cached step.
    run.has_side_effects = true;
    run.setCwd(b.path("."));
    run.setName(b.fmt("zest run {s}", .{tests.name}));

    run.addArg("run");
    run.addArtifactArg(tests);
    for (options.filters) |filter| run.addArgs(&.{ "--filter", filter });
    for (options.only) |list| run.addPrefixedFileArg("--only=", list);
    for (options.skip) |list| run.addPrefixedFileArg("--skip=", list);
    switch (options.shards) {
        .count => |count| if (count != 1) run.addArgs(&.{ "--shards", b.fmt("{d}", .{count}) }),
        .auto => run.addArgs(&.{ "--shards", "auto" }),
    }
    if (options.timeout_seconds) |seconds| run.addArgs(&.{ "--timeout", b.fmt("{d}", .{seconds}) });
    if (options.seed) |seed| run.addArgs(&.{ "--seed", b.fmt("{d}", .{seed}) });
    if (options.quiet) run.addArg("--quiet");
    if (options.show_output) run.addArg("--show-output");
    if (options.slowest) |slowest| run.addArgs(&.{ "--slowest", b.fmt("{d}", .{slowest}) });
    if (options.cwd) |directory| run.addPrefixedDirectoryArg("--cwd=", directory);
    if (options.timings) |path| run.addArgs(&.{ "--timings", path });
    if (options.report) |path| run.addArgs(&.{ "--report", path });
    if (options.junit) |path| run.addArgs(&.{ "--junit", path });
    if (options.ctrf) |path| run.addArgs(&.{ "--ctrf", path });
    if (options.stamp) |stamp| {
        run.addArgs(&.{ "--stamp", stamp.path, "--key", stamp.key });
        for (stamp.also) |path| run.addArgs(&.{ "--also", path });
        run.addPrefixedDirectoryArg("--build-root=", b.path("."));
        run.addPrefixedDirectoryArg("--root=", stamp.root orelse b.path("."));
    }
    if (options.passthru) run.addPassthruArgs();
    if (options.binary_args.len > 0) {
        run.addArg("--");
        run.addArgs(options.binary_args);
    }
    return run;
}

/// The zest executable of the caller's dependency, for a step `addRun` does
/// not cover: `zest fresh`, or installing it beside the caller's own.
pub fn artifact(b: *std.Build, options: RunOptions) *std.Build.Step.Compile {
    return b.dependency(options.dependency, .{ .optimize = options.optimize }).artifact("zest");
}

/// Runs the built zest against `test/fixture.zig`, a test binary whose tests
/// fail, leak, crash and hang on purpose, and checks what zest prints and
/// how it exits.
fn addFixtureRuns(b: *std.Build, test_step: *std.Build.Step, exe: *std.Build.Step.Compile, fixture: *std.Build.Step.Compile) void {
    const lists = b.addWriteFiles();
    const hangs = lists.add("hangs.txt",
        \\# Never returns.
        \\fixture.test.hangs
        \\
    );
    const well_behaved = lists.add("well-behaved.txt",
        \\fixture.test.passes
        \\fixture.test.skips
        \\fixture.test.writes to stderr and passes
        \\fixture.test.takes 60 ms
        \\fixture.test.runs after the crash
        \\
    );
    const stale = lists.add("stale.txt",
        \\fixture.test.passes
        \\fixture.test.removed last week
        \\
    );

    {
        const list = fixtureRun(b, test_step, exe, fixture, "list");
        list.addPrefixedFileArg("--skip=", hangs);
        list.addArgs(&.{ "--filter", "after", "--filter", "fail" });
        list.expectStdOutEqual(
            \\fixture.test.fails
            \\fixture.test.runs after the crash
            \\fixture.test.runs after the hang
            \\
        );
    }
    {
        // Every well-behaved test, over two shards: a clean run exits 0.
        const clean = fixtureRun(b, test_step, exe, fixture, "run");
        clean.addPrefixedFileArg("--only=", well_behaved);
        clean.addArgs(&.{ "--shards", "2", "--show-output" });
        clean.expectStdOutMatch("5 of 11 tests");
        clean.expectStdOutMatch(", 2 shards\n");
        clean.expectStdOutMatch("a note from a passing test\n");
        clean.expectStdOutMatch("\n4 passed, 1 skipped in ");
    }
    {
        // Everything but the hang. The crash costs one result: the test
        // after it still runs, in a new process.
        const rough = fixtureRun(b, test_step, exe, fixture, "run");
        rough.addPrefixedFileArg("--skip=", hangs);
        rough.addArgs(&.{ "--slowest", "0" });
        rough.expectExitCode(1);
        rough.expectStdOutMatch("expected 5, found 4\n");
        rough.expectStdOutMatch("fixture.test.leaks  (leaked 1)");
        rough.expectStdOutMatch("fixture.test.logs an error  (logged 1 error)\n");
        rough.expectStdOutMatch("about to go down\nthe test binary exited with code 3\n");
        rough.expectStdOutMatch(
            \\
            \\Failed:
            \\  FAIL     fixture.test.fails
            \\  FAIL     fixture.test.leaks
            \\  FAIL     fixture.test.logs an error
            \\  CRASH    fixture.test.crashes
            \\
            \\5 passed, 3 failed, 1 crashed, 1 skipped in
        );
    }
    {
        // A test past the timeout is stopped and the next one runs.
        const slow = fixtureRun(b, test_step, exe, fixture, "run");
        slow.addArgs(&.{ "--filter", "hang", "--timeout", "0.3", "--quiet" });
        slow.expectExitCode(1);
        slow.expectStdOutMatch("TIMEOUT ");
        slow.expectStdOutMatch("\n1 passed, 1 timed out in ");
    }
    {
        // A list naming a test the binary does not have still runs, and says so.
        const outdated = fixtureRun(b, test_step, exe, fixture, "run");
        outdated.addPrefixedFileArg("--only=", stale);
        outdated.expectExitCode(0);
        outdated.expectStdErrMatch("1 of the 2 names in --only ");
        outdated.expectStdErrMatch("match no test, such as `fixture.test.removed last week`");
        outdated.expectStdOutMatch("\n1 passed in ");
    }
    {
        // A run with a failure writes no stamp, whatever it was asked.
        const failing = fixtureRun(b, test_step, exe, fixture, "run");
        failing.addArgs(&.{ "--filter", "fixture.test.fails", "--quiet", "--stamp", "never-written.stamp.json" });
        failing.expectExitCode(1);
        failing.expectStdErrMatch("zest: note: never-written.stamp.json is not written: not every test passed\n");
    }
    {
        const unreadable = fixtureRun(b, test_step, exe, fixture, "run");
        unreadable.addArgs(&.{ "--skip", "no-such-list.txt" });
        unreadable.expectExitCode(2);
        unreadable.expectStdErrMatch("zest: unable to read --skip no-such-list.txt: FileNotFound\n");
    }
    {
        // zest is not a test binary: it exits without listing any tests.
        const wrong = b.addRunArtifact(exe);
        wrong.addArg("run");
        wrong.addArtifactArg(exe);
        wrong.expectExitCode(2);
        wrong.expectStdErrMatch("before it listed its tests. Is it a Zig test binary?");
        test_step.dependOn(&wrong.step);
    }
}

/// Runs the built zest's `inputs`, `stamp` and `fresh` on what this build
/// made, in the cache this build is using: the fixture binary came from one
/// file of ours, and zest from its sources.
fn addSelectionRuns(b: *std.Build, test_step: *std.Build.Step, exe: *std.Build.Step.Compile, fixture: *std.Build.Step.Compile) void {
    {
        const inputs = fixtureRun(b, test_step, exe, fixture, "inputs");
        addRoots(b, inputs);
        inputs.expectStdOutEqual("test/fixture.zig\n");
    }
    {
        const inputs = b.addRunArtifact(exe);
        inputs.addArg("inputs");
        inputs.addArtifactArg(exe);
        addRoots(b, inputs);
        inputs.expectStdOutMatch("src/main.zig\n");
        inputs.expectStdOutMatch("src/manifest.zig\n");
        inputs.expectStdOutMatch("src/select.zig\n");
        test_step.dependOn(&inputs.step);
    }

    // The stamp also holds the build script and the package file, which the
    // step that writes it does not otherwise know it reads.
    const record = fixtureRun(b, test_step, exe, fixture, "stamp");
    addRoots(b, record);
    record.addArgs(&.{ "--key", "the key" });
    const stamp = record.addPrefixedOutputFileArg("--out=", "fixture.stamp.json");
    record.addFileInput(b.path("build.zig"));
    record.addFileInput(b.path("build.zig.zon"));
    record.expectStdOutMatch(" records the 3 files behind ");
    {
        const fresh = freshRun(b, test_step, exe, stamp);
        fresh.addArg("--root");
        fresh.addDirectoryArg(b.path("."));
        fresh.addArgs(&.{ "--key", "the key" });
        fresh.expectStdOutMatch("zest: fresh: the 3 files in ");
    }
    {
        // What it was written for is part of the question.
        const other_key = freshRun(b, test_step, exe, stamp);
        other_key.addArg("--root");
        other_key.addDirectoryArg(b.path("."));
        other_key.addArgs(&.{ "--key", "another" });
        other_key.expectExitCode(1);
        other_key.expectStdOutMatch(" was written for `the key`, and this is `another`\n");
    }
    {
        // Asked about another directory, none of its files are there.
        const elsewhere = freshRun(b, test_step, exe, stamp);
        elsewhere.addArg("--root");
        elsewhere.addDirectoryArg(b.path("src"));
        elsewhere.expectExitCode(1);
        elsewhere.expectStdOutMatch("zest: stale: none of the 3 files in ");
    }
    {
        const missing = b.addRunArtifact(exe);
        missing.addArgs(&.{ "fresh", "no-such-stamp.json" });
        missing.expectExitCode(1);
        missing.expectStdOutEqual("zest: stale: there is no stamp at no-such-stamp.json\n");
        test_step.dependOn(&missing.step);
    }
}

/// Runs zest's own unit tests through the built zest, all of them: the one
/// run here that may write a stamp. Checks the stamp and the JUnit file it
/// leaves, and that a run of some tests, or one with a failure, leaves none.
fn addWholeRun(b: *std.Build, test_step: *std.Build.Step, exe: *std.Build.Step.Compile, unit_tests: *std.Build.Step.Compile) void {
    const whole = b.addRunArtifact(exe);
    whole.addArg("run");
    whole.addArtifactArg(unit_tests);
    addRoots(b, whole);
    whole.setCwd(b.path("."));
    whole.addArgs(&.{ "--quiet", "--key", "the key" });
    const stamp = whole.addPrefixedOutputFileArg("--stamp=", "zest-test.stamp.json");
    const junit = whole.addPrefixedOutputFileArg("--junit=", "zest-test.xml");
    const ctrf = whole.addPrefixedOutputFileArg("--ctrf=", "zest-test.ctrf.json");
    whole.addFileInput(b.path("build.zig"));
    whole.addFileInput(b.path("build.zig.zon"));
    // A system that cannot make a link skips the test that needs one.
    whole.expectStdOutMatch(" passed");
    whole.expectStdOutMatch(" records the ");
    whole.expectStdOutMatch(" files behind ");
    test_step.dependOn(&whole.step);
    {
        const fresh = freshRun(b, test_step, exe, stamp);
        fresh.addArg("--root");
        fresh.addDirectoryArg(b.path("."));
        fresh.addArgs(&.{ "--key", "the key" });
        fresh.expectStdOutMatch("zest: fresh: the ");
    }
    test_step.dependOn(&b.addCheckFile(junit, .{ .expected_matches = &.{
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites name=\"zest-test\" tests=\"",
        "\" failures=\"0\" errors=\"0\" skipped=\"",
        "<testcase classname=\"junit\" name=\"a long message is cut between characters\" time=\"",
        "</testsuite>\n</testsuites>\n",
    } }).step);
    test_step.dependOn(&b.addCheckFile(ctrf, .{ .expected_matches = &.{
        "{\"reportFormat\":\"CTRF\",\"specVersion\":\"0.3.0\",\"generatedBy\":\"zest\",\"results\":{\n",
        "\"failed\":0,\"skipped\":",
        "{\"name\":\"output is one string per line\",\"testId\":\"ctrf.test.output is one string per line\",\"status\":\"passed\"",
        "\"suite\":[\"zest-test\",\"ctrf\"]",
    } }).step);

    {
        // Some of the tests: their passing says nothing about the rest.
        const part = b.addRunArtifact(exe);
        part.addArg("run");
        part.addArtifactArg(unit_tests);
        part.setCwd(b.path("."));
        part.addArgs(&.{ "--quiet", "--filter", "junit.test.", "--stamp", "never-written.stamp.json" });
        part.expectStdErrMatch("zest: note: never-written.stamp.json is not written: this run had ");
        part.expectStdErrMatch(" tests, and a stamp speaks for all of them\n");
        part.expectStdOutMatch(" passed in ");
        test_step.dependOn(&part.step);
    }
}

/// Says where this build ran and what paths are relative to, so the checks
/// do not depend on where `zig build` was started or where its cache is.
fn addRoots(b: *std.Build, run: *std.Build.Step.Run) void {
    run.addArg("--build-root");
    run.addDirectoryArg(b.path("."));
    run.addArg("--root");
    run.addDirectoryArg(b.path("."));
}

fn freshRun(
    b: *std.Build,
    test_step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    stamp: std.Build.LazyPath,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.addArg("fresh");
    run.addFileArg(stamp);
    test_step.dependOn(&run.step);
    return run;
}

fn fixtureRun(
    b: *std.Build,
    test_step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    fixture: *std.Build.Step.Compile,
    command: []const u8,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.addArg(command);
    run.addArtifactArg(fixture);
    test_step.dependOn(&run.step);
    return run;
}
