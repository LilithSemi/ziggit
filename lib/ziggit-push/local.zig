//! Pushing to a repository on this filesystem without running receive-pack.
//!
//! Git runs `git-receive-pack` on the target, and that program runs the
//! target's hooks. This module opens the target directly and applies the
//! same checks receive-pack applies, so no hook and no process is involved.

const std = @import("std");
const Allocator = std.mem.Allocator;

const oid_mod = @import("ziggit-oid");
const Format = oid_mod.Format;
const Oid = oid_mod.Oid;

const core_mod = @import("ziggit-core");
const Diagnostic = core_mod.Diagnostic;
const Committer = core_mod.Committer;

const odb_mod = @import("ziggit-odb");
const Odb = odb_mod.Odb;

const repo_mod = @import("ziggit-repo");
const Repository = repo_mod.Repository;

const revwalk_mod = @import("ziggit-revwalk");

const protocol_mod = @import("protocol.zig");
const Report = protocol_mod.Report;
const RefStatus = protocol_mod.RefStatus;

const send_mod = @import("send.zig");
const Update = send_mod.Update;

const objects_mod = @import("objects.zig");

pub const Error = send_mod.Error || repo_mod.Error || error{NotFound};

pub const LocalOptions = struct {
    /// Who the target's reflog lines name. Null uses `user.name` and
    /// `user.email` from the target's config, and writes no reflog line
    /// when neither is set.
    committer: ?Committer = null,
};

const OidSet = std.AutoHashMapUnmanaged(Oid, void);

/// Pushes `updates` to the repository at `target_path` and answers with a
/// report the caller owns and must `deinit`, the same shape the network
/// push answers with.
///
/// No hook runs, while git runs pre-receive, update, post-receive and
/// post-update here. Every check receive-pack makes from configuration is
/// made, and a refused ref is reported in the result with git's own
/// reason text. `error.LeaseNotHeld` means a ref did not hold its
/// expected value and nothing was written. Objects copied before a failed
/// connectivity check or a refused update stay in the target as
/// unreachable objects.
pub fn pushLocal(
    gpa: Allocator,
    io: std.Io,
    odb: *Odb,
    f: Format,
    target_path: []const u8,
    updates: []const Update,
    options: LocalOptions,
    diag: ?*?Diagnostic,
) Error!Report {
    if (updates.len == 0) return error.NothingToPush;

    var target = try openTarget(gpa, io, target_path, options, diag);
    defer target.deinit();

    for (updates) |u| {
        if (!u.expected_old.eql(try currentOid(&target, u.name, f, diag))) return error.LeaseNotHeld;
    }

    const reasons = try gpa.alloc(?[]const u8, updates.len);
    defer gpa.free(reasons);
    @memset(reasons, null);

    var heads = try collectHeads(gpa, io, &target);
    defer freeHeads(gpa, &heads);

    for (updates, reasons) |u, *reason| {
        reason.* = refusalBeforeCopy(&target, u, heads.items);
    }

    var haves: std.ArrayList(Oid) = .empty;
    defer haves.deinit(gpa);
    var it = try target.refs.iterate("");
    defer it.deinit(gpa);
    while (it.next()) |found| {
        var ref = found;
        defer ref.deinit(gpa);
        switch (ref.target) {
            .oid => |oid| try haves.append(gpa, oid),
            .symbolic => {},
        }
    }

    var tips: std.ArrayList(Oid) = .empty;
    defer tips.deinit(gpa);
    for (updates, reasons) |u, reason| {
        if (reason == null and !u.new.isZero()) try tips.append(gpa, u.new);
    }

    const ids = try objects_mod.collect(gpa, odb, f, tips.items, haves.items, diag);
    defer gpa.free(ids);
    for (ids) |id| try copyObject(gpa, odb, &target.odb, id, diag);

    if (!try closureHeld(gpa, &target.odb, f, tips.items, haves.items, diag)) {
        return unpackFailure(gpa, updates);
    }

    const deny_nff = target.config.getBool("receive.denynonfastforwards") orelse false;
    for (updates, reasons) |u, *reason| {
        if (reason.* != null or u.new.isZero() or !isBranch(u.name)) continue;
        if ((try target.odb.stat(u.new)).kind != .commit) {
            reason.* = "invalid new value provided";
            continue;
        }
        if (!deny_nff or u.expected_old.isZero()) continue;
        if (!try revwalk_mod.isAncestor(gpa, &target, u.expected_old, u.new, diag)) {
            reason.* = "non-fast-forward";
        }
    }

    const log_message: ?[]const u8 = if (logsRefUpdates(&target) and target.refs.committer != null) "push" else null;

    var statuses: std.ArrayList(RefStatus) = .empty;
    errdefer freeStatuses(gpa, &statuses);
    for (updates, reasons) |u, reason| {
        const final = reason orelse try applyUpdate(&target, u, log_message, diag);
        const name = try gpa.dupe(u8, u.name);
        errdefer gpa.free(name);
        const text: ?[]const u8 = if (final) |r| try gpa.dupe(u8, r) else null;
        errdefer if (text) |t| gpa.free(t);
        try statuses.append(gpa, .{ .name = name, .accepted = final == null, .reason = text });
    }

    return .{ .unpacked = true, .unpack_detail = null, .refs = try statuses.toOwnedSlice(gpa), .gpa = gpa };
}

