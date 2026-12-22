//! State model and transition protocol.

const std = @import("std");
const geometry_mod = @import("../geometry.zig");
const topology_mod = @import("topology.zig");
const window_catalog_mod = @import("window_catalog.zig");
pub const swipe = @import("../swipe.zig");
const tiling_mod = @import("../tiling.zig");
const window_mod = @import("../window.zig");
const workspace_mod = @import("../workspace.zig");

pub const max_managed_windows = window_catalog_mod.max_managed_windows;
pub const max_pending_focus_entries = 16;
pub const max_pending_window_candidates = 256;
pub const max_process_retries = 64;
pub const max_tracked_processes = 256;
pub const max_cleanup_processes = 16;
pub const max_spaces_per_display = topology_mod.max_spaces_per_display;
pub const max_workspace_focus_history = 32;
pub const workspace_transition_settle_ms: u64 = 400;
pub const display_event_debounce_ms: u64 = 50;

comptime {
    std.debug.assert(geometry_mod.max_entries >= max_managed_windows);
    std.debug.assert(tiling_mod.max_windows >= max_managed_windows);
    std.debug.assert(tiling_mod.max_layouts >= max_spaces_per_display);
}

pub const DisplayId = topology_mod.DisplayId;
pub const WorkspaceId = topology_mod.WorkspaceId;
pub const SpaceKey = topology_mod.SpaceKey;
pub const SpaceRef = topology_mod.SpaceRef;
pub const DisplayWorkspace = topology_mod.DisplayWorkspace;
pub const WorkspaceTopology = topology_mod.WorkspaceTopology;
pub const SpaceCatalog = topology_mod.SpaceCatalog;
pub const ManagedWindow = window_catalog_mod.ManagedWindow;
pub const WindowTabGroupObservation = window_catalog_mod.WindowTabGroupObservation;
pub const WindowTabGroupSnapshot = window_catalog_mod.WindowTabGroupSnapshot;
pub const WindowCatalog = window_catalog_mod.WindowCatalog;
pub const Epoch = u64;
pub const TimestampMs = u64;
pub const WindowId = window_mod.WindowId;

pub const SwipeInput = struct {
    event: swipe.Input,
    settings: swipe.Settings,
};

pub const SwipeReduction = struct {
    state: swipe.State,
    result: swipe.Result,
    workspace_target: ?SpaceRef = null,
};

pub const FocusEventSource = enum {
    keyboard,
    mouse,
    drag,
    ax,
};

pub const FocusDirection = enum {
    left,
    right,
    up,
    down,
};

pub const DeferredFollowFocus = struct {
    process_id: i32,
    window_id: WindowId,
    source: FocusEventSource,
    transition_epoch: Epoch,
};

pub const FollowFocusObservation = struct {
    process_id: i32,
    window_id: WindowId,
    leader_window_id: WindowId,
    source: FocusEventSource,
    target: SpaceRef,
    is_target_visible: bool,
    at_ms: TimestampMs,
};

pub const WindowFocusObservation = struct {
    process_id: i32,
    window_id: WindowId,
    source: FocusEventSource,
    target: SpaceRef,
    is_target_visible: bool,
    at_ms: TimestampMs,
    pending_transition_epoch: ?Epoch = null,
};

/// Logical workspace state derived from its current placement.
pub const WorkspaceSummary = struct {
    workspace_id: WorkspaceId,
    window_count: u32,
    is_active: bool,
    is_focused: bool,
};

/// Reducer-owned focus memory for one logical workspace.
pub const WorkspaceFocus = struct {
    focused_window_id: ?WindowId = null,
    history: [max_workspace_focus_history]WindowId = @splat(0),
    history_count: u8 = 0,

    pub fn record(self: *WorkspaceFocus, window_id: WindowId) void {
        self.removeFromHistory(window_id);
        if (self.history_count == self.history.len) self.dropHistoryAt(0);

        self.history[self.history_count] = window_id;
        self.history_count += 1;
        self.focused_window_id = window_id;
    }

    fn removeFromHistory(self: *WorkspaceFocus, window_id: WindowId) void {
        for (self.history[0..self.history_count], 0..) |candidate, index| {
            if (candidate != window_id) continue;
            self.dropHistoryAt(index);
            return;
        }
    }

    fn dropHistoryAt(self: *WorkspaceFocus, index: usize) void {
        std.debug.assert(index < self.history_count);
        var cursor = index;
        while (cursor + 1 < self.history_count) : (cursor += 1) {
            self.history[cursor] = self.history[cursor + 1];
        }
        self.history_count -= 1;
        self.history[self.history_count] = 0;
    }
};

pub const WorkspaceTransitionKind = enum {
    switch_workspace,
    move_workspace_to_display,
};

pub const WorkspaceTransitionCompletionReason = enum {
    focus_accepted,
    empty_workspace,
};

pub const WorkspaceTransition = struct {
    kind: WorkspaceTransitionKind,
    target: SpaceRef,
    epoch: Epoch,
    started_at_ms: TimestampMs,
    deadline_at_ms: TimestampMs,
    completion_reason: ?WorkspaceTransitionCompletionReason = null,
};

pub const WorkspaceTransitionSettlementReason = enum {
    completed,
    deadline_expired,
    target_unavailable,
};

