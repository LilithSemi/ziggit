//! Applies a parsed `Diff` to an index, as `git apply --cached` does. Hunks
//! match by exact line content, starting at the stated position and
//! searching outward, with no fuzz. Every patch is built in memory first, so
//! a failure leaves the index and the object database as they were.

const std = @import("std");
const Allocator = std.mem.Allocator;

const oid_mod = @import("ziggit-oid");
const Oid = oid_mod.Oid;
const core = @import("ziggit-core");
const Diagnostic = core.Diagnostic;
const FileMode = core.FileMode;
const object_mod = @import("ziggit-object");
const Tree = object_mod.Tree;
const odb_mod = @import("ziggit-odb");
const Odb = odb_mod.Odb;
const index_mod = @import("ziggit-index");
const Index = index_mod.Index;
const Entry = index_mod.Entry;
const Stat = index_mod.Stat;
const diff_mod = @import("ziggit-diff");
const Diff = diff_mod.Diff;
const Patch = diff_mod.Patch;
const Hunk = diff_mod.Hunk;

pub const ApplyOptions = struct {
    /// Check that every patch applies, and change nothing.
    check_only: bool = false,
};

pub const ApplyError = error{
    PatchDoesNotApply,
    PathExists,
    PathMissing,
    UnmergedEntry,
} || Odb.Error || Allocator.Error;

const max_blob_len: usize = 1 << 30;
const max_tree_len: usize = 1 << 24;
const max_tree_depth: usize = 256;

const zero_stat: Stat = .{
    .ctime_seconds = 0,
    .ctime_nanoseconds = 0,
    .mtime_seconds = 0,
    .mtime_nanoseconds = 0,
    .dev = 0,
    .ino = 0,
    .uid = 0,
    .gid = 0,
};

/// An index entry in progress. `content` is a new blob that is not in the
/// object database yet.
const Work = struct {
    entry: Entry,
    content: ?[]u8 = null,

    fn deinit(w: *Work, gpa: Allocator) void {
        gpa.free(w.entry.path);
        if (w.content) |c| gpa.free(c);
        w.* = undefined;
    }
};

const WorkList = std.ArrayList(Work);

/// Applies every patch in `patch` to `index`, in order. Later patches see
/// the result of earlier ones. The entries of `index` belong to `index.gpa`,
/// which this call allocates with too.
pub fn applyToIndex(odb: *Odb, index: *Index, patch: Diff, options: ApplyOptions, diag: ?*?Diagnostic) ApplyError!void {
    const gpa = index.gpa;
    var work: WorkList = .empty;
    defer {
        for (work.items) |*w| w.deinit(gpa);
        work.deinit(gpa);
    }
    try work.ensureTotalCapacity(gpa, index.entries.len);
    for (index.entries) |e| {
        const path = try gpa.dupe(u8, e.path);
        work.appendAssumeCapacity(.{ .entry = .{
            .path = path,
            .oid = e.oid,
            .mode = e.mode,
            .stage = e.stage,
            .size = e.size,
            .stat = e.stat,
        } });
    }

    for (patch.patches) |p| try applyPatch(gpa, odb, &work, p, diag);
    if (options.check_only) return;

    const out = try gpa.alloc(Entry, work.items.len);
    errdefer gpa.free(out);
    for (work.items) |*w| {
        if (w.content) |c| w.entry.oid = try odb.write(.blob, c, diag);
    }
    for (work.items, out) |w, *slot| slot.* = w.entry;
    std.mem.sort(Entry, out, {}, lessThanEntry);

    for (work.items) |*w| {
        if (w.content) |c| gpa.free(c);
        w.content = null;
    }
    for (index.entries) |e| gpa.free(e.path);
    gpa.free(index.entries);
    index.entries = out;
    // The paths now belong to `out`.
    work.clearRetainingCapacity();
}

/// Reads `base_tree` into an index with no stat data, then applies `patch`
/// to it. With `check_only` the unchanged index of `base_tree` comes back.
pub fn applyToTree(gpa: Allocator, odb: *Odb, base_tree: Oid, patch: Diff, options: ApplyOptions, diag: ?*?Diagnostic) ApplyError!Index {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |*e| e.deinit(gpa);
        entries.deinit(gpa);
    }
    try readTreeInto(gpa, odb, base_tree, "", 0, &entries, diag);
    std.mem.sort(Entry, entries.items, {}, lessThanEntry);

    var index: Index = .{ .gpa = gpa, .entries = try entries.toOwnedSlice(gpa) };
    errdefer index.deinit();
    try applyToIndex(odb, &index, patch, options, diag);
    return index;
}