fn freeStatuses(gpa: Allocator, list: *std.ArrayList(RefStatus)) void {
    for (list.items) |s| {
        gpa.free(s.name);
        if (s.reason) |r| gpa.free(r);
    }
    list.deinit(gpa);
}

fn unpackFailure(gpa: Allocator, updates: []const Update) Allocator.Error!Report {
    const statuses = try gpa.alloc(RefStatus, updates.len);
    var built: usize = 0;
    errdefer {
        for (statuses[0..built]) |s| {
            gpa.free(s.name);
            gpa.free(s.reason.?);
        }
        gpa.free(statuses);
    }
    for (updates, statuses) |u, *s| {
        const name = try gpa.dupe(u8, u.name);
        errdefer gpa.free(name);
        const reason = try gpa.dupe(u8, "unpacker error");
        s.* = .{ .name = name, .accepted = false, .reason = reason };
        built += 1;
    }
    const detail = try gpa.dupe(u8, "missing necessary objects");
    return .{ .unpacked = false, .unpack_detail = detail, .refs = statuses, .gpa = gpa };
}

/// The refusals that need no object from the push to decide.
fn refusalBeforeCopy(target: *Repository, u: Update, heads: []const Head) ?[]const u8 {
    if (u.new.isZero() and u.expected_old.isZero()) return null;
    const checked_out = checkedOut(u.name, heads);
    if (checked_out.work_tree) {
        const policy = target.config.getString("receive.denycurrentbranch");
        if (policy != null and std.ascii.eqlIgnoreCase(policy.?, "updateinstead")) {
            if (!u.new.isZero()) return "updateInstead is not supported";
        } else if (refuses(target, "receive.denycurrentbranch")) {
            return "branch is currently checked out";
        }
    }
    if (!u.new.isZero()) return null;
    if (isBranch(u.name) and (target.config.getBool("receive.denydeletes") orelse false)) {
        return "deletion prohibited";
    }
    if (checked_out.any and refuses(target, "receive.denydeletecurrent")) {
        return "deletion of the current branch prohibited";
    }
    return null;
}

const Head = struct {
    branch: []u8,
    /// True for a worktree that has no files, such as the main one of a
    /// bare repository.
    bare: bool,
};

const CheckedOut = struct {
    any: bool,
    work_tree: bool,
};

fn checkedOut(name: []const u8, heads: []const Head) CheckedOut {
    var found: CheckedOut = .{ .any = false, .work_tree = false };
    for (heads) |h| {
        if (!std.mem.eql(u8, h.branch, name)) continue;
        found.any = true;
        if (!h.bare) found.work_tree = true;
    }
    return found;
}

fn freeHeads(gpa: Allocator, heads: *std.ArrayList(Head)) void {
    for (heads.items) |h| gpa.free(h.branch);
    heads.deinit(gpa);
}

const max_worktrees = 4096;
const max_head_file_len = 4096;

