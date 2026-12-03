//! A reader for git's unified diff format. It follows `git apply`'s parser:
//! text before the first `diff --git` line is skipped, and a hunk ends when
//! its header counts are met.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Format = @import("ziggit-oid").Format;
const core = @import("ziggit-core");
const Diagnostic = core.Diagnostic;
const FileMode = core.FileMode;
const diff_mod = @import("ziggit-diff");
const Diff = diff_mod.Diff;
const Patch = diff_mod.Patch;
const Hunk = diff_mod.Hunk;
const Line = diff_mod.Line;
const Origin = diff_mod.Origin;
const Status = diff_mod.Status;

pub const ParsePatchError = error{ CorruptPatch, BinaryPatch } || Allocator.Error;

const State = enum { between_files, headers, hunks };

/// Git accepts any line that starts with a backslash and a space and has at
/// least 12 bytes with its LF.
fn isMarker(body: []const u8) bool {
    return std.mem.startsWith(u8, body, "\\ ") and body.len >= 11;
}

const QuoteError = error{ UnterminatedQuote, BadEscape, OctalRange, OutOfMemory };

const Row = struct {
    /// The line without its LF.
    body: []const u8,
    /// The line with its LF, when the text has one.
    full: []const u8,
};

const Cursor = struct {
    text: []const u8,
    pos: usize = 0,
    /// Lines taken so far. The line `peek` shows is number `taken + 1`.
    taken: usize = 0,

    fn peek(c: Cursor) ?Row {
        if (c.pos >= c.text.len) return null;
        const nl = std.mem.indexOfScalarPos(u8, c.text, c.pos, '\n');
        const end = nl orelse c.text.len;
        const full_end = if (nl) |at| at + 1 else c.text.len;
        return .{ .body = c.text[c.pos..end], .full = c.text[c.pos..full_end] };
    }

    fn take(c: *Cursor, row: Row) void {
        c.pos += row.full.len;
        c.taken += 1;
    }
};

const Pending = struct {
    start_line: usize,
    header_old: ?[]const u8 = null,
    header_new: ?[]const u8 = null,
    minus: ?[]const u8 = null,
    plus: ?[]const u8 = null,
    minus_null: bool = false,
    plus_null: bool = false,
    rename_from: ?[]const u8 = null,
    rename_to: ?[]const u8 = null,
    copy_from: ?[]const u8 = null,
    copy_to: ?[]const u8 = null,
    old_mode: ?FileMode = null,
    new_mode: ?FileMode = null,
    index_mode: ?FileMode = null,
    is_new: bool = false,
    is_deleted: bool = false,
    similarity: u8 = 0,
    hunks: std.ArrayList(Hunk) = .empty,

    fn deinitHunks(p: *Pending, gpa: Allocator) void {
        for (p.hunks.items) |*h| h.deinit(gpa);
        p.hunks.deinit(gpa);
    }

    fn oldName(p: Pending) ?[]const u8 {
        return p.rename_from orelse p.copy_from orelse p.minus orelse p.header_old;
    }

    fn newName(p: Pending) ?[]const u8 {
        return p.rename_to orelse p.copy_to orelse p.plus orelse p.header_new;
    }
};

