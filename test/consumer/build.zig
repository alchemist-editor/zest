//! A project that uses zest the way its README says to: as a dependency,
//! through `zest.addRun`. CI builds its `zest` step on every system, which
//! is what checks the helper in zest's `build.zig`.

const std = @import("std");

const zest = @import("zest");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const tests = b.addTest(.{
        .name = "consumer-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });

    const key = "consumer, Debug";
    const run = zest.addRun(b, tests, .{
        // A Debug zest builds in a fraction of the time, and this is a check
        // of the helper, not of speed.
        .optimize = .Debug,
        .shards = .{ .count = 2 },
        .timeout_seconds = 30,
        .skip = &.{b.path("not-here.txt")},
        // The tests read their file from here; what zest writes below still
        // lands in this build root.
        .cwd = b.path("data"),
        .timings = "zig-out/zest/timings.json",
        .report = "zig-out/zest/results.json",
        .junit = "zig-out/zest/results.xml",
        .stamp = .{ .path = "zig-out/zest/consumer-test.stamp.json", .key = key, .also = &.{"data"} },
    });

    // What the run left behind, in this build root: a stamp that is fresh,
    // and a results file with the tests in it.
    const fresh = b.addRunArtifact(zest.artifact(b, .{ .optimize = .Debug }));
    fresh.setCwd(b.path("."));
    fresh.addArgs(&.{ "fresh", "zig-out/zest/consumer-test.stamp.json", "--key", key });
    fresh.expectStdOutMatch("zest: fresh: the 5 files in ");
    fresh.step.dependOn(&run.step);

    const results = b.addCheckFile(b.path("zig-out/zest/results.xml"), .{ .expected_matches = &.{
        "<testsuite name=\"consumer-test\" tests=\"4\" failures=\"0\" errors=\"0\" skipped=\"0\" ",
        "<testcase classname=\"root\" name=\"reads the greeting beside it\" ",
        "<testcase classname=\"words\" name=\"counts words\" ",
    } });
    results.step.dependOn(&run.step);

    const step = b.step("zest", "Run the tests through zest, then check what it wrote");
    step.dependOn(&fresh.step);
    step.dependOn(&results.step);
}