fn readTreeInto(
    gpa: Allocator,
    odb: *Odb,
    oid: Oid,
    prefix: []const u8,
    depth: usize,
    entries: *std.ArrayList(Entry),
    diag: ?*?Diagnostic,
) ApplyError!void {
    if (depth >= max_tree_depth) return error.CorruptObject;
    const bytes = try odb.readAlloc(gpa, oid, max_tree_len, diag);
    defer gpa.free(bytes);
    var tree = Tree.parse(gpa, odb.format, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CorruptTree => return error.CorruptObject,
    };
    defer tree.deinit(gpa);

    for (tree.entries) |te| {
        const path = if (prefix.len == 0)
            try gpa.dupe(u8, te.name)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, te.name });
        if (te.mode.isTree()) {
            defer gpa.free(path);
            try readTreeInto(gpa, odb, te.oid, path, depth + 1, entries, diag);
            continue;
        }
        errdefer gpa.free(path);
        try entries.append(gpa, .{
            .path = path,
            .oid = te.oid,
            .mode = te.mode,
            .stage = .merged,
            .size = 0,
            .stat = zero_stat,
        });
    }
}

fn lessThanEntry(_: void, a: Entry, b: Entry) bool {
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => @backingInt(a.stage) < @backingInt(b.stage),
    };
}

fn reject(gpa: Allocator, diag: ?*?Diagnostic, path: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    if (!core.wants(diag)) return;
    const owned_path = try gpa.dupe(u8, path);
    errdefer gpa.free(owned_path);
    const detail = try std.fmt.allocPrint(gpa, fmt, args);
    core.report(diag, gpa, .{ .kind = .patch_rejected, .path = owned_path, .detail = detail });
}

fn findStaged(work: *const WorkList, path: []const u8, stage: index_mod.Stage) ?usize {
    for (work.items, 0..) |w, i| {
        if (w.entry.stage == stage and std.mem.eql(u8, w.entry.path, path)) return i;
    }
    return null;
}

fn isUnmerged(work: *const WorkList, path: []const u8) bool {
    for (work.items) |w| {
        if (w.entry.stage != .merged and std.mem.eql(u8, w.entry.path, path)) return true;
    }
    return false;
}

/// True when `path` is a file in the index below a directory of the same
/// name as `path`, or sits inside a directory that is a file in the index.
fn clashesWithDirectory(work: *const WorkList, path: []const u8) bool {
    for (work.items) |w| {
        const other = w.entry.path;
        if (other.len > path.len and std.mem.startsWith(u8, other, path) and other[path.len] == '/') return true;
        if (path.len > other.len and std.mem.startsWith(u8, path, other) and path[other.len] == '/') return true;
    }
    return false;
}

/// Finds the stage 0 entry a patch reads from.
fn findPreimage(gpa: Allocator, work: *const WorkList, path: []const u8, diag: ?*?Diagnostic) ApplyError!usize {
    if (isUnmerged(work, path)) {
        try reject(gpa, diag, path, "{s}: is unmerged", .{path});
        return error.UnmergedEntry;
    }
    return findStaged(work, path, .merged) orelse {
        try reject(gpa, diag, path, "{s}: does not exist in index", .{path});
        return error.PathMissing;
    };
}

fn checkFresh(gpa: Allocator, work: *const WorkList, path: []const u8, diag: ?*?Diagnostic) ApplyError!void {
    if (isUnmerged(work, path)) {
        try reject(gpa, diag, path, "{s}: is unmerged", .{path});
        return error.UnmergedEntry;
    }
    if (findStaged(work, path, .merged) != null or clashesWithDirectory(work, path)) {
        try reject(gpa, diag, path, "{s}: already exists in index", .{path});
        return error.PathExists;
    }
}

/// The bytes the entry holds now, as a copy the caller owns.
fn loadPreimage(gpa: Allocator, odb: *Odb, w: Work, diag: ?*?Diagnostic) ApplyError![]u8 {
    if (w.content) |c| return gpa.dupe(u8, c);
    return odb.readAlloc(gpa, w.entry.oid, max_blob_len, diag);
}

fn sizeOf(len: usize) u32 {
    return std.math.cast(u32, len) orelse std.math.maxInt(u32);
}