/// Parses `text` into one `Patch` per `diff --git` file. A binary patch
/// returns `BinaryPatch`. A hunk whose body does not match its header
/// counts returns `CorruptPatch`, and `diag` names the line.
pub fn parsePatch(gpa: Allocator, text: []const u8, f: Format, diag: ?*?Diagnostic) ParsePatchError!Diff {
    var parser: Parser = .{
        .gpa = gpa,
        .diag = diag,
        .format = f,
        .arena = .init(gpa),
        .cur = .{ .text = text },
    };
    defer parser.arena.deinit();
    errdefer {
        for (parser.patches.items) |*patch| patch.deinit(gpa);
        parser.patches.deinit(gpa);
        if (parser.pending) |*pend| pend.deinitHunks(gpa);
    }

    var state: State = .between_files;
    while (parser.cur.peek()) |row| {
        switch (state) {
            .between_files => {
                if (std.mem.startsWith(u8, row.body, "diff --git ")) {
                    try parser.begin(row);
                    state = .headers;
                } else parser.cur.take(row);
            },
            .headers => {
                if (std.mem.startsWith(u8, row.body, "diff --git ")) {
                    try parser.finish();
                    state = .between_files;
                } else if (try parser.headerLine(row)) {
                    state = .hunks;
                }
            },
            .hunks => {
                if (std.mem.startsWith(u8, row.body, "diff --git ")) {
                    try parser.finish();
                    state = .between_files;
                } else if (std.mem.startsWith(u8, row.body, "@@ ")) {
                    try parser.hunk(row);
                } else {
                    try parser.rejectBinary(row);
                    parser.cur.take(row);
                }
            },
        }
    }
    if (parser.pending != null) try parser.finish();
    if (parser.patches.items.len == 0) return parser.fail(parser.cur.taken + 1, "No valid patches in input", .{});
    return .{ .patches = try parser.patches.toOwnedSlice(gpa) };
}

