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
    /// Tests only: the names of manifests to read as if another process
    /// held Zig's lock on them, as Windows reports it.
    held_for_test: []const []const u8 = &.{},

    fn fail(env: Env, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
        try env.err.print("zest: " ++ format ++ "\n", args);
    }
};

/// A manifest's bytes, read the way Linux and macOS read it while another
/// process holds it.
///
/// Zig locks a manifest while it checks or rebuilds its output, and a `zig
/// build -j` runs steps that do so beside the step running zest. On Linux
/// and macOS that lock is advisory and the read goes ahead. On Windows it is
/// a byte-range lock and a read across it fails with `LockViolation`, but
/// Zig locks only the first byte (`windows_lock_range_len` in
/// `std.Io.Threaded`), so the rest is read and that byte left zero. It is
/// the lowest byte of the first entry's size, which zest does not use: the
/// paths and digests, and so the output digest, are those of the file.
fn readManifest(env: Env, dir: Io.Dir, sub_path: []const u8, gpa: Allocator) ![]u8 {
    const held = for (env.held_for_test) |name| {
        if (std.mem.eql(u8, std.fs.path.basename(sub_path), name)) break true;
    } else false;
    if (!held) {
        return dir.readFileAlloc(env.io, sub_path, gpa, .limited(file_limit)) catch |err| switch (err) {
            error.LockViolation => readPastLock(env.io, dir, sub_path, gpa),
            else => |e| return e,
        };
    }
    return readPastLock(env.io, dir, sub_path, gpa);
}

/// All of a file but its locked first byte, which reads as zero.
fn readPastLock(io: Io, dir: Io.Dir, sub_path: []const u8, gpa: Allocator) ![]u8 {
    const file = try dir.openFile(io, sub_path, .{});
    defer file.close(io);
    const length = try file.length(io);
    if (length > file_limit) return error.StreamTooLong;
    const bytes = try gpa.alloc(u8, @intCast(length));
    if (bytes.len == 0) return bytes;
    // A manifest being rewritten may be shorter by now: what was read is
    // what there is, as it would be on any system.
    const read = file.readPositionalAll(io, bytes[1..], 1) catch |err| {
        gpa.free(bytes);
        return err;
    };
    bytes[0] = 0;
    if (read + 1 == bytes.len) return bytes;
    defer gpa.free(bytes);
    return gpa.dupe(u8, bytes[0 .. read + 1]);
}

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
    /// manifest only holds the file's size and time, and when no manifest
    /// that is surely this binary's names the file.
    digest: ?manifest.Digest,
    /// In a recorded directory, a link that does not lead to a file: to a
    /// directory, or nowhere.
    link: bool = false,
    /// A manifest that is surely this binary's names the file. One only a
    /// guessed manifest names may belong to an older build of an object.
    sure: bool = true,
};