fn applyPatch(gpa: Allocator, odb: *Odb, work: *WorkList, p: Patch, diag: ?*?Diagnostic) ApplyError!void {
    if (p.binary) {
        try reject(gpa, diag, p.new_path, "patch failed: {s}:0", .{p.new_path});
        return error.PatchDoesNotApply;
    }
    switch (p.status) {
        .added => try applyAdded(gpa, work, p, diag),
        .deleted => try applyDeleted(gpa, odb, work, p, diag),
        .modified, .type_changed => try applyModified(gpa, odb, work, p, diag),
        .renamed, .copied => try applyMoved(gpa, odb, work, p, diag),
    }
}

fn applyAdded(gpa: Allocator, work: *WorkList, p: Patch, diag: ?*?Diagnostic) ApplyError!void {
    try checkFresh(gpa, work, p.new_path, diag);
    const content = try applyHunks(gpa, "", p, diag);
    errdefer gpa.free(content);
    const path = try gpa.dupe(u8, p.new_path);
    errdefer gpa.free(path);
    try work.append(gpa, .{
        .entry = .{
            .path = path,
            .oid = Oid.zero(.sha1),
            .mode = p.new_mode orelse .blob,
            .stage = .merged,
            .size = sizeOf(content.len),
            .stat = zero_stat,
        },
        .content = content,
    });
}

fn applyDeleted(gpa: Allocator, odb: *Odb, work: *WorkList, p: Patch, diag: ?*?Diagnostic) ApplyError!void {
    const at = try findPreimage(gpa, work, p.old_path, diag);
    const pre = try loadPreimage(gpa, odb, work.items[at], diag);
    defer gpa.free(pre);
    const result = try applyHunks(gpa, pre, p, diag);
    defer gpa.free(result);
    if (result.len != 0) {
        const line = if (p.hunks.len > 0) p.hunks[p.hunks.len - 1].old_start else 0;
        try reject(gpa, diag, p.old_path, "patch failed: {s}:{d}", .{ p.old_path, line });
        return error.PatchDoesNotApply;
    }
    var gone = work.orderedRemove(at);
    gone.deinit(gpa);
}

fn applyModified(gpa: Allocator, odb: *Odb, work: *WorkList, p: Patch, diag: ?*?Diagnostic) ApplyError!void {
    const at = try findPreimage(gpa, work, p.old_path, diag);
    if (p.hunks.len > 0) {
        const pre = try loadPreimage(gpa, odb, work.items[at], diag);
        defer gpa.free(pre);
        const result = try applyHunks(gpa, pre, p, diag);
        const w = &work.items[at];
        if (w.content) |old| gpa.free(old);
        w.content = result;
        w.entry.size = sizeOf(result.len);
        w.entry.stat = zero_stat;
    }
    if (p.new_mode) |m| work.items[at].entry.mode = m;
}

fn applyMoved(gpa: Allocator, odb: *Odb, work: *WorkList, p: Patch, diag: ?*?Diagnostic) ApplyError!void {
    const at = try findPreimage(gpa, work, p.old_path, diag);
    try checkFresh(gpa, work, p.new_path, diag);

    var moved: Work = .{ .entry = work.items[at].entry };
    if (work.items[at].content) |c| moved.content = try gpa.dupe(u8, c);
    errdefer if (moved.content) |c| gpa.free(c);
    if (p.hunks.len > 0) {
        const pre = try loadPreimage(gpa, odb, work.items[at], diag);
        defer gpa.free(pre);
        const result = try applyHunks(gpa, pre, p, diag);
        if (moved.content) |c| gpa.free(c);
        moved.content = result;
        moved.entry.size = sizeOf(result.len);
        moved.entry.stat = zero_stat;
    }
    if (p.new_mode) |m| moved.entry.mode = m;
    moved.entry.path = try gpa.dupe(u8, p.new_path);
    errdefer gpa.free(moved.entry.path);
    try work.append(gpa, moved);

    if (p.status == .renamed) {
        var gone = work.orderedRemove(at);
        gone.deinit(gpa);
    }
}

/// Splits `bytes` into lines that keep their LF. A last line without LF is
/// kept as it is.
fn splitLines(gpa: Allocator, bytes: []const u8) Allocator.Error!std.ArrayList([]const u8) {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(gpa);
    var start: usize = 0;
    while (start < bytes.len) {
        const end = if (std.mem.indexOfScalarPos(u8, bytes, start, '\n')) |nl| nl + 1 else bytes.len;
        try lines.append(gpa, bytes[start..end]);
        start = end;
    }
    return lines;
}