const Parser = struct {
    gpa: Allocator,
    diag: ?*?Diagnostic,
    format: Format,
    arena: std.heap.ArenaAllocator,
    cur: Cursor,
    patches: std.ArrayList(Patch) = .empty,
    pending: ?Pending = null,

    fn fail(p: *Parser, line_no: usize, comptime fmt: []const u8, args: anytype) ParsePatchError {
        if (core.wants(p.diag)) {
            const detail = std.fmt.allocPrint(p.gpa, "corrupt patch at line {d}: " ++ fmt, .{line_no} ++ args) catch null;
            core.report(p.diag, p.gpa, .{ .kind = .corrupt_patch, .path = null, .detail = detail });
        }
        return error.CorruptPatch;
    }

    fn quoteFail(p: *Parser, e: QuoteError, line_no: usize) ParsePatchError {
        return switch (e) {
            error.UnterminatedQuote => p.fail(line_no, "unterminated quote in path", .{}),
            error.BadEscape => p.fail(line_no, "bad escape in quoted path", .{}),
            error.OctalRange => p.fail(line_no, "octal escape over 255 in quoted path", .{}),
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    fn pathAt(p: *Parser, text: []const u8, line_no: usize) ParsePatchError!?[]const u8 {
        return pathField(p.arena.allocator(), text) catch |e| p.quoteFail(e, line_no);
    }

    fn rejectBinary(p: *Parser, row: Row) ParsePatchError!void {
        const is_binary = (std.mem.startsWith(u8, row.body, "Binary files ") and std.mem.endsWith(u8, row.body, " differ")) or
            std.mem.startsWith(u8, row.body, "GIT binary patch");
        if (!is_binary) return;
        if (core.wants(p.diag)) {
            const pend = p.pending.?;
            const name = pend.newName() orelse pend.oldName() orelse "";
            const path = p.gpa.dupe(u8, name) catch null;
            const detail = p.gpa.dupe(u8, "binary patches are not supported") catch null;
            core.report(p.diag, p.gpa, .{ .kind = .binary_patch, .path = path, .detail = detail });
        }
        return error.BinaryPatch;
    }

    fn begin(p: *Parser, row: Row) ParsePatchError!void {
        _ = p.arena.reset(.retain_capacity);
        const arena = p.arena.allocator();
        var pend: Pending = .{ .start_line = p.cur.taken + 1 };
        const names = headerNames(arena, row.body["diff --git ".len..]) catch |e| return p.quoteFail(e, pend.start_line);
        if (names) |n| {
            pend.header_old = n.old;
            pend.header_new = n.new;
        }
        p.pending = pend;
        p.cur.take(row);
    }

    /// Reads one extended header line. Returns true when it is the `---`
    /// and `+++` pair that opens the hunks.
    fn headerLine(p: *Parser, row: Row) ParsePatchError!bool {
        const pend = &p.pending.?;
        const line_no = p.cur.taken + 1;
        const body = row.body;
        if (std.mem.startsWith(u8, body, "--- ")) {
            p.cur.take(row);
            const plus = p.cur.peek() orelse return p.fail(line_no + 1, "missing +++ line", .{});
            if (!std.mem.startsWith(u8, plus.body, "+++ ")) return p.fail(line_no + 1, "missing +++ line", .{});
            if (try p.pathAt(body["--- ".len..], line_no)) |name| {
                if (std.mem.eql(u8, name, "/dev/null")) pend.minus_null = true else pend.minus = stripPrefix(name, "a/");
            }
            if (try p.pathAt(plus.body["+++ ".len..], line_no + 1)) |name| {
                if (std.mem.eql(u8, name, "/dev/null")) pend.plus_null = true else pend.plus = stripPrefix(name, "b/");
            }
            p.cur.take(plus);
            return true;
        }
        if (std.mem.startsWith(u8, body, "@@ ")) return true;
        try p.rejectBinary(row);
        defer p.cur.take(row);
        if (std.mem.startsWith(u8, body, "old mode ")) {
            pend.old_mode = try p.mode(body["old mode ".len..], line_no);
        } else if (std.mem.startsWith(u8, body, "new mode ")) {
            pend.new_mode = try p.mode(body["new mode ".len..], line_no);
        } else if (std.mem.startsWith(u8, body, "deleted file mode ")) {
            pend.is_deleted = true;
            pend.old_mode = try p.mode(body["deleted file mode ".len..], line_no);
        } else if (std.mem.startsWith(u8, body, "new file mode ")) {
            pend.is_new = true;
            pend.new_mode = try p.mode(body["new file mode ".len..], line_no);
        } else if (std.mem.startsWith(u8, body, "similarity index ")) {
            const digits = std.mem.trimEnd(u8, body["similarity index ".len..], "%");
            pend.similarity = std.fmt.parseInt(u8, digits, 10) catch return p.fail(line_no, "bad similarity", .{});
            if (pend.similarity > 100) return p.fail(line_no, "bad similarity", .{});
        } else if (std.mem.startsWith(u8, body, "rename from ")) {
            pend.rename_from = try p.pathAt(body["rename from ".len..], line_no);
        } else if (std.mem.startsWith(u8, body, "rename to ")) {
            pend.rename_to = try p.pathAt(body["rename to ".len..], line_no);
        } else if (std.mem.startsWith(u8, body, "copy from ")) {
            pend.copy_from = try p.pathAt(body["copy from ".len..], line_no);
        } else if (std.mem.startsWith(u8, body, "copy to ")) {
            pend.copy_to = try p.pathAt(body["copy to ".len..], line_no);
        } else if (std.mem.startsWith(u8, body, "index ")) {
            try p.indexLine(pend, body["index ".len..], line_no);
        }
        return false;
    }

    fn mode(p: *Parser, text: []const u8, line_no: usize) ParsePatchError!FileMode {
        const raw = std.fmt.parseInt(u32, text, 8) catch return p.fail(line_no, "bad mode", .{});
        return FileMode.fromOctal(raw) orelse p.fail(line_no, "unsupported mode {s}", .{text});
    }

    fn indexLine(p: *Parser, pend: *Pending, text: []const u8, line_no: usize) ParsePatchError!void {
        var words = std.mem.splitScalar(u8, text, ' ');
        const ids = words.next().?;
        const dots = std.mem.indexOf(u8, ids, "..") orelse return p.fail(line_no, "bad index line", .{});
        const limit = p.format.formattedLength();
        if (dots == 0 or dots > limit or ids.len - dots - 2 == 0 or ids.len - dots - 2 > limit) {
            return p.fail(line_no, "bad index line", .{});
        }
        if (words.next()) |m| pend.index_mode = try p.mode(m, line_no);
    }

    fn finish(p: *Parser) ParsePatchError!void {
        var pend = p.pending.?;
        p.pending = null;
        errdefer pend.deinitHunks(p.gpa);
        const status: Status = if (pend.rename_from != null)
            .renamed
        else if (pend.copy_from != null)
            .copied
        else if (pend.is_new or pend.minus_null)
            .added
        else if (pend.is_deleted or pend.plus_null)
            .deleted
        else
            .modified;
        var old_name = pend.oldName();
        var new_name = pend.newName();
        if (status == .added) {
            new_name = new_name orelse old_name;
            old_name = new_name;
        } else if (status == .deleted) {
            old_name = old_name orelse new_name;
            new_name = old_name;
        }
        const old_path = old_name orelse return p.fail(pend.start_line, "no file name", .{});
        const new_path = new_name orelse return p.fail(pend.start_line, "no file name", .{});

        var old_mode = pend.old_mode;
        var new_mode = pend.new_mode;
        if (pend.index_mode) |m| if (status != .added and status != .deleted) {
            if (old_mode == null and new_mode == null) {
                old_mode = m;
                new_mode = m;
            }
        };
        const owned_old = try p.gpa.dupe(u8, old_path);
        errdefer p.gpa.free(owned_old);
        const owned_new = try p.gpa.dupe(u8, new_path);
        errdefer p.gpa.free(owned_new);
        try p.patches.ensureUnusedCapacity(p.gpa, 1);
        const hunks = try pend.hunks.toOwnedSlice(p.gpa);
        p.patches.appendAssumeCapacity(.{
            .old_path = owned_old,
            .new_path = owned_new,
            .status = status,
            .old_mode = old_mode,
            .new_mode = new_mode,
            .similarity = pend.similarity,
            .hunks = hunks,
        });
    }

    fn hunk(p: *Parser, row: Row) ParsePatchError!void {
        const header_no = p.cur.taken + 1;
        const range = try p.hunkHeader(row.body, header_no);
        p.cur.take(row);

        var lines: std.ArrayList(Line) = .empty;
        errdefer {
            for (lines.items) |*l| l.deinit(p.gpa);
            lines.deinit(p.gpa);
        }
        var old_seen: usize = 0;
        var new_seen: usize = 0;
        var old_no = range.old_start;
        var new_no = range.new_start;
        while (old_seen < range.old_lines or new_seen < range.new_lines) {
            const body_row = p.cur.peek() orelse return p.fail(p.cur.taken + 1, "hunk ends early", .{});
            const body = body_row.body;
            const origin: Origin = if (body.len == 0 or body[0] == ' ')
                .context
            else if (body[0] == '+')
                .addition
            else if (body[0] == '-')
                .deletion
            else
                return p.fail(p.cur.taken + 1, "unexpected line in hunk", .{});
            const uses_old = origin != .addition;
            const uses_new = origin != .deletion;
            if ((uses_old and old_seen == range.old_lines) or (uses_new and new_seen == range.new_lines)) {
                return p.fail(p.cur.taken + 1, "hunk has more lines than its header", .{});
            }
            p.cur.take(body_row);
            var keep_lf = true;
            if (p.cur.peek()) |next| if (isMarker(next.body)) {
                keep_lf = false;
                p.cur.take(next);
            };
            const text_part = if (body.len == 0) "" else body[1..];
            const content = try p.lineContent(text_part, keep_lf);
            errdefer p.gpa.free(content);
            try lines.append(p.gpa, .{
                .origin = origin,
                .old_lineno = if (uses_old) old_no else null,
                .new_lineno = if (uses_new) new_no else null,
                .content = content,
            });
            if (uses_old) {
                old_seen += 1;
                old_no += 1;
            }
            if (uses_new) {
                new_seen += 1;
                new_no += 1;
            }
        }
        const owned = try lines.toOwnedSlice(p.gpa);
        errdefer {
            for (owned) |*l| l.deinit(p.gpa);
            p.gpa.free(owned);
        }
        try p.pending.?.hunks.append(p.gpa, .{
            .old_start = range.old_start,
            .old_lines = range.old_lines,
            .new_start = range.new_start,
            .new_lines = range.new_lines,
            .lines = owned,
        });
    }

    fn lineContent(p: *Parser, text: []const u8, keep_lf: bool) Allocator.Error![]u8 {
        const out = try p.gpa.alloc(u8, text.len + @intFromBool(keep_lf));
        @memcpy(out[0..text.len], text);
        if (keep_lf) out[text.len] = '\n';
        return out;
    }

    const Range = struct { old_start: usize, old_lines: usize, new_start: usize, new_lines: usize };

    fn hunkHeader(p: *Parser, body: []const u8, line_no: usize) ParsePatchError!Range {
        const bad = "bad hunk header";
        var words = std.mem.splitScalar(u8, body["@@ ".len..], ' ');
        const old_word = words.next() orelse return p.fail(line_no, bad, .{});
        const new_word = words.next() orelse return p.fail(line_no, bad, .{});
        const close = words.next() orelse return p.fail(line_no, bad, .{});
        if (!std.mem.eql(u8, close, "@@")) return p.fail(line_no, bad, .{});
        if (old_word.len < 2 or old_word[0] != '-' or new_word.len < 2 or new_word[0] != '+') {
            return p.fail(line_no, bad, .{});
        }
        const old = parseRange(old_word[1..]) orelse return p.fail(line_no, bad, .{});
        const new = parseRange(new_word[1..]) orelse return p.fail(line_no, bad, .{});
        return .{ .old_start = old[0], .old_lines = old[1], .new_start = new[0], .new_lines = new[1] };
    }
};

fn parseRange(word: []const u8) ?[2]usize {
    const comma = std.mem.indexOfScalar(u8, word, ',');
    const start = std.fmt.parseInt(usize, word[0 .. comma orelse word.len], 10) catch return null;
    const count = if (comma) |at| (std.fmt.parseInt(usize, word[at + 1 ..], 10) catch return null) else 1;
    return .{ start, count };
}

fn stripPrefix(name: []const u8, prefix: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, prefix)) name[prefix.len..] else name;
}

