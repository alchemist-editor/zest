//! Zig's cache manifests: the record, beside every output in a cache
//! directory, of the files that output was made from. Reads no file.
//!
//! A cache directory holds outputs in `o/<digest>/` and manifests in
//! `h/<name>`. A manifest's name is the hash of how its output was asked
//! for (the command and its options); its body lists every file read on the
//! way, each with a digest of its contents. The output's digest is the hash
//! of the name and then of each file's digest, so from a path such as
//! `.zig-cache/o/7c376d…/my-tests` the manifest that describes the binary
//! can be found exactly: it is the one whose name and entries hash to
//! `7c376d…`.
//!
//! The layout of an entry is `std.Build.Cache.Manifest.File`, so a zest
//! built with one Zig reads the manifests that Zig writes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cache = std.Build.Cache;
const Header = Cache.Manifest.File;

pub const Digest = Cache.BinDigest;
pub const Hex = Cache.HexDigest;

/// What an entry's path is relative to. `zig` and the build runner register
/// their directories in this order (`lib/compiler/Maker.zig`); the compiler
/// adds the directory it was started in.
pub const Prefix = enum(u6) {
    /// No directory: the path is absolute.
    absolute = 0,
    zig_lib = 1,
    /// The cache directory the manifest is in.
    local_cache = 2,
    global_cache = 3,
    /// Where the compiler ran. Under `zig build` that is the build root.
    working_dir = 4,
    _,
};

pub const Entry = struct {
    prefix: Prefix,
    /// In the separators of the system that wrote the manifest.
    path: []const u8,
    /// Of the file's contents, as `contentDigest` makes it, unless
    /// `metadata_only` or `is_directory`.
    digest: Digest,
    size: u64,
    /// The digest is of the directory's listing.
    is_directory: bool,
    /// The digest is of the file's size, inode and time, not its contents.
    metadata_only: bool,
};

pub const Error = error{InvalidManifest};

/// The entries of a manifest file's bytes, in order.
pub const Iterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(it: *Iterator) Error!?Entry {
        // One zero byte follows the last entry.
        if (it.offset + 1 >= it.bytes.len) return null;
        const path_start = it.offset + @offsetOf(Header, "path_start");
        if (path_start >= it.bytes.len) return error.InvalidManifest;
        const path_end = std.mem.findScalarPos(u8, it.bytes, path_start, 0) orelse return error.InvalidManifest;
        const header = std.mem.bytesAsValue(Header, it.bytes[it.offset..][0..@sizeOf(Header)]);
        const path = it.bytes[path_start..path_end];
        it.offset += Header.sizeOf(path.len);
        return .{
            .prefix = @fromBackingInt(header.flags.prefix),
            .path = path,
            .digest = header.digest,
            .size = header.size,
            .is_directory = header.flags.is_directory,
            .metadata_only = header.flags.metadata_only,
        };
    }
};

