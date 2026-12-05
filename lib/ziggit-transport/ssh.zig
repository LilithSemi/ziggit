//! `git-upload-pack` over one SSH `exec` channel, driven over `zurl-ssh`.
//!
//! **The vtable is at the command level, and SSH keeps one channel open
//! for the whole session.** `Ssh.open` dials, checks the host key, logs
//! in, and runs `git-upload-pack '<path>'` on one long-lived `exec`
//! channel. `Http` posts once per command; `Ssh` writes each command's
//! pkt-line body to that same channel and answers with a reader over the
//! same channel, because one remote `git-upload-pack` process serves
//! every v2 command of the session. `Command.name` names which command is
//! on the wire, for this module's own diagnostics: `Http` never reads it.
//!
//! **One `zurl_ssh.Client` per `Ssh`, owned by it.** The client and the
//! host-key checker it uses cannot move once they are running, so both
//! live in one heap block (`State`) that this value only ever reaches
//! through a stable pointer; `Ssh` itself stays a small, freely copyable
//! handle.
//!
//! **Host key trust has no default.** `SshOptions.verifier` is required.
//! When `known_hosts_path` is set, the file decides on its own: a
//! record that matches is trusted, anything else is refused, and the
//! caller's own verifier is never asked. A file that cannot be read is a
//! refusal before any socket opens, never a fall-through to trust. When no
//! path is given, every decision goes straight to the caller's verifier.
//!
//! **The repository path is quoted with `zurl_scp.command`'s rule and no
//! other.** That module's own header says a second command builder is how
//! the next injection gets in; this file reuses `command.quote` rather
//! than writing one.
//!
//! **This sends `GIT_PROTOCOL=version=2` as an SSH `env` request, after
//! `open` and before `exec`.** RFC 4254 section 6.4 is git's only way to
//! ask for wire protocol v2 over SSH. There is no other channel for it.
//! **A refusal is the common case, not a fault.** Most `sshd` config
//! (`AcceptEnv`) names no such variable, so a stock server answers
//! `SSH_MSG_CHANNEL_FAILURE`. This treats that one answer as expected: it
//! is not raised past `open`, and the `exec` request after it still runs
//! on the same channel.
//!
//! **This does not make v2 reachable everywhere.** A server that refuses
//! the `env` request answers wire protocol v0, and `ziggit-proto` refuses
//! v0 by design. So this transport reaches a host whose shell reads
//! `GIT_PROTOCOL` (GitHub, GitLab and Gitea all do), and fails, clearly,
//! against a stock `sshd` with a default `AcceptEnv`: `capabilitiesImpl`
//! names the protocol mismatch rather than reporting a bare parse fault.

const std = @import("std");
const Allocator = std.mem.Allocator;

const zurl_ssh = @import("zurl-ssh");
const zurl_scp = @import("zurl-scp");

const core = @import("ziggit-core");
const proto = @import("ziggit-proto");
const pktline_mod = @import("ziggit-pktline");

const transport_mod = @import("Transport.zig");
const Transport = transport_mod.Transport;
const Options = transport_mod.Options;
const Command = transport_mod.Command;
const Capabilities = transport_mod.Capabilities;
const Service = transport_mod.Service;
const Diagnostic = transport_mod.Diagnostic;
const Error = transport_mod.Error;

const credentials_mod = @import("credentials.zig");
const Credential = credentials_mod.Credential;

