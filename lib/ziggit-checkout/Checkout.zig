//! Writing one tree into a working directory.
//!
//! Content filters -- line-ending translation, smudge filters,
//! `.gitattributes` -- are never applied, and there is no `Strategy` field
//! that turns them on. One consumer of this library hashes the raw
//! committed blob bytes to produce a content hash for a build input; a
//! filter that rewrote a byte on the way to disk would silently change
//! that hash into a wrong one. A blob's bytes land on disk exactly as
//! committed, always.
//!
//! A tree entry name is untrusted input: a tree can come from a remote
//! server, or from a repository someone else wrote. `checkoutTree` rejects,
//! before the name is ever joined to a path, any entry name that is empty,
//! is `.` or `..`, contains a `/` or a `\`, or is itself an absolute path.
//! Those are the shapes that let one entry name escape `worktree` instead
//! of naming a single path component inside it; letting one through is how
//! a checkout writes outside the repository. It also rejects an entry
//! named exactly `reserved_tmp_name`: git allows that name as an ordinary
//! path component, but this module reserves it for its own in-progress
//! write, and a tree that named it would otherwise let one entry's write
//! silently clobber a sibling's already-finished one.
//!
//! `Strategy` mirrors three independent permissions, each widening what an
//! otherwise conservative checkout is allowed to touch. A default
//! `Strategy{}` already populates a worktree that has nothing in it: only
//! `recreate_missing` starts `true`.
//!   - `force`: a destination that already exists as the same kind of
//!     thing the tree wants there (a file where a file is wanted, a
//!     symlink where a symlink is wanted) is left untouched unless this is
//!     set, so a local edit is never silently discarded.
//!   - `recreate_missing`: a destination that is not there at all, or that
//!     is occupied by the *wrong* kind of thing (a plain file where the
//!     tree wants a directory, say), is left alone unless this or `force`
//!     is set. `checkoutTree` has only the one tree it was asked to write,
//!     never a baseline to diff against, so it cannot tell "never checked
//!     out" apart from "was checked out, then deleted"; both look like a
//!     missing destination, and both need this flag. It defaults to
//!     `true`, so a plain checkout of a blob-bearing tree into a fresh
//!     worktree needs no flag set at all; a caller who wants checkout to
//!     write nothing at all sets both this and `force` to `false`.
//!   - `remove_untracked`: after every entry above is handled, delete
//!     anything found in a directory this walk visited that no entry of
//!     the tree at that level named, except an entry named `.git`. A tree
//!     never names its own repository, so a `.git` found at any depth is
//!     the checkout's own repository or a nested one, never untracked
//!     content this flag is for.
//! A directory a tree entry wants -- a subtree or a gitlink -- is
//! scaffolding, not content: an absent one is always created, with no flag
//! needed, the same as `mkdir -p` would, and an existing one of the right
//! kind is always descended into. Neither has anything of the caller's to
//! protect; only a file's or a symlink's own bytes do, and only a
//! directory occupied by the *wrong* kind of thing is a destructive
//! replacement `force` or `recreate_missing` must license.
//!
//! Two things this file does not solve, and should not be read as having
//! overlooked:
//!   - A tree naming two entries that differ only by case writes both, in
//!     whatever order the tree lists them; on a case-insensitive
//!     filesystem the second write silently wins over the first. Detecting
//!     that needs knowing the target filesystem's own case sensitivity,
//!     which nothing here asks it.
//!   - A symlink this module writes can point anywhere, including outside
//!     `worktree`. If a later entry's path walks through that symlink,
//!     this module follows it like any other directory component, the
//!     same as every filesystem call above it would. Refusing that needs
//!     resolving every path component against the live filesystem instead
//!     of trusting `worktree`'s own directory handles, which this module
//!     does not do.

const std = @import("std");
const Allocator = std.mem.Allocator;

const oid_mod = @import("ziggit-oid");
const Oid = oid_mod.Oid;
const Format = oid_mod.Format;

const core_mod = @import("ziggit-core");
const Diagnostic = core_mod.Diagnostic;
const ObjectKind = core_mod.ObjectKind;

const object_mod = @import("ziggit-object");
const Tree = object_mod.Tree;

const odb_mod = @import("ziggit-odb");
const Odb = odb_mod.Odb;

const index_mod = @import("ziggit-index");

const attr_mod = @import("ziggit-attr");
const Index = index_mod.Index;
const IndexEntry = index_mod.Entry;

pub const Strategy = struct {
    force: bool = false,
    recreate_missing: bool = true,
    remove_untracked: bool = false,
    /// Where to write a `.git/index` describing the checked-out tree, or
    /// null to write none. Null is the default: a caller whose worktree is
    /// not user facing, and which reads no index, should not pay for one.
    ///
    /// **The directory travels with the option on purpose.** Asking for an
    /// index and saying where it goes cannot be separated, so there is no
    /// way to request one and forget the destination, and no caller that
    /// wants no index has to invent a directory to satisfy a parameter.
    /// The first version took a `git_dir` argument on `checkoutTree`
    /// itself, which changed a signature every consumer compiles against
    /// and made `ziggit-submodule` pass the submodule's worktree as its
    /// git directory, a value that was wrong and harmless only because the
    /// option defaulted off.
    write_index_to: ?std.Io.Dir = null,
    /// The tree the worktree already holds, or null to compare against
    /// nothing. Null is the default.
    ///
    /// With a tree given, the two trees are walked as a pair and only the
    /// paths that differ are touched. A path with the same mode and oid in
    /// both is left alone, and a subtree with the same oid is never opened,
    /// so a local edit on an unchanged path survives. A path that only the
    /// old tree names is deleted, and a directory left empty by those
    /// deletions is removed as well. A file no tree ever named stays, so
    /// uncommitted and ignored work survives the move. A directory still
    /// holding one such file stays too, with only the tracked entries
    /// inside it gone.
    ///
    /// Without `force`, a path that would be rewritten or deleted must
    /// still hold what the old tree recorded, after the clean direction of
    /// the filters. If one does not, nothing is written and the call
    /// returns `error.LocalChanges`, with every such path in the
    /// diagnostic. A path that is absent is not a change. With `force`,
    /// those paths are overwritten.
    ///
    /// A path only the new tree names is a local change when the worktree
    /// already holds a file, a symlink or a non-empty directory there, even
    /// if the file has the new content, unless the index holds that content
    /// for the path, the same as git.
    ///
    /// A directory the new tree replaces with a file also counts as a local
    /// change when it holds anything the old tree did not track, unless
    /// `force` is set, the same as git. A gitlink replaced by something
    /// else is refused when its directory is not empty, unless `force` is
    /// set. With `force`, a file in its place deletes the submodule's whole
    /// checkout and a directory in its place is written into it, the same
    /// as git.
    /// The old tree's attributes decide the clean direction, and a changed
    /// executable bit counts when `file_mode` is set.
    ///
    /// A gitlink the new tree drops is never removed. The directory belongs to another
    /// repository, so dropping the entry leaves the submodule's own
    /// checkout in place, the same as git.
    ///
    /// Naming the old tree is the permission to delete; `force` gates only
    /// the overwrite of local changes.
    sync_from: ?Oid = null,
    /// Whether content filters run. `.none` is the default and stays the
    /// default: one consumer of this library hashes the committed blob
    /// bytes as a build input, and a filter rewriting a byte on the way
    /// out would turn that hash into a wrong one.
    filters: Filters = .none,
    /// `core.autocrlf` and `core.eol`, which sit under the attributes and
    /// decide line endings for a path no attribute speaks for. Read only
    /// when `filters` is `.apply`. A caller maps `core.eol=native` to
    /// `.lf` before it gets here.
    core: attr_mod.CoreConfig = .{},
    /// Whether the executable bit counts when `sync_from` looks for local
    /// changes. This is `core.fileMode`, true unless a caller says otherwise.
    file_mode: bool = true,
};

pub const Filters = enum {
    /// Bytes land exactly as committed.
    none,
    /// Apply what pure computation can: line endings, `$Id$`, and the
    /// `working-tree-encoding` conversions that need no charset library.
    /// A path naming a clean or smudge driver is refused rather than
    /// written unfiltered.
    apply,
};

pub const Error = error{
    PathEscapesWorktree,
    NameReservedForCheckout,
    NameReservedForRepository,
    NameTooLong,
    IoFailed,
    /// The path names a `filter=` clean or smudge driver, whose config
    /// value is a shell command string. This library runs no subprocess,
    /// so it cannot apply one. Git LFS is this mechanism. Git itself fails
    /// loudly when a required filter's tool is missing, and writing the
    /// unfiltered content is the one answer neither tool gives.
    UnsupportedFilter,
    /// A path the sync would rewrite or remove holds content that is not
    /// what the old tree recorded, and `force` is off. Nothing was written.
    LocalChanges,
    /// `sync_from` and `write_index_to` are set and the existing index holds
    /// an unmerged entry. Nothing was written, the same as git, which asks
    /// for the conflict to be resolved first.
    UnmergedIndex,
} || Odb.Error || Allocator.Error || index_mod.Error || attr_mod.EncodingError || attr_mod.FromTreeError;

/// Writes the tree at `tree_oid` into `worktree`.
///
/// With `strategy.write_index_to` null, the default, this writes no index.
/// A person running `git status` in the resulting worktree then sees every
/// file as untracked, because git has nothing to compare the worktree
/// against.
///
/// With a directory given, an index describing **the tree this call wrote**
/// is written there. Its entries come from the tree, not from a walk of the
/// worktree: only the files this checkout put down are recorded, at the oids
/// and modes the tree names, and each file is stat-ed once for its stat
/// block. A worktree walk would instead stage whatever else happened to be
/// in the directory, since `remove_untracked` is off by default, and would
/// re-hash bytes the tree had already named.
///
/// Content filters are NOT applied and there is no option to enable them. A
/// caller hashes the raw committed blobs, so gitattributes or autocrlf
/// rewriting content on the way out would change that hash.
pub fn checkoutTree(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    worktree: std.Io.Dir,
    tree_oid: Oid,
    strategy: Strategy,
    diag: ?*?Diagnostic,
) Error!void {
    var filtering: ?Filtering = null;
    defer if (filtering) |*f| f.attrs.deinit();
    if (strategy.filters == .apply) {
        filtering = .{
            .attrs = try attr_mod.fromTree(gpa, odbReader(odb), odb.format, tree_oid),
            .core = strategy.core,
        };
    }

    var existing_index: ?Index = null;
    defer if (existing_index) |*i| i.deinit();
    if (strategy.sync_from != null) {
        if (strategy.write_index_to) |git_dir| {
            existing_index = Index.open(gpa, io, git_dir, odb.format) catch |err| switch (err) {
                error.IndexNotFound => null,
                else => |e| return e,
            };
            if (existing_index) |idx| {
                for (idx.entries) |e| {
                    if (e.stage != .merged) {
                        reportUnmerged(diag, gpa, e.path);
                        return error.UnmergedIndex;
                    }
                }
            }
        }
    }

    if (strategy.sync_from) |old_tree_oid| {
        var refused: std.ArrayList([]u8) = .empty;
        defer {
            for (refused.items) |p| gpa.free(p);
            refused.deinit(gpa);
        }
        var clean_attrs: ?attr_mod.Attributes = null;
        defer if (clean_attrs) |*a| a.deinit();
        if (strategy.filters == .apply) {
            clean_attrs = try attr_mod.fromTree(gpa, odbReader(odb), odb.format, old_tree_oid);
        }
        const sync: Sync = .{
            .gpa = gpa,
            .io = io,
            .odb = odb,
            .filtering = if (filtering) |*f| f else null,
            .clean_attrs = if (clean_attrs) |*a| a else null,
            .index = if (existing_index) |*i| i else null,
            .strategy = strategy,
            .diag = diag,
            .refused = &refused,
        };
        try syncWalk(&sync, .check, worktree, old_tree_oid, tree_oid, "");
        if (refused.items.len > 0) {
            reportLocalChanges(diag, gpa, refused.items);
            return error.LocalChanges;
        }
        try syncWalk(&sync, .remove, worktree, old_tree_oid, tree_oid, "");
        try syncWalk(&sync, .write, worktree, old_tree_oid, tree_oid, "");
    } else {
        try checkoutInto(gpa, io, odb, worktree, tree_oid, "", if (filtering) |*f| f else null, strategy, diag);
    }

    const git_dir = strategy.write_index_to orelse return;

    var entries: std.ArrayList(IndexEntry) = .empty;
    defer {
        for (entries.items) |*e| e.deinit(gpa);
        entries.deinit(gpa);
    }
    if (existing_index) |idx| {
        try patchIndexEntries(gpa, io, odb, worktree, idx, strategy.sync_from.?, tree_oid, &entries, diag);
    } else {
        try collectIndexEntries(gpa, io, odb, worktree, tree_oid, "", &entries, diag);
    }

    const index: Index = .{ .gpa = gpa, .entries = entries.items };
    try index_mod.write(index, io, git_dir, odb.format);
}

/// Allocation budget for reading one tree object whole. `Odb.readAlloc`
/// allocates this many bytes up front, before it knows the object's real
/// size, so this is also the fixed cost every `checkoutInto` call pays per
/// directory it visits, no matter how few entries that directory holds.
/// One megabyte, matching the ceiling `ziggit-revwalk` and `ziggit-fetch`
/// already use for a commit object, comfortably holds tens of thousands of
/// entries; a hostile or corrupt tree past it is refused, not read.
const max_tree_object_len: usize = 1 << 20;

/// Allocation budget for one symlink's target text. Far more than any real
/// filesystem path ever needs; a blob this large named by a symlink entry
/// is refused, not read.
const max_symlink_target_len: usize = 1 << 12;

/// The name a tree entry is never allowed to use: `checkoutInto` reserves
/// it for its own in-progress write, one entry at a time, inside whatever
/// directory it is currently visiting. `validateEntryName` refuses any
/// entry named exactly this, before any write happens, so a sibling entry
/// can never be mistaken for -- or clobber -- this module's own temp file.
///
/// This is not the name that actually lands on disk; see `tmp_name_prefix`
/// just below for why one more, per-call, piece is appended first.
const reserved_tmp_name = ".ziggit-checkout.tmp";

/// `checkoutBlob`'s real, on-disk temp file name is this prefix plus one
/// call's own nonce (see `checkoutInto`), so two calls -- nested, or
/// racing from separate `checkoutTree` invocations sharing one worktree --
/// never pick the same name even though `reserved_tmp_name` alone is
/// refused as an entry name for all of them alike.
const tmp_name_prefix = reserved_tmp_name ++ ".";

/// The attribute rules one checkout follows, loaded from the tree it is
/// writing, together with the config that sits under them.
const Filtering = struct {
    attrs: attr_mod.Attributes,
    core: attr_mod.CoreConfig,
};

