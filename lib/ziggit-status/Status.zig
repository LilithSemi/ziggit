//! What differs between HEAD, the index and the working tree.
//!
//! Two independent comparisons, which is what git's two porcelain columns
//! are. Measured against git 2.55 with
//! `git --no-optional-locks status --porcelain=v1 -z --untracked-files=all --no-renames`:
//!
//! ```
//! A  .gitignore       index differs from HEAD (added), worktree matches index
//!  D deleted.txt      worktree differs from index (gone)
//!  M modified.txt     worktree differs from index (contents)
//! ?? untracked.txt    git has never tracked this path
//! ```
//!
//! **A path that matches everywhere is not reported**, and neither is an
//! ignored one. Only differences appear.
//!
//! **The walk is driven from the union of the index and the working tree**,
//! never from the working tree alone. A deleted file is not on disk, so a
//! worktree walk cannot see it, and dropping it would lose exactly the change
//! a caller most needs to hear about.

const std = @import("std");
const Allocator = std.mem.Allocator;

const oid_mod = @import("ziggit-oid");
const Oid = oid_mod.Oid;
const Format = oid_mod.Format;

const core_mod = @import("ziggit-core");
const Diagnostic = core_mod.Diagnostic;
const FileMode = core_mod.FileMode;

const object_mod = @import("ziggit-object");
const Tree = object_mod.Tree;

const odb_mod = @import("ziggit-odb");
const Odb = odb_mod.Odb;

const index_mod = @import("ziggit-index");
const Index = index_mod.Index;

const ignore_mod = @import("ziggit-ignore");

pub const Error = error{
    IoFailed,
    CorruptObject,
} || Odb.Error || index_mod.Error || Allocator.Error;

/// How the working tree compares to the index, which is git's second column.
pub const Worktree = enum { unchanged, modified, deleted };

/// How the index compares to HEAD, which is git's first column.
pub const Staged = enum { unchanged, added, modified, deleted };

pub const Change = struct {
    /// Relative to the worktree root, `/` separated. Owned.
    path: []const u8,
    /// Git has never tracked this path: it is in neither the index nor HEAD.
    /// This is the `??` column, and the one bit a caller that only wants
    /// "new or not" needs.
    untracked: bool,
    worktree: Worktree,
    staged: Staged,

    pub fn deinit(c: *Change, gpa: Allocator) void {
        gpa.free(c.path);
        c.* = undefined;
    }
};

pub const Result = struct {
    /// Sorted by path. Owned.
    changes: []Change,

    pub fn deinit(r: *Result, gpa: Allocator) void {
        for (r.changes) |*c| c.deinit(gpa);
        gpa.free(r.changes);
        r.* = undefined;
    }

    /// True when nothing differs anywhere, which is what a caller asking
    /// "is this worktree clean" wants.
    pub fn isClean(r: Result) bool {
        return r.changes.len == 0;
    }
};

pub const Options = struct {
    /// Honour gitignore while looking for untracked files, or null to report
    /// every untracked path. Null is not "no ignore file exists": it is
    /// "ignore rules do not apply", which lists build output.
    ///
    /// The walk adds each directory's own `.gitignore` as it descends and
    /// drops it again, so the matcher is left as it arrived.
    ignore: ?*ignore_mod.Matcher = null,
    /// The tree HEAD points at, or null for an unborn branch, where every
    /// index entry is newly added.
    head_tree: ?Oid = null,
};

/// Allocation budget for one tree object. A defensive ceiling, not a spec
/// limit. A worktree file needs no such budget: it is hashed in chunks and
/// never held whole.
const max_tree_len: usize = 1 << 20;

