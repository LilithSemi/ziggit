//! Git in Zig. This is the supported surface. A caller that imports a
//! ziggit-* module directly is reaching past what this package promises.

const std = @import("std");

pub const Format = @import("ziggit-oid").Format;
pub const Oid = @import("ziggit-oid").Oid;
pub const Hasher = @import("ziggit-oid").Hasher;
pub const Diagnostic = @import("ziggit-core").Diagnostic;
pub const ObjectKind = @import("ziggit-core").ObjectKind;
pub const FileMode = @import("ziggit-core").FileMode;
pub const Identity = @import("ziggit-core").Identity;
pub const Committer = @import("ziggit-core").Committer;
pub const offsetFromTzif = @import("ziggit-core").offsetFromTzif;
pub const Commit = @import("ziggit-object").Commit;
pub const Tree = @import("ziggit-object").Tree;
pub const Tag = @import("ziggit-object").Tag;
pub const Pack = @import("ziggit-pack").Pack;
pub const Index = @import("ziggit-pack").Index;
pub const Odb = @import("ziggit-odb").Odb;
pub const Store = @import("ziggit-refs").Store;
pub const Target = @import("ziggit-refs").Target;
pub const Reference = @import("ziggit-refs").Reference;
pub const Config = @import("ziggit-config").Config;
pub const Level = @import("ziggit-config").Level;
pub const Layout = @import("ziggit-repo").Layout;
pub const Repository = @import("ziggit-repo").Repository;
pub const discover = @import("ziggit-repo").discover;
pub const DiscoverOptions = @import("ziggit-repo").DiscoverOptions;

// `.git/index`, git's staged snapshot of the working tree. Named
// `WorktreeIndex` here, not `Index`: `ziggit-pack` already exports an
// `Index` (the `.idx` file's own type), and this package flattens every
// module's surface into one namespace, so the two cannot share a name.
pub const WorktreeIndex = @import("ziggit-index").Index;
pub const stageWorktree = @import("ziggit-index").stageWorktree;
pub const StageOptions = @import("ziggit-index").StageOptions;
pub const writeWorktreeIndex = @import("ziggit-index").write;
// `WorktreeIndex.find` returns `?IndexEntry`, and its `entries` field is
// `[]const IndexEntry`; renamed here for the same reason as
// `WorktreeIndex` itself, so the pairing reads as one thing rather than a
// bare `Entry`/`Stage` sitting unexplained next to `Tree`'s own nested
// (and differently shaped) `Entry`.
pub const IndexEntry = @import("ziggit-index").Entry;
pub const IndexStage = @import("ziggit-index").Stage;

pub const Transport = @import("ziggit-transport").Transport;
pub const Http = @import("ziggit-transport").Http;
pub const Ssh = @import("ziggit-transport").Ssh;
pub const SshPolicy = @import("ziggit-transport").SshPolicy;
// The git daemon protocol, `git://`. Anonymous and unencrypted: it takes
// no credential and checks no host key, so `Options.credentials` is never
// consulted for it.
pub const Git = @import("ziggit-transport").Git;
pub const Credential = @import("ziggit-transport").Credential;
pub const CredentialCallback = @import("ziggit-transport").CredentialCallback;
pub const AllowedTypes = @import("ziggit-transport").AllowedTypes;
pub const Progress = @import("ziggit-transport").Progress;
pub const isTransient = @import("ziggit-transport").isTransient;
// `Http.open` and `Ssh.open` both take one of these as their settings
// argument; a caller building anything but the all-defaults `.{}` needs
// to name it.
pub const TransportOptions = @import("ziggit-transport").Options;

pub const writeTreeFromIndex = @import("ziggit-odb").writeTreeFromIndex;

pub const checkoutTree = @import("ziggit-checkout").checkoutTree;
pub const Strategy = @import("ziggit-checkout").Strategy;