const Quoted = struct { bytes: []u8, rest: []const u8 };

/// Undoes git's C quoting. `text` starts at the opening quote.
fn unquote(arena: Allocator, text: []const u8) QuoteError!Quoted {
    std.debug.assert(text.len > 0 and text[0] == '"');
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '"') return .{ .bytes = try out.toOwnedSlice(arena), .rest = text[i + 1 ..] };
        if (c != '\\') {
            try out.append(arena, c);
            continue;
        }
        i += 1;
        if (i >= text.len) return error.UnterminatedQuote;
        const e = text[i];
        switch (e) {
            '\\', '"' => try out.append(arena, e),
            't' => try out.append(arena, '\t'),
            'n' => try out.append(arena, '\n'),
            'r' => try out.append(arena, '\r'),
            'a' => try out.append(arena, 7),
            'b' => try out.append(arena, 8),
            'f' => try out.append(arena, 12),
            'v' => try out.append(arena, 11),
            '0'...'7' => {
                var value: u32 = e - '0';
                var digits: usize = 1;
                while (digits < 3 and i + 1 < text.len and text[i + 1] >= '0' and text[i + 1] <= '7') : (digits += 1) {
                    i += 1;
                    value = value * 8 + (text[i] - '0');
                }
                if (value > 255) return error.OctalRange;
                try out.append(arena, @intCast(value));
            },
            else => return error.BadEscape,
        }
    }
    return error.UnterminatedQuote;
}

