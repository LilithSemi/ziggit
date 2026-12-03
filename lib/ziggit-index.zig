//! Reads and writes `.git/index`, git's staged snapshot of the working tree.
//! Versions 2 and 3 only; the writer emits v2 and rejects extended flag bits.

const index_mod = @import("ziggit-index/Index.zig");
pub const Stage = index_mod.Stage;
pub const Entry = index_mod.Entry;
pub const Stat = index_mod.Stat;
pub const statFromFile = index_mod.statFromFile;
pub const Error = index_mod.Error;
pub const Index = index_mod.Index;
pub const write = index_mod.write;
pub const stageWorktree = index_mod.stageWorktree;
pub const StageOptions = index_mod.StageOptions;
pub const cleanForStaging = index_mod.cleanForStaging;
pub const Cleaned = index_mod.Cleaned;

test {
    _ = index_mod;
}