pub const resolve = @import("ziggit-revwalk").resolve;
pub const peel = @import("ziggit-revwalk").peel;
// Content filters. `Strategy.filters` stays `.none` by default, because a
// consumer hashes the committed bytes and a translated byte would change
// that hash.
pub const Filters = @import("ziggit-checkout").Filters;
// The attribute rules themselves, which `StageOptions.attributes` wants a
// pointer to. A consumer cannot build one without naming the type, so this
// has to arrive through `ziggit` like everything else.
pub const Attributes = @import("ziggit-attr").Attributes;
pub const PathAttrs = @import("ziggit-attr").PathAttrs;
pub const AttrCoreConfig = @import("ziggit-attr").CoreConfig;
pub const Autocrlf = @import("ziggit-attr").Autocrlf;
pub const Eol = @import("ziggit-attr").Eol;
pub const UnsupportedFilter = @import("ziggit-attr").Unsupported;
// Takes the repository's own object database; `ziggit-checkout` wraps it
// for `ziggit-attr`, which imports no database of its own.
pub const unsupportedFilters = @import("ziggit-checkout").unsupportedFilters;

pub const Walk = @import("ziggit-revwalk").Walk;
pub const countReachable = @import("ziggit-revwalk").countReachable;

pub const fetch = @import("ziggit-fetch").fetch;
pub const fetchLocal = @import("ziggit-fetch").fetchLocal;
pub const fetchRemote = @import("ziggit-fetch").fetchRemote;
pub const FetchOptions = @import("ziggit-fetch").FetchOptions;
pub const Refspec = @import("ziggit-fetch").Refspec;
pub const Result = @import("ziggit-fetch").Result;
pub const UpdatedRef = @import("ziggit-fetch").UpdatedRef;
pub const RefOutcome = @import("ziggit-fetch").RefOutcome;
// How a url names a repository: a path, or one of the three network
// transports. Exported so a consumer, and this project's own CLI, pick a
// transport by the same rule `fetch` uses rather than by a second copy of
// it that drifts out of date.
// Pushing. `Update.expected_old` is the whole of force-with-lease: the
// remote compares it before it moves a ref, and `push` compares it
// against the advertisement first so a lost race costs no upload.
pub const push = @import("ziggit-push").push;
pub const PushUpdate = @import("ziggit-push").Update;
pub const PushReport = @import("ziggit-push").Report;
pub const PushRefStatus = @import("ziggit-push").RefStatus;
pub const PushError = @import("ziggit-push").PushError;
pub const pushLocal = @import("ziggit-push").pushLocal;
pub const PushLocalOptions = @import("ziggit-push").LocalOptions;
pub const PushLocalError = @import("ziggit-push").LocalError;

pub const UrlKind = @import("ziggit-fetch").UrlKind;
pub const classifyUrl = @import("ziggit-fetch").classifyUrl;

// gitignore matching. A caller adds sources lowest precedence first: the
// global excludes file, then `.git/info/exclude`, then each `.gitignore`
// from the worktree root downwards. Nothing in the type can check that
// order, so it is the caller's to keep.
pub const IgnoreMatcher = @import("ziggit-ignore").Matcher;

// What differs between HEAD, the index and the working tree: git's two
// porcelain columns, plus the untracked set.
pub const status = @import("ziggit-status").status;
pub const StatusResult = @import("ziggit-status").Result;
pub const StatusChange = @import("ziggit-status").Change;
pub const StatusOptions = @import("ziggit-status").Options;
pub const StatusSubmoduleExcludes = @import("ziggit-status").SubmoduleExcludes;

// Structured changes between blobs, trees, or commits. A caller rendering a
// review can consume hunks directly or ask the result to write unified text.
pub const diffBlobs = @import("ziggit-diff").diffBlobs;
pub const diffTrees = @import("ziggit-diff").diffTrees;
pub const diffCommits = @import("ziggit-diff").diffCommits;
pub const Diff = @import("ziggit-diff").Diff;
pub const Patch = @import("ziggit-diff").Patch;
pub const Hunk = @import("ziggit-diff").Hunk;
pub const DiffLine = @import("ziggit-diff").Line;
pub const DiffOrigin = @import("ziggit-diff").Origin;
pub const DiffStatus = @import("ziggit-diff").Status;
pub const DiffOptions = @import("ziggit-diff").Options;