pub const WorkspaceTransitionSettlement = struct {
    transition: WorkspaceTransition,
    reason: WorkspaceTransitionSettlementReason,
    deferred_follow_focus: ?DeferredFollowFocus,
};

/// Which display a workspace move targets, as the user asked for it.
pub const DisplayChoice = union(enum) {
    next,
    previous,
    /// Zero-based position in the command's display order.
    slot: u8,
};

/// Displays in the order the user numbers them.
pub const DisplayOrder = struct {
    display_ids: [workspace_mod.max_displays]DisplayId = @splat(0),
    display_count: u8 = 0,

    pub fn ids(self: *const DisplayOrder) []const DisplayId {
        return self.display_ids[0..self.display_count];
    }
};

pub const WorkspaceMoveCommand = struct {
    target: DisplayChoice,
    display_order: DisplayOrder,
};

/// The reducer decides which workspace takes the window.
pub const NewWindowAdoption = struct {
    window_id: WindowId,
    process_id: i32,
    frame: window_mod.Window.Frame,
    mode: window_mod.WindowMode,
    source: SpaceRef,
    rule_workspace_id: ?WorkspaceId,
    at_ms: TimestampMs,
};

pub const DeferredWindowExpiryReason = enum {
    role_pending,
    off_screen,
    unsettled_bounds,
};

pub const WorkspaceSwitchEffect = struct {
    target: SpaceRef,
    follow_window_id: ?WindowId = null,
    land_pointer: bool = false,
};

pub const FocusWindowEffect = struct {
    window_id: WindowId,
    process_id: i32,
};

pub const WindowSwapEffect = struct {
    first_window_id: WindowId,
    second_window_id: WindowId,
    direction: FocusDirection,
};

pub const WindowModeEffect = struct {
    window_id: WindowId,
    previous: window_mod.WindowMode,
    current: window_mod.WindowMode,
};

pub const FullscreenEffect = struct {
    leader_window_id: WindowId,
    window_id: WindowId,
    process_id: i32,
    is_fullscreen: bool,
    mode: window_mod.WindowMode,
    restore_frame: ?window_mod.Window.Frame,
};

pub const CenterWindowEffect = struct {
    leader_window_id: WindowId,
    window_id: WindowId,
    process_id: i32,
    current_frame: window_mod.Window.Frame,
    target_frame: window_mod.Window.Frame,
};

pub const WindowMoveRequest = struct {
    window_id: WindowId,
    target: SpaceRef,
    should_follow_focus: bool = false,
};

pub const WindowMoveEffect = struct {
    window_id: WindowId,
    source: SpaceRef,
    target: SpaceRef,
    should_follow_focus: bool,
};

pub const PendingFocus = struct {
    process_id: i32,
    window_id: WindowId,
    source: FocusEventSource,
    space_key: SpaceKey,
    transition_epoch: Epoch,
    sequence: u64,
};

pub const PendingFocusQueue = struct {
    entries: [max_pending_focus_entries]PendingFocus = undefined,
    count: u8 = 0,
    next_sequence: u64 = 1,

    pub fn hasEntries(self: *const PendingFocusQueue) bool {
        return self.count > 0;
    }

    pub fn clear(self: *PendingFocusQueue) void {
        self.count = 0;
    }

    pub fn insertOrReplace(self: *PendingFocusQueue, entry: PendingFocus) void {
        var oldest_index: usize = 0;
        var oldest_sequence: u64 = std.math.maxInt(u64);
        for (self.entries[0..self.count], 0..) |existing, index| {
            if (existing.window_id == entry.window_id) {
                self.entries[index] = entry;
                return;
            }
            if (existing.sequence < oldest_sequence) {
                oldest_sequence = existing.sequence;
                oldest_index = index;
            }
        }

        if (self.count < self.entries.len) {
            self.entries[self.count] = entry;
            self.count += 1;
            return;
        }
        self.entries[oldest_index] = entry;
    }

    pub fn takeLatest(self: *PendingFocusQueue) ?PendingFocus {
        if (self.count == 0) return null;

        var latest_index: usize = 0;
        for (self.entries[1..self.count], 1..) |entry, index| {
            if (entry.sequence > self.entries[latest_index].sequence) latest_index = index;
        }

        const entry = self.entries[latest_index];
        self.count -= 1;
        self.entries[latest_index] = self.entries[self.count];
        return entry;
    }

    pub fn takeSequence(self: *PendingFocusQueue) u64 {
        const sequence = self.next_sequence;
        self.next_sequence +%= 1;
        if (self.next_sequence == 0) self.next_sequence = 1;
        return sequence;
    }
};

pub const WindowReadiness = enum {
    reject,
    ready,
    pending,
};

pub const WindowCandidate = struct {
    process_id: i32,
    window_id: WindowId,
    space_key: SpaceKey,
    attempts_remaining: u8,
};

/// A candidate its app reported ready to tile.
pub const ReadyWindowCandidate = struct {
    candidate: WindowCandidate,
    is_resizable: bool,
};