/// The digest of the output a manifest describes: `o/<this, in hex>/` in the
/// same cache directory holds what was built.
pub fn outputDigest(name: Digest, bytes: []const u8) Error!Digest {
    var hasher = Cache.hasher_init;
    hasher.update(&name);
    var it: Iterator = .{ .bytes = bytes };
    while (try it.next()) |entry| hasher.update(&entry.digest);
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

/// The digest Zig's cache gives a file with these contents.
pub fn contentDigest(contents: []const u8) Digest {
    var hasher = Cache.hasher_init;
    hasher.update(contents);
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

pub fn toHex(digest: Digest) Hex {
    return Cache.binToHex(digest);
}

pub fn fromHex(text: []const u8) ?Digest {
    if (text.len != Cache.hex_digest_len) return null;
    var digest: Digest = undefined;
    _ = std.fmt.hexToBytes(&digest, text) catch return null;
    return digest;
}

pub const Location = struct {
    /// The cache directory, as the path spelled it.
    cache_dir: []const u8,
    output: Digest,
};

/// Where in a cache a path such as `.zig-cache/o/<digest>/my-tests` points.
/// Null for a path that is not directly inside a cache's output directory,
/// such as an installed copy.
pub fn locate(path: []const u8) ?Location {
    const name_at = lastSeparator(path) orelse return null;
    const digest_at = lastSeparator(path[0..name_at]) orelse return null;
    const output = fromHex(path[digest_at + 1 .. name_at]) orelse return null;
    const o_at = lastSeparator(path[0..digest_at]);
    const o = path[if (o_at) |at| at + 1 else 0..digest_at];
    if (!std.mem.eql(u8, o, "o")) return null;
    return .{
        .cache_dir = if (o_at) |at| (if (at == 0) path[0..1] else path[0..at]) else ".",
        .output = output,
    };
}

/// For an entry in the local cache such as `o/<digest>/libfoo.a`, the
/// digest: the file is itself an output, with a manifest of its own.
pub fn cachedOutput(entry_path: []const u8) ?Digest {
    if (entry_path.len < 2 + Cache.hex_digest_len + 1) return null;
    if (entry_path[0] != 'o' or !isSeparator(entry_path[1])) return null;
    if (!isSeparator(entry_path[2 + Cache.hex_digest_len])) return null;
    return fromHex(entry_path[2..][0..Cache.hex_digest_len]);
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

fn lastSeparator(path: []const u8) ?usize {
    return std.mem.findLastAny(u8, path, "/\\");
}

const testing = std.testing;

pub const TestEntry = struct {
    prefix: Prefix = .working_dir,
    path: []const u8,
    contents: []const u8 = "",
    is_directory: bool = false,
    metadata_only: bool = false,
};

/// A manifest's bytes as Zig would write them, for tests here and elsewhere.
pub fn renderForTest(gpa: Allocator, entries: []const TestEntry) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(gpa);
    for (entries) |entry| {
        const header: Header = .{
            .size = entry.contents.len,
            .inode = 0,
            .mtime = 0,
            .digest = contentDigest(entry.contents),
            .flags = .{
                .is_directory = entry.is_directory,
                .metadata_only = entry.metadata_only,
                .prefix = @backingInt(entry.prefix),
            },
            .path_start = .{},
        };
        const start = bytes.items.len;
        try bytes.appendSlice(gpa, std.mem.asBytes(&header)[0..@offsetOf(Header, "path_start")]);
        try bytes.appendSlice(gpa, entry.path);
        try bytes.appendNTimes(gpa, 0, start + Header.sizeOf(entry.path.len) - bytes.items.len);
    }
    try bytes.append(gpa, 0);
    return bytes.toOwnedSlice(gpa);
}

test "Iterator reads back every entry of a manifest" {
    const bytes = try renderForTest(testing.allocator, &.{
        .{ .path = "src/root.zig", .contents = "const a = 1;" },
        .{ .prefix = .zig_lib, .path = "std/std.zig", .contents = "pub const mem = 1;" },
        .{ .prefix = .absolute, .path = "/work/packages/media/src/root.zig" },
        .{ .prefix = .local_cache, .path = "o/00112233445566778899aabbccddeeff/options.zig", .metadata_only = true },
        .{ .prefix = .absolute, .path = "/work/include", .is_directory = true },
    });
    defer testing.allocator.free(bytes);

    var it: Iterator = .{ .bytes = bytes };
    const first = (try it.next()).?;
    try testing.expectEqual(Prefix.working_dir, first.prefix);
    try testing.expectEqualStrings("src/root.zig", first.path);
    try testing.expectEqual(12, first.size);
    try testing.expectEqualSlices(u8, &contentDigest("const a = 1;"), &first.digest);
    try testing.expect(!first.is_directory and !first.metadata_only);

    try testing.expectEqualStrings("std/std.zig", (try it.next()).?.path);
    try testing.expectEqual(Prefix.absolute, (try it.next()).?.prefix);
    try testing.expect((try it.next()).?.metadata_only);
    try testing.expect((try it.next()).?.is_directory);
    try testing.expectEqual(null, try it.next());
    try testing.expectEqual(null, try it.next());
}

test "Iterator: an empty manifest has no entries, a cut one is invalid" {
    var empty: Iterator = .{ .bytes = &.{0} };
    try testing.expectEqual(null, try empty.next());
    var nothing: Iterator = .{ .bytes = "" };
    try testing.expectEqual(null, try nothing.next());

    const bytes = try renderForTest(testing.allocator, &.{.{ .path = "src/a-long-enough-name.zig" }});
    defer testing.allocator.free(bytes);
    var cut_header: Iterator = .{ .bytes = bytes[0..20] };
    try testing.expectError(error.InvalidManifest, cut_header.next());
    var cut_path: Iterator = .{ .bytes = bytes[0 .. @sizeOf(Header) + 4] };
    try testing.expectError(error.InvalidManifest, cut_path.next());
}

test "outputDigest hashes the name, then each entry's digest" {
    const bytes = try renderForTest(testing.allocator, &.{
        .{ .path = "a.zig", .contents = "a" },
        .{ .path = "b.zig", .contents = "b" },
    });
    defer testing.allocator.free(bytes);
    const name = fromHex("000102030405060708090a0b0c0d0e0f").?;

    var hasher = Cache.hasher_init;
    hasher.update(&name);
    hasher.update(&contentDigest("a"));
    hasher.update(&contentDigest("b"));
    var expected: Digest = undefined;
    hasher.final(&expected);
    try testing.expectEqualSlices(u8, &expected, &(try outputDigest(name, bytes)));

    // The same files under another name are another output.
    const other = fromHex("ff0102030405060708090a0b0c0d0e0f").?;
    try testing.expect(!std.mem.eql(u8, &expected, &(try outputDigest(other, bytes))));
}

test "fromHex takes 32 hex digits and nothing else" {
    const digest = fromHex("7c376d721b4b9d4c869f9d8279ed05a1").?;
    try testing.expectEqualStrings("7c376d721b4b9d4c869f9d8279ed05a1", &toHex(digest));
    try testing.expectEqual(null, fromHex("7c376d72"));
    try testing.expectEqual(null, fromHex("zz376d721b4b9d4c869f9d8279ed05a1"));
    try testing.expectEqual(null, fromHex("timestamp"));
}

test "locate finds the cache and the digest in a binary's path" {
    const hex = "7c376d721b4b9d4c869f9d8279ed05a1";
    const in_cache = locate(".zig-cache/o/" ++ hex ++ "/fixture").?;
    try testing.expectEqualStrings(".zig-cache", in_cache.cache_dir);
    try testing.expectEqualStrings(hex, &toHex(in_cache.output));

    try testing.expectEqualStrings("C:\\work\\.zig-cache", locate("C:\\work\\.zig-cache\\o\\" ++ hex ++ "\\fixture.exe").?.cache_dir);
    try testing.expectEqualStrings("/home/me/.cache/zig", locate("/home/me/.cache/zig/o/" ++ hex ++ "/test").?.cache_dir);
    try testing.expectEqualStrings(".", locate("o/" ++ hex ++ "/test").?.cache_dir);
    try testing.expectEqualStrings("/", locate("/o/" ++ hex ++ "/test").?.cache_dir);

    try testing.expectEqual(null, locate("zig-out/bin/fixture"));
    try testing.expectEqual(null, locate("fixture"));
    try testing.expectEqual(null, locate(".zig-cache/h/" ++ hex ++ "/fixture"));
    try testing.expectEqual(null, locate(".zig-cache/o/" ++ hex));
    try testing.expectEqual(null, locate(".zig-cache/o/short/fixture"));
}

test "cachedOutput reads the digest of an entry that is itself an output" {
    const hex = "00112233445566778899aabbccddeeff";
    try testing.expectEqualStrings(hex, &toHex(cachedOutput("o/" ++ hex ++ "/libfoo.a").?));
    try testing.expectEqualStrings(hex, &toHex(cachedOutput("o\\" ++ hex ++ "\\options.zig").?));
    try testing.expectEqual(null, cachedOutput("o/" ++ hex));
    try testing.expectEqual(null, cachedOutput("tmp/" ++ hex ++ "/x"));
    try testing.expectEqual(null, cachedOutput("b/" ++ hex ++ "/builtin.zig"));
    try testing.expectEqual(null, cachedOutput("o/nothex/x"));
}