// Linked worktrees. Reading one already works through `Repository`; these
// create, remove, prune and list them.
pub const worktreeAdd = @import("ziggit-worktree").add;
pub const worktreeRemove = @import("ziggit-worktree").remove;
pub const WorktreeAddOptions = @import("ziggit-worktree").AddOptions;
pub const WorktreeRemoveOptions = @import("ziggit-worktree").RemoveOptions;
// How far `worktreeRemove` may go against a worktree that objects. Named
// here rather than left reachable only through `WorktreeRemoveOptions`,
// since a caller setting anything but the default has to name it.
pub const WorktreeForce = @import("ziggit-worktree").Force;
pub const worktreePrune = @import("ziggit-worktree").prune;
pub const worktreeList = @import("ziggit-worktree").list;
pub const worktreeFreeList = @import("ziggit-worktree").freeList;
pub const WorktreeEntry = @import("ziggit-worktree").Entry;

// Three-way merge. `mergeTrees` takes an object database, since a tree
// merge needs no commit graph; `mergeCommits` takes a repository, because
// finding the merge base does. `writeTree` turns a result into the tree
// `git merge-tree --write-tree` prints.
pub const mergeFile = @import("ziggit-merge").mergeFile;
pub const mergeTrees = @import("ziggit-merge").mergeTrees;
pub const mergeCommits = @import("ziggit-merge").mergeCommits;
pub const writeMergeTree = @import("ziggit-merge").writeTree;
pub const MergeInput = @import("ziggit-merge").Input;
pub const MergeFileOptions = @import("ziggit-merge").FileOptions;
pub const MergeFileResult = @import("ziggit-merge").FileResult;
pub const MergeOptions = @import("ziggit-merge").Options;
pub const MergeResult = @import("ziggit-merge").Result;
pub const MergeConflict = @import("ziggit-merge").Conflict;
pub const MergeConflictKind = @import("ziggit-merge").ConflictKind;

// The best common ancestors of two commits. An empty slice from
// `mergeBases` means unrelated histories, which `mergeCommits` turns into
// `error.UnrelatedHistories`.
pub const mergeBase = @import("ziggit-revwalk").mergeBase;
pub const mergeBases = @import("ziggit-revwalk").mergeBases;

// Reading a unified diff into the `Diff` that `diffTrees` returns.
pub const parsePatch = @import("ziggit-apply").parsePatch;
pub const ParsePatchError = @import("ziggit-apply").ParsePatchError;
pub const ApplyOptions = @import("ziggit-apply").ApplyOptions;
pub const ApplyError = @import("ziggit-apply").ApplyError;
pub const applyToIndex = @import("ziggit-apply").applyToIndex;
pub const applyToTree = @import("ziggit-apply").applyToTree;

pub const Submodule = @import("ziggit-submodule").Submodule;
pub const parseGitmodules = @import("ziggit-submodule").parseGitmodules;
pub const updateAll = @import("ziggit-submodule").updateAll;
pub const UpdateOptions = @import("ziggit-submodule").UpdateOptions;

test {
    _ = @import("ziggit-oid");
    _ = @import("ziggit-core");
    _ = @import("ziggit-object");
    _ = @import("ziggit-pack");
    _ = @import("ziggit-refs");
    _ = @import("ziggit-config");
    _ = @import("ziggit-odb");
    _ = @import("ziggit-repo");
    _ = @import("ziggit-index");
    _ = @import("ziggit-transport");
    _ = @import("ziggit-checkout");
    _ = @import("ziggit-revwalk");
    _ = @import("ziggit-fetch");
    _ = @import("ziggit-submodule");
    _ = @import("ziggit-diff");
    _ = @import("ziggit-merge");
    _ = @import("ziggit-apply");
    _ = @import("ziggit-push");
    _ = @import("ziggit-attr");
}