fn matchesAt(img: []const []const u8, old: []const []const u8, pos: usize, at_start: bool, at_end: bool) bool {
    if (pos + old.len > img.len) return false;
    if (at_start and pos != 0) return false;
    if (at_end and pos + old.len != img.len) return false;
    for (old, img[pos..][0..old.len]) |want, have| {
        if (!std.mem.eql(u8, want, have)) return false;
    }
    return true;
}

/// Tries `start` first, then one line after it, one line before it, two
/// after, two before, and so on, which is the order git uses.
fn findPosition(img: []const []const u8, old: []const []const u8, start: usize, at_start: bool, at_end: bool) ?usize {
    var line = start;
    if (at_start) {
        line = 0;
    } else if (at_end) {
        if (old.len > img.len) return null;
        line = img.len - old.len;
    }
    if (line > img.len) line = img.len;
    if (matchesAt(img, old, line, at_start, at_end)) return line;
    var distance: usize = 1;
    while (distance <= img.len) : (distance += 1) {
        if (line + distance <= img.len and matchesAt(img, old, line + distance, at_start, at_end)) return line + distance;
        if (line >= distance and matchesAt(img, old, line - distance, at_start, at_end)) return line - distance;
    }
    return null;
}

/// Applies the hunks of `p` to `pre` and returns the new bytes. The caller
/// owns them.
fn applyHunks(gpa: Allocator, pre: []const u8, p: Patch, diag: ?*?Diagnostic) ApplyError![]u8 {
    var img = try splitLines(gpa, pre);
    defer img.deinit(gpa);

    for (p.hunks) |h| {
        try applyHunk(gpa, &img, h, p, diag);
    }

    var total: usize = 0;
    for (img.items) |l| total += l.len;
    const out = try gpa.alloc(u8, total);
    var at: usize = 0;
    for (img.items) |l| {
        @memcpy(out[at..][0..l.len], l);
        at += l.len;
    }
    return out;
}

fn applyHunk(gpa: Allocator, img: *std.ArrayList([]const u8), h: Hunk, p: Patch, diag: ?*?Diagnostic) ApplyError!void {
    var old: std.ArrayList([]const u8) = .empty;
    defer old.deinit(gpa);
    var new: std.ArrayList([]const u8) = .empty;
    defer new.deinit(gpa);
    var trailing: usize = 0;
    for (h.lines) |l| {
        if (l.origin != .addition) try old.append(gpa, l.content);
        if (l.origin != .deletion) try new.append(gpa, l.content);
        trailing = if (l.origin == .context) trailing + 1 else 0;
    }

    // Git anchors a hunk at the start of the file when it names line 0 or 1,
    // and at the end of the file when it has no context after its changes.
    const at_start = h.old_start <= 1;
    const at_end = trailing == 0;
    const start = if (h.new_start == 0) 0 else h.new_start - 1;
    const pos = findPosition(img.items, old.items, start, at_start, at_end) orelse {
        const path = if (p.status == .added) p.new_path else p.old_path;
        try reject(gpa, diag, path, "patch failed: {s}:{d}", .{ path, h.old_start });
        return error.PatchDoesNotApply;
    };
    try img.replaceRange(gpa, pos, old.items.len, new.items);
}

// expected

const testing = std.testing;
const parsePatch = @import("parse.zig").parsePatch;
const writeTreeFromIndex = odb_mod.writeTreeFromIndex;