/// A reader over one SSH channel, adapting `zurl_ssh.Channel.read` to
/// `std.Io.Reader`.
///
/// One instance lives for the whole session, reused across every
/// `capabilities` and `command` call: the underlying channel is the same
/// long-lived process for all of them. `Ssh.open`'s doc explains why. A
/// caller that has not drained a previous response gives up whatever was
/// left in it the moment the next call resets `seek`/`end`, which the
/// `Transport` contract already allows.
const ChannelReader = struct {
    channel: *zurl_ssh.Channel,
    /// The concrete fault behind the last `error.ReadFailed` this
    /// reported, or null. Read by whoever wants more than that one name.
    last_error: ?zurl_ssh.Channel.Error = null,
    interface: std.Io.Reader,

    const vtable: std.Io.Reader.VTable = .{ .stream = stream };

    fn init(channel: *zurl_ssh.Channel, buffer: []u8) ChannelReader {
        return .{
            .channel = channel,
            .last_error = null,
            .interface = .{ .vtable = &vtable, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const cr: *ChannelReader = @alignCast(@fieldParentPtr("interface", r));
        var scratch: [4096]u8 = undefined;
        const want = limit.minInt(scratch.len);
        if (want == 0) return 0;
        const got = cr.channel.read(scratch[0..want]) catch |err| {
            cr.last_error = err;
            return error.ReadFailed;
        };
        // `Channel.read` returning zero means the peer will send no more:
        // it has sent `SSH_MSG_CHANNEL_EOF` or `_CLOSE` and nothing is
        // left buffered. That is exactly what `std.Io.Reader.stream`
        // reports as `error.EndOfStream`.
        if (got == 0) return error.EndOfStream;
        w.writeAll(scratch[0..got]) catch return error.WriteFailed;
        return got;
    }
};

/// Everything this session owns that must not move once it is running:
/// the client (its `Transport` and `Channel` hold pointers into each
/// other), the host-key checker a `Verifier` may point at, and the reader
/// built over the client's own channel.
///
/// Allocated once with `gpa.create` so that `Ssh`, which the brief's
/// signature returns by value, can be copied and moved freely: it only
/// ever carries a pointer to this block.
const State = struct {
    gpa: Allocator,
    client: zurl_ssh.Client,
    /// The SSH agent this session signs through, when the caller answered
    /// with an `ssh_agent` credential. Null for every other credential.
    ///
    /// Allocated rather than held by value: `zurl_ssh.AgentClient` is tens
    /// of kilobytes and **must not move once `connect` has run**, and it
    /// is only worth that space on the sessions that use it. `Client`
    /// borrows the signers this hands out for the whole session, so it
    /// must outlive the client and is closed after it in `deinit`.
    agent: ?*zurl_ssh.AgentClient,
    checker: ?zurl_ssh.knownhosts.Checker,
    /// Owned; the text `checker.policy.known_hosts` borrows. Freed at
    /// `deinit`.
    known_hosts_text: ?[]u8,
    ssh_options: Ssh.SshOptions,
    /// Owned; `Client.Options.peer.host` borrows it for the session's
    /// whole life, including every rekey, so it cannot be a slice into a
    /// caller's `url`.
    host: []u8,
    /// What the remote command has written to standard error, accumulated
    /// across the whole session. Never mixed into a `capabilities` or
    /// `command` reader.
    stderr_buf: std.ArrayList(u8),
    /// The `diag` of whichever `capabilities`/`command` call is current,
    /// so the stderr sink (called from inside a channel read, at any
    /// point during that call) has somewhere to report through.
    pending_diag: ?*?Diagnostic,
    reader: ChannelReader,
    reader_buffer: [8192]u8,
};

pub const Ssh = struct {
    gpa: Allocator,
    io: std.Io,
    state: *State,

    /// Decides whether `key`, of `key_type` (the wire algorithm name, e.g.
    /// `"ssh-ed25519"` or `"ecdsa-sha2-nistp256"`), belongs to `host`. True trusts it.
    pub const HostKeyVerifier = *const fn (
        ctx: ?*anyopaque,
        host: []const u8,
        key_type: []const u8,
        key: []const u8,
    ) bool;

    pub const SshOptions = struct {
        /// A `known_hosts` file that decides host key trust on its own. A
        /// match trusts the key; anything else, including a file that
        /// cannot be read, refuses it and never reaches `verifier`. Null
        /// sends every host key straight to `verifier` instead.
        known_hosts_path: ?[]const u8 = null,
        /// No default and no bypass. A caller must decide host key trust.
        verifier: HostKeyVerifier,
        verifier_ctx: ?*anyopaque = null,
        /// Receives the reason when `open` is refused for a host key or key file fault.
        diag: ?*?Diagnostic = null,
        /// The user for a url that names none. Null makes such a url `error.ProtocolError`.
        default_user: ?[]const u8 = null,
        /// The home directory that the default key files are searched in.
        /// They are tried after the agent keys. A key path in the credential wins.
        key_home: ?[]const u8 = null,
    };

    /// Dials `url` (`ssh://user@host[:port]/path`), checks the host key,
    /// logs in, and runs `git-upload-pack '<path>'` on one `exec` channel.
    ///
    /// `options.credentials` is asked once, for an `ssh_key` credential;
    /// a `null` callback, a `null` answer, or an answer of a shape this
    /// transport cannot use is `error.AuthRequired`.
    pub fn open(gpa: Allocator, io: std.Io, url: []const u8, options: Options, ssh: SshOptions) Error!Ssh {
        const parsed = try parseUrl(url, ssh.default_user);
        if (options.addresses) |list| {
            if (list.len == 0 or list.len > transport_mod.max_pinned_addresses) return error.ProtocolError;
        }

        const cb = options.credentials orelse return error.AuthRequired;
        const cred = cb(options.credentials_ctx, url, parsed.host, .{
            .bearer = false,
            .basic = false,
            .ssh_key = true,
            .ssh_agent = true,
        }) orelse return error.AuthRequired;

        var key_location: zurl_ssh.keyfile.Location = .{ .home = ssh.key_home };
        var key_passphrase: ?[]const u8 = null;
        var key_required = false;
        var agent_socket: ?[]const u8 = null;
        switch (cred) {
            .none => {},
            .ssh_key => |k| {
                key_location = .{ .path = k.path, .home = ssh.key_home };
                key_passphrase = k.passphrase;
                key_required = true;
            },
            .ssh_agent => |a| agent_socket = a.socket_path,
            .bearer, .basic => return error.AuthRequired,
        }

        const state = gpa.create(State) catch return error.OutOfMemory;
        errdefer gpa.destroy(state);
        state.agent = null;
        errdefer if (state.agent) |a| {
            a.close();
            gpa.destroy(a);
        };
        state.gpa = gpa;
        state.ssh_options = ssh;
        state.known_hosts_text = null;
        state.checker = null;
        state.stderr_buf = .empty;
        state.pending_diag = null;

        state.host = gpa.dupe(u8, parsed.host) catch return error.OutOfMemory;
        errdefer gpa.free(state.host);

        if (ssh.known_hosts_path) |path| {
            // A file that does not exist holds no hosts, so every host is unknown.
            // A file that exists and cannot be read is refused.
            const text = readKnownHosts(gpa, io, path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.KnownHostsUnreadable => {
                    recordMessage(gpa, ssh.diag, "known_hosts could not be read");
                    return error.HostKeyRejected;
                },
            };
            state.known_hosts_text = text;
            state.checker = .{ .policy = .{ .known_hosts = text } };
        }
        errdefer if (state.known_hosts_text) |text| gpa.free(text);

        const verifier: zurl_ssh.hostkey.Verifier = if (state.checker) |*checker|
            checker.verifier()
        else
            .{ .ctx = state, .decide = callerVerifierDecide };

        // Connected and asked for its identities BEFORE the client dials, so
        // an agent that is missing or holds no usable key is reported
        // without first spending a round trip on the git host.
        //
        // The order of these two calls is load bearing: `signers()` answers
        // an empty slice until `listIdentities` has run, and no signers is
        // not an error, it is "sign with a key file" instead. Reversing
        // them would silently fall back rather than fault.
        var agent_signers: []const zurl_ssh.signer.Signer = &.{};
        if (agent_socket) |socket_path| {
            // With a default key directory, an agent that cannot be used
            // gives no signers and the default key file is tried.
            const fall_back = ssh.key_home != null;
            const agent = gpa.create(zurl_ssh.AgentClient) catch return error.OutOfMemory;
            if (agent.connect(io, socket_path, .{})) {
                state.agent = agent;
                if (agent.listIdentities()) |_| {
                    agent_signers = agent.signers();
                } else |err| {
                    if (!fall_back) return switch (err) {
                        error.NoUsableIdentity => error.NoUsableAgentKey,
                        else => error.SshAgentUnavailable,
                    };
                    agent.close();
                    gpa.destroy(agent);
                    state.agent = null;
                }
            } else |_| {
                gpa.destroy(agent);
                if (!fall_back) return error.SshAgentUnavailable;
            }
        }

        state.client.open(gpa, io, .{
            .peer = .{ .host = state.host, .port = parsed.port },
            .verifier = verifier,
            .user = parsed.user,
            .dial_addresses = options.addresses orelse &.{},
            .signers = agent_signers,
            .key_location = key_location,
            .key_passphrase = key_passphrase,
            .key_required = key_required,
            .connect_timeout = .{
                .duration = .{ .raw = .fromMilliseconds(options.connect_timeout_ms), .clock = .awake },
            },
            .stall = .{ .duration = .{ .raw = .fromSeconds(options.stall_timeout_s), .clock = .awake } },
            .stderr = .{ .ctx = state, .write = showStderr },
        }) catch |err| {
            var msg_buf: [512]u8 = undefined;
            if (openFailureMessage(&msg_buf, err, state.client.host_key_refusal, key_location.path, state.client.key_skipped)) |msg| {
                recordMessage(gpa, ssh.diag, msg);
            }
            return mapClientError(err);
        };
        errdefer state.client.close();

        const env_buf = gpa.alloc(u8, git_protocol_name.len + git_protocol_value.len + zurl_ssh.connection.max_control_bytes) catch
            return error.OutOfMemory;
        defer gpa.free(env_buf);
        // A refusal here is not fatal: see this file's own doc comment.
        // Receive-pack has no v2 form, so asking for it would be asking
        // the remote for a protocol it cannot speak on this service.
        if (options.service == .upload_pack) {
            state.client.channel.requestEnv(env_buf, git_protocol_name, git_protocol_value) catch |err| switch (err) {
                error.ChannelRequestRefused => {},
                else => return mapChannelError(err),
            };
        }

        const command_text = try buildExecCommand(options.service, parsed.path);
        const exec_buf = gpa.alloc(u8, command_text.len() + zurl_ssh.connection.max_control_bytes) catch
            return error.OutOfMemory;
        defer gpa.free(exec_buf);
        state.client.channel.requestExec(exec_buf, command_text.slice()) catch |err|
            return mapChannelError(err);

        state.reader = ChannelReader.init(&state.client.channel, &state.reader_buffer);

        return .{ .gpa = gpa, .io = io, .state = state };
    }

    pub fn transport(s: *Ssh) Transport {
        return .{ .ptr = s, .vtable = &vtable };
    }

    pub fn deinit(s: *Ssh) void {
        // The client first: it borrows the agent's signers for the
        // whole session, so the agent has to outlive it.
        s.state.client.close();
        if (s.state.agent) |a| {
            a.close();
            s.gpa.destroy(a);
        }
        if (s.state.known_hosts_text) |text| s.gpa.free(text);
        s.gpa.free(s.state.host);
        s.state.stderr_buf.deinit(s.gpa);
        s.gpa.destroy(s.state);
        s.* = undefined;
    }

    const vtable: Transport.VTable = .{
        .capabilities = capabilitiesImpl,
        .command = commandImpl,
        .advertiseRefs = advertiseRefsImpl,
        .close = closeImpl,
    };

    /// The v1 advertisement is already on the channel: the remote sends it
    /// as soon as `open` runs its command. This only rewinds the reader to
    /// the start of it.
    fn advertiseRefsImpl(ctx: *anyopaque, gpa: Allocator, out: **std.Io.Reader, diag: ?*?Diagnostic) Error!void {
        _ = gpa;
        const s: *Ssh = @ptrCast(@alignCast(ctx));
        s.state.pending_diag = diag;
        s.state.reader.interface.seek = 0;
        s.state.reader.interface.end = 0;
        out.* = &s.state.reader.interface;
    }

    fn capabilitiesImpl(ctx: *anyopaque, gpa: Allocator, diag: ?*?Diagnostic) Error!Capabilities {
        const s: *Ssh = @ptrCast(@alignCast(ctx));
        s.state.pending_diag = diag;
        s.state.reader.interface.seek = 0;
        s.state.reader.interface.end = 0;

        var buf: [pktline_mod.Packet.max_data_length]u8 = undefined;
        var remote_message: ?[]u8 = null;
        defer if (remote_message) |m| gpa.free(m);
        return proto.parseCapabilities(gpa, &s.state.reader.interface, &buf, &remote_message) catch |err| {
            if (err == error.RemoteRefused) {
                recordMessage(gpa, diag, remote_message orelse "the ssh server refused the request");
                return error.NotFound;
            }
            // `UnsupportedProtocol` here almost always means the server
            // refused the `GIT_PROTOCOL` env request and answered wire
            // protocol v0, which this build does not implement. Name that,
            // rather than leave a user staring at a bare parse fault.
            const msg = switch (err) {
                error.UnsupportedProtocol => "the ssh server answered git protocol v0 or v1, which this build does not implement, most likely because it refused the GIT_PROTOCOL request",
                else => "reading the ssh capability advertisement failed",
            };
            recordMessage(gpa, diag, msg);
            return switch (err) {
                error.RemoteRefused => unreachable, // handled above
                else => |e| e,
            };
        };
    }

    /// See `VTable.command`. The write goes to the one `exec` channel
    /// `open` started; the reader this hands back is the same one every
    /// call reuses, reset to read the reply to `cmd` from where the
    /// previous call's reply left off.
    fn commandImpl(ctx: *anyopaque, gpa: Allocator, cmd: Command, out: **std.Io.Reader, diag: ?*?Diagnostic) Error!void {
        const s: *Ssh = @ptrCast(@alignCast(ctx));
        s.state.pending_diag = diag;
        s.state.reader.interface.seek = 0;
        s.state.reader.interface.end = 0;

        s.state.client.channel.write(cmd.body) catch |err| {
            var msg_buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(
                &msg_buf,
                "the ssh channel failed while writing the '{s}' command",
                .{cmd.name},
            ) catch "the ssh channel failed while writing the command";
            recordMessage(gpa, diag, msg);
            return mapChannelError(err);
        };

        out.* = &s.state.reader.interface;
    }

    /// Signals the remote `git-upload-pack` that no more commands are
    /// coming. Best effort: the session is torn down for good by
    /// `deinit`, which a caller must still call.
    fn closeImpl(ctx: *anyopaque) void {
        const s: *Ssh = @ptrCast(@alignCast(ctx));
        s.state.client.channel.sendEof() catch {};
    }
};

/// Wraps the caller's `HostKeyVerifier` as a `zurl_ssh.hostkey.Verifier`,
/// for when `SshOptions.known_hosts_path` is null. Reached for an
/// `ssh-ed25519`, `ssh-rsa` or `ecdsa-sha2-*` key: `zurl_ssh` refuses every other type
/// during negotiation, before any `Verifier` is ever asked.
fn callerVerifierDecide(
    ctx: ?*anyopaque,
    peer: zurl_ssh.hostkey.Peer,
    key: zurl_ssh.hostkey.PublicKey,
    blob: []const u8,
) zurl_ssh.hostkey.TrustError!void {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    const key_type = zurl_ssh.hostkey.keyTypeName(key.keyType());
    const accepted = state.ssh_options.verifier(state.ssh_options.verifier_ctx, peer.host, key_type, blob);
    if (!accepted) return error.HostKeyRejected;
}

/// Routes the remote command's standard error into `diag`, rather than
/// discarding it or mixing it into the protocol stream. `ctx` is the
/// `State` the channel was opened with.
fn showStderr(ctx: ?*anyopaque, text: []const u8) void {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    state.stderr_buf.appendSlice(state.gpa, text) catch return;
    const diag = state.pending_diag orelse return;
    const copy = state.gpa.dupe(u8, state.stderr_buf.items) catch return;
    core.report(diag, state.gpa, .{ .kind = .io, .path = null, .detail = copy });
}

/// A parsed `ssh://user@host[:port]/path` remote url.
///
/// **Minimal on purpose.** No `user@host:path` shorthand, no percent
/// decoding: nothing in the test list needs either, and each is a place
/// for a second, subtly different path-quoting question to creep in.
const ParsedUrl = struct {
    user: []const u8,
    host: []const u8,
    port: u16,
    path: []const u8,
};

/// True for git's scp-like remote spelling, `user@host:path`, which is the
/// most common way an ssh remote is written.
///
/// Git's rule, measured against git 2.55 with `GIT_SSH_COMMAND` stubbed
/// rather than assumed: there is no `://`, and a `:` comes before any `/`.
/// An `@` is NOT required by git, and there is no drive-letter exception
/// on a POSIX host, so git reads `C:/x` as host `C` there too. Both are
/// easy to get wrong in the narrow direction, which is why they are
/// written down here.
///
/// A `/` before the `:` means a path that merely contains a colon, such as
/// `./relative:colon`, and stays local.
pub fn isScpLike(url: []const u8) bool {
    if (std.mem.indexOf(u8, url, "://") != null) return false;
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return false;
    // A leading colon names no host.
    if (colon == 0) return false;
    if (std.mem.indexOfScalar(u8, url, '/')) |slash| {
        if (slash < colon) return false;
    }
    return true;
}

const UserSplit = struct { user: []const u8, host: []const u8 };

/// Splits `user@host`. A user that is written must not be empty. With no
/// `@`, `default_user` is used, and it must not be empty either.
fn splitUser(authority: []const u8, default_user: ?[]const u8) Error!UserSplit {
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        if (at == 0) return error.ProtocolError;
        return .{ .user = authority[0..at], .host = authority[at + 1 ..] };
    }
    const user = default_user orelse return error.ProtocolError;
    if (user.len == 0) return error.ProtocolError;
    return .{ .user = user, .host = authority };
}

fn parseUrl(url: []const u8, default_user: ?[]const u8) Error!ParsedUrl {
    const prefix = "ssh://";
    if (!std.mem.startsWith(u8, url, prefix)) {
        if (isScpLike(url)) return parseScpUrl(url, default_user);
        return error.UnsupportedProtocol;
    }
    const rest = url[prefix.len..];

    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.ProtocolError;
    const authority = rest[0..slash];
    const path = rest[slash..];
    // The bare "/" a url with no path at all would leave.
    if (path.len <= 1) return error.ProtocolError;

    const split = try splitUser(authority, default_user);
    const user = split.user;
    const hostport = split.host;
    if (hostport.len == 0) return error.ProtocolError;

    var host = hostport;
    var port: u16 = zurl_ssh.Client.default_port;
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |colon| {
        host = hostport[0..colon];
        port = std.fmt.parseInt(u16, hostport[colon + 1 ..], 10) catch return error.ProtocolError;
    }
    if (host.len == 0) return error.ProtocolError;

    return .{ .user = user, .host = host, .port = port, .path = path };
}

/// `user@host:path`, git's scp-like spelling.
///
/// **The path is kept exactly as written, and is NOT made absolute.** In
/// this spelling `host:work/repo.git` names a path relative to the remote
/// account's home directory, while `host:/srv/repo.git` names an absolute
/// one. Rewriting the first into an `ssh://` url would silently turn it
/// into the second, which is why this is parsed here rather than
/// normalised into a string somewhere earlier.
///
/// A bare `host:path` takes `default_user`. With none it is
/// `error.ProtocolError`, because this library reads no environment and
/// cannot guess the account.
///
/// There is no port in this spelling. Git has none either: a second colon
/// would be ambiguous with the path.
fn parseScpUrl(url: []const u8, default_user: ?[]const u8) Error!ParsedUrl {
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return error.ProtocolError;
    const authority = url[0..colon];
    const path = url[colon + 1 ..];
    if (path.len == 0) return error.ProtocolError;

    const split = try splitUser(authority, default_user);
    if (split.host.len == 0) return error.ProtocolError;

    return .{ .user = split.user, .host = split.host, .port = zurl_ssh.Client.default_port, .path = path };
}

/// The service name, a space, then `path` quoted with
/// `zurl_scp.command`'s rule. Its module header states that rule once;
/// nothing here writes a second one.
const max_service_name = @max(
    Service.upload_pack.wireName().len,
    Service.receive_pack.wireName().len,
);

const ExecCommand = struct {
    storage: [max_service_name + 2 + zurl_scp.command.max_path_bytes * zurl_scp.command.quote_growth]u8,
    text_len: usize,

    fn slice(c: *const ExecCommand) []const u8 {
        return c.storage[0..c.text_len];
    }

    fn len(c: *const ExecCommand) usize {
        return c.text_len;
    }
};

/// The `env` request name and value git sends to ask for wire protocol
/// v2 over SSH. See this file's module doc comment for why a refusal of
/// this request is expected and not an error.
const git_protocol_name = "GIT_PROTOCOL";
const git_protocol_value = "version=2";

fn buildExecCommand(service: Service, path: []const u8) Error!ExecCommand {
    const exec_prefix = service.wireName();
    // Checked before any quoting runs, so a path far past what this
    // build ever sends cannot make `quote` walk megabytes of input first.
    if (path.len == 0 or path.len > zurl_scp.command.max_path_bytes) return error.ProtocolError;

    var out: ExecCommand = .{ .storage = undefined, .text_len = 0 };
    @memcpy(out.storage[0..exec_prefix.len], exec_prefix);
    out.storage[exec_prefix.len] = ' ';
    const head = exec_prefix.len + 1;
    const quoted = zurl_scp.command.quote(out.storage[head..], path) catch
        return error.ProtocolError;
    out.text_len = head + quoted.len;
    return out;
}

fn recordMessage(gpa: Allocator, diag: ?*?Diagnostic, msg: []const u8) void {
    if (!core.wants(diag)) return;
    const detail = gpa.dupe(u8, msg) catch return;
    core.report(diag, gpa, .{ .kind = .io, .path = null, .detail = detail });
}

/// Text for the faults of `Client.open` that a bare error code cannot
/// explain, or null for any other fault. The text lives in `buf` or is static.
fn openFailureMessage(
    buf: []u8,
    err: zurl_ssh.Client.Error,
    refusal: ?zurl_ssh.algorithms.Refusal,
    key_path: ?[]const u8,
    key_skipped: ?zurl_ssh.keyfile.LoadError,
) ?[]const u8 {
    return switch (err) {
        error.NoCommonHostKeyAlgorithm => if (refusal) |r|
            std.fmt.bufPrint(
                buf,
                "the server offers {s} and zurl refuses it, because {s}",
                .{ r.algorithm, r.reason },
            ) catch "the server offers a host key algorithm that zurl refuses"
        else
            null,
        error.AuthenticationFailed, error.NoUsableAuthMethod => if (key_skipped) |skipped|
            std.fmt.bufPrint(
                buf,
                "the default key file was not used: {s}",
                .{skippedReason(skipped)},
            ) catch "a default key file was not used"
        else
            null,
        error.HostKeyUnknown => "the host key is not in known_hosts",
        error.HostKeyChanged => "the host key does not match the known_hosts record, and ziggit does not update it",
        error.HostKeyOtherTypeKnown => "known_hosts has a key of another type for this host, so the new key is not trusted. Do not add it with ssh-keyscan",
        error.PrivateKeyPemEncrypted => std.fmt.bufPrint(
            buf,
            "the key file is encrypted PEM, which ziggit cannot read. Rewrite it with: ssh-keygen -p -f {s}",
            .{key_path orelse "<file>"},
        ) catch "the key file is encrypted PEM, which ziggit cannot read. Rewrite it with ssh-keygen -p",
        else => null,
    };
}

fn skippedReason(err: zurl_ssh.keyfile.LoadError) []const u8 {
    return switch (err) {
        error.PrivateKeyPassphraseRequired => "it needs a passphrase",
        error.PrivateKeyPassphraseWrong => "its passphrase was wrong",
        error.KeyFileUnreadable => "it could not be read",
        error.KeyFileTooLong, error.PrivateKeyTooLong => "it is too long",
        error.PrivateKeyPemEncrypted => "it is an encrypted PEM file, rewrite it with ssh-keygen -p",
        error.PrivateKeyNotOpenSsh => "it is not in a key format zurl reads",
        error.PrivateKeyAlgorithmUnsupported,
        error.PrivateKeyRsaSizeUnsupported,
        error.PrivateKeyCipherUnsupported,
        error.PrivateKeyKdfUnsupported,
        error.PrivateKeyKdfRoundsOutOfRange,
        error.PrivateKeyCountUnsupported,
        => "its key type or encryption is not supported",
        error.OutOfMemory,
        error.KeyPathTooLong,
        error.KeyHomeUnknown,
        error.KeyFileNotFound,
        error.PrivateKeyBase64Invalid,
        error.PrivateKeyMagicWrong,
        error.PrivateKeyMalformed,
        error.PrivateKeyKdfFailed,
        error.PrivateKeyCorrupt,
        error.PrivateKeyNotCanonical,
        error.PrivateKeyInconsistent,
        => "it is corrupt",
    };
}

/// Maps a fault from `zurl_ssh.Client.open` onto this project's taxonomy.
///
/// The error code carries no detail text. `openFailureMessage` supplies it
/// where a fault needs it. `PrivateKeyAlgorithmUnsupported`
/// covers the caller's own key (a DSA or security key); `NoCommonHostKeyAlgorithm`
/// covers the server's (it offered no Ed25519, ECDSA or RSA SHA-2 host key, for
/// example a SHA-1 only server). Both are `UnsupportedKeyType`.
fn mapClientError(err: zurl_ssh.Client.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PrivateKeyAlgorithmUnsupported => error.UnsupportedKeyType,
        error.NoCommonHostKeyAlgorithm => error.UnsupportedKeyType,
        error.PrivateKeyPemEncrypted => error.UnsupportedKeyType,
        error.PrivateKeyRsaSizeUnsupported => error.UnsupportedKeyType,
        error.HostKeyRsaModulusTooSmall, error.HostKeyRsaModulusTooLarge => error.HostKeyRejected,
        error.PrivateKeyInconsistent => error.AuthFailed,
        error.TooManySigners => error.AuthFailed,
        error.SignatureAlgorithmMismatch => error.AuthFailed,
        error.ExtInfoTooLong, error.ExtInfoMalformed => error.ProtocolError,
        error.HostKeyUnknown,
        error.HostKeyChanged,
        error.HostKeyRejected,
        error.HostKeyAlgorithmUnknown,
        error.HostKeyOtherTypeKnown,
        error.HostKeyCheckFailed,
        => error.HostKeyRejected,
        error.AuthenticationFailed, error.NoUsableAuthMethod => error.AuthFailed,
        error.PrivateKeyNotOpenSsh,
        error.PrivateKeyCountUnsupported,
        error.PrivateKeyCipherUnsupported,
        error.PrivateKeyKdfUnsupported,
        error.PrivateKeyKdfRoundsOutOfRange,
        error.HostKeyAlgorithmUnsupported,
        => error.UnsupportedKeyType,
        error.KeyPathTooLong,
        error.KeyHomeUnknown,
        error.KeyFileNotFound,
        error.KeyFileUnreadable,
        error.KeyFileTooLong,
        error.PrivateKeyTooLong,
        error.PrivateKeyBase64Invalid,
        error.PrivateKeyMagicWrong,
        error.PrivateKeyMalformed,
        error.PrivateKeyKdfFailed,
        error.PrivateKeyPassphraseRequired,
        error.PrivateKeyPassphraseWrong,
        error.PrivateKeyCorrupt,
        error.PrivateKeyNotCanonical,
        error.SignatureFailed,
        error.SignerRefused,
        error.SignerUnavailable,
        error.UserNameTooLong,
        error.UserNameEmpty,
        error.PasswordTooLong,
        error.PasswordChangeRequired,
        error.KeyboardInteractivePromptUnsupported,
        error.TooManyPrompts,
        => error.AuthFailed,
        error.HostKeyAlgorithmMismatch,
        error.HostKeyMalformed,
        error.HostKeyNotCanonical,
        error.HostKeySignatureInvalid,
        error.HostKeyTooLong,
        => error.HostKeyRejected,
        error.NoCommonKexAlgorithm,
        error.NoCommonCipher,
        error.NoCommonCompression,
        error.UnsupportedProtocolVersion,
        error.ConnectTimeoutUnsupported,
        error.ReadTimeoutUnsupported,
        => error.UnsupportedProtocol,
        error.TlsCertificateNotVerified,
        error.TlsBadSignatureScheme,
        error.TlsBadRsaSignatureBitCount,
        error.TlsCertificateRevoked,
        error.TlsCrlUntrusted,
        error.TlsCrlOutOfDate,
        error.TlsCertificateStatusMissing,
        error.TlsCertificateStatusInvalid,
        error.TlsCertificateStatusRevoked,
        error.UnsupportedCertificateVersion,
        error.CertificateFieldHasInvalidLength,
        error.CertificateHostMismatch,
        error.CertificatePublicKeyInvalid,
        error.CertificateExpired,
        error.CertificateFieldHasWrongDataType,
        error.CertificateIssuerMismatch,
        error.CertificateNotYetValid,
        error.CertificateSignatureAlgorithmMismatch,
        error.CertificateSignatureAlgorithmUnsupported,
        error.CertificateSignatureInvalid,
        error.CertificateSignatureInvalidLength,
        error.CertificateSignatureNamedCurveUnsupported,
        error.CertificateSignatureUnsupportedBitCount,
        error.CertificateTimeInvalid,
        error.CertificateHasUnrecognizedObjectId,
        error.CertificateHasInvalidBitString,
        error.CertificateIssuerNotCa,
        error.CertificateIssuerCannotSignCertificates,
        error.CertificateNotForServerAuth,
        error.CertificateNameNotPermitted,
        error.CertificatePathLengthExceeded,
        error.CertificateChainTooLong,
        error.CertificateSignatureAlgorithmWeak,
        error.CertificatePublicKeyTooWeak,
        error.CertificateHasDuplicateExtension,
        => error.TlsVerificationFailed,
        error.WriteFailed,
        error.ReadFailed,
        error.Canceled,
        error.SystemResources,
        error.ConnectionResetByPeer,
        error.SocketUnconnected,
        error.AccessDenied,
        error.LockViolation,
        error.Unexpected,
        error.EndOfStream,
        error.DiskQuota,
        error.NoSpaceLeft,
        error.NotOpenForWriting,
        error.NetworkDown,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.ConnectionRefused,
        error.AddressFamilyUnsupported,
        error.FastOpenAlreadyInProgress,
        error.SocketNotBound,
        error.EntropyUnavailable,
        error.InsufficientEntropy,
        error.OperationTimedOut,
        error.CouldNotResolveHost,
        error.CouldNotConnect,
        error.PeerDisconnected,
        error.PeerStalled,
        error.TransferTooSlow,
        error.TlsConnectionTruncated,
        => error.NetworkFailed,
        error.StreamTooLong,
        error.NonCanonical,
        error.BufferTooSmall,
        error.InvalidEncoding,
        error.IdentityElement,
        error.WeakPublicKey,
        error.SignatureVerificationFailed,
        error.NegativeIntoUnsigned,
        error.TargetTooSmall,
        error.InvalidSignature,
        error.NotSquare,
        error.TlsAlert,
        error.TlsBadRecordMac,
        error.TlsDecodeError,
        error.TlsRecordOverflow,
        error.TlsUnexpectedMessage,
        error.TlsIllegalParameter,
        error.TlsDecryptFailure,
        error.TlsDecryptError,
        error.TlsAlpnOfferInvalid,
        error.TlsAlpnProtocolNotOffered,
        error.TlsHostNameTooLong,
        error.TlsVersionTooLow,
        error.TlsVersionTooHigh,
        error.TlsVersionRangeEmpty,
        error.UpgradeFailed,
        error.ResolverAttemptsZero,
        error.ResolverSearchNameTooLong,
        error.PayloadTooLong,
        error.LineTooLong,
        error.NotIdentification,
        error.IdentificationHasControlByte,
        error.IdentificationTooLong,
        error.IdentificationMalformed,
        error.NoIdentification,
        error.SoftwareNameInvalid,
        error.Truncated,
        error.LengthOutOfRange,
        error.WrongMessage,
        error.ReplyHasTrailingBytes,
        error.TrailingBytes,
        error.ServerPublicKeyMalformed,
        error.ServerPublicKeyWeak,
        error.PacketLengthOutOfRange,
        error.PacketNotBlockAligned,
        error.PaddingTooShort,
        error.PaddingLongerThanPacket,
        error.EmptyPacket,
        error.TooManyIdlePackets,
        error.RekeyBacklogFull,
        error.KexinitExpected,
        error.KexinitTooLong,
        error.KexMessageUnexpected,
        error.StrictKexViolation,
        error.ChannelOpenRefused,
        error.ChannelNumberMismatch,
        error.ChannelPacketSizeInvalid,
        error.ChannelWindowInvalid,
        error.WindowOverflow,
        error.PeerWindowExceeded,
        error.PeerDataAfterClose,
        error.ChannelWindowTooLarge,
        error.PeerPacketTooLong,
        error.ChannelUnknown,
        error.ChannelRequestRefused,
        error.ChannelClosed,
        error.ChannelStateInvalid,
        error.MessageTooLong,
        error.PacketBoundInvalid,
        error.ChannelBoundInvalid,
        error.MethodListTooLong,
        error.BannerTooLong,
        error.SessionNotEstablished,
        error.ServiceRefused,
        error.ServiceMismatch,
        error.UnexpectedAuthMessage,
        error.EmptyAuthPayload,
        error.PublicKeyOkMismatch,
        error.PublicKeyAcceptedUnproven,
        error.TooManyAuthRounds,
        error.TooManyBanners,
        => error.ProtocolError,
    };
}