fn checkoutInto(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    worktree: std.Io.Dir,
    tree_oid: Oid,
    path_prefix: []const u8,
    filtering: ?*const Filtering,
    strategy: Strategy,
    diag: ?*?Diagnostic,
) Error!void {
    const bytes = try odb.readAlloc(gpa, tree_oid, max_tree_object_len, diag);
    defer gpa.free(bytes);

    var tree = Tree.parse(gpa, odb.format, bytes) catch |err| switch (err) {
        error.CorruptTree => {
            reportCorrupt(diag, gpa, "tree object is corrupt");
            return error.CorruptObject;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer tree.deinit(gpa);

    // `call_marker` exists only so its address can be taken: two live
    // calls, nested or concurrent, never share a stack address, so the
    // name below is unique to this one call without an environment
    // variable, a process id, or a global counter, none of which this
    // project allows. Same technique as `receivePack` in
    // `lib/ziggit-fetch/Fetcher.zig`.
    var call_marker: u8 = 0;
    const nonce = @intFromPtr(&call_marker);
    const tmp_name = std.fmt.allocPrint(gpa, "{s}{x}", .{ tmp_name_prefix, nonce }) catch return error.OutOfMemory;
    defer gpa.free(tmp_name);

    for (tree.entries) |entry| {
        try validateEntryName(entry.name);
        switch (entry.mode) {
            .tree => try checkoutSubtree(gpa, io, odb, worktree, entry, path_prefix, filtering, strategy, diag),
            .gitlink => try checkoutGitlink(io, worktree, entry, strategy),
            .blob, .blob_executable => try checkoutBlob(gpa, io, odb, worktree, entry, path_prefix, filtering, strategy, diag, tmp_name),
            .symlink => try checkoutSymlink(gpa, io, odb, worktree, entry, strategy, diag),
        }
    }

    if (strategy.remove_untracked) try removeUntracked(gpa, io, worktree, tree);
}

/// A parsed tree together with the object bytes it was parsed from.
/// `Tree.parse` points every entry name into those bytes rather than
/// copying it, so the two have one lifetime and `deinit` ends both.
const OwnedTree = struct {
    bytes: []u8,
    tree: Tree,

    fn deinit(self: *OwnedTree, gpa: Allocator) void {
        self.tree.deinit(gpa);
        gpa.free(self.bytes);
    }
};

fn readTree(gpa: Allocator, odb: *Odb, tree_oid: Oid, diag: ?*?Diagnostic) Error!OwnedTree {
    const bytes = try odb.readAlloc(gpa, tree_oid, max_tree_object_len, diag);
    errdefer gpa.free(bytes);

    const tree = Tree.parse(gpa, odb.format, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CorruptTree => {
            reportCorrupt(diag, gpa, "tree object is corrupt");
            return error.CorruptObject;
        },
    };
    return .{ .bytes = bytes, .tree = tree };
}

const SyncPhase = enum { check, remove, write };

const Sync = struct {
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    filtering: ?*const Filtering,
    /// Attribute rules of the old tree, which is what the worktree holds,
    /// for the clean direction of the dirty check. Null when filters are off.
    clean_attrs: ?*const attr_mod.Attributes,
    strategy: Strategy,
    /// The index the sync started from, for a path the new tree adds that the
    /// user already staged with the new content. Null when none was given.
    index: ?*const Index,
    diag: ?*?Diagnostic,
    /// Paths a write or a removal would destroy local work in. Owned.
    refused: *std.ArrayList([]u8),
};

/// Walks the old and new tree of one directory as a pair, matching entries
/// by name. The `check` phase only records, in `s.refused`, the paths where
/// a removal or a write would destroy local work. The `remove` phase deletes
/// everything the old tree held that the new tree drops or replaces, and
/// the `write` phase then writes the new tree's entries. Callers run all
/// three phases in order over the whole tree, so no write lands on a path
/// an old entry still occupies. `new_oid` is null for a directory the new
/// tree dropped whole.
///
/// A name with the same mode and oid in both trees is never touched, and
/// a subtree with the same oid is never opened.
fn syncWalk(
    s: *const Sync,
    phase: SyncPhase,
    dir: std.Io.Dir,
    old_oid: Oid,
    new_oid: ?Oid,
    prefix: []const u8,
) Error!void {
    var old = try readTree(s.gpa, s.odb, old_oid, s.diag);
    defer old.deinit(s.gpa);

    var new: ?OwnedTree = if (new_oid) |oid| try readTree(s.gpa, s.odb, oid, s.diag) else null;
    defer if (new) |*n| n.deinit(s.gpa);

    const old_entries = old.tree.entries;
    const new_entries: []const Tree.Entry = if (new) |n| n.tree.entries else &.{};

    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_name.deinit(s.gpa);
    try by_name.ensureTotalCapacity(s.gpa, @intCast(new_entries.len));
    for (new_entries, 0..) |entry, index| by_name.putAssumeCapacity(entry.name, index);

    const paired = try s.gpa.alloc(bool, new_entries.len);
    defer s.gpa.free(paired);
    @memset(paired, false);

    // See `checkoutInto` for why the address of a local makes a unique name.
    var call_marker: u8 = 0;
    const tmp_name: []const u8 = if (phase == .write)
        try std.fmt.allocPrint(s.gpa, "{s}{x}", .{ tmp_name_prefix, @intFromPtr(&call_marker) })
    else
        "";
    defer if (phase == .write) s.gpa.free(tmp_name);

    for (old_entries) |old_entry| {
        if (by_name.get(old_entry.name)) |j| {
            paired[j] = true;
            try syncBoth(s, phase, dir, old_entry, new_entries[j], prefix, tmp_name);
        } else {
            try syncOnlyOld(s, phase, dir, old_entry, prefix);
        }
    }

    for (new_entries, paired) |entry, was_paired| {
        if (was_paired) continue;
        try validateEntryName(entry.name);
        if (phase == .check) try checkNewOnly(s, dir, entry, prefix);
        if (phase == .write) try syncWriteNew(s, dir, entry, prefix, s.strategy, tmp_name);
    }

    if (phase == .write and s.strategy.remove_untracked) {
        if (new) |n| try removeUntracked(s.gpa, s.io, dir, n.tree);
    }
}

/// Writes one entry of the new tree the way `checkoutInto` does, under
/// `strategy`.
fn syncWriteNew(
    s: *const Sync,
    dir: std.Io.Dir,
    entry: Tree.Entry,
    prefix: []const u8,
    strategy: Strategy,
    tmp_name: []const u8,
) Error!void {
    switch (entry.mode) {
        .tree => try checkoutSubtree(s.gpa, s.io, s.odb, dir, entry, prefix, s.filtering, strategy, s.diag),
        .gitlink => try checkoutGitlink(s.io, dir, entry, strategy),
        .blob, .blob_executable => try checkoutBlob(s.gpa, s.io, s.odb, dir, entry, prefix, s.filtering, strategy, s.diag, tmp_name),
        .symlink => try checkoutSymlink(s.gpa, s.io, s.odb, dir, entry, strategy, s.diag),
    }
}

/// An entry only the old tree names. An untracked file survives, an
/// emptied directory goes, and a gitlink is never removed because its
/// directory belongs to another repository. The write phase has nothing
/// to do for it.
fn syncOnlyOld(s: *const Sync, phase: SyncPhase, dir: std.Io.Dir, entry: Tree.Entry, prefix: []const u8) Error!void {
    try validateEntryName(entry.name);
    if (phase == .write) return;

    if (entry.mode == .tree) {
        if (try statExisting(dir, s.io, entry.name) != .directory) return;

        var sub = dir.openDir(s.io, entry.name, .{ .iterate = true }) catch return error.IoFailed;
        defer sub.close(s.io);
        const sub_prefix = try joinPath(s.gpa, prefix, entry.name);
        defer s.gpa.free(sub_prefix);
        try syncWalk(s, phase, sub, entry.oid, null, sub_prefix);

        if (phase == .remove) {
            dir.deleteDir(s.io, entry.name) catch |err| switch (err) {
                error.DirNotEmpty, error.FileNotFound => {},
                else => return error.IoFailed,
            };
        }
        return;
    }
    if (entry.mode == .gitlink) return;

    switch (phase) {
        .check => try noteIfDirty(s, dir, entry, prefix),
        .remove => switch (try statExisting(dir, s.io, entry.name)) {
            .file, .symlink => dir.deleteFile(s.io, entry.name) catch return error.IoFailed,
            .absent, .directory, .other => {},
        },
        .write => unreachable,
    }
}

/// A name both trees hold, with a different mode or oid.
fn syncBoth(
    s: *const Sync,
    phase: SyncPhase,
    dir: std.Io.Dir,
    old: Tree.Entry,
    new: Tree.Entry,
    prefix: []const u8,
    tmp_name: []const u8,
) Error!void {
    try validateEntryName(new.name);
    if (old.mode == new.mode and old.oid.eql(new.oid)) return;

    if (old.mode == .tree and new.mode == .tree) {
        const existing = try statExisting(dir, s.io, new.name);
        switch (phase) {
            .check => if (existing != .directory and existing != .absent) {
                if (!s.strategy.force) try noteRefused(s, new.name, prefix);
                return;
            },
            .remove => if (existing != .directory) return,
            .write => if (existing != .directory) {
                if (existing != .absent) try clearExisting(dir, s.io, new.name, existing);
                dir.createDir(s.io, new.name, .default_dir) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return error.IoFailed,
                };
            },
        }
        if (existing == .absent and phase != .write) return;
        var sub = dir.openDir(s.io, new.name, .{ .iterate = true }) catch return error.IoFailed;
        defer sub.close(s.io);
        const sub_prefix = try joinPath(s.gpa, prefix, new.name);
        defer s.gpa.free(sub_prefix);
        return syncWalk(s, phase, sub, old.oid, new.oid, sub_prefix);
    }

    if (old.mode == .gitlink and new.mode != .gitlink) {
        // The directory is another repository's checkout. A non-empty one
        // is replaced only with `force`.
        switch (phase) {
            .check => if (!s.strategy.force and try dirHoldsAnything(s, dir, old.name)) try noteRefused(s, old.name, prefix),
            .remove => if (try statExisting(dir, s.io, old.name) == .directory) {
                dir.deleteDir(s.io, old.name) catch |err| switch (err) {
                    error.DirNotEmpty, error.FileNotFound => {},
                    else => return error.IoFailed,
                };
            },
            .write => {},
        }
    } else if (old.mode == .tree) {
        // The old directory is cleared first, so the new entry never lands
        // inside it.
        switch (phase) {
            .check => {
                try syncOnlyOld(s, phase, dir, old, prefix);
                try noteIfLosesWork(s, dir, old, prefix);
            },
            .remove => try syncOnlyOld(s, phase, dir, old, prefix),
            .write => {},
        }
    } else switch (phase) {
        .check => try noteIfDirty(s, dir, old, prefix),
        .remove => if (new.mode == .tree) switch (try statExisting(dir, s.io, old.name)) {
            .file, .symlink => dir.deleteFile(s.io, old.name) catch return error.IoFailed,
            .absent, .directory, .other => {},
        },
        .write => {},
    }
    if (phase != .write) return;

    // The old entry was checked above, so the write replaces it whatever
    // `force` says.
    var replace = s.strategy;
    replace.force = true;
    try syncWriteNew(s, dir, new, prefix, replace, tmp_name);
}

fn noteRefused(s: *const Sync, name: []const u8, prefix: []const u8) Error!void {
    const path = try joinPath(s.gpa, prefix, name);
    errdefer s.gpa.free(path);
    try s.refused.append(s.gpa, path);
}

fn noteIfDirty(s: *const Sync, dir: std.Io.Dir, entry: Tree.Entry, prefix: []const u8) Error!void {
    if (s.strategy.force) return;
    if (!try isDirty(s, dir, entry, prefix, s.clean_attrs)) return;
    try noteRefused(s, entry.name, prefix);
}

/// A path only the new tree names. Without `force`, a file, a symlink or a
/// non-empty directory already there is local work the write would destroy,
/// even when its bytes match the new content, the same as git, unless the
/// index already holds that content for the path. An empty directory, and a
/// directory where the new tree has a gitlink, are fine.
fn checkNewOnly(s: *const Sync, dir: std.Io.Dir, entry: Tree.Entry, prefix: []const u8) Error!void {
    if (s.strategy.force) return;
    switch (try statExisting(dir, s.io, entry.name)) {
        .absent => {},
        .directory => switch (entry.mode) {
            .tree => {
                var sub = dir.openDir(s.io, entry.name, .{ .iterate = true }) catch return error.IoFailed;
                defer sub.close(s.io);
                const sub_prefix = try joinPath(s.gpa, prefix, entry.name);
                defer s.gpa.free(sub_prefix);
                var tree = try readTree(s.gpa, s.odb, entry.oid, s.diag);
                defer tree.deinit(s.gpa);
                for (tree.tree.entries) |child| {
                    try validateEntryName(child.name);
                    try checkNewOnly(s, sub, child, sub_prefix);
                }
            },
            .gitlink => {},
            .blob, .blob_executable, .symlink => {
                if (try dirHoldsAnything(s, dir, entry.name)) try noteRefused(s, entry.name, prefix);
            },
        },
        .file, .symlink => switch (entry.mode) {
            .blob, .blob_executable, .symlink => {
                if (!try stagedAsNew(s, dir, entry, prefix)) try noteRefused(s, entry.name, prefix);
            },
            .tree, .gitlink => try noteRefused(s, entry.name, prefix),
        },
        .other => try noteRefused(s, entry.name, prefix),
    }
}

/// True when the index already holds `entry` for its path and the worktree
/// file matches it, so the write has nothing to destroy.
fn stagedAsNew(s: *const Sync, dir: std.Io.Dir, entry: Tree.Entry, prefix: []const u8) Error!bool {
    const index = s.index orelse return false;
    const path = try joinPath(s.gpa, prefix, entry.name);
    defer s.gpa.free(path);
    const staged = index.find(path) orelse return false;
    if (staged.stage != .merged or staged.mode != entry.mode or !staged.oid.eql(entry.oid)) return false;
    const attrs: ?*const attr_mod.Attributes = if (s.filtering) |fl| &fl.attrs else null;
    return !try isDirty(s, dir, entry, prefix, attrs);
}

/// For a directory the old tree held that the new tree replaces with a
/// non-directory: refuses when the worktree directory holds anything the
/// old tree did not track, since replacing it would delete that work. A
/// submodule checkout inside counts as untracked.
fn noteIfLosesWork(s: *const Sync, dir: std.Io.Dir, old: Tree.Entry, prefix: []const u8) Error!void {
    switch (try statExisting(dir, s.io, old.name)) {
        .absent => return,
        .directory => {},
        .file, .symlink, .other => {
            if (!s.strategy.force) try noteRefused(s, old.name, prefix);
            return;
        },
    }
    var sub = dir.openDir(s.io, old.name, .{ .iterate = true }) catch return error.IoFailed;
    defer sub.close(s.io);
    if (s.strategy.force or !try holdsUntracked(s, sub, old.oid)) return;
    try noteRefused(s, old.name, prefix);
}

/// True when `dir` holds a name the tree `tree_oid` does not, or a
/// non-empty directory where the tree has a gitlink.
fn holdsUntracked(s: *const Sync, dir: std.Io.Dir, tree_oid: Oid) Error!bool {
    var tree = try readTree(s.gpa, s.odb, tree_oid, s.diag);
    defer tree.deinit(s.gpa);

    var it = dir.iterate();
    while (it.next(s.io) catch return error.IoFailed) |item| {
        const entry = tree.tree.find(item.name) orelse return true;
        const kind = try statExisting(dir, s.io, item.name);
        switch (entry.mode) {
            .tree => {
                if (kind != .directory) return true;
                var sub = dir.openDir(s.io, item.name, .{ .iterate = true }) catch return error.IoFailed;
                defer sub.close(s.io);
                if (try holdsUntracked(s, sub, entry.oid)) return true;
            },
            .gitlink => if (kind == .directory and try dirHoldsAnything(s, dir, item.name)) return true,
            .blob, .blob_executable, .symlink => if (kind == .directory) return true,
        }
    }
    return false;
}

fn dirHoldsAnything(s: *const Sync, dir: std.Io.Dir, name: []const u8) Error!bool {
    if (try statExisting(dir, s.io, name) != .directory) return false;
    var sub = dir.openDir(s.io, name, .{ .iterate = true }) catch return error.IoFailed;
    defer sub.close(s.io);
    var it = sub.iterate();
    return (it.next(s.io) catch return error.IoFailed) != null;
}

/// True when the worktree holds something at `entry.name` that is not what
/// the old tree recorded there, judged the way git judges it: the file is
/// run through the clean direction of the old tree's attributes and hashed,
/// and the executable bit counts when `file_mode` is set. A path that is
/// absent is not dirty, since there is nothing of the user's to lose.
fn isDirty(s: *const Sync, dir: std.Io.Dir, entry: Tree.Entry, prefix: []const u8, attrs: ?*const attr_mod.Attributes) Error!bool {
    const existing = try statExisting(dir, s.io, entry.name);
    if (existing == .absent) return false;

    switch (entry.mode) {
        .tree, .gitlink => return false,
        .symlink => {
            if (existing != .symlink) return true;
            var buf: [max_symlink_target_len]u8 = undefined;
            const len = dir.readLink(s.io, entry.name, &buf) catch return error.IoFailed;
            return !object_mod.loose.hash(s.odb.format, .blob, buf[0..len]).eql(entry.oid);
        },
        .blob, .blob_executable => {
            if (existing != .file) return true;

            if (s.strategy.file_mode and std.Io.File.Permissions.has_executable_bit) {
                const st = dir.statFile(s.io, entry.name, .{ .follow_symlinks = false }) catch return error.IoFailed;
                const executable = st.permissions.toMode() & 0o100 != 0;
                if (executable != (entry.mode == .blob_executable)) return true;
            }

            var file = dir.openFile(s.io, entry.name, .{}) catch return error.IoFailed;
            defer file.close(s.io);
            var read_buf: [8192]u8 = undefined;
            var freader = file.reader(s.io, &read_buf);
            const content = freader.interface.allocRemaining(s.gpa, .limited(max_filtered_blob_len)) catch |err| switch (err) {
                error.ReadFailed, error.StreamTooLong => return error.IoFailed,
                error.OutOfMemory => return error.OutOfMemory,
            };
            defer s.gpa.free(content);

            const path = try joinPath(s.gpa, prefix, entry.name);
            defer s.gpa.free(path);
            const core: attr_mod.CoreConfig = if (s.strategy.filters == .apply) s.strategy.core else .{};
            const cleaned = try index_mod.cleanForStaging(s.gpa, path, content, attrs, core);
            defer if (cleaned.owned) s.gpa.free(@constCast(cleaned.bytes));
            return !object_mod.loose.hash(s.odb.format, .blob, cleaned.bytes).eql(entry.oid);
        },
    }
}

fn reportUnmerged(diag: ?*?Diagnostic, gpa: Allocator, path: []const u8) void {
    if (!core_mod.wants(diag)) return;
    const owned = gpa.dupe(u8, path) catch return;
    const detail = std.fmt.allocPrint(gpa, "the index has an unmerged entry for {s}", .{path}) catch {
        gpa.free(owned);
        return;
    };
    core_mod.report(diag, gpa, .{ .kind = .local_changes, .path = owned, .detail = detail });
}

fn reportLocalChanges(diag: ?*?Diagnostic, gpa: Allocator, paths: []const []u8) void {
    if (!core_mod.wants(diag)) return;
    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    aw.writer.writeAll("your local changes to the following files would be overwritten:") catch return;
    for (paths) |p| aw.writer.print("\n\t{s}", .{p}) catch return;
    const detail = aw.toOwnedSlice() catch return;
    const first = gpa.dupe(u8, paths[0]) catch null;
    core_mod.report(diag, gpa, .{ .kind = .local_changes, .path = first, .detail = detail });
}

/// Collects one index entry per blob and symlink the tree names, at any
/// depth, stat-ing each written file for its stat block.
///
/// A gitlink gets an entry too, with the commit id and the stat block of its
/// directory, or a zero stat block when the directory is absent.
fn collectIndexEntries(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    worktree: std.Io.Dir,
    tree_oid: Oid,
    prefix: []const u8,
    out: *std.ArrayList(IndexEntry),
    diag: ?*?Diagnostic,
) Error!void {
    const bytes = try odb.readAlloc(gpa, tree_oid, max_tree_object_len, diag);
    defer gpa.free(bytes);

    var tree = Tree.parse(gpa, odb.format, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CorruptTree => return error.CorruptObject,
    };
    defer tree.deinit(gpa);

    for (tree.entries) |entry| {
        const path = if (prefix.len == 0)
            try gpa.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, entry.name });
        errdefer gpa.free(path);

        switch (entry.mode) {
            .tree => {
                defer gpa.free(path);
                try collectIndexEntries(gpa, io, odb, worktree, entry.oid, path, out, diag);
            },
            .gitlink => try out.append(gpa, gitlinkEntry(io, worktree, path, entry.oid)),
            .blob, .blob_executable, .symlink => {
                const stat = worktree.statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
                    if (err == error.FileNotFound) {
                        gpa.free(path);
                        continue;
                    }
                    return error.IoFailed;
                };
                try out.append(gpa, .{
                    .path = path,
                    .oid = entry.oid,
                    .mode = entry.mode,
                    .stage = .merged,
                    .size = @truncate(stat.size),
                    .stat = index_mod.statFromFile(stat),
                });
            },
        }
    }
}

