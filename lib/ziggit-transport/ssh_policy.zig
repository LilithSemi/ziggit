//! The host key and credential policy of OpenSSH when it cannot prompt.
//! A `known_hosts` file or a caller's verifier decides host key trust.
//! Keys come from the agent and from the default key files in the home
//! directory. A caller passes every path in. This file reads no
//! environment variable.

const std = @import("std");
const Allocator = std.mem.Allocator;

const core = @import("ziggit-core");
const transport_mod = @import("Transport.zig");
const Diagnostic = transport_mod.Diagnostic;
const credentials_mod = @import("credentials.zig");
const Credential = credentials_mod.Credential;
const AllowedTypes = credentials_mod.AllowedTypes;
const Ssh = @import("ssh.zig").Ssh;

pub const SshPolicy = struct {
    pub const Inputs = struct {
        /// Gives `<home>/.ssh/known_hosts` and the default key files.
        home: ?[]const u8 = null,
        /// The user for a url that names none.
        user: ?[]const u8 = null,
        /// An empty path counts as unset.
        agent_socket: ?[]const u8 = null,
        /// Overrides `<home>/.ssh/known_hosts` and decides host key trust
        /// alone, so it cannot be given with `verifier`.
        known_hosts_path: ?[]const u8 = null,
        /// Decides host key trust in place of any known_hosts file, so it
        /// cannot be given with `known_hosts_path`.
        verifier: ?Ssh.HostKeyVerifier = null,
        verifier_ctx: ?*anyopaque = null,
    };

    inputs: Inputs,
    known_hosts_path: ?[]u8,

    /// `inputs` slices must outlive the policy.
    pub fn init(gpa: Allocator, inputs: Inputs, diag: ?*?Diagnostic) error{ HomeNotSet, ConflictingTrust, OutOfMemory }!SshPolicy {
        if (inputs.verifier != null) {
            if (inputs.known_hosts_path != null) {
                if (core.wants(diag)) {
                    const detail = try gpa.dupe(u8, "known_hosts_path and verifier both decide host key trust, so give only one");
                    core.report(diag, gpa, .{ .kind = .invalid_argument, .path = null, .detail = detail });
                }
                return error.ConflictingTrust;
            }
            return .{ .inputs = inputs, .known_hosts_path = null };
        }
        const path = if (inputs.known_hosts_path) |given|
            try gpa.dupe(u8, given)
        else if (inputs.home) |home|
            try std.fs.path.join(gpa, &.{ home, ".ssh", "known_hosts" })
        else {
            if (core.wants(diag)) {
                const detail = try gpa.dupe(u8, "HOME is not set, so there is no known_hosts file to check the host key against");
                core.report(diag, gpa, .{ .kind = .io, .path = null, .detail = detail });
            }
            return error.HomeNotSet;
        };
        return .{ .inputs = inputs, .known_hosts_path = path };
    }

    pub fn deinit(p: *SshPolicy, gpa: Allocator) void {
        if (p.known_hosts_path) |path| gpa.free(path);
        p.* = undefined;
    }

    pub fn options(p: *const SshPolicy, diag: ?*?Diagnostic) Ssh.SshOptions {
        return .{
            .known_hosts_path = p.known_hosts_path,
            .verifier = p.inputs.verifier orelse refuseEveryKey,
            .verifier_ctx = p.inputs.verifier_ctx,
            .diag = diag,
            .default_user = p.inputs.user,
            .key_home = p.inputs.home,
        };
    }

    /// `ctx` is the `*const SshPolicy`. The policy must outlive the
    /// transport that holds this callback.
    pub fn credentials(ctx: ?*anyopaque, url: []const u8, host: []const u8, allowed: AllowedTypes) ?Credential {
        _ = url;
        _ = host;
        _ = allowed;
        const p: *const SshPolicy = @ptrCast(@alignCast(ctx.?));
        const sock = p.inputs.agent_socket orelse return .none;
        if (sock.len == 0) return .none;
        return .{ .ssh_agent = .{ .socket_path = sock } };
    }
};