pub const WindowCandidates = struct {
    entries: [max_pending_window_candidates]WindowCandidate = undefined,
    count: u16 = 0,

    pub fn items(self: *const WindowCandidates) []const WindowCandidate {
        return self.entries[0..self.count];
    }

    pub fn get(self: *const WindowCandidates, window_id: WindowId) ?WindowCandidate {
        const index = self.findIndex(window_id) orelse return null;
        return self.entries[index];
    }

    pub fn getPtr(self: *WindowCandidates, window_id: WindowId) ?*WindowCandidate {
        const index = self.findIndex(window_id) orelse return null;
        return &self.entries[index];
    }

    pub fn track(self: *WindowCandidates, candidate: WindowCandidate, should_reset_attempts: bool) bool {
        if (self.findIndex(candidate.window_id)) |index| {
            const attempts_remaining = self.entries[index].attempts_remaining;
            self.entries[index] = candidate;
            if (!should_reset_attempts) self.entries[index].attempts_remaining = attempts_remaining;
            return true;
        }
        if (self.count == self.entries.len) return false;

        self.entries[self.count] = candidate;
        self.count += 1;
        return true;
    }

    pub fn remove(self: *WindowCandidates, window_id: WindowId) ?WindowCandidate {
        const index = self.findIndex(window_id) orelse return null;
        const removed = self.entries[index];
        self.count -= 1;
        self.entries[index] = self.entries[self.count];
        return removed;
    }

    pub fn removeProcess(self: *WindowCandidates, process_id: i32) void {
        var index: usize = 0;
        while (index < self.count) {
            if (self.entries[index].process_id != process_id) {
                index += 1;
                continue;
            }
            _ = self.remove(self.entries[index].window_id);
        }
    }

    fn findIndex(self: *const WindowCandidates, window_id: WindowId) ?usize {
        for (self.items(), 0..) |candidate, index| {
            if (candidate.window_id == window_id) return index;
        }
        return null;
    }
};

/// Fixed-capacity discovery queue. A full one drops the new entry: the next
/// discovery or focus event tracks that window or process again.
pub const DiscoveryQueue = enum {
    pending_role_windows,
    deferred_window_candidates,
    app_launch_retries,
    focus_retries,
};

pub const ProcessRetry = struct {
    process_id: i32,
    attempts_remaining: u8,
    /// Focus retries only: queries the app may leave unanswered, counted
    /// apart from answers without a focused window.
    unanswered_remaining: u8 = 0,
};

pub const ProcessRetries = struct {
    entries: [max_process_retries]ProcessRetry = undefined,
    count: u8 = 0,

    pub fn items(self: *const ProcessRetries) []const ProcessRetry {
        return self.entries[0..self.count];
    }

    pub fn get(self: *const ProcessRetries, process_id: i32) ?ProcessRetry {
        const index = self.findIndex(process_id) orelse return null;
        return self.entries[index];
    }

    pub fn getPtr(self: *ProcessRetries, process_id: i32) ?*ProcessRetry {
        const index = self.findIndex(process_id) orelse return null;
        return &self.entries[index];
    }

    pub fn track(self: *ProcessRetries, retry: ProcessRetry) bool {
        if (self.findIndex(retry.process_id)) |index| {
            self.entries[index] = retry;
            return true;
        }
        if (self.count == self.entries.len) return false;

        self.entries[self.count] = retry;
        self.count += 1;
        return true;
    }

    pub fn remove(self: *ProcessRetries, process_id: i32) ?ProcessRetry {
        const index = self.findIndex(process_id) orelse return null;
        const removed = self.entries[index];
        self.count -= 1;
        self.entries[index] = self.entries[self.count];
        return removed;
    }

    fn findIndex(self: *const ProcessRetries, process_id: i32) ?usize {
        for (self.items(), 0..) |retry, index| {
            if (retry.process_id == process_id) return index;
        }
        return null;
    }
};

/// One process: the kernel reuses PIDs but never a PID and start time pair.
pub const ProcessIdentity = struct {
    process_id: i32,
    started_at_us: u64,
};

pub const ProcessTable = struct {
    entries: [max_tracked_processes]ProcessIdentity = undefined,
    count: u16 = 0,

    pub fn items(self: *const ProcessTable) []const ProcessIdentity {
        return self.entries[0..self.count];
    }

    pub fn get(self: *const ProcessTable, process_id: i32) ?ProcessIdentity {
        const index = self.findIndex(process_id) orelse return null;
        return self.entries[index];
    }

    /// Insert or replace the entry for the PID. False when the table is full.
    pub fn put(self: *ProcessTable, identity: ProcessIdentity) bool {
        if (self.findIndex(identity.process_id)) |index| {
            self.entries[index] = identity;
            return true;
        }
        if (self.count == self.entries.len) return false;

        self.entries[self.count] = identity;
        self.count += 1;
        return true;
    }

    pub fn remove(self: *ProcessTable, process_id: i32) ?ProcessIdentity {
        const index = self.findIndex(process_id) orelse return null;
        const removed = self.entries[index];
        self.count -= 1;
        self.entries[index] = self.entries[self.count];
        return removed;
    }

    fn findIndex(self: *const ProcessTable, process_id: i32) ?usize {
        for (self.items(), 0..) |identity, index| {
            if (identity.process_id == process_id) return index;
        }
        return null;
    }
};

pub const PointerDragState = struct {
    is_down: bool = false,
    candidate_window_id: ?WindowId = null,
    active_window_id: ?WindowId = null,
    should_reconcile_on_drop: bool = false,
};

pub const DragPreviewState = struct {
    source_window_id: ?WindowId = null,
    target_window_id: ?WindowId = null,
    is_visible: bool = false,
};