/// Compares HEAD, the index and `work_tree`.
pub fn status(
    gpa: Allocator,
    io: std.Io,
    work_tree: std.Io.Dir,
    odb: *Odb,
    index: Index,
    f: Format,
    options: Options,
    diag: ?*?Diagnostic,
) Error!Result {
    // Every path any of the three sides knows about, and what each side says.
    var paths: std.StringArrayHashMapUnmanaged(Sides) = .empty;
    defer {
        for (paths.keys()) |k| gpa.free(k);
        paths.deinit(gpa);
    }

    for (index.entries) |e| {
        // An unmerged entry is a conflict, not a comparison this makes.
        if (e.stage != .merged) continue;
        const owned = try gpa.dupe(u8, e.path);
        errdefer gpa.free(owned);
        const gop = try paths.getOrPut(gpa, owned);
        if (gop.found_existing) {
            gpa.free(owned);
        } else {
            gop.value_ptr.* = .{};
        }
        gop.value_ptr.index = .{
            .oid = e.oid,
            .mode = e.mode,
            .size = e.size,
            .stat = e.stat,
        };
    }

    if (options.head_tree) |tree_oid| {
        try collectTree(gpa, odb, tree_oid, "", &paths, diag);
    }

    var path_buf: [4096]u8 = undefined;
    try collectWorktree(gpa, io, work_tree, &path_buf, 0, &paths, options);

    var changes: std.ArrayList(Change) = .empty;
    errdefer {
        for (changes.items) |*c| c.deinit(gpa);
        changes.deinit(gpa);
    }

    for (paths.keys(), paths.values()) |path, sides| {
        const decided = try decide(io, work_tree, f, path, sides, index.file_stat);
        if (decided.untracked == false and decided.worktree == .unchanged and decided.staged == .unchanged) continue;
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        try changes.append(gpa, .{
            .path = owned,
            .untracked = decided.untracked,
            .worktree = decided.worktree,
            .staged = decided.staged,
        });
    }

    const owned = try changes.toOwnedSlice(gpa);
    // Tracked changes first, then untracked, each sorted by path. That is
    // git's own porcelain order, measured: sorting everything together by
    // path alone puts `?? d/also-new.txt` second rather than fifth.
    std.mem.sort(Change, owned, {}, struct {
        fn lessThan(_: void, a: Change, b: Change) bool {
            if (a.untracked != b.untracked) return b.untracked;
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);
    return .{ .changes = owned };
}

const Entry = struct {
    oid: Oid,
    mode: FileMode,
    size: u32,
    /// The index entry's own stat block, or null for an entry that came
    /// from a tree, which has none and never needs one.
    stat: ?index_mod.Stat = null,
};

/// What each of the three sides says about one path. A side that never
/// mentioned it stays null, which is how "absent here" is told apart from
/// "present and equal".
const Sides = struct {
    head: ?Entry = null,
    index: ?Entry = null,
    worktree: ?WorktreeFile = null,
};

const WorktreeFile = struct {
    size: u64,
    mode: FileMode,
    stat: index_mod.Stat,
};

const Decided = struct { untracked: bool, worktree: Worktree, staged: Staged };

fn decide(
    io: std.Io,
    work_tree: std.Io.Dir,
    f: Format,
    path: []const u8,
    sides: Sides,
    index_stat: ?index_mod.Stat,
) Error!Decided {
    // Neither the index nor HEAD has ever heard of it.
    if (sides.index == null and sides.head == null) {
        return .{ .untracked = sides.worktree != null, .worktree = .unchanged, .staged = .unchanged };
    }

    const staged: Staged = blk: {
        const idx = sides.index orelse break :blk if (sides.head != null) .deleted else .unchanged;
        const head = sides.head orelse break :blk .added;
        if (!idx.oid.eql(head.oid) or idx.mode != head.mode) break :blk .modified;
        break :blk .unchanged;
    };

    const worktree: Worktree = blk: {
        const idx = sides.index orelse break :blk .unchanged;
        const wt = sides.worktree orelse break :blk .deleted;
        const racily_clean = isRacilyClean(idx, index_stat);
        if (wt.mode != idx.mode) break :blk .modified;
        // Size is the cheap discriminator and settles most files.
        if (wt.size != idx.size) break :blk .modified;
        // Then the stat cache: a file whose mtime still matches what the
        // index recorded has not been written since, so its content needs
        // no reading. This is what keeps `status` proportional to what
        // changed rather than to how much the repository tracks.
        if (!racily_clean and statUnchanged(idx.stat, wt.stat)) break :blk .unchanged;
        const actual = try hashWorktreeFile(io, work_tree, f, path);
        break :blk if (actual.eql(idx.oid)) .unchanged else .modified;
    };

    return .{ .untracked = false, .worktree = worktree, .staged = staged };
}

/// Whether the index entry's stat block is too fresh to be believed.
///
/// Git calls this racily clean: an entry whose mtime is not strictly older
/// than the `index` file's own could have been written inside the same
/// filesystem timestamp tick as the index, in which case a later write in
/// that same tick leaves the mtime unchanged. Its content has to be read.
///
/// A null `index_stat` is an index with no file behind it, built in memory
/// or by a caller that never read one, so nothing can date its entries and
/// every one of them is treated as racy.
fn isRacilyClean(idx: Entry, index_stat: ?index_mod.Stat) bool {
    const file = index_stat orelse return true;
    const recorded = idx.stat orelse return true;
    if (recorded.mtime_seconds != file.mtime_seconds) return recorded.mtime_seconds > file.mtime_seconds;
    return recorded.mtime_nanoseconds >= file.mtime_nanoseconds;
}

/// Whether the file's stat block says it has not been written since the
/// index recorded it.
///
/// Compares ctime as well as mtime, which is what git does and what makes
/// the answer right: `touch` can put an mtime back to any value, so an
/// equal-size edit followed by a restored mtime reads as clean on mtime
/// alone. Only ctime moves on a write and cannot be set by hand, and git
/// reports such a file modified. The inode goes in for the same reason: a
/// path replaced by a different file is a change whatever its timestamps
/// say.
///
/// `dev`, `uid` and `gid` are left out because `statFromFile` cannot fill
/// them; see its own note. Leaving a field out of this comparison only
/// costs a needless hash, never a wrong answer, so the three absent ones
/// are safe to skip while the three present ones are worth comparing.
/// A null `recorded` answers false, so the content gets read. The index
/// side always carries a stat, so nothing reaches this today; false is the
/// answer that costs a hash rather than a wrong column if that changes.
fn statUnchanged(recorded: ?index_mod.Stat, current: index_mod.Stat) bool {
    const r = recorded orelse return false;
    return r.mtime_seconds == current.mtime_seconds and
        r.mtime_nanoseconds == current.mtime_nanoseconds and
        r.ctime_seconds == current.ctime_seconds and
        r.ctime_nanoseconds == current.ctime_nanoseconds and
        r.ino == current.ino;
}

/// Hashes the file's current bytes as a blob, without writing it. `status`
/// answers a question; it does not change the object database to do so.
///
/// Reads in fixed-size chunks and feeds the hasher as it goes, so a file of
/// any size works. Reading it whole instead needed a ceiling, and a tracked
/// file above that ceiling failed where git succeeds.
fn hashWorktreeFile(
    io: std.Io,
    work_tree: std.Io.Dir,
    f: Format,
    path: []const u8,
) Error!Oid {
    var file = work_tree.openFile(io, path, .{}) catch return error.IoFailed;
    defer file.close(io);

    const size = (file.stat(io) catch return error.IoFailed).size;

    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    return object_mod.loose.hashStreaming(f, .blob, size, &reader.interface) catch
        return error.IoFailed;
}

/// Flattens the tree at `tree_oid` into `paths`, recursing into subtrees.
fn collectTree(
    gpa: Allocator,
    odb: *Odb,
    tree_oid: Oid,
    prefix: []const u8,
    paths: *std.StringArrayHashMapUnmanaged(Sides),
    diag: ?*?Diagnostic,
) Error!void {
    const bytes = try odb.readAlloc(gpa, tree_oid, max_tree_len, diag);
    defer gpa.free(bytes);

    var tree = Tree.parse(gpa, odb.format, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CorruptTree => return error.CorruptObject,
    };
    defer tree.deinit(gpa);

    for (tree.entries) |e| {
        const full = if (prefix.len == 0)
            try gpa.dupe(u8, e.name)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, e.name });
        errdefer gpa.free(full);

        switch (e.mode) {
            .tree => {
                // On an error the `errdefer` above frees it. A `defer` here
                // would free it as well.
                try collectTree(gpa, odb, e.oid, full, paths, diag);
                gpa.free(full);
            },
            // A gitlink names a commit in another repository and is not a
            // file here, so it is not one of this comparison's paths.
            .gitlink => gpa.free(full),
            .blob, .blob_executable, .symlink => {
                const gop = try paths.getOrPut(gpa, full);
                if (gop.found_existing) {
                    gpa.free(full);
                } else {
                    gop.value_ptr.* = .{};
                }
                gop.value_ptr.head = .{ .oid = e.oid, .mode = e.mode, .size = 0 };
            },
        }
    }
}

