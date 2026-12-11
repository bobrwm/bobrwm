//! State model and transition protocol.

const std = @import("std");
const geometry_mod = @import("../geometry.zig");
const topology_mod = @import("topology.zig");
const window_catalog_mod = @import("window_catalog.zig");
pub const swipe = @import("../swipe.zig");
const tiling_mod = @import("../tiling.zig");
const window_mod = @import("../window.zig");
const workspace_mod = @import("../workspace.zig");
pub const native_gesture = @import("../native_gesture.zig");

pub const max_managed_windows = window_catalog_mod.max_managed_windows;
pub const max_pending_focus_entries = 16;
pub const max_pending_window_candidates = 256;
pub const max_process_retries = 64;
pub const max_tracked_processes = 256;
pub const max_cleanup_processes = 16;
pub const max_spaces_per_display = topology_mod.max_spaces_per_display;
pub const max_workspace_focus_history = 32;
pub const max_pending_native_window_moves = 256;
pub const native_switch_timeout_ms: u64 = 3200;
/// Direct bridged Space switches apply in ~10ms; fall back to Dock swipe if
/// WindowServer has not landed within this window.
pub const native_direct_switch_timeout_ms: u64 = 500;
pub const native_direct_switch_fast_observe_ms: u64 = 10;
pub const native_direct_switch_fast_window_ms: u64 = 100;
pub const native_observation_delay_ms: u64 = 50;
pub const native_window_move_attempts_max: u8 = 3;
/// The Space moves land within tens of ms; past this something refused them.
pub const native_workspace_move_timeout_ms: u64 = 1000;
/// WindowServer applies Space moves within a few ms of the call, so a move
/// is observed at this pace for its first stretch, then at the slower pace
/// until its deadline.
pub const native_workspace_move_fast_observe_ms: u64 = 10;
pub const native_workspace_move_fast_window_ms: u64 = 100;
pub const native_workspace_move_slow_observe_ms: u64 = 100;
pub const workspace_transition_settle_ms: u64 = 400;
pub const display_event_debounce_ms: u64 = 50;

comptime {
    std.debug.assert(geometry_mod.max_entries >= max_managed_windows);
    std.debug.assert(tiling_mod.max_windows >= max_managed_windows);
    std.debug.assert(tiling_mod.max_layouts >= workspace_mod.max_displays * max_spaces_per_display);
}

pub const DisplayId = topology_mod.DisplayId;
pub const NativeSpaceId = topology_mod.NativeSpaceId;
pub const WorkspaceId = topology_mod.WorkspaceId;
pub const SpaceKey = topology_mod.SpaceKey;
pub const SpaceRef = topology_mod.SpaceRef;
pub const DisplayWorkspace = topology_mod.DisplayWorkspace;
pub const WorkspaceTopology = topology_mod.WorkspaceTopology;
pub const SpaceCatalog = topology_mod.SpaceCatalog;
pub const Space = topology_mod.Space;
pub const DisplayTopology = topology_mod.DisplayTopology;
pub const NativeTopology = topology_mod.NativeTopology;
pub const NativeTopologyInitialization = topology_mod.NativeTopologyInitialization;
pub const NativeDisplayObservation = topology_mod.NativeDisplayObservation;
pub const NativeTopologyObservation = topology_mod.NativeTopologyObservation;
pub const NativeTopologyMapping = topology_mod.NativeTopologyMapping;
pub const DisplayReconcileCause = topology_mod.DisplayReconcileCause;
pub const mapNativeTopology = topology_mod.mapNativeTopology;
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

/// Mission Control settings that break workspace numbering when they differ
/// from what BobrWM expects.
pub const SpacesSettings = struct {
    /// "Automatically rearrange Spaces based on most recent use".
    rearranges_automatically: bool,
    /// "Displays have separate Spaces" turned off.
    displays_share_spaces: bool,
};

