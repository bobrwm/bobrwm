//! Stable Space identity and placement.

const std = @import("std");

pub const WorkspaceId = u8;
pub const DisplayId = u32;

pub const Key = struct {
    id: u64,

    pub fn eql(left: Key, right: Key) bool {
        return left.id == right.id;
    }
};

pub const Ref = struct {
    key: Key,
    workspace_id: WorkspaceId,
    display_id: DisplayId,

    pub fn assertValid(self: Ref) void {
        std.debug.assert(self.workspace_id != 0);
        std.debug.assert(self.display_id != 0);
        std.debug.assert(self.key.id == self.workspace_id);
    }
};

test "workspace keys compare by number" {
    const left: Key = .{ .id = 1 };
    const right: Key = .{ .id = 2 };

    try std.testing.expect(!left.eql(right));
}