/// A manifest to read, and whether it is surely of this binary's build. One
/// reached by the digest of its output is. One reached as "an object of this
/// C source" is not when the source has several: the cache keeps an object
/// manifest for every way the source was ever compiled, and the others hold
/// the header digests of older builds.
const Pending = struct {
    name: manifest.Digest,
    exact: bool,
    /// For a guess: which source's objects it is one of, an index into the
    /// sizes of those groups. A file every object of a source names is an
    /// input of the one that was linked, whichever that is.
    group: ?u32 = null,

    const Seen = std.AutoHashMapUnmanaged(manifest.Digest, bool);

    /// Queues a manifest not read yet, or read as a guess and now surely
    /// this build's.
    fn add(arena: Allocator, seen: *Seen, queue: *std.ArrayList(Pending), name: manifest.Digest, exact: bool) !void {
        _ = try addIn(arena, seen, queue, name, exact, null);
    }

    /// Whether it was queued.
    fn addIn(arena: Allocator, seen: *Seen, queue: *std.ArrayList(Pending), name: manifest.Digest, exact: bool, group: ?u32) !bool {
        const slot = try seen.getOrPut(arena, name);
        if (slot.found_existing and (slot.value_ptr.* or !exact)) return false;
        slot.value_ptr.* = exact;
        try queue.append(arena, .{ .name = name, .exact = exact, .group = if (exact) null else group });
        return true;
    }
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

    var index = readIndex(env, cache, build_root) catch |err| switch (err) {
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
    var seen: Pending.Seen = .empty;
    var queue: std.ArrayList(Pending) = .empty;
    // How many guessed object manifests each group has, and how many of a
    // group's name each file.
    var group_sizes: std.ArrayList(u32) = .empty;
    var named_in_group: std.AutoHashMapUnmanaged(struct { file: u32, group: u32 }, u32) = .empty;
    try Pending.add(arena, &seen, &queue, first, true);
    while (queue.pop()) |pending| {
        const sub_path = try std.fmt.allocPrint(arena, "h" ++ std.fs.path.sep_str ++ "{s}", .{&manifest.toHex(pending.name)});
        const bytes = readManifest(env, cache, sub_path, arena) catch |err| switch (err) {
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
                            try Pending.add(arena, &seen, &queue, made_by, pending.exact);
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
            // What this build read the file as: only a manifest that is
            // surely this build's says.
            const built_from: ?manifest.Digest = if (pending.exact and !entry.metadata_only) entry.digest else null;
            const slot = try files.getOrPut(arena, absolute);
            if (pending.group) |group| {
                const tally = try named_in_group.getOrPut(arena, .{ .file = @intCast(slot.index), .group = group });
                if (!tally.found_existing) tally.value_ptr.* = 0;
                tally.value_ptr.* += 1;
            }
            if (slot.found_existing) {
                if (slot.value_ptr.digest == null) slot.value_ptr.digest = built_from;
                if (pending.exact) slot.value_ptr.sure = true;
                continue;
            }
            if (entry.prefix == .working_dir) try relative_to_build_root.append(arena, absolute);
            if (index.objects.get(absolute)) |object_manifests| {
                // Not counting what led here: a library whose first source
                // this is looks like one of its objects.
                var others: usize = 0;
                for (object_manifests.items) |object_manifest| {
                    if (!(seen.get(object_manifest) orelse false)) others += 1;
                }
                // Several objects of a source this build surely compiled:
                // one of them is this build's.
                const group: ?u32 = if (pending.exact and others > 1) @intCast(group_sizes.items.len) else null;
                var queued: u32 = 0;
                for (object_manifests.items) |object_manifest| {
                    if (try Pending.addIn(arena, &seen, &queue, object_manifest, pending.exact and others == 1, group)) queued += 1;
                }
                if (group != null) try group_sizes.append(arena, queued);
            }
            const name_in_stamp = try stamp.name(arena, root, absolute);
            slot.value_ptr.* = .{
                .path = name_in_stamp.path,
                .absolute = absolute,
                .inside = name_in_stamp.inside,
                .digest = built_from,
                .sure = pending.exact,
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

    // A cache that outlives a header still has the object manifests of the
    // builds that read it. A file that is gone, and that only some of a
    // source's object manifests name, is not one of this binary's. One that
    // all of them name is, and its absence is for the caller to see.
    var tallies = named_in_group.iterator();
    while (tallies.next()) |tally| {
        if (tally.value_ptr.* == group_sizes.items[tally.key_ptr.group]) files.values()[tally.key_ptr.file].sure = true;
    }
    var kept: std.ArrayList(Input) = .empty;
    for (files.values()) |file| {
        if (!file.sure) Io.Dir.cwd().access(io, file.absolute, .{}) catch continue;
        try kept.append(arena, file);
    }
    const sorted = kept.items;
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
    /// from it: the ones that list it first and no Zig file. Zig compiles each C file to an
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

fn readIndex(env: Env, cache: Io.Dir, build_root: []const u8) !Index {
    const arena = env.arena;
    const gpa = env.gpa;
    const io = env.io;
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
        const bytes = readManifest(env, manifests, entry.name, gpa) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        defer gpa.free(bytes);
        const output = manifest.outputDigest(name, bytes) catch continue;
        try index.outputs.put(arena, output, name);

        var entries: manifest.Iterator = .{ .bytes = bytes };
        const first = (entries.next() catch continue) orelse continue;
        if (first.is_directory or !isObjectSource(first.path)) continue;
        // A program that compiles C beside its Zig lists the C sources
        // first too. In a cache several build roots share, that is every
        // program built from the source, each with files of its own, named
        // from where its own build ran.
        const a_program = while (entries.next() catch null) |later| {
            if (!later.is_directory and std.ascii.eqlIgnoreCase(std.fs.path.extension(later.path), ".zig")) break true;
        } else false;
        if (a_program) continue;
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

/// What a stamp holds for a path in a recorded directory: the digest of a
/// file's contents, through a link to one, and for a link that leads to no
/// file, the digest of where it points. A stamp does not follow a link to a
/// directory, but it knows when one is added, removed or pointed elsewhere.
fn hashEntry(io: Io, absolute: []const u8) !manifest.Digest {
    // Asked before anything is opened: a device or a pipe behind a link can
    // be read without end, or not at all.
    const stat = Io.Dir.cwd().statFile(io, absolute, .{});
    if (stat) |found| {
        if (found.kind == .file) return hashFile(io, .cwd(), absolute);
    } else |_| {}
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = Io.Dir.cwd().readLink(io, absolute, &buffer) catch {
        _ = try stat;
        return error.NotAFile;
    };
    var hasher = std.Build.Cache.hasher_init;
    hasher.update("link to ");
    hasher.update(buffer[0..len]);
    var digest: manifest.Digest = undefined;
    hasher.final(&digest);
    return digest;
}

/// Every regular file and link under the directory at `absolute`, as a
/// stamp under `root` names it, in no order.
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
        .sym_link => {
            const file_path = try std.fs.path.join(arena, &.{ absolute, entry.path });
            const name = try stamp.name(arena, root, file_path);
            const to_a_file = if (Io.Dir.cwd().statFile(io, file_path, .{})) |stat| stat.kind == .file else |_| false;
            try found.append(arena, .{
                .path = name.path,
                .absolute = file_path,
                .inside = name.inside,
                .digest = null,
                .link = !to_a_file,
            });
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
    var links: usize = 0;
    var a_link: []const u8 = "";
    for (more.items) |file| {
        const digest = hashEntry(io, file.absolute) catch |err| {
            try env.fail("unable to read {s}: {t}", .{ file.absolute, err });
            return .failed;
        };
        try files.append(arena, .{ .path = file.path, .digest = try arena.dupe(u8, &manifest.toHex(digest)) });
        if (file.link) {
            if (links == 0) a_link = file.path;
            links += 1;
        }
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

    if (links > 0) {
        try env.err.print(
            "zest: note: {d} of them are links that lead to no file, such as {s}: recorded is where each points, not what is there. Give --also a directory behind a link to record its files\n",
            .{ links, a_link },
        );
    }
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

/// After a run that was to write a stamp at `path` and had a test that did
/// not pass: a stamp already there says the binary's tests pass, which is no
/// longer the last word on it, so it goes. Only a file that is a stamp is
/// removed, whatever path was given.
pub fn discard(env: Env, path: []const u8) !void {
    const text = Io.Dir.cwd().readFileAlloc(env.io, path, env.arena, .limited(file_limit)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => "",
    };
    const was_a_stamp = if (stamp.parse(env.arena, text)) |_| true else |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.NotAStamp => false,
    };
    if (was_a_stamp) {
        if (Io.Dir.cwd().deleteFile(env.io, path)) |_| {
            try env.err.print("zest: note: {s} is removed: not every test passed, and it said they do\n", .{path});
            return;
        } else |err| {
            try env.fail("unable to remove {s}, which says every test passes: {t}", .{ path, err });
            return;
        }
    }
    try env.err.print("zest: note: {s} is not written: not every test passed\n", .{path});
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
        if (hashEntry(io, absolute)) |digest| {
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

test "a manifest another build step holds is read past its lock, as on Linux and macOS" {
    const project: *TestProject = try .init();
    defer project.deinit();
    const expected = "app/c/add.c\napp/c/add.h\napp/src/note.txt\napp/src/root.zig\nshared/lib.zig\n";

    // The binary's, the library's and the object's manifests all held, as
    // `zig build -j` steps checking their own cache hits hold them on
    // Windows: the same answer as with none held.
    var env = project.env();
    env.held_for_test = &.{ TestProject.binary_name, TestProject.library_name, TestProject.object_name };
    try testing.expectEqual(Outcome.ok, try inputs(env, try project.source("app/zig-out/bin/my-tests")));
    try testing.expectEqualStrings(expected, project.out.written());
    try testing.expectEqualStrings("", project.err.written());

    // Read past its first byte, a manifest has every entry's path and
    // digest, and so the same output digest.
    const arena = project.arena.allocator();
    var cache = try project.tmp.dir.openDir(TestProject.io, "app/.zig-cache/h", .{});
    defer cache.close(TestProject.io);
    const whole = try cache.readFileAlloc(TestProject.io, TestProject.binary_name, arena, .unlimited);
    const past_lock = try readPastLock(TestProject.io, cache, TestProject.binary_name, arena);
    try testing.expectEqual(whole.len, past_lock.len);
    try testing.expectEqualSlices(u8, whole[1..], past_lock[1..]);
    const name = manifest.fromHex(TestProject.binary_name).?;
    try testing.expectEqual(try manifest.outputDigest(name, whole), try manifest.outputDigest(name, past_lock));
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

test "a C source compiled two ways gives every header, and vouches for none it cannot place" {
    const project: *TestProject = try .init();
    defer project.deinit();
    const arena = project.arena.allocator();
    const options: cli.Stamp = .{
        .source = try project.source("app/zig-out/bin/my-tests"),
        .out = try project.absolute("my-tests.stamp.json"),
    };

    // One object manifest for `add.c`: it is this build's, so a header
    // edited since the build is caught.
    try project.write("app/c/add.h", "long add(long a, long b);");
    try testing.expectEqual(Outcome.failed, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.err.written(), "such as app/c/add.h.") != null);

    // The cache also has the object of an older build with other flags,
    // which read the header as it was then, and another header. Which of
    // the two objects this binary links, the cache does not say.
    try project.write("app/c/fast.h", "#define FAST 1");
    const other = try manifest.renderForTest(arena, &.{
        .{ .path = try project.native("c/add.c"), .contents = "#include \"add.h\"" },
        .{ .path = try project.native("c/add.h"), .contents = "int add(int, int);" },
        .{ .path = try project.native("c/fast.h"), .contents = "#define FAST 0" },
        // Deleted since that build: no file of this binary's.
        .{ .path = try project.native("c/gone.h"), .contents = "#define GONE 1" },
    });
    try project.write("app/.zig-cache/h/000000000000000000000000000000ee", other);

    try testing.expectEqual(Outcome.ok, try inputs(project.env(), try project.source("app/zig-out/bin/my-tests")));
    try testing.expectEqualStrings(
        \\app/c/add.c
        \\app/c/add.h
        \\app/c/fast.h
        \\app/src/note.txt
        \\app/src/root.zig
        \\shared/lib.zig
        \\
    , project.out.written());

    // Neither header's old digest stands in the way of a stamp, and the
    // source itself, which the library's own manifest names, is still held
    // to what it was built from.
    try testing.expectEqual(Outcome.ok, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.out.written(), " records the 7 files behind ") != null);
    try project.write("app/c/add.c", "#include \"add.h\" // edited");
    try testing.expectEqual(Outcome.failed, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.err.written(), "zest: 1 of the 6 files ") != null);
    try testing.expect(std.mem.find(u8, project.err.written(), "such as app/c/add.c.") != null);

    // A header both objects read is an input of whichever one was linked:
    // gone, it stands in the way of a stamp. One only the older build read
    // may go.
    try project.write("app/c/add.c", "#include \"add.h\"");
    try project.tmp.dir.deleteFile(TestProject.io, "app/c/fast.h");
    try testing.expectEqual(Outcome.ok, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.out.written(), " records the 6 files behind ") != null);
    try project.tmp.dir.deleteFile(TestProject.io, "app/c/add.h");
    try testing.expectEqual(Outcome.failed, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.err.written(), "zest: 1 of the 5 files ") != null);
    try testing.expect(std.mem.find(u8, project.err.written(), "such as app/c/add.h.") != null);
}

test "another program compiled from the same C source, in a cache two build roots share, is not one of its objects" {
    const project: *TestProject = try .init();
    defer project.deinit();
    const arena = project.arena.allocator();
    const options: cli.Stamp = .{
        .source = try project.source("app/zig-out/bin/my-tests"),
        .out = try project.absolute("my-tests.stamp.json"),
    };

    // A test binary built in another directory into the same cache: its
    // manifest starts with the C source, as an object's does, and goes on
    // with its own files, relative to where that build ran.
    const theirs = try manifest.renderForTest(arena, &.{
        .{ .prefix = .absolute, .path = try project.absolute("app/c/add.c"), .contents = "#include \"add.h\"" },
        .{ .path = try project.native("src/theirs.zig"), .contents = "// in another build root" },
        .{ .path = try project.native("src/note.txt"), .contents = "theirs, not this one" },
        .{ .prefix = .zig_lib, .path = "std/std.zig" },
    });
    try project.write("app/.zig-cache/h/000000000000000000000000000000ff", theirs);

    try testing.expectEqual(Outcome.ok, try inputs(project.env(), try project.source("app/zig-out/bin/my-tests")));
    try testing.expectEqualStrings(
        \\app/c/add.c
        \\app/c/add.h
        \\app/src/note.txt
        \\app/src/root.zig
        \\shared/lib.zig
        \\
    , project.out.written());
    try testing.expectEqual(Outcome.ok, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.out.written(), " records the 6 files behind ") != null);

    // The one object manifest of `add.c` is still this build's alone, so it
    // still vouches for the header.
    try project.write("app/c/add.h", "long add(long a, long b);");
    try testing.expectEqual(Outcome.failed, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.err.written(), "such as app/c/add.h.") != null);
}

test "a link in a recorded directory is recorded: a file's contents through it, else where it points" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const project: *TestProject = try .init();
    defer project.deinit();
    const dir = project.tmp.dir;
    const out = try project.absolute("my-tests.stamp.json");
    const options: cli.Stamp = .{
        .source = try project.source("app/zig-out/bin/my-tests"),
        .out = out,
        .also = &.{try project.absolute("app/test/data")},
    };
    const check: cli.Fresh = .{ .stamp = out, .root = project.path };

    try project.write("app/fixtures/one.txt", "one");
    try project.write("app/fixtures/two.txt", "two");
    try dir.symLink(TestProject.io, "../../fixtures/one.txt", "app/test/data/one.txt", .{});
    try dir.symLink(TestProject.io, "../../fixtures", "app/test/data/more", .{ .is_directory = true });
    try dir.symLink(TestProject.io, "nowhere.txt", "app/test/data/lost.txt", .{});
    // Reading this one for its contents would never end.
    try dir.symLink(TestProject.io, "/dev/zero", "app/test/data/endless", .{});

    try testing.expectEqual(Outcome.ok, try record(project.env(), options));
    try testing.expect(std.mem.find(u8, project.out.written(), " records the 12 files behind ") != null);
    try testing.expectStringStartsWith(project.err.written(), "zest: note: 3 of them are links that lead to no file, such as app/test/data/");
    const written = try stamp.parse(project.arena.allocator(), try dir.readFileAlloc(
        TestProject.io,
        "my-tests.stamp.json",
        project.arena.allocator(),
        .unlimited,
    ));
    const one = for (written.files) |file| {
        if (std.mem.eql(u8, file.path, "app/test/data/one.txt")) break file;
    } else return error.TestExpectedLink;
    try testing.expectEqualStrings(&manifest.toHex(manifest.contentDigest("one")), one.digest);
    try testing.expectEqual(Outcome.ok, try fresh(project.env(), check));

    // The file behind a link changes, a link is pointed elsewhere, one that
    // led nowhere now leads to a file, and a new link appears. What is in a
    // directory behind a link is not the stamp's to watch.
    try project.write("app/fixtures/one.txt", "uno");
    try project.write("app/fixtures/two.txt", "dos");
    try dir.deleteFile(TestProject.io, "app/test/data/more");
    try dir.symLink(TestProject.io, "../../src", "app/test/data/more", .{ .is_directory = true });
    try project.write("app/test/data/nowhere.txt", "found");
    try dir.symLink(TestProject.io, "a.txt", "app/test/data/again.txt", .{});
    try testing.expectEqual(Outcome.stale, try fresh(project.env(), check));
    try testing.expectStringEndsWith(project.out.written(),
        \\
        \\  added    app/test/data/again.txt
        \\  changed  app/test/data/lost.txt
        \\  changed  app/test/data/more
        \\  added    app/test/data/nowhere.txt
        \\  changed  app/test/data/one.txt
        \\
    );
}

test "a failed run takes the stamp that was there with it, and nothing that is not a stamp" {
    const project: *TestProject = try .init();
    defer project.deinit();
    const out = try project.absolute("my-tests.stamp.json");
    const check: cli.Fresh = .{ .stamp = out, .root = project.path };

    // Nothing there: nothing to remove.
    try discard(project.env(), out);
    try testing.expectStringEndsWith(project.err.written(), "my-tests.stamp.json is not written: not every test passed\n");

    try testing.expectEqual(Outcome.ok, try record(project.env(), .{
        .source = try project.source("app/zig-out/bin/my-tests"),
        .out = out,
    }));
    try testing.expectEqual(Outcome.ok, try fresh(project.env(), check));
    try discard(project.env(), out);
    try testing.expectStringEndsWith(project.err.written(), "my-tests.stamp.json is removed: not every test passed, and it said they do\n");
    try testing.expectEqual(Outcome.stale, try fresh(project.env(), check));
    try testing.expectStringStartsWith(project.out.written(), "zest: stale: there is no stamp at ");

    // A path given by mistake is not a stamp, and stays.
    try discard(project.env(), try project.absolute("app/build.zig"));
    try testing.expectStringEndsWith(project.err.written(), "build.zig is not written: not every test passed\n");
    try project.tmp.dir.access(TestProject.io, "app/build.zig", .{});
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