/// A path that fills the rest of a header line. A tab ends an unquoted one,
/// since `diff` puts a timestamp after it.
fn pathField(arena: Allocator, text: []const u8) QuoteError!?[]const u8 {
    if (text.len == 0) return null;
    if (text[0] == '"') return (try unquote(arena, text)).bytes;
    return text[0 .. std.mem.indexOfScalar(u8, text, '\t') orelse text.len];
}

const Names = struct { old: []const u8, new: []const u8 };

/// Splits the two paths of a `diff --git` line. An unquoted pair with
/// spaces is ambiguous, so the split with equal names wins.
fn headerNames(arena: Allocator, rest: []const u8) QuoteError!?Names {
    if (rest.len == 0) return null;
    if (rest[0] == '"') {
        const first = try unquote(arena, rest);
        if (first.rest.len < 2 or first.rest[0] != ' ') return null;
        const second = first.rest[1..];
        const new = if (second[0] == '"') (try unquote(arena, second)).bytes else second;
        return .{ .old = stripPrefix(first.bytes, "a/"), .new = stripPrefix(new, "b/") };
    }
    if (std.mem.indexOf(u8, rest, " \"")) |at| {
        const new = (try unquote(arena, rest[at + 1 ..])).bytes;
        return .{ .old = stripPrefix(rest[0..at], "a/"), .new = stripPrefix(new, "b/") };
    }
    if ((rest.len - 1) % 2 == 0) {
        const mid = (rest.len - 1) / 2;
        const same = rest[mid] == ' ' and std.mem.startsWith(u8, rest, "a/") and
            std.mem.startsWith(u8, rest[mid + 1 ..], "b/") and
            std.mem.eql(u8, rest[2..mid], rest[mid + 3 ..]);
        if (same) return .{ .old = rest[2..mid], .new = rest[mid + 3 ..] };
    }
    const at = std.mem.indexOf(u8, rest, " b/") orelse return null;
    return .{ .old = stripPrefix(rest[0..at], "a/"), .new = rest[at + 3 ..] };
}