/// `known_hosts_path` decides host key trust, so this is never reached.
fn refuseEveryKey(ctx: ?*anyopaque, host: []const u8, key_type: []const u8, key: []const u8) bool {
    _ = ctx;
    _ = host;
    _ = key_type;
    _ = key;
    return false;
}

const all_allowed: AllowedTypes = .{ .bearer = false, .basic = false, .ssh_key = true, .ssh_agent = true };

fn acceptEveryKey(ctx: ?*anyopaque, host: []const u8, key_type: []const u8, key: []const u8) bool {
    _ = ctx;
    _ = host;
    _ = key_type;
    _ = key;
    return true;
}

test "the policy reads known_hosts, the user and the agent from its inputs" {
    const gpa = std.testing.allocator;
    var policy = try SshPolicy.init(gpa, .{ .home = "/h", .user = "u", .agent_socket = "/run/agent" }, null);
    defer policy.deinit(gpa);

    const o = policy.options(null);
    try std.testing.expectEqualStrings("/h/.ssh/known_hosts", o.known_hosts_path.?);
    try std.testing.expectEqualStrings("u", o.default_user.?);
    try std.testing.expectEqualStrings("/h", o.key_home.?);
    try std.testing.expect(!o.verifier(null, "host", "ssh-ed25519", "key"));

    const cred = SshPolicy.credentials(&policy, "ssh://h/r", "h", all_allowed).?;
    try std.testing.expectEqualStrings("/run/agent", cred.ssh_agent.socket_path);
}

test "the policy offers no agent without a socket and no user without a user" {
    const gpa = std.testing.allocator;
    var policy = try SshPolicy.init(gpa, .{ .home = "/h" }, null);
    defer policy.deinit(gpa);

    try std.testing.expect(policy.options(null).default_user == null);
    const cred = SshPolicy.credentials(&policy, "ssh://h/r", "h", all_allowed).?;
    try std.testing.expect(cred == .none);
}

test "the policy treats an empty agent socket as unset" {
    const gpa = std.testing.allocator;
    var policy = try SshPolicy.init(gpa, .{ .home = "/h", .agent_socket = "" }, null);
    defer policy.deinit(gpa);

    const cred = SshPolicy.credentials(&policy, "ssh://h/r", "h", all_allowed).?;
    try std.testing.expect(cred == .none);
}

test "a known_hosts path override works with no home" {
    const gpa = std.testing.allocator;
    var policy = try SshPolicy.init(gpa, .{ .known_hosts_path = "/etc/kh" }, null);
    defer policy.deinit(gpa);

    const o = policy.options(null);
    try std.testing.expectEqualStrings("/etc/kh", o.known_hosts_path.?);
    try std.testing.expect(o.key_home == null);
}

test "a given verifier reaches the options and needs no home" {
    const gpa = std.testing.allocator;
    var marker: u8 = 0;
    var policy = try SshPolicy.init(gpa, .{ .verifier = acceptEveryKey, .verifier_ctx = &marker }, null);
    defer policy.deinit(gpa);

    const o = policy.options(null);
    try std.testing.expect(o.known_hosts_path == null);
    try std.testing.expect(o.verifier(null, "host", "ssh-ed25519", "key"));
    try std.testing.expect(o.verifier_ctx == @as(?*anyopaque, &marker));
}

test "no home and no override is HomeNotSet with a diagnostic" {
    const gpa = std.testing.allocator;
    var diag: ?Diagnostic = null;
    try std.testing.expectError(error.HomeNotSet, SshPolicy.init(gpa, .{}, &diag));
    defer diag.?.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "HOME is not set") != null);
}

test "a verifier and a known_hosts path together are ConflictingTrust" {
    const gpa = std.testing.allocator;
    var diag: ?Diagnostic = null;
    try std.testing.expectError(
        error.ConflictingTrust,
        SshPolicy.init(gpa, .{ .home = "/h", .known_hosts_path = "/etc/kh", .verifier = acceptEveryKey }, &diag),
    );
    defer diag.?.deinit(gpa);
    try std.testing.expectEqual(Diagnostic.Kind.invalid_argument, diag.?.kind);
    try std.testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "both decide host key trust, so give only one") != null);
}