const TestRepo = struct {
    tmp: testing.TmpDir,
    objects: std.Io.Dir,
    odb: Odb,

    fn init(gpa: Allocator, io: std.Io) !TestRepo {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "objects");
        const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
        const odb = try Odb.init(gpa, io, objects, .sha1, .{});
        return .{ .tmp = tmp, .objects = objects, .odb = odb };
    }

    fn deinit(r: *TestRepo, io: std.Io) void {
        r.odb.deinit();
        r.objects.close(io);
        r.tmp.cleanup();
    }

    fn tree(r: *TestRepo, gpa: Allocator, entries: []Tree.Entry) !Oid {
        Tree.sortEntries(entries);
        var aw = try std.Io.Writer.Allocating.initCapacity(gpa, 256);
        defer aw.deinit();
        const t: Tree = .{ .entries = entries };
        try t.write(&aw.writer);
        return r.odb.write(.tree, aw.writer.buffered(), null);
    }

    /// A tree of the given files, all at the top level.
    fn files(r: *TestRepo, gpa: Allocator, names: []const []const u8, bodies: []const []const u8) !Oid {
        var entries: [4]Tree.Entry = undefined;
        for (names, bodies, 0..) |n, b, i| {
            entries[i] = .{ .mode = .blob, .name = n, .oid = try r.odb.write(.blob, b, null) };
        }
        return r.tree(gpa, entries[0..names.len]);
    }

    fn blobOf(r: *TestRepo, gpa: Allocator, index: Index, path: []const u8) ![]u8 {
        const e = index.find(path).?;
        return r.odb.readAlloc(gpa, e.oid, 1 << 20, null);
    }
};

fn blobOid(body: []const u8) Oid {
    var h = oid_mod.Hasher.init(.sha1);
    var buf: [32]u8 = undefined;
    h.update(std.fmt.bufPrint(&buf, "blob {d}\x00", .{body.len}) catch unreachable);
    h.update(body);
    return h.final();
}

const ten = "l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\n";
const modify_f = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -4,3 +4,3 @@\n l3\n-l4\n+four\n l5\n";

test "a modify applies at the stated line" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"f"}, &.{ten});

    var d = try parsePatch(gpa, modify_f, .sha1, null);
    defer d.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, d, .{}, null);
    defer index.deinit();

    const got = try r.blobOf(gpa, index, "f");
    defer gpa.free(got);
    try testing.expectEqualStrings("l0\nl1\nl2\nl3\nfour\nl5\nl6\nl7\nl8\nl9\n", got);
}

test "a modify applies at an offset when lines were added above" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"f"}, &.{"a\nb\nc\n" ++ ten});

    var d = try parsePatch(gpa, modify_f, .sha1, null);
    defer d.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, d, .{}, null);
    defer index.deinit();

    const got = try r.blobOf(gpa, index, "f");
    defer gpa.free(got);
    try testing.expectEqualStrings("a\nb\nc\nl0\nl1\nl2\nl3\nfour\nl5\nl6\nl7\nl8\nl9\n", got);
}

test "two equal matches choose the one after the stated line" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"g"}, &.{"x\nA\nB\nC\nx\nx\nx\nA\nB\nC\nx\n"});

    const text = "diff --git a/g b/g\n--- a/g\n+++ b/g\n@@ -5,3 +5,3 @@\n A\n-B\n+Z\n C\n";
    var d = try parsePatch(gpa, text, .sha1, null);
    defer d.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, d, .{}, null);
    defer index.deinit();

    const got = try r.blobOf(gpa, index, "g");
    defer gpa.free(got);
    try testing.expectEqualStrings("x\nA\nB\nC\nx\nx\nx\nA\nZ\nC\nx\n", got);
}

test "a hunk with no context after it must match at the end of the file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"h"}, &.{"x\nA\nB\nx\nA\nB\nx\n"});

    const text = "diff --git a/h b/h\n--- a/h\n+++ b/h\n@@ -1,3 +1,3 @@\n x\n A\n-B\n+Z\n";
    var d = try parsePatch(gpa, text, .sha1, null);
    defer d.deinit(gpa);
    try testing.expectError(error.PatchDoesNotApply, applyToTree(gpa, &r.odb, base, d, .{}, null));
}

test "stale context is refused with git's message and changes nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"f"}, &.{ten});
    var index = try applyToTree(gpa, &r.odb, base, .{ .patches = &.{} }, .{}, null);
    defer index.deinit();
    const before_oid = index.entries[0].oid;

    const text = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -4,3 +4,3 @@\n l3\n-stale\n+four\n l5\n";
    var d = try parsePatch(gpa, text, .sha1, null);
    defer d.deinit(gpa);
    var diag: ?Diagnostic = null;
    defer if (diag) |*x| x.deinit(gpa);
    try testing.expectError(error.PatchDoesNotApply, applyToIndex(&r.odb, &index, d, .{}, &diag));
    try testing.expectEqualStrings("patch failed: f:4", diag.?.detail.?);
    try testing.expectEqual(@as(usize, 1), index.entries.len);
    try testing.expect(index.entries[0].oid.eql(before_oid));
}

