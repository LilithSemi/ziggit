//! The plumbing CLI. Its whole purpose is comparing ziggit's output
//! against real git, by hand, on a real repository, so every subcommand
//! writes the exact bytes git would write and nothing else.
//!
//! This is the one place in the project allowed to print: it is not a
//! library module, so it does not route detail through a `Diagnostic`
//! for its own sake, only to read the detail a library module already
//! attached to a fault and put that detail on stderr.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ziggit = @import("ziggit");
const Oid = ziggit.Oid;
const ObjectKind = ziggit.ObjectKind;
const FileMode = ziggit.FileMode;
const Diagnostic = ziggit.Diagnostic;
const Repository = ziggit.Repository;
const Tree = ziggit.Tree;

// `ls-remote`'s network path speaks protocol v2 directly, one command
// (`capabilities`, then `ls-refs`) rather than a whole fetch: nothing the
// front package promises a consumer covers that, so this reaches past it
// the same way `Http`/`Ssh` themselves do internally. `ziggit-pktline`
// supplies only the scratch buffer size `ziggit-proto`'s readers need.
const proto = @import("ziggit-proto");
const pktline = @import("ziggit-pktline");

/// A commit, tag, or tree this CLI reads whole rather than streamed. Real
/// ones are kilobytes; this is a defensive ceiling against a hostile or
/// corrupt object, not a spec limit.
const max_small_object: usize = 64 * 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buf);
    const stderr = &stderr_writer.interface;

    const args = try init.minimal.args.toSlice(arena);

    const env: Env = .{
        .home = init.environ_map.get("HOME"),
        .user = init.environ_map.get("USER"),
        .auth_sock = init.environ_map.get("SSH_AUTH_SOCK"),
    };

    run(gpa, io, env, args[1..], stdout, stderr) catch |err| {
        // We are already exiting non-zero. A flush failure here would
        // not change that outcome, and there is no lower path left to
        // report it on, so we drop it on purpose.
        stdout.flush() catch {};
        // Same reasoning as the flush above: nothing left to tell.
        stderr.flush() catch {};
        std.process.exit(exitCodeFor(err));
    };

    try stdout.flush();
    try stderr.flush();
}

/// Subcommands this CLI dispatches. Checked before repository discovery so
/// a typo is reported as an unknown subcommand, not masked by a repository
/// error that has nothing to do with what the user typed.
const known_commands = [_][]const u8{ "apply", "cat-file", "check-ignore", "checkout", "diff", "merge-tree", "init", "ls-tree", "ls-remote", "push", "rev-parse", "show-ref", "status", "worktree" };

fn isKnownCommand(cmd: []const u8) bool {
    for (known_commands) |k| {
        if (std.mem.eql(u8, cmd, k)) return true;
    }
    return false;
}

fn run(gpa: Allocator, io: std.Io, env: Env, args: []const [:0]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len == 0) {
        try stderr.writeAll("usage: ziggit <apply|cat-file|diff|ls-tree|ls-remote|push|rev-parse|show-ref> ...\n");
        return error.UsageError;
    }

    const cmd = args[0];
    if (!isKnownCommand(cmd)) {
        try stderr.print("ziggit: unknown subcommand '{s}'\n", .{cmd});
        return error.UsageError;
    }

    // `ls-remote` names its own repository as an argument; it has no
    // business with whatever repository the CLI happens to be run from,
    // unlike every other subcommand here.
    if (std.mem.eql(u8, cmd, "ls-remote")) {
        return lsRemote(gpa, io, env, args[1..], stdout, stderr);
    }

    // `init` CREATES the repository, so it must run before discovery
    // rather than inside it: discovery of a repository that is not there
    // yet is exactly the case this subcommand exists to fix.
    if (std.mem.eql(u8, cmd, "init")) {
        return initCmd(gpa, io, args[1..], stdout, stderr);
    }

    var cwd = std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }) catch |err| {
        try stderr.print("ziggit: cannot open the current directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer cwd.close(io);

    var discover_diag: ?Diagnostic = null;
    var layout = ziggit.discover(gpa, io, cwd, .{}, &discover_diag) catch |err| {
        try reportDiag(gpa, stderr, "fatal: not a git repository", err, &discover_diag, null);
        return err;
    };

    var open_diag: ?Diagnostic = null;
    var repo = Repository.open(gpa, io, layout, .{}, &open_diag) catch |err| {
        // `Repository.open` never takes ownership of `layout` on failure:
        // it stays ours to close.
        layout.deinit(io);
        try reportDiag(gpa, stderr, "could not open repository", err, &open_diag, null);
        return err;
    };
    defer repo.deinit();

    const rest = args[1..];
    if (std.mem.eql(u8, cmd, "apply")) {
        try applyCmd(gpa, io, &repo, rest, stderr);
    } else if (std.mem.eql(u8, cmd, "cat-file")) {
        try catFile(gpa, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "checkout")) {
        try checkoutCmd(gpa, io, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "diff")) {
        try diffCmd(gpa, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "merge-tree")) {
        try mergeTreeCmd(gpa, io, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "ls-tree")) {
        try lsTree(gpa, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "rev-parse")) {
        try revParseCmd(gpa, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "worktree")) {
        try worktreeCmd(gpa, io, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "status")) {
        try statusCmd(gpa, io, &repo, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "check-ignore")) {
        try checkIgnore(gpa, io, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "show-ref")) {
        try showRef(gpa, &repo, rest, stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "push")) {
        try pushCmd(gpa, io, env, &repo, rest, stdout, stderr);
    } else {
        // isKnownCommand already accepted cmd above, so every name it
        // allows is handled here.
        unreachable;
    }
}

/// `ziggit apply [--check] --cached <patch-file>` applies a patch to the
/// index, as `git apply --cached` does. A refused patch leaves the index
/// file as it was. Exit 1 says the patch was refused.
fn applyCmd(
    gpa: Allocator,
    io: std.Io,
    repo: *Repository,
    args: []const [:0]const u8,
    stderr: *std.Io.Writer,
) !void {
    const usage = "usage: ziggit apply [--check] --cached <patch-file>\n";
    var check_only = false;
    var cached = false;
    var patch_path: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) {
            check_only = true;
        } else if (std.mem.eql(u8, arg, "--cached")) {
            cached = true;
        } else if (patch_path == null and !std.mem.startsWith(u8, arg, "--")) {
            patch_path = arg;
        } else {
            try stderr.writeAll(usage);
            return error.UsageError;
        }
    }
    const path = patch_path orelse {
        try stderr.writeAll(usage);
        return error.UsageError;
    };
    if (!cached) {
        try stderr.writeAll(usage);
        return error.UsageError;
    }

    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_small_object)) catch |err| {
        try stderr.print("ziggit: apply: cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return err;
    };
    defer gpa.free(text);

    var diag: ?Diagnostic = null;
    var patch = ziggit.parsePatch(gpa, text, repo.format, &diag) catch |err| {
        try reportDiag(gpa, stderr, "apply", err, &diag, path);
        return err;
    };
    defer patch.deinit(gpa);

    var index = ziggit.WorktreeIndex.open(gpa, io, repo.layout.git_dir, repo.format) catch |err| switch (err) {
        error.IndexNotFound => ziggit.WorktreeIndex{ .gpa = gpa, .entries = &.{} },
        else => return err,
    };
    defer index.deinit();

    ziggit.applyToIndex(&repo.odb, &index, patch, .{ .check_only = check_only }, &diag) catch |err| {
        try reportDiag(gpa, stderr, "apply", err, &diag, path);
        return err;
    };
    if (check_only) return;
    ziggit.writeWorktreeIndex(index, io, repo.layout.git_dir, repo.format) catch |err| {
        try reportDiag(gpa, stderr, "apply", err, &diag, "index");
        return err;
    };
}