fn mapChannelError(err: zurl_ssh.Channel.Error) Error {
    return switch (err) {
        error.ChannelOpenRefused, error.ChannelRequestRefused => error.ProtocolError,
        else => error.ConnectionLost,
    };
}

const testing = std.testing;

fn acceptAllVerifier(ctx: ?*anyopaque, host: []const u8, key_type: []const u8, key: []const u8) bool {
    _ = ctx;
    _ = host;
    _ = key_type;
    _ = key;
    return true;
}

fn rejectAllVerifier(ctx: ?*anyopaque, host: []const u8, key_type: []const u8, key: []const u8) bool {
    _ = ctx;
    _ = host;
    _ = key_type;
    _ = key;
    return false;
}

/// A temporary home for one private key file, so a credential callback
/// can name a real path on disk.
const TestKeyFile = struct {
    tmp: testing.TmpDir,
    storage: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init(t: *TestKeyFile, name: []const u8, contents: []const u8) !void {
        t.tmp = testing.tmpDir(.{});
        errdefer t.tmp.cleanup();
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = contents });

        var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try t.tmp.dir.realPath(testing.io, &root_storage);
        const p = try std.fmt.bufPrint(&t.storage, "{s}/{s}", .{ root_storage[0..root_len], name });
        t.len = p.len;
    }

    fn deinit(t: *TestKeyFile) void {
        t.tmp.cleanup();
    }

    fn path(t: *const TestKeyFile) []const u8 {
        return t.storage[0..t.len];
    }
};