/// The branch each worktree of the target has checked out: the main one
/// and every linked one under `worktrees/`. A detached HEAD adds nothing.
fn collectHeads(gpa: Allocator, io: std.Io, target: *Repository) Error!std.ArrayList(Head) {
    var heads: std.ArrayList(Head) = .empty;
    errdefer freeHeads(gpa, &heads);

    const common = target.layout.common_dir;
    const main_bare = if (target.layout.is_linked_worktree)
        target.config.getBool("core.bare") orelse false
    else
        target.layout.is_bare;
    try appendHead(gpa, io, &heads, common, main_bare);

    var wt_dir = common.openDir(io, "worktrees", .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return heads;
        return error.IoFailed;
    };
    defer wt_dir.close(io);
    var it = wt_dir.iterate();
    for (0..max_worktrees) |_| {
        const entry = it.next(io) catch return error.IoFailed;
        const found = entry orelse break;
        if (found.kind != .directory) continue;
        var admin = wt_dir.openDir(io, found.name, .{}) catch continue;
        defer admin.close(io);
        try appendHead(gpa, io, &heads, admin, false);
    }
    return heads;
}

fn appendHead(gpa: Allocator, io: std.Io, heads: *std.ArrayList(Head), dir: std.Io.Dir, bare: bool) Error!void {
    const content = dir.readFileAlloc(io, "HEAD", gpa, .limited(max_head_file_len)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return;
    };
    defer gpa.free(content);
    const prefix = "ref: ";
    if (!std.mem.startsWith(u8, content, prefix)) return;
    const branch = std.mem.trim(u8, content[prefix.len..], " \t\r\n");
    if (branch.len == 0) return;
    const owned = try gpa.dupe(u8, branch);
    errdefer gpa.free(owned);
    try heads.append(gpa, .{ .branch = owned, .bare = bare });
}

fn isBranch(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "refs/heads/");
}

/// True when `key` is unset, true or `refuse`. Git applies the same rule to
/// the two `receive.denyCurrentBranch` style keys.
fn refuses(target: *Repository, key: []const u8) bool {
    const text = target.config.getString(key) orelse return true;
    if (std.ascii.eqlIgnoreCase(text, "refuse")) return true;
    return target.config.getBool(key) orelse false;
}

fn logsRefUpdates(target: *Repository) bool {
    const key = "core.logallrefupdates";
    const text = target.config.getString(key) orelse return !target.layout.is_bare;
    if (std.ascii.eqlIgnoreCase(text, "always")) return true;
    return target.config.getBool(key) orelse false;
}

fn applyUpdate(target: *Repository, u: Update, log_message: ?[]const u8, diag: ?*?Diagnostic) Error!?[]const u8 {
    const expected: ?Oid = if (u.expected_old.isZero()) null else u.expected_old;
    if (u.new.isZero()) {
        if (expected == null) return null;
        target.refs.delete(u.name, expected, diag) catch |err| switch (err) {
            error.CasMismatch => return "failed to lock",
            error.RefNotFound => return "failed to delete",
            error.InvalidRefName,
            error.LockContended,
            error.CorruptRefFile,
            error.InvalidReflogMessage,
            error.NoCommitterIdentity,
            error.IoFailed,
            error.OutOfMemory,
            => |e| return e,
        };
        return null;
    }
    target.refs.update(u.name, u.new, expected, log_message, diag) catch |err| switch (err) {
        error.CasMismatch => return "failed to lock",
        error.RefNotFound,
        error.InvalidRefName,
        error.LockContended,
        error.CorruptRefFile,
        error.InvalidReflogMessage,
        error.NoCommitterIdentity,
        error.IoFailed,
        error.OutOfMemory,
        => |e| return e,
    };
    return null;
}

fn currentOid(target: *Repository, name: []const u8, f: Format, diag: ?*?Diagnostic) Error!Oid {
    return target.refs.resolve(name, diag) catch |err| switch (err) {
        error.RefNotFound => Oid.zero(f),
        error.InvalidRefName,
        error.LockContended,
        error.CorruptRefFile,
        error.CasMismatch,
        error.InvalidReflogMessage,
        error.NoCommitterIdentity,
        error.IoFailed,
        error.OutOfMemory,
        => |e| e,
    };
}

fn copyObject(gpa: Allocator, source: *Odb, dest: *Odb, id: Oid, diag: ?*?Diagnostic) Error!void {
    if (try dest.exists(id)) return;
    var capture: std.Io.Writer.Allocating = .init(gpa);
    defer capture.deinit();
    const kind = try source.read(id, &capture.writer, diag);
    _ = try dest.write(kind, capture.written(), diag);
}