/// `ziggit diff <old> <new>` compares two tree-ish revisions through the
/// same structured API available to library consumers. This intentionally
/// starts with Git's uncoloured patch form; presentation belongs to a caller
/// such as Chock, which can consume `Diff`/`Patch`/`Hunk` directly.
fn diffCmd(
    gpa: Allocator,
    repo: *Repository,
    args: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (args.len != 2) {
        try stderr.writeAll("usage: ziggit diff <old> <new>\n");
        return error.UsageError;
    }

    var diag: ?Diagnostic = null;
    const old_tree = resolveTreeish(gpa, repo, args[0], &diag) catch |err| {
        try reportDiag(gpa, stderr, "diff", err, &diag, args[0]);
        return err;
    };
    const new_tree = resolveTreeish(gpa, repo, args[1], &diag) catch |err| {
        try reportDiag(gpa, stderr, "diff", err, &diag, args[1]);
        return err;
    };
    var result = ziggit.diffTrees(gpa, &repo.odb, old_tree, new_tree, .{}, &diag) catch |err| {
        try reportDiag(gpa, stderr, "diff", err, &diag, null);
        return err;
    };
    defer result.deinit(gpa);
    try result.writeUnified(stdout);
}

/// Writes `ziggit: <context>: <error name>[: <path>][: <detail>]\n` to
/// `stderr`, draining whatever `diag` holds so a failure names which file
/// or object was bad instead of just the error's name. Frees `diag`'s
/// owned strings, since nothing else will.
///
/// Some lookups this CLI makes (`Odb.stat`, `Odb.resolvePrefix`, an
/// unknown revision) have no `Diagnostic` to attach a name to. When `diag`
/// ends up with nothing to print, `fallback`, the revision or object id
/// the caller already had in hand, is printed in its place. Pass `null`
/// when there is no such string, or the diagnostic is always expected to
/// carry one.
fn reportDiag(gpa: Allocator, stderr: *std.Io.Writer, context: []const u8, err: anyerror, diag: *?Diagnostic, fallback: ?[]const u8) !void {
    try stderr.print("ziggit: {s}: {s}", .{ context, @errorName(err) });
    var named = false;
    if (diag.*) |*d| {
        if (d.path) |p| {
            try stderr.print(": {s}", .{p});
            named = true;
        }
        if (d.detail) |dt| {
            try stderr.print(": {s}", .{dt});
            named = true;
        }
        d.deinit(gpa);
        diag.* = null;
    }
    if (!named) {
        if (fallback) |f| try stderr.print(": {s}", .{f});
    }
    try stderr.writeAll("\n");
}

/// Resolves `rev` to a tree: `ziggit.resolve` finds the object,
/// then `peel` follows a commit to its own tree or an annotated tag to
/// whatever it names, same as `git ls-tree` accepting any tree-ish.
fn resolveTreeish(gpa: Allocator, repo: *Repository, rev: []const u8, diag: *?Diagnostic) !Oid {
    const oid = try ziggit.resolve(gpa, repo, rev, diag);
    return ziggit.peel(gpa, repo, oid, .tree);
}

fn catFile(gpa: Allocator, repo: *Repository, args: []const [:0]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len != 2) {
        try stderr.writeAll("usage: ziggit cat-file (-t|-s|-p) <object>\n");
        return error.UsageError;
    }
    const mode = args[0];
    const rev = args[1];

    var diag: ?Diagnostic = null;
    const oid = ziggit.resolve(gpa, repo, rev, &diag) catch |err| {
        try reportDiag(gpa, stderr, "cat-file", err, &diag, rev);
        return err;
    };

    if (std.mem.eql(u8, mode, "-t")) {
        // `Odb.stat` has no `Diagnostic` of its own, so `rev`, the string
        // the user actually typed, is the only way this failure can name
        // the object that was missing.
        const info = repo.odb.stat(oid) catch |err| {
            try stderr.print("ziggit: cat-file: {s}: {s}\n", .{ @errorName(err), rev });
            return err;
        };
        try stdout.print("{s}\n", .{info.kind.name()});
        return;
    }

    if (std.mem.eql(u8, mode, "-s")) {
        const info = repo.odb.stat(oid) catch |err| {
            try stderr.print("ziggit: cat-file: {s}: {s}\n", .{ @errorName(err), rev });
            return err;
        };
        try stdout.print("{d}\n", .{info.size});
        return;
    }

    if (std.mem.eql(u8, mode, "-p")) {
        const info = repo.odb.stat(oid) catch |err| {
            try stderr.print("ziggit: cat-file: {s}: {s}\n", .{ @errorName(err), rev });
            return err;
        };
        if (info.kind == .tree) {
            printTreeEntries(gpa, repo, oid, stdout, &diag) catch |err| {
                try reportDiag(gpa, stderr, "cat-file", err, &diag, rev);
                return err;
            };
        } else {
            // A blob, commit, or tag: real git's `-p` output on any of
            // these is exactly the object's own payload, so this streams
            // it straight through rather than re-serializing a parsed
            // form that could drift from what `parse` actually read.
            _ = repo.odb.read(oid, stdout, &diag) catch |err| {
                try reportDiag(gpa, stderr, "cat-file", err, &diag, rev);
                return err;
            };
        }
        return;
    }

    try stderr.print("ziggit: unknown cat-file mode '{s}'\n", .{mode});
    return error.UsageError;
}

/// Prints one tree's entries the way `git ls-tree`/`git cat-file -p`
/// print a tree: `<mode> <kind> <oid>\t<name>`, mode zero padded to six
/// octal digits. This padding is display only: the tree object itself
/// stores a mode with no leading zero, which is what `Tree.write` emits.
fn printTreeEntries(gpa: Allocator, repo: *Repository, tree_oid: Oid, stdout: *std.Io.Writer, diag: *?Diagnostic) !void {
    const bytes = try repo.odb.readAlloc(gpa, tree_oid, max_small_object, diag);
    defer gpa.free(bytes);
    var tree = try Tree.parse(gpa, repo.format, bytes);
    defer tree.deinit(gpa);

    var hex_buf: [Oid.max_formatted_length]u8 = undefined;
    for (tree.entries) |entry| {
        try stdout.print("{o:0>6} {s} {s}\t", .{ @backingInt(entry.mode), modeKind(entry.mode), entry.oid.toHex(&hex_buf) });
        try stdout.writeAll(entry.name);
        try stdout.writeByte('\n');
    }
}

fn modeKind(mode: FileMode) []const u8 {
    return switch (mode) {
        .tree => "tree",
        .gitlink => "commit",
        .blob, .blob_executable, .symlink => "blob",
    };
}

fn lsTree(gpa: Allocator, repo: *Repository, args: []const [:0]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    var recursive = false;
    var tree_ish: ?[]const u8 = null;
    for (args) |a| {
        if (std.mem.eql(u8, a, "-r")) {
            recursive = true;
        } else if (tree_ish == null) {
            tree_ish = a;
        } else {
            try stderr.writeAll("usage: ziggit ls-tree [-r] <tree-ish>\n");
            return error.UsageError;
        }
    }
    const rev = tree_ish orelse {
        try stderr.writeAll("usage: ziggit ls-tree [-r] <tree-ish>\n");
        return error.UsageError;
    };

    var diag: ?Diagnostic = null;
    const tree_oid = resolveTreeish(gpa, repo, rev, &diag) catch |err| {
        try reportDiag(gpa, stderr, "ls-tree", err, &diag, rev);
        return err;
    };

    lsTreeWalk(gpa, repo, tree_oid, "", recursive, stdout, &diag) catch |err| {
        try reportDiag(gpa, stderr, "ls-tree", err, &diag, rev);
        return err;
    };
}