pub const PointerDragCompletion = struct {
    should_retile: bool,
    swapped_window_ids: ?struct {
        first: WindowId,
        second: WindowId,
    } = null,
};

pub const RetileRequest = struct {
    all_displays: bool = false,
    display_ids: [workspace_mod.max_displays]DisplayId = @splat(0),
    display_count: u8 = 0,
};

pub const CleanupRequest = struct {
    process_ids: [max_cleanup_processes]i32 = @splat(0),
    process_count: u8 = 0,
    should_clean_offscreen: bool = false,
    /// Filled when the request flushes.
    offscreen_process_ids: [max_cleanup_processes]i32 = @splat(0),
    offscreen_process_count: u8 = 0,
};

pub const max_offscreen_cleanup_windows = 32;

pub const OffscreenCleanup = struct {
    process_id: i32,
    window_ids: [max_offscreen_cleanup_windows]WindowId = undefined,
    window_count: u8 = 0,

    pub fn windowIds(self: *const OffscreenCleanup) []const WindowId {
        return self.window_ids[0..self.window_count];
    }
};

pub const LayoutSpaceFrame = struct {
    space_key: SpaceKey,
    root_frame: ?window_mod.Window.Frame,
    // Per Space, not per rebuild: gaps follow the Space's display.
    inner_gap: f64,
};

pub const LayoutRebuild = struct {
    kind: tiling_mod.LayoutKind,
    split_mode: tiling_mod.SplitMode,
    insert_child: tiling_mod.InsertChild,
    insert_point: tiling_mod.InsertionPointPolicy,
    split_ratio: f64,
    spaces: [tiling_mod.max_layouts]LayoutSpaceFrame = undefined,
    space_count: u8 = 0,

    /// Add one configured Space with its current content frame and inner gap.
    pub fn addSpace(
        self: *LayoutRebuild,
        space_key: SpaceKey,
        root_frame: ?window_mod.Window.Frame,
        inner_gap: f64,
    ) bool {
        if (self.space_count == self.spaces.len) return false;
        for (self.spaces[0..self.space_count]) |space| {
            if (space.space_key.eql(space_key)) return false;
        }
        self.spaces[self.space_count] = .{
            .space_key = space_key,
            .root_frame = root_frame,
            .inner_gap = inner_gap,
        };
        self.space_count += 1;
        return true;
    }
};

pub const LayoutInsertion = struct {
    kind: tiling_mod.LayoutKind,
    options: tiling_mod.InsertOptions,
};

/// Where a display's layouts are rooted: its visible frame inset by the
/// outer gaps, and the gap between tiles.
pub const DisplayLayout = struct {
    display_id: DisplayId,
    content_frame: window_mod.Window.Frame,
    inner_gap: f64,
};

pub const DisplayLayouts = struct {
    displays: [workspace_mod.max_displays]DisplayLayout = undefined,
    display_count: u8 = 0,

    pub fn add(self: *DisplayLayouts, display: DisplayLayout) bool {
        if (self.display_count == self.displays.len) return false;
        self.displays[self.display_count] = display;
        self.display_count += 1;
        return true;
    }

    pub fn find(self: *const DisplayLayouts, display_id: DisplayId) ?DisplayLayout {
        for (self.displays[0..self.display_count]) |display| {
            if (display.display_id == display_id) return display;
        }
        return null;
    }
};

pub const WindowAdoption = struct {
    window_id: WindowId,
    process_id: i32,
    space_key: SpaceKey,
    frame: window_mod.Window.Frame = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    is_fullscreen: bool = false,
    mode: window_mod.WindowMode = .tiled,
    float_frame: ?window_mod.Window.Frame = null,
    tab_group: ?*const WindowTabGroupObservation = null,

    pub fn managedWindow(self: WindowAdoption) ManagedWindow {
        return .{
            .window_id = self.window_id,
            .process_id = self.process_id,
            .space_key = self.space_key,
            .frame = self.frame,
            .is_fullscreen = self.is_fullscreen,
            .mode = self.mode,
            .float_frame = self.float_frame,
        };
    }
};

pub const WindowUpdate = struct {
    window: window_mod.Window,
};

pub const WindowSpaceAssignment = struct {
    window_id: WindowId,
    space_key: SpaceKey,
};

pub const WindowTabDetachment = struct {
    window_id: WindowId,
};

pub const MenuTracking = struct {
    process_id: i32,
    depth: u32 = 1,
};