/// True when every object reachable from `tips` is in `odb`, stopping at an
/// id in `stop`, which the target held before the push.
fn closureHeld(
    gpa: Allocator,
    odb: *Odb,
    f: Format,
    tips: []const Oid,
    stop: []const Oid,
    diag: ?*?Diagnostic,
) Error!bool {
    var seen: OidSet = .empty;
    defer seen.deinit(gpa);
    for (stop) |s| try seen.put(gpa, s, {});

    var stack: std.ArrayList(Oid) = .empty;
    defer stack.deinit(gpa);
    for (tips) |t| {
        if (seen.contains(t)) continue;
        try seen.put(gpa, t, {});
        try stack.append(gpa, t);
    }

    var children: std.ArrayList(Oid) = .empty;
    defer children.deinit(gpa);
    while (stack.pop()) |current| {
        if (!try odb.exists(current)) return false;
        const info = try odb.stat(current);
        if (info.kind == .blob) continue;

        const payload = try odb.readAlloc(gpa, current, 64 << 20, diag);
        defer gpa.free(payload);
        children.clearRetainingCapacity();
        try objects_mod.pointsAt(gpa, f, info.kind, payload, &children);
        for (children.items) |child| {
            if (seen.contains(child)) continue;
            try seen.put(gpa, child, {});
            try stack.append(gpa, child);
        }
    }
    return true;
}

fn openTarget(gpa: Allocator, io: std.Io, path: []const u8, options: LocalOptions, diag: ?*?Diagnostic) Error!Repository {
    var dir = core_mod.openDirRelative(io, null, path) catch |err| {
        return if (err == error.FileNotFound) error.NotFound else error.IoFailed;
    };
    defer dir.close(io);
    if (!looksLikeRepoRoot(io, dir)) return error.NotFound;

    var layout = repo_mod.discover(gpa, io, dir, .{}, diag) catch |err| switch (err) {
        error.NotARepository => return error.NotFound,
        error.CorruptGitFile => return error.CorruptGitFile,
        error.IoFailed => return error.IoFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer layout.deinit(io);

    return Repository.open(gpa, io, layout, .{ .committer = options.committer }, diag);
}

/// True when `dir` itself holds a `.git` entry, or is laid out bare.
fn looksLikeRepoRoot(io: std.Io, dir: std.Io.Dir) bool {
    if (dir.statFile(io, ".git", .{}) catch null) |_| return true;

    const head_stat = dir.statFile(io, "HEAD", .{}) catch return false;
    if (head_stat.kind != .file) return false;

    var objects_dir = dir.openDir(io, "objects", .{}) catch return false;
    objects_dir.close(io);
    var refs_dir = dir.openDir(io, "refs", .{}) catch return false;
    refs_dir.close(io);
    return true;
}

const testing = std.testing;

const test_committer: Committer = .{ .name = "A U Thor", .email = "author@example.com" };
const identity_line = "A U Thor <author@example.com> 1700000000 +0000";

fn initRepo(gpa: Allocator, io: std.Io, dir: std.Io.Dir, bare: bool, config_extra: []const u8) !Repository {
    try Repository.init(gpa, io, dir, .{ .initial_branch = "main", .bare = bare });
    if (config_extra.len != 0) {
        const base = if (bare) "[core]\n\trepositoryformatversion = 0\n\tbare = true\n" else "[core]\n\trepositoryformatversion = 0\n\tbare = false\n";
        const text = try std.fmt.allocPrint(gpa, "{s}{s}", .{ base, config_extra });
        defer gpa.free(text);
        try dir.writeFile(io, .{ .sub_path = if (bare) "config" else ".git/config", .data = text });
    }
    const layout = try repo_mod.discover(gpa, io, dir, .{}, null);
    return Repository.open(gpa, io, layout, .{ .committer = test_committer }, null);
}

fn pathOf(gpa: Allocator, io: std.Io, dir: std.Io.Dir) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &buf);
    return gpa.dupe(u8, buf[0..len]);
}