const testing = std.testing;
const Odb = @import("ziggit-odb").Odb;
const Oid = @import("ziggit-oid").Oid;
const Tree = @import("ziggit-object").Tree;

fn writeTestTree(odb: *Odb, entries: []const Tree.Entry) !Oid {
    const tree: Tree = .{ .entries = entries };
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try tree.write(&w);
    return odb.write(.tree, w.buffered(), null);
}

fn expectSamePatch(want: Patch, got: Patch) !void {
    try testing.expectEqualStrings(want.old_path, got.old_path);
    try testing.expectEqualStrings(want.new_path, got.new_path);
    try testing.expectEqual(want.status, got.status);
    try testing.expectEqual(want.similarity, got.similarity);
    if (want.status != .renamed and want.status != .copied) {
        try testing.expectEqual(want.old_mode, got.old_mode);
        try testing.expectEqual(want.new_mode, got.new_mode);
    }
    try testing.expect(!got.binary);
    try testing.expectEqual(want.hunks.len, got.hunks.len);
    for (want.hunks, got.hunks) |wh, gh| {
        try testing.expectEqual(wh.old_start, gh.old_start);
        try testing.expectEqual(wh.old_lines, gh.old_lines);
        try testing.expectEqual(wh.new_start, gh.new_start);
        try testing.expectEqual(wh.new_lines, gh.new_lines);
        try testing.expectEqual(wh.lines.len, gh.lines.len);
        for (wh.lines, gh.lines) |wl, gl| {
            try testing.expectEqual(wl.origin, gl.origin);
            try testing.expectEqual(wl.old_lineno, gl.old_lineno);
            try testing.expectEqual(wl.new_lineno, gl.new_lineno);
            try testing.expectEqualStrings(wl.content, gl.content);
        }
    }
}