fn testUrl(buf: []u8, port: u16, repo_path: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "ssh://alice@127.0.0.1:{d}{s}", .{ port, repo_path }) catch unreachable;
}

// expected

test "open runs git-upload-pack with the repository path" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{
        .auth = .{ .accept_none = true, .methods = "none" },
        .connection = .{ .service = .idle, .accept_request = "exec" },
    });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var s = try Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier });
    defer s.deinit();

    try testing.expectEqualStrings("git-upload-pack '/tmp/test-repo.git'", server.execCommand());
}

test "command writes to the exec channel and reads the reply" {
    const gpa = testing.allocator;
    const packfile_response = "0008NAK\n0000";

    var server: zurl_ssh.test_server = undefined;
    try server.start(.{
        .auth = .{ .accept_none = true, .methods = "none" },
        .connection = .{
            .service = .write_body,
            .body = packfile_response,
            .accept_request = "exec",
        },
    });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var s = try Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier });
    defer s.deinit();

    var out: *std.Io.Reader = undefined;
    try s.transport().command(gpa, .{ .name = "fetch", .body = "0000" }, &out, null);

    const body = try out.allocRemaining(gpa, .unlimited);
    defer gpa.free(body);
    try testing.expectEqualStrings(packfile_response, body);
}

test "a server that refuses the env request still runs the exec that follows it" {
    // **This is the case a real host meets in the field.** OpenSSH answers
    // an `env` request from `AcceptEnv`, which names nothing by default, so
    // the ordinary answer is `SSH_MSG_CHANNEL_FAILURE`. `Ssh.open` must not
    // treat that as a broken channel: the command still has to run and its
    // output still has to come back, on the very same channel.
    const gpa = testing.allocator;
    const packfile_response = "0008NAK\n0000";

    var server: zurl_ssh.test_server = undefined;
    try server.start(.{
        .auth = .{ .accept_none = true, .methods = "none" },
        .connection = .{
            .service = .write_body,
            .body = packfile_response,
            // Only "exec" is accepted, so the "env" request ahead of it is
            // refused: this is the fixture's own model of a stock `sshd`.
            .accept_request = "exec",
        },
    });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var s = try Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier });
    defer s.deinit();

    // The refused request still carried the right name and value: a
    // refusal is not a reason to have sent nothing, or the wrong thing.
    try testing.expectEqualStrings("GIT_PROTOCOL", server.envName());
    try testing.expectEqualStrings("version=2", server.envValue());
    try testing.expectEqualStrings("git-upload-pack '/tmp/test-repo.git'", server.execCommand());

    var out: *std.Io.Reader = undefined;
    try s.transport().command(gpa, .{ .name = "fetch", .body = "0000" }, &out, null);

    const body = try out.allocRemaining(gpa, .unlimited);
    defer gpa.free(body);
    try testing.expectEqualStrings(packfile_response, body);
}

