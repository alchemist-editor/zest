//! Selection by test binary: whether a binary has to be built and run again.
//!
//! `inputs` reads, out of the Zig cache a binary was built in, the files it
//! was built from. `stamp` records them and a digest of each once the
//! binary's tests have passed. `fresh` reads a stamp back and says whether
//! any of them changed. Nothing here guesses: the list is the compiler's own
//! record of what it read, and a file counts as changed when its contents
//! do.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("cli.zig");
const manifest = @import("manifest.zig");
const stamp = @import("stamp.zig");

pub const Outcome = enum {
    ok,
    /// `fresh`: something changed, or there is no stamp to compare with.
    stale,
    /// Said why on stderr.
    failed,
};

/// What a command works with: memory, the system, and where it speaks.
pub const Env = struct {
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    /// The command's answer.
    out: *Io.Writer,
    /// Why it could not answer, and notes.
    err: *Io.Writer,

    fn fail(env: Env, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
        try env.err.print("zest: " ++ format ++ "\n", args);
    }
};

/// The largest manifest or stamp read.
const file_limit = 1024 * 1024 * 1024;

/// Directories a recorded tree leaves out: what a build or a checkout puts
/// there is not what the tests read.
const skipped_directories = [_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg" };

/// How many changed files `fresh` names.
const named_changes = 20;

const Input = struct {
    /// As a stamp names it: relative to the root with `/`, or absolute.
    path: []const u8,
    absolute: []const u8,
    inside: bool,
    /// The digest of the contents the binary was built from. Null when the
    /// manifest only holds the file's size and time.
    digest: ?manifest.Digest,
};

const Inputs = struct {
    binary_name: []const u8,
    /// Absolute.
    cache_dir: []const u8,
    build_root: []const u8,
    root: []const u8,
    output: manifest.Digest,
    /// Under the root first, then by path; each file once.
    files: []const Input,
    unchecked: stamp.Unchecked,
};

/// What `source.binary` was built from. Null after saying why it could not
/// be worked out.
fn collect(env: Env, source: cli.Source) !?Inputs {
    const arena = env.arena;
    const io = env.io;
    const cwd = try std.process.currentPathAlloc(io, arena);
    const binary = try std.fs.path.resolveAlloc(arena, &.{ cwd, source.binary });
    const binary_name = std.fs.path.basename(binary);
    const binary_stat = Io.Dir.cwd().statFile(io, binary, .{}) catch |err| {
        try env.fail("unable to read {s}: {t}", .{ source.binary, err });
        return null;
    };

    // The cache, and the binary's directory in it. An installed copy is
    // matched to the cached binary it was copied from, by its bytes.
    var cache_path: []const u8 = undefined;
    var candidates: std.ArrayList(manifest.Digest) = .empty;
    if (manifest.locate(binary)) |location| {
        cache_path = location.cache_dir;
        try candidates.append(arena, location.output);
    } else {
        cache_path = if (source.cache_dir) |dir|
            try std.fs.path.resolveAlloc(arena, &.{ cwd, dir })
        else
            try nearestCache(arena, io, &.{ std.fs.path.dirname(binary) orelse cwd, cwd }) orelse {
                try env.fail(
                    "{s} is not in a Zig cache and there is no .zig-cache above it; pass --cache-dir, the cache it was built in",
                    .{source.binary},
                );
                return null;
            };
    }
    var cache = Io.Dir.cwd().openDir(io, cache_path, .{}) catch |err| {
        try env.fail("unable to open the cache {s}: {t}", .{ cache_path, err });
        return null;
    };
    defer cache.close(io);
    if (candidates.items.len == 0) {
        copiesInCache(arena, io, cache, binary, binary_name, binary_stat.size, &candidates) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                try env.fail("unable to search {s} for {s}: {t}", .{ cache_path, binary_name, err });
                return null;
            },
        };
        if (candidates.items.len == 0) {
            try env.fail(
                "nothing in {s} is the same file as {s}. It was built in another cache (pass --cache-dir), or by `zig test -femit-bin`, which keeps no record",
                .{ cache_path, source.binary },
            );
            return null;
        }
    }

    const build_root = if (source.build_root) |dir|
        try std.fs.path.resolveAlloc(arena, &.{ cwd, dir })
    else if (std.mem.eql(u8, std.fs.path.basename(cache_path), ".zig-cache"))
        std.fs.path.dirname(cache_path) orelse cwd
    else
        cwd;
    const root = if (source.root) |dir| try std.fs.path.resolveAlloc(arena, &.{ cwd, dir }) else cwd;

    var index = readIndex(arena, env.gpa, io, cache, build_root) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            try env.fail("unable to read the manifests in {s}: {t}", .{ cache_path, err });
            return null;
        },
    };
    var output: manifest.Digest = undefined;
    const first: manifest.Digest = for (candidates.items) |candidate| {
        if (index.outputs.get(candidate)) |name| {
            output = candidate;
            break name;
        }
    } else {
        try env.fail(
            "{s} has no record of what {s} was built from. A cache describes the last build of each target only: build it again, then ask",
            .{ cache_path, source.binary },
        );
        return null;
    };

    // The binary's own manifest, then the manifest of every cached output
    // it names: a library it links, a file a build step generated, the tool
    // that generated it. And for a C source, the manifests of its objects,
    // which are where its headers are when the object came from the cache.
    var files: std.StringArrayHashMapUnmanaged(Input) = .empty;
    var unchecked: stamp.Unchecked = .{};
    // Two outputs built from one file name it once each.
    var counted: std.StringHashMapUnmanaged(void) = .empty;
    var relative_to_build_root: std.ArrayList([]const u8) = .empty;
    var seen: std.AutoHashMapUnmanaged(manifest.Digest, void) = .empty;
    var queue: std.ArrayList(manifest.Digest) = .empty;
    try queue.append(arena, first);
    try seen.put(arena, first, {});
    while (queue.pop()) |name| {
        const sub_path = try std.fmt.allocPrint(arena, "h" ++ std.fs.path.sep_str ++ "{s}", .{&manifest.toHex(name)});
        const bytes = cache.readFileAlloc(io, sub_path, arena, .limited(file_limit)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                try env.fail("unable to read {s} in {s}: {t}", .{ sub_path, cache_path, err });
                return null;
            },
        };
        var entries: manifest.Iterator = .{ .bytes = bytes };
        // Read once already, by `readIndex`: an entry that does not parse
        // now is a manifest rewritten in between.
        while (entries.next() catch null) |entry| {
            const absolute = switch (entry.prefix) {
                .absolute => entry.path,
                .working_dir => try std.fs.path.resolveAlloc(arena, &.{ build_root, entry.path }),
                .local_cache => absolute: {
                    if (manifest.cachedOutput(entry.path)) |made| {
                        if (index.outputs.get(made)) |made_by| {
                            if (!(try seen.getOrPut(arena, made_by)).found_existing) try queue.append(arena, made_by);
                            continue;
                        }
                    }
                    break :absolute null;
                },
                .zig_lib, .global_cache, _ => null,
            } orelse {
                const key = try std.fmt.allocPrint(arena, "{d}:{s}", .{ @backingInt(entry.prefix), entry.path });
                if ((try counted.getOrPut(arena, key)).found_existing) continue;
                if (entry.prefix == .zig_lib) {
                    unchecked.zig_lib += 1;
                } else if (entry.prefix != .zig_lib and entry.path.len > 2 and entry.path[0] == 'p' and std.fs.path.isSep(entry.path[1])) {
                    // `p/` in a cache directory is where fetched packages are unpacked.
                    unchecked.packages += 1;
                } else {
                    unchecked.generated += 1;
                }
                continue;
            };
            if (entry.is_directory) {
                if (!(try counted.getOrPut(arena, absolute)).found_existing) unchecked.directories += 1;
                continue;
            }
            const slot = try files.getOrPut(arena, absolute);
            if (slot.found_existing) continue;
            if (entry.prefix == .working_dir) try relative_to_build_root.append(arena, absolute);
            if (index.objects.get(absolute)) |object_manifests| {
                for (object_manifests.items) |object_manifest| {
                    if (!(try seen.getOrPut(arena, object_manifest)).found_existing) try queue.append(arena, object_manifest);
                }
            }
            const name_in_stamp = try stamp.name(arena, root, absolute);
            slot.value_ptr.* = .{
                .path = name_in_stamp.path,
                .absolute = absolute,
                .inside = name_in_stamp.inside,
                .digest = if (entry.metadata_only) null else entry.digest,
            };
        }
    }

    // Paths the compiler recorded relative to where it ran are only right
    // under the right build root.
    if (relative_to_build_root.items.len > 0) {
        const any_there = for (relative_to_build_root.items) |absolute| {
            if (Io.Dir.cwd().access(io, absolute, .{})) |_| break true else |_| {}
        } else false;
        if (!any_there) {
            try env.fail(
                "none of the {d} files {s} was built from are under {s}; pass --build-root, the directory the build ran in",
                .{ relative_to_build_root.items.len, source.binary, build_root },
            );
            return null;
        }
    }

    const sorted = try arena.dupe(Input, files.values());
    std.mem.sortUnstable(Input, sorted, {}, struct {
        fn lessThan(_: void, a: Input, b: Input) bool {
            if (a.inside != b.inside) return a.inside;
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    return .{
        .binary_name = binary_name,
        .cache_dir = cache_path,
        .build_root = build_root,
        .root = root,
        .output = output,
        .files = sorted,
        .unchecked = unchecked,
    };
}

/// The first `.zig-cache` in or above one of `starts`.
fn nearestCache(arena: Allocator, io: Io, starts: []const []const u8) !?[]const u8 {
    for (starts) |start| {
        var dir: ?[]const u8 = start;
        while (dir) |at| : (dir = std.fs.path.dirname(at)) {
            const candidate = try std.fs.path.join(arena, &.{ at, ".zig-cache" });
            if (Io.Dir.cwd().access(io, candidate, .{})) |_| return candidate else |_| {}
        }
    }
    return null;
}

/// The output directories of `cache` that hold the same file as `binary`.
fn copiesInCache(
    arena: Allocator,
    io: Io,
    cache: Io.Dir,
    binary: []const u8,
    binary_name: []const u8,
    binary_size: u64,
    found: *std.ArrayList(manifest.Digest),
) !void {
    var outputs = cache.openDir(io, "o", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer outputs.close(io);
    var binary_digest: ?manifest.Digest = null;
    var it = outputs.iterate();
    while (try it.next(io)) |entry| {
        const output = manifest.fromHex(entry.name) orelse continue;
        const sub_path = try std.fs.path.join(arena, &.{ entry.name, binary_name });
        const stat = outputs.statFile(io, sub_path, .{}) catch continue;
        if (stat.kind != .file or stat.size != binary_size) continue;
        if (binary_digest == null) binary_digest = try hashFile(io, .cwd(), binary);
        const digest = hashFile(io, outputs, sub_path) catch continue;
        if (std.mem.eql(u8, &digest, &binary_digest.?)) try found.append(arena, output);
    }
}

const Index = struct {
    /// For every manifest in the cache, the output it describes: output
    /// digest to manifest name. The only way from an output to its manifest
    /// is to hash each manifest and see.
    outputs: std.AutoHashMapUnmanaged(manifest.Digest, manifest.Digest) = .empty,
    /// For a C source, by absolute path, the manifests of the objects made
    /// from it: the ones that list it first. Zig compiles each C file to an
    /// object with a manifest of its own, the source and then every header
    /// it included. A library's manifest repeats those headers only when
    /// the object was compiled in the same build, not when it came from the
    /// cache, so the object's manifest is where they are sure to be. It may
    /// hold a header only another mode's build includes: one file too many,
    /// never one too few.
    objects: std.StringHashMapUnmanaged(std.ArrayList(manifest.Digest)) = .empty,
};

/// What compiles to an object with headers of its own: C and its relatives,
/// assembly through the preprocessor, Windows resources.
const object_source_extensions = [_][]const u8{ ".c", ".cc", ".cpp", ".cxx", ".c++", ".m", ".mm", ".s", ".rc" };

fn isObjectSource(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    for (object_source_extensions) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    }
    return false;
}

fn readIndex(arena: Allocator, gpa: Allocator, io: Io, cache: Io.Dir, build_root: []const u8) !Index {
    var index: Index = .{};
    var manifests = cache.openDir(io, "h", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return index,
        else => |e| return e,
    };
    defer manifests.close(io);
    var it = manifests.iterate();
    while (try it.next(io)) |entry| {
        const name = manifest.fromHex(entry.name) orelse continue;
        // A manifest another build is writing, or one that is not one, is
        // not the binary's.
        const bytes = manifests.readFileAlloc(io, entry.name, gpa, .limited(file_limit)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        defer gpa.free(bytes);
        const output = manifest.outputDigest(name, bytes) catch continue;
        try index.outputs.put(arena, output, name);

        var entries: manifest.Iterator = .{ .bytes = bytes };
        const first = (entries.next() catch continue) orelse continue;
        if (first.is_directory or !isObjectSource(first.path)) continue;
        const absolute = switch (first.prefix) {
            .absolute => try arena.dupe(u8, first.path),
            .working_dir => try std.fs.path.resolveAlloc(arena, &.{ build_root, first.path }),
            else => continue,
        };
        const slot = try index.objects.getOrPut(arena, absolute);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(arena, name);
    }
    return index;
}

/// The digest Zig's cache gives the file's contents.
fn hashFile(io: Io, dir: Io.Dir, sub_path: []const u8) !manifest.Digest {
    const file = try dir.openFile(io, sub_path, .{});
    defer file.close(io);
    var hasher = std.Build.Cache.hasher_init;
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buffer}, offset);
        if (n == 0) break;
        hasher.update(buffer[0..n]);
        offset += n;
    }
    var digest: manifest.Digest = undefined;
    hasher.final(&digest);
    return digest;
}