fn collectWorktree(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path_buf: *[4096]u8,
    path_len: usize,
    paths: *std.StringArrayHashMapUnmanaged(Sides),
    options: Options,
) Error!void {
    var restore_to: usize = 0;
    if (options.ignore) |m| {
        restore_to = m.sourceCount();
        const base = path_buf[0..path_len];
        const trimmed = if (base.len > 0 and base[base.len - 1] == '/') base[0 .. base.len - 1] else base;
        m.addFile(io, dir, ".gitignore", trimmed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.IoFailed => return error.IoFailed,
        };
    }
    defer if (options.ignore) |m| m.truncate(restore_to);

    var it = dir.iterate();
    while (it.next(io) catch return error.IoFailed) |entry| {
        if (core_mod.isDotGitName(entry.name)) continue;
        if (path_len + entry.name.len + 1 >= path_buf.len) return error.IoFailed;

        @memcpy(path_buf[path_len .. path_len + entry.name.len], entry.name);
        var len = path_len + entry.name.len;

        if (options.ignore) |m| {
            if (m.isIgnored(path_buf[0..len], entry.kind == .directory)) continue;
        }

        switch (entry.kind) {
            .directory => {
                path_buf[len] = '/';
                len += 1;
                var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch return error.IoFailed;
                defer sub.close(io);
                try collectWorktree(gpa, io, sub, path_buf, len, paths, options);
            },
            .file, .sym_link => {
                const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch return error.IoFailed;
                const mode: FileMode = if (entry.kind == .sym_link)
                    .symlink
                else if (@backingInt(stat.permissions) & 0o111 != 0)
                    .blob_executable
                else
                    .blob;

                const owned = try gpa.dupe(u8, path_buf[0..len]);
                errdefer gpa.free(owned);
                const gop = try paths.getOrPut(gpa, owned);
                if (gop.found_existing) {
                    gpa.free(owned);
                } else {
                    gop.value_ptr.* = .{};
                }
                gop.value_ptr.worktree = .{
                    .size = stat.size,
                    .mode = mode,
                    .stat = index_mod.statFromFile(stat),
                };
            },
            else => {},
        }
    }
}