fn makeCommit(gpa: Allocator, repo: *Repository, parent: ?Oid, message: []const u8) !Oid {
    const blob = try repo.odb.write(.blob, message, null);
    var tree_payload: std.Io.Writer.Allocating = .init(gpa);
    defer tree_payload.deinit();
    try tree_payload.writer.writeAll("100644 f\x00");
    try tree_payload.writer.writeAll(blob.slice());
    const tree = try repo.odb.write(.tree, tree_payload.written(), null);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var hex: [Oid.max_formatted_length]u8 = undefined;
    try out.writer.print("tree {s}\n", .{tree.toHex(&hex)});
    if (parent) |p| {
        var phex: [Oid.max_formatted_length]u8 = undefined;
        try out.writer.print("parent {s}\n", .{p.toHex(&phex)});
    }
    try out.writer.print("author {s}\ncommitter {s}\n\n{s}\n", .{ identity_line, identity_line, message });
    return repo.odb.write(.commit, out.written(), null);
}

const Fixture = struct {
    src_tmp: testing.TmpDir,
    dst_tmp: testing.TmpDir,
    src: Repository,
    dst_path: []u8,

    fn init(gpa: Allocator, io: std.Io, bare: bool, target_config: []const u8) !Fixture {
        var src_tmp = testing.tmpDir(.{ .iterate = true });
        errdefer src_tmp.cleanup();
        var src = try initRepo(gpa, io, src_tmp.dir, true, "");
        errdefer src.deinit();
        var dst_tmp = testing.tmpDir(.{ .iterate = true });
        errdefer dst_tmp.cleanup();
        var dst = try initRepo(gpa, io, dst_tmp.dir, bare, target_config);
        dst.deinit();
        return .{ .src_tmp = src_tmp, .dst_tmp = dst_tmp, .src = src, .dst_path = try pathOf(gpa, io, dst_tmp.dir) };
    }

    fn deinit(fx: *Fixture, gpa: Allocator) void {
        gpa.free(fx.dst_path);
        fx.src.deinit();
        fx.dst_tmp.cleanup();
        fx.src_tmp.cleanup();
    }

    fn reopen(fx: *Fixture, gpa: Allocator, io: std.Io) !Repository {
        const layout = try repo_mod.discover(gpa, io, fx.dst_tmp.dir, .{}, null);
        return Repository.open(gpa, io, layout, .{ .committer = test_committer }, null);
    }
};

fn pushOne(fx: *Fixture, gpa: Allocator, io: std.Io, u: Update) !Report {
    return pushLocal(gpa, io, &fx.src.odb, .sha1, fx.dst_path, &.{u}, .{ .committer = test_committer }, null);
}

test "pushLocal creates a branch and its objects are readable in the target" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    const c2 = try makeCommit(gpa, &fx.src, c1, "two");

    var rep = try pushOne(&fx, gpa, io, .create("refs/heads/topic", c2, .sha1));
    defer rep.deinit();
    try testing.expect(rep.ok());

    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expect(try dst.odb.exists(c1));
    try testing.expect((try dst.refs.resolve("refs/heads/topic", null)).eql(c2));
}

test "pushLocal writes a push reflog line in a non-bare target and none in a bare one" {
    const gpa = testing.allocator;
    const io = testing.io;
    {
        var fx = try Fixture.init(gpa, io, false, "[gc]\n\tauto = 0\n");
        defer fx.deinit(gpa);
        const c1 = try makeCommit(gpa, &fx.src, null, "one");
        var rep = try pushOne(&fx, gpa, io, .create("refs/heads/topic", c1, .sha1));
        defer rep.deinit();
        try testing.expect(rep.ok());
        var buf: [512]u8 = undefined;
        const log = try fx.dst_tmp.dir.readFile(io, ".git/logs/refs/heads/topic", &buf);
        try testing.expect(std.mem.endsWith(u8, log, "\tpush\n"));
    }
    {
        var fx = try Fixture.init(gpa, io, true, "[gc]\n\tauto = 0\n");
        defer fx.deinit(gpa);
        const c1 = try makeCommit(gpa, &fx.src, null, "one");
        var rep = try pushOne(&fx, gpa, io, .create("refs/heads/topic", c1, .sha1));
        defer rep.deinit();
        try testing.expect(rep.ok());
        try testing.expectError(error.FileNotFound, fx.dst_tmp.dir.statFile(io, "logs/refs/heads/topic", .{}));
    }
}