test "a server that accepts the env request answers it with success, not a refusal" {
    // **The fixture accepts one named request per connection and stops
    // there** (see `zurl_ssh.Channel.requestEnv`'s own test of this exact
    // shape), so a server that accepts both `env` and the `exec` after it
    // cannot be modelled in one connection. This drives `zurl_ssh.Client`
    // directly, with the same name, value and buffer size `Ssh.open` uses,
    // to prove the accepting half of that same call: no
    // `ChannelRequestRefused`, and the name and value reach the wire
    // unchanged.
    const gpa = testing.allocator;

    var server: zurl_ssh.test_server = undefined;
    try server.start(.{
        .auth = .{ .accept_none = true, .methods = "none" },
        .connection = .{ .service = .idle, .accept_request = "env" },
    });
    defer server.stop();

    var client: zurl_ssh.Client = undefined;
    try client.open(gpa, testing.io, .{
        .peer = .{ .host = "127.0.0.1", .port = server.port() },
        .verifier = server.verifier(),
        .user = "alice",
    });
    defer client.close();

    var buf: [git_protocol_name.len + git_protocol_value.len + zurl_ssh.connection.max_control_bytes]u8 = undefined;
    try client.channel.requestEnv(&buf, git_protocol_name, git_protocol_value);

    try testing.expectEqualStrings(git_protocol_name, server.envName());
    try testing.expectEqualStrings(git_protocol_value, server.envValue());
}

