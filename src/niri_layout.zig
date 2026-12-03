//! Scrollable column layout engine (Niri-style) for BobrWM.
//!
//! Pure, deterministic, allocation-free fixed-capacity data structures matching
//! `tiling.zig`. Each Niri workspace owns an ordered strip of columns; each
//! column holds one or more vertically stacked windows.
//!
//! Viewport positioning uses an anchor-relative offset (`view_offset` = viewport
//! left edge minus active column's strip X) so inserting, removing, or resizing
//! earlier columns rebases in O(1) without jumping the camera.

const std = @import("std");
const space_mod = @import("space.zig");
const window_mod = @import("window.zig");

const WindowId = window_mod.WindowId;
const Frame = window_mod.Window.Frame;
const SpaceKey = space_mod.Key;

pub const max_spaces = 80;
pub const max_columns = 128;
pub const max_windows = 256;
pub const max_width_presets = 8;

pub const ColId = u16;
pub const WinSlot = u16;
const none_id: u16 = std.math.maxInt(u16);

pub const Direction = enum { left, right, up, down };
pub const HorizontalSide = enum { left, right };
pub const HideEdge = enum { left, right };

/// When to center the focused column inside the viewport.
pub const CenterFocusedColumn = enum(u8) {
    /// Scroll only as far as needed to keep the focused column fully in view.
    never = 0,
    /// Always center the focused column in the viewport.
    always = 1,
    /// Center the focused column only when it and the previous column do not
    /// fit side by side.
    on_overflow = 2,
};

pub const LayoutOptions = struct {
    default_column_width: f64 = 0.5,
    width_presets: [max_width_presets]f64 = .{ 1.0 / 3.0, 0.5, 2.0 / 3.0, 0, 0, 0, 0, 0 },
    width_preset_count: u8 = 3,
    center_focused_column: CenterFocusedColumn = .never,
    always_center_single_column: bool = false,
    single_window_full_width: bool = false,
    infinite_loop: bool = false,
    keep_strip_ends_on_screen: bool = true,
    edge_peek: f64 = 0.0,
    resize_step: f64 = 0.05,

    pub fn fromSlice(presets: []const f64) LayoutOptions {
        var opts: LayoutOptions = .{};
        if (presets.len == 0) return opts;
        const count = @min(presets.len, max_width_presets);
        opts.width_preset_count = @intCast(count);
        for (0..count) |i| {
            opts.width_presets[i] = clampProportion(presets[i]);
        }
        return opts;
    }

    pub fn presetsSlice(self: *const LayoutOptions) []const f64 {
        const count = @min(self.width_preset_count, max_width_presets);
        if (count == 0) return default_presets[0..];
        return self.width_presets[0..count];
    }
};

const default_presets = [_]f64{ 1.0 / 3.0, 0.5, 2.0 / 3.0 };

pub const min_column_proportion: f64 = 0.15;
pub const max_column_proportion: f64 = 1.0;
const min_column_px: f64 = 120.0;
/// 1px sliver keeps macOS WindowServer from clamping parked windows back into
/// the display's visible frame.
const park_reveal_px: f64 = 1.0;

pub const ProjectedEntry = struct {
    wid: WindowId,
    /// Target frame to apply: viewport frame when `visible`, overlap-aware
    /// parked frame when `!visible`.
    frame: Frame,
    /// Unclipped frame on the viewport coordinate plane (useful for animation
    /// continuity and visibility tests).
    strip_frame: Frame,
    visible: bool,
    hidden_edge: ?HideEdge = null,
};

const WindowNode = struct {
    window_id: WindowId = 0,
    column_id: ColId = 0,
    prev: WinSlot = none_id,
    next: WinSlot = none_id,
};

const Column = struct {
    prev: ColId = none_id,
    next: ColId = none_id,
    first_win: WinSlot = none_id,
    last_win: WinSlot = none_id,
    active_win: WinSlot = none_id,
    win_count: u16 = 0,
    width_proportion: f32 = 0.5,
    /// `0.0` means no saved proportion.
    saved_width_proportion: f32 = 0.0,
    is_maximized: bool = false,
};

const SpaceState = struct {
    first_col: ColId = none_id,
    last_col: ColId = none_id,
    active_col: ColId = none_id,
    col_count: u16 = 0,
    window_count: u16 = 0,
    /// Offset of the viewport's left edge relative to `active_col`'s strip X.
    /// `camera_x = active_col_strip_x + view_offset`.
    view_offset: f32 = 0.0,
    /// Proportion of the previous active column before the latest focus switch
    /// (`0.0` = none), used by `.on_overflow` centering.
    prev_active_col_width: f32 = 0.0,
};

const SpaceSlot = struct {
    space_key: SpaceKey,
    occupied: bool = false,
    state: SpaceState = .{},
};

pub const Error = error{
    SpaceCatalogFull,
    ColumnCatalogFull,
    WindowCatalogFull,
    WindowAlreadyManaged,
    WindowMissing,
};