/// Walks one tree, recursing into a subtree's entries in place of printing
/// the subtree itself when `recursive` is set, exactly as `git ls-tree -r`
/// does. A gitlink is never recursed into, since it names a commit in a
/// different repository, not a tree in this one.
fn lsTreeWalk(gpa: Allocator, repo: *Repository, tree_oid: Oid, prefix: []const u8, recursive: bool, stdout: *std.Io.Writer, diag: *?Diagnostic) !void {
    const bytes = try repo.odb.readAlloc(gpa, tree_oid, max_small_object, diag);
    defer gpa.free(bytes);
    var tree = try Tree.parse(gpa, repo.format, bytes);
    defer tree.deinit(gpa);

    var hex_buf: [Oid.max_formatted_length]u8 = undefined;
    for (tree.entries) |entry| {
        const full_name = if (prefix.len == 0)
            try gpa.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, entry.name });
        defer gpa.free(full_name);

        if (recursive and entry.mode == .tree) {
            try lsTreeWalk(gpa, repo, entry.oid, full_name, recursive, stdout, diag);
            continue;
        }

        try stdout.print("{o:0>6} {s} {s}\t", .{ @backingInt(entry.mode), modeKind(entry.mode), entry.oid.toHex(&hex_buf) });
        try stdout.writeAll(full_name);
        try stdout.writeByte('\n');
    }
}

fn revParseCmd(gpa: Allocator, repo: *Repository, args: []const [:0]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len != 1) {
        try stderr.writeAll("usage: ziggit rev-parse <rev>\n");
        return error.UsageError;
    }

    var diag: ?Diagnostic = null;
    const oid = ziggit.resolve(gpa, repo, args[0], &diag) catch |err| {
        try reportDiag(gpa, stderr, "rev-parse", err, &diag, args[0]);
        return err;
    };

    var hex_buf: [Oid.max_formatted_length]u8 = undefined;
    try stdout.print("{s}\n", .{oid.toHex(&hex_buf)});
}

/// Prints `<oid> <refname>` for every ref under `refs/`, sorted by name,
/// the way `git show-ref` does by default: `HEAD` itself is never
/// included, and a symbolic ref (`refs/remotes/<x>/HEAD`) is dereferenced
/// down to the object id it ultimately names.
fn showRef(gpa: Allocator, repo: *Repository, args: []const [:0]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len != 0) {
        try stderr.writeAll("usage: ziggit show-ref\n");
        return error.UsageError;
    }

    var it = repo.refs.iterate("") catch |err| {
        try stderr.print("ziggit: show-ref: {s}\n", .{@errorName(err)});
        return err;
    };
    defer it.deinit(gpa);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (it.next()) |ref| {
        var owned = ref;
        defer owned.deinit(gpa);
        const name = try gpa.dupe(u8, owned.name);
        names.append(gpa, name) catch |err| {
            gpa.free(name);
            return err;
        };
    }

    std.mem.sort([]u8, names.items, {}, lessThanBytes);

    var hex_buf: [Oid.max_formatted_length]u8 = undefined;
    for (names.items) |name| {
        var diag: ?Diagnostic = null;
        const oid = repo.refs.resolve(name, &diag) catch |err| {
            try reportDiag(gpa, stderr, "show-ref", err, &diag, name);
            return err;
        };
        try stdout.print("{s} {s}\n", .{ oid.toHex(&hex_buf), name });
    }
}

fn lessThanBytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The environment variables this CLI reads. The libraries read none.
const Env = struct {
    home: ?[]const u8 = null,
    user: ?[]const u8 = null,
    auth_sock: ?[]const u8 = null,
};

fn sshPolicy(gpa: Allocator, env: Env, diag: *?Diagnostic) !ziggit.SshPolicy {
    return ziggit.SshPolicy.init(gpa, .{ .home = env.home, .user = env.user, .agent_socket = env.auth_sock }, diag);
}

fn openSsh(
    gpa: Allocator,
    io: std.Io,
    policy: *const ziggit.SshPolicy,
    url: []const u8,
    service: @FieldType(ziggit.TransportOptions, "service"),
    diag: *?Diagnostic,
) !ziggit.Ssh {
    return ziggit.Ssh.open(gpa, io, url, .{
        .service = service,
        .credentials = ziggit.SshPolicy.credentials,
        .credentials_ctx = @constCast(policy),
    }, policy.options(diag));
}

/// One ref this CLI read back, whether from a local repository or over
/// the wire: a name and the object id it currently names. Owned; `name`
/// is freed by `deinit`.
const RemoteRef = struct {
    name: []const u8,
    oid: Oid,

    fn deinit(r: *RemoteRef, gpa: Allocator) void {
        gpa.free(r.name);
        r.* = undefined;
    }
};

fn lessThanRemoteRef(_: void, a: RemoteRef, b: RemoteRef) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Prints `<oid>\t<refname>` for every ref `url` advertises, sorted by
/// name, the way `git ls-remote` does. `url` is a whole repository
/// location, not a work tree to search upward from, so this never touches
/// whatever repository the CLI happens to be run inside.
fn lsRemote(gpa: Allocator, io: std.Io, env: Env, args: []const [:0]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len != 1) {
        try stderr.writeAll("usage: ziggit ls-remote <url>\n");
        return error.UsageError;
    }
    const url = args[0];

    var diag: ?Diagnostic = null;
    const refs = remoteRefs(gpa, io, env, url, &diag) catch |err| {
        try reportDiag(gpa, stderr, "ls-remote", err, &diag, url);
        return err;
    };
    defer {
        for (refs) |*r| {
            var mutable = r.*;
            mutable.deinit(gpa);
        }
        gpa.free(refs);
    }

    std.mem.sort(RemoteRef, refs, {}, lessThanRemoteRef);

    var hex_buf: [Oid.max_formatted_length]u8 = undefined;
    for (refs) |r| {
        try stdout.print("{s}\t{s}\n", .{ r.oid.toHex(&hex_buf), r.name });
    }
}

/// A url with no `scheme://` prefix, or an explicit `file://` one, names a
/// path on this filesystem. Anything else names a scheme this CLI dials
/// out over.
///
/// This uses `ziggit.classifyUrl`, the same rule `fetch` uses. It had its
/// own copy until that copy fell two fixes behind: it knew nothing of
/// `git://`, and nothing of git's scp-like `user@host:path` spelling, so
/// the CLI opened an ssh remote as a directory and reported a missing
/// repository. A second copy of a rule is how a fix reaches one caller and
/// not the other.
fn remoteRefs(gpa: Allocator, io: std.Io, env: Env, url: []const u8, diag: *?Diagnostic) ![]RemoteRef {
    return switch (ziggit.classifyUrl(url)) {
        .local => |path| localRefs(gpa, io, path, diag),
        .http, .https => blk: {
            var http = try ziggit.Http.open(gpa, io, url, .{});
            defer http.deinit();
            break :blk transportRefs(gpa, http.transport(), diag);
        },
        .ssh => blk: {
            var policy = try sshPolicy(gpa, env, diag);
            defer policy.deinit(gpa);
            var ssh = try openSsh(gpa, io, &policy, url, .upload_pack, diag);
            defer ssh.deinit();
            break :blk transportRefs(gpa, ssh.transport(), diag);
        },
        .git_daemon => blk: {
            var daemon = try ziggit.Git.open(gpa, io, url, .upload_pack, null);
            defer daemon.deinit();
            break :blk transportRefs(gpa, daemon.transport(), diag);
        },
        .unknown => error.UnsupportedProtocol,
    };
}