const testing = std.testing;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    odb_tmp: std.testing.TmpDir,
    work: std.Io.Dir,
    odb: Odb,

    fn init(gpa: Allocator, io: std.Io) !Fixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var odb_tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer odb_tmp.cleanup();
        try odb_tmp.dir.createDirPath(io, "objects");
        const objects = try odb_tmp.dir.openDir(io, "objects", .{ .iterate = true });
        const odb = try Odb.init(gpa, io, objects, .sha1, .{});
        return .{ .tmp = tmp, .odb_tmp = odb_tmp, .work = tmp.dir, .odb = odb };
    }

    fn deinit(fx: *Fixture) void {
        fx.odb.deinit();
        fx.odb_tmp.cleanup();
        fx.tmp.cleanup();
    }
};

fn indexEntry(path: []const u8, oid: Oid, mode: FileMode, size: u32) index_mod.Entry {
    return .{
        .path = path,
        .oid = oid,
        .mode = mode,
        .stage = .merged,
        .size = size,
        .stat = .{
            .ctime_seconds = 0,
            .ctime_nanoseconds = 0,
            .mtime_seconds = 0,
            .mtime_nanoseconds = 0,
            .dev = 0,
            .ino = 0,
            .uid = 0,
            .gid = 0,
        },
    };
}

test "a worktree matching both its index and HEAD reports nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    const oid = try fx.odb.write(.blob, "hello\n", null);

    var tree_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "a.txt", .oid = oid }};
    const tree: Tree = .{ .entries = &tree_entries };
    var tree_buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tree_buf);
    try tree.write(&w);
    const tree_oid = try fx.odb.write(.tree, w.buffered(), null);

    var entries = [_]index_mod.Entry{indexEntry("a.txt", oid, .blob, 6)};
    const index: Index = .{ .gpa = gpa, .entries = &entries };

    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{ .head_tree = tree_oid }, null);
    defer result.deinit(gpa);
    try testing.expect(result.isClean());
}

