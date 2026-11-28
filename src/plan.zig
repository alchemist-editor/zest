//! Which tests a run executes, and how they are spread over shards.
//!
//! Pure: nothing here starts a process or reads a file, so every rule is
//! tested directly.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Test names, as a `--skip` or `--only` file gives them.
pub const NameSet = std.StringHashMapUnmanaged(void);

/// Milliseconds a test took in an earlier run, by name.
pub const Timings = std.StringHashMapUnmanaged(f64);

pub const Selection = struct {
    /// A test runs when its name contains any of these. Empty: every test.
    filters: []const []const u8 = &.{},
    /// When set, a test runs only if this names it.
    only: ?*const NameSet = null,
    /// A test this names does not run, whatever else selects it.
    skip: ?*const NameSet = null,
};

/// Indexes into `names` of the tests to run, in the binary's order.
pub fn choose(arena: Allocator, names: []const []const u8, selection: Selection) Allocator.Error![]u32 {
    var chosen: std.ArrayList(u32) = .empty;
    for (names, 0..) |name, index| {
        if (!matches(name, selection.filters)) continue;
        if (selection.only) |only| if (!only.contains(name)) continue;
        if (selection.skip) |skip| if (skip.contains(name)) continue;
        try chosen.append(arena, @intCast(index));
    }
    return chosen.toOwnedSlice(arena);
}

fn matches(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| {
        if (std.mem.indexOf(u8, name, filter) != null) return true;
    }
    return false;
}

/// The names in `set` that no test has. A list written for another build of
/// the binary shows up here, where it would otherwise select or skip nothing
/// without a word.
pub fn unknown(arena: Allocator, names: []const []const u8, set: *const NameSet) Allocator.Error![]const []const u8 {
    var present: NameSet = .empty;
    try present.ensureTotalCapacity(arena, @intCast(names.len));
    for (names) |name| present.putAssumeCapacity(name, {});

    var missing: std.ArrayList([]const u8) = .empty;
    var it = set.keyIterator();
    while (it.next()) |name| {
        if (!present.contains(name.*)) try missing.append(arena, name.*);
    }
    std.mem.sort([]const u8, missing.items, {}, lessThanString);
    return missing.toOwnedSlice(arena);
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The names a list file holds: one a line, surrounding space dropped, blank
/// lines and lines starting with `#` ignored. The names point into `text`.
pub fn parseNames(arena: Allocator, text: []const u8) Allocator.Error!NameSet {
    var set: NameSet = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        try set.put(arena, line, {});
    }
    return set;
}

pub const Shards = union(enum) {
    /// Half the cores, 1 to 8.
    auto,
    count: usize,
};

/// How many copies of the test binary run at once. Never more than there are
/// tests, and at least one.
pub fn shardCount(shards: Shards, cpu_count: usize, test_count: usize) usize {
    const wanted = switch (shards) {
        .auto => std.math.clamp(cpu_count / 2, 1, 8),
        .count => |n| n,
    };
    return @max(1, @min(wanted, test_count));
}

/// Splits `chosen` into `shards` lists of about equal run time.
///
/// With timings, the longest test goes first, each to the shard with the
/// least time so far; a test with no timing counts as the median of those
/// that have one. Without any, tests are dealt round robin. Every list keeps
/// the binary's order.
pub fn partition(
    arena: Allocator,
    names: []const []const u8,
    chosen: []const u32,
    shards: usize,
    timings: ?*const Timings,
) Allocator.Error![]const []const u32 {
    std.debug.assert(shards >= 1);
    const lists = try arena.alloc(std.ArrayList(u32), shards);
    for (lists) |*list| list.* = .empty;

    const costs = try arena.alloc(f64, chosen.len);
    const median = try medianOfKnown(arena, names, chosen, timings);

    if (shards == 1 or median == null) {
        for (chosen, 0..) |index, position| try lists[position % shards].append(arena, index);
    } else {
        for (chosen, costs) |index, *cost| cost.* = known(timings, names[index]) orelse median.?;

        const order = try arena.alloc(u32, chosen.len);
        for (order, 0..) |*slot, position| slot.* = @intCast(position);
        std.mem.sort(u32, order, @as([]const f64, costs), longestFirst);

        const load = try arena.alloc(f64, shards);
        @memset(load, 0);
        for (order) |position| {
            var least: usize = 0;
            for (load, 0..) |time, shard| {
                if (time < load[least]) least = shard;
            }
            try lists[least].append(arena, chosen[position]);
            load[least] += costs[position];
        }
        for (lists) |*list| std.mem.sort(u32, list.items, {}, std.sort.asc(u32));
    }

    const result = try arena.alloc([]const u32, shards);
    for (result, lists) |*slot, *list| slot.* = try list.toOwnedSlice(arena);
    return result;
}

/// A usable timing: finite and not negative.
fn known(timings: ?*const Timings, name: []const u8) ?f64 {
    const ms = (timings orelse return null).get(name) orelse return null;
    if (!std.math.isFinite(ms) or ms < 0) return null;
    return ms;
}

fn medianOfKnown(arena: Allocator, names: []const []const u8, chosen: []const u32, timings: ?*const Timings) Allocator.Error!?f64 {
    var values: std.ArrayList(f64) = .empty;
    for (chosen) |index| {
        if (known(timings, names[index])) |ms| try values.append(arena, ms);
    }
    if (values.items.len == 0) return null;
    std.mem.sort(f64, values.items, {}, std.sort.asc(f64));
    return values.items[values.items.len / 2];
}