/// Every regular file under the directory at `absolute`, as a stamp under
/// `root` names it, in no order.
fn treeFiles(arena: Allocator, io: Io, root: []const u8, absolute: []const u8, found: *std.ArrayList(Input)) !void {
    var dir = try Io.Dir.cwd().openDir(io, absolute, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => {
            const skipped = for (skipped_directories) |name| {
                if (std.mem.eql(u8, entry.basename, name)) break true;
            } else false;
            if (!skipped) try walker.enter(io, entry);
        },
        .file => {
            const file_path = try std.fs.path.join(arena, &.{ absolute, entry.path });
            const name = try stamp.name(arena, root, file_path);
            try found.append(arena, .{ .path = name.path, .absolute = file_path, .inside = name.inside, .digest = null });
        },
        else => {},
    };
}

pub fn inputs(env: Env, source: cli.Source) !Outcome {
    const found = try collect(env, source) orelse return .failed;
    const outside = outsideRoot(found.files);
    for (found.files[0 .. found.files.len - outside.len]) |file| try env.out.print("{s}\n", .{file.path});
    if (outside.len > 0) {
        try env.err.print(
            "zest: note: {d} more of its files are outside {s}, such as {s}; --root DIR lists what is under DIR\n",
            .{ outside.len, found.root, outside[0].path },
        );
    }
    return .ok;
}