test "a subtree that cannot be read is an error, and its path is freed once" {
    // HEAD's tree names a directory whose tree object is not in the store, as
    // it is for a moment while another git packs the repository.
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    const missing = object_mod.loose.hash(.sha1, .tree, "no such tree was ever written");
    var tree_entries = [_]Tree.Entry{.{ .mode = .tree, .name = "sub", .oid = missing }};
    const tree: Tree = .{ .entries = &tree_entries };
    var tree_buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tree_buf);
    try tree.write(&w);
    const tree_oid = try fx.odb.write(.tree, w.buffered(), null);

    const index: Index = .{ .gpa = gpa, .entries = &.{} };
    if (status(gpa, io, fx.work, &fx.odb, index, .sha1, .{ .head_tree = tree_oid }, null)) |found| {
        var result = found;
        result.deinit(gpa);
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "with no HEAD, every index entry is newly added" {
    // An unborn branch. Git reports `A  file` here too: there is no commit
    // for the index to match, so everything staged is an addition.
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    const oid = object_mod.loose.hash(.sha1, .blob, "hello\n");

    var entries = [_]index_mod.Entry{indexEntry("a.txt", oid, .blob, 6)};
    const index: Index = .{ .gpa = gpa, .entries = &entries };

    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqual(Staged.added, result.changes[0].staged);
    try testing.expectEqual(Worktree.unchanged, result.changes[0].worktree);
}

test "a file gone from the worktree is reported as deleted, not dropped" {
    // A deleted file is not on disk, so a walk driven from the worktree
    // alone cannot see it. Driving from the union of the index and the
    // worktree is what keeps it. Losing it would lose exactly the change a
    // caller most needs to hear about.
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    const oid = object_mod.loose.hash(.sha1, .blob, "hello\n");
    var entries = [_]index_mod.Entry{indexEntry("gone.txt", oid, .blob, 6)};
    const index: Index = .{ .gpa = gpa, .entries = &entries };

    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqualStrings("gone.txt", result.changes[0].path);
    try testing.expectEqual(Worktree.deleted, result.changes[0].worktree);
    try testing.expect(!result.changes[0].untracked);
}

test "changed bytes of the same length are still reported as modified" {
    // Size is the cheap discriminator, so a change that keeps the length is
    // the case that catches an implementation which stops there.
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "a.txt", .data = "world\n" });
    const stale = object_mod.loose.hash(.sha1, .blob, "hello\n");

    var entries = [_]index_mod.Entry{indexEntry("a.txt", stale, .blob, 6)};
    const index: Index = .{ .gpa = gpa, .entries = &entries };

    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqual(Worktree.modified, result.changes[0].worktree);
}

test "a path in neither the index nor HEAD is untracked" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "new.txt", .data = "x\n" });
    const index: Index = .{ .gpa = gpa, .entries = &.{} };

    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expect(result.changes[0].untracked);
    try testing.expectEqualStrings("new.txt", result.changes[0].path);
}

test "an ignored path is not reported as untracked" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.tmp\n" });
    try fx.work.writeFile(io, .{ .sub_path = "scratch.tmp", .data = "x\n" });

    var m = ignore_mod.Matcher.init(gpa);
    defer m.deinit();

    const index: Index = .{ .gpa = gpa, .entries = &.{} };
    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{ .ignore = &m }, null);
    defer result.deinit(gpa);

    // `.gitignore` itself is an ordinary untracked file; the `.tmp` is not
    // reported at all.
    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqualStrings(".gitignore", result.changes[0].path);
}

test "tracked changes sort before untracked ones" {
    // Git's porcelain order, measured: sorting everything by path alone put
    // an untracked `d/...` second rather than last.
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "aaa-untracked.txt", .data = "x\n" });
    const oid = object_mod.loose.hash(.sha1, .blob, "hello\n");
    var entries = [_]index_mod.Entry{indexEntry("zzz-gone.txt", oid, .blob, 6)};
    const index: Index = .{ .gpa = gpa, .entries = &entries };

    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 2), result.changes.len);
    // `zzz` sorts after `aaa` by path, and still comes first because it is
    // tracked.
    try testing.expectEqualStrings("zzz-gone.txt", result.changes[0].path);
    try testing.expectEqualStrings("aaa-untracked.txt", result.changes[1].path);
}