pub const FollowFocusObservation = struct {
    process_id: i32,
    window_id: WindowId,
    leader_window_id: WindowId,
    source: FocusEventSource,
    target: SpaceRef,
    is_target_visible: bool,
    at_ms: TimestampMs,
    space_id: ?NativeSpaceId = null,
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

pub const SwitchRequest = struct {
    target: SpaceRef,
    /// The window the switch follows, focused once it lands.
    follow_window_id: ?WindowId = null,
    /// Bring the pointer into the focused window once the switch lands.
    land_pointer: bool = false,
};

pub const PendingSwitch = struct {
    request: SwitchRequest,
    epoch: Epoch,
    deadline_at_ms: TimestampMs,
    started_at_ms: TimestampMs = 0,
    has_retried: bool = false,
    is_direct: bool = false,
    phase: enum { waiting_for_idle, preparing, delivering, observing } = .waiting_for_idle,
    gesture: ?native_gesture.Delivery = null,
    /// The swipe as planned, kept after delivery to tell which Spaces lie on
    /// its path.
    plan: ?native_gesture.Plan = null,
};

pub const WorkspaceTransitionKind = enum {
    switch_workspace,
    move_workspace_to_display,
};

pub const WorkspaceTransitionCompletionReason = enum {
    focus_accepted,
    empty_workspace,
    native_space_changed,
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
    superseded,
    deadline_expired,
    native_switch_failed,
    target_unavailable,
    topology_reinitialized,
};

pub const WorkspaceTransitionSettlement = struct {
    transition: WorkspaceTransition,
    reason: WorkspaceTransitionSettlementReason,
    deferred_follow_focus: ?DeferredFollowFocus,
};

pub const PendingNativeWindowMove = struct {
    window_id: WindowId,
    source: SpaceRef,
    target: SpaceRef,
    epoch: Epoch,
    attempts_remaining: u8 = native_window_move_attempts_max,
    has_retried: bool = false,
};

pub const PendingNativeWindowMoves = struct {
    entries: [max_pending_native_window_moves]PendingNativeWindowMove = undefined,
    count: u16 = 0,

    pub fn items(self: *const PendingNativeWindowMoves) []const PendingNativeWindowMove {
        return self.entries[0..self.count];
    }

    pub fn get(self: *const PendingNativeWindowMoves, window_id: WindowId) ?PendingNativeWindowMove {
        const index = self.findIndex(window_id) orelse return null;
        return self.entries[index];
    }

    pub fn put(self: *PendingNativeWindowMoves, pending: PendingNativeWindowMove) bool {
        if (self.findIndex(pending.window_id)) |index| {
            self.entries[index] = pending;
            return true;
        }
        if (self.count == self.entries.len) return false;

        self.entries[self.count] = pending;
        self.count += 1;
        return true;
    }

    pub fn remove(self: *PendingNativeWindowMoves, window_id: WindowId) ?PendingNativeWindowMove {
        const index = self.findIndex(window_id) orelse return null;
        const removed = self.entries[index];
        self.count -= 1;
        self.entries[index] = self.entries[self.count];
        return removed;
    }

    fn findIndex(self: *const PendingNativeWindowMoves, window_id: WindowId) ?usize {
        for (self.items(), 0..) |pending, index| {
            if (pending.window_id == window_id) return index;
        }
        return null;
    }
};

/// A Space a workspace move step acts on.
pub const SpaceOperand = union(enum) {
    space: NativeSpaceId,
    /// The Space the move creates for an exchange.
    temporary,
};

pub const SpacePlacement = struct { space: SpaceOperand, anchor: SpaceOperand };

/// One step of a workspace move. The shell submits every step at once;
/// WindowServer applies them in order.
pub const SpaceMoveStep = union(enum) {
    /// Move a Space just before or after another, on that Space's display.
    move_before: SpacePlacement,
    move_after: SpacePlacement,
    move_to_end: struct { space: SpaceOperand, display_id: DisplayId },
    create_temporary: DisplayId,
    destroy_temporary,
};

pub const max_space_move_steps = 5;

/// Spaces whose windows the shell orders out after bobrwm moves a window or
/// a Space onto a hidden Space: WindowServer can keep drawing those windows.
pub const HiddenSpaces = struct {
    ids: [3]NativeSpaceId = undefined,
    count: u8 = 0,

    pub fn slice(self: *const HiddenSpaces) []const NativeSpaceId {
        return self.ids[0..self.count];
    }

    /// Adds the Space unless a display shows it or it is already listed.
    pub fn addIfHidden(self: *HiddenSpaces, topology: *const NativeTopology, space_id: NativeSpaceId) void {
        if (topology.isSpaceShown(space_id)) return;
        for (self.slice()) |id| {
            if (id == space_id) return;
        }
        std.debug.assert(self.count < self.ids.len);
        self.ids[self.count] = space_id;
        self.count += 1;
    }
};

/// Moves the source display's visible workspace to the target display by
/// moving its Space. Windows stay on their Spaces, so nothing is left behind
/// and a failed move cannot strand a window.
///
/// macOS shows a display's neighboring Space, without animating, when its
/// current Space moves away: the one before it, or after it when it was
/// first. The moving Space goes just before the target's visible Space,
/// which then steps away and back so the target display falls back to it.
pub const PendingNativeWorkspaceMove = struct {
    /// The moving workspace, on the source display's visible Space.
    source: SpaceRef,
    /// The displaced workspace, on the target display's visible Space.
    target: SpaceRef,
    /// The workspace the source display must show afterwards when the move
    /// chooses it: an empty workspace, or the displaced one when the displays
    /// trade. Null when macOS falls back to the source display's neighbor.
    backfill: ?SpaceRef = null,
    steps: [max_space_move_steps]SpaceMoveStep = undefined,
    step_count: u8 = 0,
    epoch: Epoch = 0,
    started_at_ms: TimestampMs = 0,
    deadline_at_ms: TimestampMs = 0,
    has_started: bool = false,
    /// When the shell next reads the topology. Set only while the move waits
    /// for it to land.
    observe_at_ms: ?TimestampMs = null,

    pub fn stepList(self: *const PendingNativeWorkspaceMove) []const SpaceMoveStep {
        return self.steps[0..self.step_count];
    }

    pub fn addStep(self: *PendingNativeWorkspaceMove, step: SpaceMoveStep) void {
        std.debug.assert(self.step_count < self.steps.len);
        self.steps[self.step_count] = step;
        self.step_count += 1;
    }

    /// The source display's only workspace leaves and no empty workspace can
    /// take its place, so the displaced workspace takes the source display.
    pub fn isExchange(self: PendingNativeWorkspaceMove) bool {
        const backfill = self.backfill orelse return false;
        return backfill.key.eql(self.target.key);
    }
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

pub const NativeWindowMoveRequest = struct {
    window_id: WindowId,
    source: SpaceRef,
    target: SpaceRef,
    /// Set when the user may be on the window: one just launched or switched
    /// to, sent to its app rule's workspace. The display follows it when its
    /// app is active, as of this time.
    follow_at_ms: ?TimestampMs = null,
};

pub const WindowPlacementReason = enum {
    /// Windows out of sight cannot be managed until their Space is shown,
    /// but can already be put on their app rule's Space.
    startup,
    settled,
    topology_changed,
    /// macOS piled the windows of a display that came or went onto other
    /// Spaces; they go back.
    display_changed,
};

pub const WindowPlacementObservation = struct {
    window_id: WindowId,
    space_id: ?NativeSpaceId,
    rule_workspace_id: ?WorkspaceId = null,
    is_on_screen: bool = false,
    reason: WindowPlacementReason,
};

/// The reducer decides which workspace takes the window.
pub const NewWindowAdoption = struct {
    window_id: WindowId,
    process_id: i32,
    frame: window_mod.Window.Frame,
    mode: window_mod.WindowMode,
    native_space: SpaceRef,
    rule_workspace_id: ?WorkspaceId,
    at_ms: TimestampMs,
};

pub const NativeWindowPlacement = struct {
    window_id: WindowId,
    target: SpaceRef,
};

pub const NativeWindowMoveObservation = enum {
    confirmed,
    pending,
    window_missing,
    ownership_changed,
};

pub const DeferredWindowExpiryReason = enum {
    role_pending,
    off_screen,
    unsettled_bounds,
};

pub const WorkspaceSwitchEffect = struct {
    target: SpaceRef,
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
    should_move_native: bool,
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

pub const ObservationTimer = struct {
    epoch: Epoch,
    due_at_ms: TimestampMs,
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
    native_topology: NativeTopology = .{},
    pending_switch: ?PendingSwitch = null,
    queued_switch: ?SwitchRequest = null,
    observation_timer: ?ObservationTimer = null,
    workspace_transition: ?WorkspaceTransition = null,
    pending_native_window_moves: PendingNativeWindowMoves = .{},
    pending_native_workspace_move: ?PendingNativeWorkspaceMove = null,
    pending_focus: PendingFocusQueue = .{},
    deferred_follow_focus: ?DeferredFollowFocus = null,
    pending_role_windows: WindowCandidates = .{},
    deferred_window_candidates: WindowCandidates = .{},
    app_launch_retries: ProcessRetries = .{},
    focus_retries: ProcessRetries = .{},
    processes: ProcessTable = .{},
    display_resettle_due_at_ms: ?TimestampMs = null,
    display_resettle_cause: DisplayReconcileCause = .display_change,
    bsp_split_mode: tiling_mod.SplitMode = .auto,
    bsp_insert_point: tiling_mod.InsertionPointPolicy = .focused,
    layout_kind: tiling_mod.LayoutKind = .bsp,
    layout_insert_child: tiling_mod.InsertChild = .second,
    layout_split_ratio: f64 = 0.5,
    display_layouts: DisplayLayouts = .{},
    pointer_drag: PointerDragState = .{},
    drag_preview: DragPreviewState = .{},
    menu_tracking: ?MenuTracking = null,
    /// Null until first read.
    spaces_settings: ?SpacesSettings = null,
    /// The app macOS last reported activated; null until the first report.
    active_process_id: ?i32 = null,
    swipe: swipe.State = .{},
    retile_request: RetileRequest = .{},
    cleanup_request: CleanupRequest = .{},
    last_display_change_at_ms: ?TimestampMs = null,
    next_epoch: Epoch = 1,

    pub fn isNativeSwitchPending(self: *const Model) bool {
        return self.pending_switch != null;
    }

    pub fn hasScheduledObservation(self: *const Model) bool {
        return self.observation_timer != null;
    }

    pub fn isWorkspaceTransitionActive(self: *const Model) bool {
        return self.workspace_transition != null;
    }

    pub fn hasPendingNativeWindowMoves(self: *const Model) bool {
        return self.pending_native_window_moves.count > 0;
    }

    pub fn pendingNativeWindowMove(self: *const Model, window_id: WindowId) ?PendingNativeWindowMove {
        return self.pending_native_window_moves.get(window_id);
    }

    pub fn pendingNativeWorkspaceMove(self: *const Model) ?PendingNativeWorkspaceMove {
        return self.pending_native_workspace_move;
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

    /// The pending workspace move's next check, once it is due.
    pub fn dueNativeWorkspaceMoveObservation(self: *const Model, at_ms: TimestampMs) ?ObservationTimer {
        const timer = self.nativeWorkspaceMoveObservation() orelse return null;
        if (at_ms < timer.due_at_ms) return null;
        return timer;
    }

    pub fn nativeWorkspaceMoveObservation(self: *const Model) ?ObservationTimer {
        const pending = self.pending_native_workspace_move orelse return null;
        const due_at_ms = pending.observe_at_ms orelse return null;
        return .{ .epoch = pending.epoch, .due_at_ms = due_at_ms };
    }

    pub fn dueObservation(self: *const Model, at_ms: TimestampMs) ?ObservationTimer {
        const timer = self.observation_timer orelse return null;
        if (at_ms < timer.due_at_ms) return null;
        return timer;
    }

    pub fn observedWorkspace(self: *const Model, display_id: DisplayId) ?WorkspaceId {
        return self.native_topology.observedWorkspace(display_id);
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
        const leader_window_id = self.windowTabLeader(window_id);
        for (self.windows.items()) |managed_window| {
            if (managed_window.tab_leader_window_id != leader_window_id) continue;
            if (!managed_window.is_suppressed) return managed_window.window_id;
        }
        return window_id;
    }

    /// Return whether a managed tab is hidden behind its active member.
    pub fn isWindowTabSuppressed(self: *const Model, window_id: WindowId) bool {
        const managed_window = self.window(window_id) orelse return false;
        return managed_window.is_suppressed;
    }

    /// Snapshot the reducer-owned group containing a managed window.
    /// Being off screen means gone only for a window with a layout slot on a
    /// Space the latest settled topology shows: apps list only windows on
    /// shown Spaces, background tabs are off screen by design, and a window
    /// in flight is off screen on its way.
    pub fn isOffscreenCleanupCandidate(self: *const Model, window_id: WindowId) bool {
        const candidate = self.window(window_id) orelse return false;
        if (candidate.tab_leader_window_id != candidate.window_id) return false;
        if (self.windowTabGroup(window_id) != null) return false;
        if (!self.native_topology.isSpaceShown(candidate.space_key.id)) return false;
        if (self.observation_timer != null) return false;
        if (self.pending_switch != null or self.pending_native_workspace_move != null) return false;
        return self.pendingNativeWindowMove(window_id) == null;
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
        for (self.windows.items()) |managed_window| {
            if (managed_window.tab_leader_window_id != managed_window.window_id) continue;
            var has_member = false;
            for (self.windows.items()) |candidate| {
                if (candidate.window_id == managed_window.window_id) continue;
                if (candidate.tab_leader_window_id != managed_window.window_id) continue;
                has_member = true;
                break;
            }
            if (!has_member) continue;
            window_ids[count] = managed_window.window_id;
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

    /// Returns the tab-group leaders that own workspace and layout slots.
    pub fn workspaceWindowIds(
        self: *const Model,
        space_key: SpaceKey,
        window_ids: *[max_managed_windows]WindowId,
    ) []const WindowId {
        var count: usize = 0;
        for (self.windows.items()) |managed_window| {
            if (!managed_window.space_key.eql(space_key)) continue;
            if (managed_window.tab_leader_window_id != managed_window.window_id) continue;

            window_ids[count] = managed_window.window_id;
            count += 1;
        }
        return window_ids[0..count];
    }

    /// Return each process with a managed window in the logical workspace once.
    pub fn workspaceProcessIds(
        self: *const Model,
        workspace_id: WorkspaceId,
        process_ids: *[max_managed_windows]i32,
    ) []const i32 {
        std.debug.assert(workspace_id > 0 and workspace_id <= max_spaces_per_display);

        var count: usize = 0;
        for (self.windows.items()) |managed_window| {
            if (managed_window.is_suppressed) continue;
            const space_ref = self.space(managed_window.space_key) orelse continue;
            if (space_ref.workspace_id != workspace_id) continue;

            var already_present = false;
            for (process_ids[0..count]) |process_id| {
                if (process_id == managed_window.process_id) {
                    already_present = true;
                    break;
                }
            }
            if (already_present) continue;

            process_ids[count] = managed_window.process_id;
            count += 1;
        }
        return process_ids[0..count];
    }

    pub fn desiredWorkspace(self: *const Model, display_id: DisplayId) ?WorkspaceId {
        if (self.queued_switch) |queued| {
            if (queued.target.display_id == display_id) return queued.target.workspace_id;
        }
        if (self.pending_switch) |pending| {
            if (pending.request.target.display_id == display_id) return pending.request.target.workspace_id;
        }
        return self.activeWorkspace(display_id);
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
    detach_window_tab: WindowTabDetachment,
    record_workspace_focus: struct {
        workspace_id: WorkspaceId,
        window_id: WindowId,
    },
    replace_workspace_topology: WorkspaceTopology,
    focus_display: DisplayId,
    activate_workspace: struct {
        display_id: DisplayId,
        workspace_id: WorkspaceId,
    },
    initialize_native_topology: NativeTopologyInitialization,
    request_native_switch: struct {
        target: SpaceRef,
        at_ms: TimestampMs,
        land_pointer: bool = false,
    },
    request_workspace_switch: struct {
        target: SpaceRef,
        at_ms: TimestampMs,
        /// The shell's choice, so the reducer never reads the cursor or config.
        land_pointer: bool = false,
    },
    native_space_changed: TimestampMs,
    observation_timer_fired: struct {
        epoch: Epoch,
        at_ms: TimestampMs,
    },
    native_topology_observed: struct {
        topology: *const NativeTopology,
        epoch: Epoch,
        at_ms: TimestampMs,
        is_animating: ?bool = null,
    },
    native_direct_switch_dispatched: struct { epoch: Epoch, at_ms: TimestampMs },
    native_gesture_prepared: struct { epoch: Epoch, plan: native_gesture.Plan, at_ms: TimestampMs },
    native_gesture_posted: struct { epoch: Epoch, phase: native_gesture.Phase, succeeded: bool, at_ms: TimestampMs },
    native_gesture_timer_fired: struct { epoch: Epoch, at_ms: TimestampMs },
    native_topology_unavailable: struct {
        epoch: Epoch,
        at_ms: TimestampMs,
    },
    native_switch_effect_failed: struct {
        epoch: Epoch,
        at_ms: TimestampMs,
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
    track_native_window_move: NativeWindowMoveRequest,
    window_placement_observed: WindowPlacementObservation,
    adopt_new_window: NewWindowAdoption,
    window_offscreen_observed: WindowId,
    cancel_native_window_move: WindowId,
    native_window_move_observed: struct {
        window_id: WindowId,
        epoch: Epoch,
        observation: NativeWindowMoveObservation,
    },
    native_window_move_rollback_result: struct {
        window_id: WindowId,
        epoch: Epoch,
        succeeded: bool,
    },
    /// Moves the focused display's workspace; rejected while another
    /// workspace operation is in flight.
    request_native_workspace_move: struct {
        command: WorkspaceMoveCommand,
        at_ms: TimestampMs,
    },
    native_workspace_move_started: struct {
        epoch: Epoch,
        /// False when the shell could not submit every step.
        succeeded: bool,
        at_ms: TimestampMs,
    },
    native_workspace_move_observed: struct {
        epoch: Epoch,
        /// Null when WindowServer's topology could not be read or mapped.
        topology: ?*const NativeTopology,
        at_ms: TimestampMs,
    },
    display_reconcile_unavailable: struct {
        at_ms: TimestampMs,
        cause: DisplayReconcileCause,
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
    spaces_settings_observed: SpacesSettings,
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

pub const SwitchFailureReason = enum {
    effect_failed,
    observation_unavailable,
    unexpected_space,
    animation_timeout,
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
    /// A Mission Control setting changed or was read for the first time.
    spaces_settings_changed: SpacesSettings,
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
    cancel_native_gesture: native_gesture.Direction,
    post_native_gesture: struct { epoch: Epoch, phase: native_gesture.Phase, direction: native_gesture.Direction, velocity: f64 },
    schedule_native_gesture: Epoch,
    switch_native_space: struct {
        request: SwitchRequest,
        epoch: Epoch,
        /// Ordinary Space currently shown on the target display when a direct
        /// bridged switch is eligible; null on retries or native fullscreen
        /// Spaces so the shell falls back to synthetic Dock gestures.
        direct_source_space_id: ?NativeSpaceId = null,
    },
    observe_native_topology: Epoch,
    native_switch_completed: struct {
        space: SpaceRef,
        epoch: Epoch,
    },
    native_switch_failed: struct {
        request: SwitchRequest,
        epoch: Epoch,
        reason: SwitchFailureReason,
        actual: ?SpaceRef,
    },
    native_topology_changed,
    native_switch_rejected: SpaceRef,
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
    move_native_window: PendingNativeWindowMove,
    retry_native_window_move: PendingNativeWindowMove,
    rollback_native_window_move: PendingNativeWindowMove,
    native_window_move_confirmed: PendingNativeWindowMove,
    native_window_move_cancelled: PendingNativeWindowMove,
    native_window_move_rolled_back: PendingNativeWindowMove,
    native_window_move_rollback_deferred: PendingNativeWindowMove,
    native_window_move_rejected: NativeWindowMoveRequest,
    move_native_workspace_spaces: PendingNativeWorkspaceMove,
    native_workspace_move_completed: PendingNativeWorkspaceMove,
    hide_native_spaces: HiddenSpaces,
    /// Untracked: no workspace owns the window's Space, so a failed move
    /// has nothing to roll back to. Adoption finds the window wherever it
    /// ends up.
    place_native_window: NativeWindowPlacement,
    focus_followed_window: struct {
        process_id: i32,
        window_id: WindowId,
    },
    /// The topology did not land as planned; the topology poll reconciles
    /// whatever WindowServer ended up with.
    native_workspace_move_failed: PendingNativeWorkspaceMove,
    native_workspace_move_rejected: struct {
        target: DisplayChoice,
        source_display_id: ?DisplayId,
    },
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
    follow_focus_ignored_during_native_switch: struct {
        observation: FollowFocusObservation,
        pending_target: SpaceRef,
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
        // `effects` is a fixed stack array, so exceeding it would be an
        // out-of-bounds write. A debug-only assert leaves that undefined in
        // ReleaseFast; panic in every mode instead so a reducer that grows
        // past the capacity fails loudly rather than corrupting the stack.
        if (self.effect_count >= self.effects.len) {
            @panic("transition effect capacity exceeded");
        }
        self.effects[self.effect_count] = effect;
        self.effect_count += 1;
    }
};