/// Positions into `chosen`, longest first; ties keep the binary's order.
fn longestFirst(costs: []const f64, a: u32, b: u32) bool {
    if (costs[a] != costs[b]) return costs[a] > costs[b];
    return a < b;
}

const testing = std.testing;

fn expectLists(expected: []const []const u32, actual: []const []const u32) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualSlices(u32, want, got);
}

test "choose runs every test without a selection" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const names: []const []const u8 = &.{ "a.one", "a.two", "b.one" };
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, try choose(arena.allocator(), names, .{}));
}

test "choose keeps a test any filter matches" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const names: []const []const u8 = &.{ "a.one", "a.two", "b.one", "c.three" };
    const chosen = try choose(arena.allocator(), names, .{ .filters = &.{ "two", "b." } });
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, chosen);
}

test "choose applies only, then skip, on top of the filters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names: []const []const u8 = &.{ "a.one", "a.two", "b.one", "b.two" };
    const only = try parseNames(a, "a.one\na.two\nb.two\n");
    const skip = try parseNames(a, "a.two\n");

    try testing.expectEqualSlices(u32, &.{ 0, 1, 3 }, try choose(a, names, .{ .only = &only }));
    try testing.expectEqualSlices(u32, &.{ 0, 3 }, try choose(a, names, .{ .only = &only, .skip = &skip }));
    try testing.expectEqualSlices(u32, &.{3}, try choose(a, names, .{ .filters = &.{"two"}, .only = &only, .skip = &skip }));
}

test "an empty only list selects nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const only: NameSet = .empty;
    const chosen = try choose(arena.allocator(), &.{ "a", "b" }, .{ .only = &only });
    try testing.expectEqual(0, chosen.len);
}

test "parseNames drops blank lines, comments, space and carriage returns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const set = try parseNames(arena.allocator(), "# written by a script\r\n\r\n  a.test.one  \r\nb.test.two with spaces\n\n");
    try testing.expectEqual(2, set.count());
    try testing.expect(set.contains("a.test.one"));
    try testing.expect(set.contains("b.test.two with spaces"));
}

test "unknown reports the listed names no test has, sorted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try parseNames(a, "b.one\nz.gone\na.gone\n");
    const missing = try unknown(a, &.{ "a.one", "b.one" }, &set);
    try testing.expectEqual(2, missing.len);
    try testing.expectEqualStrings("a.gone", missing[0]);
    try testing.expectEqualStrings("z.gone", missing[1]);
}

test "shardCount clamps auto to half the cores, 1 to 8, and to the tests" {
    try testing.expectEqual(1, shardCount(.auto, 1, 100));
    try testing.expectEqual(4, shardCount(.auto, 8, 100));
    try testing.expectEqual(8, shardCount(.auto, 64, 100));
    try testing.expectEqual(3, shardCount(.auto, 64, 3));
    try testing.expectEqual(6, shardCount(.{ .count = 6 }, 2, 100));
    try testing.expectEqual(2, shardCount(.{ .count = 6 }, 2, 2));
    try testing.expectEqual(1, shardCount(.{ .count = 6 }, 2, 0));
    try testing.expectEqual(1, shardCount(.{ .count = 0 }, 2, 10));
}

test "partition deals round robin without timings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const names: []const []const u8 = &.{ "a", "b", "c", "d", "e" };
    const lists = try partition(arena.allocator(), names, &.{ 0, 1, 2, 3, 4 }, 2, null);
    try expectLists(&.{ &.{ 0, 2, 4 }, &.{ 1, 3 } }, lists);
}

test "partition puts the longest tests on different shards" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names: []const []const u8 = &.{ "small1", "huge", "small2", "big", "small3" };
    var timings: Timings = .empty;
    try timings.put(a, "small1", 10);
    try timings.put(a, "huge", 1000);
    try timings.put(a, "small2", 10);
    try timings.put(a, "big", 900);
    try timings.put(a, "small3", 10);

    // huge to shard 0, big to shard 1, then the small ones to the lighter
    // shard: 1 (910), 1 (920), 1 (930).
    const lists = try partition(a, names, &.{ 0, 1, 2, 3, 4 }, 2, &timings);
    try expectLists(&.{ &.{1}, &.{ 0, 2, 3, 4 } }, lists);
}

test "partition counts a test without a timing as the median" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names: []const []const u8 = &.{ "new", "slow", "mid", "fast" };
    var timings: Timings = .empty;
    try timings.put(a, "slow", 100);
    try timings.put(a, "mid", 50);
    try timings.put(a, "fast", 1);
    try timings.put(a, "not a number", std.math.nan(f64));

    // Costs: new 50 (the median of 1, 50, 100), slow 100, mid 50, fast 1.
    // slow to shard 0; new (50, earlier in the binary) to 1; mid to 1 (50 <
    // 100), making it 100; fast to shard 0 on the tie.
    const lists = try partition(a, names, &.{ 0, 1, 2, 3 }, 2, &timings);
    try expectLists(&.{ &.{ 1, 3 }, &.{ 0, 2 } }, lists);
}

test "partition with one shard keeps every test in order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var timings: Timings = .empty;
    try timings.put(a, "b", 500);
    const lists = try partition(a, &.{ "a", "b", "c" }, &.{ 0, 1, 2 }, 1, &timings);
    try expectLists(&.{&.{ 0, 1, 2 }}, lists);
}

test "partition leaves a shard empty rather than invent a test" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const lists = try partition(arena.allocator(), &.{ "a", "b" }, &.{1}, 3, null);
    try expectLists(&.{ &.{1}, &.{}, &.{} }, lists);
}