/// The files not under the root: the end of a list `collect` sorted.
fn outsideRoot(files: []const Input) []const Input {
    var first: usize = files.len;
    while (first > 0 and !files[first - 1].inside) first -= 1;
    return files[first..];
}

/// `zest stamp`.
pub fn record(env: Env, options: cli.Stamp) !Outcome {
    const arena = env.arena;
    const io = env.io;
    const found = try collect(env, options.source) orelse return .failed;

    // A file edited since the build is not what the tests passed on.
    var files: std.ArrayList(stamp.File) = .empty;
    var differing: usize = 0;
    var example: []const u8 = "";
    for (found.files) |file| {
        const now: ?manifest.Digest = hashFile(io, .cwd(), file.absolute) catch null;
        const same = if (now) |digest| (if (file.digest) |built_from| std.mem.eql(u8, &digest, &built_from) else true) else false;
        if (!same) {
            if (differing == 0) example = file.path;
            differing += 1;
            continue;
        }
        try files.append(arena, .{ .path = file.path, .digest = try arena.dupe(u8, &manifest.toHex(now.?)) });
    }
    if (differing > 0) {
        try env.fail(
            "{d} of the {d} files {s} was built from are not as they were then, such as {s}. Build and run it again, then stamp; if nothing changed, --build-root is not where the build ran",
            .{ differing, found.files.len, options.source.binary, example },
        );
        return .failed;
    }

    // What the binary's result depends on that no manifest of it names:
    // the build script, and whatever the caller says the tests read.
    const cwd = try std.process.currentPathAlloc(io, arena);
    var more: std.ArrayList(Input) = .empty;
    var trees: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "build.zig", "build.zig.zon" }) |script| {
        const absolute = try std.fs.path.join(arena, &.{ found.build_root, script });
        Io.Dir.cwd().access(io, absolute, .{}) catch continue;
        const name = try stamp.name(arena, found.root, absolute);
        try more.append(arena, .{ .path = name.path, .absolute = absolute, .inside = name.inside, .digest = null });
    }
    for (options.also) |path| {
        const absolute = try std.fs.path.resolveAlloc(arena, &.{ cwd, path });
        const stat = Io.Dir.cwd().statFile(io, absolute, .{}) catch |err| {
            try env.fail("unable to read --also {s}: {t}", .{ path, err });
            return .failed;
        };
        const name = try stamp.name(arena, found.root, absolute);
        if (stat.kind == .directory) {
            try trees.append(arena, name.path);
            treeFiles(arena, io, found.root, absolute, &more) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => {
                    try env.fail("unable to read the files in --also {s}: {t}", .{ path, err });
                    return .failed;
                },
            };
        } else {
            try more.append(arena, .{ .path = name.path, .absolute = absolute, .inside = name.inside, .digest = null });
        }
    }
    for (more.items) |file| {
        const digest = hashFile(io, .cwd(), file.absolute) catch |err| {
            try env.fail("unable to read {s}: {t}", .{ file.absolute, err });
            return .failed;
        };
        try files.append(arena, .{ .path = file.path, .digest = try arena.dupe(u8, &manifest.toHex(digest)) });
    }
    std.mem.sortUnstable([]const u8, trees.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    const recorded = stamp.sortUnique(files.items);
    const text = try stamp.render(arena, .{
        .key = options.key,
        .binary = found.binary_name,
        .output = &manifest.toHex(found.output),
        .unchecked = found.unchecked,
        .trees = trees.items,
        .files = recorded,
    });
    writeFile(io, options.out, text) catch |err| {
        try env.fail("unable to write {s}: {t}", .{ options.out, err });
        return .failed;
    };
    try env.out.print("zest: {s} records the {d} files behind {s}\n", .{ options.out, recorded.len, options.source.binary });

    // An absolute path is only right on a machine that keeps the file there.
    const outside = outsideRoot(found.files);
    if (outside.len > 0) {
        try env.err.print(
            "zest: note: {d} of them are outside {s} and recorded where they are on this machine, such as {s}; --root DIR records what is under DIR relative to it\n",
            .{ outside.len, found.root, outside[0].path },
        );
    }
    return .ok;
}