test "a file whose whole stat block still matches is not hashed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    const stat = index_mod.statFromFile(try fx.work.statFile(io, "a.txt", .{}));

    // A deliberately wrong oid. Hashing the file would disagree with it and
    // report `modified`, so `unchanged` can only mean the stat cache was
    // trusted and the content never read.
    var entry = indexEntry("a.txt", try Oid.parse(.sha1, "0000000000000000000000000000000000000000"), .blob, 6);
    entry.stat = stat;
    var entries = [_]index_mod.Entry{entry};

    const index: Index = .{ .gpa = gpa, .entries = &entries, .file_stat = newerThan(stat) };
    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    // With no HEAD given every index entry reads as newly staged, so the
    // worktree column is what this asserts on, not the number of changes.
    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqual(Worktree.unchanged, result.changes[0].worktree);
}

test "a racily clean entry is hashed even though its mtime matches" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    const stat = index_mod.statFromFile(try fx.work.statFile(io, "a.txt", .{}));

    var entry = indexEntry("a.txt", try Oid.parse(.sha1, "0000000000000000000000000000000000000000"), .blob, 6);
    entry.stat = stat;
    var entries = [_]index_mod.Entry{entry};

    // The index file's own mtime equal to the entry's makes the entry racy:
    // the file could have been written in the same tick as the index, so the
    // stat block proves nothing and the content has to be read.
    const index: Index = .{ .gpa = gpa, .entries = &entries, .file_stat = stat };
    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqual(Worktree.modified, result.changes[0].worktree);
}

test "a changed file is still reported when its mtime moved" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    const stat = index_mod.statFromFile(try fx.work.statFile(io, "a.txt", .{}));

    // Same size, right oid for the old content, but an mtime one second
    // behind what the file now carries. The cache misses and the hash wins.
    var entry = indexEntry("a.txt", object_mod.loose.hash(.sha1, .blob, "HELLO\n"), .blob, 6);
    entry.stat = stat;
    entry.stat.mtime_seconds -= 1;
    var entries = [_]index_mod.Entry{entry};

    const index: Index = .{ .gpa = gpa, .entries = &entries, .file_stat = newerThan(stat) };
    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqual(Worktree.modified, result.changes[0].worktree);
}

test "a file larger than the read buffer hashes to what git would record" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    // Past the 64 KiB chunk the streaming hash reads, so the loop runs more
    // than once and a bug in its bookkeeping shows up as a wrong id.
    const big = try gpa.alloc(u8, 200 * 1024 + 7);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);
    try fx.work.writeFile(io, .{ .sub_path = "big.bin", .data = big });

    const expected = object_mod.loose.hash(.sha1, .blob, big);
    const got = try hashWorktreeFile(io, fx.work, .sha1, "big.bin");
    try testing.expect(got.eql(expected));
}

/// A copy of `s` with its mtime one second later, for an index file written
/// after the entries it holds.
fn newerThan(s: index_mod.Stat) index_mod.Stat {
    var out = s;
    out.mtime_seconds += 1;
    return out;
}

test "a matching mtime with a stale ctime is still hashed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    const stat = index_mod.statFromFile(try fx.work.statFile(io, "a.txt", .{}));

    // Right mtime, right size, wrong ctime. `touch` can put an mtime back to
    // any value but cannot touch ctime, so this is the shape an equal-size
    // edit leaves behind, and git reports it modified. Comparing mtime alone
    // would call it clean and give the wrong answer.
    var entry = indexEntry("a.txt", object_mod.loose.hash(.sha1, .blob, "HELLO\n"), .blob, 6);
    entry.stat = stat;
    entry.stat.ctime_seconds -= 1;
    var entries = [_]index_mod.Entry{entry};

    const index: Index = .{ .gpa = gpa, .entries = &entries, .file_stat = newerThan(stat) };
    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqual(Worktree.modified, result.changes[0].worktree);
}

test "a path whose inode changed is hashed even with every timestamp intact" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    try fx.work.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    const stat = index_mod.statFromFile(try fx.work.statFile(io, "a.txt", .{}));

    var entry = indexEntry("a.txt", object_mod.loose.hash(.sha1, .blob, "HELLO\n"), .blob, 6);
    entry.stat = stat;
    entry.stat.ino +%= 1;
    var entries = [_]index_mod.Entry{entry};

    const index: Index = .{ .gpa = gpa, .entries = &entries, .file_stat = newerThan(stat) };
    var result = try status(gpa, io, fx.work, &fx.odb, index, .sha1, .{}, null);
    defer result.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), result.changes.len);
    try testing.expectEqual(Worktree.modified, result.changes[0].worktree);
}
