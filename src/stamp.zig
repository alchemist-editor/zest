//! The stamp: the files a test binary was built from and a digest of each,
//! written after its tests passed. While every one of them is as the stamp
//! says, building and running that binary again would give the same result.
//! Reads no file.
//!
//! JSON, a file a line so that two stamps diff well:
//!
//!     {"zest_stamp":1,
//!     "key":"zig 0.17.0, Debug",
//!     "binary":"my-tests",
//!     "output":"7c376d721b4b9d4c869f9d8279ed05a1",
//!     "unchecked":{"zig_lib":699,"packages":0,"generated":2,"directories":0},
//!     "trees":["test/data"],
//!     "files":[
//!     {"path":"build.zig","digest":"0f1e…"},
//!     {"path":"src/root.zig","digest":"93ab…"}
//!     ]}
//!
//! Paths are relative to the root the stamp was written under, with `/`
//! between their parts on every system; a file outside the root keeps its
//! absolute path. Digests are those of Zig's cache (`manifest.contentDigest`).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const version = 1;

pub const File = struct {
    path: []const u8,
    digest: []const u8,
};

/// Inputs of the binary that the stamp does not hold, by count. They change
/// with something the key or another recorded file stands for.
pub const Unchecked = struct {
    /// Files of the Zig lib: the compiler's version.
    zig_lib: u32 = 0,
    /// Files of fetched packages: the hashes in `build.zig.zon`.
    packages: u32 = 0,
    /// Files Zig or a build step generated into the cache from nothing a
    /// manifest names: `builtin.zig` from the target and the mode, an
    /// options file from values in `build.zig`.
    generated: u32 = 0,
    /// Directory listings.
    directories: u32 = 0,
};

pub const Stamp = struct {
    zest_stamp: u32 = version,
    /// What the result depends on besides the files, in the caller's words.
    key: []const u8 = "",
    /// The binary's file name.
    binary: []const u8 = "",
    /// The digest of the binary's directory in the cache it was built in.
    output: []const u8 = "",
    unchecked: Unchecked = .{},
    /// Directories recorded whole: a file added to one makes the stamp stale.
    trees: []const []const u8 = &.{},
    /// Sorted by path, each path once.
    files: []const File = &.{},
};

pub const ParseError = error{NotAStamp} || Allocator.Error;

/// A stamp says it is one and names a file: other JSON, an empty file and
/// a stamp of another version are all `error.NotAStamp`, so that nothing
/// but a stamp can call a binary fresh.
pub fn parse(arena: Allocator, text: []const u8) ParseError!Stamp {
    const Document = struct {
        zest_stamp: ?u32 = null,
        key: []const u8 = "",
        binary: []const u8 = "",
        output: []const u8 = "",
        unchecked: Unchecked = .{},
        trees: []const []const u8 = &.{},
        files: []const File = &.{},
    };
    const document = std.json.parseFromSliceLeaky(Document, arena, text, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.NotAStamp,
    };
    if (document.zest_stamp != version or document.files.len == 0) return error.NotAStamp;
    return .{
        .key = document.key,
        .binary = document.binary,
        .output = document.output,
        .unchecked = document.unchecked,
        .trees = document.trees,
        .files = document.files,
    };
}

pub fn render(arena: Allocator, stamp: Stamp) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write(&out.writer, stamp) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(w: *std.Io.Writer, stamp: Stamp) !void {
    try w.print("{{\"zest_stamp\":{d},\n\"key\":", .{stamp.zest_stamp});
    try std.json.Stringify.value(stamp.key, .{}, w);
    try w.writeAll(",\n\"binary\":");
    try std.json.Stringify.value(stamp.binary, .{}, w);
    try w.writeAll(",\n\"output\":");
    try std.json.Stringify.value(stamp.output, .{}, w);
    try w.writeAll(",\n\"unchecked\":");
    try std.json.Stringify.value(stamp.unchecked, .{}, w);
    try w.writeAll(",\n\"trees\":");
    try std.json.Stringify.value(stamp.trees, .{}, w);
    try w.writeAll(",\n\"files\":[");
    for (stamp.files, 0..) |file, index| {
        try w.writeAll(if (index == 0) "\n{\"path\":" else ",\n{\"path\":");
        try std.json.Stringify.value(file.path, .{}, w);
        try w.writeAll(",\"digest\":");
        try std.json.Stringify.value(file.digest, .{}, w);
        try w.writeAll("}");
    }
    try w.writeAll("\n]}\n");
}