test "a diff written by writeUnified parses back to the same patches" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "objects");
    const objects = try tmp.dir.openDir(testing.io, "objects", .{ .iterate = true });
    var odb = try Odb.init(gpa, testing.io, objects, .sha1, .{});
    defer odb.deinit();

    const ten_old = "l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\n";
    const ten_new = "l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nchanged\n";
    const old_tree = try writeTestTree(&odb, &.{
        .{ .mode = .blob, .name = "del.txt", .oid = try odb.write(.blob, "gone\n", null) },
        .{ .mode = .blob, .name = "modify.txt", .oid = try odb.write(.blob, "a\nb\nc\nd\n", null) },
        .{ .mode = .blob, .name = "nonl.txt", .oid = try odb.write(.blob, "one\ntwo", null) },
        .{ .mode = .blob, .name = "old.txt", .oid = try odb.write(.blob, ten_old, null) },
    });
    const new_tree = try writeTestTree(&odb, &.{
        .{ .mode = .blob, .name = "add.txt", .oid = try odb.write(.blob, "x\ny\n", null) },
        .{ .mode = .blob_executable, .name = "modify.txt", .oid = try odb.write(.blob, "a\nB\nc\nd\n", null) },
        .{ .mode = .blob, .name = "nonl.txt", .oid = try odb.write(.blob, "one\ntwo\nthree", null) },
        .{ .mode = .blob, .name = "ren.txt", .oid = try odb.write(.blob, ten_new, null) },
    });
    var want = try diff_mod.diffTrees(gpa, &odb, old_tree, new_tree, .{}, null);
    defer want.deinit(gpa);
    try testing.expectEqual(@as(usize, 5), want.patches.len);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try want.writeUnified(&aw.writer);
    var got = try parsePatch(gpa, aw.written(), .sha1, null);
    defer got.deinit(gpa);

    try testing.expectEqual(want.patches.len, got.patches.len);
    for (want.patches, got.patches) |w, g| try expectSamePatch(w, g);
    var saw_rename = false;
    for (got.patches) |g| if (g.status == .renamed) {
        saw_rename = true;
    };
    try testing.expect(saw_rename);
}

test "a mode-only patch has both modes and no hunks" {
    const gpa = testing.allocator;
    const text = "diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n";
    var got = try parsePatch(gpa, text, .sha1, null);
    defer got.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), got.patches.len);
    const patch = got.patches[0];
    try testing.expectEqual(Status.modified, patch.status);
    try testing.expectEqual(@as(?FileMode, .blob), patch.old_mode);
    try testing.expectEqual(@as(?FileMode, .blob_executable), patch.new_mode);
    try testing.expectEqual(@as(usize, 0), patch.hunks.len);
    try testing.expectEqualStrings("run.sh", patch.new_path);
}

test "a quoted path becomes its bytes" {
    const gpa = testing.allocator;
    const text = "diff --git \"a/sp\\303\\244ce\" \"b/sp\\303\\244ce\"\n--- \"a/sp\\303\\244ce\"\n+++ \"b/sp\\303\\244ce\"\n@@ -1 +1 @@\n-a\n+b\n";
    var got = try parsePatch(gpa, text, .sha1, null);
    defer got.deinit(gpa);
    try testing.expectEqualStrings("sp\u{e4}ce", got.patches[0].old_path);
    try testing.expectEqualStrings("sp\u{e4}ce", got.patches[0].new_path);
}

test "a hunk shorter than its header is corrupt and the diagnostic names the line" {
    const gpa = testing.allocator;
    const text = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,3 +1,3 @@\n a\n-b\n+B\n";
    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try testing.expectError(error.CorruptPatch, parsePatch(gpa, text, .sha1, &diag));
    try testing.expectEqual(Diagnostic.Kind.corrupt_patch, diag.?.kind);
    try testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "line 8") != null);
}

test "a binary patch is refused with its path" {
    const gpa = testing.allocator;
    const text = "diff --git a/x b/x\nindex 1234567..89abcde 100644\nBinary files a/x and b/x differ\n";
    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try testing.expectError(error.BinaryPatch, parsePatch(gpa, text, .sha1, &diag));
    try testing.expectEqualStrings("x", diag.?.path.?);
    try testing.expectError(error.BinaryPatch, parsePatch(gpa, "diff --git a/x b/x\nGIT binary patch\nliteral 0\n", .sha1, null));
}