test "pushLocal refuses the checked out branch of a non-bare target" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, false, "");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");

    var rep = try pushOne(&fx, gpa, io, .create("refs/heads/main", c1, .sha1));
    defer rep.deinit();
    try testing.expect(!rep.ok());
    try testing.expectEqualStrings("branch is currently checked out", rep.find("refs/heads/main").?.reason.?);
    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expectError(error.RefNotFound, dst.refs.resolve("refs/heads/main", null));
}

test "pushLocal accepts the checked out branch when denyCurrentBranch is ignore" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, false, "[receive]\n\tdenyCurrentBranch = ignore\n");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");

    var rep = try pushOne(&fx, gpa, io, .create("refs/heads/main", c1, .sha1));
    defer rep.deinit();
    try testing.expect(rep.ok());
    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expect((try dst.refs.resolve("refs/heads/main", null)).eql(c1));
}

test "pushLocal accepts the checked out branch when denyCurrentBranch is warn" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, false, "[receive]\n\tdenyCurrentBranch = warn\n");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");

    var rep = try pushOne(&fx, gpa, io, .create("refs/heads/main", c1, .sha1));
    defer rep.deinit();
    try testing.expect(rep.ok());
    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expect((try dst.refs.resolve("refs/heads/main", null)).eql(c1));
}

test "pushLocal reports updateInstead as unsupported" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, false, "[receive]\n\tdenyCurrentBranch = updateInstead\n");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");

    var rep = try pushOne(&fx, gpa, io, .create("refs/heads/main", c1, .sha1));
    defer rep.deinit();
    try testing.expectEqualStrings("updateInstead is not supported", rep.find("refs/heads/main").?.reason.?);
}

test "pushLocal refuses a delete when denyDeletes is true" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "[receive]\n\tdenyDeletes = true\n");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    var first = try pushOne(&fx, gpa, io, .create("refs/heads/topic", c1, .sha1));
    first.deinit();

    var rep = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/topic", .new = .zero(.sha1), .expected_old = c1 });
    defer rep.deinit();
    try testing.expectEqualStrings("deletion prohibited", rep.find("refs/heads/topic").?.reason.?);
    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expect((try dst.refs.resolve("refs/heads/topic", null)).eql(c1));
}

test "pushLocal deletes a branch when nothing forbids it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    var first = try pushOne(&fx, gpa, io, .create("refs/heads/topic", c1, .sha1));
    first.deinit();

    var rep = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/topic", .new = .zero(.sha1), .expected_old = c1 });
    defer rep.deinit();
    try testing.expect(rep.ok());
    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expectError(error.RefNotFound, dst.refs.resolve("refs/heads/topic", null));
}

test "pushLocal refuses a rewind under denyNonFastForwards and accepts a fast forward" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "[receive]\n\tdenyNonFastForwards = true\n");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    const c2 = try makeCommit(gpa, &fx.src, c1, "two");
    const c3 = try makeCommit(gpa, &fx.src, c2, "three");

    var first = try pushOne(&fx, gpa, io, .create("refs/heads/topic", c2, .sha1));
    first.deinit();

    var ff = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/topic", .new = c3, .expected_old = c2 });
    defer ff.deinit();
    try testing.expect(ff.ok());

    var rewind = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/topic", .new = c1, .expected_old = c3 });
    defer rewind.deinit();
    try testing.expectEqualStrings("non-fast-forward", rewind.find("refs/heads/topic").?.reason.?);
    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expect((try dst.refs.resolve("refs/heads/topic", null)).eql(c3));
}

test "pushLocal with a stale expected value is LeaseNotHeld and writes nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    const c2 = try makeCommit(gpa, &fx.src, c1, "two");
    var first = try pushOne(&fx, gpa, io, .create("refs/heads/topic", c1, .sha1));
    first.deinit();

    try testing.expectError(
        error.LeaseNotHeld,
        pushOne(&fx, gpa, io, .{ .name = "refs/heads/topic", .new = c2, .expected_old = .zero(.sha1) }),
    );
    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expect((try dst.refs.resolve("refs/heads/topic", null)).eql(c1));
    try testing.expect(!try dst.odb.exists(c2));
}