/// Sorts files by path and keeps the first of each path.
pub fn sortUnique(files: []File) []File {
    std.mem.sortUnstable(File, files, {}, struct {
        fn lessThan(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    var kept: usize = 0;
    for (files) |file| {
        if (kept > 0 and std.mem.eql(u8, files[kept - 1].path, file.path)) continue;
        files[kept] = file;
        kept += 1;
    }
    return files[0..kept];
}

pub const Change = struct {
    path: []const u8,
    kind: Kind,

    pub const Kind = enum {
        /// The file's contents are not the stamp's.
        changed,
        /// The stamp names a file that is gone.
        missing,
        /// A recorded directory has a file the stamp does not name.
        added,
    };
};

/// What differs between a stamp and the files as they are, sorted by path.
/// Nothing differs: the binary's result still stands.
pub fn changes(
    arena: Allocator,
    stamp: Stamp,
    /// The digest each of `stamp.files` has now; null for one that is gone.
    current: []const ?[]const u8,
    /// Every file now in `stamp.trees`, as the stamp would name it.
    tree_files: []const []const u8,
) Allocator.Error![]Change {
    var found: std.ArrayList(Change) = .empty;
    var recorded: std.StringHashMapUnmanaged(void) = .empty;
    try recorded.ensureTotalCapacity(arena, @intCast(stamp.files.len));
    for (stamp.files, current) |file, now| {
        recorded.putAssumeCapacity(file.path, {});
        const digest = now orelse {
            try found.append(arena, .{ .path = file.path, .kind = .missing });
            continue;
        };
        if (!std.mem.eql(u8, digest, file.digest)) try found.append(arena, .{ .path = file.path, .kind = .changed });
    }
    for (tree_files) |path| {
        if (!recorded.contains(path)) try found.append(arena, .{ .path = path, .kind = .added });
    }
    std.mem.sortUnstable(Change, found.items, {}, struct {
        fn lessThan(_: void, a: Change, b: Change) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    return found.toOwnedSlice(arena);
}

/// How a stamp names the file at `absolute`: relative to `root` when it is
/// under it, with `/` between its parts either way. Both paths are absolute
/// and resolved (`std.fs.path.resolve`).
pub fn name(arena: Allocator, root: []const u8, absolute: []const u8) Allocator.Error!Name {
    const inside = under(root, absolute);
    const text = try arena.dupe(u8, inside orelse absolute);
    if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, text, std.fs.path.sep, '/');
    return .{ .path = text, .inside = inside != null };
}

pub const Name = struct {
    path: []const u8,
    /// Whether the file is under the root, so `path` is relative.
    inside: bool,
};

/// The part of `absolute` below the directory `root`, or null when it is
/// not below it.
fn under(root: []const u8, absolute: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, root, "/\\");
    if (absolute.len <= trimmed.len + 1) return null;
    const same = if (@import("builtin").os.tag == .windows)
        std.ascii.startsWithIgnoreCase(absolute, trimmed)
    else
        std.mem.startsWith(u8, absolute, trimmed);
    if (!same) return null;
    if (!std.fs.path.isSep(absolute[trimmed.len])) return null;
    return absolute[trimmed.len + 1 ..];
}

const testing = std.testing;

const example: Stamp = .{
    .key = "zig 0.17.0, \"Debug\"",
    .binary = "my-tests",
    .output = "7c376d721b4b9d4c869f9d8279ed05a1",
    .unchecked = .{ .zig_lib = 699, .generated = 2 },
    .trees = &.{"test/data"},
    .files = &.{
        .{ .path = "build.zig", .digest = "0f" },
        .{ .path = "src/root.zig", .digest = "93" },
        .{ .path = "test/data/a.txt", .digest = "aa" },
    },
};

test "render writes a file a line and parse reads it back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const text = try render(a, example);
    try testing.expectEqualStrings(
        \\{"zest_stamp":1,
        \\"key":"zig 0.17.0, \"Debug\"",
        \\"binary":"my-tests",
        \\"output":"7c376d721b4b9d4c869f9d8279ed05a1",
        \\"unchecked":{"zig_lib":699,"packages":0,"generated":2,"directories":0},
        \\"trees":["test/data"],
        \\"files":[
        \\{"path":"build.zig","digest":"0f"},
        \\{"path":"src/root.zig","digest":"93"},
        \\{"path":"test/data/a.txt","digest":"aa"}
        \\]}
        \\
    , text);

    const back = try parse(a, text);
    try testing.expectEqualStrings(example.key, back.key);
    try testing.expectEqualStrings("my-tests", back.binary);
    try testing.expectEqual(699, back.unchecked.zig_lib);
    try testing.expectEqual(1, back.trees.len);
    try testing.expectEqual(3, back.files.len);
    try testing.expectEqualStrings("src/root.zig", back.files[1].path);
    try testing.expectEqualStrings("93", back.files[1].digest);
}

test "parse refuses what is not a stamp of this version" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.NotAStamp, parse(a, ""));
    try testing.expectError(error.NotAStamp, parse(a, "{\"tests\":[]"));
    try testing.expectError(error.NotAStamp, parse(a, "{\"zest_stamp\":2,\"files\":[]}"));
    try testing.expectError(error.NotAStamp, parse(a, "{\"zest_stamp\":1,\"files\":[{\"path\":3}]}"));
    // Nothing that names no file can call a binary fresh.
    try testing.expectError(error.NotAStamp, parse(a, "{}"));
    try testing.expectError(error.NotAStamp, parse(a, "{\"files\":[{\"path\":\"a\",\"digest\":\"0f\"}]}"));
    try testing.expectError(error.NotAStamp, parse(a, "{\"zest_stamp\":1,\"files\":[]}"));
    try testing.expectError(error.NotAStamp, parse(a, try render(a, .{})));
    // A field from a later zest is ignored.
    const later = try parse(a, "{\"zest_stamp\":1,\"host\":\"ares\",\"files\":[{\"path\":\"a\",\"digest\":\"0f\"}]}");
    try testing.expectEqual(1, later.files.len);
}