pub const Store = struct {
    spaces: [max_spaces]SpaceSlot = undefined,
    space_count: u8 = 0,

    columns: [max_columns]Column = undefined,
    col_occupied: [max_columns]bool = @splat(false),
    col_count: u16 = 0,

    windows: [max_windows]WindowNode = undefined,
    win_occupied: [max_windows]bool = @splat(false),
    win_count: u16 = 0,

    pub fn clear(self: *Store) void {
        self.* = .{};
    }

    pub fn contains(self: *const Store, space_key: SpaceKey, wid: WindowId) bool {
        const state = self.spaceState(space_key) orelse return false;
        return self.findWindowInSpace(state, wid) != null;
    }

    pub fn windowCount(self: *const Store, space_key: SpaceKey) usize {
        const state = self.spaceState(space_key) orelse return 0;
        return state.window_count;
    }

    pub fn columnCount(self: *const Store, space_key: SpaceKey) usize {
        const state = self.spaceState(space_key) orelse return 0;
        return state.col_count;
    }

    pub fn firstWid(self: *const Store, space_key: SpaceKey) ?WindowId {
        const state = self.spaceState(space_key) orelse return null;
        if (state.first_col == none_id) return null;
        const first_win = self.columns[state.first_col].first_win;
        if (first_win == none_id) return null;
        return self.windows[first_win].window_id;
    }

    pub fn lastWid(self: *const Store, space_key: SpaceKey) ?WindowId {
        const state = self.spaceState(space_key) orelse return null;
        if (state.last_col == none_id) return null;
        const last_win = self.columns[state.last_col].last_win;
        if (last_win == none_id) return null;
        return self.windows[last_win].window_id;
    }

    pub fn activeWid(self: *const Store, space_key: SpaceKey) ?WindowId {
        const state = self.spaceState(space_key) orelse return null;
        if (state.active_col == none_id) return null;
        const col = self.columns[state.active_col];
        const win_slot = if (col.active_win != none_id) col.active_win else col.first_win;
        if (win_slot == none_id) return null;
        return self.windows[win_slot].window_id;
    }

    pub fn rekeySpace(self: *Store, source_key: SpaceKey, target_key: SpaceKey) void {
        for (self.spaces[0..self.space_count]) |*slot| {
            if (slot.space_key.eql(source_key)) slot.space_key = target_key;
        }
    }

    /// Insert `wid` as a new column immediately to the right of the active
    /// column (or `anchor_wid`'s column when provided and present), matching
    /// Niri's default insertion behavior without resizing existing columns.
    pub fn insertWindow(
        self: *Store,
        space_key: SpaceKey,
        wid: WindowId,
        anchor_wid: ?WindowId,
        default_width: f64,
    ) Error!void {
        std.debug.assert(wid != 0);
        if (self.contains(space_key, wid)) return;
        if (self.containsAny(wid)) return error.WindowAlreadyManaged;

        const slot = try self.ensureSpaceSlot(space_key);
        if (!slot.occupied) {
            slot.occupied = true;
            slot.state = .{};
        }
        const state = &slot.state;

        const col_id = try self.allocCol(.{
            .width_proportion = @floatCast(clampProportion(default_width)),
        });
        errdefer self.freeCol(col_id);

        const win_slot = try self.allocWin(.{
            .window_id = wid,
            .column_id = col_id,
        });

        self.columns[col_id].first_win = win_slot;
        self.columns[col_id].last_win = win_slot;
        self.columns[col_id].active_win = win_slot;
        self.columns[col_id].win_count = 1;

        const anchor_col: ColId = blk: {
            if (anchor_wid) |aw| {
                if (self.findWindowInSpace(state, aw)) |wslot| {
                    break :blk self.windows[wslot].column_id;
                }
            }
            break :blk state.active_col;
        };

        self.linkColumnAfter(state, col_id, anchor_col);
        state.active_col = col_id;
        state.window_count += 1;
    }

    pub fn removeWindow(self: *Store, space_key: SpaceKey, wid: WindowId) bool {
        const slot = self.spaceSlotMut(space_key) orelse return false;
        if (!slot.occupied) return false;
        const state = &slot.state;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const col_id = self.windows[win_slot].column_id;

        self.unlinkWindowFromColumn(col_id, win_slot);
        self.freeWin(win_slot);
        state.window_count -= 1;

        if (self.columns[col_id].win_count == 0) {
            const fallback = if (self.columns[col_id].next != none_id)
                self.columns[col_id].next
            else
                self.columns[col_id].prev;
            self.unlinkColumn(state, col_id);
            self.freeCol(col_id);
            if (state.active_col == col_id) {
                state.active_col = fallback;
            }
        }

        if (state.window_count == 0) {
            slot.occupied = false;
            slot.state = .{};
        }
        return true;
    }

    pub fn setActive(self: *Store, space_key: SpaceKey, wid: WindowId) bool {
        const state = self.spaceStateMut(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const col_id = self.windows[win_slot].column_id;

        if (state.active_col != none_id and state.active_col != col_id) {
            state.prev_active_col_width = self.columns[state.active_col].width_proportion;
        }
        state.active_col = col_id;
        self.columns[col_id].active_win = win_slot;
        return true;
    }

    pub fn replaceWindowId(self: *Store, space_key: SpaceKey, old_wid: WindowId, new_wid: WindowId) bool {
        if (old_wid == new_wid) return false;
        const state = self.spaceState(space_key) orelse return false;
        if (self.findWindowInSpace(state, new_wid) != null) return false;
        const win_slot = self.findWindowInSpace(state, old_wid) orelse return false;
        self.windows[win_slot].window_id = new_wid;
        return true;
    }

    pub fn swapWindowIds(self: *Store, space_key: SpaceKey, first_wid: WindowId, second_wid: WindowId) bool {
        if (first_wid == second_wid) return false;
        const state = self.spaceState(space_key) orelse return false;
        const a = self.findWindowInSpace(state, first_wid) orelse return false;
        const b = self.findWindowInSpace(state, second_wid) orelse return false;
        self.windows[a].window_id = second_wid;
        self.windows[b].window_id = first_wid;
        return true;
    }

    /// Return the neighboring window in `direction` from `from_wid` (or the
    /// active window if `from_wid` is null). Does not mutate state; callers
    /// call `setActive` once focus is accepted.
    pub fn neighborInDirection(
        self: *const Store,
        space_key: SpaceKey,
        from_wid: ?WindowId,
        direction: Direction,
        infinite_loop: bool,
    ) ?WindowId {
        const state = self.spaceState(space_key) orelse return null;
        const start_slot = if (from_wid) |w|
            self.findWindowInSpace(state, w) orelse return null
        else blk: {
            if (state.active_col == none_id) return null;
            const c = self.columns[state.active_col];
            const s = if (c.active_win != none_id) c.active_win else c.first_win;
            if (s == none_id) return null;
            break :blk s;
        };

        const col_id = self.windows[start_slot].column_id;
        const col = self.columns[col_id];
        return switch (direction) {
            .left => blk: {
                const target_col_id = if (col.prev != none_id)
                    col.prev
                else if (infinite_loop and state.col_count > 1)
                    state.last_col
                else
                    none_id;
                if (target_col_id == none_id or target_col_id == col_id) return null;
                const target_col = self.columns[target_col_id];
                const slot = if (target_col.active_win != none_id) target_col.active_win else target_col.first_win;
                if (slot == none_id) return null;
                break :blk self.windows[slot].window_id;
            },
            .right => blk: {
                const target_col_id = if (col.next != none_id)
                    col.next
                else if (infinite_loop and state.col_count > 1)
                    state.first_col
                else
                    none_id;
                if (target_col_id == none_id or target_col_id == col_id) return null;
                const target_col = self.columns[target_col_id];
                const slot = if (target_col.active_win != none_id) target_col.active_win else target_col.first_win;
                if (slot == none_id) return null;
                break :blk self.windows[slot].window_id;
            },
            .up => blk: {
                const prev_slot = self.windows[start_slot].prev;
                if (prev_slot == none_id) return null;
                break :blk self.windows[prev_slot].window_id;
            },
            .down => blk: {
                const next_slot = self.windows[start_slot].next;
                if (next_slot == none_id) return null;
                break :blk self.windows[next_slot].window_id;
            },
        };
    }

    /// Move the column holding `wid` left/right in the strip, or move `wid`
    /// up/down within its stacked column. Returns true if layout changed.
    pub fn moveInDirection(self: *Store, space_key: SpaceKey, wid: WindowId, direction: Direction) bool {
        const state = self.spaceStateMut(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const col_id = self.windows[win_slot].column_id;

        switch (direction) {
            .left => {
                const prev_col = self.columns[col_id].prev;
                if (prev_col == none_id) return false;
                self.swapAdjacentColumns(state, prev_col, col_id);
                return true;
            },
            .right => {
                const next_col = self.columns[col_id].next;
                if (next_col == none_id) return false;
                self.swapAdjacentColumns(state, col_id, next_col);
                return true;
            },
            .up => {
                const prev_win = self.windows[win_slot].prev;
                if (prev_win == none_id) return false;
                self.swapAdjacentWindows(col_id, prev_win, win_slot);
                return true;
            },
            .down => {
                const next_win = self.windows[win_slot].next;
                if (next_win == none_id) return false;
                self.swapAdjacentWindows(col_id, win_slot, next_win);
                return true;
            },
        }
    }

    /// Stack `wid` into the adjacent column on `side`. If `wid`'s old column
    /// becomes empty, it is removed.
    pub fn consumeWindow(self: *Store, space_key: SpaceKey, wid: WindowId, side: HorizontalSide) bool {
        const state = self.spaceStateMut(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const src_col_id = self.windows[win_slot].column_id;
        const dst_col_id = switch (side) {
            .left => self.columns[src_col_id].prev,
            .right => self.columns[src_col_id].next,
        };
        if (dst_col_id == none_id) return false;

        self.unlinkWindowFromColumn(src_col_id, win_slot);
        self.appendWindowToColumn(dst_col_id, win_slot);

        if (self.columns[src_col_id].win_count == 0) {
            self.unlinkColumn(state, src_col_id);
            self.freeCol(src_col_id);
        }

        state.active_col = dst_col_id;
        self.columns[dst_col_id].active_win = win_slot;
        return true;
    }

    /// Expel `wid` from a stacked column into a new column immediately to
    /// `side`. No-op if `wid` is already alone in its column.
    pub fn expelWindow(
        self: *Store,
        space_key: SpaceKey,
        wid: WindowId,
        side: HorizontalSide,
        default_width: f64,
    ) Error!bool {
        const state = self.spaceStateMut(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const src_col_id = self.windows[win_slot].column_id;
        if (self.columns[src_col_id].win_count <= 1) return false;

        const new_col_id = try self.allocCol(.{
            .width_proportion = @floatCast(clampProportion(default_width)),
        });

        self.unlinkWindowFromColumn(src_col_id, win_slot);
        self.appendWindowToColumn(new_col_id, win_slot);

        switch (side) {
            .left => self.linkColumnBefore(state, new_col_id, src_col_id),
            .right => self.linkColumnAfter(state, new_col_id, src_col_id),
        }

        state.active_col = new_col_id;
        self.columns[new_col_id].active_win = win_slot;
        return true;
    }

    /// Upstream Niri's single-key toggle: if `wid` is alone in its column,
    /// stack it into the neighbor column on `side`; if its column already has
    /// multiple stacked windows, expel `wid` into a new column on `side`.
    pub fn consumeOrExpelWindow(
        self: *Store,
        space_key: SpaceKey,
        wid: WindowId,
        side: HorizontalSide,
        default_width: f64,
    ) Error!bool {
        const state = self.spaceState(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const col_id = self.windows[win_slot].column_id;
        if (self.columns[col_id].win_count > 1) {
            return self.expelWindow(space_key, wid, side, default_width);
        }
        return self.consumeWindow(space_key, wid, side);
    }

    /// Cycle the width of the column holding `wid` through `presets`.
    pub fn cycleColumnWidth(
        self: *Store,
        space_key: SpaceKey,
        wid: WindowId,
        presets: []const f64,
        forward: bool,
    ) bool {
        if (presets.len == 0) return false;
        const state = self.spaceStateMut(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const col = &self.columns[self.windows[win_slot].column_id];

        const current: f64 = if (col.is_maximized) 1.0 else @floatCast(col.width_proportion);
        col.is_maximized = false;
        col.saved_width_proportion = 0.0;

        const tol: f64 = 0.015;
        if (forward) {
            for (presets) |preset| {
                if (preset > current + tol) {
                    col.width_proportion = @floatCast(clampProportion(preset));
                    return true;
                }
            }
            col.width_proportion = @floatCast(clampProportion(presets[0]));
            return true;
        } else {
            var i: usize = presets.len;
            while (i > 0) {
                i -= 1;
                if (presets[i] < current - tol) {
                    col.width_proportion = @floatCast(clampProportion(presets[i]));
                    return true;
                }
            }
            col.width_proportion = @floatCast(clampProportion(presets[presets.len - 1]));
            return true;
        }
    }

    /// Toggle full-viewport width for the column holding `wid`, restoring its
    /// previous width proportion when toggled off.
    pub fn toggleMaximizeColumn(self: *Store, space_key: SpaceKey, wid: WindowId) bool {
        const state = self.spaceStateMut(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const col = &self.columns[self.windows[win_slot].column_id];

        if (col.is_maximized) {
            col.is_maximized = false;
            if (col.saved_width_proportion > 0.0) {
                col.width_proportion = @floatCast(clampProportion(col.saved_width_proportion));
                col.saved_width_proportion = 0.0;
            }
        } else {
            col.saved_width_proportion = col.width_proportion;
            col.is_maximized = true;
        }
        return true;
    }

    /// Continuously adjust the column width proportion by `delta`.
    pub fn resizeColumn(self: *Store, space_key: SpaceKey, wid: WindowId, delta: f64) bool {
        const state = self.spaceStateMut(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const col = &self.columns[self.windows[win_slot].column_id];

        const base: f64 = if (col.is_maximized) 1.0 else @floatCast(col.width_proportion);
        const next = clampProportion(base + delta);
        if (@abs(next - base) < 1e-6 and !col.is_maximized) return false;
        col.is_maximized = false;
        col.saved_width_proportion = 0.0;
        col.width_proportion = @floatCast(next);
        return true;
    }

    /// Expand the active column to fill any unused horizontal space left in
    /// the viewport after accounting for currently visible neighbor columns.
    pub fn expandColumnToAvailable(
        self: *Store,
        space_key: SpaceKey,
        wid: WindowId,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) bool {
        if (viewport_width <= 0) return false;
        const state = self.spaceStateMut(space_key) orelse return false;
        const win_slot = self.findWindowInSpace(state, wid) orelse return false;
        const target_col_id = self.windows[win_slot].column_id;
        if (state.col_count <= 1) {
            const col = &self.columns[target_col_id];
            col.is_maximized = false;
            col.width_proportion = 1.0;
            return true;
        }

        const camera_x = self.currentCameraX(state, viewport_width, inner_gap, opts);
        const vp_right = camera_x + viewport_width;
        var used_other: f64 = 0.0;
        var visible_others: usize = 0;

        var cursor_x: f64 = 0.0;
        var cid = state.first_col;
        while (cid != none_id) {
            const w = self.resolvedColumnWidth(state, cid, viewport_width, inner_gap, opts);
            if (cid != target_col_id) {
                const col_right = cursor_x + w;
                if (cursor_x >= camera_x - 1.0 and col_right <= vp_right + 1.0) {
                    used_other += w;
                    visible_others += 1;
                }
            }
            cursor_x += w + inner_gap;
            cid = self.columns[cid].next;
        }

        const gaps_total = inner_gap * @as(f64, @floatFromInt(visible_others));
        const available_px = @max(min_column_px, viewport_width - used_other - gaps_total);
        const prop = clampProportion((available_px + inner_gap) / (viewport_width + inner_gap));
        const col = &self.columns[target_col_id];
        col.is_maximized = false;
        col.saved_width_proportion = 0.0;
        col.width_proportion = @floatCast(prop);
        return true;
    }

    /// Center the active column in the viewport immediately.
    pub fn centerActiveColumn(
        self: *Store,
        space_key: SpaceKey,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) bool {
        if (viewport_width <= 0) return false;
        const state = self.spaceStateMut(space_key) orelse return false;
        if (state.active_col == none_id) return false;
        const active_w = self.resolvedColumnWidth(state, state.active_col, viewport_width, inner_gap, opts);
        state.view_offset = @floatCast(-(viewport_width - active_w) / 2.0);
        return true;
    }

    /// Compute the settled target `camera_x` for `space_key`, updating
    /// `state.view_offset` to the settled anchor-relative offset.
    pub fn settleCamera(
        self: *Store,
        space_key: SpaceKey,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) ?f64 {
        const state = self.spaceStateMut(space_key) orelse return null;
        if (state.col_count == 0 or state.active_col == none_id or viewport_width <= 0) return null;
        const target_camera_x = self.computeTargetCameraX(state, viewport_width, inner_gap, opts);
        const active_x = self.columnStripX(state, state.active_col, viewport_width, inner_gap, opts);
        state.view_offset = @floatCast(target_camera_x - active_x);
        return target_camera_x;
    }

    /// Compute target `camera_x` without mutating `state`.
    pub fn targetCameraX(
        self: *const Store,
        space_key: SpaceKey,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) ?f64 {
        const state = self.spaceState(space_key) orelse return null;
        if (state.col_count == 0 or viewport_width <= 0) return null;
        return self.computeTargetCameraX(state, viewport_width, inner_gap, opts);
    }

    /// Return the active window of the column whose center is closest to the
    /// viewport center at `projected_camera_x`. Used to snap trackpad flicks.
    pub fn closestColumnWindowForCameraX(
        self: *const Store,
        space_key: SpaceKey,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
        projected_camera_x: f64,
    ) ?WindowId {
        const state = self.spaceState(space_key) orelse return null;
        if (state.col_count == 0 or viewport_width <= 0) return null;

        const target_center = projected_camera_x + viewport_width / 2.0;
        var best_col: ColId = none_id;
        var best_dist: f64 = std.math.inf(f64);

        var strip_x: f64 = 0.0;
        var cid = state.first_col;
        while (cid != none_id) {
            const w = self.resolvedColumnWidth(state, cid, viewport_width, inner_gap, opts);
            const col_center = strip_x + w / 2.0;
            const dist = @abs(col_center - target_center);
            if (dist < best_dist) {
                best_dist = dist;
                best_col = cid;
            }
            strip_x += w + inner_gap;
            cid = self.columns[cid].next;
        }
        if (best_col == none_id) return null;
        const col = self.columns[best_col];
        const wslot = if (col.active_win != none_id) col.active_win else col.first_win;
        if (wslot == none_id) return null;
        return self.windows[wslot].window_id;
    }

    /// Project all windows in `space_key` at the settled target camera position.
    /// Zero heap allocations; caller ensures `output` has capacity >= `windowCount`.
    pub fn computeLayout(
        self: *const Store,
        space_key: SpaceKey,
        viewport: Frame,
        inner_gap: f64,
        opts: LayoutOptions,
        other_displays: []const Frame,
        output: *std.ArrayList(ProjectedEntry),
    ) void {
        const state = self.spaceState(space_key) orelse return;
        if (state.col_count == 0 or viewport.width <= 0 or viewport.height <= 0) return;
        const camera_x = self.computeTargetCameraX(state, viewport.width, inner_gap, opts);
        self.projectSpaceAtCameraX(state, viewport, inner_gap, opts, camera_x, other_displays, output);
    }

    /// Project all windows in `space_key` at an arbitrary live `camera_x`
    /// (used on every 120Hz spring/gesture tick for atomic SkyLight moves).
    pub fn projectAtCameraX(
        self: *const Store,
        space_key: SpaceKey,
        viewport: Frame,
        inner_gap: f64,
        opts: LayoutOptions,
        camera_x: f64,
        other_displays: []const Frame,
        output: *std.ArrayList(ProjectedEntry),
    ) void {
        const state = self.spaceState(space_key) orelse return;
        if (state.col_count == 0 or viewport.width <= 0 or viewport.height <= 0) return;
        self.projectSpaceAtCameraX(state, viewport, inner_gap, opts, camera_x, other_displays, output);
    }

    fn projectSpaceAtCameraX(
        self: *const Store,
        state: *const SpaceState,
        viewport: Frame,
        inner_gap: f64,
        opts: LayoutOptions,
        camera_x: f64,
        other_displays: []const Frame,
        output: *std.ArrayList(ProjectedEntry),
    ) void {
        std.debug.assert(output.capacity - output.items.len >= state.window_count);

        var strip_x: f64 = 0.0;
        var cid = state.first_col;
        while (cid != none_id) {
            const col = self.columns[cid];
            const col_w = self.resolvedColumnWidth(state, cid, viewport.width, inner_gap, opts);
            const screen_x = viewport.x + strip_x - camera_x;
            const col_rect: Frame = .{
                .x = screen_x,
                .y = viewport.y,
                .width = col_w,
                .height = viewport.height,
            };

            const vis = classifyColumnVisibility(col_rect, viewport, other_displays);
            const applied_col_rect = if (vis.visible)
                col_rect
            else
                resolveParkedFrame(col_rect, viewport, vis.hidden_edge.?, other_displays);

            self.appendColumnEntries(col, applied_col_rect, col_rect, inner_gap, vis.visible, vis.hidden_edge, output);

            strip_x += col_w + inner_gap;
            cid = col.next;
        }
    }

    fn appendColumnEntries(
        self: *const Store,
        col: Column,
        applied_col_rect: Frame,
        strip_col_rect: Frame,
        inner_gap: f64,
        visible: bool,
        hidden_edge: ?HideEdge,
        output: *std.ArrayList(ProjectedEntry),
    ) void {
        if (col.win_count == 0) return;
        const count_f: f64 = @floatFromInt(col.win_count);
        const gap_total = inner_gap * @as(f64, @floatFromInt(col.win_count - 1));
        const row_height = @max(1.0, (applied_col_rect.height - gap_total) / count_f);

        var row_idx: usize = 0;
        var wslot = col.first_win;
        while (wslot != none_id) {
            const node = self.windows[wslot];
            const y_offset = @as(f64, @floatFromInt(row_idx)) * (row_height + inner_gap);
            output.appendAssumeCapacity(.{
                .wid = node.window_id,
                .frame = .{
                    .x = applied_col_rect.x,
                    .y = applied_col_rect.y + y_offset,
                    .width = applied_col_rect.width,
                    .height = row_height,
                },
                .strip_frame = .{
                    .x = strip_col_rect.x,
                    .y = strip_col_rect.y + y_offset,
                    .width = strip_col_rect.width,
                    .height = row_height,
                },
                .visible = visible,
                .hidden_edge = hidden_edge,
            });
            row_idx += 1;
            wslot = node.next;
        }
    }

    fn resolvedColumnWidth(
        self: *const Store,
        state: *const SpaceState,
        col_id: ColId,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) f64 {
        const col = self.columns[col_id];
        if (col.is_maximized) return viewport_width;
        if (state.col_count == 1 and opts.single_window_full_width) return viewport_width;
        // Exact N-column proportion formula: N columns of proportion 1/N plus
        // (N-1) inner gaps equals `viewport_width` to the pixel.
        const raw = (viewport_width + inner_gap) * @as(f64, @floatCast(col.width_proportion)) - inner_gap;
        const floor_w = @min(min_column_px, viewport_width);
        return std.math.clamp(raw, floor_w, viewport_width);
    }

    fn columnStripX(
        self: *const Store,
        state: *const SpaceState,
        target_col: ColId,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) f64 {
        var x: f64 = 0.0;
        var cid = state.first_col;
        while (cid != none_id) {
            if (cid == target_col) return x;
            x += self.resolvedColumnWidth(state, cid, viewport_width, inner_gap, opts) + inner_gap;
            cid = self.columns[cid].next;
        }
        return x;
    }

    fn totalStripWidth(
        self: *const Store,
        state: *const SpaceState,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) f64 {
        if (state.col_count == 0) return 0.0;
        var total: f64 = 0.0;
        var cid = state.first_col;
        while (cid != none_id) {
            total += self.resolvedColumnWidth(state, cid, viewport_width, inner_gap, opts);
            if (self.columns[cid].next != none_id) total += inner_gap;
            cid = self.columns[cid].next;
        }
        return total;
    }

    fn currentCameraX(
        self: *const Store,
        state: *const SpaceState,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) f64 {
        if (state.active_col == none_id) return 0.0;
        return self.columnStripX(state, state.active_col, viewport_width, inner_gap, opts) + @as(f64, @floatCast(state.view_offset));
    }

    fn computeTargetCameraX(
        self: *const Store,
        state: *const SpaceState,
        viewport_width: f64,
        inner_gap: f64,
        opts: LayoutOptions,
    ) f64 {
        if (state.active_col == none_id) return 0.0;
        const active_col_id = state.active_col;
        const active_x = self.columnStripX(state, active_col_id, viewport_width, inner_gap, opts);
        const active_w = self.resolvedColumnWidth(state, active_col_id, viewport_width, inner_gap, opts);
        const total_w = self.totalStripWidth(state, viewport_width, inner_gap, opts);

        const centered_x = active_x - (viewport_width - active_w) / 2.0;

        if (state.col_count == 1) {
            if (opts.always_center_single_column or opts.center_focused_column == .always) {
                return centered_x;
            }
            return 0.0;
        }

        const should_center = switch (opts.center_focused_column) {
            .always => true,
            .never => false,
            .on_overflow => blk: {
                if (state.prev_active_col_width <= 0.0) break :blk false;
                const prev_w = std.math.clamp(
                    (viewport_width + inner_gap) * @as(f64, @floatCast(state.prev_active_col_width)) - inner_gap,
                    @min(min_column_px, viewport_width),
                    viewport_width,
                );
                break :blk (prev_w + active_w + inner_gap) > viewport_width + 0.5;
            },
        };

        var target_x = if (should_center) centered_x else blk: {
            var cam = active_x + @as(f64, @floatCast(state.view_offset));
            const peek = std.math.clamp(opts.edge_peek, 0.0, 0.1) * viewport_width;
            const has_left = self.columns[active_col_id].prev != none_id;
            const has_right = self.columns[active_col_id].next != none_id;
            const left_margin = if (has_left) peek else 0.0;
            const right_margin = if (has_right) peek else 0.0;

            if (active_x < cam + left_margin) {
                cam = active_x - left_margin;
            } else if (active_x + active_w > cam + viewport_width - right_margin) {
                cam = active_x + active_w - viewport_width + right_margin;
            }
            break :blk cam;
        };

        if (opts.keep_strip_ends_on_screen and opts.center_focused_column != .always) {
            const max_cam = @max(0.0, total_w - viewport_width);
            target_x = std.math.clamp(target_x, 0.0, max_cam);
        }

        return target_x;
    }

    // --- Internal pool & list helpers ---

    fn spaceState(self: *const Store, space_key: SpaceKey) ?*const SpaceState {
        for (self.spaces[0..self.space_count]) |*slot| {
            if (slot.occupied and slot.space_key.eql(space_key)) return &slot.state;
        }
        return null;
    }

    fn spaceStateMut(self: *Store, space_key: SpaceKey) ?*SpaceState {
        for (self.spaces[0..self.space_count]) |*slot| {
            if (slot.occupied and slot.space_key.eql(space_key)) return &slot.state;
        }
        return null;
    }

    fn spaceSlotMut(self: *Store, space_key: SpaceKey) ?*SpaceSlot {
        for (self.spaces[0..self.space_count]) |*slot| {
            if (slot.space_key.eql(space_key)) return slot;
        }
        return null;
    }

    fn ensureSpaceSlot(self: *Store, space_key: SpaceKey) Error!*SpaceSlot {
        if (self.spaceSlotMut(space_key)) |slot| return slot;
        for (self.spaces[0..self.space_count]) |*slot| {
            if (!slot.occupied) {
                slot.space_key = space_key;
                return slot;
            }
        }
        if (self.space_count >= max_spaces) return error.SpaceCatalogFull;
        const slot = &self.spaces[self.space_count];
        self.space_count += 1;
        slot.* = .{ .space_key = space_key };
        return slot;
    }

    fn allocCol(self: *Store, value: Column) Error!ColId {
        if (self.col_count >= max_columns) return error.ColumnCatalogFull;
        for (self.col_occupied, 0..) |used, i| {
            if (used) continue;
            self.col_occupied[i] = true;
            self.columns[i] = value;
            self.col_count += 1;
            return @intCast(i);
        }
        return error.ColumnCatalogFull;
    }

    fn freeCol(self: *Store, col_id: ColId) void {
        std.debug.assert(self.col_occupied[col_id]);
        self.col_occupied[col_id] = false;
        self.columns[col_id] = .{};
        self.col_count -= 1;
    }

    fn allocWin(self: *Store, value: WindowNode) Error!WinSlot {
        if (self.win_count >= max_windows) return error.WindowCatalogFull;
        for (self.win_occupied, 0..) |used, i| {
            if (used) continue;
            self.win_occupied[i] = true;
            self.windows[i] = value;
            self.win_count += 1;
            return @intCast(i);
        }
        return error.WindowCatalogFull;
    }

    fn freeWin(self: *Store, slot: WinSlot) void {
        std.debug.assert(self.win_occupied[slot]);
        self.win_occupied[slot] = false;
        self.windows[slot] = .{};
        self.win_count -= 1;
    }

    fn findWindowInSpace(self: *const Store, state: *const SpaceState, wid: WindowId) ?WinSlot {
        var cid = state.first_col;
        while (cid != none_id) {
            var wslot = self.columns[cid].first_win;
            while (wslot != none_id) {
                if (self.windows[wslot].window_id == wid) return wslot;
                wslot = self.windows[wslot].next;
            }
            cid = self.columns[cid].next;
        }
        return null;
    }

    fn containsAny(self: *const Store, wid: WindowId) bool {
        for (self.spaces[0..self.space_count]) |*slot| {
            if (!slot.occupied) continue;
            if (self.findWindowInSpace(&slot.state, wid) != null) return true;
        }
        return false;
    }

    fn linkColumnAfter(self: *Store, state: *SpaceState, col_id: ColId, anchor: ColId) void {
        if (anchor != none_id) {
            const next = self.columns[anchor].next;
            self.columns[col_id].prev = anchor;
            self.columns[col_id].next = next;
            self.columns[anchor].next = col_id;
            if (next != none_id) self.columns[next].prev = col_id else state.last_col = col_id;
        } else {
            self.columns[col_id].prev = none_id;
            self.columns[col_id].next = state.first_col;
            if (state.first_col != none_id) self.columns[state.first_col].prev = col_id else state.last_col = col_id;
            state.first_col = col_id;
        }
        state.col_count += 1;
    }

    fn linkColumnBefore(self: *Store, state: *SpaceState, col_id: ColId, anchor: ColId) void {
        const prev = self.columns[anchor].prev;
        self.columns[col_id].prev = prev;
        self.columns[col_id].next = anchor;
        self.columns[anchor].prev = col_id;
        if (prev != none_id) self.columns[prev].next = col_id else state.first_col = col_id;
        state.col_count += 1;
    }

    fn unlinkColumn(self: *Store, state: *SpaceState, col_id: ColId) void {
        const prev = self.columns[col_id].prev;
        const next = self.columns[col_id].next;
        if (prev != none_id) self.columns[prev].next = next else state.first_col = next;
        if (next != none_id) self.columns[next].prev = prev else state.last_col = prev;
        self.columns[col_id].prev = none_id;
        self.columns[col_id].next = none_id;
        state.col_count -= 1;
    }

    fn appendWindowToColumn(self: *Store, col_id: ColId, win_slot: WinSlot) void {
        const col = &self.columns[col_id];
        self.windows[win_slot].column_id = col_id;
        self.windows[win_slot].prev = col.last_win;
        self.windows[win_slot].next = none_id;
        if (col.last_win != none_id) self.windows[col.last_win].next = win_slot else col.first_win = win_slot;
        col.last_win = win_slot;
        if (col.active_win == none_id) col.active_win = win_slot;
        col.win_count += 1;
    }

    fn unlinkWindowFromColumn(self: *Store, col_id: ColId, win_slot: WinSlot) void {
        const col = &self.columns[col_id];
        const prev = self.windows[win_slot].prev;
        const next = self.windows[win_slot].next;
        if (prev != none_id) self.windows[prev].next = next else col.first_win = next;
        if (next != none_id) self.windows[next].prev = prev else col.last_win = prev;
        if (col.active_win == win_slot) col.active_win = if (next != none_id) next else prev;
        self.windows[win_slot].prev = none_id;
        self.windows[win_slot].next = none_id;
        col.win_count -= 1;
    }

    fn swapAdjacentColumns(self: *Store, state: *SpaceState, left: ColId, right: ColId) void {
        std.debug.assert(self.columns[left].next == right);
        std.debug.assert(self.columns[right].prev == left);

        const before = self.columns[left].prev;
        const after = self.columns[right].next;

        if (before != none_id) self.columns[before].next = right else state.first_col = right;
        if (after != none_id) self.columns[after].prev = left else state.last_col = left;

        self.columns[right].prev = before;
        self.columns[right].next = left;
        self.columns[left].prev = right;
        self.columns[left].next = after;
    }

    fn swapAdjacentWindows(self: *Store, col_id: ColId, top: WinSlot, bottom: WinSlot) void {
        std.debug.assert(self.windows[top].next == bottom);
        std.debug.assert(self.windows[bottom].prev == top);

        const col = &self.columns[col_id];
        const before = self.windows[top].prev;
        const after = self.windows[bottom].next;

        if (before != none_id) self.windows[before].next = bottom else col.first_win = bottom;
        if (after != none_id) self.windows[after].prev = top else col.last_win = top;

        self.windows[bottom].prev = before;
        self.windows[bottom].next = top;
        self.windows[top].prev = bottom;
        self.windows[top].next = after;
    }
};

const ColumnVisibility = struct {
    visible: bool,
    hidden_edge: ?HideEdge = null,
};

/// Decide whether a column at `col_rect` can be shown in `viewport` without
/// bleeding onto any neighboring display.
fn classifyColumnVisibility(col_rect: Frame, viewport: Frame, other_displays: []const Frame) ColumnVisibility {
    const tol: f64 = 1.0;
    const col_left = col_rect.x;
    const col_right = col_rect.x + col_rect.width;
    const vp_left = viewport.x;
    const vp_right = viewport.x + viewport.width;

    // Completely outside viewport on the left or right.
    if (col_right <= vp_left + tol) return .{ .visible = false, .hidden_edge = .left };
    if (col_left >= vp_right - tol) return .{ .visible = false, .hidden_edge = .right };

    // Partially off-screen: if the overflowing portion would bleed onto an
    // adjacent display, hide the column instead of letting it cross monitors.
    if (col_left < vp_left - tol or col_right > vp_right + tol) {
        if (totalOverlapArea(col_rect, other_displays) > 1.0) {
            const edge: HideEdge = if (col_left < vp_left - tol) .left else .right;
            return .{ .visible = false, .hidden_edge = edge };
        }
    }

    return .{ .visible = true };
}

/// Choose a parked frame with a 1px sliver on the display edge that avoids
/// overlapping any neighboring display.
fn resolveParkedFrame(
    col_rect: Frame,
    viewport: Frame,
    preferred_edge: HideEdge,
    other_displays: []const Frame,
) Frame {
    const left_park: Frame = .{
        .x = viewport.x - col_rect.width + park_reveal_px,
        .y = col_rect.y,
        .width = col_rect.width,
        .height = col_rect.height,
    };
    const right_park: Frame = .{
        .x = viewport.x + viewport.width - park_reveal_px,
        .y = col_rect.y,
        .width = col_rect.width,
        .height = col_rect.height,
    };

    const primary = if (preferred_edge == .left) left_park else right_park;
    if (other_displays.len == 0) return primary;

    const primary_overlap = totalOverlapArea(primary, other_displays);
    if (primary_overlap <= 0.5) return primary;

    const secondary = if (preferred_edge == .left) right_park else left_park;
    const secondary_overlap = totalOverlapArea(secondary, other_displays);
    if (secondary_overlap <= 0.5) return secondary;

    // Both edges border another display (e.g., center monitor in a 3-display
    // horizontal setup): park at the bottom corner below the viewport.
    const bottom_park: Frame = .{
        .x = viewport.x + (viewport.width - col_rect.width) / 2.0,
        .y = viewport.y + viewport.height - park_reveal_px,
        .width = col_rect.width,
        .height = col_rect.height,
    };
    const bottom_overlap = totalOverlapArea(bottom_park, other_displays);
    if (bottom_overlap < @min(primary_overlap, secondary_overlap)) return bottom_park;

    return if (secondary_overlap < primary_overlap) secondary else primary;
}

fn totalOverlapArea(rect: Frame, others: []const Frame) f64 {
    var area: f64 = 0.0;
    for (others) |other| {
        const ix1 = @max(rect.x, other.x);
        const iy1 = @max(rect.y, other.y);
        const ix2 = @min(rect.x + rect.width, other.x + other.width);
        const iy2 = @min(rect.y + rect.height, other.y + other.height);
        if (ix2 > ix1 and iy2 > iy1) {
            area += (ix2 - ix1) * (iy2 - iy1);
        }
    }
    return area;
}

pub fn clampProportion(value: f64) f64 {
    if (!std.math.isFinite(value)) return 0.5;
    return std.math.clamp(value, min_column_proportion, max_column_proportion);
}

// ============================================================================
// Tests
// ============================================================================

const t = std.testing;
const test_space: SpaceKey = .{ .id = 1 };

test "niri inserts new windows to the right of active column without resizing" {
    var store: Store = .{};
    try store.insertWindow(test_space, 1, null, 0.5);
    try store.insertWindow(test_space, 2, null, 0.5);
    try store.insertWindow(test_space, 3, null, 0.5);

    try t.expectEqual(@as(usize, 3), store.columnCount(test_space));
    try t.expectEqual(@as(WindowId, 3), store.activeWid(test_space).?);
    try t.expectEqual(@as(WindowId, 1), store.firstWid(test_space).?);
    try t.expectEqual(@as(WindowId, 3), store.lastWid(test_space).?);
}

test "niri exact proportion width math fills viewport with zero drift" {
    var store: Store = .{};
    try store.insertWindow(test_space, 1, null, 0.5);
    try store.insertWindow(test_space, 2, null, 0.5);

    var out: std.ArrayList(ProjectedEntry) = .empty;
    defer out.deinit(t.allocator);
    try out.ensureTotalCapacity(t.allocator, 2);

    const vp: Frame = .{ .x = 0, .y = 0, .width = 1000, .height = 800 };
    store.computeLayout(test_space, vp, 10, .{}, &.{}, &out);

    try t.expectEqual(@as(usize, 2), out.items.len);
    // Two 0.5 columns + 10px gap = 495 + 10 + 495 = 1000 exactly!
    try t.expectApproxEqAbs(@as(f64, 495), out.items[0].frame.width, 0.001);
    try t.expectApproxEqAbs(@as(f64, 505), out.items[1].frame.x, 0.001);
    try t.expectApproxEqAbs(@as(f64, 495), out.items[1].frame.width, 0.001);
    try t.expect(out.items[0].visible);
    try t.expect(out.items[1].visible);
}

test "niri minimally scrolls focused column into view and parks off-screen columns" {
    var store: Store = .{};
    for (1..5) |wid| {
        try store.insertWindow(test_space, @intCast(wid), null, 0.5);
    }

    const vp: Frame = .{ .x = 0, .y = 0, .width = 1000, .height = 800 };
    _ = store.settleCamera(test_space, vp.width, 0, .{});

    var out: std.ArrayList(ProjectedEntry) = .empty;
    defer out.deinit(t.allocator);
    try out.ensureTotalCapacity(t.allocator, 4);
    store.computeLayout(test_space, vp, 0, .{}, &.{}, &out);

    try t.expect(!out.items[0].visible);
    try t.expect(!out.items[1].visible);
    try t.expect(out.items[2].visible);
    try t.expect(out.items[3].visible);
    try t.expectApproxEqAbs(@as(f64, 0), out.items[2].frame.x, 0.001);
    try t.expectApproxEqAbs(@as(f64, 500), out.items[3].frame.x, 0.001);
}

test "niri center_focused_column always centers active column" {
    var store: Store = .{};
    try store.insertWindow(test_space, 1, null, 0.5);
    try store.insertWindow(test_space, 2, null, 0.5);
    try store.insertWindow(test_space, 3, null, 0.5);
    _ = store.setActive(test_space, 2);

    const vp: Frame = .{ .x = 0, .y = 0, .width = 1000, .height = 800 };
    const opts: LayoutOptions = .{ .center_focused_column = .always };
    const cam = store.targetCameraX(test_space, vp.width, 0, opts).?;
    try t.expectApproxEqAbs(@as(f64, 250), cam, 0.001);
}

test "niri consume and expel windows between columns" {
    var store: Store = .{};
    try store.insertWindow(test_space, 1, null, 0.5);
    try store.insertWindow(test_space, 2, null, 0.5);
    try store.insertWindow(test_space, 3, null, 0.5);

    try t.expect(store.consumeWindow(test_space, 3, .left));
    try t.expectEqual(@as(usize, 2), store.columnCount(test_space));
    try t.expectEqual(@as(WindowId, 2), store.neighborInDirection(test_space, 3, .up, false).?);

    try t.expect(try store.expelWindow(test_space, 3, .right, 0.5));
    try t.expectEqual(@as(usize, 3), store.columnCount(test_space));
    try t.expectEqual(@as(WindowId, 2), store.neighborInDirection(test_space, 3, .left, false).?);

    // consumeOrExpelWindow toggles: consumes when alone, expels when stacked.
    try t.expect(try store.consumeOrExpelWindow(test_space, 3, .left, 0.5));
    try t.expectEqual(@as(usize, 2), store.columnCount(test_space));
    try t.expect(try store.consumeOrExpelWindow(test_space, 3, .right, 0.5));
    try t.expectEqual(@as(usize, 3), store.columnCount(test_space));
}

test "niri cycle width presets and toggle maximize restore saved width" {
    var store: Store = .{};
    try store.insertWindow(test_space, 1, null, 0.5);

    const presets = [_]f64{ 1.0 / 3.0, 0.5, 2.0 / 3.0 };
    try t.expect(store.cycleColumnWidth(test_space, 1, &presets, true));
    var out: std.ArrayList(ProjectedEntry) = .empty;
    defer out.deinit(t.allocator);
    try out.ensureTotalCapacity(t.allocator, 1);

    const vp: Frame = .{ .x = 0, .y = 0, .width = 900, .height = 600 };
    store.computeLayout(test_space, vp, 0, .{}, &.{}, &out);
    try t.expectApproxEqAbs(@as(f64, 600), out.items[0].frame.width, 0.1);

    try t.expect(store.toggleMaximizeColumn(test_space, 1));
    out.clearRetainingCapacity();
    store.computeLayout(test_space, vp, 0, .{}, &.{}, &out);
    try t.expectApproxEqAbs(@as(f64, 900), out.items[0].frame.width, 0.1);

    try t.expect(store.toggleMaximizeColumn(test_space, 1));
    out.clearRetainingCapacity();
    store.computeLayout(test_space, vp, 0, .{}, &.{}, &out);
    try t.expectApproxEqAbs(@as(f64, 600), out.items[0].frame.width, 0.1);
}

test "niri multi-monitor parking avoids bleeding onto adjacent display" {
    var store: Store = .{};
    for (1..5) |wid| {
        try store.insertWindow(test_space, @intCast(wid), null, 0.5);
    }

    const left_monitor: Frame = .{ .x = -1000, .y = 0, .width = 1000, .height = 800 };
    const vp: Frame = .{ .x = 0, .y = 0, .width = 1000, .height = 800 };
    const others = [_]Frame{left_monitor};

    var out: std.ArrayList(ProjectedEntry) = .empty;
    defer out.deinit(t.allocator);
    try out.ensureTotalCapacity(t.allocator, 4);
    store.computeLayout(test_space, vp, 0, .{}, &others, &out);

    try t.expect(!out.items[0].visible);
    try t.expect(out.items[0].frame.x >= vp.x + vp.width - 2.0);
    try t.expectApproxEqAbs(@as(f64, 0), totalOverlapArea(out.items[0].frame, &others), 0.001);
}

test "niri moveInDirection slides columns left/right and reorders stacked rows up/down" {
    var store: Store = .{};
    try store.insertWindow(test_space, 1, null, 0.5);
    try store.insertWindow(test_space, 2, null, 0.5);
    try t.expect(store.moveInDirection(test_space, 2, .left));
    try t.expectEqual(@as(WindowId, 2), store.firstWid(test_space).?);
    try t.expectEqual(@as(WindowId, 1), store.lastWid(test_space).?);

    try t.expect(store.consumeWindow(test_space, 1, .left));
    try t.expectEqual(@as(WindowId, 2), store.firstWid(test_space).?);
    try t.expect(store.moveInDirection(test_space, 1, .up));
    try t.expectEqual(@as(WindowId, 1), store.firstWid(test_space).?);
}