/// Allocation budget for reading one tag object whole while peeling.
/// Matches `ziggit-revwalk`'s own ceiling: a hostile or corrupt tag past
/// this is refused, not read.
const max_tag_object_len: usize = 1 << 20;

/// How many annotated tags in a row `peelTagChain` follows before
/// refusing, matching `ziggit-revwalk`'s own bound against a corrupt
/// cycle of tags pointing at tags.
const max_peel_depth: usize = 10;

/// Appends `name`/`oid` to `out`, and, when `peeled` is non-null, a
/// second entry right behind it named `<name>^{}` holding `peeled` --
/// the same trailing line real `git ls-remote` prints for a ref that
/// names an annotated tag. `name` is only ever borrowed here: both call
/// sites below still own whatever they passed in once this returns.
fn appendRefWithPeel(gpa: Allocator, out: *std.ArrayList(RemoteRef), name: []const u8, oid: Oid, peeled: ?Oid) !void {
    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);
    try out.append(gpa, .{ .name = owned_name, .oid = oid });

    if (peeled) |peeled_oid| {
        const peeled_name = try std.fmt.allocPrint(gpa, "{s}^{{}}", .{name});
        errdefer gpa.free(peeled_name);
        try out.append(gpa, .{ .name = peeled_name, .oid = peeled_oid });
    }
}

/// Follows `oid` through a chain of annotated tag objects to the first
/// non-tag object it eventually names. Returns `null` when `oid` does
/// not name a tag at all, which is the common case: most refs point
/// straight at a commit.
fn peelTagChain(gpa: Allocator, repo: *Repository, oid: Oid, diag: *?Diagnostic) !?Oid {
    var current = oid;
    var peeled: ?Oid = null;
    var depth: usize = 0;
    while (true) {
        const info = try repo.odb.stat(current);
        if (info.kind != .tag) break;
        if (depth >= max_peel_depth) return error.CorruptObject;
        depth += 1;

        const bytes = try repo.odb.readAlloc(gpa, current, max_tag_object_len, diag);
        defer gpa.free(bytes);
        const tag = try ziggit.Tag.parse(gpa, repo.format, bytes);
        current = tag.object;
        peeled = current;
    }
    return peeled;
}

/// Lists every ref in the repository at `path`, `HEAD` included, the way
/// `git ls-remote` does for a local path: `HEAD` is dereferenced to the
/// object id it currently names, and skipped entirely on an unborn
/// repository with no commit for it to name yet. An annotated tag gets a
/// trailing `<name>^{}` entry, same as every other ref that names one.
fn localRefs(gpa: Allocator, io: std.Io, path: []const u8, diag: *?Diagnostic) ![]RemoteRef {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);

    var layout = try ziggit.discover(gpa, io, dir, .{}, diag);
    var repo = Repository.open(gpa, io, layout, .{}, diag) catch |err| {
        layout.deinit(io);
        return err;
    };
    defer repo.deinit();

    var out: std.ArrayList(RemoteRef) = .empty;
    errdefer {
        for (out.items) |*r| r.deinit(gpa);
        out.deinit(gpa);
    }

    if (ziggit.resolve(gpa, &repo, "HEAD", diag)) |head_oid| {
        const peeled = try peelTagChain(gpa, &repo, head_oid, diag);
        try appendRefWithPeel(gpa, &out, "HEAD", head_oid, peeled);
    } else |err| switch (err) {
        error.UnknownRevision, error.RefNotFound => {},
        else => return err,
    }

    var it = try repo.refs.iterate("");
    defer it.deinit(gpa);
    while (it.next()) |ref| {
        var owned = ref;
        defer owned.deinit(gpa);
        const oid = try repo.refs.resolve(owned.name, diag);
        const peeled = try peelTagChain(gpa, &repo, oid, diag);
        try appendRefWithPeel(gpa, &out, owned.name, oid, peeled);
    }

    return out.toOwnedSlice(gpa);
}

/// Lists every ref `t` advertises, over protocol v2's `ls-refs` command:
/// the same capability check, request, and response `ziggit-fetch`'s own
/// negotiation makes before ever asking for a packfile, and nothing past
/// it -- no `fetch` command runs, and no object crosses the wire. Asks
/// the server to peel tags itself (`LsRefsOptions.peel`), the way real
/// `git ls-remote` does, rather than fetching each tag object back to
/// peel it locally.
fn transportRefs(gpa: Allocator, t: ziggit.Transport, diag: *?Diagnostic) ![]RemoteRef {
    var caps = try t.capabilities(gpa, diag);
    defer caps.deinit(gpa);
    if (!caps.isV2()) return error.UnsupportedProtocol;

    const format: ziggit.Format = if (caps.get("object-format")) |v|
        (if (std.mem.eql(u8, v, "sha256")) .sha256 else .sha1)
    else
        .sha1;

    var body_w: std.Io.Writer.Allocating = .init(gpa);
    defer body_w.deinit();
    proto.writeLsRefs(&body_w.writer, format, .{ .symrefs = true, .peel = true }) catch return error.ProtocolError;

    var reader_ptr: *std.Io.Reader = undefined;
    try t.command(gpa, .{ .name = "ls-refs", .body = body_w.written() }, &reader_ptr, diag);

    var pkt_buf: [pktline.Packet.max_data_length]u8 = undefined;
    const lines = try proto.readLsRefs(gpa, format, reader_ptr, &pkt_buf);
    defer {
        for (lines) |*l| {
            var mutable = l.*;
            mutable.deinit(gpa);
        }
        gpa.free(lines);
    }

    var out: std.ArrayList(RemoteRef) = .empty;
    errdefer {
        for (out.items) |*r| r.deinit(gpa);
        out.deinit(gpa);
    }
    for (lines) |line| {
        try appendRefWithPeel(gpa, &out, line.name, line.oid, line.peeled);
    }

    return out.toOwnedSlice(gpa);
}

/// `ziggit init [<directory>]`, matching `git init`'s one-line output.
///
/// Git also prints a hint block about the default branch name when
/// `init.defaultBranch` is not configured. That block is advice about a
/// future git release, not a statement about the repository, and its
/// wording changes between versions, so it is not reproduced. The line
/// below is what git prints once that hint is silenced.
fn initCmd(
    gpa: Allocator,
    io: std.Io,
    args: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (args.len > 1) {
        try stderr.writeAll("usage: ziggit init [<directory>]\n");
        return error.UsageError;
    }

    const target = if (args.len == 1) args[0] else ".";

    var cwd = std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }) catch |err| {
        try stderr.print("ziggit: cannot open the current directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer cwd.close(io);

    if (args.len == 1) {
        cwd.createDirPath(io, target) catch |err| {
            try stderr.print("ziggit: cannot create '{s}': {s}\n", .{ target, @errorName(err) });
            return err;
        };
    }

    var dir = cwd.openDir(io, target, .{ .iterate = true }) catch |err| {
        try stderr.print("ziggit: cannot open '{s}': {s}\n", .{ target, @errorName(err) });
        return err;
    };
    defer dir.close(io);

    Repository.init(gpa, io, dir, .{}) catch |err| {
        try stderr.print("ziggit: cannot initialise a repository: {s}\n", .{@errorName(err)});
        return err;
    };

    // Git prints the absolute path of the git directory, with a trailing
    // separator.
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &path_buf) catch |err| {
        try stderr.print("ziggit: cannot resolve '{s}': {s}\n", .{ target, @errorName(err) });
        return err;
    };
    try stdout.print("Initialized empty Git repository in {s}/.git/\n", .{path_buf[0..len]});
}