test "the server's stderr is captured and not mixed into the protocol stream" {
    const gpa = testing.allocator;
    const packfile_response = "0008NAK\n0000";

    var server: zurl_ssh.test_server = undefined;
    try server.start(.{
        .auth = .{ .accept_none = true, .methods = "none" },
        .connection = .{
            .service = .write_body,
            .body = packfile_response,
            .stderr_text = "remote: warning about something\n",
            .accept_request = "exec",
        },
    });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var s = try Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier });
    defer s.deinit();

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);

    var out: *std.Io.Reader = undefined;
    try s.transport().command(gpa, .{ .name = "fetch", .body = "0000" }, &out, &diag);

    const body = try out.allocRemaining(gpa, .unlimited);
    defer gpa.free(body);
    // The body carries only what git-upload-pack itself wrote.
    try testing.expectEqualStrings(packfile_response, body);

    // The stderr text reached diag, and not the body above.
    try testing.expect(diag != null);
    try testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "remote: warning about something") != null);
}

test "a DSA host key is UnsupportedKeyType, not a handshake failure" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    // No algorithm this build supports is in the offer, so negotiation finds
    // no common host key algorithm.
    try server.start(.{ .host_key_names = "ssh-dss" });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier });
    try testing.expectError(error.UnsupportedKeyType, result);
}

test "an RSA host key reaches the caller verifier as ssh-rsa" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{ .host_key_names = "rsa-sha2-512", .rsa_host_key = true });
    defer server.stop();

    const Seen = struct {
        var name: [16]u8 = undefined;
        var len: usize = 0;

        fn verify(ctx: ?*anyopaque, host: []const u8, key_type: []const u8, key: []const u8) bool {
            _ = ctx;
            _ = host;
            _ = key;
            @memcpy(name[0..key_type.len], key_type);
            len = key_type.len;
            return false;
        }
    };

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = Seen.verify });
    try testing.expectError(error.HostKeyRejected, result);
    try testing.expectEqualStrings("ssh-rsa", Seen.name[0..Seen.len]);
}

test "an ECDSA host key reaches the caller verifier as ecdsa-sha2-nistp256" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{ .host_key_names = "ecdsa-sha2-nistp256", .ecdsa_host_key = .p256 });
    defer server.stop();

    const Seen = struct {
        var name: [32]u8 = undefined;
        var len: usize = 0;

        fn verify(ctx: ?*anyopaque, host: []const u8, key_type: []const u8, key: []const u8) bool {
            _ = ctx;
            _ = host;
            _ = key;
            @memcpy(name[0..key_type.len], key_type);
            len = key_type.len;
            return false;
        }
    };

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = Seen.verify });
    try testing.expectError(error.HostKeyRejected, result);
    try testing.expectEqualStrings("ecdsa-sha2-nistp256", Seen.name[0..Seen.len]);
}

test "a host key the verifier rejects is HostKeyRejected" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{});
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = rejectAllVerifier });
    try testing.expectError(error.HostKeyRejected, result);
}

test "a repository path containing a single quote is quoted, not injected" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{
        .auth = .{ .accept_none = true, .methods = "none" },
        .connection = .{ .service = .idle, .accept_request = "exec" },
    });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/it's-a-repo.git");

    var s = try Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier });
    defer s.deinit();

    try testing.expectEqualStrings(
        "git-upload-pack '/tmp/it'\"'\"'s-a-repo.git'",
        server.execCommand(),
    );
}

const NoneCredential = struct {
    fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
        _ = ctx;
        _ = url_;
        _ = host;
        _ = allowed;
        return .{ .none = {} };
    }
};

test "a missing known_hosts file gives no error before the connection" {
    const gpa = testing.allocator;
    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);

    // Nothing listens on port 1, so the connection is the first fault.
    const result = Ssh.open(
        gpa,
        testing.io,
        "ssh://alice@127.0.0.1:1/tmp/test-repo.git",
        .{ .credentials = NoneCredential.get },
        .{ .verifier = acceptAllVerifier, .known_hosts_path = "/nonexistent/ziggit-test-known-hosts", .diag = &diag },
    );
    try testing.expectError(error.NetworkFailed, result);
    try testing.expect(diag == null);
}

