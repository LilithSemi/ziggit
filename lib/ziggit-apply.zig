//! Applying a unified diff. `parsePatch` reads the text `git diff` and
//! `Diff.writeUnified` write into the structured `Diff` of `ziggit-diff`.

const parse_mod = @import("ziggit-apply/parse.zig");

pub const ParsePatchError = parse_mod.ParsePatchError;
pub const parsePatch = parse_mod.parsePatch;

test {
    _ = parse_mod;
}