/// `ziggit check-ignore <path>...`, matching `git check-ignore`: prints each
/// path that would be ignored, one per line, and exits 0 when at least one
/// was, 1 when none were.
///
/// Sources are added lowest precedence first, which is the order
/// `ziggit.IgnoreMatcher` documents: `core.excludesFile`, then
/// `.git/info/exclude`, then every `.gitignore` from the worktree root down
/// to each path's own directory.
fn checkIgnore(
    gpa: Allocator,
    io: std.Io,
    repo: *Repository,
    args: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (args.len == 0) {
        try stderr.writeAll("usage: ziggit check-ignore <path>...\n");
        return error.UsageError;
    }

    const worktree = repo.layout.work_tree orelse {
        try stderr.writeAll("ziggit: check-ignore needs a working tree\n");
        return error.UsageError;
    };

    var any = false;
    for (args) |path| {
        var m = ziggit.IgnoreMatcher.init(gpa);
        defer m.deinit();

        if (repo.config.getString("core.excludesFile")) |global| {
            // An absolute path, so it is opened from the filesystem root
            // rather than from the repository.
            if (std.mem.lastIndexOfScalar(u8, global, '/')) |slash| {
                var dir = std.Io.Dir.cwd().openDir(io, global[0..slash], .{}) catch null;
                if (dir) |*d| {
                    defer d.close(io);
                    try m.addFile(io, d.*, global[slash + 1 ..], "");
                }
            }
        }
        try m.addFile(io, repo.layout.common_dir, "info/exclude", "");

        // Every `.gitignore` from the root down to the path's own directory,
        // shallowest first, because a deeper file must win.
        try m.addFile(io, worktree, ".gitignore", "");
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, at, '/')) |slash| {
            const base = path[0..slash];
            const nested = try std.fmt.allocPrint(gpa, "{s}/.gitignore", .{base});
            defer gpa.free(nested);
            try m.addFile(io, worktree, nested, base);
            at = slash + 1;
        }

        const is_dir = blk: {
            const stat = worktree.statFile(io, path, .{}) catch break :blk false;
            break :blk stat.kind == .directory;
        };

        if (m.isIgnored(path, is_dir)) {
            try stdout.print("{s}\n", .{path});
            any = true;
        }
    }

    if (!any) return error.NoneIgnored;
}

/// `ziggit status`, matching `git status --porcelain=v1 --untracked-files=all
/// --no-renames`: two columns then the path, one line each, sorted.
fn statusCmd(
    gpa: Allocator,
    io: std.Io,
    repo: *Repository,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const worktree = repo.layout.work_tree orelse {
        try stderr.writeAll("ziggit: status needs a working tree\n");
        return error.UsageError;
    };

    var index = ziggit.WorktreeIndex.open(gpa, io, repo.layout.git_dir, repo.format) catch |err| switch (err) {
        // No index yet is an empty index, not a fault: that is what a fresh
        // repository looks like before anything is staged.
        error.IndexNotFound => ziggit.WorktreeIndex{ .gpa = gpa, .entries = &.{} },
        else => return err,
    };
    defer index.deinit();

    var m = ziggit.IgnoreMatcher.init(gpa);
    defer m.deinit();
    try m.addFile(io, repo.layout.common_dir, "info/exclude", "");

    // HEAD's tree, or null on an unborn branch.
    var head_tree: ?ziggit.Oid = null;
    if (repo.head(null)) |head_oid| {
        head_tree = ziggit.peel(gpa, repo, head_oid, .tree) catch null;
    } else |_| {}

    var result = try ziggit.status(gpa, io, worktree, &repo.odb, index, repo.format, .{
        .ignore = &m,
        .head_tree = head_tree,
    }, null);
    defer result.deinit(gpa);

    for (result.changes) |c| {
        if (c.untracked) {
            try stdout.print("?? {s}\n", .{c.path});
            continue;
        }
        const x: u8 = switch (c.staged) {
            .unchanged => ' ',
            .added => 'A',
            .modified => 'M',
            .deleted => 'D',
        };
        const y: u8 = switch (c.worktree) {
            .unchanged => ' ',
            .modified => 'M',
            .deleted => 'D',
        };
        try stdout.print("{c}{c} {s}\n", .{ x, y, c.path });
    }
}

/// `ziggit worktree add <path>` and `ziggit worktree remove <path>`, matching
/// the shape of git's own subcommands. `add` is always detached at HEAD,
/// which is the only form this library creates.
fn worktreeCmd(
    gpa: Allocator,
    io: std.Io,
    repo: *Repository,
    args: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (args.len == 1 and std.mem.eql(u8, args[0], "prune")) {
        var diag: ?Diagnostic = null;
        const pruned = ziggit.worktreePrune(gpa, io, repo) catch |err| {
            try reportDiag(gpa, stderr, "worktree prune", err, &diag, null);
            return err;
        };
        try stdout.print("{d}\n", .{pruned});
        return;
    }

    if (args.len == 1 and std.mem.eql(u8, args[0], "list")) {
        var diag: ?Diagnostic = null;
        const entries = ziggit.worktreeList(gpa, io, repo) catch |err| {
            try reportDiag(gpa, stderr, "worktree list", err, &diag, null);
            return err;
        };
        defer ziggit.worktreeFreeList(gpa, entries);
        for (entries) |e| try stdout.print("{s} {f} [{s}]\n", .{ e.path, e.head, e.name });
        return;
    }

    if (args.len != 2) {
        try stderr.writeAll("usage: ziggit worktree (add|remove) <path>, or (list|prune)\n");
        return error.UsageError;
    }
    const verb = args[0];
    const path = args[1];
    const name = std.fs.path.basename(path);

    var cwd = std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }) catch |err| {
        try stderr.print("ziggit: cannot open the current directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer cwd.close(io);

    if (std.mem.eql(u8, verb, "add")) {
        cwd.createDirPath(io, path) catch |err| {
            try stderr.print("ziggit: cannot create '{s}': {s}\n", .{ path, @errorName(err) });
            return err;
        };
        var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| {
            try stderr.print("ziggit: cannot open '{s}': {s}\n", .{ path, @errorName(err) });
            return err;
        };
        defer dir.close(io);

        var diag: ?Diagnostic = null;
        const head = repo.head(null) catch |err| {
            try reportDiag(gpa, stderr, "worktree add", err, &diag, "HEAD");
            return err;
        };
        ziggit.worktreeAdd(gpa, io, repo, name, dir, head, .{}, &diag) catch |err| {
            try reportDiag(gpa, stderr, "worktree add", err, &diag, path);
            return err;
        };
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try dir.realPath(io, &buf);
        try stdout.print("Preparing worktree (detached HEAD)\nworktree {s}\n", .{buf[0..len]});
        return;
    }

    if (std.mem.eql(u8, verb, "remove")) {
        var diag: ?Diagnostic = null;
        ziggit.worktreeRemove(gpa, io, repo, name, .{}, &diag) catch |err| {
            try reportDiag(gpa, stderr, "worktree remove", err, &diag, path);
            return err;
        };
        return;
    }

    try stderr.writeAll("usage: ziggit worktree (add|remove) <path>, or (list|prune)\n");
    return error.UsageError;
}

/// `ziggit checkout [-f] <treeish> [--sync-from <treeish>]`, the one shape
/// this library needs for a fast-forward: write the target tree over the
/// working tree. With `--sync-from` it also drops what the old tree named
/// and the new one does not, and updates the index to match. A path with a
/// local change stops the command unless `-f` is given. HEAD does not move.
fn checkoutCmd(
    gpa: Allocator,
    io: std.Io,
    repo: *Repository,
    args: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    _ = stdout;
    const usage = "usage: ziggit checkout [-f|--force] <treeish> [--sync-from <treeish>]\n";
    var force = false;
    var target_arg: ?[]const u8 = null;
    var sync_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, arg, "--sync-from")) {
            i += 1;
            if (i >= args.len or sync_arg != null) {
                try stderr.writeAll(usage);
                return error.UsageError;
            }
            sync_arg = args[i];
        } else if (target_arg == null and !std.mem.startsWith(u8, arg, "-")) {
            target_arg = arg;
        } else {
            try stderr.writeAll(usage);
            return error.UsageError;
        }
    }
    const target_name = target_arg orelse {
        try stderr.writeAll(usage);
        return error.UsageError;
    };

    const worktree = repo.layout.work_tree orelse {
        try stderr.writeAll("ziggit: checkout needs a working tree\n");
        return error.UsageError;
    };

    var diag: ?Diagnostic = null;
    const target = resolveTreeish(gpa, repo, target_name, &diag) catch |err| {
        try reportDiag(gpa, stderr, "checkout", err, &diag, target_name);
        return err;
    };

    var sync_from: ?Oid = null;
    if (sync_arg) |name| {
        sync_from = resolveTreeish(gpa, repo, name, &diag) catch |err| {
            try reportDiag(gpa, stderr, "checkout", err, &diag, name);
            return err;
        };
    }

    ziggit.checkoutTree(gpa, io, &repo.odb, worktree, target, .{
        .force = force,
        .sync_from = sync_from,
        .write_index_to = if (sync_from != null) repo.layout.git_dir else null,
    }, &diag) catch |err| {
        try reportDiag(gpa, stderr, "checkout", err, &diag, target_name);
        return err;
    };
}