/// Writes a file zest was asked for, making the directory it goes in: the
/// first run of a build has no `zig-out` or reports directory yet.
pub fn writeFile(io: Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

pub fn fresh(env: Env, options: cli.Fresh) !Outcome {
    const arena = env.arena;
    const io = env.io;

    const text = Io.Dir.cwd().readFileAlloc(io, options.stamp, arena, .limited(file_limit)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.FileNotFound => {
            try env.out.print("zest: stale: there is no stamp at {s}\n", .{options.stamp});
            return .stale;
        },
        else => {
            try env.out.print("zest: stale: unable to read {s}: {t}\n", .{ options.stamp, err });
            return .stale;
        },
    };
    const recorded = stamp.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.NotAStamp => {
            try env.out.print("zest: stale: {s} is not a stamp this zest reads\n", .{options.stamp});
            return .stale;
        },
    };
    if (options.key) |key| {
        if (!std.mem.eql(u8, key, recorded.key)) {
            try env.out.print("zest: stale: {s} was written for `{s}`, and this is `{s}`\n", .{ options.stamp, recorded.key, key });
            return .stale;
        }
    }

    const cwd = try std.process.currentPathAlloc(io, arena);
    const root = if (options.root) |dir| try std.fs.path.resolveAlloc(arena, &.{ cwd, dir }) else cwd;

    const current = try arena.alloc(?[]const u8, recorded.files.len);
    var present: usize = 0;
    for (current, recorded.files) |*slot, file| {
        const absolute = try std.fs.path.resolveAlloc(arena, &.{ root, file.path });
        if (hashFile(io, .cwd(), absolute)) |digest| {
            slot.* = try arena.dupe(u8, &manifest.toHex(digest));
            present += 1;
        } else |_| slot.* = null;
    }
    if (present == 0) {
        try env.out.print(
            "zest: stale: none of the {d} files in {s} are under {s}; if they should be, pass --root, the directory the stamp was written under\n",
            .{ recorded.files.len, options.stamp, root },
        );
        return .stale;
    }
    var in_trees: std.ArrayList(Input) = .empty;
    for (recorded.trees) |tree| {
        const absolute = try std.fs.path.resolveAlloc(arena, &.{ root, tree });
        // A tree that is gone has no files: the ones recorded are missing.
        treeFiles(arena, io, root, absolute, &in_trees) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {},
        };
    }
    const tree_paths = try arena.alloc([]const u8, in_trees.items.len);
    for (tree_paths, in_trees.items) |*slot, file| slot.* = file.path;

    const changes = try stamp.changes(arena, recorded, current, tree_paths);
    if (changes.len == 0) {
        try env.out.print("zest: fresh: the {d} files in {s} are unchanged\n", .{ recorded.files.len, options.stamp });
        return .ok;
    }
    try env.out.print("zest: stale: {d} {s} from {s}\n", .{
        changes.len, if (changes.len == 1) "file differs" else "files differ", options.stamp,
    });
    for (changes[0..@min(changes.len, named_changes)]) |change| {
        try env.out.print("  {s:<8} {s}\n", .{ @tagName(change.kind), change.path });
    }
    if (changes.len > named_changes) try env.out.print("  and {d} more\n", .{changes.len - named_changes});
    return .stale;
}