pub const Model = struct {
    spaces: SpaceCatalog = .{},
    windows: WindowCatalog = .{},
    geometry: geometry_mod = .{},
    layout: tiling_mod = .{},
    workspace_focus: [max_spaces_per_display]WorkspaceFocus = @splat(.{}),
    workspace_topology: WorkspaceTopology = .{},
    workspace_transition: ?WorkspaceTransition = null,
    pending_focus: PendingFocusQueue = .{},
    deferred_follow_focus: ?DeferredFollowFocus = null,
    pending_role_windows: WindowCandidates = .{},
    deferred_window_candidates: WindowCandidates = .{},
    app_launch_retries: ProcessRetries = .{},
    focus_retries: ProcessRetries = .{},
    processes: ProcessTable = .{},
    display_resettle_due_at_ms: ?TimestampMs = null,
    bsp_split_mode: tiling_mod.SplitMode = .auto,
    bsp_insert_point: tiling_mod.InsertionPointPolicy = .focused,
    layout_kind: tiling_mod.LayoutKind = .bsp,
    layout_insert_child: tiling_mod.InsertChild = .second,
    layout_split_ratio: f64 = 0.5,
    display_layouts: DisplayLayouts = .{},
    pointer_drag: PointerDragState = .{},
    drag_preview: DragPreviewState = .{},
    menu_tracking: ?MenuTracking = null,
    /// The app macOS last reported activated; null until the first report.
    active_process_id: ?i32 = null,
    swipe: swipe.State = .{},
    retile_request: RetileRequest = .{},
    cleanup_request: CleanupRequest = .{},
    last_display_change_at_ms: ?TimestampMs = null,
    next_epoch: Epoch = 1,

    /// The shell supplies stable display order, primary first. Ignore transient
    /// empty display snapshots rather than losing the last usable placement.
    pub fn configureWorkspaces(self: *Model, display_ids: []const DisplayId, count: u8) void {
        const workspace = @import("reducer/workspace.zig");
        const ids = display_ids[0..@min(display_ids.len, count, workspace_mod.max_displays)];
        if (ids.len == 0) return;
        const previous = self.spaces;
        self.workspace_topology.configure(&self.spaces, ids, count);
        self.invalidateMovedWindows(&previous);
        if (previous.space_count > count) {
            const fallback = self.logicalWorkspace(self.activeWorkspace(ids[0]).?).?;
            workspace.migrateRemovedWorkspaces(self, fallback);
        }
        if (self.workspace_transition) |*current| {
            if (self.space(current.target.key)) |target| {
                if (self.activeWorkspace(target.display_id) == target.workspace_id) {
                    current.target = target;
                    return;
                }
            }
            self.workspace_transition = null;
            self.pending_focus.clear();
            self.deferred_follow_focus = null;
        }
    }

    /// Crossing displays can change scale or clamp size, even for parked tabs.
    pub fn invalidateMovedWindows(self: *Model, previous: *const SpaceCatalog) void {
        for (self.windows.items()) |managed| {
            const old = previous.find(managed.space_key) orelse continue;
            const target = self.space(managed.space_key);
            if (target == null or target.?.display_id != old.display_id) self.geometry.markSizeUnknown(managed.window_id);
        }
    }

    /// Swipes and relative commands skip numbers owned by other displays.
    pub fn adjacentWorkspace(self: *const Model, display_id: DisplayId, direction: swipe.Direction) ?SpaceRef {
        var number = self.activeWorkspace(display_id) orelse return null;
        while (true) {
            number = switch (direction) {
                .previous => if (number > 1) number - 1 else return null,
                .next => if (number < max_spaces_per_display) number + 1 else return null,
            };
            if (self.spaceForWorkspace(display_id, number)) |target| return target;
        }
    }

    pub fn isWorkspaceTransitionActive(self: *const Model) bool {
        return self.workspace_transition != null;
    }

    pub fn hasPendingFocus(self: *const Model) bool {
        return self.pending_focus.hasEntries();
    }

    pub fn pendingFocusCount(self: *const Model) u8 {
        return self.pending_focus.count;
    }

    pub fn hasDeferredFollowFocus(self: *const Model) bool {
        return self.deferred_follow_focus != null;
    }

    pub fn hasPendingDiscovery(self: *const Model) bool {
        return self.pending_role_windows.count > 0 or
            self.deferred_window_candidates.count > 0 or
            self.app_launch_retries.count > 0 or
            self.focus_retries.count > 0;
    }

    pub fn hasDisplayResettleScheduled(self: *const Model) bool {
        return self.display_resettle_due_at_ms != null;
    }

    pub fn hasPendingRoleWindow(self: *const Model, window_id: WindowId) bool {
        return self.pending_role_windows.get(window_id) != null;
    }

    pub fn hasDeferredWindowCandidate(self: *const Model, window_id: WindowId) bool {
        return self.deferred_window_candidates.get(window_id) != null;
    }

    pub fn activeWorkspace(self: *const Model, display_id: DisplayId) ?WorkspaceId {
        return self.workspace_topology.activeWorkspace(display_id);
    }

    pub fn focusedDisplay(self: *const Model) ?DisplayId {
        return self.workspace_topology.focused_display_id;
    }

    pub fn spaceForWorkspace(self: *const Model, display_id: DisplayId, workspace_id: WorkspaceId) ?SpaceRef {
        return self.spaces.findWorkspace(display_id, workspace_id);
    }

    pub fn logicalWorkspace(self: *const Model, workspace_id: WorkspaceId) ?SpaceRef {
        return self.spaces.findLogicalWorkspace(workspace_id);
    }

    pub fn space(self: *const Model, key: SpaceKey) ?SpaceRef {
        return self.spaces.find(key);
    }

    pub fn window(self: *const Model, window_id: WindowId) ?ManagedWindow {
        return self.windows.get(window_id);
    }

    /// Return an immutable value snapshot for platform and layout code.
    pub fn windowSnapshot(self: *const Model, window_id: WindowId) ?window_mod.Window {
        const managed_window = self.window(window_id) orelse return null;
        return managed_window.snapshot();
    }

    /// Resolve a managed window to the leader that owns its layout slot.
    pub fn windowTabLeader(self: *const Model, window_id: WindowId) WindowId {
        const managed_window = self.window(window_id) orelse return window_id;
        return managed_window.tab_leader_window_id;
    }

    /// Resolve a group member to the tab currently contributing pixels.
    pub fn windowTabActive(self: *const Model, window_id: WindowId) WindowId {
        const member = self.window(window_id) orelse return window_id;
        if (!member.is_suppressed) return window_id;
        for (self.windows.items()) |managed_window| {
            if (managed_window.tab_leader_window_id != member.tab_leader_window_id) continue;
            if (!managed_window.is_suppressed) return managed_window.window_id;
        }
        return window_id;
    }

    /// Return whether a managed tab is hidden behind its active member.
    pub fn isWindowTabSuppressed(self: *const Model, window_id: WindowId) bool {
        const managed_window = self.window(window_id) orelse return false;
        return managed_window.is_suppressed;
    }

    /// Parked windows and background tabs are off screen by design.
    pub fn isOffscreenCleanupCandidate(self: *const Model, window_id: WindowId) bool {
        if (self.isWorkspaceTransitionActive() or self.hasDisplayResettleScheduled()) return false;
        const candidate = self.window(window_id) orelse return false;
        if (candidate.tab_leader_window_id != candidate.window_id) return false;
        if (self.windowTabGroup(window_id) != null) return false;
        const placement = self.space(candidate.space_key) orelse return false;
        return self.activeWorkspace(placement.display_id) == placement.workspace_id;
    }

    pub fn windowTabGroup(self: *const Model, window_id: WindowId) ?WindowTabGroupSnapshot {
        const managed_window = self.window(window_id) orelse return null;
        var snapshot: WindowTabGroupSnapshot = .{
            .leader_window_id = managed_window.tab_leader_window_id,
            .active_window_id = 0,
            .process_id = managed_window.process_id,
        };
        for (self.windows.items()) |member| {
            if (member.tab_leader_window_id != snapshot.leader_window_id) continue;
            snapshot.member_window_ids[snapshot.member_count] = member.window_id;
            snapshot.member_count += 1;
            if (!member.is_suppressed) snapshot.active_window_id = member.window_id;
        }
        if (snapshot.member_count < 2) return null;
        std.debug.assert(snapshot.active_window_id != 0);
        return snapshot;
    }

    /// Return the leaders of every reducer-owned tab group.
    pub fn windowTabGroupLeaderIds(
        self: *const Model,
        window_ids: *[max_managed_windows]WindowId,
    ) []const WindowId {
        var count: usize = 0;
        // Standalone windows never have suppressed members. Avoid scanning
        // the entire catalog per window on every event drain.
        for (self.windows.items()) |member| {
            if (!member.is_suppressed) continue;
            const leader = member.tab_leader_window_id;
            if (std.mem.findScalar(WindowId, window_ids[0..count], leader) != null) continue;
            window_ids[count] = leader;
            count += 1;
        }
        return window_ids[0..count];
    }

    /// Returns the most recently focused layout owner for a logical workspace.
    pub fn layoutInsertion(self: *const Model, space_key: SpaceKey, window_id: WindowId) ?LayoutInsertion {
        const target = self.space(space_key) orelse return null;
        const anchor_window_id: ?WindowId = switch (self.bsp_insert_point) {
            .focused => blk: {
                const focused = self.focusedWorkspaceWindow(target.workspace_id) orelse break :blk null;
                break :blk if (focused == window_id) null else focused;
            },
            .first => self.layout.firstWid(space_key),
            .last => self.layout.lastWid(space_key),
            .min_depth => null,
        };
        // A detached display has no root frame, and tiling ignores the gap
        // without one.
        const display = self.display_layouts.find(target.display_id);
        return .{
            .kind = self.layout_kind,
            .options = .{
                .split_mode = self.bsp_split_mode,
                .child = self.layout_insert_child,
                .anchor_wid = anchor_window_id,
                .root_frame = if (display) |value| value.content_frame else null,
                .inner_gap = if (display) |value| value.inner_gap else 0,
                .split_ratio = self.layout_split_ratio,
            },
        };
    }

    pub fn focusedWorkspaceWindow(self: *const Model, workspace_id: WorkspaceId) ?WindowId {
        if (workspace_id == 0 or workspace_id > self.workspace_focus.len) return null;
        return self.workspace_focus[workspace_id - 1].focused_window_id;
    }

    /// Return each process with a managed window in the logical workspace once.
    pub fn workspaceProcessIds(
        self: *const Model,
        workspace_id: WorkspaceId,
        process_ids: []i32,
    ) []const i32 {
        std.debug.assert(workspace_id > 0 and workspace_id <= max_spaces_per_display);

        var count: usize = 0;
        for (self.windows.items()) |managed_window| {
            if (managed_window.is_suppressed) continue;
            const space_ref = self.space(managed_window.space_key) orelse continue;
            if (space_ref.workspace_id != workspace_id) continue;

            if (std.mem.findScalar(i32, process_ids[0..count], managed_window.process_id) != null) continue;
            std.debug.assert(count < process_ids.len);
            process_ids[count] = managed_window.process_id;
            count += 1;
        }
        return process_ids[0..count];
    }

    /// Project reducer state into one summary per configured workspace.
    pub fn workspaceSummaries(self: *const Model, workspace_count: u8) [max_spaces_per_display]WorkspaceSummary {
        std.debug.assert(workspace_count > 0 and workspace_count <= max_spaces_per_display);

        var summaries: [max_spaces_per_display]WorkspaceSummary = undefined;
        for (0..workspace_count) |index| {
            summaries[index] = .{
                .workspace_id = @intCast(index + 1),
                .window_count = 0,
                .is_active = false,
                .is_focused = false,
            };
        }

        for (self.windows.items()) |managed_window| {
            if (managed_window.is_suppressed) continue;
            const space_ref = self.space(managed_window.space_key) orelse continue;
            std.debug.assert(space_ref.workspace_id <= workspace_count);
            summaries[space_ref.workspace_id - 1].window_count += 1;
        }

        for (self.workspace_topology.displays[0..self.workspace_topology.display_count]) |display| {
            std.debug.assert(display.active_workspace_id <= workspace_count);
            const summary = &summaries[display.active_workspace_id - 1];
            summary.is_active = true;
            const is_focused_display = if (self.workspace_topology.focused_display_id) |focused_display_id|
                display.display_id == focused_display_id
            else
                false;
            summary.is_focused = summary.is_focused or is_focused_display;
        }
        return summaries;
    }
};