/// Builds the index entry of a gitlink. `path` becomes the entry's.
fn gitlinkEntry(io: std.Io, worktree: std.Io.Dir, path: []const u8, oid: Oid) IndexEntry {
    const stat = worktree.statFile(io, path, .{}) catch null;
    return .{
        .path = path,
        .oid = oid,
        .mode = .gitlink,
        .stage = .merged,
        .size = if (stat) |s| @truncate(s.size) else 0,
        .stat = if (stat) |s| index_mod.statFromFile(s) else std.mem.zeroes(index_mod.Stat),
    };
}

/// Builds the entries of the index after a sync. An entry for a path both
/// trees share is kept as it is, with its stat data. An entry for a path
/// the trees differ on is dropped, and the new tree's files under that path
/// are stat-ed again. An entry for a path no tree names stays, the same as
/// `git read-tree -m -u`.
fn patchIndexEntries(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    worktree: std.Io.Dir,
    existing: Index,
    old_oid: Oid,
    new_oid: Oid,
    out: *std.ArrayList(IndexEntry),
    diag: ?*?Diagnostic,
) Error!void {
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = changed.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        changed.deinit(gpa);
    }
    try collectChangedPaths(gpa, odb, old_oid, new_oid, "", &changed, diag);

    for (existing.entries) |entry| {
        if (isUnderChanged(&changed, entry.path)) continue;
        const path = try gpa.dupe(u8, entry.path);
        errdefer gpa.free(path);
        var copy = entry;
        copy.path = path;
        try out.append(gpa, copy);
    }

    try addChangedEntries(gpa, io, odb, worktree, old_oid, new_oid, "", out, diag);
}

/// True when `path`, or a directory that holds it, is in `changed`.
fn isUnderChanged(changed: *const std.StringHashMapUnmanaged(void), path: []const u8) bool {
    if (changed.contains(path)) return true;
    var end = path.len;
    while (std.mem.lastIndexOfScalar(u8, path[0..end], '/')) |slash| {
        if (changed.contains(path[0..slash])) return true;
        end = slash;
    }
    return false;
}

/// Records every path where the two trees differ. A directory that changes
/// type is recorded as the directory, which covers everything under it.
fn collectChangedPaths(
    gpa: Allocator,
    odb: *Odb,
    old_oid: Oid,
    new_oid: Oid,
    prefix: []const u8,
    changed: *std.StringHashMapUnmanaged(void),
    diag: ?*?Diagnostic,
) Error!void {
    var old = try readTree(gpa, odb, old_oid, diag);
    defer old.deinit(gpa);
    var new = try readTree(gpa, odb, new_oid, diag);
    defer new.deinit(gpa);

    for (old.tree.entries) |o| {
        const path = try joinPath(gpa, prefix, o.name);
        errdefer gpa.free(path);
        if (new.tree.find(o.name)) |ne| {
            if (ne.mode == o.mode and ne.oid.eql(o.oid)) {
                gpa.free(path);
                continue;
            }
            if (o.mode == .tree and ne.mode == .tree) {
                try collectChangedPaths(gpa, odb, o.oid, ne.oid, path, changed, diag);
                gpa.free(path);
                continue;
            }
        }
        try changed.put(gpa, path, {});
    }
    for (new.tree.entries) |ne| {
        if (old.tree.find(ne.name) != null) continue;
        const path = try joinPath(gpa, prefix, ne.name);
        errdefer gpa.free(path);
        try changed.put(gpa, path, {});
    }
}

/// Adds the entries of the new tree for every path where the trees differ,
/// stat-ing each file the sync wrote.
fn addChangedEntries(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    worktree: std.Io.Dir,
    old_oid: Oid,
    new_oid: Oid,
    prefix: []const u8,
    out: *std.ArrayList(IndexEntry),
    diag: ?*?Diagnostic,
) Error!void {
    var old = try readTree(gpa, odb, old_oid, diag);
    defer old.deinit(gpa);
    var new = try readTree(gpa, odb, new_oid, diag);
    defer new.deinit(gpa);

    for (new.tree.entries) |ne| {
        const path = try joinPath(gpa, prefix, ne.name);
        defer gpa.free(path);
        if (old.tree.find(ne.name)) |o| {
            if (o.mode == ne.mode and o.oid.eql(ne.oid)) continue;
            if (o.mode == .tree and ne.mode == .tree) {
                try addChangedEntries(gpa, io, odb, worktree, o.oid, ne.oid, path, out, diag);
                continue;
            }
        }
        switch (ne.mode) {
            .tree => try collectIndexEntries(gpa, io, odb, worktree, ne.oid, path, out, diag),
            .gitlink => {
                const owned = try gpa.dupe(u8, path);
                errdefer gpa.free(owned);
                try out.append(gpa, gitlinkEntry(io, worktree, owned, ne.oid));
            },
            .blob, .blob_executable, .symlink => {
                const stat = worktree.statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
                    if (err == error.FileNotFound) continue;
                    return error.IoFailed;
                };
                const owned = try gpa.dupe(u8, path);
                errdefer gpa.free(owned);
                try out.append(gpa, .{
                    .path = owned,
                    .oid = ne.oid,
                    .mode = ne.mode,
                    .stage = .merged,
                    .size = @truncate(stat.size),
                    .stat = index_mod.statFromFile(stat),
                });
            },
        }
    }
}

/// A path is absolute if it starts with the POSIX root separator `/`, or
/// with a drive letter such as `C:` in the Windows style. This project
/// only ever checks out onto a POSIX filesystem today, but the second
/// check costs nothing and keeps the guard from growing a silent gap if
/// that ever changes.
fn isAbsolutePath(name: []const u8) bool {
    if (name.len > 0 and name[0] == '/') return true;
    if (name.len >= 2 and std.ascii.isAlphabetic(name[0]) and name[1] == ':') return true;
    return false;
}

/// Recognises zero-width and ignorable characters that filesystems treat as
/// invisible when comparing names. Prevents hiding `.git` behind invisible
/// characters.
///
/// Covers: U+200B, U+200C, U+200D, U+200E, U+200F, U+202A-U+202E, U+2060-U+2064,
/// U+034F, U+180E, U+FEFF, U+FE00-U+FE0F.
fn isZeroWidthChar(byte: u8, remaining: []const u8) usize {
    if (remaining.len < 3) return 0;

    // U+200B through U+200F and U+202A through U+202E (E2 80 8B-8F and AA-AE)
    if (byte == 0xE2 and remaining[1] == 0x80) {
        const third = remaining[2];
        if ((third >= 0x8B and third <= 0x8F) or (third >= 0xAA and third <= 0xAE)) {
            return 3;
        }
    }

    // U+2060-U+2064 (E2 81 A0-A4)
    if (byte == 0xE2 and remaining[1] == 0x81) {
        const third = remaining[2];
        if (third >= 0xA0 and third <= 0xA4) {
            return 3;
        }
    }

    // U+034F (CD 8F)
    if (byte == 0xCD and remaining[1] == 0x8F) {
        return 2;
    }

    // U+180E (E1 A0 8E)
    if (byte == 0xE1 and remaining[1] == 0xA0 and remaining[2] == 0x8E) {
        return 3;
    }

    // U+FEFF (EF BB BF)
    if (byte == 0xEF and remaining[1] == 0xBB and remaining[2] == 0xBF) {
        return 3;
    }

    // U+FE00-U+FE0F (EF B8 80-8F)
    if (byte == 0xEF and remaining[1] == 0xB8) {
        const third = remaining[2];
        if (third >= 0x80 and third <= 0x8F) {
            return 3;
        }
    }

    return 0;
}