const testing = std.testing;

/// A project and its cache in a temporary directory, as a build would have
/// left them: sources, the manifests that name them and the outputs.
const TestProject = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The temporary directory, absolute.
    path: []const u8,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,

    const io = testing.io;
    const library_name = "000000000000000000000000000000aa";
    const object_name = "000000000000000000000000000000dd";
    const binary_name = "000000000000000000000000000000bb";
    /// An output no manifest in the cache describes.
    const unknown_output = "000000000000000000000000000000cc";

    fn init() !*TestProject {
        const project = try testing.allocator.create(TestProject);
        errdefer testing.allocator.destroy(project);
        project.* = .{
            .tmp = testing.tmpDir(.{}),
            .arena = .init(testing.allocator),
            .path = undefined,
            .out = .init(testing.allocator),
            .err = .init(testing.allocator),
        };
        errdefer project.deinit();
        const arena = project.arena.allocator();
        project.path = try project.tmp.dir.realPathFileAlloc(io, ".", arena);

        try project.write("app/build.zig", "// the build script");
        try project.write("app/src/root.zig", "const lib = @import(\"lib\");");
        try project.write("app/src/note.txt", "embedded");
        try project.write("app/c/add.c", "#include \"add.h\"");
        try project.write("app/c/add.h", "int add(int a, int b);");
        try project.write("app/test/data/a.txt", "a");
        try project.write("app/test/data/deep/b.txt", "b");
        try project.write("app/test/data/.zig-cache/ignored.txt", "not a test's file");
        try project.write("shared/lib.zig", "pub const x = 7;");

        // An object, a library the binary links, and the binary: each a
        // manifest in `h/` and an output directory in `o/` that the manifest
        // hashes to. The object came from the cache when the library was
        // built, so only the object's manifest names the header.
        const object = try manifest.renderForTest(arena, &.{
            .{ .path = try project.native("c/add.c"), .contents = "#include \"add.h\"" },
            .{ .path = try project.native("c/add.h"), .contents = "int add(int a, int b);" },
            .{ .prefix = .zig_lib, .path = "include/stddef.h" },
        });
        const object_output = manifest.toHex(try manifest.outputDigest(manifest.fromHex(object_name).?, object));
        try project.write("app/.zig-cache/h/" ++ object_name, object);
        try project.write(try project.join(&.{ "app/.zig-cache/o", &object_output, "add.o" }), "the object");

        const library = try manifest.renderForTest(arena, &.{
            .{ .path = try project.native("c/add.c"), .contents = "#include \"add.h\"" },
            .{ .prefix = .zig_lib, .path = "include/stddef.h" },
        });
        const library_output = manifest.toHex(try manifest.outputDigest(manifest.fromHex(library_name).?, library));
        try project.write("app/.zig-cache/h/" ++ library_name, library);
        try project.write(try project.join(&.{ "app/.zig-cache/o", &library_output, "libadd.a" }), "the library");

        const binary = try manifest.renderForTest(arena, &.{
            .{ .path = try project.native("src/root.zig"), .contents = "const lib = @import(\"lib\");" },
            .{ .path = try project.native("src/note.txt"), .contents = "embedded" },
            .{ .prefix = .absolute, .path = try project.absolute("shared/lib.zig"), .contents = "pub const x = 7;" },
            .{ .prefix = .zig_lib, .path = "std/std.zig" },
            .{ .prefix = .zig_lib, .path = "include/stddef.h" },
            .{ .prefix = .local_cache, .path = try project.native(try project.join(&.{ "o", &library_output, "libadd.a" })) },
            .{ .prefix = .local_cache, .path = "o/" ++ unknown_output ++ "/options.zig" },
            .{ .prefix = .global_cache, .path = "b/" ++ unknown_output ++ "/builtin.zig" },
            .{ .prefix = .global_cache, .path = "p/dep-1.0.0-abc/src/root.zig" },
            .{ .prefix = .absolute, .path = try project.absolute("app/include"), .is_directory = true },
        });
        const binary_output = manifest.toHex(try manifest.outputDigest(manifest.fromHex(binary_name).?, binary));
        try project.write("app/.zig-cache/h/" ++ binary_name, binary);
        try project.write("app/.zig-cache/h/timestamp", "");
        try project.write(try project.join(&.{ "app/.zig-cache/o", &binary_output, "my-tests" }), "the test binary");
        // The same size, in an output of its own: not the binary.
        try project.write("app/.zig-cache/o/" ++ unknown_output ++ "/my-tests", "another binary!");
        try project.write("app/zig-out/bin/my-tests", "the test binary");
        return project;
    }

    fn deinit(project: *TestProject) void {
        project.out.deinit();
        project.err.deinit();
        project.arena.deinit();
        project.tmp.cleanup();
        testing.allocator.destroy(project);
    }

    fn env(project: *TestProject) Env {
        project.out.clearRetainingCapacity();
        project.err.clearRetainingCapacity();
        return .{
            .arena = project.arena.allocator(),
            .gpa = testing.allocator,
            .io = io,
            .out = &project.out.writer,
            .err = &project.err.writer,
        };
    }

    /// `path`, with `/` between its parts, under the temporary directory.
    fn absolute(project: *TestProject, path: []const u8) ![]const u8 {
        return std.fs.path.resolveAlloc(project.arena.allocator(), &.{ project.path, path });
    }

    fn join(project: *TestProject, parts: []const []const u8) ![]const u8 {
        return std.mem.join(project.arena.allocator(), "/", parts);
    }

    /// `path` in this system's separators, as a manifest holds it.
    fn native(project: *TestProject, path: []const u8) ![]const u8 {
        const copy = try project.arena.allocator().dupe(u8, path);
        std.mem.replaceScalar(u8, copy, '/', std.fs.path.sep);
        return copy;
    }

    fn write(project: *TestProject, path: []const u8, contents: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try project.tmp.dir.createDirPath(io, dir);
        try project.tmp.dir.writeFile(io, .{ .sub_path = path, .data = contents });
    }

    fn source(project: *TestProject, binary: []const u8) !cli.Source {
        return .{ .binary = try project.absolute(binary), .root = project.path };
    }
};