/// Input to `reduce`. A union is as large as its largest variant, so payloads
/// backed by fixed-capacity arrays (tab members, Spaces, topology) are borrowed
/// through `*const` instead of carried inline. The pointees belong to the
/// dispatcher and only need to outlive the `reduce` call: events are reduced
/// synchronously and never queued, and the reducer copies what it keeps.
pub const Event = union(enum) {
    replace_space_catalog: *const SpaceCatalog,
    adopt_window: WindowAdoption,
    update_window: WindowUpdate,
    remove_window: WindowId,
    assign_window_space: WindowSpaceAssignment,
    observe_window_tab_group: *const WindowTabGroupObservation,
    select_window_tab: WindowId,
    detach_window_tab: WindowTabDetachment,
    record_workspace_focus: struct {
        workspace_id: WorkspaceId,
        window_id: WindowId,
    },
    replace_workspace_topology: WorkspaceTopology,
    focus_display: DisplayId,
    request_workspace_switch: struct {
        target: SpaceRef,
        at_ms: TimestampMs,
        /// The shell's choice, so the reducer never reads the cursor or config.
        land_pointer: bool = false,
    },
    start_workspace_transition: struct {
        kind: WorkspaceTransitionKind,
        target: SpaceRef,
        at_ms: TimestampMs,
    },
    complete_workspace_transition: struct {
        epoch: Epoch,
        reason: WorkspaceTransitionCompletionReason,
        at_ms: TimestampMs,
    },
    workspace_transition_timer_fired: struct {
        epoch: Epoch,
        at_ms: TimestampMs,
    },
    adopt_new_window: NewWindowAdoption,
    window_offscreen_observed: WindowId,
    request_workspace_move: struct {
        command: WorkspaceMoveCommand,
        at_ms: TimestampMs,
    },
    window_focus_observed: WindowFocusObservation,
    request_pending_focus,
    follow_focus_observed: FollowFocusObservation,
    track_pending_role_window: WindowCandidate,
    pending_role_observed: struct {
        window_id: WindowId,
        readiness: WindowReadiness,
        /// Meaningful only when ready.
        is_resizable: bool,
    },
    track_deferred_window_candidate: WindowCandidate,
    untrack_deferred_window_candidate: WindowId,
    deferred_window_observed: struct {
        window_id: WindowId,
        readiness: WindowReadiness,
        is_visible: bool,
        /// Meaningful only when ready.
        is_resizable: bool,
    },
    deferred_window_promotion_failed: WindowId,
    // The window is gone, so neither candidate queue can promote it.
    window_candidate_destroyed: WindowId,
    untrack_window_candidates_for_process: i32,
    track_app_launch_retry: ProcessRetry,
    app_launch_retry_timer_fired: i32,
    track_focus_retry: ProcessRetry,
    untrack_focus_retry: i32,
    focus_retry_observed: struct {
        process_id: i32,
        focused_window_id: WindowId,
        /// False when the app did not answer in time, as opposed to
        /// answering without a focused window.
        has_answered: bool = true,
    },
    // The shell found the process alive. A known PID with a new start time
    // was reused, so its previous process ended without a termination event.
    process_observed: ProcessIdentity,
    display_changed: struct {
        at_ms: TimestampMs,
        resettle_at_ms: TimestampMs,
    },
    display_resettle_timer_fired: TimestampMs,
    configure_layout_interaction: struct {
        split_mode: tiling_mod.SplitMode,
        insert_point: tiling_mod.InsertionPointPolicy,
        kind: tiling_mod.LayoutKind,
        insert_child: tiling_mod.InsertChild,
        split_ratio: f64,
    },
    observe_display_layouts: *const DisplayLayouts,
    toggle_split_mode,
    set_insert_point: tiling_mod.InsertionPointPolicy,
    focus_direction: struct {
        window_id: WindowId,
        direction: FocusDirection,
    },
    swap_direction: struct {
        window_id: WindowId,
        direction: FocusDirection,
    },
    set_window_mode: struct {
        window_id: WindowId,
        mode: window_mod.WindowMode,
    },
    toggle_window_fullscreen: struct {
        window_id: WindowId,
        observed_frame: ?window_mod.Window.Frame,
    },
    center_floating_window: struct {
        window_id: WindowId,
        observed_frame: window_mod.Window.Frame,
        display_frame: window_mod.Window.Frame,
    },
    window_frame_command_result: struct {
        leader_window_id: WindowId,
        window_id: WindowId,
        target_frame: window_mod.Window.Frame,
        should_save_float_frame: bool,
        succeeded: bool,
    },
    request_window_move: WindowMoveRequest,
    pointer_down: ?WindowId,
    pointer_dragged,
    pointer_geometry_reconcile_requested: WindowId,
    drag_preview_observed: struct {
        source_window_id: WindowId,
        target_window_id: ?WindowId,
        target_frame: ?window_mod.Window.Frame,
    },
    clear_drag_preview,
    pointer_up,
    menu_tracking_observed: struct {
        process_id: i32,
        is_open: bool,
    },
    process_terminated: i32,
    app_activated: i32,
    /// An activated app's focused window; 0 when it reported none.
    activation_focus_observed: struct {
        process_id: i32,
        window_id: WindowId,
    },
    request_retile_all_displays,
    request_retile_display: DisplayId,
    flush_retile_requests,
    request_cleanup_process: i32,
    request_offscreen_cleanup,
    /// An app's window list arrived for an off-screen cleanup.
    offscreen_window_list_observed: i32,
    clear_cleanup_requests,
    flush_cleanup_requests,
    rebuild_layout: *const LayoutRebuild,
    layout_command: struct {
        event: tiling_mod.Event,
        display_id: DisplayId,
    },
    geometry: geometry_mod.Event,
    layout: tiling_mod.Event,
};