test "pushLocal on a path that is not a repository is NotFound" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    try testing.expectError(error.NotFound, pushLocal(
        gpa,
        io,
        &fx.src.odb,
        .sha1,
        "/nonexistent/ziggit/target",
        &.{Update.create("refs/heads/x", c1, .sha1)},
        .{},
        null,
    ));
}

test "pushLocal refuses deleting the current branch, ahead of denyDeletes" {
    const gpa = testing.allocator;
    const io = testing.io;
    const configs = [_][]const u8{
        "[receive]\n\tdenyCurrentBranch = ignore\n",
        "[receive]\n\tdenyCurrentBranch = ignore\n\tdenyDeletes = true\n",
    };
    const wanted = [_][]const u8{ "deletion of the current branch prohibited", "deletion prohibited" };
    for (configs, wanted) |config, want| {
        var fx = try Fixture.init(gpa, io, false, config);
        defer fx.deinit(gpa);
        const c1 = try makeCommit(gpa, &fx.src, null, "one");
        var first = try pushOne(&fx, gpa, io, .create("refs/heads/main", c1, .sha1));
        first.deinit();

        var rep = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/main", .new = .zero(.sha1), .expected_old = c1 });
        defer rep.deinit();
        try testing.expectEqualStrings(want, rep.find("refs/heads/main").?.reason.?);
        var dst = try fx.reopen(gpa, io);
        defer dst.deinit();
        try testing.expect((try dst.refs.resolve("refs/heads/main", null)).eql(c1));
    }
}

test "pushLocal refuses deleting the current branch of a bare target" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    var first = try pushOne(&fx, gpa, io, .create("refs/heads/main", c1, .sha1));
    first.deinit();

    var rep = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/main", .new = .zero(.sha1), .expected_old = c1 });
    defer rep.deinit();
    try testing.expectEqualStrings("deletion of the current branch prohibited", rep.find("refs/heads/main").?.reason.?);
}

fn linkWorktree(fx: *Fixture, io: std.Io, bare: bool) !void {
    const sub = if (bare) "worktrees/wt" else ".git/worktrees/wt";
    try fx.dst_tmp.dir.createDirPath(io, sub);
    const head = if (bare) "worktrees/wt/HEAD" else ".git/worktrees/wt/HEAD";
    try fx.dst_tmp.dir.writeFile(io, .{ .sub_path = head, .data = "ref: refs/heads/side\n" });
}

const LinkedCase = struct {
    bare: bool,
    config: []const u8,
    update: []const u8,
    delete: []const u8,
};

test "pushLocal refuses a branch checked out in a linked worktree like git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    const cases = [_]LinkedCase{
        .{ .bare = false, .config = "", .update = "branch is currently checked out", .delete = "branch is currently checked out" },
        .{ .bare = true, .config = "", .update = "branch is currently checked out", .delete = "branch is currently checked out" },
        .{ .bare = false, .config = "[receive]\n\tdenyDeletes = true\n", .update = "branch is currently checked out", .delete = "branch is currently checked out" },
        .{ .bare = true, .config = "[receive]\n\tdenyCurrentBranch = ignore\n", .update = "", .delete = "deletion of the current branch prohibited" },
        .{ .bare = false, .config = "[receive]\n\tdenyCurrentBranch = warn\n", .update = "", .delete = "deletion of the current branch prohibited" },
        .{ .bare = false, .config = "[receive]\n\tdenyCurrentBranch = ignore\n\tdenyDeletes = true\n", .update = "", .delete = "deletion prohibited" },
        .{ .bare = true, .config = "[receive]\n\tdenyCurrentBranch = ignore\n\tdenyDeleteCurrent = ignore\n", .update = "", .delete = "" },
        .{ .bare = false, .config = "[receive]\n\tdenyCurrentBranch = updateInstead\n", .update = "updateInstead is not supported", .delete = "deletion of the current branch prohibited" },
    };
    for (cases) |case| {
        var fx = try Fixture.init(gpa, io, case.bare, case.config);
        defer fx.deinit(gpa);
        const c1 = try makeCommit(gpa, &fx.src, null, "one");
        const c2 = try makeCommit(gpa, &fx.src, c1, "two");
        var first = try pushOne(&fx, gpa, io, .create("refs/heads/side", c1, .sha1));
        first.deinit();
        try linkWorktree(&fx, io, case.bare);

        var upd = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/side", .new = c2, .expected_old = c1 });
        defer upd.deinit();
        const upd_reason = upd.find("refs/heads/side").?.reason;
        if (case.update.len == 0) {
            try testing.expect(upd_reason == null);
        } else {
            try testing.expectEqualStrings(case.update, upd_reason.?);
        }

        const current = if (case.update.len == 0) c2 else c1;
        var del = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/side", .new = .zero(.sha1), .expected_old = current });
        defer del.deinit();
        const del_reason = del.find("refs/heads/side").?.reason;
        if (case.delete.len == 0) {
            try testing.expect(del_reason == null);
        } else {
            try testing.expectEqualStrings(case.delete, del_reason.?);
            var dst = try fx.reopen(gpa, io);
            defer dst.deinit();
            try testing.expect((try dst.refs.resolve("refs/heads/side", null)).eql(current));
        }
    }
}