test "inputs lists what an installed binary was built from, through the library it links and its objects" {
    const project: *TestProject = try .init();
    defer project.deinit();

    try testing.expectEqual(Outcome.ok, try inputs(project.env(), try project.source("app/zig-out/bin/my-tests")));
    try testing.expectEqualStrings(
        \\app/c/add.c
        \\app/c/add.h
        \\app/src/note.txt
        \\app/src/root.zig
        \\shared/lib.zig
        \\
    , project.out.written());
    try testing.expectEqualStrings("", project.err.written());
}

test "inputs reads a binary's place in the cache from its path" {
    const project: *TestProject = try .init();
    defer project.deinit();
    const arena = project.arena.allocator();

    const found = (try collect(project.env(), try project.source("app/zig-out/bin/my-tests"))).?;
    const in_cache = try project.join(&.{ "app/.zig-cache/o", &manifest.toHex(found.output), "my-tests" });
    try testing.expectEqualStrings(try project.absolute("app/.zig-cache"), found.cache_dir);
    try testing.expectEqualStrings(try project.absolute("app"), found.build_root);
    try testing.expectEqualStrings("my-tests", found.binary_name);
    // What the stamp cannot hold, each counted once though three manifests
    // name `stddef.h`.
    try testing.expectEqual(stamp.Unchecked{ .zig_lib = 2, .packages = 1, .generated = 2, .directories = 1 }, found.unchecked);

    // Under a narrower root, the file beside the project is outside it.
    var source = try project.source(in_cache);
    source.root = try project.absolute("app");
    try testing.expectEqual(Outcome.ok, try inputs(project.env(), source));
    try testing.expectEqualStrings("c/add.c\nc/add.h\nsrc/note.txt\nsrc/root.zig\n", project.out.written());
    const note = try std.fmt.allocPrint(arena, "zest: note: 1 more of its files are outside {s}, such as ", .{source.root.?});
    try testing.expectStringStartsWith(project.err.written(), note);
}