/// `ziggit merge-tree <ours> <theirs> [--merge-base <rev>]`, in git's own
/// output shape: the tree oid on line one, then for a conflict one
/// `mode oid stage<TAB>path` line per surviving side, a blank line, and the
/// messages. Exit 0 clean, 1 conflict.
fn mergeTreeCmd(
    gpa: Allocator,
    io: std.Io,
    repo: *Repository,
    args: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    _ = io;
    const usage = "usage: ziggit merge-tree <ours> <theirs> [--merge-base <rev>]\n";
    if (args.len != 2 and args.len != 4) {
        try stderr.writeAll(usage);
        return error.UsageError;
    }
    if (args.len == 4 and !std.mem.eql(u8, args[2], "--merge-base")) {
        try stderr.writeAll(usage);
        return error.UsageError;
    }

    var diag: ?Diagnostic = null;
    // Resolved to the object itself, not peeled to a tree: `mergeCommits`
    // needs the commits so it can walk for the merge base.
    const ours = ziggit.resolve(gpa, repo, args[0], &diag) catch |err| {
        try reportDiag(gpa, stderr, "merge-tree", err, &diag, args[0]);
        return err;
    };
    const theirs = ziggit.resolve(gpa, repo, args[1], &diag) catch |err| {
        try reportDiag(gpa, stderr, "merge-tree", err, &diag, args[1]);
        return err;
    };

    // Git labels the conflict markers with the revs it was given, not with
    // "ours" and "theirs", so the names reach the merge.
    const file_options: ziggit.MergeFileOptions = .{
        .our_label = args[0],
        .their_label = args[1],
    };

    var result = blk: {
        if (args.len == 4) {
            const base_tree = resolveTreeish(gpa, repo, args[3], &diag) catch |err| {
                try reportDiag(gpa, stderr, "merge-tree", err, &diag, args[3]);
                return err;
            };
            const our_tree = try ziggit.peel(gpa, repo, ours, .tree);
            const their_tree = try ziggit.peel(gpa, repo, theirs, .tree);
            break :blk ziggit.mergeTrees(gpa, &repo.odb, base_tree, our_tree, their_tree, .{ .file = file_options }, &diag) catch |err| {
                try reportDiag(gpa, stderr, "merge-tree", err, &diag, null);
                return err;
            };
        }
        break :blk ziggit.mergeCommits(gpa, repo, ours, theirs, .{ .file = file_options }, &diag) catch |err| {
            // Git refuses unrelated histories with a fatal, which is
            // neither of its two ordinary exits.
            if (err == error.UnrelatedHistories) {
                try stderr.writeAll("ziggit: refusing to merge unrelated histories\n");
                return err;
            }
            try reportDiag(gpa, stderr, "merge-tree", err, &diag, null);
            return err;
        };
    };
    defer result.deinit(gpa);

    const tree = ziggit.writeMergeTree(gpa, &repo.odb, result, &diag) catch |err| {
        try reportDiag(gpa, stderr, "merge-tree", err, &diag, null);
        return err;
    };
    try stdout.print("{f}\n", .{tree});

    if (!result.hasConflicts()) return;

    for (result.index.entries) |e| {
        if (e.stage == .merged) continue;
        try stdout.print("{o} {f} {d}\t{s}\n", .{
            @backingInt(e.mode),
            e.oid,
            @backingInt(e.stage),
            e.path,
        });
    }
    try stdout.writeAll("\n");
    for (result.conflicts) |c| {
        try stdout.print("CONFLICT ({s}): {s}\n", .{ conflictLabel(c.kind), c.path });
    }
    return error.MergeConflict;
}

/// Git's own words for each conflict kind, as its messages spell them.
fn conflictLabel(kind: ziggit.MergeConflictKind) []const u8 {
    return switch (kind) {
        .content => "content",
        .add_add => "add/add",
        .modify_delete => "modify/delete",
        .delete_modify => "modify/delete",
        .directory_file => "directory/file",
        .rename_rename => "rename/rename",
        .rename_delete => "rename/delete",
    };
}

/// Git reserves exit 1 for "the operation ran and the answer is no", such
/// as a merge that conflicts, and uses 128 for a refusal. A caller reading
/// the three outcomes of `merge-tree` needs those apart: exit 1 means
/// conflict, anything else means it did not run.
fn exitCodeFor(err: anyerror) u8 {
    return switch (err) {
        error.MergeConflict,
        error.CorruptPatch,
        error.BinaryPatch,
        error.PatchDoesNotApply,
        error.PathExists,
        error.PathMissing,
        error.UnmergedEntry,
        => 1,
        else => 128,
    };
}

