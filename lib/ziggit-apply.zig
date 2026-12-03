//! Applying a unified diff. `parsePatch` reads the text `git diff` and
//! `Diff.writeUnified` write into the structured `Diff` of `ziggit-diff`.
//! `applyToIndex` and `applyToTree` apply that `Diff` the way
//! `git apply --cached` does.

const parse_mod = @import("ziggit-apply/parse.zig");
const apply_mod = @import("ziggit-apply/apply.zig");

pub const ParsePatchError = parse_mod.ParsePatchError;
pub const parsePatch = parse_mod.parsePatch;
pub const ApplyOptions = apply_mod.ApplyOptions;
pub const ApplyError = apply_mod.ApplyError;
pub const applyToIndex = apply_mod.applyToIndex;
pub const applyToTree = apply_mod.applyToTree;

test {
    _ = parse_mod;
    _ = apply_mod;
}