test "a host key is unknown when the known_hosts file does not exist" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{});
    defer server.stop();

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = NoneCredential.get }, .{
        .verifier = acceptAllVerifier,
        .known_hosts_path = "/nonexistent/ziggit-test-known-hosts",
        .diag = &diag,
    });
    try testing.expectError(error.HostKeyRejected, result);
    try testing.expectEqualStrings("the host key is not in known_hosts", diag.?.detail.?);
}

test "a known_hosts path that cannot be read is refused with a message" {
    const gpa = testing.allocator;
    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);

    // A directory exists and cannot be read as a file.
    const result = Ssh.open(
        gpa,
        testing.io,
        "ssh://alice@127.0.0.1:1/tmp/test-repo.git",
        .{ .credentials = NoneCredential.get },
        .{ .verifier = acceptAllVerifier, .known_hosts_path = "/", .diag = &diag },
    );
    try testing.expectError(error.HostKeyRejected, result);
    try testing.expectEqualStrings("known_hosts could not be read", diag.?.detail.?);
}

test "a DSA client key is UnsupportedKeyType" {
    const gpa = testing.allocator;
    var key_file: TestKeyFile = undefined;
    try key_file.init("id_dsa", zurl_ssh.privatekey.test_unsupported_key);
    defer key_file.deinit();

    var server: zurl_ssh.test_server = undefined;
    try server.start(.{});
    defer server.stop();

    const Cb = struct {
        var path_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var path_len: usize = 0;

        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .ssh_key = .{ .path = path_storage[0..path_len], .passphrase = null } };
        }
    };
    @memcpy(Cb.path_storage[0..key_file.path().len], key_file.path());
    Cb.path_len = key_file.path().len;

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier });
    try testing.expectError(error.UnsupportedKeyType, result);
}

test "an ssh_agent credential naming a socket that is not there is SshAgentUnavailable" {
    // No server is started, and the port below has nothing listening. So
    // this also pins the ORDER: the agent is contacted before the client
    // dials, and a dial-first implementation would answer with a network
    // fault instead. Contacting a git host before reading the caller's own
    // arguments spends a round trip to learn something already knowable.
    const gpa = testing.allocator;

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .ssh_agent = .{ .socket_path = "/nonexistent/ziggit-test-agent.sock" } };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, 1, "/tmp/test-repo.git");

    try testing.expectError(
        error.SshAgentUnavailable,
        Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier }),
    );
}

test "the ssh transport offers ssh_agent as an allowed credential shape" {
    // A caller cannot answer with a shape it is never told is allowed, so
    // this flag is the whole interface for reaching the agent.
    const gpa = testing.allocator;

    const Cb = struct {
        var saw_ssh_agent: bool = false;
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            saw_ssh_agent = allowed.ssh_agent;
            return null;
        }
    };
    Cb.saw_ssh_agent = false;

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, 1, "/tmp/test-repo.git");

    try testing.expectError(
        error.AuthRequired,
        Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier }),
    );
    try testing.expect(Cb.saw_ssh_agent);
}

test "git's scp-like spelling is recognised, and a path with a colon in it is not" {
    // Every case below was measured against git 2.55 with
    // `GIT_SSH_COMMAND` stubbed, not reasoned about. Two are easy to get
    // wrong in the narrow direction: git needs no `@`, and on a POSIX host
    // it has no drive-letter exception either.
    try testing.expect(isScpLike("git@github.com:LilithSemi/ziggit"));
    try testing.expect(isScpLike("host.invalid:foo/bar"));
    try testing.expect(isScpLike("git@host.invalid:/abs/path"));
    try testing.expect(isScpLike("C:/drive/path"));

    // A `/` before the `:` means a path that merely contains a colon.
    try testing.expect(!isScpLike("./relative:colon"));
    try testing.expect(!isScpLike("/tmp/abs:colon"));
    // A url with a scheme is never scp-like.
    try testing.expect(!isScpLike("ssh://git@host/path"));
    try testing.expect(!isScpLike("https://host/path"));
    // No colon at all, and a leading colon that names no host.
    try testing.expect(!isScpLike("/plain/path"));
    try testing.expect(!isScpLike(":nohost/path"));
}

test "an scp-like url keeps its path relative, rather than becoming absolute" {
    // `host:work/repo.git` names a path relative to the remote account's
    // home. Rewriting it into `ssh://host/work/repo.git` would quietly
    // make it absolute and fetch the wrong thing, which is why this is
    // parsed rather than normalised into a string.
    const relative = try parseUrl("git@example.com:work/repo.git", null);
    try testing.expectEqualStrings("git", relative.user);
    try testing.expectEqualStrings("example.com", relative.host);
    try testing.expectEqualStrings("work/repo.git", relative.path);
    try testing.expectEqual(zurl_ssh.Client.default_port, relative.port);

    const absolute = try parseUrl("git@example.com:/srv/repo.git", null);
    try testing.expectEqualStrings("/srv/repo.git", absolute.path);
}

test "an scp-like url with no user is refused rather than guessed at" {
    // Ssh falls back to the local account name. This library reads no
    // environment and no password database, so it has nothing to fall
    // back to, and guessing `git` would be right for a forge and wrong
    // everywhere else.
    try testing.expectError(error.ProtocolError, parseUrl("example.com:work/repo.git", null));
    try testing.expectError(error.ProtocolError, parseUrl("@example.com:work/repo.git", null));
    try testing.expectError(error.ProtocolError, parseUrl("git@:work/repo.git", null));
    // A host and a user but no path at all.
    try testing.expectError(error.ProtocolError, parseUrl("git@example.com:", null));
}

test "mapClientError keeps permanent faults apart from network faults" {
    const permanent = [_]struct { zurl_ssh.Client.Error, Error }{
        .{ error.HostKeyRsaModulusTooSmall, error.HostKeyRejected },
        .{ error.HostKeyRsaModulusTooLarge, error.HostKeyRejected },
        .{ error.PrivateKeyRsaSizeUnsupported, error.UnsupportedKeyType },
        .{ error.PrivateKeyPemEncrypted, error.UnsupportedKeyType },
        .{ error.PrivateKeyNotOpenSsh, error.UnsupportedKeyType },
        .{ error.KeyFileNotFound, error.AuthFailed },
        .{ error.PrivateKeyPassphraseRequired, error.AuthFailed },
        .{ error.NoCommonKexAlgorithm, error.UnsupportedProtocol },
        .{ error.StrictKexViolation, error.ProtocolError },
        .{ error.CertificateExpired, error.TlsVerificationFailed },
    };
    for (permanent) |row| {
        try testing.expectEqual(row[1], mapClientError(row[0]));
        try testing.expect(!transport_mod.isTransient(mapClientError(row[0])));
    }

    const network = [_]zurl_ssh.Client.Error{
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.CouldNotConnect,
        error.CouldNotResolveHost,
        error.EndOfStream,
        error.ReadFailed,
        error.WriteFailed,
        error.OperationTimedOut,
    };
    for (network) |err| {
        try testing.expectEqual(error.NetworkFailed, mapClientError(err));
    }
}

test "default_user fills a url that names no user" {
    const scp = try parseUrl("example.com:work/repo.git", "alice");
    try testing.expectEqualStrings("alice", scp.user);
    try testing.expectEqualStrings("example.com", scp.host);
    const ssh_url = try parseUrl("ssh://example.com:2222/repo.git", "alice");
    try testing.expectEqualStrings("alice", ssh_url.user);
    try testing.expectEqualStrings("example.com", ssh_url.host);
    try testing.expectEqual(@as(u16, 2222), ssh_url.port);

    try testing.expectError(error.ProtocolError, parseUrl("ssh://example.com/repo.git", null));
    try testing.expectError(error.ProtocolError, parseUrl("example.com:repo.git", null));
}

test "a written user wins over default_user, and an empty one is refused" {
    const written = try parseUrl("bob@example.com:repo.git", "alice");
    try testing.expectEqualStrings("bob", written.user);
    try testing.expectError(error.ProtocolError, parseUrl("@example.com:repo.git", "alice"));
    try testing.expectError(error.ProtocolError, parseUrl("ssh://@example.com/repo.git", "alice"));
    try testing.expectError(error.ProtocolError, parseUrl("example.com:repo.git", ""));
}