test "sortUnique orders by path and drops repeats" {
    var files = [_]File{
        .{ .path = "src/b.zig", .digest = "2" },
        .{ .path = "build.zig", .digest = "1" },
        .{ .path = "src/b.zig", .digest = "2" },
        .{ .path = "src/a.zig", .digest = "3" },
    };
    const sorted = sortUnique(&files);
    try testing.expectEqual(3, sorted.len);
    try testing.expectEqualStrings("build.zig", sorted[0].path);
    try testing.expectEqualStrings("src/a.zig", sorted[1].path);
    try testing.expectEqualStrings("src/b.zig", sorted[2].path);
}

test "changes: nothing when every file is as recorded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try changes(arena.allocator(), example, &.{ "0f", "93", "aa" }, &.{"test/data/a.txt"});
    try testing.expectEqual(0, found.len);
}

test "changes names what changed, what is gone and what is new in a tree" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try changes(
        arena.allocator(),
        example,
        &.{ "0f", "94", null },
        &.{ "test/data/new.txt", "test/data/b/deep.txt" },
    );
    try testing.expectEqual(4, found.len);
    try testing.expectEqualStrings("src/root.zig", found[0].path);
    try testing.expectEqual(Change.Kind.changed, found[0].kind);
    try testing.expectEqualStrings("test/data/a.txt", found[1].path);
    try testing.expectEqual(Change.Kind.missing, found[1].kind);
    try testing.expectEqualStrings("test/data/b/deep.txt", found[2].path);
    try testing.expectEqual(Change.Kind.added, found[2].kind);
    try testing.expectEqualStrings("test/data/new.txt", found[3].path);
}

test "name is relative under the root and absolute outside it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    const root = sep ++ "work" ++ sep ++ "app";

    const inside = try name(a, root, root ++ sep ++ "src" ++ sep ++ "root.zig");
    try testing.expect(inside.inside);
    try testing.expectEqualStrings("src/root.zig", inside.path);

    try testing.expect((try name(a, root ++ sep, root ++ sep ++ "build.zig")).inside);

    const sibling = try name(a, root, root ++ "-native" ++ sep ++ "src" ++ sep ++ "root.zig");
    try testing.expect(!sibling.inside);
    try testing.expectEqualStrings("/work/app-native/src/root.zig", sibling.path);

    try testing.expect(!(try name(a, root, sep ++ "usr" ++ sep ++ "include" ++ sep ++ "stdio.h")).inside);
    try testing.expect(!(try name(a, root, root)).inside);
}
