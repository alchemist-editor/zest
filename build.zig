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