test "openFailureMessage says why a default key file was not used" {
    var buf: [512]u8 = undefined;
    const text = openFailureMessage(&buf, error.AuthenticationFailed, null, null, error.PrivateKeyPassphraseRequired).?;
    try testing.expectEqualStrings("the default key file was not used: it needs a passphrase", text);
    try testing.expect(std.mem.indexOf(u8, openFailureMessage(&buf, error.NoUsableAuthMethod, null, null, error.KeyFileUnreadable).?, "could not be read") != null);
    try testing.expect(std.mem.indexOf(u8, openFailureMessage(&buf, error.AuthenticationFailed, null, null, error.PrivateKeyPemEncrypted).?, "encrypted PEM") != null);
    try testing.expect(std.mem.indexOf(u8, openFailureMessage(&buf, error.AuthenticationFailed, null, null, error.PrivateKeyMalformed).?, "corrupt") != null);
    try testing.expect(openFailureMessage(&buf, error.AuthenticationFailed, null, null, null) == null);
}

test "key_home lets a default key file under .ssh be found, and a refusal says it was not used" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ssh");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".ssh/id_dsa", .data = zurl_ssh.privatekey.test_unsupported_key });
    var home_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_storage[0..try tmp.dir.realPath(testing.io, &home_storage)];

    var server: zurl_ssh.test_server = undefined;
    try server.start(.{ .auth = .{ .methods = "publickey" } });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{
        .verifier = acceptAllVerifier,
        .key_home = home,
        .diag = &diag,
    });
    try testing.expectError(error.AuthFailed, result);
    try testing.expect(diag != null);
    try testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "the default key file was not used") != null);
}

test "an agent that cannot be reached falls back to the default key file when key_home is set" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ssh");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".ssh/id_dsa", .data = zurl_ssh.privatekey.test_unsupported_key });
    var home_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_storage[0..try tmp.dir.realPath(testing.io, &home_storage)];

    var server: zurl_ssh.test_server = undefined;
    try server.start(.{ .auth = .{ .methods = "publickey" } });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .ssh_agent = .{ .socket_path = "/nonexistent/ziggit-test-agent.sock" } };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{
        .verifier = acceptAllVerifier,
        .key_home = home,
        .diag = &diag,
    });
    try testing.expectError(error.AuthFailed, result);
    try testing.expect(diag != null);
    try testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "the default key file was not used") != null);
}

test "openFailureMessage names the reason for each refusal" {
    var buf: [512]u8 = undefined;

    const refusal: zurl_ssh.algorithms.Refusal = .{ .algorithm = "ssh-rsa", .reason = "SHA-1 signatures are broken" };
    const text = openFailureMessage(&buf, error.NoCommonHostKeyAlgorithm, refusal, null, null).?;
    try testing.expectEqualStrings(
        "the server offers ssh-rsa and zurl refuses it, because SHA-1 signatures are broken",
        text,
    );
    try testing.expect(openFailureMessage(&buf, error.NoCommonHostKeyAlgorithm, null, null, null) == null);

    try testing.expect(std.mem.indexOf(u8, openFailureMessage(&buf, error.HostKeyUnknown, null, null, null).?, "not in known_hosts") != null);
    try testing.expect(std.mem.indexOf(u8, openFailureMessage(&buf, error.HostKeyChanged, null, null, null).?, "does not match") != null);
    try testing.expect(std.mem.indexOf(u8, openFailureMessage(&buf, error.HostKeyOtherTypeKnown, null, null, null).?, "ssh-keyscan") != null);
    try testing.expectEqualStrings(
        "the key file is encrypted PEM, which ziggit cannot read. Rewrite it with: ssh-keygen -p -f /k/id_rsa",
        openFailureMessage(&buf, error.PrivateKeyPemEncrypted, null, "/k/id_rsa", null).?,
    );
    try testing.expect(openFailureMessage(&buf, error.ConnectionRefused, null, null, null) == null);
}

test "a server that offers only SHA-1 ssh-rsa is refused with the reason recorded" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{ .host_key_names = "ssh-rsa", .rsa_host_key = true });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{ .verifier = acceptAllVerifier, .diag = &diag });
    try testing.expectError(error.UnsupportedKeyType, result);
    try testing.expect(diag != null);
    try testing.expect(std.mem.indexOf(u8, diag.?.detail.?, "the server offers ssh-rsa and zurl refuses it") != null);
}

test "a host key missing from known_hosts is recorded as unknown" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{});
    defer server.stop();

    var known: TestKeyFile = undefined;
    try known.init("known_hosts", "");
    defer known.deinit();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = testUrl(&url_buf, server.port(), "/tmp/test-repo.git");

    var diag: ?Diagnostic = null;
    defer if (diag) |*d| d.deinit(gpa);
    const result = Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get }, .{
        .verifier = acceptAllVerifier,
        .known_hosts_path = known.path(),
        .diag = &diag,
    });
    try testing.expectError(error.HostKeyRejected, result);
    try testing.expect(diag != null);
    try testing.expectEqualStrings("the host key is not in known_hosts", diag.?.detail.?);
}

const KnownHostsError = error{ OutOfMemory, KnownHostsUnreadable };

/// The text of the `known_hosts` file at `path`. A missing file gives an
/// empty text that the caller owns.
fn readKnownHosts(gpa: Allocator, io: std.Io, path: []const u8) KnownHostsError![]u8 {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return gpa.alloc(u8, 0),
        else => return error.KnownHostsUnreadable,
    };
    var path_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const opened = zurl_ssh.knownhosts.read(gpa, io, .{ .path = path }, &path_storage) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.KnownHostsUnreadable,
    };
    return opened.text;
}

const HostRecorder = struct {
    name: [64]u8 = undefined,
    len: usize = 0,

    fn decide(ctx: ?*anyopaque, host: []const u8, key_type: []const u8, key: []const u8) bool {
        _ = key_type;
        _ = key;
        const r: *HostRecorder = @ptrCast(@alignCast(ctx.?));
        r.len = @min(host.len, r.name.len);
        @memcpy(r.name[0..r.len], host[0..r.len]);
        return true;
    }
};

test "pinned addresses dial the list while the host key check keeps the url's name" {
    const gpa = testing.allocator;
    var server: zurl_ssh.test_server = undefined;
    try server.start(.{
        .auth = .{ .accept_none = true, .methods = "none" },
        .connection = .{ .service = .idle, .accept_request = "exec" },
    });
    defer server.stop();

    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ssh://alice@pinned.invalid:{d}/r", .{server.port()});
    const list = [_]std.Io.net.IpAddress{try .parse("127.0.0.1", 0)};
    var recorder: HostRecorder = .{};
    var s = try Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get, .addresses = &list }, .{
        .verifier = HostRecorder.decide,
        .verifier_ctx = &recorder,
    });
    defer s.deinit();

    try testing.expectEqualStrings("pinned.invalid", recorder.name[0..recorder.len]);
}

test "a pinned list that is empty or too long is refused" {
    const gpa = testing.allocator;
    const Cb = struct {
        fn get(ctx: ?*anyopaque, url_: []const u8, host: []const u8, allowed: transport_mod.AllowedTypes) ?Credential {
            _ = ctx;
            _ = url_;
            _ = host;
            _ = allowed;
            return .{ .none = {} };
        }
    };
    const url = "ssh://alice@pinned.invalid:22/r";
    const empty: []const std.Io.net.IpAddress = &.{};
    try testing.expectError(error.ProtocolError, Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get, .addresses = empty }, .{ .verifier = acceptAllVerifier }));

    const long: [transport_mod.max_pinned_addresses + 1]std.Io.net.IpAddress = @splat(try .parse("127.0.0.1", 9));
    try testing.expectError(error.ProtocolError, Ssh.open(gpa, testing.io, url, .{ .credentials = Cb.get, .addresses = &long }, .{ .verifier = acceptAllVerifier }));
}