/// Normalises an entry name for comparison against reserved names. Returns
/// the number of bytes in the normalised form, or an error if the name is
/// too long to normalise.
///
/// Normalisation steps, in order:
/// 1. Strips every ignorable code point (zero-width characters and similar)
/// 2. Strips NTFS alternate data stream suffix (everything from first `:`)
/// 3. Strips trailing dots and spaces, repeatedly
/// 4. Lowercases ASCII
///
/// The result is written to a fixed-size output buffer. If the input name
/// is longer than the buffer, an error is returned rather than truncating,
/// since truncation is a bypass (a very long name ending in `.git` must not
/// become `.git` by being cut short).
fn normaliseEntryName(name: []const u8, out: []u8) Error!usize {
    if (name.len == 0) return 0;

    var out_idx: usize = 0;
    var in_idx: usize = 0;

    // Step 1 & 2: Strip ignorable code points and NTFS alternate data stream.
    while (in_idx < name.len) {
        const byte = name[in_idx];

        // Check for ignorable code point.
        const zw_len = isZeroWidthChar(byte, name[in_idx..]);
        if (zw_len > 0) {
            in_idx += zw_len;
            continue;
        }

        // Strip everything from `:` onward (NTFS alternate data stream).
        if (byte == ':') {
            break;
        }

        // Copy regular byte.
        if (out_idx >= out.len) return error.NameTooLong;
        out[out_idx] = byte;
        out_idx += 1;
        in_idx += 1;
    }

    // Step 3: Strip trailing dots and spaces, repeatedly, until none remain.
    while (out_idx > 0 and (out[out_idx - 1] == '.' or out[out_idx - 1] == ' ')) {
        out_idx -= 1;
    }

    // Step 4: Lowercase ASCII.
    for (out[0..out_idx]) |*byte| {
        byte.* = std.ascii.toLower(byte.*);
    }

    return out_idx;
}

/// A tree entry name is a single path component by definition. Anything
/// else -- empty, `.` or `..`, a name carrying its own separator, an
/// absolute path, or the name this module reserves for its own temp file
/// -- is corrupt or hostile data, and is rejected here, before it is ever
/// joined to a path. Names that refer to the repository directory (`.git`
/// in any case variant, or the NTFS short name) or attempts to hide it
/// using zero-width characters are also rejected.
fn validateEntryName(name: []const u8) Error!void {
    if (name.len == 0) return error.PathEscapesWorktree;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.PathEscapesWorktree;
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return error.PathEscapesWorktree;
    if (isAbsolutePath(name)) return error.PathEscapesWorktree;
    if (std.mem.eql(u8, name, reserved_tmp_name)) return error.NameReservedForCheckout;

    // Normalise the name and check against reserved names.
    var norm_buf: [256]u8 = undefined;
    const norm_len = try normaliseEntryName(name, &norm_buf);
    const normalised = norm_buf[0..norm_len];

    // Reject if normalised form is `.git`.
    if (core_mod.isDotGitName(normalised)) return error.NameReservedForRepository;

    // Reject if normalised form is `git~` followed by one or more digits.
    if (normalised.len >= 5 and std.mem.startsWith(u8, normalised, "git~")) {
        const suffix = normalised[4..];
        var all_digits = true;
        for (suffix) |byte| {
            if (!std.ascii.isDigit(byte)) {
                all_digits = false;
                break;
            }
        }
        if (all_digits) return error.NameReservedForRepository;
    }
}

const ExistingKind = enum { absent, file, directory, symlink, other };

fn statExisting(dir: std.Io.Dir, io: std.Io, name: []const u8) Error!ExistingKind {
    const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return error.IoFailed,
    };
    return switch (st.kind) {
        .directory => .directory,
        .sym_link => .symlink,
        .file => .file,
        else => .other,
    };
}

/// Removes whatever currently occupies `name`, whole, so a fresh entry can
/// be written in its place.
fn clearExisting(dir: std.Io.Dir, io: std.Io, name: []const u8, kind: ExistingKind) Error!void {
    switch (kind) {
        .absent => {},
        .directory => dir.deleteTree(io, name) catch return error.IoFailed,
        .file, .symlink, .other => dir.deleteFile(io, name) catch return error.IoFailed,
    }
}

const WantedKind = enum { file, symlink, directory };

fn matchesKind(existing: ExistingKind, wanted: WantedKind) bool {
    return switch (wanted) {
        .file => existing == .file,
        .symlink => existing == .symlink,
        .directory => existing == .directory,
    };
}

const Disposition = enum { skip, proceed };

/// Decides whether an entry gets written, given what (if anything) already
/// occupies its path. See the module doc comment for what each `Strategy`
/// field means here.
fn decide(existing: ExistingKind, wanted: WantedKind, strategy: Strategy) Disposition {
    if (existing == .absent) {
        // A directory that is not there yet is scaffolding, not content:
        // there is nothing of the caller's to protect by refusing to
        // create it, so this needs no flag, the same as `mkdir -p` would.
        if (wanted == .directory) return .proceed;
        return if (strategy.recreate_missing or strategy.force) .proceed else .skip;
    }
    if (matchesKind(existing, wanted)) {
        // An existing directory holds no content of its own to protect;
        // only its children do, each against its own entry.
        if (wanted == .directory) return .proceed;
        return if (strategy.force) .proceed else .skip;
    }
    return if (strategy.force or strategy.recreate_missing) .proceed else .skip;
}

fn reportCorrupt(diag: ?*?Diagnostic, gpa: Allocator, detail: []const u8) void {
    if (!core_mod.wants(diag)) return;
    const dup = gpa.dupe(u8, detail) catch null;
    core_mod.report(diag, gpa, .{ .kind = .corrupt_object, .path = null, .detail = dup });
}

fn checkoutBlob(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    dir: std.Io.Dir,
    entry: Tree.Entry,
    path_prefix: []const u8,
    filtering: ?*const Filtering,
    strategy: Strategy,
    diag: ?*?Diagnostic,
    tmp_name: []const u8,
) Error!void {
    const existing = try statExisting(dir, io, entry.name);
    if (decide(existing, .file, strategy) == .skip) return;

    // The plan is worked out before anything on disk is touched, so a
    // path naming a driver this cannot run leaves the worktree as it was
    // rather than half written.
    var smudge: ?SmudgePlan = null;
    if (filtering) |f| {
        const path = try joinPath(gpa, path_prefix, entry.name);
        defer gpa.free(path);
        const p = attr_mod.plan(f.attrs.lookup(path), f.core);
        if (p.filter) |driver| {
            reportUnsupportedFilter(diag, gpa, path, driver);
            return error.UnsupportedFilter;
        }
        var encoding: ?attr_mod.Encoding = null;
        if (p.encoding) |name| {
            encoding = attr_mod.Encoding.parse(name) orelse {
                reportUnsupportedEncoding(diag, gpa, path, name);
                return error.UnsupportedEncoding;
            };
        }
        smudge = .{ .plan = p, .encoding = encoding };
    }

    if (existing != .absent) try clearExisting(dir, io, entry.name, existing);

    {
        var file = dir.createFile(io, tmp_name, .{}) catch return error.IoFailed;
        errdefer dir.deleteFile(io, tmp_name) catch {};
        defer file.close(io);

        if (smudge) |s| {
            try writeSmudged(gpa, io, odb, file, entry, s, diag);
        } else {
            var write_buf: [8192]u8 = undefined;
            var fw = file.writer(io, &write_buf);
            const kind = try odb.read(entry.oid, &fw.interface, diag);
            if (kind != .blob) {
                reportCorrupt(diag, gpa, "tree entry names a blob but the object is not one");
                return error.CorruptObject;
            }
            fw.end() catch return error.IoFailed;
        }

        if (entry.mode == .blob_executable) {
            file.setPermissions(io, @fromBackingInt(@intCast(0o755))) catch return error.IoFailed;
        }
    }

    // `errdefer` above only unwinds while control is still inside that
    // block; by the time `rename` runs, the block has already exited
    // normally, so a failed rename needs its own explicit cleanup to
    // avoid leaving `tmp_name` behind.
    dir.rename(tmp_name, dir, entry.name, io) catch {
        dir.deleteFile(io, tmp_name) catch {};
        return error.IoFailed;
    };
}

/// Mirrors `Odb.readAlloc`'s own bound-then-read shape, but keeps the
/// `ObjectKind` `readAlloc` itself discards: a symlink's target is stored
/// as an ordinary blob, and a tree entry claiming `.symlink` for something
/// that is not one is corrupt data, worth telling apart from a merely
/// oversized object.
fn readSmallObject(gpa: Allocator, odb: *Odb, oid: Oid, max_size: usize, diag: ?*?Diagnostic) Error!struct { kind: ObjectKind, bytes: []u8 } {
    const buf = try gpa.alloc(u8, max_size);
    var w: std.Io.Writer = .fixed(buf);
    if (odb.read(oid, &w, diag)) |kind| {
        const written = w.buffered().len;
        return .{ .kind = kind, .bytes = try gpa.realloc(buf, written) };
    } else |err| {
        gpa.free(buf);
        const info = odb.stat(oid) catch |stat_err| return stat_err;
        if (info.size > max_size) return error.ObjectTooLarge;
        return err;
    }
}

fn checkoutSymlink(gpa: Allocator, io: std.Io, odb: *Odb, dir: std.Io.Dir, entry: Tree.Entry, strategy: Strategy, diag: ?*?Diagnostic) Error!void {
    const existing = try statExisting(dir, io, entry.name);
    if (decide(existing, .symlink, strategy) == .skip) return;
    if (existing != .absent) try clearExisting(dir, io, entry.name, existing);

    const obj = try readSmallObject(gpa, odb, entry.oid, max_symlink_target_len, diag);
    defer gpa.free(obj.bytes);
    if (obj.kind != .blob) {
        reportCorrupt(diag, gpa, "tree entry names a symlink but the object is not a blob");
        return error.CorruptObject;
    }

    dir.symLink(io, obj.bytes, entry.name, .{}) catch return error.IoFailed;
}

fn checkoutSubtree(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    dir: std.Io.Dir,
    entry: Tree.Entry,
    path_prefix: []const u8,
    filtering: ?*const Filtering,
    strategy: Strategy,
    diag: ?*?Diagnostic,
) Error!void {
    const existing = try statExisting(dir, io, entry.name);
    if (decide(existing, .directory, strategy) == .skip) return;
    if (existing != .absent and existing != .directory) try clearExisting(dir, io, entry.name, existing);
    if (existing != .directory) {
        dir.createDir(io, entry.name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return error.IoFailed,
        };
    }

    var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch return error.IoFailed;
    defer sub.close(io);

    // The prefix is only needed when there are attributes to look a path
    // up in, so a default checkout allocates nothing for it.
    if (filtering == null) {
        try checkoutInto(gpa, io, odb, sub, entry.oid, "", null, strategy, diag);
        return;
    }
    const sub_prefix = try joinPath(gpa, path_prefix, entry.name);
    defer gpa.free(sub_prefix);
    try checkoutInto(gpa, io, odb, sub, entry.oid, sub_prefix, filtering, strategy, diag);
}

fn joinPath(gpa: Allocator, prefix: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (prefix.len == 0) return gpa.dupe(u8, name);
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, name });
}

/// A gitlink names a commit in another repository, one this `Odb` has
/// never heard of and never reads: the empty directory left here is all
/// `checkoutTree` ever does with one. `ziggit-submodule`, in a later task,
/// decides whether to populate it.
fn checkoutGitlink(io: std.Io, dir: std.Io.Dir, entry: Tree.Entry, strategy: Strategy) Error!void {
    const existing = try statExisting(dir, io, entry.name);
    if (decide(existing, .directory, strategy) == .skip) return;
    if (existing != .absent and existing != .directory) try clearExisting(dir, io, entry.name, existing);
    if (existing != .directory) {
        dir.createDir(io, entry.name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return error.IoFailed,
        };
    }
}

/// The name `removeUntracked` never deletes, at any depth it is called at.
///
/// A tree never names its own repository directory, so a literal reading of
/// "delete whatever the tree does not name" would delete it too. At the top
/// of a worktree that is the checkout's own `.git`; a linked worktree keeps
/// that as a file rather than a directory, so the check is on the name, not
/// the kind. Below the top, a directory named `.git` is a nested
/// repository's or a submodule's own, and is exactly as destructive to
/// remove; git itself refuses to descend into a nested repository during
/// `clean` for the same reason. `removeUntracked` runs once per directory
/// `checkoutInto` visits, at every depth, so excluding this name here
/// excludes it at every depth alike, with no separate top-level case to
/// maintain.
const protected_repo_name = ".git";

/// Deletes every entry of `dir` that no entry of `tree` names, except
/// `protected_repo_name`. Names are collected before anything is deleted, so
/// removing an entry never disturbs the directory iteration that found it.
fn removeUntracked(gpa: Allocator, io: std.Io, dir: std.Io.Dir, tree: Tree) Error!void {
    var doomed: std.ArrayList([]u8) = .empty;
    defer {
        for (doomed.items) |name| gpa.free(name);
        doomed.deinit(gpa);
    }

    var it = dir.iterate();
    while (it.next(io) catch return error.IoFailed) |item| {
        if (std.mem.eql(u8, item.name, protected_repo_name)) continue;
        if (tree.find(item.name) != null) continue;
        const owned = try gpa.dupe(u8, item.name);
        errdefer gpa.free(owned);
        try doomed.append(gpa, owned);
    }

    for (doomed.items) |name| {
        const kind = try statExisting(dir, io, name);
        switch (kind) {
            .absent => {},
            .directory => dir.deleteTree(io, name) catch return error.IoFailed,
            .file, .symlink, .other => dir.deleteFile(io, name) catch return error.IoFailed,
        }
    }
}

// Test helpers: a bare `Odb` over its own "objects" directory, and a
// separate "worktree" directory, both under one temp dir, matching how a
// real repository keeps its objects apart from what a checkout writes.
//
// `Odb.init` keeps and reuses the exact directory handle it is given for
// as long as the `Odb` lives; closing that handle out from under it while
// still in use, the way returning it from a helper and closing it there
// would, invalidates every read and write that comes after. `TestRepo`
// owns both handles for the whole test and closes them only once, in
// `deinit`.
const TestRepo = struct {
    objects_dir: std.Io.Dir,
    worktree: std.Io.Dir,
    odb: Odb,

    fn open(gpa: Allocator, io: std.Io, dir: std.Io.Dir) !TestRepo {
        try dir.createDirPath(io, "objects");
        var objects_dir = try dir.openDir(io, "objects", .{ .iterate = true });
        errdefer objects_dir.close(io);
        const odb = try Odb.init(gpa, io, objects_dir, .sha1, .{});

        try dir.createDirPath(io, "worktree");
        const worktree = try dir.openDir(io, "worktree", .{ .iterate = true });

        return .{ .objects_dir = objects_dir, .worktree = worktree, .odb = odb };
    }

    fn deinit(self: *TestRepo, io: std.Io) void {
        self.odb.deinit();
        self.objects_dir.close(io);
        self.worktree.close(io);
    }
};

/// Sorts `entries`, serializes them, and writes the result as a tree
/// object. `entries` is mutated in place by the sort.
fn writeTree(gpa: Allocator, odb: *Odb, entries: []Tree.Entry) !Oid {
    Tree.sortEntries(entries);
    var aw = try std.Io.Writer.Allocating.initCapacity(gpa, 256);
    defer aw.deinit();
    const t: Tree = .{ .entries = entries };
    try t.write(&aw.writer);
    return odb.write(.tree, aw.writer.buffered(), null);
}