pub const WindowCatalogRejectionReason = enum {
    catalog_full,
    invalid_tab_group,
    invalid_window,
    window_exists,
    window_missing,
    space_missing,
};

pub const Effect = union(enum) {
    /// The answer belongs to the active app; window 0 means it reported none.
    activation_focus_accepted: struct {
        process_id: i32,
        window_id: WindowId,
    },
    /// An earlier activation's answer arrived after a later activation.
    activation_focus_stale: struct {
        process_id: i32,
        active_process_id: ?i32,
    },
    workspace_switch_ready: WorkspaceSwitchEffect,
    window_catalog_rejected: struct {
        window_id: WindowId,
        reason: WindowCatalogRejectionReason,
    },
    // The window left the catalog. Release the shell's state keyed by its ID:
    // animation, AX element caches, queued writes.
    window_removed: struct {
        window_id: WindowId,
        process_id: i32,
    },
    workspace_transition_started: WorkspaceTransition,
    workspace_transition_settled: WorkspaceTransitionSettlement,
    apply_pending_focus: PendingFocus,
    window_focus_deferred: struct {
        observation: WindowFocusObservation,
        transition: WorkspaceTransition,
        pending_count: u8,
    },
    window_focus_accepted: struct {
        observation: WindowFocusObservation,
        transition: WorkspaceTransition,
    },
    follow_focus_deferred: struct {
        observation: FollowFocusObservation,
        transition: WorkspaceTransition,
    },
    follow_focus_ignored_inactive_app: FollowFocusObservation,
    /// Ask the candidate's app whether the window is ready.
    request_pending_role_readiness: WindowCandidate,
    pending_role_ready: ReadyWindowCandidate,
    pending_role_expired: WindowCandidate,
    deferred_window_ready: ReadyWindowCandidate,
    deferred_window_expired: struct {
        candidate: WindowCandidate,
        reason: DeferredWindowExpiryReason,
    },
    app_launch_retry_ready: i32,
    focus_retry_resolved: struct {
        process_id: i32,
        window_id: WindowId,
    },
    focus_retry_expired: i32,
    discovery_queue_full: DiscoveryQueue,
    // The process ended. Release shell state keyed by its PID.
    process_ended: i32,
    // The PID now names a new process. Release the old process's state, then
    // bring the new one up as a fresh launch.
    process_replaced: i32,
    process_table_full: ProcessIdentity,
    display_resettle_due,
    reconcile_displays,
    focus_window: FocusWindowEffect,
    windows_swapped: WindowSwapEffect,
    window_mode_changed: WindowModeEffect,
    fullscreen_changed: FullscreenEffect,
    center_window: CenterWindowEffect,
    window_moved: WindowMoveEffect,
    show_drag_preview: window_mod.Window.Frame,
    hide_drag_preview,
    pointer_drag_completed: PointerDragCompletion,
    cancel_mouse_focus,
    retile_requested: RetileRequest,
    cleanup_requested: CleanupRequest,
    clean_offscreen_windows: OffscreenCleanup,
    cleanup_request_overflow: i32,
    geometry: geometry_mod.Effect,
    layout: tiling_mod.Effect,
};

pub const max_effects = 7;

/// Reducer context. `model` is mutated in place: it is several hundred KiB, and
/// copying it in and out of every reduce dominated dispatch cost.
pub const Transition = struct {
    model: *Model,
    effects: [max_effects]Effect = undefined,
    effect_count: u8 = 0,

    pub fn addEffect(self: *Transition, effect: Effect) void {
        std.debug.assert(self.effect_count < self.effects.len);
        self.effects[self.effect_count] = effect;
        self.effect_count += 1;
    }
};