/// `ziggit push <url> <src-rev> <dst-ref> [--expect <rev>|--create]`
///
/// The expected old value is required rather than defaulted, because a
/// default would be a guess about what the remote holds and that guess is
/// the race force-with-lease exists to close. `--create` is the zero id,
/// which says the ref must not exist yet.
fn pushCmd(
    gpa: Allocator,
    io: std.Io,
    env: Env,
    repo: *Repository,
    args: []const [:0]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const usage = "usage: ziggit push <url> <src-rev> <dst-ref> (--create | --expect <rev>)\n";
    if (args.len < 4) {
        try stderr.writeAll(usage);
        return error.UsageError;
    }

    const url = args[0];
    const src_rev = args[1];
    const dst_ref = args[2];

    var expected: ?Oid = null;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--create")) {
            expected = Oid.zero(repo.odb.format);
        } else if (std.mem.eql(u8, args[i], "--expect")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll(usage);
                return error.UsageError;
            }
            var diag: ?Diagnostic = null;
            expected = ziggit.resolve(gpa, repo, args[i], &diag) catch |err| {
                try reportDiag(gpa, stderr, "could not resolve", err, &diag, args[i]);
                return err;
            };
        } else {
            try stderr.writeAll(usage);
            return error.UsageError;
        }
    }
    const expected_old = expected orelse {
        try stderr.writeAll(usage);
        return error.UsageError;
    };

    var new: Oid = undefined;
    if (std.mem.eql(u8, src_rev, "--delete")) {
        new = Oid.zero(repo.odb.format);
    } else {
        var diag: ?Diagnostic = null;
        new = ziggit.resolve(gpa, repo, src_rev, &diag) catch |err| {
            try reportDiag(gpa, stderr, "could not resolve", err, &diag, src_rev);
            return err;
        };
    }

    const updates = [_]ziggit.PushUpdate{.{
        .name = dst_ref,
        .new = new,
        .expected_old = expected_old,
    }};

    var diag: ?Diagnostic = null;
    var report = pushOverUrl(gpa, io, env, repo, url, &updates, &diag) catch |err| {
        if (err == error.LeaseNotHeld) {
            try stderr.print(
                "ziggit: the remote does not hold the expected value for {s}, so nothing was sent\n",
                .{dst_ref},
            );
            return err;
        }
        try reportDiag(gpa, stderr, "push", err, &diag, url);
        return err;
    };
    defer report.deinit();

    if (!report.unpacked) {
        try stderr.print("ziggit: the remote could not store the pack: {s}\n", .{
            report.unpack_detail orelse "no reason given",
        });
        return error.PushRejected;
    }
    for (report.refs) |s| {
        if (s.accepted) {
            try stdout.print("ok {s}\n", .{s.name});
        } else {
            try stdout.print("ng {s} {s}\n", .{ s.name, s.reason orelse "no reason given" });
        }
    }
    if (!report.ok()) return error.PushRejected;
}

/// Opens the transport `url` names and pushes over it.
fn pushOverUrl(
    gpa: Allocator,
    io: std.Io,
    env: Env,
    repo: *Repository,
    url: []const u8,
    updates: []const ziggit.PushUpdate,
    diag: *?Diagnostic,
) !ziggit.PushReport {
    return switch (ziggit.classifyUrl(url)) {
        .http, .https => blk: {
            var http = try ziggit.Http.open(gpa, io, url, .{ .service = .receive_pack });
            defer http.deinit();
            break :blk ziggit.push(gpa, &repo.odb, repo.odb.format, http.transport(), updates, diag);
        },
        .git_daemon => blk: {
            var daemon = try ziggit.Git.open(gpa, io, url, .receive_pack, null);
            defer daemon.deinit();
            break :blk ziggit.push(gpa, &repo.odb, repo.odb.format, daemon.transport(), updates, diag);
        },
        .ssh => blk: {
            var policy = try sshPolicy(gpa, env, diag);
            defer policy.deinit(gpa);
            var ssh = try openSsh(gpa, io, &policy, url, .receive_pack, diag);
            defer ssh.deinit();
            break :blk ziggit.push(gpa, &repo.odb, repo.odb.format, ssh.transport(), updates, diag);
        },
        .local => |path| ziggit.pushLocal(gpa, io, &repo.odb, repo.odb.format, path, updates, .{ .committer = repo.refs.committer }, diag),
        .unknown => error.UnsupportedProtocol,
    };
}

test "the cli environment reaches the ssh policy" {
    const gpa = std.testing.allocator;
    var diag: ?Diagnostic = null;
    var policy = try sshPolicy(gpa, .{ .home = "/h", .user = "u", .auth_sock = "/run/agent" }, &diag);
    defer policy.deinit(gpa);

    const o = policy.options(&diag);
    try std.testing.expectEqualStrings("/h/.ssh/known_hosts", o.known_hosts_path.?);
    try std.testing.expectEqualStrings("u", o.default_user.?);
    const cred = ziggit.SshPolicy.credentials(&policy, "ssh://h/r", "h", .{ .bearer = false, .basic = false, .ssh_key = true, .ssh_agent = true }).?;
    try std.testing.expectEqualStrings("/run/agent", cred.ssh_agent.socket_path);
}

test "ls-remote over ssh with no HOME says why" {
    const gpa = std.testing.allocator;
    var diag: ?Diagnostic = null;
    try std.testing.expectError(
        error.HomeNotSet,
        remoteRefs(gpa, std.testing.io, .{}, "ssh://git@example.invalid/r.git", &diag),
    );
    defer diag.?.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "HOME is not set") != null);
}

test "push over ssh with no HOME says why" {
    const gpa = std.testing.allocator;
    var diag: ?Diagnostic = null;
    // The home check fails first, so this repository is never read.
    var repo: Repository = undefined;
    try std.testing.expectError(
        error.HomeNotSet,
        pushOverUrl(gpa, std.testing.io, .{}, &repo, "git@example.invalid:r.git", &.{}, &diag),
    );
    defer diag.?.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "HOME is not set") != null);
}

test "push to a bare path and to a file url updates the target ref" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var src_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer src_tmp.cleanup();
    var dst_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer dst_tmp.cleanup();
    try Repository.init(gpa, io, src_tmp.dir, .{ .initial_branch = "main", .bare = true });
    try Repository.init(gpa, io, dst_tmp.dir, .{ .initial_branch = "main", .bare = true });

    var diag: ?Diagnostic = null;
    var layout = try ziggit.discover(gpa, io, src_tmp.dir, .{}, &diag);
    var repo = Repository.open(gpa, io, layout, .{}, &diag) catch |err| {
        layout.deinit(io);
        return err;
    };
    defer repo.deinit();

    const tree = try repo.odb.write(.tree, "", null);
    var hex: [Oid.max_formatted_length]u8 = undefined;
    const body = try std.fmt.allocPrint(gpa, "tree {s}\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n", .{tree.toHex(&hex)});
    defer gpa.free(body);
    const commit = try repo.odb.write(.commit, body, null);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try dst_tmp.dir.realPath(io, &path_buf);
    const path = path_buf[0..path_len];
    const file_url = try std.fmt.allocPrint(gpa, "file://{s}", .{path});
    defer gpa.free(file_url);

    const zero = Oid.zero(repo.odb.format);
    const first = [_]ziggit.PushUpdate{.{ .name = "refs/heads/a", .new = commit, .expected_old = zero }};
    var r1 = try pushOverUrl(gpa, io, .{}, &repo, path, &first, &diag);
    defer r1.deinit();
    try std.testing.expect(r1.ok());

    const second = [_]ziggit.PushUpdate{.{ .name = "refs/heads/b", .new = commit, .expected_old = zero }};
    var r2 = try pushOverUrl(gpa, io, .{}, &repo, file_url, &second, &diag);
    defer r2.deinit();
    try std.testing.expect(r2.ok());

    const dst_layout = try ziggit.discover(gpa, io, dst_tmp.dir, .{}, &diag);
    var dst = try Repository.open(gpa, io, dst_layout, .{}, &diag);
    defer dst.deinit();
    const got_a = try ziggit.resolve(gpa, &dst, "refs/heads/a", &diag);
    const got_b = try ziggit.resolve(gpa, &dst, "refs/heads/b", &diag);
    try std.testing.expect(got_a.eql(commit));
    try std.testing.expect(got_b.eql(commit));
}