const populate: Strategy = .{ .recreate_missing = true };

fn readAllAlloc(gpa: Allocator, io: std.Io, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    var file = try dir.openFile(io, sub_path, .{});
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var freader = file.reader(io, &buf);
    return freader.interface.allocRemaining(gpa, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return freader.err.?,
        error.StreamTooLong => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn expectPathEscapes(gpa: Allocator, io: std.Io, odb: *Odb, worktree: std.Io.Dir, name: []const u8) !void {
    const bogus_oid = try Oid.parse(.sha1, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = name, .oid = bogus_oid }};
    const tree_oid = try writeTree(gpa, odb, &entries);
    try std.testing.expectError(error.PathEscapesWorktree, checkoutTree(gpa, io, odb, worktree, tree_oid, populate, null));
}

// expected

test "checkoutTree writes a blob with its exact committed bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "hello\n", null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "greeting.txt", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null);

    const bytes = try readAllAlloc(gpa, io, repo.worktree, "greeting.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("hello\n", bytes);
}

test "checkoutTree creates nested directories" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "const x = 1;\n", null);
    var inner_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "main.zig", .oid = blob_oid }};
    const inner_oid = try writeTree(gpa, &repo.odb, &inner_entries);
    var outer_entries = [_]Tree.Entry{.{ .mode = .tree, .name = "src", .oid = inner_oid }};
    const outer_oid = try writeTree(gpa, &repo.odb, &outer_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, outer_oid, populate, null);

    const bytes = try readAllAlloc(gpa, io, repo.worktree, "src/main.zig");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("const x = 1;\n", bytes);
}

test "checkoutTree honours the executable bit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "#!/bin/sh\necho hi\n", null);
    var entries = [_]Tree.Entry{.{ .mode = .blob_executable, .name = "run.sh", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null);

    const st = try repo.worktree.statFile(io, "run.sh", .{});
    try std.testing.expect(@backingInt(st.permissions) & 0o111 != 0);
}

test "checkoutTree writes a symlink as a symlink" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "target.txt", null);
    var entries = [_]Tree.Entry{.{ .mode = .symlink, .name = "link", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null);

    const st = try repo.worktree.statFile(io, "link", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, st.kind);
    var target_buf: [64]u8 = undefined;
    const n = try repo.worktree.readLink(io, "link", &target_buf);
    try std.testing.expectEqualStrings("target.txt", target_buf[0..n]);
}

test "checkoutTree creates an empty directory for a gitlink and does not recurse" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    // The gitlink's own id names a commit in another repository, one this
    // `Odb` has never heard of. If `checkoutTree` ever tried to read it as
    // a tree, this call would fail with `error.ObjectNotFound`; success
    // here is itself the proof that it never tried.
    const nonexistent_oid = try Oid.parse(.sha1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    var entries = [_]Tree.Entry{.{ .mode = .gitlink, .name = "vendor", .oid = nonexistent_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, .{}, null);

    var sub = try repo.worktree.openDir(io, "vendor", .{ .iterate = true });
    defer sub.close(io);
    var it = sub.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try it.next(io));
}

test "recreate_missing restores a file that was deleted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "hello\n", null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "config.txt", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null);
    try repo.worktree.deleteFile(io, "config.txt");

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, .{ .recreate_missing = true }, null);

    const bytes = try readAllAlloc(gpa, io, repo.worktree, "config.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("hello\n", bytes);
}

test "remove_untracked deletes a file the tree does not name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "hello\n", null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "keep.txt", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null);
    try repo.worktree.writeFile(io, .{ .sub_path = "extra.txt", .data = "untracked\n" });

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, .{ .remove_untracked = true }, null);

    try std.testing.expectError(error.FileNotFound, repo.worktree.statFile(io, "extra.txt", .{}));
    const bytes = try readAllAlloc(gpa, io, repo.worktree, "keep.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("hello\n", bytes);
}

test "remove_untracked never deletes .git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "hello\n", null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "keep.txt", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null);

    // A real repository's own `.git`, sitting right where a top-level
    // `remove_untracked` walk would otherwise find it unnamed by any tree.
    try repo.worktree.createDirPath(io, ".git");
    try repo.worktree.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try repo.worktree.writeFile(io, .{ .sub_path = "extra.txt", .data = "untracked\n" });

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, .{ .remove_untracked = true }, null);

    try std.testing.expectError(error.FileNotFound, repo.worktree.statFile(io, "extra.txt", .{}));
    const head_bytes = try readAllAlloc(gpa, io, repo.worktree, ".git/HEAD");
    defer gpa.free(head_bytes);
    try std.testing.expectEqualStrings("ref: refs/heads/main\n", head_bytes);
}

test "a blob with CRLF in it is written byte for byte, with no filtering" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const crlf_content = "line one\r\nline two\r\n";
    const blob_oid = try repo.odb.write(.blob, crlf_content, null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "crlf.txt", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null);

    const bytes = try readAllAlloc(gpa, io, repo.worktree, "crlf.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings(crlf_content, bytes);
}

test "a tree entry named .. is PathEscapesWorktree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    try expectPathEscapes(gpa, io, &repo.odb, repo.worktree, "..");
}

test "a tree entry with an absolute path is PathEscapesWorktree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    // Built from the sandbox's own real path, not a literal like
    // "/etc/passwd": an absolute path ignores the base `Dir` on POSIX, so
    // if `validateEntryName`'s absolute-path check ever regressed,
    // `statExisting` would stat whatever this string names. Keeping it
    // inside the temp dir keeps that regression from touching a real host
    // file.
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const worktree_abs_len = try repo.worktree.realPath(io, &path_buf);
    const sandboxed_absolute = try std.fmt.allocPrint(gpa, "{s}/should-not-be-touched", .{path_buf[0..worktree_abs_len]});
    defer gpa.free(sandboxed_absolute);

    try expectPathEscapes(gpa, io, &repo.odb, repo.worktree, sandboxed_absolute);
}

test "a tree entry containing a slash is PathEscapesWorktree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    try expectPathEscapes(gpa, io, &repo.odb, repo.worktree, "a/b");
}

test "checkoutTree without force refuses to overwrite a modified file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "committed\n", null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "greeting.txt", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try repo.worktree.writeFile(io, .{ .sub_path = "greeting.txt", .data = "locally modified\n" });

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, .{}, null);

    const bytes = try readAllAlloc(gpa, io, repo.worktree, "greeting.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("locally modified\n", bytes);
}

test "a checkout that fails partway leaves no partial file at the failing path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    // Write a genuine blob, then overwrite its on-disk bytes with a
    // different blob's compressed form: the path still names the first
    // object's id, but the bytes underneath now hash to something else.
    // `Odb.read` streams every one of those bytes into our destination's
    // temp file before it notices the mismatch at the very end, so this
    // proves a stream that got most of the way through still leaves
    // nothing at the real destination path.
    const oid = try repo.odb.write(.blob, &@as([4096]u8, @splat('a')), null);
    var aw = try std.Io.Writer.Allocating.initCapacity(gpa, 256);
    defer aw.deinit();
    _ = try object_mod.loose.write(.sha1, .blob, &@as([10]u8, @splat('b')), &aw.writer);

    var hex_buf: [Oid.max_formatted_length]u8 = undefined;
    const hex = oid.toHex(&hex_buf);
    var path_buf: [Oid.max_formatted_length + 1]u8 = undefined;
    @memcpy(path_buf[0..2], hex[0..2]);
    path_buf[2] = '/';
    @memcpy(path_buf[3..][0 .. hex.len - 2], hex[2..]);
    const rel_path = path_buf[0 .. hex.len + 1];
    try repo.objects_dir.writeFile(io, .{ .sub_path = rel_path, .data = aw.writer.buffered() });

    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "will-fail.txt", .oid = oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try std.testing.expectError(error.CorruptObject, checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null));

    try std.testing.expectError(error.FileNotFound, repo.worktree.statFile(io, "will-fail.txt", .{}));
    var it = repo.worktree.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try it.next(io));
}

test "a large blob streams rather than being buffered whole" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const big_len: usize = 4 * 1024 * 1024;
    const big = try gpa.alloc(u8, big_len);
    defer gpa.free(big);
    @memset(big, 'z');
    const blob_oid = try repo.odb.write(.blob, big, null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "big.bin", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    var failing = std.testing.FailingAllocator.init(gpa, .{});
    try checkoutTree(failing.allocator(), io, &repo.odb, repo.worktree, tree_oid, populate, null);

    // A whole-blob buffer would show up here as one allocation at or past
    // `big_len` (4 MiB). `checkoutInto` does pay a fixed, small cost of its
    // own reading the tree object -- `Odb.readAlloc` allocates its whole
    // `max_tree_object_len` ceiling (1 MiB) up front before it knows the
    // real, tiny size of this one-entry tree -- so the bound below is set
    // comfortably above that fixed cost and comfortably below the blob
    // itself, rather than at a fraction of `big_len`.
    try std.testing.expect(failing.allocated_bytes < 2 * 1024 * 1024);

    var out_file = try repo.worktree.openFile(io, "big.bin", .{});
    defer out_file.close(io);
    const st = try out_file.stat(io);
    try std.testing.expectEqual(@as(u64, big_len), st.size);
}

// regression

test "a tree entry with an empty name never reaches path validation, or a file write" {
    // `Tree.parse` itself already refuses an empty entry name as
    // `error.CorruptTree` -- git never writes one -- so `checkoutTree`
    // maps that to `error.CorruptObject` before `validateEntryName` ever
    // runs. `validateEntryName` still checks for an empty name on its own
    // (see below), belt and suspenders against a future, looser `Tree`.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const bogus_oid = try Oid.parse(.sha1, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "", .oid = bogus_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);
    try std.testing.expectError(error.CorruptObject, checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null));

    try std.testing.expectError(error.PathEscapesWorktree, validateEntryName(""));
}

test "a tree entry containing a backslash is PathEscapesWorktree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    try expectPathEscapes(gpa, io, &repo.odb, repo.worktree, "a\\b");
}

test "an entry named the checkout's reserved temp name is refused" {
    try std.testing.expectError(error.NameReservedForCheckout, validateEntryName(reserved_tmp_name));
}

test "a tree entry named .git is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(".git"));
}

test "a tree entry named .GIT is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(".GIT"));
}

test "a tree entry named .Git is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(".Git"));
}

test "a tree entry named git~1 is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName("git~1"));
}

test "a tree entry hiding .git behind a zero width character is refused" {
    const gpa = std.testing.allocator;
    const hidden = try std.fmt.allocPrint(gpa, ".git\u{200B}", .{});
    defer gpa.free(hidden);
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(hidden));
}

test "a tree entry named .git. is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(".git."));
}

test "a tree entry named .git followed by a space is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(".git "));
}

test "a tree entry named .git with several trailing dots and spaces is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(".git. ."));
}

test "a tree entry named .git::$INDEX_ALLOCATION is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(".git::$INDEX_ALLOCATION"));
}

test "a tree entry named .git::$DATA is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(".git::$DATA"));
}

test "a tree entry named git~2 is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName("git~2"));
}

test "a tree entry named GIT~1 is refused" {
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName("GIT~1"));
}

test "a tree entry hiding .git behind a right to left mark is refused" {
    const gpa = std.testing.allocator;
    const hidden = try std.fmt.allocPrint(gpa, ".git\u{200F}", .{});
    defer gpa.free(hidden);
    try std.testing.expectError(error.NameReservedForRepository, validateEntryName(hidden));
}

test "a tree entry name too long to normalise is refused rather than truncated" {
    // Create a name that is longer than the normalisation buffer
    const gpa = std.testing.allocator;
    const long_name = try gpa.alloc(u8, 1024);
    defer gpa.free(long_name);
    @memset(long_name, 'a');
    try std.testing.expectError(error.NameTooLong, validateEntryName(long_name));
}

test "a tree entry named .gitmodules is still allowed" {
    try validateEntryName(".gitmodules");
}

test "a tree naming the reserved temp name is refused, and no sibling is lost either way" {
    // This is the crafted tree from the collision trace: one entry named
    // exactly `reserved_tmp_name`, plus siblings on both sides of it in
    // sort order (`.` sorts low, so the reserved name would normally sort
    // before an ordinary name and after one starting with a byte below
    // '.'). Before the fix, the sibling that sorted after the reserved
    // name would reuse its temp file and silently overwrite the reserved
    // name's already-renamed content while `checkoutTree` still reported
    // success. Now the whole tree is refused the moment the walk reaches
    // the reserved name, so neither the earlier sibling's write is undone
    // nor the later sibling's ever begins.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const before_oid = try repo.odb.write(.blob, "checked out before the refusal\n", null);
    const reserved_oid = try repo.odb.write(.blob, "attacker content\n", null);
    const after_oid = try repo.odb.write(.blob, "never reached\n", null);
    var entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "!before.txt", .oid = before_oid },
        .{ .mode = .blob, .name = reserved_tmp_name, .oid = reserved_oid },
        .{ .mode = .blob, .name = "zzz-after.txt", .oid = after_oid },
    };
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try std.testing.expectError(
        error.NameReservedForCheckout,
        checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null),
    );

    // The sibling sorted, and so was checked out, before the reserved
    // name: its content survives the later refusal untouched.
    const before_bytes = try readAllAlloc(gpa, io, repo.worktree, "!before.txt");
    defer gpa.free(before_bytes);
    try std.testing.expectEqualStrings("checked out before the refusal\n", before_bytes);

    // The sibling sorted after the reserved name: the walk never reached
    // it, so it was never written at all, not silently destroyed.
    try std.testing.expectError(error.FileNotFound, repo.worktree.statFile(io, "zzz-after.txt", .{}));
}

test "checkoutTree with a default Strategy populates a fresh worktree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "hello\n", null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "greeting.txt", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    // `.{}` on its own, with no flag set, still writes: `recreate_missing`
    // defaults to `true` precisely so this is not a silent no-op.
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, .{}, null);

    const bytes = try readAllAlloc(gpa, io, repo.worktree, "greeting.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("hello\n", bytes);
}

test "checkoutTree writes no index unless asked" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob_oid = try repo.odb.write(.blob, "hello\n", null);
    var entries = [_]Tree.Entry{.{ .mode = .blob, .name = "a.txt", .oid = blob_oid }};
    const tree_oid = try writeTree(gpa, &repo.odb, &entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, populate, null);

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "index", .{}));
}