test "inputs says why it has no answer" {
    const project: *TestProject = try .init();
    defer project.deinit();

    try testing.expectEqual(Outcome.failed, try inputs(project.env(), try project.source("app/zig-out/bin/gone")));
    try testing.expectStringEndsWith(project.err.written(), "gone: FileNotFound\n");
    try testing.expectEqualStrings("", project.out.written());

    // In the cache, but not what any manifest there describes now.
    const stale = "app/.zig-cache/o/" ++ TestProject.unknown_output ++ "/my-tests";
    try testing.expectEqual(Outcome.failed, try inputs(project.env(), try project.source(stale)));
    try testing.expect(std.mem.find(u8, project.err.written(), "has no record of what") != null);

    // Not a copy of anything in the cache.
    try project.write("app/zig-out/bin/other", "built somewhere else");
    try testing.expectEqual(Outcome.failed, try inputs(project.env(), try project.source("app/zig-out/bin/other")));
    try testing.expect(std.mem.find(u8, project.err.written(), "is the same file as") != null);

    // The build ran somewhere else: its relative paths lead nowhere here.
    var elsewhere = try project.source("app/zig-out/bin/my-tests");
    elsewhere.build_root = try project.absolute("shared");
    try testing.expectEqual(Outcome.failed, try inputs(project.env(), elsewhere));
    try testing.expect(std.mem.find(u8, project.err.written(), "none of the 4 files") != null);
}