// A function is not a type: `discover` being exported gives a consumer no
// path to `DiscoverOptions` on its own. This compiles only when every one
// of these is genuinely reachable from `ziggit` itself, proving a
// consumer can write a signature over each without reaching past this
// package into a `ziggit-*` module directly.
const SurfaceCheck = struct {
    // Every function below must stay `pub`: `std.testing.refAllDecls` walks
    // `@typeInfo(SurfaceCheck).@"struct".decls`, and that list holds only a
    // container's public declarations. A non-pub function here would sit
    // outside that list, silently un-checked, exactly the failure mode this
    // struct exists to close off.
    pub fn takesDiscoverOptions(_: DiscoverOptions) void {}
    pub fn takesStore(_: *Store) void {}
    pub fn takesTarget(_: Target) void {}
    pub fn takesHasher(_: Hasher) void {}
    pub fn takesLevel(_: Level) void {}
    pub fn takesPack(_: *Pack) void {}
    pub fn takesIndex(_: *Index) void {}
    pub fn takesWorktreeIndex(_: *WorktreeIndex) void {}
    pub fn takesIndexEntry(_: IndexEntry) void {}
    pub fn takesIndexStage(_: IndexStage) void {}
    pub fn takesTransport(_: Transport) void {}
    pub fn takesHttp(_: *Http) void {}
    pub fn takesSsh(_: *Ssh) void {}
    pub fn takesCredential(_: Credential) void {}
    pub fn takesCredentialCallback(_: CredentialCallback) void {}
    pub fn takesAllowedTypes(_: AllowedTypes) void {}
    pub fn takesProgress(_: Progress) void {}
    pub fn takesTransportOptions(_: TransportOptions) void {}
    pub fn takesStrategy(_: Strategy) void {}
    pub fn takesWalk(_: *Walk) void {}
    pub fn takesFetchOptions(_: FetchOptions) void {}
    pub fn takesRefspec(_: Refspec) void {}
    pub fn takesResult(_: *Result) void {}
    pub fn takesUpdatedRef(_: *UpdatedRef) void {}
    pub fn takesRefOutcome(_: RefOutcome) void {}
    pub fn takesSubmodule(_: *Submodule) void {}
    pub fn takesUpdateOptions(_: UpdateOptions) void {}
    pub fn takesWorktreeForce(_: WorktreeForce) void {}
    pub fn takesWorktreeRemoveOptions(_: WorktreeRemoveOptions) void {}
    pub fn takesDiff(_: *Diff) void {}
    pub fn takesPatch(_: *Patch) void {}
    pub fn takesHunk(_: *Hunk) void {}
    pub fn takesDiffLine(_: DiffLine) void {}
    pub fn takesDiffOrigin(_: DiffOrigin) void {}
    pub fn takesDiffStatus(_: DiffStatus) void {}
    pub fn takesDiffOptions(_: DiffOptions) void {}
    pub fn takesMergeInput(_: MergeInput) void {}
    pub fn takesStageOptions(_: StageOptions) void {}
    pub fn takesFilters(_: Filters) void {}
    pub fn takesAttributes(_: *Attributes) void {}
    pub fn takesPathAttrs(_: PathAttrs) void {}
    pub fn takesAttrCoreConfig(_: AttrCoreConfig) void {}
    pub fn takesAutocrlf(_: Autocrlf) void {}
    pub fn takesEol(_: Eol) void {}
    pub fn takesUnsupportedFilter(_: UnsupportedFilter) void {}
    pub fn takesPushUpdate(_: PushUpdate) void {}
    pub fn takesPushReport(_: *PushReport) void {}
    pub fn takesPushRefStatus(_: PushRefStatus) void {}
    pub fn takesMergeFileOptions(_: MergeFileOptions) void {}
    pub fn takesMergeFileResult(_: *MergeFileResult) void {}
    pub fn takesMergeOptions(_: MergeOptions) void {}
    pub fn takesMergeResult(_: *MergeResult) void {}
    pub fn takesMergeConflict(_: MergeConflict) void {}
    pub fn takesMergeConflictKind(_: MergeConflictKind) void {}
};

test "the front package's re-exports are usable as types in a signature" {
    // `_ = SurfaceCheck;` alone would only reference the struct's type value,
    // never its member functions: Zig analyses a container's declarations
    // lazily, on first reference, so an unreachable function's signature --
    // and the re-export type it names -- is never even type-checked. That
    // let a re-export naming a member absent from its own module sit here
    // with every test passing (see `RefOutcome`, fixed in `ziggit-fetch.zig`
    // alongside this test). `refAllDecls` takes each function's address in
    // turn, which forces its signature, and so the re-export type it names,
    // to be resolved.
    std.testing.refAllDecls(SurfaceCheck);
}

test "every top-level re-export of the front package resolves" {
    // Broader than the check above: `SurfaceCheck` only wraps the
    // re-exports that need proving usable as a type in a signature (see its
    // own doc comment). A re-exported function, or a type nobody wrapped,
    // is a top-level declaration of this file either way, so referencing
    // every declaration of `@This()` forces each one to resolve, function
    // and type alike, with no per-export wrapper to remember to add.
    std.testing.refAllDecls(@This());
}