test "checkoutTree writes an index naming exactly what the tree named" {
    // The entries come from the TREE, not from a walk of the worktree. The
    // untracked file below is the difference: `remove_untracked` is off by
    // default, so a worktree walk would stage it, and the index would then
    // describe something the tree never said.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const a_oid = try repo.odb.write(.blob, "hello\n", null);
    const b_oid = try repo.odb.write(.blob, "nested\n", null);
    var inner = [_]Tree.Entry{.{ .mode = .blob, .name = "b.txt", .oid = b_oid }};
    const inner_oid = try writeTree(gpa, &repo.odb, &inner);
    var outer = [_]Tree.Entry{
        .{ .mode = .blob, .name = "a.txt", .oid = a_oid },
        .{ .mode = .tree, .name = "d", .oid = inner_oid },
    };
    const tree_oid = try writeTree(gpa, &repo.odb, &outer);

    try repo.worktree.writeFile(io, .{ .sub_path = "untracked.txt", .data = "not in the tree\n" });

    var with_index = populate;
    with_index.write_index_to = tmp.dir;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, tree_oid, with_index, null);

    var index = try Index.open(gpa, io, tmp.dir, .sha1);
    defer index.deinit();

    try std.testing.expectEqual(@as(usize, 2), index.entries.len);
    // Nested paths are recorded with their directory prefix, as git does.
    try std.testing.expectEqualStrings("a.txt", index.entries[0].path);
    try std.testing.expectEqualStrings("d/b.txt", index.entries[1].path);
    try std.testing.expect(index.entries[0].oid.eql(a_oid));
    try std.testing.expect(index.entries[1].oid.eql(b_oid));
    // The untracked file is on disk and deliberately not in the index.
    try std.testing.expect(index.find("untracked.txt") == null);
    // And each entry carries a stat block from the file checkout just wrote.
    try std.testing.expect(index.entries[0].stat.mtime_seconds != 0);
}

test "sync_from deletes a path the old tree named and the new tree does not" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const dropped = try repo.odb.write(.blob, "gone\n", null);
    const stays = try repo.odb.write(.blob, "here\n", null);
    var old_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "dropped.txt", .oid = dropped },
        .{ .mode = .blob, .name = "stays.txt", .oid = stays },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);

    var new_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "stays.txt", .oid = stays }};
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .force = true,
        .sync_from = old_tree,
    }, null);

    try std.testing.expectError(error.FileNotFound, repo.worktree.statFile(io, "dropped.txt", .{}));
    const bytes = try readAllAlloc(gpa, io, repo.worktree, "stays.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("here\n", bytes);
}

test "sync_from leaves a file no tree ever named" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const dropped = try repo.odb.write(.blob, "gone\n", null);
    var old_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "dropped.txt", .oid = dropped }};
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);

    const stays = try repo.odb.write(.blob, "here\n", null);
    var new_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "stays.txt", .oid = stays }};
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    try repo.worktree.writeFile(io, .{ .sub_path = "mine.txt", .data = "uncommitted\n" });

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .force = true,
        .sync_from = old_tree,
    }, null);

    try std.testing.expectError(error.FileNotFound, repo.worktree.statFile(io, "dropped.txt", .{}));
    const bytes = try readAllAlloc(gpa, io, repo.worktree, "mine.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("uncommitted\n", bytes);
}

test "sync_from removes a directory it emptied, and keeps one still holding a file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob = try repo.odb.write(.blob, "x\n", null);
    var emptied_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "only.txt", .oid = blob }};
    const emptied = try writeTree(gpa, &repo.odb, &emptied_entries);
    var occupied_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "only.txt", .oid = blob }};
    const occupied = try writeTree(gpa, &repo.odb, &occupied_entries);

    var old_entries = [_]Tree.Entry{
        .{ .mode = .tree, .name = "emptied", .oid = emptied },
        .{ .mode = .tree, .name = "occupied", .oid = occupied },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);

    const keeper = try repo.odb.write(.blob, "k\n", null);
    var new_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "root.txt", .oid = keeper }};
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    try repo.worktree.writeFile(io, .{ .sub_path = "occupied/mine.txt", .data = "uncommitted\n" });

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .force = true,
        .sync_from = old_tree,
    }, null);

    try std.testing.expectError(error.FileNotFound, repo.worktree.statFile(io, "emptied", .{}));
    try std.testing.expectError(error.FileNotFound, repo.worktree.statFile(io, "occupied/only.txt", .{}));
    const bytes = try readAllAlloc(gpa, io, repo.worktree, "occupied/mine.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("uncommitted\n", bytes);
}

test "sync_from leaves a submodule's own checkout in place" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const commit_oid = try repo.odb.write(.blob, "pretend commit\n", null);
    var old_entries = [_]Tree.Entry{.{ .mode = .gitlink, .name = "sub", .oid = commit_oid }};
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);

    const blob = try repo.odb.write(.blob, "x\n", null);
    var new_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "root.txt", .oid = blob }};
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    try repo.worktree.writeFile(io, .{ .sub_path = "sub/tracked-by-the-submodule.txt", .data = "theirs\n" });

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .force = true,
        .sync_from = old_tree,
    }, null);

    const bytes = try readAllAlloc(gpa, io, repo.worktree, "sub/tracked-by-the-submodule.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("theirs\n", bytes);
}

test "a checkout with no sync_from deletes nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const dropped = try repo.odb.write(.blob, "gone\n", null);
    var old_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "dropped.txt", .oid = dropped }};
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);

    const stays = try repo.odb.write(.blob, "here\n", null);
    var new_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "stays.txt", .oid = stays }};
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .force = true }, null);

    const bytes = try readAllAlloc(gpa, io, repo.worktree, "dropped.txt");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("gone\n", bytes);
}

/// One path's resolved smudge rules, worked out before any write starts.
const SmudgePlan = struct {
    plan: attr_mod.Plan,
    encoding: ?attr_mod.Encoding,
};

/// Allocation budget for one blob read whole so it can be filtered. A path
/// past this is refused rather than written unfiltered, because writing it
/// unfiltered is the answer that silently lies about the bytes.
const max_filtered_blob_len: usize = 256 << 20;

/// Writes `entry`'s blob through the smudge direction.
///
/// The order is git's, measured: line endings and `$Id$` act on the UTF-8
/// the blob holds, and the encoding conversion is the outermost step on
/// the worktree side.
fn writeSmudged(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    file: std.Io.File,
    entry: Tree.Entry,
    s: SmudgePlan,
    diag: ?*?Diagnostic,
) Error!void {
    const info = try odb.stat(entry.oid);
    if (info.kind != .blob) {
        reportCorrupt(diag, gpa, "tree entry names a blob but the object is not one");
        return error.CorruptObject;
    }

    var content = try odb.readAlloc(gpa, entry.oid, max_filtered_blob_len, diag);
    defer gpa.free(content);

    if (s.plan.worktree_eol == .crlf and
        attr_mod.smudgeTranslates(s.plan.kind, content))
    {
        if (try attr_mod.smudgeLineEndings(gpa, content)) |converted| {
            gpa.free(content);
            content = converted;
        }
    }

    if (s.plan.ident) {
        if (try attr_mod.smudgeIdent(gpa, content, entry.oid)) |expanded| {
            gpa.free(content);
            content = expanded;
        }
    }

    if (s.encoding) |e| {
        if (try attr_mod.fromUtf8(gpa, e, content)) |encoded| {
            gpa.free(content);
            content = encoded;
        }
    }

    var write_buf: [8192]u8 = undefined;
    var fw = file.writer(io, &write_buf);
    fw.interface.writeAll(content) catch return error.IoFailed;
    fw.end() catch return error.IoFailed;
}

fn reportUnsupportedFilter(diag: ?*?Diagnostic, gpa: Allocator, path: []const u8, driver: []const u8) void {
    if (!core_mod.wants(diag)) return;
    const owned_path = gpa.dupe(u8, path) catch null;
    const detail = std.fmt.allocPrint(
        gpa,
        "the path names the '{s}' filter driver, which is a shell command this library cannot run",
        .{driver},
    ) catch null;
    core_mod.report(diag, gpa, .{ .kind = .io, .path = owned_path, .detail = detail });
}

fn reportUnsupportedEncoding(diag: ?*?Diagnostic, gpa: Allocator, path: []const u8, name: []const u8) void {
    if (!core_mod.wants(diag)) return;
    const owned_path = gpa.dupe(u8, path) catch null;
    const detail = std.fmt.allocPrint(
        gpa,
        "working-tree-encoding '{s}' needs a charset library this build does not have",
        .{name},
    ) catch null;
    core_mod.report(diag, gpa, .{ .kind = .io, .path = owned_path, .detail = detail });
}

/// Adapts an `Odb` to the reader `ziggit-attr` takes. That module reads
/// objects through a vtable rather than importing `ziggit-odb`, because
/// `ziggit-odb` imports `ziggit-index` and `ziggit-index` needs the same
/// module for the clean direction.
fn odbReadAlloc(ctx: *anyopaque, gpa: Allocator, oid: Oid, max: usize) attr_mod.FromTreeError![]u8 {
    const odb: *Odb = @ptrCast(@alignCast(ctx));
    return odb.readAlloc(gpa, oid, max, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.CorruptObject, error.CorruptPack, error.CorruptDelta => error.CorruptObject,
        else => error.ObjectUnreadable,
    };
}

fn odbReader(odb: *Odb) attr_mod.ObjectReader {
    return .{ .ctx = @ptrCast(odb), .readAlloc = odbReadAlloc };
}

/// Every path in `tree_oid` whose attributes name a clean or smudge
/// driver, without checking anything out.
///
/// This is the question a caller asks before a checkout: `checkoutTree`
/// with `filters: .apply` refuses such a path with
/// `error.UnsupportedFilter`, and this says in advance which paths would
/// do it and which driver each names. An empty answer means a filtered
/// checkout will not be refused for this reason.
///
/// `ziggit-attr` reads objects through a vtable rather than importing
/// `ziggit-odb`, so this wraps the database the caller already holds.
pub fn unsupportedFilters(
    gpa: Allocator,
    odb: *Odb,
    tree_oid: Oid,
) attr_mod.FromTreeError![]attr_mod.Unsupported {
    return attr_mod.unsupportedFilters(gpa, odbReader(odb), odb.format, tree_oid);
}

test "sync_from keeps the inode and mtime of a file the trees share" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const same = try repo.odb.write(.blob, "same\n", null);
    const v1 = try repo.odb.write(.blob, "v1\n", null);
    const v2 = try repo.odb.write(.blob, "v2\n", null);
    var old_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "same.txt", .oid = same },
        .{ .mode = .blob, .name = "moves.txt", .oid = v1 },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "same.txt", .oid = same },
        .{ .mode = .blob, .name = "moves.txt", .oid = v2 },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    const before = try repo.worktree.statFile(io, "same.txt", .{});

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .sync_from = old_tree }, null);

    const after = try repo.worktree.statFile(io, "same.txt", .{});
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expect(before.mtime.nanoseconds == after.mtime.nanoseconds);
    const moved = try readAllAlloc(gpa, io, repo.worktree, "moves.txt");
    defer gpa.free(moved);
    try std.testing.expectEqualStrings("v2\n", moved);
}

test "sync_from keeps a local edit on an unchanged path, with and without force" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |force| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try TestRepo.open(gpa, io, tmp.dir);
        defer repo.deinit(io);

        const same = try repo.odb.write(.blob, "same\n", null);
        const v1 = try repo.odb.write(.blob, "v1\n", null);
        const v2 = try repo.odb.write(.blob, "v2\n", null);
        var old_entries = [_]Tree.Entry{
            .{ .mode = .blob, .name = "same.txt", .oid = same },
            .{ .mode = .blob, .name = "moves.txt", .oid = v1 },
        };
        const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
        var new_entries = [_]Tree.Entry{
            .{ .mode = .blob, .name = "same.txt", .oid = same },
            .{ .mode = .blob, .name = "moves.txt", .oid = v2 },
        };
        const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

        try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
        try repo.worktree.writeFile(io, .{ .sub_path = "same.txt", .data = "mine\n" });

        try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .force = force, .sync_from = old_tree }, null);

        const bytes = try readAllAlloc(gpa, io, repo.worktree, "same.txt");
        defer gpa.free(bytes);
        try std.testing.expectEqualStrings("mine\n", bytes);
    }
}

test "sync_from refuses a changed path with a local edit unless force is set" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const v1 = try repo.odb.write(.blob, "v1\n", null);
    const v2 = try repo.odb.write(.blob, "v2\n", null);
    const other1 = try repo.odb.write(.blob, "o1\n", null);
    const other2 = try repo.odb.write(.blob, "o2\n", null);
    var old_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "a.txt", .oid = v1 },
        .{ .mode = .blob, .name = "b.txt", .oid = other1 },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "a.txt", .oid = v2 },
        .{ .mode = .blob, .name = "b.txt", .oid = other2 },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    try repo.worktree.writeFile(io, .{ .sub_path = "a.txt", .data = "mine\n" });

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .sync_from = old_tree,
    }, &diag));
    try std.testing.expectEqualStrings("a.txt", diag.?.path.?);
    try std.testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "would be overwritten:\n\ta.txt") != null);

    // Nothing was written, not even the clean path.
    const a = try readAllAlloc(gpa, io, repo.worktree, "a.txt");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("mine\n", a);
    const b = try readAllAlloc(gpa, io, repo.worktree, "b.txt");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("o1\n", b);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .force = true, .sync_from = old_tree }, null);
    const a2 = try readAllAlloc(gpa, io, repo.worktree, "a.txt");
    defer gpa.free(a2);
    try std.testing.expectEqualStrings("v2\n", a2);
}

test "sync_from never opens a subtree both trees share" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const inner = try repo.odb.write(.blob, "inner\n", null);
    var sub_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "f.txt", .oid = inner }};
    const sub_tree = try writeTree(gpa, &repo.odb, &sub_entries);
    const v1 = try repo.odb.write(.blob, "v1\n", null);
    const v2 = try repo.odb.write(.blob, "v2\n", null);
    var old_entries = [_]Tree.Entry{
        .{ .mode = .tree, .name = "shared", .oid = sub_tree },
        .{ .mode = .blob, .name = "top.txt", .oid = v1 },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .tree, .name = "shared", .oid = sub_tree },
        .{ .mode = .blob, .name = "top.txt", .oid = v2 },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    // Without permission on the directory, any open or stat inside it fails.
    try repo.worktree.setFilePermissions(io, "shared", @fromBackingInt(@intCast(0)), .{});
    defer repo.worktree.setFilePermissions(io, "shared", @fromBackingInt(@intCast(0o755)), .{}) catch {};
    if (repo.worktree.openDir(io, "shared", .{ .iterate = true })) |probe| {
        var opened = probe;
        opened.close(io);
        return error.SkipZigTest;
    } else |_| {}

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .sync_from = old_tree }, null);

    const top = try readAllAlloc(gpa, io, repo.worktree, "top.txt");
    defer gpa.free(top);
    try std.testing.expectEqualStrings("v2\n", top);
}