test "apply --cached changes the index entry and --check leaves the index file alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try Repository.init(gpa, io, tmp.dir, .{});

    var diag: ?Diagnostic = null;
    var layout = try ziggit.discover(gpa, io, tmp.dir, .{}, &diag);
    var repo = Repository.open(gpa, io, layout, .{}, &diag) catch |err| {
        layout.deinit(io);
        return err;
    };
    defer repo.deinit();

    const old_body = "one\ntwo\nthree\n";
    const old_oid = try repo.odb.write(.blob, old_body, null);
    var entries = try gpa.alloc(ziggit.IndexEntry, 1);
    entries[0] = .{
        .path = try gpa.dupe(u8, "f"),
        .oid = old_oid,
        .mode = .blob,
        .stage = .merged,
        .size = old_body.len,
        .stat = .{ .ctime_seconds = 7, .ctime_nanoseconds = 8, .mtime_seconds = 9, .mtime_nanoseconds = 10, .dev = 1, .ino = 2, .uid = 3, .gid = 4 },
    };
    var staged = ziggit.WorktreeIndex{ .gpa = gpa, .entries = entries };
    try ziggit.writeWorktreeIndex(staged, io, repo.layout.git_dir, repo.format);
    staged.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "p.diff", .data = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,3 +1,3 @@\n one\n-two\n+2\n three\n" });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const patch_path = try std.fmt.allocPrintSentinel(gpa, "{s}/p.diff", .{path_buf[0..dir_len]}, 0);
    defer gpa.free(patch_path);

    var errbuf: [256]u8 = undefined;
    var stderr = std.Io.Writer.fixed(&errbuf);
    const before = try repo.layout.git_dir.readFileAlloc(io, "index", gpa, .limited(1 << 20));
    defer gpa.free(before);

    const check_args = [_][:0]const u8{ "--check", "--cached", patch_path };
    try applyCmd(gpa, io, &repo, &check_args, &stderr);
    const after_check = try repo.layout.git_dir.readFileAlloc(io, "index", gpa, .limited(1 << 20));
    defer gpa.free(after_check);
    try std.testing.expectEqualSlices(u8, before, after_check);

    const args = [_][:0]const u8{ "--cached", patch_path };
    try applyCmd(gpa, io, &repo, &args, &stderr);
    var index = try ziggit.WorktreeIndex.open(gpa, io, repo.layout.git_dir, repo.format);
    defer index.deinit();
    const want = try repo.odb.write(.blob, "one\n2\nthree\n", null);
    try std.testing.expect(index.find("f").?.oid.eql(want));
}

const SyncFixture = struct {
    tmp: std.testing.TmpDir,
    repo: Repository,
    old_hex: [:0]u8,
    new_hex: [:0]u8,
    v2: Oid,

    fn init(gpa: Allocator, io: std.Io) !SyncFixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try Repository.init(gpa, io, tmp.dir, .{});
        var diag: ?Diagnostic = null;
        var layout = try ziggit.discover(gpa, io, tmp.dir, .{}, &diag);
        var repo = Repository.open(gpa, io, layout, .{}, &diag) catch |err| {
            layout.deinit(io);
            return err;
        };
        errdefer repo.deinit();

        const v1 = try repo.odb.write(.blob, "v1\n", null);
        const v2 = try repo.odb.write(.blob, "v2\n", null);
        const same = try repo.odb.write(.blob, "same\n", null);
        const old_tree = try testTree(&repo, &.{ .{ "f", v1 }, .{ "g", same } });
        const new_tree = try testTree(&repo, &.{ .{ "f", v2 }, .{ "g", same } });
        try ziggit.checkoutTree(gpa, io, &repo.odb, tmp.dir, old_tree, .{ .write_index_to = repo.layout.git_dir }, &diag);

        var buf: [Oid.max_formatted_length]u8 = undefined;
        const old_hex = try std.fmt.allocPrintSentinel(gpa, "{s}", .{old_tree.toHex(&buf)}, 0);
        errdefer gpa.free(old_hex);
        const new_hex = try std.fmt.allocPrintSentinel(gpa, "{s}", .{new_tree.toHex(&buf)}, 0);
        return .{ .tmp = tmp, .repo = repo, .old_hex = old_hex, .new_hex = new_hex, .v2 = v2 };
    }

    fn deinit(fx: *SyncFixture, gpa: Allocator) void {
        gpa.free(fx.old_hex);
        gpa.free(fx.new_hex);
        fx.repo.deinit();
        fx.tmp.cleanup();
    }

    fn run(fx: *SyncFixture, gpa: Allocator, io: std.Io, flags: []const [:0]const u8, stderr: *std.Io.Writer) !void {
        var out_buf: [64]u8 = undefined;
        var stdout = std.Io.Writer.fixed(&out_buf);
        var list: [4][:0]const u8 = undefined;
        var n: usize = 0;
        for (flags) |flag| {
            list[n] = flag;
            n += 1;
        }
        list[n] = fx.new_hex;
        list[n + 1] = "--sync-from";
        list[n + 2] = fx.old_hex;
        try checkoutCmd(gpa, io, &fx.repo, list[0 .. n + 3], &stdout, stderr);
        try std.testing.expectEqual(@as(usize, 0), stdout.end);
    }
};

fn testTree(repo: *Repository, files: []const struct { []const u8, Oid }) !Oid {
    var raw: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&raw);
    for (files) |file| {
        try w.print("100644 {s}\x00", .{file[0]});
        try w.writeAll(file[1].slice());
    }
    return repo.odb.write(.tree, w.buffered(), null);
}

test "checkout --sync-from refuses a local change without -f and leaves the files and the index alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try SyncFixture.init(gpa, io);
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "mine\n" });

    const before = try fx.repo.layout.git_dir.readFileAlloc(io, "index", gpa, .limited(1 << 20));
    defer gpa.free(before);
    var errbuf: [512]u8 = undefined;
    var stderr = std.Io.Writer.fixed(&errbuf);
    try std.testing.expectError(error.LocalChanges, fx.run(gpa, io, &.{}, &stderr));
    try std.testing.expect(std.mem.indexOf(u8, stderr.buffered(), "f") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr.buffered(), "LocalChanges") != null);

    const file = try fx.tmp.dir.readFileAlloc(io, "f", gpa, .limited(64));
    defer gpa.free(file);
    try std.testing.expectEqualStrings("mine\n", file);
    const after = try fx.repo.layout.git_dir.readFileAlloc(io, "index", gpa, .limited(1 << 20));
    defer gpa.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

test "checkout --sync-from -f overwrites a local change and writes the index" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try SyncFixture.init(gpa, io);
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "mine\n" });

    var errbuf: [512]u8 = undefined;
    var stderr = std.Io.Writer.fixed(&errbuf);
    try fx.run(gpa, io, &.{"-f"}, &stderr);

    const file = try fx.tmp.dir.readFileAlloc(io, "f", gpa, .limited(64));
    defer gpa.free(file);
    try std.testing.expectEqualStrings("v2\n", file);
    var index = try ziggit.WorktreeIndex.open(gpa, io, fx.repo.layout.git_dir, fx.repo.format);
    defer index.deinit();
    try std.testing.expect(index.find("f").?.oid.eql(fx.v2));
}

test "checkout --sync-from on a clean worktree moves the files and the index together" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try SyncFixture.init(gpa, io);
    defer fx.deinit(gpa);

    var errbuf: [512]u8 = undefined;
    var stderr = std.Io.Writer.fixed(&errbuf);
    try fx.run(gpa, io, &.{}, &stderr);

    const file = try fx.tmp.dir.readFileAlloc(io, "f", gpa, .limited(64));
    defer gpa.free(file);
    try std.testing.expectEqualStrings("v2\n", file);
    var index = try ziggit.WorktreeIndex.open(gpa, io, fx.repo.layout.git_dir, fx.repo.format);
    defer index.deinit();
    try std.testing.expect(index.find("f").?.oid.eql(fx.v2));
    try std.testing.expectEqual(@as(usize, 2), index.entries.len);
}
