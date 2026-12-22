//! Virtual workspace placement across displays.

const std = @import("std");
const space_mod = @import("../space.zig");
const workspace_mod = @import("../workspace.zig");

pub const max_spaces_per_display = workspace_mod.max_workspaces;

pub const DisplayId = space_mod.DisplayId;
pub const WorkspaceId = space_mod.WorkspaceId;
pub const SpaceKey = space_mod.Key;
pub const SpaceRef = space_mod.Ref;

pub const DisplayWorkspace = struct {
    display_id: DisplayId,
    active_workspace_id: WorkspaceId,
};

pub const WorkspaceTopology = struct {
    displays: [workspace_mod.max_displays]DisplayWorkspace = undefined,
    display_count: u8 = 0,
    focused_display_id: ?DisplayId = null,

    /// Reserve surviving selections before giving any new display a workspace.
    /// Input order is stable, primary first; workspace numbers never follow it.
    pub fn configure(self: *WorkspaceTopology, catalog: *SpaceCatalog, ids: []const DisplayId, count: u8) void {
        std.debug.assert(ids.len > 0 and ids.len <= count and count <= max_spaces_per_display);
        var next: WorkspaceTopology = .{};
        var owners: [max_spaces_per_display]DisplayId = @splat(0);
        var selections: [workspace_mod.max_displays]WorkspaceId = @splat(0);
        for (ids, 0..) |id, i| {
            const active = self.activeWorkspace(id) orelse continue;
            if (active > count) continue;
            selections[i] = active;
            owners[active - 1] = id;
        }
        for (ids, 0..) |id, i| {
            if (selections[i] == 0) {
                // Prefer an unassigned number; otherwise lend the highest hidden one.
                var available: ?usize = null;
                for (owners[0..count], 0..) |owner, index| {
                    if (owner != 0) continue;
                    available = index;
                    const old = catalog.findLogicalWorkspace(@intCast(index + 1)) orelse break;
                    if (old.display_id == id or std.mem.findScalar(DisplayId, ids, old.display_id) == null) break;
                }
                selections[i] = @intCast(available.? + 1);
                owners[available.?] = id;
            }
            next.addDisplay(.{ .display_id = id, .active_workspace_id = selections[i] });
        }
        if (self.focused_display_id) |focused| {
            if (next.findDisplay(focused) != null) next.focused_display_id = focused;
        }
        var placements: SpaceCatalog = .{};
        for (owners[0..count], 0..) |owner, index| {
            const number: WorkspaceId = @intCast(index + 1);
            const old = catalog.findLogicalWorkspace(number);
            const display_id = if (owner != 0) owner else if (old != null and next.findDisplay(old.?.display_id) != null) old.?.display_id else ids[0];
            placements.add(.{ .key = .{ .id = number }, .workspace_id = number, .display_id = display_id });
        }
        self.* = next;
        catalog.* = placements;
    }

    pub fn addDisplay(self: *WorkspaceTopology, display: DisplayWorkspace) void {
        std.debug.assert(display.display_id != 0);
        std.debug.assert(display.active_workspace_id != 0);
        std.debug.assert(self.display_count < self.displays.len);
        std.debug.assert(self.findDisplay(display.display_id) == null);

        self.displays[self.display_count] = display;
        self.display_count += 1;
        if (self.focused_display_id == null) self.focused_display_id = display.display_id;
    }

    pub fn findDisplay(self: *const WorkspaceTopology, display_id: DisplayId) ?*const DisplayWorkspace {
        for (self.displays[0..self.display_count]) |*display| {
            if (display.display_id == display_id) return display;
        }
        return null;
    }

    pub fn activeWorkspace(self: *const WorkspaceTopology, display_id: DisplayId) ?WorkspaceId {
        const display = self.findDisplay(display_id) orelse return null;
        return display.active_workspace_id;
    }

    pub fn setActiveWorkspace(self: *WorkspaceTopology, display_id: DisplayId, workspace_id: WorkspaceId) bool {
        for (self.displays[0..self.display_count]) |*display| {
            if (display.display_id != display_id) continue;
            display.active_workspace_id = workspace_id;
            return true;
        }
        return false;
    }
};

pub const SpaceCatalog = struct {
    spaces: [max_spaces_per_display]SpaceRef = undefined,
    space_count: u8 = 0,

    pub fn add(self: *SpaceCatalog, space: SpaceRef) void {
        space.assertValid();
        std.debug.assert(self.space_count < self.spaces.len);
        std.debug.assert(self.find(space.key) == null);
        std.debug.assert(self.findLogicalWorkspace(space.workspace_id) == null);

        self.spaces[self.space_count] = space;
        self.space_count += 1;
    }

    pub fn find(self: *const SpaceCatalog, key: SpaceKey) ?SpaceRef {
        for (self.spaces[0..self.space_count]) |space| {
            if (space.key.eql(key)) return space;
        }
        return null;
    }

    pub fn findWorkspace(self: *const SpaceCatalog, display_id: DisplayId, workspace_id: WorkspaceId) ?SpaceRef {
        for (self.spaces[0..self.space_count]) |space| {
            if (space.display_id == display_id and space.workspace_id == workspace_id) return space;
        }
        return null;
    }

    pub fn findLogicalWorkspace(self: *const SpaceCatalog, workspace_id: WorkspaceId) ?SpaceRef {
        for (self.spaces[0..self.space_count]) |space| {
            if (space.workspace_id == workspace_id) return space;
        }
        return null;
    }
};