test "a missing count means one and an empty line is context" {
    const gpa = testing.allocator;
    const text = "commit message text\n\ndiff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/g b/g\n--- a/g\n+++ b/g\n@@ -1,3 +1,3 @@\n a\n\n-c\n+C\n";
    var got = try parsePatch(gpa, text, .sha1, null);
    defer got.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), got.patches.len);
    try testing.expectEqual(@as(usize, 1), got.patches[0].hunks[0].old_lines);
    try testing.expectEqual(@as(usize, 1), got.patches[0].hunks[0].new_lines);
    const lines = got.patches[1].hunks[0].lines;
    try testing.expectEqual(@as(usize, 4), lines.len);
    try testing.expectEqual(Origin.context, lines[1].origin);
    try testing.expectEqualStrings("\n", lines[1].content);
}

test "a parse that fails halfway frees what it built" {
    const text = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/g b/g\n--- a/g\n+++ b/g\n@@ -1,2 +1,2 @@\n a\n";
    try testing.expectError(error.CorruptPatch, parsePatch(testing.allocator, text, .sha1, null));
    var fail_index: usize = 0;
    while (fail_index < 40) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const ok = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n";
        if (parsePatch(failing.allocator(), ok, .sha1, null)) |*d| {
            var owned = d.*;
            owned.deinit(failing.allocator());
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
}

fn expectCorrupt(text: []const u8, needle: []const u8) !void {
    const gpa = testing.allocator;
    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    try testing.expectError(error.CorruptPatch, parsePatch(gpa, text, .sha1, &diag));
    try testing.expectEqual(Diagnostic.Kind.corrupt_patch, diag.?.kind);
    try testing.expect(std.mem.indexOf(u8, diag.?.detail.?, needle) != null);
}

test "a bad quoted path fills the diagnostic with its line" {
    try expectCorrupt("diff --git \"a/f b/f\n--- a/f\n+++ b/f\n", "line 1: unterminated quote");
    try expectCorrupt("diff --git a/f b/f\n--- \"a/f\n+++ b/f\n", "line 2: unterminated quote");
    try expectCorrupt("diff --git a/f b/g\nrename from \"f\\q\"\n", "line 2: bad escape");
    try expectCorrupt("diff --git a/f b/g\ncopy to \"f\\400\"\n", "line 2: octal escape");
}

test "lines after a hunk's counts are used up are ignored" {
    const gpa = testing.allocator;
    const text = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n+x\n y\n";
    var d = try parsePatch(gpa, text, .sha1, null);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), d.patches.len);
    try testing.expectEqual(@as(usize, 2), d.patches[0].hunks[0].lines.len);
}

test "any backslash line of 12 bytes or more is a no newline marker" {
    const gpa = testing.allocator;
    const head = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n";
    var d = try parsePatch(gpa, head ++ "\\ whatever text\n+b\n", .sha1, null);
    defer d.deinit(gpa);
    try testing.expectEqualStrings("a", d.patches[0].hunks[0].lines[0].content);
    try expectCorrupt(head ++ "\\ short\n+b\n", "line 6");
}

test "input with no patch is corrupt" {
    try expectCorrupt("hello\n", "No valid patches in input");
    try expectCorrupt("", "No valid patches in input");
}

test "copy headers and a quoted rename parse" {
    const gpa = testing.allocator;
    const text = "diff --git a/f b/g\nsimilarity index 100%\ncopy from f\ncopy to g\n" ++
        "diff --git \"a/s\\303\\244\" b/t\nsimilarity index 100%\nrename from \"s\\303\\244\"\nrename to t\n";
    var d = try parsePatch(gpa, text, .sha1, null);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), d.patches.len);
    try testing.expectEqual(Status.copied, d.patches[0].status);
    try testing.expectEqualStrings("f", d.patches[0].old_path);
    try testing.expectEqualStrings("g", d.patches[0].new_path);
    try testing.expectEqual(Status.renamed, d.patches[1].status);
    try testing.expectEqualStrings("s\xc3\xa4", d.patches[1].old_path);
    try testing.expectEqualStrings("t", d.patches[1].new_path);
}