test "an add over an existing path and a delete of a missing path are refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"f"}, &.{"one\n"});

    var add = try parsePatch(gpa, "diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1 @@\n+hi\n", .sha1, null);
    defer add.deinit(gpa);
    var diag: ?Diagnostic = null;
    defer if (diag) |*x| x.deinit(gpa);
    try testing.expectError(error.PathExists, applyToTree(gpa, &r.odb, base, add, .{}, &diag));
    try testing.expectEqualStrings("f: already exists in index", diag.?.detail.?);

    var del = try parsePatch(gpa, "diff --git a/nope b/nope\ndeleted file mode 100644\n--- a/nope\n+++ /dev/null\n@@ -1 +0,0 @@\n-hi\n", .sha1, null);
    defer del.deinit(gpa);
    try testing.expectError(error.PathMissing, applyToTree(gpa, &r.odb, base, del, .{}, &diag));
    try testing.expectEqualStrings("nope: does not exist in index", diag.?.detail.?);
}

test "a delete that leaves lines behind is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"e"}, &.{"one\ntwo\n"});

    var del = try parsePatch(gpa, "diff --git a/e b/e\ndeleted file mode 100644\n--- a/e\n+++ /dev/null\n@@ -1 +0,0 @@\n-one\n", .sha1, null);
    defer del.deinit(gpa);
    try testing.expectError(error.PatchDoesNotApply, applyToTree(gpa, &r.odb, base, del, .{}, null));

    var ok = try parsePatch(gpa, "diff --git a/e b/e\ndeleted file mode 100644\n--- a/e\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-one\n-two\n", .sha1, null);
    defer ok.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, ok, .{}, null);
    defer index.deinit();
    try testing.expectEqual(@as(usize, 0), index.entries.len);
}

test "a rename with an edit moves the entry and a copy keeps the source" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"e"}, &.{"one\ntwo\n"});

    const edit = "@@ -1,2 +1,2 @@\n one\n-two\n+2\n";
    var ren = try parsePatch(gpa, "diff --git a/e b/e3\nsimilarity index 50%\nrename from e\nrename to e3\n--- a/e\n+++ b/e3\n" ++ edit, .sha1, null);
    defer ren.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, ren, .{}, null);
    defer index.deinit();
    try testing.expect(index.find("e") == null);
    const got = try r.blobOf(gpa, index, "e3");
    defer gpa.free(got);
    try testing.expectEqualStrings("one\n2\n", got);

    var cp = try parsePatch(gpa, "diff --git a/e b/e3\nsimilarity index 100%\ncopy from e\ncopy to e3\n", .sha1, null);
    defer cp.deinit(gpa);
    var copied = try applyToTree(gpa, &r.odb, base, cp, .{}, null);
    defer copied.deinit();
    try testing.expectEqual(@as(usize, 2), copied.entries.len);
    try testing.expect(copied.find("e").?.oid.eql(copied.find("e3").?.oid));

    var onto = try parsePatch(gpa, "diff --git a/e b/e\nsimilarity index 100%\ncopy from e\ncopy to e\n", .sha1, null);
    defer onto.deinit(gpa);
    try testing.expectError(error.PathExists, applyToTree(gpa, &r.odb, base, onto, .{}, null));
}

test "a mode-only patch changes the mode and keeps the oid" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"run.sh"}, &.{"echo\n"});

    var d = try parsePatch(gpa, "diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n", .sha1, null);
    defer d.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, d, .{}, null);
    defer index.deinit();
    const e = index.find("run.sh").?;
    try testing.expectEqual(FileMode.blob_executable, e.mode);
    try testing.expect(e.oid.eql(blobOid("echo\n")));
}

test "a final newline can be added and removed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{ "nn", "wn" }, &.{ "a\nb", "a\nb\n" });

    const add_lf = "diff --git a/nn b/nn\n--- a/nn\n+++ b/nn\n@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+b\n";
    const drop_lf = "diff --git a/wn b/wn\n--- a/wn\n+++ b/wn\n@@ -1,2 +1,2 @@\n a\n-b\n+b\n\\ No newline at end of file\n";
    var d = try parsePatch(gpa, add_lf ++ drop_lf, .sha1, null);
    defer d.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, d, .{}, null);
    defer index.deinit();
    const nn = try r.blobOf(gpa, index, "nn");
    defer gpa.free(nn);
    try testing.expectEqualStrings("a\nb\n", nn);
    const wn = try r.blobOf(gpa, index, "wn");
    defer gpa.free(wn);
    try testing.expectEqualStrings("a\nb", wn);

    var bad = try parsePatch(gpa, "diff --git a/nn b/nn\n--- a/nn\n+++ b/nn\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n", .sha1, null);
    defer bad.deinit(gpa);
    try testing.expectError(error.PatchDoesNotApply, applyToTree(gpa, &r.odb, base, bad, .{}, null));
}