test "pushLocal updates a branch no worktree has checked out" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, false, "");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    var first = try pushOne(&fx, gpa, io, .create("refs/heads/other", c1, .sha1));
    first.deinit();
    try linkWorktree(&fx, io, false);

    var del = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/other", .new = .zero(.sha1), .expected_old = c1 });
    defer del.deinit();
    try testing.expect(del.ok());
}

test "pushLocal accepts deleting a ref that does not exist" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "[receive]\n\tdenyDeletes = true\n");
    defer fx.deinit(gpa);

    var rep = try pushOne(&fx, gpa, io, .{ .name = "refs/heads/nothere", .new = .zero(.sha1), .expected_old = .zero(.sha1) });
    defer rep.deinit();
    try testing.expect(rep.ok());
}

test "pushLocal lets tags be deleted and rewound under denyDeletes and denyNonFastForwards" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "[receive]\n\tdenyDeletes = true\n\tdenyNonFastForwards = true\n");
    defer fx.deinit(gpa);
    const c1 = try makeCommit(gpa, &fx.src, null, "one");
    const c2 = try makeCommit(gpa, &fx.src, c1, "two");
    var tag_payload: std.Io.Writer.Allocating = .init(gpa);
    defer tag_payload.deinit();
    var hex: [Oid.max_formatted_length]u8 = undefined;
    try tag_payload.writer.print("object {s}\ntype commit\ntag v\ntagger {s}\n\nv\n", .{ c1.toHex(&hex), identity_line });
    const annotated = try fx.src.odb.write(.tag, tag_payload.written(), null);

    var first = try pushOne(&fx, gpa, io, .create("refs/tags/light", c2, .sha1));
    first.deinit();
    var second = try pushOne(&fx, gpa, io, .create("refs/tags/gone", c1, .sha1));
    second.deinit();

    var rewind = try pushOne(&fx, gpa, io, .{ .name = "refs/tags/light", .new = c1, .expected_old = c2 });
    defer rewind.deinit();
    try testing.expect(rewind.ok());

    var to_tag = try pushOne(&fx, gpa, io, .{ .name = "refs/tags/light", .new = annotated, .expected_old = c1 });
    defer to_tag.deinit();
    try testing.expect(to_tag.ok());

    var from_tag = try pushOne(&fx, gpa, io, .{ .name = "refs/tags/light", .new = c2, .expected_old = annotated });
    defer from_tag.deinit();
    try testing.expect(from_tag.ok());

    var del = try pushOne(&fx, gpa, io, .{ .name = "refs/tags/gone", .new = .zero(.sha1), .expected_old = c1 });
    defer del.deinit();
    try testing.expect(del.ok());
    var dst = try fx.reopen(gpa, io);
    defer dst.deinit();
    try testing.expectError(error.RefNotFound, dst.refs.resolve("refs/tags/gone", null));
    try testing.expect((try dst.refs.resolve("refs/tags/light", null)).eql(c2));
}

test "pushLocal refuses a non-commit value for a branch" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io, true, "");
    defer fx.deinit(gpa);
    const blob = try fx.src.odb.write(.blob, "data", null);

    var rep = try pushOne(&fx, gpa, io, .create("refs/heads/blobby", blob, .sha1));
    defer rep.deinit();
    try testing.expectEqualStrings("invalid new value provided", rep.find("refs/heads/blobby").?.reason.?);
}