fn oneEntryTree(gpa: Allocator, odb: *Odb, mode: core_mod.FileMode, name: []const u8, oid: Oid) !Oid {
    var entries = [_]Tree.Entry{.{ .mode = mode, .name = name, .oid = oid }};
    return writeTree(gpa, odb, &entries);
}

fn expectFile(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, want: []const u8) !void {
    const bytes = try readAllAlloc(gpa, io, dir, path);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings(want, bytes);
}

test "sync_from turns a file into a directory and back" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob = try repo.odb.write(.blob, "x\n", null);
    const dir_tree = try oneEntryTree(gpa, &repo.odb, .blob, "x", blob);
    const as_file = try oneEntryTree(gpa, &repo.odb, .blob, "a", blob);
    const as_dir = try oneEntryTree(gpa, &repo.odb, .tree, "a", dir_tree);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, as_file, populate, null);
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, as_dir, .{ .sync_from = as_file }, null);
    try expectFile(gpa, io, repo.worktree, "a/x", "x\n");

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, as_file, .{ .sync_from = as_dir }, null);
    try expectFile(gpa, io, repo.worktree, "a", "x\n");
}

test "sync_from refuses a directory that holds untracked files unless force is set" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob = try repo.odb.write(.blob, "x\n", null);
    const dir_tree = try oneEntryTree(gpa, &repo.odb, .blob, "x", blob);
    const as_dir = try oneEntryTree(gpa, &repo.odb, .tree, "a", dir_tree);
    const as_file = try oneEntryTree(gpa, &repo.odb, .blob, "a", blob);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, as_dir, populate, null);
    try repo.worktree.writeFile(io, .{ .sub_path = "a/u", .data = "mine\n" });

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, as_file, .{
        .sync_from = as_dir,
    }, &diag));
    try std.testing.expectEqualStrings("a", diag.?.path.?);
    try expectFile(gpa, io, repo.worktree, "a/u", "mine\n");
    try expectFile(gpa, io, repo.worktree, "a/x", "x\n");

    // Git's forced checkout removes the directory as well.
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, as_file, .{ .force = true, .sync_from = as_dir }, null);
    try expectFile(gpa, io, repo.worktree, "a", "x\n");
}

const NewOnlyCase = enum { same_bytes, other_bytes, symlink, non_empty_dir };

test "sync_from refuses a path only the new tree has when the worktree already holds something there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]NewOnlyCase{ .same_bytes, .other_bytes, .symlink, .non_empty_dir }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try TestRepo.open(gpa, io, tmp.dir);
        defer repo.deinit(io);

        const keep = try repo.odb.write(.blob, "keep\n", null);
        const fresh = try repo.odb.write(.blob, "new\n", null);
        var old_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "keep", .oid = keep }};
        const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
        var new_entries = [_]Tree.Entry{
            .{ .mode = .blob, .name = "keep", .oid = keep },
            .{ .mode = .blob, .name = "n", .oid = fresh },
        };
        const new_tree = try writeTree(gpa, &repo.odb, &new_entries);
        try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);

        switch (case) {
            .same_bytes => try repo.worktree.writeFile(io, .{ .sub_path = "n", .data = "new\n" }),
            .other_bytes => try repo.worktree.writeFile(io, .{ .sub_path = "n", .data = "mine\n" }),
            .symlink => try repo.worktree.symLink(io, "elsewhere", "n", .{}),
            .non_empty_dir => {
                try repo.worktree.createDirPath(io, "n");
                try repo.worktree.writeFile(io, .{ .sub_path = "n/u", .data = "mine\n" });
            },
        }

        var diag: ?Diagnostic = null;
        defer if (diag) |*d| d.deinit(gpa);
        try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
            .sync_from = old_tree,
        }, &diag));
        try std.testing.expectEqual(Diagnostic.Kind.local_changes, diag.?.kind);
        try std.testing.expectEqualStrings("n", diag.?.path.?);
        switch (case) {
            .same_bytes => try expectFile(gpa, io, repo.worktree, "n", "new\n"),
            .other_bytes => try expectFile(gpa, io, repo.worktree, "n", "mine\n"),
            .symlink => {
                var buf: [64]u8 = undefined;
                const len = try repo.worktree.readLink(io, "n", &buf);
                try std.testing.expectEqualStrings("elsewhere", buf[0..len]);
            },
            .non_empty_dir => try expectFile(gpa, io, repo.worktree, "n/u", "mine\n"),
        }

        try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .force = true, .sync_from = old_tree }, null);
        try expectFile(gpa, io, repo.worktree, "n", "new\n");
    }
}

test "sync_from accepts an empty directory, an untracked sibling and a gitlink directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const keep = try repo.odb.write(.blob, "keep\n", null);
    const fresh = try repo.odb.write(.blob, "new\n", null);
    const inner = try oneEntryTree(gpa, &repo.odb, .blob, "f", fresh);
    const commit = try repo.odb.write(.blob, "pretend commit id holder\n", null);
    var old_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "keep", .oid = keep }};
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "keep", .oid = keep },
        .{ .mode = .blob, .name = "n", .oid = fresh },
        .{ .mode = .tree, .name = "d", .oid = inner },
        .{ .mode = .gitlink, .name = "sm", .oid = commit },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);

    try repo.worktree.createDirPath(io, "n");
    try repo.worktree.createDirPath(io, "d");
    try repo.worktree.writeFile(io, .{ .sub_path = "d/other", .data = "mine\n" });
    try repo.worktree.createDirPath(io, "sm");
    try repo.worktree.writeFile(io, .{ .sub_path = "sm/q", .data = "mine\n" });

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .sync_from = old_tree }, null);
    try expectFile(gpa, io, repo.worktree, "n", "new\n");
    try expectFile(gpa, io, repo.worktree, "d/f", "new\n");
    try expectFile(gpa, io, repo.worktree, "d/other", "mine\n");
    try expectFile(gpa, io, repo.worktree, "sm/q", "mine\n");
}

test "sync_from refuses a new directory whose file collides with a local file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const keep = try repo.odb.write(.blob, "keep\n", null);
    const fresh = try repo.odb.write(.blob, "new\n", null);
    const inner = try oneEntryTree(gpa, &repo.odb, .blob, "f", fresh);
    var old_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "keep", .oid = keep }};
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "keep", .oid = keep },
        .{ .mode = .tree, .name = "d", .oid = inner },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);

    try repo.worktree.createDirPath(io, "d");
    try repo.worktree.writeFile(io, .{ .sub_path = "d/f", .data = "mine\n" });
    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .sync_from = old_tree,
    }, &diag));
    try std.testing.expectEqualStrings("d/f", diag.?.path.?);
    try expectFile(gpa, io, repo.worktree, "d/f", "mine\n");

    try repo.worktree.deleteFile(io, "d/f");
    try repo.worktree.deleteDir(io, "d");
    try repo.worktree.writeFile(io, .{ .sub_path = "d", .data = "mine\n" });
    try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .sync_from = old_tree,
    }, null));
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .force = true, .sync_from = old_tree }, null);
    try expectFile(gpa, io, repo.worktree, "d/f", "new\n");
}

test "sync_from refuses a dirty file inside a directory the new tree replaces" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob = try repo.odb.write(.blob, "x\n", null);
    const dir_tree = try oneEntryTree(gpa, &repo.odb, .blob, "x", blob);
    const as_dir = try oneEntryTree(gpa, &repo.odb, .tree, "a", dir_tree);
    const as_file = try oneEntryTree(gpa, &repo.odb, .blob, "a", blob);
    const gone = try writeTree(gpa, &repo.odb, &[_]Tree.Entry{});

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, as_dir, populate, null);
    try repo.worktree.writeFile(io, .{ .sub_path = "a/x", .data = "mine\n" });

    for ([_]Oid{ as_file, gone }) |target| {
        var diag: ?Diagnostic = null;
        defer if (diag) |*d| d.deinit(gpa);
        try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, target, .{
            .sync_from = as_dir,
        }, &diag));
        try std.testing.expectEqualStrings("a/x", diag.?.path.?);
        try expectFile(gpa, io, repo.worktree, "a/x", "mine\n");
    }
}

test "sync_from replaces the checkout of a gitlink only with force" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const commit = try Oid.parse(.sha1, "1111111111111111111111111111111111111111");
    const Target = enum { file, dir, dropped };
    for ([_]bool{ false, true }) |force| for ([_]Target{ .file, .dir, .dropped }) |target| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try TestRepo.open(gpa, io, tmp.dir);
        defer repo.deinit(io);

        const blob = try repo.odb.write(.blob, "x\n", null);
        const link_tree = try oneEntryTree(gpa, &repo.odb, .gitlink, "s", commit);
        const dir_tree = try oneEntryTree(gpa, &repo.odb, .blob, "x", blob);
        const new_tree = switch (target) {
            .file => try oneEntryTree(gpa, &repo.odb, .blob, "s", blob),
            .dir => try oneEntryTree(gpa, &repo.odb, .tree, "s", dir_tree),
            .dropped => try writeTree(gpa, &repo.odb, &[_]Tree.Entry{}),
        };

        try checkoutTree(gpa, io, &repo.odb, repo.worktree, link_tree, populate, null);
        try repo.worktree.createDirPath(io, "s/.git");
        try repo.worktree.writeFile(io, .{ .sub_path = "s/.git/HEAD", .data = "ref\n" });

        var diag: ?Diagnostic = null;
        defer if (diag) |*d| d.deinit(gpa);
        const result = checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
            .force = force,
            .sync_from = link_tree,
        }, &diag);

        if (target == .dropped) {
            try result;
            try expectFile(gpa, io, repo.worktree, "s/.git/HEAD", "ref\n");
        } else if (!force) {
            try std.testing.expectError(error.LocalChanges, result);
            try std.testing.expectEqualStrings("s", diag.?.path.?);
            try expectFile(gpa, io, repo.worktree, "s/.git/HEAD", "ref\n");
        } else if (target == .file) {
            try result;
            try expectFile(gpa, io, repo.worktree, "s", "x\n");
        } else {
            try result;
            try expectFile(gpa, io, repo.worktree, "s/x", "x\n");
            try expectFile(gpa, io, repo.worktree, "s/.git/HEAD", "ref\n");
        }
    };
}

test "sync_from replaces a directory holding a gitlink checkout only with force" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const commit = try Oid.parse(.sha1, "1111111111111111111111111111111111111111");
    for ([_]bool{ false, true }) |force| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try TestRepo.open(gpa, io, tmp.dir);
        defer repo.deinit(io);

        const blob = try repo.odb.write(.blob, "x\n", null);
        const link_tree = try oneEntryTree(gpa, &repo.odb, .gitlink, "s", commit);
        const old_tree = try oneEntryTree(gpa, &repo.odb, .tree, "d", link_tree);
        const new_tree = try oneEntryTree(gpa, &repo.odb, .blob, "d", blob);

        try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
        try repo.worktree.createDirPath(io, "d/s/.git");
        try repo.worktree.writeFile(io, .{ .sub_path = "d/s/.git/HEAD", .data = "ref\n" });

        var diag: ?Diagnostic = null;
        defer if (diag) |*d| d.deinit(gpa);
        const result = checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
            .force = force,
            .sync_from = old_tree,
        }, &diag);
        if (force) {
            try result;
            try expectFile(gpa, io, repo.worktree, "d", "x\n");
        } else {
            try std.testing.expectError(error.LocalChanges, result);
            try std.testing.expectEqualStrings("d", diag.?.path.?);
            try expectFile(gpa, io, repo.worktree, "d/s/.git/HEAD", "ref\n");
        }
    }
}

test "sync_from replaces an empty gitlink directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const commit = try Oid.parse(.sha1, "1111111111111111111111111111111111111111");
    const blob = try repo.odb.write(.blob, "x\n", null);
    const link_tree = try oneEntryTree(gpa, &repo.odb, .gitlink, "s", commit);
    const file_tree = try oneEntryTree(gpa, &repo.odb, .blob, "s", blob);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, link_tree, populate, null);
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, file_tree, .{ .sync_from = link_tree }, null);
    try expectFile(gpa, io, repo.worktree, "s", "x\n");

    // A file replaced by a gitlink still honours a local edit.
    try repo.worktree.writeFile(io, .{ .sub_path = "s", .data = "mine\n" });
    try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, link_tree, .{
        .sync_from = file_tree,
    }, null));
    try expectFile(gpa, io, repo.worktree, "s", "mine\n");
}

test "sync_from removes the old directory before writing a file of the same name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob = try repo.odb.write(.blob, "x\n", null);
    const other = try repo.odb.write(.blob, "c\n", null);
    const dir_tree = try oneEntryTree(gpa, &repo.odb, .blob, "x", blob);
    // Git orders the directory "a" after "a.c", and the file "a" before it.
    var old_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "a.c", .oid = other },
        .{ .mode = .tree, .name = "a", .oid = dir_tree },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "a", .oid = blob },
        .{ .mode = .blob, .name = "a.c", .oid = other },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .sync_from = old_tree }, null);
    try expectFile(gpa, io, repo.worktree, "a", "x\n");
    try expectFile(gpa, io, repo.worktree, "a.c", "c\n");

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, .{ .sync_from = new_tree }, null);
    try expectFile(gpa, io, repo.worktree, "a/x", "x\n");
    try expectFile(gpa, io, repo.worktree, "a.c", "c\n");
}

test "sync_from counts a changed executable bit as a local change" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const v1 = try repo.odb.write(.blob, "v1\n", null);
    const v2 = try repo.odb.write(.blob, "v2\n", null);
    const same = try repo.odb.write(.blob, "same\n", null);
    var old_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "b", .oid = v1 },
        .{ .mode = .blob, .name = "s", .oid = same },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "b", .oid = v2 },
        .{ .mode = .blob, .name = "s", .oid = same },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, populate, null);
    const exec = std.Io.File.Permissions.fromMode(0o755);
    try repo.worktree.setFilePermissions(io, "b", exec, .{});
    try repo.worktree.setFilePermissions(io, "s", exec, .{});

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .sync_from = old_tree,
    }, &diag));
    try std.testing.expectEqualStrings("b", diag.?.path.?);
    try expectFile(gpa, io, repo.worktree, "b", "v1\n");

    // With the bit ignored the change goes through, and the unchanged path
    // keeps its mode.
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .sync_from = old_tree, .file_mode = false }, null);
    try expectFile(gpa, io, repo.worktree, "b", "v2\n");
    const st = try repo.worktree.statFile(io, "s", .{});
    try std.testing.expect(st.permissions.toMode() & 0o100 != 0);
}