test "when the second file fails neither changes and no blob is written" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{ "a", "b" }, &.{ "one\n", "two\n" });

    const text = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-one\n+uno\n" ++
        "diff --git a/b b/b\n--- a/b\n+++ b/b\n@@ -1 +1 @@\n-stale\n+dos\n";
    var d = try parsePatch(gpa, text, .sha1, null);
    defer d.deinit(gpa);
    try testing.expectError(error.PatchDoesNotApply, applyToTree(gpa, &r.odb, base, d, .{}, null));
    try testing.expect(!try r.odb.exists(blobOid("uno\n")));
}

test "check_only leaves the index alone and writes no blob" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);
    const base = try r.files(gpa, &.{"f"}, &.{ten});

    var d = try parsePatch(gpa, modify_f, .sha1, null);
    defer d.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, d, .{ .check_only = true }, null);
    defer index.deinit();
    try testing.expect(index.entries[0].oid.eql(blobOid(ten)));
    try testing.expect(!try r.odb.exists(blobOid("l0\nl1\nl2\nl3\nfour\nl5\nl6\nl7\nl8\nl9\n")));
}

test "an unmerged path is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);

    var entries = try gpa.alloc(Entry, 2);
    entries[0] = .{ .path = try gpa.dupe(u8, "u"), .oid = blobOid("m\n"), .mode = .blob, .stage = .ours, .size = 2, .stat = zero_stat };
    entries[1] = .{ .path = try gpa.dupe(u8, "u"), .oid = blobOid("s\n"), .mode = .blob, .stage = .theirs, .size = 2, .stat = zero_stat };
    var index: Index = .{ .gpa = gpa, .entries = entries };
    defer index.deinit();

    var d = try parsePatch(gpa, "diff --git a/u b/u\n--- a/u\n+++ b/u\n@@ -1 +1 @@\n-m\n+x\n", .sha1, null);
    defer d.deinit(gpa);
    try testing.expectError(error.UnmergedEntry, applyToIndex(&r.odb, &index, d, .{}, null));
}

test "the tree written from the result equals the tree built by hand" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try TestRepo.init(gpa, io);
    defer r.deinit(io);

    var sub = [_]Tree.Entry{.{ .mode = .blob, .name = "x", .oid = try r.odb.write(.blob, "x\n", null) }};
    var top = [_]Tree.Entry{
        .{ .mode = .blob, .name = "f", .oid = try r.odb.write(.blob, ten, null) },
        .{ .mode = .tree, .name = "d", .oid = try r.tree(gpa, &sub) },
    };
    const base = try r.tree(gpa, &top);

    const text = modify_f ++
        "diff --git a/d/x b/d/y\nsimilarity index 100%\nrename from d/x\nrename to d/y\n" ++
        "diff --git a/n b/n\nnew file mode 100755\n--- /dev/null\n+++ b/n\n@@ -0,0 +1 @@\n+new\n";
    var d = try parsePatch(gpa, text, .sha1, null);
    defer d.deinit(gpa);
    var index = try applyToTree(gpa, &r.odb, base, d, .{}, null);
    defer index.deinit();
    const got = try writeTreeFromIndex(gpa, &r.odb, index, null);

    var want_sub = [_]Tree.Entry{.{ .mode = .blob, .name = "y", .oid = try r.odb.write(.blob, "x\n", null) }};
    var want_top = [_]Tree.Entry{
        .{ .mode = .blob, .name = "f", .oid = try r.odb.write(.blob, "l0\nl1\nl2\nl3\nfour\nl5\nl6\nl7\nl8\nl9\n", null) },
        .{ .mode = .tree, .name = "d", .oid = try r.tree(gpa, &want_sub) },
        .{ .mode = .blob_executable, .name = "n", .oid = try r.odb.write(.blob, "new\n", null) },
    };
    try testing.expect(got.eql(try r.tree(gpa, &want_top)));
}