test "stamp records the binary's files, the build script and more; fresh holds until one changes" {
    const project: *TestProject = try .init();
    defer project.deinit();
    const out = try project.absolute("my-tests.stamp.json");
    const options: cli.Stamp = .{
        .source = try project.source("app/zig-out/bin/my-tests"),
        .out = out,
        .key = "zig 0.17.0",
        .also = &.{ try project.absolute("app/test/data"), try project.absolute("app/src/note.txt") },
    };
    const check: cli.Fresh = .{ .stamp = out, .key = "zig 0.17.0", .root = project.path };

    try testing.expectEqual(Outcome.ok, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.out.written(), " records the 8 files behind ") != null);
    try testing.expectEqualStrings("", project.err.written());

    const written = try stamp.parse(project.arena.allocator(), try project.tmp.dir.readFileAlloc(
        TestProject.io,
        "my-tests.stamp.json",
        project.arena.allocator(),
        .unlimited,
    ));
    try testing.expectEqualStrings("zig 0.17.0", written.key);
    try testing.expectEqualStrings("my-tests", written.binary);
    try testing.expectEqual(1, written.trees.len);
    try testing.expectEqualStrings("app/test/data", written.trees[0]);
    const expected = [_][]const u8{
        "app/build.zig",    "app/c/add.c",         "app/c/add.h",              "app/src/note.txt",
        "app/src/root.zig", "app/test/data/a.txt", "app/test/data/deep/b.txt", "shared/lib.zig",
    };
    try testing.expectEqual(expected.len, written.files.len);
    for (expected, written.files) |path, file| try testing.expectEqualStrings(path, file.path);
    try testing.expectEqualStrings(&manifest.toHex(manifest.contentDigest("pub const x = 7;")), written.files[7].digest);

    try testing.expectEqual(Outcome.ok, try fresh(project.env(), check));
    try testing.expectStringStartsWith(project.out.written(), "zest: fresh: the 8 files in ");

    // Under another key the same files are another result.
    var other_key = check;
    other_key.key = "zig 0.17.1";
    try testing.expectEqual(Outcome.stale, try fresh(project.env(), other_key));
    try testing.expectStringEndsWith(project.out.written(), " was written for `zig 0.17.0`, and this is `zig 0.17.1`\n");

    // A source changes, a file the tests read goes, another appears.
    try project.write("shared/lib.zig", "pub const x = 8;");
    try project.tmp.dir.deleteFile(TestProject.io, "app/test/data/a.txt");
    try project.write("app/test/data/new.txt", "new");
    try project.write("app/test/data/zig-out/ignored.txt", "a build's, not a test's");
    try testing.expectEqual(Outcome.stale, try fresh(project.env(), check));
    try testing.expectStringEndsWith(project.out.written(),
        \\
        \\  missing  app/test/data/a.txt
        \\  added    app/test/data/new.txt
        \\  changed  shared/lib.zig
        \\
    );
    try testing.expect(std.mem.find(u8, project.out.written(), "zest: stale: 3 files differ from ") != null);

    // Back as they were: fresh again, with nothing rebuilt.
    try project.write("shared/lib.zig", "pub const x = 7;");
    try project.write("app/test/data/a.txt", "a");
    try project.tmp.dir.deleteFile(TestProject.io, "app/test/data/new.txt");
    try testing.expectEqual(Outcome.ok, try fresh(project.env(), check));

    // From the wrong directory nothing is there, which is stale and said.
    var wrong_root = check;
    wrong_root.root = try project.absolute("shared");
    try testing.expectEqual(Outcome.stale, try fresh(project.env(), wrong_root));
    try testing.expect(std.mem.find(u8, project.out.written(), "none of the 8 files") != null);
}

test "stamp refuses a binary whose files changed after it was built" {
    const project: *TestProject = try .init();
    defer project.deinit();
    const options: cli.Stamp = .{
        .source = try project.source("app/zig-out/bin/my-tests"),
        .out = try project.absolute("my-tests.stamp.json"),
    };
    try project.write("app/src/root.zig", "const lib = @import(\"lib\"); // edited");
    try testing.expectEqual(Outcome.failed, try record(project.env(), options));
    try testing.expectStringStartsWith(project.err.written(), "zest: 1 of the 5 files ");
    try testing.expect(std.mem.find(u8, project.err.written(), "such as app/src/root.zig.") != null);
    try testing.expectError(error.FileNotFound, project.tmp.dir.access(TestProject.io, "my-tests.stamp.json", .{}));

    var missing_also = options;
    try project.write("app/src/root.zig", "const lib = @import(\"lib\");");
    missing_also.also = &.{try project.absolute("app/test/nothing")};
    try testing.expectEqual(Outcome.failed, try record(project.env(), missing_also));
    try testing.expectStringEndsWith(project.err.written(), "nothing: FileNotFound\n");
}

test "fresh is stale without a stamp, and with a file that is not one" {
    const project: *TestProject = try .init();
    defer project.deinit();

    const none: cli.Fresh = .{ .stamp = try project.absolute("no.stamp.json"), .root = project.path };
    try testing.expectEqual(Outcome.stale, try fresh(project.env(), none));
    try testing.expectStringStartsWith(project.out.written(), "zest: stale: there is no stamp at ");

    try project.write("empty.json", "{}");
    const empty: cli.Fresh = .{ .stamp = try project.absolute("empty.json"), .root = project.path };
    try testing.expectEqual(Outcome.stale, try fresh(project.env(), empty));
    try testing.expectStringEndsWith(project.out.written(), " is not a stamp this zest reads\n");
}

test {
    _ = manifest;
    _ = stamp;
}