test "sync_from refuses a file standing where the new tree changes a directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const v1 = try repo.odb.write(.blob, "v1\n", null);
    const v2 = try repo.odb.write(.blob, "v2\n", null);
    const old_dir = try oneEntryTree(gpa, &repo.odb, .blob, "a", v1);
    const new_dir = try oneEntryTree(gpa, &repo.odb, .blob, "a", v2);
    const old_tree = try oneEntryTree(gpa, &repo.odb, .tree, "d", old_dir);
    const new_tree = try oneEntryTree(gpa, &repo.odb, .tree, "d", new_dir);

    try repo.worktree.writeFile(io, .{ .sub_path = "d", .data = "mine\n" });

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{
        .sync_from = old_tree,
    }, &diag));
    try std.testing.expectEqualStrings("d", diag.?.path.?);
    try expectFile(gpa, io, repo.worktree, "d", "mine\n");

    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, .{ .force = true, .sync_from = old_tree }, null);
    try expectFile(gpa, io, repo.worktree, "d/a", "v2\n");
}

test "sync_from patches the index and keeps the stat data of untouched paths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const same = try repo.odb.write(.blob, "same\n", null);
    const v1 = try repo.odb.write(.blob, "v1\n", null);
    const v2 = try repo.odb.write(.blob, "v22\n", null);
    const inner_blob = try repo.odb.write(.blob, "inner\n", null);
    var inner_entries = [_]Tree.Entry{.{ .mode = .blob, .name = "x.txt", .oid = inner_blob }};
    const inner = try writeTree(gpa, &repo.odb, &inner_entries);
    var old_entries = [_]Tree.Entry{
        .{ .mode = .tree, .name = "dir", .oid = inner },
        .{ .mode = .blob, .name = "gone.txt", .oid = v1 },
        .{ .mode = .blob, .name = "moves.txt", .oid = v1 },
        .{ .mode = .blob, .name = "same.txt", .oid = same },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .tree, .name = "dir", .oid = inner },
        .{ .mode = .blob, .name = "fresh.txt", .oid = v2 },
        .{ .mode = .blob, .name = "moves.txt", .oid = v2 },
        .{ .mode = .blob, .name = "same.txt", .oid = same },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    var with_index = populate;
    with_index.write_index_to = tmp.dir;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, with_index, null);

    // Mark the stat data of the shared paths so a second stat would show.
    {
        var idx = try Index.open(gpa, io, tmp.dir, .sha1);
        defer idx.deinit();
        const marked = try gpa.dupe(IndexEntry, idx.entries);
        defer gpa.free(marked);
        for (marked) |*e| e.stat.ino = 4242;
        try index_mod.write(.{ .gpa = gpa, .entries = marked }, io, tmp.dir, .sha1);
    }

    with_index.sync_from = old_tree;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, with_index, null);

    var idx = try Index.open(gpa, io, tmp.dir, .sha1);
    defer idx.deinit();
    try std.testing.expectEqual(@as(usize, 4), idx.entries.len);
    try std.testing.expect(idx.find("gone.txt") == null);
    try std.testing.expectEqual(@as(u32, 4242), idx.find("same.txt").?.stat.ino);
    try std.testing.expectEqual(@as(u32, 4242), idx.find("dir/x.txt").?.stat.ino);
    const moved = idx.find("moves.txt").?;
    try std.testing.expect(moved.oid.eql(v2));
    try std.testing.expect(moved.stat.ino != 4242);
    try std.testing.expectEqual(@as(u32, 4), moved.size);
    try std.testing.expect(idx.find("fresh.txt").?.oid.eql(v2));
}

test "sync_from refuses an index with an unmerged entry before it writes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const v1 = try repo.odb.write(.blob, "v1\n", null);
    const v2 = try repo.odb.write(.blob, "v2\n", null);
    const old_tree = try oneEntryTree(gpa, &repo.odb, .blob, "f.txt", v1);
    const new_tree = try oneEntryTree(gpa, &repo.odb, .blob, "f.txt", v2);

    var with_index = populate;
    with_index.write_index_to = tmp.dir;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, with_index, null);

    var conflicted = [_]IndexEntry{.{
        .path = "f.txt",
        .oid = v1,
        .mode = .blob,
        .stage = .ours,
        .size = 3,
        .stat = std.mem.zeroes(index_mod.Stat),
    }};
    try index_mod.write(.{ .gpa = gpa, .entries = &conflicted }, io, tmp.dir, .sha1);

    with_index.sync_from = old_tree;
    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try std.testing.expectError(error.UnmergedIndex, checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, with_index, &diag));
    try std.testing.expectEqual(Diagnostic.Kind.local_changes, diag.?.kind);
    try std.testing.expectEqualStrings("f.txt", diag.?.path.?);
    try expectFile(gpa, io, repo.worktree, "f.txt", "v1\n");
}

test "sync_from accepts a new path the index already holds with the new content" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |same| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try TestRepo.open(gpa, io, tmp.dir);
        defer repo.deinit(io);

        const keep = try repo.odb.write(.blob, "keep\n", null);
        const fresh = try repo.odb.write(.blob, "new\n", null);
        const staged = try repo.odb.write(.blob, "mine\n", null);
        const old_tree = try oneEntryTree(gpa, &repo.odb, .blob, "keep", keep);
        var new_entries = [_]Tree.Entry{
            .{ .mode = .blob, .name = "keep", .oid = keep },
            .{ .mode = .blob, .name = "n", .oid = fresh },
        };
        const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

        var with_index = populate;
        with_index.write_index_to = tmp.dir;
        try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, with_index, null);
        try repo.worktree.writeFile(io, .{ .sub_path = "n", .data = if (same) "new\n" else "mine\n" });

        var kept = try Index.open(gpa, io, tmp.dir, .sha1);
        defer kept.deinit();
        var entries = [_]IndexEntry{
            kept.entries[0],
            .{
                .path = "n",
                .oid = if (same) fresh else staged,
                .mode = .blob,
                .stage = .merged,
                .size = 4,
                .stat = std.mem.zeroes(index_mod.Stat),
            },
        };
        try index_mod.write(.{ .gpa = gpa, .entries = &entries }, io, tmp.dir, .sha1);

        with_index.sync_from = old_tree;
        if (!same) {
            try std.testing.expectError(error.LocalChanges, checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, with_index, null));
            try expectFile(gpa, io, repo.worktree, "n", "mine\n");
            continue;
        }
        try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, with_index, null);
        var idx = try Index.open(gpa, io, tmp.dir, .sha1);
        defer idx.deinit();
        try std.testing.expect(idx.find("n").?.oid.eql(fresh));
        try std.testing.expectEqual(@as(u32, 4), idx.find("n").?.size);
    }
}

test "the index patch skips a path the checkout did not write and records a dangling symlink" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const keep = try repo.odb.write(.blob, "keep\n", null);
    const fresh = try repo.odb.write(.blob, "new\n", null);
    const target = try repo.odb.write(.blob, "nowhere", null);
    const old_tree = try oneEntryTree(gpa, &repo.odb, .blob, "keep", keep);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "keep", .oid = keep },
        .{ .mode = .blob, .name = "n", .oid = fresh },
        .{ .mode = .symlink, .name = "l", .oid = target },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    var with_index = populate;
    with_index.write_index_to = tmp.dir;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, with_index, null);

    with_index.sync_from = old_tree;
    with_index.recreate_missing = false;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, with_index, null);
    var idx = try Index.open(gpa, io, tmp.dir, .sha1);
    defer idx.deinit();
    try std.testing.expect(idx.find("n") == null);
    try std.testing.expect(idx.find("l") == null);
    try std.testing.expect(idx.find("keep") != null);

    with_index.recreate_missing = true;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, with_index, null);
    var after = try Index.open(gpa, io, tmp.dir, .sha1);
    defer after.deinit();
    try std.testing.expect(after.find("n").?.oid.eql(fresh));
    try std.testing.expect(after.find("l").?.oid.eql(target));
}

test "collectChangedPaths frees every path when a subtree is missing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const blob = try repo.odb.write(.blob, "x\n", null);
    const present = try oneEntryTree(gpa, &repo.odb, .blob, "x", blob);
    const missing = try Oid.parse(.sha1, "2222222222222222222222222222222222222222");
    const old_tree = try oneEntryTree(gpa, &repo.odb, .tree, "d", present);
    const new_tree = try oneEntryTree(gpa, &repo.odb, .tree, "d", missing);

    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = changed.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        changed.deinit(gpa);
    }
    if (collectChangedPaths(gpa, &repo.odb, old_tree, new_tree, "", &changed, null)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
}

fn markStat(gpa: Allocator, io: std.Io, git_dir: std.Io.Dir, ino: u32) !void {
    var idx = try Index.open(gpa, io, git_dir, .sha1);
    defer idx.deinit();
    const marked = try gpa.dupe(IndexEntry, idx.entries);
    defer gpa.free(marked);
    for (marked) |*e| e.stat.ino = ino;
    try index_mod.write(.{ .gpa = gpa, .entries = marked }, io, git_dir, .sha1);
}

test "a patched index equals a full rebuild of the new tree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const commit = try Oid.parse(.sha1, "1111111111111111111111111111111111111111");
    const commit2 = try Oid.parse(.sha1, "3333333333333333333333333333333333333333");
    const v1 = try repo.odb.write(.blob, "v1\n", null);
    const v2 = try repo.odb.write(.blob, "v22\n", null);
    const same = try repo.odb.write(.blob, "same\n", null);

    const a_dir = try oneEntryTree(gpa, &repo.odb, .blob, "x", v1);
    const b_dir = try oneEntryTree(gpa, &repo.odb, .blob, "y", v1);
    var c_old_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "k1", .oid = same },
        .{ .mode = .blob, .name = "k2", .oid = v1 },
    };
    const c_old = try writeTree(gpa, &repo.odb, &c_old_entries);
    var c_new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "k1", .oid = same },
        .{ .mode = .blob, .name = "k2", .oid = v2 },
    };
    const c_new = try writeTree(gpa, &repo.odb, &c_new_entries);

    var old_entries = [_]Tree.Entry{
        .{ .mode = .tree, .name = "a", .oid = a_dir },
        .{ .mode = .blob, .name = "b", .oid = v1 },
        .{ .mode = .tree, .name = "c", .oid = c_old },
        .{ .mode = .blob, .name = "c.c", .oid = same },
        .{ .mode = .blob, .name = "cd", .oid = same },
        .{ .mode = .gitlink, .name = "keep", .oid = commit },
        .{ .mode = .gitlink, .name = "gone", .oid = commit },
    };
    const old_tree = try writeTree(gpa, &repo.odb, &old_entries);
    var new_entries = [_]Tree.Entry{
        .{ .mode = .blob, .name = "a", .oid = v2 },
        .{ .mode = .tree, .name = "b", .oid = b_dir },
        .{ .mode = .tree, .name = "c", .oid = c_new },
        .{ .mode = .blob, .name = "c.c", .oid = same },
        .{ .mode = .blob, .name = "cd", .oid = same },
        .{ .mode = .gitlink, .name = "keep", .oid = commit },
        .{ .mode = .gitlink, .name = "added", .oid = commit2 },
    };
    const new_tree = try writeTree(gpa, &repo.odb, &new_entries);

    var with_index = populate;
    with_index.write_index_to = tmp.dir;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, with_index, null);
    try markStat(gpa, io, tmp.dir, 4242);

    with_index.sync_from = old_tree;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, with_index, null);

    var patched = try Index.open(gpa, io, tmp.dir, .sha1);
    defer patched.deinit();

    var rebuilt: std.ArrayList(IndexEntry) = .empty;
    defer {
        for (rebuilt.items) |*e| e.deinit(gpa);
        rebuilt.deinit(gpa);
    }
    try collectIndexEntries(gpa, io, &repo.odb, repo.worktree, new_tree, "", &rebuilt, null);
    std.mem.sort(IndexEntry, rebuilt.items, {}, struct {
        fn lessThan(_: void, l: IndexEntry, r: IndexEntry) bool {
            return std.mem.order(u8, l.path, r.path) == .lt;
        }
    }.lessThan);

    try std.testing.expectEqual(rebuilt.items.len, patched.entries.len);
    for (rebuilt.items, patched.entries) |want, got| {
        try std.testing.expectEqualStrings(want.path, got.path);
        try std.testing.expect(want.oid.eql(got.oid));
        try std.testing.expectEqual(want.mode, got.mode);
    }

    const kept = [_][]const u8{ "c/k1", "c.c", "cd", "keep" };
    for (kept) |path| try std.testing.expectEqual(@as(u32, 4242), patched.find(path).?.stat.ino);
    const touched = [_][]const u8{ "a", "b/y", "c/k2", "added" };
    for (touched) |path| try std.testing.expect(patched.find(path).?.stat.ino != 4242);

    try std.testing.expect(patched.find("gone") == null);
    try std.testing.expect(patched.find("a/x") == null);
    try std.testing.expect(patched.find("b") == null);
    const added = patched.find("added").?;
    try std.testing.expectEqual(core_mod.FileMode.gitlink, added.mode);
    try std.testing.expect(added.oid.eql(commit2));
}

test "an index written for a tree with a gitlink keeps the entry without a directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const commit = try Oid.parse(.sha1, "1111111111111111111111111111111111111111");
    const link_tree = try oneEntryTree(gpa, &repo.odb, .gitlink, "s", commit);
    var out: std.ArrayList(IndexEntry) = .empty;
    defer {
        for (out.items) |*e| e.deinit(gpa);
        out.deinit(gpa);
    }
    try collectIndexEntries(gpa, io, &repo.odb, repo.worktree, link_tree, "", &out, null);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqual(core_mod.FileMode.gitlink, out.items[0].mode);
    try std.testing.expectEqual(@as(u32, 0), out.items[0].stat.ino);
}

test "sync_from writes the tree blob oid to the index when filters change the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try TestRepo.open(gpa, io, tmp.dir);
    defer repo.deinit(io);

    const v1 = try repo.odb.write(.blob, "a\nb\n", null);
    const v2 = try repo.odb.write(.blob, "c\nd\n", null);
    const old_tree = try oneEntryTree(gpa, &repo.odb, .blob, "f", v1);
    const new_tree = try oneEntryTree(gpa, &repo.odb, .blob, "f", v2);

    var strategy = populate;
    strategy.write_index_to = tmp.dir;
    strategy.filters = .apply;
    strategy.core = .{ .autocrlf = .on };
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, old_tree, strategy, null);

    strategy.sync_from = old_tree;
    try checkoutTree(gpa, io, &repo.odb, repo.worktree, new_tree, strategy, null);
    try expectFile(gpa, io, repo.worktree, "f", "c\r\nd\r\n");

    var idx = try Index.open(gpa, io, tmp.dir, .sha1);
    defer idx.deinit();
    try std.testing.expectEqual(@as(usize, 1), idx.entries.len);
    try std.testing.expect(idx.find("f").?.oid.eql(v2));
    try std.testing.expectEqual(@as(u32, 6), idx.find("f").?.size);
}
