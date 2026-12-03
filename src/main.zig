const std = @import("std");
const posix = std.posix;
const logging = @import("logging.zig");
const log_options = @import("log_options.zig");
const c = @import("c");
const cg_extra = @import("cg_extra");
const objc = @import("objc");
const shim = @import("shim_api.zig");
const skylight = @import("skylight.zig");
const state_mod = @import("state.zig");
const event_mod = @import("event.zig");
const window_mod = @import("window.zig");
const workspace_mod = @import("workspace.zig");
const tiling = @import("tiling.zig");
const ipc = @import("ipc.zig");
const ipc_transport = @import("ipc_transport.zig");
const signal_transport = @import("signal_transport.zig");
const config_watch = @import("config_watch.zig");
const tab_detect = @import("tabgroup/detect.zig");
const config_mod = @import("config.zig");
const config_load = @import("config_load.zig");
const dim = @import("dim.zig");
const statusbar = @import("statusbar.zig");
const tile_preview = @import("tile_preview.zig");
const ax_observer = @import("ax_observer.zig");
const osutil = @import("osutil.zig");
const loginitem = @import("loginitem.zig");
const objc_classes = @import("objc_classes.zig");
const animation_mod = @import("animation.zig");
const niri_scroll = @import("niri_scroll.zig");
const multitouch = @import("multitouch.zig");
const display_link = @import("display_link.zig");
const ax_mod = @import("ax.zig");
const app_queue = @import("app_queue.zig");
const app_windows = @import("app_windows.zig");
const ax_writer = @import("ax_writer.zig");
const focus_query = @import("focus_query.zig");
const geometry_mod = @import("geometry.zig");
const spsc_queue = @import("spsc_queue.zig");
const trace = @import("trace.zig");
const watchdog = @import("watchdog.zig");
const focus_follows_mouse = @import("focus_follows_mouse.zig");
const window_readiness = @import("window_readiness.zig");
const window_server = @import("window_server.zig");
const spaces_settings = @import("spaces_settings.zig");

extern fn _AXUIElementGetWindow(element: c.AXUIElementRef, wid: *u32) c.AXError;

/// Monotonic wall clock in nanoseconds. Re-exported from osutil so existing
/// `nanoTimestamp()` call sites in this file keep working unchanged.
const nanoTimestamp = osutil.nanoTimestamp;

const NSPoint = extern struct {
    x: f64,
    y: f64,
};

const NSSize = extern struct {
    width: f64,
    height: f64,
};

const NSRect = extern struct {
    origin: NSPoint,
    size: NSSize,
};

pub const std_options = std.Options{
    .log_level = log_options.level,
    .logFn = logging.logFn,
};

const log = std.log.scoped(.bobrwm);

const EventQueue = spsc_queue.Queue(event_mod.Event, 1024);
// One cleanup pass can queue a window_removed for every managed window while
// an effect handler runs. Those wait in their own small slots so the queue of
// full-size effects stays short.
const StateEffectQueue = spsc_queue.Queue(state_mod.Effect, 64);
const WindowRemoval = @FieldType(state_mod.Effect, "window_removed");
const WindowRemovalQueue = spsc_queue.Queue(WindowRemoval, state_mod.max_managed_windows + 64);

/// Poll cadence for windows that are waiting on role readiness or visibility.
const role_poll_interval_ms: u64 = 100;
/// Retry budget for deferred candidates before they are dropped or fall back.
/// Electron-family apps can take multiple seconds before publishing stable AX roles.
const role_poll_attempts_max: u8 = 50;
/// Launch retry budget to re-run discovery after app startup settles.
const app_launch_retry_attempts_max: u8 = 10;
/// Focus query retry budget. Electron apps (Discord) can report no AX
/// focused window for several hundred milliseconds after activation;
/// 10 attempts at the 100ms role-poll cadence covers that window.
const focus_retry_attempts_max: u8 = 10;
/// An app can leave AX unanswered for many seconds while it launches. One
/// that never reports a launch is never observed, so a resolved retry is
/// what adopts its window. Unanswered queries run back to back at the 250ms
/// query timeout, so 120 wait ~30s before giving up on a hung app.
const focus_retry_unanswered_max: u8 = 120;
const mouse_focus_handoff_ns: i64 = 40 * std.time.ns_per_ms;
const mouse_focus_confirmation_ns: i64 = std.time.ns_per_s;
/// Quiet period after the last display notification before the trailing
/// reconcile runs. macOS emits a burst of display_changed events while a
/// hotplug/wake arrangement settles; the leading-edge debounce can land us on
/// an intermediate topology, so a reconcile this long after the final event
/// converges on the settled arrangement.
const display_settle_delay_ms: u64 = 250;
/// WindowServer lists a created or destroyed Space within ~5ms; past this
/// the change is treated as failed.
const native_space_capacity_settle_ms: u64 = 500;
/// After a failed change, so a Space that WindowServer creates but never
/// lists cannot pile up more on every retry.
const native_space_capacity_retry_ms: u64 = 2000;
/// Startup's wait between capacity steps.
const native_space_capacity_poll_delay_us: c_uint = 25_000;
const native_space_topology_poll_interval_ms: u64 = 1000;
/// Termination notifications can be lost; a missed one keeps a dead app's
/// windows and observer until this sweep.
const process_sweep_interval_ms: u64 = 60_000;
const DisplayInfo = struct {
    id: u32,
    /// Stable per-display identity (CGDisplayCreateUUIDFromDisplayID) used to
    /// re-match a monitor across sleep/wake and unplug/replug, when macOS may
    /// hand it a different `id`. Null only for the synthetic fallback display.
    uuid: ?[16]u8,
    visible: shim.bw_frame,
    full: shim.bw_frame,
    is_primary: bool,
    settings: config_mod.DisplaySettings,
};

const WindowReadiness = state_mod.WindowReadiness;

const FocusEventSource = state_mod.FocusEventSource;

const WorkspaceTraversalDirection = enum {
    previous,
    next,
};

const HotkeyEvent = struct {
    kind: u8,
    arg: u32,
};

const HotkeyDispatch = union(enum) {
    emit: HotkeyEvent,
    pass_through,
};

const WorkspaceTransitionCompletionReason = state_mod.WorkspaceTransitionCompletionReason;

fn nsString(str: [*:0]const u8) objc.Object {
    const NSString = objc.getClass("NSString") orelse
        @panic("NSString class not found");
    return NSString.msgSend(objc.Object, "stringWithUTF8String:", .{str});
}

// AX attribute strings and window-frame plumbing live in ax.zig; aliases
// keep the many existing call sites unchanged.
const AxStrings = ax_mod.AxStrings;

fn displayIndexById(display_id: u32) ?usize {
    for (g_displays[0..g_display_count], 0..) |display, i| {
        if (display.id == display_id) return i;
    }
    return null;
}

/// Resolve a display UUID snapshot to the present display's numeric id.
/// Returns null for a null snapshot or when the monitor is no longer attached.
fn displayIdForUuid(uuid_opt: ?[16]u8) ?u32 {
    const uuid = uuid_opt orelse return null;
    for (g_displays[0..g_display_count]) |display| {
        const display_uuid = display.uuid orelse continue;
        if (std.mem.eql(u8, &display_uuid, &uuid)) return display.id;
    }
    return null;
}

fn primaryDisplayId() u32 {
    std.debug.assert(g_display_count > 0);
    for (g_displays[0..g_display_count]) |display| {
        if (display.is_primary) return display.id;
    }
    return g_displays[0].id;
}

fn displayTopologyComesBefore(left: DisplayInfo, right: DisplayInfo) bool {
    if (left.is_primary != right.is_primary) return left.is_primary;

    if (left.uuid) |left_uuid| {
        const right_uuid = right.uuid orelse return true;
        for (left_uuid, right_uuid) |left_byte, right_byte| {
            if (left_byte == right_byte) continue;
            return left_byte < right_byte;
        }
    } else if (right.uuid != null) {
        return false;
    }

    return left.id < right.id;
}

fn stableDisplayIndices() [workspace_mod.max_displays]usize {
    var indices: [workspace_mod.max_displays]usize = undefined;
    for (0..g_display_count) |index| indices[index] = index;

    var index: usize = 1;
    while (index < g_display_count) : (index += 1) {
        const candidate = indices[index];
        var insertion_index = index;
        while (insertion_index > 0 and displayTopologyComesBefore(
            g_displays[candidate],
            g_displays[indices[insertion_index - 1]],
        )) : (insertion_index -= 1) {
            indices[insertion_index] = indices[insertion_index - 1];
        }
        indices[insertion_index] = candidate;
    }

    return indices;
}

fn activeWorkspaceIdForDisplay(display_id: u32) u8 {
    return g_state.activeWorkspace(display_id) orelse unreachable;
}

fn spaceForWorkspace(display_id: u32, workspace_id: u8) ?state_mod.SpaceRef {
    return g_state.spaceForWorkspace(display_id, workspace_id);
}

fn managedWindowSpace(window_id: u32) ?state_mod.SpaceRef {
    const managed = g_state.window(window_id) orelse return null;
    return g_state.space(managed.space_key);
}

fn managedWindow(window_id: u32) ?window_mod.Window {
    return g_state.windowSnapshot(window_id);
}

fn updateManagedWindow(window: window_mod.Window) bool {
    if (g_state.window(window.wid) == null) return false;
    dispatchStateEvent(.{ .update_window = .{ .window = window } });
    const updated = g_state.windowSnapshot(window.wid) orelse return false;
    return std.meta.eql(updated, window);
}

fn spaceForCommand(_: u32, workspace_id: u8) ?state_mod.SpaceRef {
    return g_state.logicalWorkspace(workspace_id);
}

const WorkspaceWindowSnapshot = struct {
    window_ids: [state_mod.max_managed_windows]u32 = undefined,
    count: usize = 0,

    fn items(self: *const WorkspaceWindowSnapshot) []const u32 {
        return self.window_ids[0..self.count];
    }
};

fn workspaceWindows(space: state_mod.SpaceRef) WorkspaceWindowSnapshot {
    var snapshot: WorkspaceWindowSnapshot = .{};
    snapshot.count = g_state.workspaceWindowIds(space.key, &snapshot.window_ids).len;
    return snapshot;
}

fn activeWorkspace() state_mod.SpaceRef {
    const workspace_id = activeWorkspaceIdForDisplay(focusedDisplayId());
    return spaceForWorkspace(focusedDisplayId(), workspace_id) orelse unreachable;
}

fn focusedWorkspaceWindow(space: state_mod.SpaceRef) ?u32 {
    return g_state.focusedWorkspaceWindow(space.workspace_id);
}

fn recordWorkspaceFocus(space: state_mod.SpaceRef, wid: u32) void {
    dispatchStateEvent(.{ .record_workspace_focus = .{
        .workspace_id = space.workspace_id,
        .window_id = wid,
    } });
}

fn nativeStateNowMs() state_mod.TimestampMs {
    const seconds = c.CFAbsoluteTimeGetCurrent();
    if (seconds <= 0) return 0;
    return @intFromFloat(seconds * std.time.ms_per_s);
}

fn nativeSwitchPending() bool {
    return g_state.isNativeSwitchPending();
}

fn workspaceTraversalDirectionFromAction(action: u8) ?WorkspaceTraversalDirection {
    if (action == shim.BW_HK_FOCUS_PREVIOUS_WORKSPACE) return .previous;
    if (action == shim.BW_HK_FOCUS_NEXT_WORKSPACE) return .next;
    return null;
}

fn adjacentWorkspaceId(direction: WorkspaceTraversalDirection) ?u8 {
    const focused_display_id = focusedDisplayId();
    const workspace_count = workspaceCount();
    std.debug.assert(workspace_count > 0);
    std.debug.assert(workspace_count <= workspace_mod.max_workspaces);

    const base_id = g_state.desiredWorkspace(focused_display_id) orelse activeWorkspaceIdForDisplay(focused_display_id);
    std.debug.assert(base_id > 0 and base_id <= workspace_count);

    return switch (direction) {
        .previous => if (base_id > 1) base_id - 1 else null,
        .next => if (base_id < workspace_count) base_id + 1 else null,
    };
}

fn switchAdjacentWorkspace(direction: WorkspaceTraversalDirection) void {
    _ = switchAdjacentWorkspaceHandled(direction);
}

fn switchAdjacentWorkspaceHandled(direction: WorkspaceTraversalDirection) bool {
    const target_id = adjacentWorkspaceId(direction) orelse return false;
    switchWorkspace(target_id);
    return true;
}

fn dispatchForHotkeyBinding(binding: shim.bw_keybind) HotkeyDispatch {
    if (workspaceTraversalDirectionFromAction(binding.action)) |direction| {
        _ = adjacentWorkspaceId(direction) orelse {
            const display_id = focusedDisplayId();
            log.debug("workspace traversal keyboard boundary direction={s} disposition=pass_through display={d} observed={?d} desired={?d} pending_epoch={?d} queued={?d}", .{
                @tagName(direction),
                display_id,
                g_state.observedWorkspace(display_id),
                g_state.desiredWorkspace(display_id),
                if (g_state.pending_switch) |pending| pending.epoch else null,
                if (g_state.queued_switch) |queued| queued.target.workspace_id else null,
            });
            return .pass_through;
        };
        return .{ .emit = .{ .kind = binding.action, .arg = 0 } };
    }

    return .{ .emit = .{ .kind = binding.action, .arg = binding.arg } };
}

fn spaceVisible(space: state_mod.SpaceRef) bool {
    const display = g_state.native_topology.findDisplay(space.display_id) orelse return false;
    return display.observed_space_id == space.key.id;
}

/// A managed window is "visible" for borders/dimming when it is on a visible
/// workspace and is not a suppressed tab member. Shared predicate so the
/// borders and dimming snapshots stay in agreement about what is on screen.
fn isVisibleManaged(win: *const window_mod.Window) bool {
    if (g_state.isWindowTabSuppressed(win.wid)) return false;
    const space = managedWindowSpace(win.wid) orelse return false;
    return spaceVisible(space);
}

/// Dim every visible managed window except the focused one with black overlay
/// panels. Callers must gate on `dim.enabled`. Uses the model's accepted frames
/// directly (no WindowServer round-trip), except for animating windows, whose
/// accepted frame is already the animation's target.
const CornerRadiusEntry = struct {
    wid: u32 = 0,
    radius: f64 = dim.default_corner_radius,
};

var g_corner_radius_cache: [64]CornerRadiusEntry = @splat(.{});
var g_corner_radius_next: usize = 0;

fn cachedCornerRadius(wid: u32) ?f64 {
    if (wid == 0) return null;
    for (g_corner_radius_cache) |entry| {
        if (entry.wid == wid) return entry.radius;
    }
    return null;
}

fn cacheCornerRadius(wid: u32, radius: f64) void {
    if (wid == 0) return;
    for (&g_corner_radius_cache) |*entry| {
        if (entry.wid == wid) {
            entry.radius = radius;
            return;
        }
    }
    g_corner_radius_cache[g_corner_radius_next] = .{ .wid = wid, .radius = radius };
    g_corner_radius_next = (g_corner_radius_next + 1) % g_corner_radius_cache.len;
}

fn evictCornerRadius(wid: u32) void {
    for (&g_corner_radius_cache) |*entry| {
        if (entry.wid == wid) entry.* = .{};
    }
}

fn populateMissingCornerRadii(entries: []dim.Entry) void {
    const sky = &(g_sky orelse return);
    var missing_wids: [64]u32 = undefined;
    var missing_indices: [64]usize = undefined;
    var missing_count: usize = 0;

    for (entries, 0..) |entry, idx| {
        if (cachedCornerRadius(entry.wid) != null) continue;
        if (missing_count >= missing_wids.len) break;
        missing_wids[missing_count] = entry.wid;
        missing_indices[missing_count] = idx;
        missing_count += 1;
    }
    if (missing_count == 0) return;

    var queried: [64]?f64 = undefined;
    sky.queryWindowCornerRadii(missing_wids[0..missing_count], queried[0..missing_count]);
    for (0..missing_count) |i| {
        const radius = queried[i] orelse dim.default_corner_radius;
        cacheCornerRadius(missing_wids[i], radius);
        entries[missing_indices[i]].corner_radius = radius;
    }
}

fn pushDimSnapshot() void {
    const span = trace.begin("dim snapshot");
    defer _ = span.endIfSlow();

    // Precondition: callers gate on dim.enabled, so the disabled feature never
    // reaches the window-scan loops below. Assert rather than early-return so
    // the invariant is documented and compiles out in release builds.
    std.debug.assert(dim.enabled);
    g_dim_dirty = false;

    // Transitioning displays were already cleared by hideTransitioningDim, so
    // with nothing else on screen the window-list copy would buy nothing.
    if (!hasSettledDisplay()) return;

    // An overlay is placed over the window's accepted frame, so a stale entry
    // that is not on screen — a stale native-tab id, a window an app closed to
    // background — darkens whatever sits underneath it instead. One entry
    // holding a display-sized frame blacks out the display.
    const on_screen = OnScreenWindows.snapshot();

    var entries: [256]dim.Entry = undefined;
    var n: usize = 0;
    for (g_state.windows.items()) |managed_window| {
        const win = managed_window.snapshot();
        if (n >= entries.len) break;
        if (!isVisibleManaged(&win)) continue;
        if (!on_screen.contains(win.wid)) continue;
        const space = managedWindowSpace(win.wid) orelse continue;
        if (isDisplayInTransition(space.display_id)) continue;
        const frame = g_animator.displayedFrame(win.wid) orelse win.frame;
        entries[n] = .{
            .wid = win.wid,
            .pid = win.pid,
            .display_id = space.display_id,
            .x = frame.x,
            .y = frame.y,
            .w = frame.width,
            .h = frame.height,
            .corner_radius = cachedCornerRadius(win.wid) orelse dim.default_corner_radius,
        };
        n += 1;
    }

    // Batch-resolve any cache misses in a single SLSWindowQueryWindows call
    // instead of issuing per-window WindowServer IPC on the main thread.
    populateMissingCornerRadii(entries[0..n]);

    // Keep the focused window of every display's visible workspace bright, not
    // just the single globally-focused one, so a multi-display active window
    // is not dimmed.
    var focused: [g_displays.len]u32 = undefined;
    var fn_count: usize = 0;
    for (0..g_display_count) |slot| {
        const ws_id = activeWorkspaceIdForDisplay(g_displays[slot].id);
        const ws = spaceForWorkspace(g_displays[slot].id, ws_id) orelse continue;
        const wid = focusedWorkspaceWindow(ws) orelse continue;
        // Workspace focus records the tab-group leader, but the window on
        // screen (and in `entries`) is the group's active tab. Resolve so a
        // focused non-leader tab is exempted instead of dimmed.
        focused[fn_count] = g_state.windowTabActive(wid);
        fn_count += 1;
    }

    dim.apply(focused[0..fn_count], g_state.active_process_id orelse 0, entries[0..n]);
}

/// A display whose visible Space is being replaced still reports the outgoing
/// Space while WindowServer slides the incoming one in, so overlays there
/// would cover the wrong windows. Keyed on the native operations rather than
/// the workspace transition, which also covers re-focusing the current
/// workspace and lingers through focus acceptance and the settle tail.
fn isDisplayInTransition(display_id: u32) bool {
    if (g_state.pending_switch) |pending| {
        if (pending.request.target.display_id == display_id) return true;
    }
    const move = g_state.pendingNativeWorkspaceMove() orelse return false;
    return move.source.display_id == display_id or move.target.display_id == display_id;
}

fn hasSettledDisplay() bool {
    for (g_displays[0..g_display_count]) |display| {
        if (!isDisplayInTransition(display.id)) return true;
    }
    return false;
}

fn hideTransitioningDim() void {
    if (!dim.enabled) return;
    for (g_displays[0..g_display_count]) |display| {
        if (isDisplayInTransition(display.id)) dim.hideDisplay(display.id);
    }
}

fn followAnimationsWithDim() void {
    var batch = dim.Batch.begin();
    defer batch.commit();
    for (g_animator.active()) |a| {
        const frame = a.last_displayed_frame;
        batch.follow(a.wid, frame.x, frame.y, frame.width, frame.height);
    }
}

fn focusedDisplayId() u32 {
    return g_state.focusedDisplay() orelse unreachable;
}

fn frontmostApplicationPid() ?i32 {
    const NSWorkspace = objc.getClass("NSWorkspace") orelse return null;
    const workspace = NSWorkspace.msgSend(objc.Object, "sharedWorkspace", .{});
    if (workspace.value == null) return null;

    const app = workspace.msgSend(objc.Object, "frontmostApplication", .{});
    if (app.value == null) return null;

    const pid = app.msgSend(i32, "processIdentifier", .{});
    if (pid <= 0) return null;
    return pid;
}

/// Apply the focused window an activated app reported, once the reducer has
/// confirmed the app is still the active one.
fn applyActivationFocus(pid: i32, wid: u32) void {
    log.debug("window focused pid={} wid={}", .{ pid, wid });
    // Activation raises windows even when no managed focus changes.
    g_dim_dirty = true;
    if (!g_state.isWorkspaceTransitionActive()) {
        requestCleanupForPid(pid);
        requestOffscreenCleanup();
    }
    if (wid == 0) {
        trackFocusRetry(pid);
        return;
    }

    untrackFocusRetry(pid);
    const source: FocusEventSource = if (confirmMouseFocus(pid, wid)) .mouse else .ax;
    if (!syncFocusStateForWindowId(wid, source)) {
        reconcileFocusedWindow(pid, wid);
    }
}

fn isActiveProcess(pid: i32) bool {
    const active = g_state.active_process_id orelse return false;
    return active == pid;
}

/// Log a focus event and unwrap the window `focus_query` observed for it; 0
/// means the app had none or did not answer in time.
fn focusEventWindowId(comptime event_name: []const u8, ev: *const event_mod.Event) ?u32 {
    log.debug(event_name ++ " pid={} wid={}", .{ ev.pid, ev.wid });
    if (ev.wid == 0) return null;
    return ev.wid;
}

/// The managed window hotkey actions apply to: the focused workspace's focus,
/// while its app is frontmost. Read from the model, which focus events and
/// bobrwm's own focus requests keep current, so a hung frontmost app cannot
/// hold a hotkey on an AX query.
fn actionTargetWindowId() ?u32 {
    const wid = focusedWorkspaceWindow(activeWorkspace()) orelse return null;
    const win = managedWindow(wid) orelse return null;

    // Focus moved to an app with no managed window focused.
    if (!isActiveProcess(win.pid)) return null;

    return wid;
}

const ActionContext = struct {
    focused_wid: u32,
    focused_win: window_mod.Window,
    workspace: state_mod.SpaceRef,
};

fn actionContext() ?ActionContext {
    const focused_wid = actionTargetWindowId() orelse return null;
    const focused_win = managedWindow(focused_wid) orelse return null;
    const workspace = managedWindowSpace(focused_win.wid) orelse return null;
    if (!spaceVisible(workspace)) return null;
    return .{
        .focused_wid = focused_wid,
        .focused_win = focused_win,
        .workspace = workspace,
    };
}

fn markWorkspaceTransitionComplete(reason: WorkspaceTransitionCompletionReason) void {
    const transition = g_state.workspace_transition orelse return;
    if (transition.completion_reason != null) return;

    dispatchStateEvent(.{ .complete_workspace_transition = .{
        .epoch = transition.epoch,
        .reason = reason,
        .at_ms = nativeStateNowMs(),
    } });
    log.debug("workspace transition marked complete epoch={d} kind={s} workspace={d} display={d} reason={s}", .{
        transition.epoch,
        @tagName(transition.kind),
        transition.target.workspace_id,
        transition.target.display_id,
        @tagName(reason),
    });
}

fn inWorkspaceTransition() bool {
    return g_state.isWorkspaceTransitionActive();
}

fn applyPendingFocusEntry(entry: state_mod.PendingFocus) void {
    if (!g_state.isWorkspaceTransitionActive()) return;
    const transition = g_state.workspace_transition.?;
    const target_space = transition.target;
    if (!entry.space_key.eql(target_space.key)) {
        log.debug("workspace transition pending focus skipped epoch={d} wid={d} pid={d} reason=workspace-mismatch entry_workspace={d} target_workspace={d}", .{
            transition.epoch,
            entry.window_id,
            entry.process_id,
            if (g_state.space(entry.space_key)) |space| space.workspace_id else 0,
            target_space.workspace_id,
        });
        return;
    }

    const win = managedWindow(entry.window_id) orelse {
        log.debug("workspace transition pending focus skipped epoch={d} wid={d} pid={d} reason=missing-window", .{
            transition.epoch,
            entry.window_id,
            entry.process_id,
        });
        return;
    };
    if (win.pid != entry.process_id) {
        log.debug("workspace transition pending focus skipped epoch={d} wid={d} pid={d} reason=pid-mismatch managed_pid={d}", .{
            transition.epoch,
            entry.window_id,
            entry.process_id,
            win.pid,
        });
        return;
    }
    const space = managedWindowSpace(win.wid) orelse return;
    if (!space.key.eql(entry.space_key)) {
        log.debug("workspace transition pending focus skipped epoch={d} wid={d} pid={d} reason=space-changed workspace={d}", .{
            transition.epoch,
            entry.window_id,
            entry.process_id,
            space.workspace_id,
        });
        return;
    }

    observeWindowFocus(win, entry.source, entry.transition_epoch);
}

fn processPendingFocusQueue() void {
    if (!g_state.isWorkspaceTransitionActive()) return;
    if (!g_state.hasPendingFocus()) return;

    dispatchStateEvent(.request_pending_focus);
}

fn observeWindowFocus(win: window_mod.Window, source: FocusEventSource, pending_transition_epoch: ?state_mod.Epoch) void {
    const space = managedWindowSpace(win.wid) orelse return;
    // Native fullscreen focus must not follow the window back to its desktop.
    if (g_state.native_topology.observedWorkspace(space.display_id) == null) return;
    dispatchStateEvent(.{ .window_focus_observed = .{
        .process_id = win.pid,
        .window_id = win.wid,
        .source = source,
        .target = space,
        .is_target_visible = spaceVisible(space),
        .at_ms = nativeStateNowMs(),
        .pending_transition_epoch = pending_transition_epoch,
    } });
}

/// Follow focus into a hidden workspace. `focused_wid` is the window the AX
/// event named; `win` is its group leader, which owns the workspace slot.
///
/// Hidden focus is deferred through the entire transition, including the
/// settle tail: late AX focus from the Space just left can otherwise
/// reverse an accepted switch and create a two-workspace feedback loop. The
/// deferred replay validates the frontmost app once synthetic events settle,
/// preserving a genuine fast Cmd+Tab without following stale AX fallout.
fn switchToWindowWorkspaceIfHidden(win: window_mod.Window, focused_wid: u32, source: FocusEventSource) void {
    std.debug.assert(win.wid != 0);
    std.debug.assert(focused_wid != 0);
    const space = managedWindowSpace(win.wid) orelse return;
    var topology = g_sky.?.nativeSpaceTopology();
    defer if (topology) |*value| value.deinit();

    dispatchStateEvent(.{ .follow_focus_observed = .{
        .process_id = win.pid,
        .window_id = focused_wid,
        .leader_window_id = win.wid,
        .source = source,
        .target = space,
        .is_target_visible = spaceVisible(space),
        .at_ms = nativeStateNowMs(),
        .space_id = if (topology) |*value| nativeSpaceIdForWindowInTopology(value, focused_wid) else null,
    } });
}

/// Replay a follow-focus intent that a mid-flight transition deferred. Called
/// the moment the transition clears. Bails when the window is gone, already
/// visible, or no longer owns app focus — by then the intent is stale.
fn applyDeferredFollowFocus(deferred: ?state_mod.DeferredFollowFocus) void {
    std.debug.assert(!g_state.isWorkspaceTransitionActive());

    const focus = deferred orelse return;

    const leader = managedWindow(g_state.windowTabLeader(focus.window_id)) orelse return;
    if (leader.pid != focus.process_id) return;
    const space = managedWindowSpace(leader.wid) orelse return;
    if (spaceVisible(space)) return;

    if (!isActiveProcess(focus.process_id)) {
        log.debug("follow focus replay dropped wid={d} pid={d} reason=focus-moved front_pid={d}", .{
            focus.window_id,
            focus.process_id,
            g_state.active_process_id orelse 0,
        });
        return;
    }

    log.debug("follow focus replaying wid={d} pid={d} workspace={d} display={d}", .{
        focus.window_id,
        focus.process_id,
        space.workspace_id,
        space.display_id,
    });
    _ = syncFocusStateForWindowId(focus.window_id, focus.source);
}

/// During a workspace transition, AX focus events from non-target
/// workspaces/displays are lagging or synthetic (hide/retile side effects,
/// native-tab ID swaps). Recording them would clobber the source workspace's
/// remembered focus, so switching back would focus the wrong window.
fn shouldRecordWorkspaceFocusForWindow(win: window_mod.Window) bool {
    if (!g_state.isWorkspaceTransitionActive()) return true;

    const transition = g_state.workspace_transition.?;
    const space = managedWindowSpace(win.wid) orelse return false;
    return space.key.eql(transition.target.key);
}

fn syncFocusStateForWindowId(focused_wid: u32, source: FocusEventSource) bool {
    std.debug.assert(focused_wid != 0);

    const leader = g_state.windowTabLeader(focused_wid);
    std.debug.assert(leader != 0);

    const win = managedWindow(leader) orelse return false;
    std.debug.assert(win.wid == leader);
    g_last_focused_pid = win.pid;
    g_last_focused_window_id = focused_wid;

    // Window ID is the canonical identity. PID-only notifications are resolved
    // before this point so same-process windows do not overwrite each other.
    setTabGroupActive(focused_wid);
    observeWindowFocus(win, source, null);
    const space = managedWindowSpace(win.wid) orelse return false;
    if (shouldRecordWorkspaceFocusForWindow(win)) {
        recordWorkspaceFocus(space, leader);
        setTilingActive(space.key, focused_wid);
    } else {
        const transition = g_state.workspace_transition.?;
        const target = transition.target;
        log.debug("workspace transition focus memory skipped epoch={d} wid={d} leader={d} source={s} workspace={d} display={d} target_workspace={d} target_display={d}", .{
            transition.epoch,
            focused_wid,
            leader,
            @tagName(source),
            space.workspace_id,
            space.display_id,
            target.workspace_id,
            target.display_id,
        });
    }
    switchToWindowWorkspaceIfHidden(win, focused_wid, source);

    return true;
}

/// Focus the latest window entered by the pointer. Mouse moves are
/// coalesced by the event tap, then hit-tested against WindowServer z-order.
fn focusWindowUnderMouse() void {
    var hovered_wid = g_focus_follows_mouse.eventWindowId();
    if (hovered_wid == 0) {
        if (g_focus_follows_mouse.noteFallback()) {
            log.debug("focus follows mouse: event has no window id; using SLSFindWindowAndOwner fallback", .{});
        }
        hovered_wid = g_sky.?.windowAtPoint(g_mouse_move_location) orelse 0;
    }

    const blocked = mouseFocusBlocked();
    switch (g_focus_follows_mouse.updateHover(hovered_wid, blocked)) {
        .blocked => {
            cancelPendingMouseFocus(true, true);
            return;
        },
        .unchanged => return,
        .left => {
            cancelPendingMouseFocus(true, false);
            return;
        },
        .entered => cancelPendingMouseFocus(true, false),
    }

    const pid = mouseFocusTargetPid(hovered_wid) orelse return;

    beginMouseFocus(pid, hovered_wid);
}

/// Resolve unmanaged windows through WindowServer, not the tiling catalog.
/// Desktop surfaces and invisible windows must never receive hover focus.
fn mouseFocusTargetPid(wid: u32) ?i32 {
    if (managedWindow(wid)) |window| {
        const space = managedWindowSpace(g_state.windowTabLeader(wid)) orelse return null;
        return focus_follows_mouse.targetProcessId(.{
            .process_id = window.pid,
            .is_visible = spaceVisible(space),
            .kind = .managed,
        });
    }

    const options = cg_extra.kCGWindowListOptionIncludingWindow | cg_extra.kCGWindowListExcludeDesktopElements;
    trace.countWindowList();
    const list = cg_extra.CGWindowListCopyWindowInfo(options, wid) orelse return null;
    defer c.CFRelease(@ptrCast(list));
    if (c.CFArrayGetCount(list) == 0) return null;
    const info: c.CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(list, 0) orelse return null);

    const on_screen = c.CFDictionaryGetValue(info, cg_extra.kCGWindowIsOnscreen) orelse return null;
    const level = c.CFDictionaryGetValue(info, cg_extra.kCGWindowLayer) orelse return null;
    const owner = c.CFDictionaryGetValue(info, cg_extra.kCGWindowOwnerPID) orelse return null;
    var layer: i32 = 0;
    var pid: i32 = 0;
    if (c.CFNumberGetValue(@ptrCast(level), c.kCFNumberSInt32Type, &layer) == 0 or
        c.CFNumberGetValue(@ptrCast(owner), c.kCFNumberSInt32Type, &pid) == 0) return null;

    var observation: focus_follows_mouse.TargetObservation = .{
        .process_id = pid,
        .is_visible = c.CFBooleanGetValue(@ptrCast(on_screen)) != 0 and cgWindowInfoVisible(info),
        .kind = if (layer < c.CGWindowLevelForKey(c.kCGNormalWindowLevelKey))
            .desktop
        else if (layer >= c.CGWindowLevelForKey(c.kCGMainMenuWindowLevelKey))
            .menu
        else if (layer == c.CGWindowLevelForKey(c.kCGFloatingWindowLevelKey))
            .floating
        else
            .normal,
    };
    // Reject from cheap CG facts before asking an app's AX server for details.
    if (focus_follows_mouse.targetProcessId(observation) == null) return null;
    if (observation.kind == .floating) observation.arc_overlay = observeArcOverlay(pid, wid);
    return focus_follows_mouse.targetProcessId(observation);
}

/// Only Arc needs the additional AX observation; other apps' floating panels
/// do not need a remote query. Unknown details leave hover focus available.
fn observeArcOverlay(pid: i32, wid: u32) ?focus_follows_mouse.ArcOverlayObservation {
    var bundle_buf: [256]u8 = undefined;
    const bundle_id = appBundleId(pid, &bundle_buf) orelse return null;
    if (!std.mem.eql(u8, bundle_id, "company.thebrowser.Browser")) return null;

    const win = ax_mod.findWindowWithMessagingTimeout(pid, wid, 0.04) orelse return null;
    defer c.CFRelease(@ptrCast(win));
    const ax = ax_mod.strings() orelse return null;
    const subrole = ax_mod.copyAttribute(win, ax.subrole_attr) orelse return null;
    defer c.CFRelease(subrole);
    var observation: focus_follows_mouse.ArcOverlayObservation = .{
        .is_system_dialog = c.CFEqual(subrole, @ptrCast(ax.system_dialog_subrole)) != 0,
    };
    if (observation.is_system_dialog) {
        observation.is_modal = ax_mod.isAttributeTrue(win, ax.modal_attr);
        if (!observation.is_modal) observation.has_real_window_signal = ax_mod.hasRealWindowSignal(win, ax);
    }
    return observation;
}

/// AX cannot query our own process. Use AppKit for local key-window state,
/// and bound remote queries so a hung app cannot stall pointer handling.
fn mouseFocusedWindowId(pid: i32) u32 {
    if (pid == std.c.getpid()) {
        const cls = objc.getClass("NSApplication") orelse return 0;
        const app = cls.msgSend(objc.Object, "sharedApplication", .{});
        const window = app.msgSend(objc.Object, "keyWindow", .{});
        if (window.value == null) return 0;
        return @intCast(window.msgSend(i64, "windowNumber", .{}));
    }
    return focusedWindowId(pid, 0.04) orelse 0;
}

fn beginMouseFocus(pid: i32, wid: u32) void {
    // Unmanaged apps need not have AX observers. Refresh OS focus so returning
    // from one cannot be mistaken for hovering the last managed focus again.
    const previous_pid = frontmostApplicationPid() orelse 0;
    const previous_wid = if (previous_pid == pid) mouseFocusedWindowId(pid) else 0;
    if (previous_pid == pid and previous_wid == wid) {
        return;
    }

    var psn: skylight.ProcessSerialNumber = .{ .high = 0, .low = 0 };
    if (GetProcessForPID(pid, &psn) != 0) {
        mouseFocusFailed(wid, "GetProcessForPID", false);
        return;
    }

    if (previous_pid == pid and previous_wid != 0) {
        if (!postSameProcessFocusEvent(&psn, previous_wid, 0x02)) {
            mouseFocusFailed(wid, "previous-window event", false);
            return;
        }
        const intent = g_focus_follows_mouse.beginIntent(
            pid,
            wid,
            previous_wid,
            .handoff,
        );
        log.debug("focus follows mouse intent={d} handoff previous={d} target={d}", .{
            intent.generation,
            intent.previous_window_id,
            intent.window_id,
        });
        scheduleMouseFocusDeadline(intent, mouse_focus_handoff_ns);
        return;
    }

    const intent = g_focus_follows_mouse.beginIntent(
        pid,
        wid,
        0,
        .awaiting_confirmation,
    );
    submitMouseFocus(intent, &psn, false);
}

fn mouseFocusBlocked() bool {
    return !g_config.focus_follows_mouse or
        g_state.isWorkspaceTransitionActive() or
        g_state.menu_tracking != null or
        g_state.pointer_drag.is_down;
}

fn mouseFocusIntentEligible(intent: focus_follows_mouse.Intent) bool {
    if (mouseFocusBlocked() or !g_focus_follows_mouse.isHovered(intent.window_id)) return false;
    return (mouseFocusTargetPid(intent.window_id) orelse return false) == intent.process_id;
}

fn cancelPendingMouseFocus(restore_handoff: bool, rearm: bool) void {
    const intent = g_focus_follows_mouse.cancelIntent() orelse return;
    // Do not inject an activation even to restore focus while a menu owns it.
    if (restore_handoff and g_state.menu_tracking == null and intent.phase == .handoff and intent.previous_window_id != 0) {
        var psn: skylight.ProcessSerialNumber = .{ .high = 0, .low = 0 };
        if (GetProcessForPID(intent.process_id, &psn) == 0 and
            !postSameProcessFocusEvent(&psn, intent.previous_window_id, 0x01))
        {
            log.debug("focus follows mouse failed to restore canceled wid={d}", .{intent.previous_window_id});
        }
    }
    if (rearm) g_focus_follows_mouse.rearm(intent.window_id);
    log.debug("focus follows mouse intent={d} canceled phase={s}", .{
        intent.generation,
        @tagName(intent.phase),
    });
}

fn submitMouseFocus(
    intent: focus_follows_mouse.Intent,
    psn: *skylight.ProcessSerialNumber,
    same_process: bool,
) void {
    if (same_process and !postSameProcessFocusEvent(psn, intent.window_id, 0x01)) {
        mouseFocusFailed(intent.window_id, "target-window event", true);
        return;
    }
    if (!setFrontProcessViaSkylightPsn(psn, intent.window_id)) {
        mouseFocusFailed(intent.window_id, "SkyLight activation", same_process);
        return;
    }

    if (!g_focus_follows_mouse.advanceIntent(intent.generation)) return;
    scheduleMouseFocusDeadline(intent, mouse_focus_confirmation_ns);
    log.debug("focus follows mouse intent={d} submitted pid={d} wid={d}", .{
        intent.generation,
        intent.process_id,
        intent.window_id,
    });
}

fn confirmMouseFocus(process_id: i32, window_id: u32) bool {
    const intent = g_focus_follows_mouse.confirmIntent(process_id, window_id) orelse return false;
    log.debug("focus follows mouse intent={d} confirmed pid={d} wid={d}", .{
        intent.generation,
        process_id,
        window_id,
    });
    return true;
}

fn scheduleMouseFocusDeadline(intent: focus_follows_mouse.Intent, delay_ns: i64) void {
    c.dispatch_after_f(
        c.dispatch_time(c.DISPATCH_TIME_NOW, delay_ns),
        cg_extra.dispatch_get_main_queue(),
        @ptrFromInt(intent.generation),
        mouseFocusDeadlineFired,
    );
}

fn mouseFocusDeadlineFired(context: ?*anyopaque) callconv(.c) void {
    const generation: u64 = @intFromPtr(context orelse return);
    const intent = g_focus_follows_mouse.intent orelse return;
    if (intent.generation != generation) return;

    switch (intent.phase) {
        .handoff => {
            if (!mouseFocusIntentEligible(intent)) {
                cancelPendingMouseFocus(true, true);
                return;
            }
            var psn: skylight.ProcessSerialNumber = .{ .high = 0, .low = 0 };
            if (GetProcessForPID(intent.process_id, &psn) != 0) {
                mouseFocusFailed(intent.window_id, "handoff GetProcessForPID", true);
                return;
            }
            submitMouseFocus(intent, &psn, true);
        },
        .awaiting_confirmation => {
            // Accessory and ignored apps may have no AX observer to confirm
            // success. Check actual focus before treating silence as failure.
            if (frontmostApplicationPid() == intent.process_id and
                mouseFocusedWindowId(intent.process_id) == intent.window_id)
            {
                _ = confirmMouseFocus(intent.process_id, intent.window_id);
                return;
            }
            log.debug("focus follows mouse intent={d} confirmation timed out wid={d}", .{
                intent.generation,
                intent.window_id,
            });
            cancelPendingMouseFocus(false, true);
        },
    }
}

fn mouseFocusFailed(wid: u32, operation: []const u8, restore_handoff: bool) void {
    log.debug("focus follows mouse failed wid={d} operation={s}", .{ wid, operation });
    if (g_focus_follows_mouse.intent == null) {
        g_focus_follows_mouse.rearm(wid);
        return;
    }
    cancelPendingMouseFocus(restore_handoff, true);
}

/// Refresh accepted frames of visible managed windows from WindowServer bounds.
///
/// Move/resize events are suppressed while a workspace transition is active,
/// so a retile whose target is smaller than an app's minimum size (the app
/// clamps the resize) leaves the model holding the intended tile frame while
/// the real window is larger. Nothing re-reads the frame after the transition,
/// so frame consumers such as the dimming overlays stay mismatched until the
/// app happens to emit another move/resize. Called when a transition clears —
/// the moment suppression ends — to converge the model on physical geometry.
fn reconcileVisibleFramesFromWindowServer() void {
    const sky = g_sky orelse return;
    const conn = sky.mainConnectionID();

    var window_index: usize = 0;
    while (window_index < g_state.windows.count) : (window_index += 1) {
        var win = g_state.windows.items()[window_index].snapshot();
        if (!isVisibleManaged(&win)) continue;

        var rect: skylight.CGRect = undefined;
        trace.countSkylight();
        if (sky.getWindowBounds(conn, win.wid, &rect) != 0) continue;

        const frame: window_mod.Window.Frame = .{
            .x = rect.origin.x,
            .y = rect.origin.y,
            .width = rect.size.width,
            .height = rect.size.height,
        };
        seedObservedFrame(win.wid, frame);
        if (framesEqual(win.frame, frame)) continue;

        log.debug("frame reconcile wid={d} stored x={d:.0} y={d:.0} w={d:.0} h={d:.0} actual x={d:.0} y={d:.0} w={d:.0} h={d:.0}", .{
            win.wid,
            win.frame.x,
            win.frame.y,
            win.frame.width,
            win.frame.height,
            frame.x,
            frame.y,
            frame.width,
            frame.height,
        });
        win.frame = frame;
        _ = updateManagedWindow(win);
    }
}

fn tickWorkspaceTransitionState() void {
    processPendingFocusQueue();

    const transition = g_state.workspace_transition orelse return;
    const at_ms = nativeStateNowMs();
    if (at_ms < transition.deadline_at_ms) return;

    dispatchStateEvent(.{ .workspace_transition_timer_fired = .{
        .epoch = transition.epoch,
        .at_ms = at_ms,
    } });
}

fn assertDisplayCoverage() void {
    if (@import("builtin").mode != .debug) return;
    for (0..g_display_count) |slot| {
        const ws_id = activeWorkspaceIdForDisplay(g_displays[slot].id);
        std.debug.assert(spaceForWorkspace(g_displays[slot].id, ws_id) != null);
        for (0..g_display_count) |other| {
            if (other == slot) continue;
            std.debug.assert(activeWorkspaceIdForDisplay(g_displays[other].id) != ws_id);
        }
    }
}

fn updateStatusBar() void {
    const workspace_count = workspaceCount();
    const summaries = g_state.workspaceSummaries(workspace_count);
    var process_id_storage: [state_mod.max_managed_windows + max_workspace_application_inventory]i32 = undefined;
    var workspace_process_id_storage: [state_mod.max_managed_windows]i32 = undefined;
    var workspace_processes: [workspace_mod.max_workspaces]statusbar.WorkspaceProcesses = undefined;
    var process_id_count: usize = 0;
    for (0..workspace_count) |index| {
        const workspace_id: u8 = @intCast(index + 1);
        const process_ids = g_state.workspaceProcessIds(
            workspace_id,
            &workspace_process_id_storage,
        );
        const process_id_start = process_id_count;
        process_id_count += process_ids.len;
        std.debug.assert(process_id_count <= process_id_storage.len);
        @memcpy(process_id_storage[process_id_start..process_id_count], process_ids);
        for (g_workspace_application_inventory[0..g_workspace_application_inventory_count]) |application| {
            if (application.workspace_id != workspace_id) continue;
            if (processManaged(application.process_id)) continue;
            if (std.mem.findScalar(
                i32,
                process_id_storage[process_id_start..process_id_count],
                application.process_id,
            ) != null) continue;
            if (process_id_count == process_id_storage.len) break;
            process_id_storage[process_id_count] = application.process_id;
            process_id_count += 1;
        }
        workspace_processes[index] = .{
            .workspace_id = workspace_id,
            .process_ids = process_id_storage[process_id_start..process_id_count],
        };
    }

    var active_workspaces: [workspace_mod.max_displays]statusbar.ActiveWorkspace = undefined;
    var active_count: usize = 0;
    for (g_displays[0..g_display_count]) |display| {
        const workspace_id = g_state.activeWorkspace(display.id) orelse continue;
        active_workspaces[active_count] = .{
            .workspace_id = workspace_id,
            .display_id = display.id,
            .x = display.full.x,
            .y = display.full.y,
        };
        active_count += 1;
    }
    statusbar.updateState(
        summaries[0..workspace_count],
        active_workspaces[0..active_count],
        workspace_processes[0..workspace_count],
    );
}

/// Rebuilds the current display snapshot from `NSScreen`.
///
/// Coordinates are normalized to CG top-left origin so window bounds from
/// SkyLight/CG can be compared directly against display frames.
/// Stable UUID bytes for a display id, or null if unavailable.
fn displayUuidBytes(display_id: u32) ?[16]u8 {
    const uuid_ref = cg_extra.CGDisplayCreateUUIDFromDisplayID(display_id) orelse return null;
    defer c.CFRelease(@ptrCast(uuid_ref));
    const raw = c.CFUUIDGetUUIDBytes(uuid_ref);
    return .{
        raw.byte0,  raw.byte1,  raw.byte2,  raw.byte3,
        raw.byte4,  raw.byte5,  raw.byte6,  raw.byte7,
        raw.byte8,  raw.byte9,  raw.byte10, raw.byte11,
        raw.byte12, raw.byte13, raw.byte14, raw.byte15,
    };
}

/// Single synthetic display for when NSScreen reports none we can manage.
fn useFallbackDisplay() void {
    const frame = mainDisplayFrame();
    g_display_count = 1;
    g_displays[0] = .{
        .id = 1,
        .uuid = null,
        .visible = frame,
        .full = frame,
        .is_primary = true,
        .settings = g_config.displaySettings(),
    };
}

/// Re-resolve every display's settings after the config changes.
fn resolveDisplaySettings() void {
    for (g_displays[0..g_display_count]) |*display| {
        display.settings = g_config.displaySettings();
    }
    publishDisplayLayouts();
}

fn publishDisplayLayouts() void {
    var display_layouts: state_mod.DisplayLayouts = .{};
    for (g_displays[0..g_display_count]) |display| {
        std.debug.assert(display_layouts.add(.{
            .display_id = display.id,
            .content_frame = contentFrame(display.visible, display.settings.gaps.outer),
            .inner_gap = @floatFromInt(display.settings.gaps.inner),
        }));
    }
    dispatchStateEvent(.{ .observe_display_layouts = &display_layouts });
}

/// Inner gap for layout requests on a display. A detached display also has no
/// root frame, and tiling ignores the gap without one, so 0 is never used.
fn displayInnerGap(display_id: u32) f64 {
    const display_slot = displayIndexById(display_id) orelse return 0;
    return @floatFromInt(g_displays[display_slot].settings.gaps.inner);
}

fn refreshDisplays() void {
    defer publishDisplayLayouts();
    const NSScreen = objc.getClass("NSScreen") orelse {
        useFallbackDisplay();
        return;
    };

    const screens = NSScreen.msgSend(objc.Object, "screens", .{});
    const count = screens.msgSend(usize, "count", .{});
    if (count == 0) {
        useFallbackDisplay();
        return;
    }

    // screens[0] carries the menu bar and sits at the CG origin, so its top
    // edge is the flip axis. The topmost edge across all screens is not: a
    // display that rises above the primary would shift every frame down.
    // mainScreen follows the key window, so it is not the primary either.
    const primary_screen = screens.msgSend(objc.Object, "objectAtIndex:", .{@as(usize, 0)});
    const primary_frame = primary_screen.msgSend(NSRect, "frame", .{});
    const primary_top = primary_frame.origin.y + primary_frame.size.height;

    const screen_number_key = nsString("NSScreenNumber");
    var next_count: usize = 0;
    var has_primary = false;

    var i: usize = 0;
    while (i < count and next_count < g_displays.len) : (i += 1) {
        const screen = screens.msgSend(objc.Object, "objectAtIndex:", .{i});
        const visible = screen.msgSend(NSRect, "visibleFrame", .{});
        const full = screen.msgSend(NSRect, "frame", .{});
        const description = screen.msgSend(objc.Object, "deviceDescription", .{});
        const number = description.msgSend(objc.Object, "objectForKey:", .{screen_number_key});
        if (number.value == null) continue;
        const display_id = number.msgSend(u32, "unsignedIntValue", .{});
        if (display_id == 0) continue;

        const visible_frame: shim.bw_frame = .{
            .x = visible.origin.x,
            .y = primary_top - (visible.origin.y + visible.size.height),
            .w = visible.size.width,
            .h = visible.size.height,
        };
        const full_frame: shim.bw_frame = .{
            .x = full.origin.x,
            .y = primary_top - (full.origin.y + full.size.height),
            .w = full.size.width,
            .h = full.size.height,
        };

        const is_primary = i == 0;
        if (is_primary) has_primary = true;

        g_displays[next_count] = .{
            .id = display_id,
            .uuid = displayUuidBytes(display_id),
            .visible = visible_frame,
            .full = full_frame,
            .is_primary = is_primary,
            .settings = g_config.displaySettings(),
        };
        next_count += 1;
    }

    if (next_count == 0) {
        useFallbackDisplay();
        return;
    }

    // Every display needs a distinct active workspace (assertDisplayCoverage),
    // so at most workspace_count displays can be managed. Ignore the excess
    // instead of silently giving two displays the same active workspace,
    // which corrupts workspace visibility checks everywhere downstream.
    const workspace_count = workspaceCount();
    if (next_count > workspace_count) {
        log.warn("{d} displays but only {d} workspaces; ignoring the excess displays", .{
            next_count,
            workspace_count,
        });
        next_count = workspace_count;
        has_primary = false;
        for (g_displays[0..next_count]) |display| {
            if (display.is_primary) has_primary = true;
        }
    }

    if (!has_primary) g_displays[0].is_primary = true;
    g_display_count = next_count;
}

/// Resolves a window frame to the best display.
///
/// Fast path uses center-point containment. If a frame straddles displays,
/// we fall back to max overlap area.
fn displayIdForFrame(frame: window_mod.Window.Frame) u32 {
    const center_x = frame.x + frame.width / 2.0;
    const center_y = frame.y + frame.height / 2.0;

    for (g_displays[0..g_display_count]) |display| {
        const in_x = center_x >= display.visible.x and center_x <= display.visible.x + display.visible.w;
        const in_y = center_y >= display.visible.y and center_y <= display.visible.y + display.visible.h;
        if (in_x and in_y) return display.id;
    }

    var best_display: u32 = primaryDisplayId();
    var best_overlap: f64 = -1;
    for (g_displays[0..g_display_count]) |display| {
        const left = @max(frame.x, display.visible.x);
        const right = @min(frame.x + frame.width, display.visible.x + display.visible.w);
        const top = @max(frame.y, display.visible.y);
        const bottom = @min(frame.y + frame.height, display.visible.y + display.visible.h);
        const overlap_w = right - left;
        const overlap_h = bottom - top;
        if (overlap_w <= 0 or overlap_h <= 0) continue;
        const area = overlap_w * overlap_h;
        if (area > best_overlap) {
            best_overlap = area;
            best_display = display.id;
        }
    }
    return best_display;
}

/// Infer the display a not-yet-managed window belongs on by querying its
/// CG/SkyLight bounds. Returns null if SkyLight isn't initialised or the
/// window has zero-sized bounds (e.g. mid-construction).
///
/// Used by the new-window pipeline so a window born on a non-focused display
/// (the canonical case: a tab torn off and dropped onto another monitor) is
/// assigned to the correct display+workspace instead of inheriting whichever
/// display happened to be focused at creation time.
fn inferDisplayIdForWindow(wid: u32) ?u32 {
    const frame = liveWindowFrame(wid) orelse return null;
    if (frame.width <= 0 or frame.height <= 0) return null;
    return displayIdForFrame(frame);
}

/// Live WindowServer bounds for a window. `Window.frame` records bobrwm's last
/// accepted target or adopted user/external geometry; callers that need what
/// is physically visible now must still ask WindowServer.
fn liveWindowFrame(wid: u32) ?window_mod.Window.Frame {
    const sky = g_sky orelse return null;
    var rect: skylight.CGRect = undefined;
    trace.countSkylight();
    if (sky.getWindowBounds(sky.mainConnectionID(), wid, &rect) != 0) return null;
    return .{
        .x = rect.origin.x,
        .y = rect.origin.y,
        .width = rect.size.width,
        .height = rect.size.height,
    };
}

fn seedObservedFrame(wid: u32, frame: window_mod.Window.Frame) void {
    dispatchStateEvent(.{ .geometry = .{ .seed = .{
        .window_id = wid,
        .observed = frame,
    } } });
}

/// Workspace-aware on-screen check.
fn isVisibleOnScreen(wid: u32) bool {
    if (managedWindow(wid)) |win| {
        const space = managedWindowSpace(win.wid) orelse return false;
        if (!spaceVisible(space)) return false;
    }
    return isInOnScreenWindowList(wid);
}

fn framesEqual(lhs: window_mod.Window.Frame, rhs: window_mod.Window.Frame) bool {
    std.debug.assert(lhs.width >= 0 and lhs.height >= 0);
    std.debug.assert(rhs.width >= 0 and rhs.height >= 0);

    return lhs.approxEqual(rhs, window_mod.Window.Frame.tolerance);
}

// Globals

var g_event_queue: EventQueue = .{};
/// Last drag owner named in the log, so a drag logs its window once rather
/// than once per pointer sample. 0 means no drag is currently claimed.
var g_logged_drag_window_id: u32 = 0;
var g_event_overflowed: std.atomic.Value(bool) = .init(false);
var g_event_dropped: usize = 0;
/// Serializes producers before they enter the single-producer event queue.
var g_ring_lock: c.os_unfair_lock_s = .{ ._os_unfair_lock_opaque = 0 };
var g_sky: ?skylight.SkyLight = null;
var g_allocator: std.mem.Allocator = undefined;
var g_state: state_mod.Model = .{};
const max_workspace_application_inventory = 128;
const WorkspaceApplication = struct {
    workspace_id: u8,
    process_id: i32,
};
var g_workspace_application_inventory: [max_workspace_application_inventory]WorkspaceApplication = undefined;
var g_workspace_application_inventory_count: usize = 0;
var g_state_effect_queue: StateEffectQueue = .{};
var g_window_removal_queue: WindowRemovalQueue = .{};
var g_state_effect_drain_active = false;
var g_displays: [workspace_mod.max_displays]DisplayInfo = undefined;
var g_display_count: usize = 0;
var g_workspace_observer: ?objc.Object = null;
var g_ipc: ipc.Server = undefined;
var g_config: config_mod.Config = .{};
var g_config_runtime: ?ConfigRuntime = null;
var g_config_paths: ?config_load.Paths = null;
var g_mouse_down_location: c.CGPoint = .{ .x = 0, .y = 0 };
var g_mouse_move_location: c.CGPoint = .{ .x = 0, .y = 0 };
var g_mouse_drag_event_emitted = false;
var g_focus_follows_mouse: focus_follows_mouse.State = .{};

fn workspaceCount() u8 {
    const count = config_mod.workspaceCount(&g_config);
    std.debug.assert(count > 0 and count <= workspace_mod.max_workspaces);
    return count;
}

fn moveTabGroupToNativeSpace(wid: u32, target: state_mod.SpaceRef) bool {
    const space_id = target.key.id;
    const sky = &g_sky.?;
    if (g_state.windowTabGroup(wid)) |group| {
        return sky.moveWindowsToNativeSpace(group.members(), space_id);
    }
    return sky.moveWindowToNativeSpace(wid, space_id);
}

fn nativeTabGroupMoveConfirmed(wid: u32, pending: state_mod.PendingNativeWindowMove) ?bool {
    const sky = &g_sky.?;
    const target_space_id = pending.target.key.id;
    const source_space_id = pending.source.key.id;
    if (g_state.windowTabGroup(wid)) |group| {
        var checked_count: usize = 0;
        for (group.members()) |member_wid| {
            if (managedWindow(member_wid) == null) continue;
            checked_count += 1;
            if (!(sky.nativeWindowMoveConfirmed(member_wid, target_space_id, source_space_id) orelse return null)) return false;
        }
        return checked_count > 0;
    }
    if (managedWindow(wid) == null) return false;
    return sky.nativeWindowMoveConfirmed(wid, target_space_id, source_space_id);
}

/// Last focus accepted from either AX or a bobrwm focus request. Window ID is
/// needed because same-process switches require an Electron-compatible delay.
var g_last_focused_pid: i32 = 0;
var g_last_focused_window_id: u32 = 0;
/// Compiled keybind table referenced (not copied) by the hotkey event tap.
/// The caller of bw_set_keybinds owns the storage and must keep it alive for
/// as long as the event tap can fire; main's KeybindTable guarantees this.
var g_hotkey_bindings: []const shim.bw_keybind = &.{};
var g_waker_source: std.atomic.Value(c.CFRunLoopSourceRef) = .init(null);
var g_waker_pending: std.atomic.Value(bool) = .init(false);
var g_role_poll_source: c.dispatch_source_t = null;
var g_scheduled_observation: ?state_mod.ObservationTimer = null;
/// Tags each armed observation fire so a replaced timer's fire can be told apart.
var g_observation_generation: u32 = 0;
/// Set when the model changes or focus moves; the drain only snapshots dimming
/// when it is set, so mouse moves and animation echoes skip the window-list copy.
var g_dim_dirty: bool = false;
var g_native_space_topology_poll_source: c.dispatch_source_t = null;
var g_process_sweep_source: c.dispatch_source_t = null;
var g_tap_port: c.CFMachPortRef = null;
var g_swipe_tap_port: c.CFMachPortRef = null;
var g_mouse_tap_port: c.CFMachPortRef = null;
/// Global because its dispatch sources keep a pointer to it after startCore
/// returns.
var g_config_watcher: config_watch.Watcher = .{};
var g_settings_watcher: config_watch.Watcher = .{};
var g_module_watchers: config_watch.WatcherSet = .{};
var g_layout_entries: std.ArrayList(tiling.LayoutEntry) = .empty;
var g_niri_entries: std.ArrayList(tiling.niri_layout.ProjectedEntry) = .empty;
var g_niri_scroll: niri_scroll.ScrollAnimator = .{};
var g_event_drain_active = false;
// Consecutive adoption answers share CG membership until another event or a
// native move can change it. Bounds are read only for off-screen slot candidates.
var g_adoption_on_screen: ?OnScreenWindows = null;
var g_event_overflow_recovery_pending = false;
var g_has_warned_process_table_full = false;
var g_bundle_ids: osutil.BundleIdCache = .{};
var g_warned_full_discovery_queues: std.EnumSet(state_mod.DiscoveryQueue) = .empty;
var g_on_screen_truncation_logged = false;

var g_animator: animation_mod.Animator = undefined;
var g_ipc_transport: ipc_transport.Transport = .{};

const CoreLifecycle = enum {
    uninitialized,
    starting,
    running,
    stopping,
    stopped,
};

/// Startup is linear, so a single stage represents every valid resource set.
/// Teardown walks the completed prefix in reverse after success or failure.
const CoreStage = enum(u8) {
    none,
    ipc,
    config_path,
    config,
    layout,
    signal_transport,
    ax_observer,
    workspace_observer,
    ipc_transport,
    statusbar,
};

var g_core_lifecycle: CoreLifecycle = .uninitialized;
var g_core_stage: CoreStage = .none;

const ConfigRuntime = struct {
    arena: std.heap.ArenaAllocator,
    config: config_mod.Config,
    keybind_table: config_mod.KeybindTable,
    module_paths: []const [:0]const u8 = &.{},

    fn init(parent_allocator: std.mem.Allocator, paths: ?config_load.Paths, use_defaults_on_error: bool) !ConfigRuntime {
        var arena = std.heap.ArenaAllocator.init(parent_allocator);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        var module_paths: std.ArrayList([:0]const u8) = .empty;
        const config = if (paths) |p| blk: {
            var diagnostics: std.ArrayList(config_load.Diagnostic) = .empty;
            const merged = config_load.load(parent_allocator, allocator, p, &diagnostics, &module_paths) catch |err| {
                watchFailedModules(module_paths.items);
                config_load.logDiagnostics(diagnostics.items);
                if (err == error.OutOfMemory or !use_defaults_on_error) return err;
                break :blk config_mod.Config{};
            };
            config_load.logDiagnostics(diagnostics.items);
            break :blk merged.config;
        } else config_mod.Config{};
        const keybind_table = try config_mod.KeybindTable.init(allocator, &config);
        return .{ .arena = arena, .config = config, .keybind_table = keybind_table, .module_paths = module_paths.items };
    }

    /// The config with `settings_json` in place of `settings.json`.
    fn initWithSettings(parent_allocator: std.mem.Allocator, paths: config_load.Paths, settings_json: []const u8) !ConfigRuntime {
        var arena = std.heap.ArenaAllocator.init(parent_allocator);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        var diagnostics: std.ArrayList(config_load.Diagnostic) = .empty;
        defer config_load.logDiagnostics(diagnostics.items);
        var module_paths: std.ArrayList([:0]const u8) = .empty;
        const merged = config_load.loadWithSettings(parent_allocator, allocator, paths, settings_json, &diagnostics, &module_paths) catch |err| {
            watchFailedModules(module_paths.items);
            return err;
        };
        const keybind_table = try config_mod.KeybindTable.init(allocator, &merged.config);
        return .{ .arena = arena, .config = merged.config, .keybind_table = keybind_table, .module_paths = module_paths.items };
    }

    fn deinit(self: *ConfigRuntime) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn requestCleanupForPid(pid: i32) void {
    std.debug.assert(pid > 0);
    dispatchStateEvent(.{ .request_cleanup_process = pid });
}

fn requestOffscreenCleanup() void {
    dispatchStateEvent(.request_offscreen_cleanup);
}

fn flushCleanupRequests() void {
    const span = trace.begin("flush cleanup");
    defer _ = span.endIfSlow();

    dispatchStateEvent(.flush_cleanup_requests);
}

/// Register NSWorkspace/NSNotificationCenter observers via zig-objc while
/// keeping selector callbacks in BWObserver (registered at runtime in objc_classes.zig).
fn initWorkspaceObservers() void {
    const BWObserver = objc.getClass("BWObserver") orelse
        @panic("BWObserver class not found");
    const NSWorkspace = objc.getClass("NSWorkspace") orelse
        @panic("NSWorkspace class not found");
    const NSNotificationCenter = objc.getClass("NSNotificationCenter") orelse
        @panic("NSNotificationCenter class not found");

    const workspace = NSWorkspace.msgSend(objc.Object, "sharedWorkspace", .{});
    const workspace_notification_center = workspace.msgSend(objc.Object, "notificationCenter", .{});
    const default_notification_center = NSNotificationCenter.msgSend(objc.Object, "defaultCenter", .{});
    const observer = BWObserver.msgSend(objc.Object, "new", .{});
    std.debug.assert(observer.value != null);
    g_workspace_observer = observer;

    // NSNotificationCenter does not retain selector-based observers.
    std.debug.assert(g_workspace_observer.?.value != null);
    const nil_object: objc.Object = .{ .value = null };
    workspace_notification_center.msgSend(void, "addObserver:selector:name:object:", .{
        observer,
        objc.sel("appLaunched:"),
        nsString("NSWorkspaceDidLaunchApplicationNotification"),
        nil_object,
    });
    workspace_notification_center.msgSend(void, "addObserver:selector:name:object:", .{
        observer,
        objc.sel("appTerminated:"),
        nsString("NSWorkspaceDidTerminateApplicationNotification"),
        nil_object,
    });
    // Hiding or unhiding moves windows on/off screen without any AX focus event.
    for ([_][:0]const u8{
        "NSWorkspaceDidHideApplicationNotification",
        "NSWorkspaceDidUnhideApplicationNotification",
    }) |name| {
        workspace_notification_center.msgSend(void, "addObserver:selector:name:object:", .{
            observer,
            objc.sel("appVisibilityChanged:"),
            nsString(name),
            nil_object,
        });
    }
    workspace_notification_center.msgSend(void, "addObserver:selector:name:object:", .{
        observer,
        objc.sel("spaceChanged:"),
        nsString("NSWorkspaceActiveSpaceDidChangeNotification"),
        nil_object,
    });
    workspace_notification_center.msgSend(void, "addObserver:selector:name:object:", .{
        observer,
        objc.sel("activeAppChanged:"),
        nsString("NSWorkspaceDidActivateApplicationNotification"),
        nil_object,
    });
    default_notification_center.msgSend(void, "addObserver:selector:name:object:", .{
        observer,
        objc.sel("displayChanged:"),
        nsString("NSApplicationDidChangeScreenParametersNotification"),
        nil_object,
    });
}

fn deinitWorkspaceObservers() void {
    const observer = g_workspace_observer orelse return;
    const NSWorkspace = objc.getClass("NSWorkspace") orelse return;
    const NSNotificationCenter = objc.getClass("NSNotificationCenter") orelse return;

    const workspace = NSWorkspace.msgSend(objc.Object, "sharedWorkspace", .{});
    const workspace_notification_center = workspace.msgSend(objc.Object, "notificationCenter", .{});
    const default_notification_center = NSNotificationCenter.msgSend(objc.Object, "defaultCenter", .{});
    workspace_notification_center.msgSend(void, "removeObserver:", .{observer});
    default_notification_center.msgSend(void, "removeObserver:", .{observer});
    observer.msgSend(void, "release", .{});
    g_workspace_observer = null;
}

/// The usable display frame (menu bar / dock excluded), CG coordinates.
fn mainDisplayFrame() shim.bw_frame {
    const NSScreen = objc.getClass("NSScreen") orelse return .{
        .x = 0,
        .y = 0,
        .w = 0,
        .h = 0,
    };

    // screens[0] is the primary display at the CG origin; mainScreen follows
    // the key window and would flip against the wrong height.
    const screens = NSScreen.msgSend(objc.Object, "screens", .{});
    if (screens.msgSend(usize, "count", .{}) == 0) return .{
        .x = 0,
        .y = 0,
        .w = 0,
        .h = 0,
    };
    const screen = screens.msgSend(objc.Object, "objectAtIndex:", .{@as(usize, 0)});

    const visible = screen.msgSend(NSRect, "visibleFrame", .{});
    const full = screen.msgSend(NSRect, "frame", .{});

    std.debug.assert(visible.size.width >= 0);
    std.debug.assert(visible.size.height >= 0);

    // AppKit uses bottom-left origin; CG uses top-left.
    const cg_y = full.size.height - visible.origin.y - visible.size.height;
    const frame: shim.bw_frame = .{
        .x = visible.origin.x,
        .y = cg_y,
        .w = visible.size.width,
        .h = visible.size.height,
    };
    std.debug.assert(frame.w >= 0);
    std.debug.assert(frame.h >= 0);
    return frame;
}

/// Prompt for Accessibility permission in System Settings.
fn axPrompt() void {
    const NSDictionary = objc.getClass("NSDictionary") orelse {
        _ = c.AXIsProcessTrustedWithOptions(null);
        return;
    };
    const NSNumber = objc.getClass("NSNumber") orelse {
        _ = c.AXIsProcessTrustedWithOptions(null);
        return;
    };

    const enabled = NSNumber.msgSend(objc.Object, "numberWithBool:", .{true});
    const options = NSDictionary.msgSend(objc.Object, "dictionaryWithObject:forKey:", .{
        enabled,
        nsString("AXTrustedCheckOptionPrompt"),
    });
    const options_value = options.value orelse return;

    std.debug.assert(enabled.value != null);
    std.debug.assert(options.value != null);
    _ = c.AXIsProcessTrustedWithOptions(@ptrCast(options_value));
}

/// The app's AX-focused window ID, or null when it has none or did not answer
/// within `timeout_seconds`.
fn focusedWindowId(pid: i32, timeout_seconds: f32) ?u32 {
    std.debug.assert(pid > 0);
    std.debug.assert(timeout_seconds > 0);

    const app = c.AXUIElementCreateApplication(pid) orelse return null;
    defer c.CFRelease(@ptrCast(app));
    _ = c.AXUIElementSetMessagingTimeout(app, timeout_seconds);

    const ax = ax_mod.strings() orelse return null;
    const focused_attr = ax.focused_window_attr;

    var focused: c.AXUIElementRef = null;
    trace.countAx();
    const err = c.AXUIElementCopyAttributeValue(
        app,
        focused_attr,
        @ptrCast(&focused),
    );
    if (err != c.kAXErrorSuccess or focused == null) return null;
    const focused_ref = focused orelse return null;
    defer c.CFRelease(@ptrCast(focused_ref));

    var wid: u32 = 0;
    trace.countAx();
    _ = _AXUIElementGetWindow(focused_ref, &wid);
    if (wid == 0) return null;

    return wid;
}

/// Check if a window currently appears in the on-screen CG window list.
/// This excludes desktop elements and naturally filters background tabs.
fn isInOnScreenWindowList(target_wid: u32) bool {
    std.debug.assert(target_wid > 0);

    const options: cg_extra.CGWindowListOption =
        cg_extra.kCGWindowListOptionOnScreenOnly | cg_extra.kCGWindowListExcludeDesktopElements;
    trace.countWindowList();
    const list = cg_extra.CGWindowListCopyWindowInfo(options, cg_extra.kCGNullWindowID) orelse return false;
    defer c.CFRelease(@ptrCast(list));

    const count = c.CFArrayGetCount(list);
    std.debug.assert(count >= 0);
    var i: c.CFIndex = 0;
    while (i < count) : (i += 1) {
        const info_any = c.CFArrayGetValueAtIndex(list, i) orelse continue;
        const info: c.CFDictionaryRef = @ptrCast(info_any);
        const wid_ref_any = c.CFDictionaryGetValue(info, cg_extra.kCGWindowNumber) orelse continue;
        const wid_ref: c.CFNumberRef = @ptrCast(wid_ref_any);

        var wid: u32 = 0;
        const ok = c.CFNumberGetValue(wid_ref, c.kCFNumberSInt32Type, &wid);
        if (ok == 0) continue;
        if (!cgWindowInfoVisible(info)) continue;
        if (wid == target_wid) return true;
    }

    return false;
}

fn cgWindowInfoVisible(info: c.CFDictionaryRef) bool {
    const alpha_ref_any = c.CFDictionaryGetValue(info, cg_extra.kCGWindowAlpha) orelse return true;
    const alpha_ref: c.CFNumberRef = @ptrCast(alpha_ref_any);

    var alpha: c.CGFloat = 1;
    const ok = c.CFNumberGetValue(alpha_ref, c.kCFNumberCGFloatType, &alpha);
    if (ok == 0) return true;
    return alpha > 0.01;
}

/// Resolve the topmost managed layer-0 window under a pointer-down location.
/// CG's list is front-to-back, so skipping unmanaged overlays still reaches
/// the actual window below them. Binding the drag candidate here lets the
/// first real leftMouseDragged event establish exact per-window ownership;
/// a mouse button merely held elsewhere never authorizes geometry adoption.
fn managedWindowAtPoint(point: c.CGPoint) ?u32 {
    const options: cg_extra.CGWindowListOption =
        cg_extra.kCGWindowListOptionOnScreenOnly | cg_extra.kCGWindowListExcludeDesktopElements;
    trace.countWindowList();
    const list = cg_extra.CGWindowListCopyWindowInfo(options, cg_extra.kCGNullWindowID) orelse return null;
    defer c.CFRelease(@ptrCast(list));

    const count = c.CFArrayGetCount(list);
    std.debug.assert(count >= 0);
    var i: c.CFIndex = 0;
    while (i < count) : (i += 1) {
        const info_any = c.CFArrayGetValueAtIndex(list, i) orelse continue;
        const info: c.CFDictionaryRef = @ptrCast(info_any);
        if (!cgWindowInfoVisible(info)) continue;

        const layer_ref_any = c.CFDictionaryGetValue(info, cg_extra.kCGWindowLayer) orelse continue;
        const layer_ref: c.CFNumberRef = @ptrCast(layer_ref_any);
        var layer: i32 = 0;
        if (c.CFNumberGetValue(layer_ref, c.kCFNumberSInt32Type, &layer) == 0 or layer != 0) continue;

        const wid_ref_any = c.CFDictionaryGetValue(info, cg_extra.kCGWindowNumber) orelse continue;
        const wid_ref: c.CFNumberRef = @ptrCast(wid_ref_any);
        var wid: u32 = 0;
        if (c.CFNumberGetValue(wid_ref, c.kCFNumberSInt32Type, &wid) == 0) continue;
        if (managedWindow(wid) == null) continue;

        const bounds_ref_any = c.CFDictionaryGetValue(info, cg_extra.kCGWindowBounds) orelse continue;
        const bounds_ref: c.CFDictionaryRef = @ptrCast(bounds_ref_any);
        var bounds: c.CGRect = std.mem.zeroes(c.CGRect);
        if (!c.CGRectMakeWithDictionaryRepresentation(bounds_ref, &bounds)) continue;

        const inside_x = point.x >= bounds.origin.x and point.x <= bounds.origin.x + bounds.size.width;
        const inside_y = point.y >= bounds.origin.y and point.y <= bounds.origin.y + bounds.size.height;
        if (inside_x and inside_y) return wid;
    }

    return null;
}

const BoundedSnapshotResult = struct {
    count: usize,
    truncated: bool,
};

/// Raise and focus a window, then activate its owning app, on the app's
/// writer queue. The last-focused process updates now so the next request
/// sees this switch.
fn focusWindow(pid: i32, wid: u32) void {
    std.debug.assert(pid > 0);
    std.debug.assert(wid > 0);

    if (managedWindowSpace(wid)) |space| {
        if (g_state.native_topology.observedWorkspace(space.display_id) == null) return;
    }

    const is_same_process = g_last_focused_pid == pid;
    if (!ax_writer.focus(pid, wid, is_same_process)) return;

    g_last_focused_pid = pid;
    g_last_focused_window_id = wid;
}

/// Carbon PSN lookup. Deprecated since 10.9 but still exported and functional;
/// not present in the aggregated C header surface, so declared directly.
extern fn GetProcessForPID(pid: i32, psn: *skylight.ProcessSerialNumber) c_int;

/// kCPSUserGenerated — marks the activation as user-driven so the WindowServer
/// honors the focus change. Not a public constant; value from CoreGraphics CPS.
const kCPSUserGenerated: u32 = 0x200;

/// Move keyboard focus by making the target the front process and posting the
/// two focus event records SkyLight expects (yabai's mechanism). This actually
/// moves input focus, unlike NSRunningApplication.activate on modern macOS.
/// Returns false if the SkyLight symbols or the process's PSN are unavailable.
fn setFrontProcessViaSkylight(pid: i32, wid: u32) bool {
    var psn: skylight.ProcessSerialNumber = .{ .high = 0, .low = 0 };
    if (GetProcessForPID(pid, &psn) != 0) {
        log.debug("focus activation: GetProcessForPID failed pid={d}", .{pid});
        return false;
    }
    return setFrontProcessViaSkylightPsn(&psn, wid);
}

fn isAppUnresponsiveViaSkylight(pid: i32) bool {
    const sky = &(g_sky orelse return false);
    return sky.isAppUnresponsive(pid);
}

fn setFrontProcessViaSkylightPsn(psn: *skylight.ProcessSerialNumber, wid: u32) bool {
    const sky = g_sky orelse return false;
    const set_front = sky.setFrontProcessWithOptions orelse return false;
    const post_event = sky.postEventRecordTo orelse return false;

    if (set_front(psn, wid, kCPSUserGenerated) != 0) {
        log.debug("focus activation: SLPSSetFrontProcessWithOptions failed wid={d}", .{wid});
        return false;
    }

    var focus_event = focus_follows_mouse.keyWindowEventRecord(wid, 0x01);
    if (post_event(psn, &focus_event) != 0) return false;
    var raise_event = focus_follows_mouse.keyWindowEventRecord(wid, 0x02);
    return post_event(psn, &raise_event) == 0;
}

fn postSameProcessFocusEvent(
    psn: *skylight.ProcessSerialNumber,
    wid: u32,
    subtype: u8,
) bool {
    const sky = g_sky orelse return false;
    const post_event = sky.postEventRecordTo orelse return false;
    var event = focus_follows_mouse.sameProcessEventRecord(wid, subtype);
    return post_event(psn, &event) == 0;
}

fn applyReadiness(pid: i32, wid: u32, observation: window_readiness.Observation) void {
    const readiness: WindowReadiness = switch (observation.answer) {
        .reject => .reject,
        .ready => .ready,
        .pending => .pending,
        .gone => {
            if (observation.purpose == .cleanup) return removeUnmanageableWindow(pid, wid, "missing-windowserver");
            log.debug("{s}: window gone pid={d} wid={d}", .{ @tagName(observation.purpose), pid, wid });
            dispatchStateEvent(.{ .window_candidate_destroyed = wid });
            return;
        },
    };

    switch (observation.purpose) {
        .pending_role => dispatchStateEvent(.{ .pending_role_observed = .{
            .window_id = wid,
            .readiness = readiness,
            .is_resizable = observation.is_resizable,
        } }),
        .deferred => dispatchStateEvent(.{ .deferred_window_observed = .{
            .window_id = wid,
            .readiness = readiness,
            .is_visible = isVisibleOnScreen(wid),
            .is_resizable = observation.is_resizable,
        } }),
        .cleanup => if (readiness == .reject) removeUnmanageableWindow(pid, wid, "should-manage=false"),
    }
}

/// Cleanup found the window no longer manageable. Its answer arrives after
/// the pass, so skip a window that left or changed hands since.
fn removeUnmanageableWindow(pid: i32, wid: u32, comptime reason: []const u8) void {
    const win = managedWindow(wid) orelse return;
    if (win.pid != pid) return;

    log.debug("cleanup: removing wid={d} pid={d} reason=" ++ reason, .{ wid, pid });
    removeWindow(wid);
    retile();
}

/// Enumerate layer-0 windows for regular applications.
///
/// Runtime discovery stays on-screen-only; startup can request all Spaces and
/// then validate inactive candidates through AX and SkyLight before adoption.
/// Uses a per-call PID cache to avoid redundant osutil.isRegularApp calls.
/// Electron apps spawn many XPC helper processes (renderers, GPU process) that
/// share the CGWindowList but have Prohibited activation policy. Caching the
/// accept/reject decision per PID avoids an ObjC message send for every window
/// belonging to the same rejected process.
fn enumerateWindows(
    out: []shim.bw_window_info,
    on_screen_only: bool,
) BoundedSnapshotResult {
    if (out.len == 0) return .{ .count = 0, .truncated = true };
    const out_buf = out;

    const scope = if (on_screen_only)
        cg_extra.kCGWindowListOptionOnScreenOnly
    else
        cg_extra.kCGWindowListOptionAll;
    const options: cg_extra.CGWindowListOption = scope | cg_extra.kCGWindowListExcludeDesktopElements;
    trace.countWindowList();
    const window_list = cg_extra.CGWindowListCopyWindowInfo(options, cg_extra.kCGNullWindowID) orelse
        return .{ .count = 0, .truncated = false };
    defer c.CFRelease(@ptrCast(window_list));

    const total = c.CFArrayGetCount(window_list);
    std.debug.assert(total >= 0);

    // Per-call PID caches to fast-path repeated lookups.
    const pid_cache_capacity = 64;
    var accepted_pids: [pid_cache_capacity]i32 = undefined;
    var accepted_pid_count: usize = 0;
    var rejected_pids: [pid_cache_capacity]i32 = undefined;
    var rejected_pid_count: usize = 0;

    var count: usize = 0;
    var truncated = false;
    var i: c.CFIndex = 0;
    while (i < total) : (i += 1) {
        const info_any = c.CFArrayGetValueAtIndex(window_list, i) orelse continue;
        const info: c.CFDictionaryRef = @ptrCast(info_any);

        if (!cgWindowInfoVisible(info)) continue;

        const wid_ref_any = c.CFDictionaryGetValue(info, cg_extra.kCGWindowNumber) orelse continue;
        const wid_ref: c.CFNumberRef = @ptrCast(wid_ref_any);
        var wid: u32 = 0;
        _ = c.CFNumberGetValue(wid_ref, c.kCFNumberSInt32Type, &wid);

        var layer: i32 = 0;
        if (c.CFDictionaryGetValue(info, cg_extra.kCGWindowLayer)) |layer_ref_any| {
            const layer_ref: c.CFNumberRef = @ptrCast(layer_ref_any);
            _ = c.CFNumberGetValue(layer_ref, c.kCFNumberSInt32Type, &layer);
        }
        if (layer != 0) continue;
        if (managedWindow(wid) != null) continue;

        const pid_ref_any = c.CFDictionaryGetValue(info, cg_extra.kCGWindowOwnerPID) orelse continue;
        const pid_ref: c.CFNumberRef = @ptrCast(pid_ref_any);
        var pid: i32 = 0;
        _ = c.CFNumberGetValue(pid_ref, c.kCFNumberSInt32Type, &pid);
        if (pid <= 0) continue;

        // Fast-path: check per-call caches before the ObjC message send.
        if (pidInCache(pid, &rejected_pids, rejected_pid_count)) continue;
        if (!pidInCache(pid, &accepted_pids, accepted_pid_count)) {
            if (!osutil.isRegularApp(pid)) {
                if (rejected_pid_count < pid_cache_capacity) {
                    rejected_pids[rejected_pid_count] = pid;
                    rejected_pid_count += 1;
                }
                continue;
            }
            if (accepted_pid_count < pid_cache_capacity) {
                accepted_pids[accepted_pid_count] = pid;
                accepted_pid_count += 1;
            }
        }

        var bounds: c.CGRect = std.mem.zeroes(c.CGRect);
        if (c.CFDictionaryGetValue(info, cg_extra.kCGWindowBounds)) |bounds_ref_any| {
            const bounds_ref: c.CFDictionaryRef = @ptrCast(bounds_ref_any);
            _ = c.CGRectMakeWithDictionaryRepresentation(bounds_ref, &bounds);
        }
        if (bounds.size.width < 1 or bounds.size.height < 1) continue;

        if (count == out_buf.len) {
            truncated = true;
            break;
        }

        out_buf[count] = .{
            .wid = wid,
            .pid = pid,
            .x = bounds.origin.x,
            .y = bounds.origin.y,
            .w = bounds.size.width,
            .h = bounds.size.height,
        };
        count += 1;
    }

    std.debug.assert(count <= out_buf.len);
    return .{ .count = count, .truncated = truncated };
}

fn pidInCache(pid: i32, cache: []const i32, count: usize) bool {
    return std.mem.findScalar(i32, cache[0..count], pid) != null;
}

fn wakerPerform(info: ?*anyopaque) callconv(.c) void {
    _ = info;
    drainEvents();
}

fn initWakerSource() void {
    if (g_waker_source.load(.acquire) != null) return;

    var context: c.CFRunLoopSourceContext = std.mem.zeroes(c.CFRunLoopSourceContext);
    context.perform = wakerPerform;

    const source = c.CFRunLoopSourceCreate(null, 0, &context) orelse return;
    const run_loop = c.CFRunLoopGetMain();
    c.CFRunLoopAddSource(run_loop, source, c.kCFRunLoopCommonModes);
    // Publish after adding to the run loop so background threads never signal
    // an unattached source.
    g_waker_source.store(source, .release);
    // Drain events queued before the source existed.
    g_waker_pending.store(true, .seq_cst);
    c.CFRunLoopSourceSignal(source);
    if (run_loop != null) c.CFRunLoopWakeUp(run_loop);
}

fn signalWaker() void {
    // Coalesce burst pushes into one CFRunLoop wake; drainEvents clears this
    // with seq_cst before popping the event and IPC queues so no push is lost.
    if (g_waker_pending.swap(true, .seq_cst)) return;
    if (g_waker_source.load(.acquire)) |source| {
        c.CFRunLoopSourceSignal(source);
    }
    const run_loop = c.CFRunLoopGetMain();
    if (run_loop != null) {
        c.CFRunLoopWakeUp(run_loop);
    }
}

/// Display link frame handler for `display_id`.
fn animationFrame(display_id: u32, anchor_ns: i128, target_ns: i128) void {
    const animating_before = g_animator.active().len;
    g_animator.tick(display_id, anchor_ns, target_ns);
    const niri_tick = g_niri_scroll.tick(display_id, anchor_ns, target_ns);
    if (niri_tick) |tick_res| {
        applyNiriScrollTick(display_id, tick_res);
    }
    if (dim.enabled) {
        // A finished animation needs a full snapshot to land on the final frame.
        if (g_animator.active().len < animating_before or (niri_tick != null and niri_tick.?.settled)) {
            pushDimSnapshot();
        } else if (g_animator.active().len > 0 or niri_tick != null) {
            followAnimationsWithDim();
        }
    }
    if (!g_animator.isAnimatingOnDisplay(display_id) and !g_niri_scroll.isAnimatingOnDisplay(display_id)) {
        display_link.pause(display_id);
    }
}

fn ensureAnimationFrames(display_id: u32) void {
    if (!g_animator.isAnimatingOnDisplay(display_id) and !g_niri_scroll.isAnimatingOnDisplay(display_id)) return;
    if (display_link.start(display_id)) return;
    // Without frames the animations would never finish, and in-flight windows
    // ignore their own move events. Place each one at its final frame now.
    g_animator.finishOnDisplay(display_id);
    g_niri_scroll.cancelDisplay(display_id);
    if (dim.enabled) pushDimSnapshot();
}

fn warmDisplayLinks() void {
    if (!g_config.animation.enabled) return;
    for (g_displays[0..g_display_count]) |display| {
        display_link.warm(display.id);
    }
}

/// Whether `frame`'s center lies on `display_id` rather than another attached
/// display. Used to place cross-display moves directly instead of animating
/// them across display boundaries where macOS clamps oversized frames.
fn frameOnDisplay(frame: window_mod.Window.Frame, display_id: u32) bool {
    const cx = frame.x + frame.width / 2.0;
    const cy = frame.y + frame.height / 2.0;
    for (g_displays[0..g_display_count]) |display| {
        const b = display.full;
        if (cx >= b.x and cx < b.x + b.w and cy >= b.y and cy < b.y + b.h) {
            return display.id == display_id;
        }
    }
    return true;
}

fn rolePollTimerTick(context: ?*anyopaque) callconv(.c) void {
    _ = context;
    bw_emit_event(shim.BW_EVENT_ROLE_POLL_TICK, 0, 0);
}

/// Avoid waking the main-thread drain when the polled topology is unchanged.
fn nativeSpaceTopologyPollTimerTick(context: ?*anyopaque) callconv(.c) void {
    _ = context;

    // Keyboard tab switches emit no notification and still need this heartbeat.
    if (hasWindowTabGroups() or nativeSpaceTopologyDiverged()) {
        bw_emit_event(shim.BW_EVENT_NATIVE_TOPOLOGY_POLL_TICK, 0, 0);
    }
}

fn rebuildTilingStatesForConfig() void {
    var rebuild: state_mod.LayoutRebuild = .{
        .kind = g_config.layout,
        .split_mode = g_state.bsp_split_mode,
        .insert_child = g_config.new_window_split,
        .insert_point = g_state.bsp_insert_point,
        .split_ratio = g_config.bsp_split_ratio,
        .niri_options = g_config.niri.toLayoutOptions(),
    };
    for (g_state.spaces.spaces[0..g_state.spaces.space_count]) |ws| {
        if (!rebuild.addSpace(ws.key, displayContentFrame(ws.display_id), displayInnerGap(ws.display_id))) {
            log.err("layout rebuild rejected workspace={d}", .{ws.workspace_id});
            return;
        }
    }
    dispatchStateEvent(.{ .rebuild_layout = &rebuild });
}

fn applyReloadedConfig(next: ConfigRuntime) void {
    std.debug.assert(config_mod.workspaceCount(&next.config) == workspaceCount());

    var replacement = next;
    replacement.config.applyKeybinds(&replacement.keybind_table);

    var previous = g_config_runtime.?;
    const layout_changed = previous.config.layout != replacement.config.layout;
    g_config_runtime = replacement;
    g_config = replacement.config;
    resolveDisplaySettings();
    setMouseEventTapEnabled(g_config.focus_follows_mouse);
    if (g_config.focus_follows_mouse and !g_sky.?.supportsWindowHitTesting()) {
        log.warn("focus follows mouse: SLSFindWindowAndOwner fallback unavailable; event window IDs are required", .{});
    }
    dispatchStateEvent(.{ .configure_layout_interaction = .{
        .split_mode = g_config.bsp_split,
        .insert_point = g_config.bsp_insert_point,
        .kind = g_config.layout,
        .insert_child = g_config.new_window_split,
        .split_ratio = g_config.bsp_split_ratio,
        .niri_options = g_config.niri.toLayoutOptions(),
    } });
    g_animator.finishAll();
    g_niri_scroll.finishAll();
    g_animator.init(g_config.animation);
    g_niri_scroll.setParams(.{
        .stiffness = g_config.niri.spring_stiffness,
        .damping_ratio = g_config.niri.spring_damping_ratio,
    });
    if (g_config.animation.enabled) warmDisplayLinks() else display_link.invalidateAll();
    dim.configure(g_config.dimmed_inactive);
    loginitem.reconcile(g_config.start_at_login);
    configureSwipeEventTap(g_config.swipe.enabled);
    configureNiriMultitouch();
    syncConfigWatcher();

    // Preserve BSP topology and runtime split edits for ordinary config saves.
    // Only changing the layout algorithm requires reconstructing state.
    if (layout_changed) rebuildTilingStatesForConfig();
    statusbar.updateWorkspaceMenu(workspaceCount(), &g_config);
    statusbar.updateSettings(g_allocator, &g_config);
    updateStatusBar();
    retile();
    if (dim.enabled) pushDimSnapshot();

    previous.deinit();
    log.info("config reloaded from {s}", .{g_config_paths.?.dir});
}

var g_config_error_generation: usize = 0;

fn restoreStatusBarAfterConfigError(context: ?*anyopaque) callconv(.c) void {
    const generation = @intFromPtr(context orelse return);
    if (generation == g_config_error_generation) updateStatusBar();
}

fn notifyConfigReloadFailed(message: [*:0]const u8) void {
    statusbar.setMessage("⚠ Config reload failed");
    statusbar.setConfigStatus(false, message);
    g_config_error_generation +%= 1;
    if (g_config_error_generation == 0) g_config_error_generation = 1;
    c.dispatch_after_f(
        c.dispatch_time(c.DISPATCH_TIME_NOW, 4 * c.NSEC_PER_SEC),
        cg_extra.dispatch_get_main_queue(),
        @ptrFromInt(g_config_error_generation),
        restoreStatusBarAfterConfigError,
    );
}

fn reloadConfig() bool {
    const paths = g_config_paths orelse return false;
    var next = ConfigRuntime.init(g_allocator, paths, false) catch |err| {
        log.err("config reload failed, keeping current config: {}", .{err});
        notifyConfigReloadFailed("Configuration is invalid; previous settings kept");
        return false;
    };
    if (!canApplyLive(&next.config)) {
        watchFailedModules(next.module_paths);
        next.deinit();
        return false;
    }
    applyReloadedConfig(next);
    statusbar.setConfigStatus(true, "Configuration reloaded successfully");
    return true;
}

// Reports the failure itself.
fn canApplyLive(config: *const config_mod.Config) bool {
    const configured_count = config_mod.workspaceCount(config);
    if (configured_count == workspaceCount()) return true;

    log.err("config reload cannot change workspace count ({d} running, {d} configured); restart to apply it", .{
        workspaceCount(),
        configured_count,
    });
    notifyConfigReloadFailed("Workspace count changed; restart BobrWM to apply it");
    return false;
}

fn syncConfigWatcher() void {
    const paths = g_config_paths orelse return;
    if (g_config.auto_reload_config) {
        g_config_watcher.start(paths.lua, configFileChanged);
        g_settings_watcher.start(paths.json, configFileChanged);
        g_module_watchers.replace(g_allocator, g_config_runtime.?.module_paths, configFileChanged) catch
            log.warn("could not watch all Lua modules; changes may need a manual reload", .{});
    } else {
        g_config_watcher.stop();
        g_settings_watcher.stop();
        g_module_watchers.deinit(g_allocator);
    }
}

fn watchFailedModules(paths: []const [:0]const u8) void {
    if (!g_config.auto_reload_config) return;
    g_module_watchers.add(g_allocator, paths, configFileChanged) catch
        log.warn("could not watch failed Lua modules; fixes may need a manual reload", .{});
}

// TODO(zon-migration): remove once config.zon users have migrated.
/// bobrwm no longer reads `config.zon`; point the user at the converter
/// instead of silently running on defaults.
fn warnIfUnmigrated() void {
    const paths = g_config_paths orelse return;
    if (!config_load.hasUnmigratedZon(paths)) return;
    log.warn("{s} is no longer read; run `{s}` to convert it to init.lua", .{ paths.zon, config_load.migrate_command });
    statusbar.setConfigStatus(false, "config.zon is no longer read. Run `" ++ config_load.migrate_command ++ "` to convert it.");
}

fn configFileChanged() void {
    _ = reloadConfig();
}

fn setRolePolling(enabled: bool) void {
    if (!enabled) {
        if (g_role_poll_source) |source| {
            c.dispatch_source_cancel(source);
            c.dispatch_release(.{ ._ds = source });
            g_role_poll_source = null;
        }
        return;
    }

    if (g_role_poll_source != null) return;

    const source = c.dispatch_source_create(
        cg_extra.DISPATCH_SOURCE_TYPE_TIMER(),
        0,
        0,
        cg_extra.dispatch_get_main_queue(),
    );
    if (source == null) return;

    c.dispatch_source_set_timer(
        source,
        c.dispatch_time(c.DISPATCH_TIME_NOW, @as(i64, role_poll_interval_ms) * c.NSEC_PER_MSEC),
        role_poll_interval_ms * c.NSEC_PER_MSEC,
        @as(u64, 20) * c.NSEC_PER_MSEC,
    );
    c.dispatch_source_set_event_handler_f(source, rolePollTimerTick);
    c.dispatch_resume(.{ ._ds = source });
    g_role_poll_source = source;
}

fn setNativeSpaceTopologyPolling(enabled: bool) void {
    if (!enabled) {
        if (g_native_space_topology_poll_source) |source| {
            c.dispatch_source_cancel(source);
            c.dispatch_release(.{ ._ds = source });
            g_native_space_topology_poll_source = null;
        }
        return;
    }

    if (g_native_space_topology_poll_source != null) return;

    const source = c.dispatch_source_create(
        cg_extra.DISPATCH_SOURCE_TYPE_TIMER(),
        0,
        0,
        cg_extra.dispatch_get_main_queue(),
    ) orelse return;
    const interval_ns = native_space_topology_poll_interval_ms * c.NSEC_PER_MSEC;
    c.dispatch_source_set_timer(
        source,
        c.dispatch_time(c.DISPATCH_TIME_NOW, @intCast(interval_ns)),
        interval_ns,
        100 * c.NSEC_PER_MSEC,
    );
    c.dispatch_source_set_event_handler_f(source, nativeSpaceTopologyPollTimerTick);
    c.dispatch_resume(.{ ._ds = source });
    g_native_space_topology_poll_source = source;
}

fn setProcessSweep(enabled: bool) void {
    if (!enabled) {
        if (g_process_sweep_source) |source| {
            c.dispatch_source_cancel(source);
            c.dispatch_release(.{ ._ds = source });
            g_process_sweep_source = null;
        }
        return;
    }

    if (g_process_sweep_source != null) return;

    const source = c.dispatch_source_create(
        cg_extra.DISPATCH_SOURCE_TYPE_TIMER(),
        0,
        0,
        cg_extra.dispatch_get_main_queue(),
    ) orelse return;
    const interval_ns = process_sweep_interval_ms * c.NSEC_PER_MSEC;
    c.dispatch_source_set_timer(
        source,
        c.dispatch_time(c.DISPATCH_TIME_NOW, @intCast(interval_ns)),
        interval_ns,
        5 * c.NSEC_PER_SEC,
    );
    c.dispatch_source_set_event_handler_f(source, processSweepTimerTick);
    c.dispatch_resume(.{ ._ds = source });
    g_process_sweep_source = source;
}

fn processSweepTimerTick(context: ?*anyopaque) callconv(.c) void {
    _ = context;
    bw_emit_event(shim.BW_EVENT_PROCESS_SWEEP_DUE, 0, 0);
}

fn modsFromEventFlags(flags: c.CGEventFlags) u8 {
    var mods: u8 = 0;
    if ((flags & c.kCGEventFlagMaskAlternate) != 0) mods |= shim.BW_MOD_ALT;
    if ((flags & c.kCGEventFlagMaskShift) != 0) mods |= shim.BW_MOD_SHIFT;
    if ((flags & c.kCGEventFlagMaskCommand) != 0) mods |= shim.BW_MOD_CMD;
    if ((flags & c.kCGEventFlagMaskControl) != 0) mods |= shim.BW_MOD_CTRL;
    return mods;
}

fn hotkeyTapCallback(
    proxy: c.CGEventTapProxy,
    event_type: c.CGEventType,
    event: c.CGEventRef,
    refcon: ?*anyopaque,
) callconv(.c) c.CGEventRef {
    _ = proxy;
    _ = refcon;

    if (event_type == c.kCGEventTapDisabledByTimeout or event_type == c.kCGEventTapDisabledByUserInput) {
        if (g_tap_port) |tap| cg_extra.CGEventTapEnable(tap, true);
        if (g_config.focus_follows_mouse) {
            if (g_mouse_tap_port) |tap| cg_extra.CGEventTapEnable(tap, true);
        }
        return event;
    }

    if (event_type == c.kCGEventLeftMouseDown) {
        g_mouse_down_location = cg_extra.CGEventGetLocation(event);
        g_mouse_drag_event_emitted = false;
        emitMouseDown();
        return event;
    }
    if (event_type == c.kCGEventLeftMouseDragged) {
        if (!g_mouse_drag_event_emitted) {
            g_mouse_drag_event_emitted = true;
            emitMouseDragged();
        }
        return event;
    }
    if (event_type == c.kCGEventLeftMouseUp) {
        g_mouse_drag_event_emitted = false;
        emitMouseUp();
        return event;
    }
    if (event_type == c.kCGEventMouseMoved) {
        if (!g_config.focus_follows_mouse) return event;
        g_mouse_move_location = cg_extra.CGEventGetLocation(event);
        const window_id = eventWindowIdUnderPointer(event);
        if (!g_focus_follows_mouse.queueMouseMove(window_id)) return event;
        bw_emit_event(shim.BW_EVENT_MOUSE_MOVED, 0, 0);
        return event;
    }

    const flags = cg_extra.CGEventGetFlags(event);
    const keycode_raw = cg_extra.CGEventGetIntegerValueField(event, c.kCGKeyboardEventKeycode);
    const keycode: u16 = @intCast(keycode_raw);
    const mods = modsFromEventFlags(flags);

    if (handleHotkeyKeyDown(keycode, mods)) {
        return null;
    }
    return event;
}

fn setupHotkeyEventTap() void {
    const mask: c.CGEventMask =
        (@as(c.CGEventMask, 1) << @intCast(c.kCGEventKeyDown)) |
        (@as(c.CGEventMask, 1) << @intCast(c.kCGEventLeftMouseDown)) |
        (@as(c.CGEventMask, 1) << @intCast(c.kCGEventLeftMouseDragged)) |
        (@as(c.CGEventMask, 1) << @intCast(c.kCGEventLeftMouseUp));

    g_tap_port = createEventTap(c.kCGSessionEventTap, mask, c.kCGEventTapOptionDefault);
}

fn eventWindowIdUnderPointer(event: c.CGEventRef) u32 {
    const routed = cg_extra.CGEventGetIntegerValueField(
        event,
        c.kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent,
    );
    if (focus_follows_mouse.normalizeEventWindowId(routed)) |window_id| return window_id;

    const direct = cg_extra.CGEventGetIntegerValueField(
        event,
        c.kCGMouseEventWindowUnderMousePointer,
    );
    return focus_follows_mouse.normalizeEventWindowId(direct) orelse 0;
}

fn initializeMouseFocus() void {
    // The answer arrives as window_focused, which records the last focus.
    if (frontmostApplicationPid()) |pid| {
        dispatchStateEvent(.{ .app_activated = pid });
        focus_query.request(pid, .activated);
    }

    const event = cg_extra.CGEventCreate(null) orelse return;
    defer c.CFRelease(event);
    g_mouse_move_location = cg_extra.CGEventGetLocation(event);
    const window_id = g_sky.?.windowAtPoint(g_mouse_move_location) orelse return;
    if (g_focus_follows_mouse.queueMouseMove(window_id)) {
        bw_emit_event(shim.BW_EVENT_MOUSE_MOVED, 0, 0);
    }
}

fn setMouseEventTapEnabled(enabled: bool) void {
    cancelPendingMouseFocus(true, false);
    g_focus_follows_mouse.reset();

    if (g_mouse_tap_port) |tap| {
        cg_extra.CGEventTapEnable(tap, enabled);
        if (enabled) initializeMouseFocus();
        return;
    }
    if (!enabled) return;

    const mask = @as(c.CGEventMask, 1) << @intCast(c.kCGEventMouseMoved);
    g_mouse_tap_port = createEventTap(
        c.kCGAnnotatedSessionEventTap,
        mask,
        c.kCGEventTapOptionListenOnly,
    );
    if (g_mouse_tap_port == null) {
        log.warn("focus follows mouse: annotated event tap unavailable; using session event tap fallback", .{});
        g_mouse_tap_port = createEventTap(
            c.kCGSessionEventTap,
            mask,
            c.kCGEventTapOptionListenOnly,
        );
    }
    if (g_mouse_tap_port == null) {
        log.warn("focus follows mouse unavailable: all mouse event tap creation failed", .{});
        return;
    }
    initializeMouseFocus();
}

fn createEventTap(
    location: c.CGEventTapLocation,
    mask: c.CGEventMask,
    options: c.CGEventTapOptions,
) c.CFMachPortRef {
    const tap = cg_extra.CGEventTapCreate(
        location,
        c.kCGHeadInsertEventTap,
        options,
        mask,
        hotkeyTapCallback,
        null,
    ) orelse return null;

    const tap_source = c.CFMachPortCreateRunLoopSource(null, tap, 0) orelse {
        c.CFRelease(@ptrCast(tap));
        return null;
    };
    defer c.CFRelease(@ptrCast(tap_source));

    c.CFRunLoopAddSource(c.CFRunLoopGetMain(), tap_source, c.kCFRunLoopCommonModes);
    cg_extra.CGEventTapEnable(tap, true);
    return tap;
}

fn configureSwipeEventTap(enabled: bool) void {
    log.debug("swipe tap configure enabled={} reverse={} tracking={} fired={}", .{
        enabled, g_config.swipe.reverse, g_state.swipe.tracking, g_state.swipe.fired,
    });
    _ = reduceSwipeInput(.reset);
    if (g_swipe_tap_port) |tap| {
        cg_extra.CGEventTapEnable(tap, enabled);
        log.info("trackpad workspace swipes {s}", .{if (enabled) "enabled" else "disabled"});
        return;
    }
    if (!enabled) return;

    const mask: c.CGEventMask =
        (@as(c.CGEventMask, 1) << @intCast(state_mod.swipe.event_type_gesture)) |
        (@as(c.CGEventMask, 1) << @intCast(state_mod.swipe.event_type_dock_control));
    g_swipe_tap_port = cg_extra.CGEventTapCreate(
        c.kCGSessionEventTap,
        c.kCGHeadInsertEventTap,
        c.kCGEventTapOptionDefault,
        mask,
        swipeTapCallback,
        null,
    );
    const tap = g_swipe_tap_port orelse {
        log.warn("trackpad workspace swipes unavailable: session event tap creation failed", .{});
        return;
    };
    const tap_source = c.CFMachPortCreateRunLoopSource(null, tap, 0) orelse {
        c.CFRelease(@ptrCast(tap));
        g_swipe_tap_port = null;
        log.warn("trackpad workspace swipes unavailable: event tap source creation failed", .{});
        return;
    };
    defer c.CFRelease(@ptrCast(tap_source));

    c.CFRunLoopAddSource(c.CFRunLoopGetMain(), tap_source, c.kCFRunLoopCommonModes);
    cg_extra.CGEventTapEnable(tap, true);
    log.info("trackpad workspace swipes enabled macos={d}", .{skylight.macOSMajorVersion()});
}

fn reduceSwipeInput(event: state_mod.swipe.Input) state_mod.SwipeReduction {
    const reduction = state_mod.reduceSwipeInput(&g_state, .{
        .event = event,
        .settings = .{
            .reverse = g_config.swipe.reverse,
            .macos_major = skylight.macOSMajorVersion(),
        },
    });
    g_state.swipe = reduction.state;
    return reduction;
}

fn swipeTapCallback(
    proxy: c.CGEventTapProxy,
    event_type: c.CGEventType,
    event: c.CGEventRef,
    refcon: ?*anyopaque,
) callconv(.c) c.CGEventRef {
    _ = proxy;
    _ = refcon;

    if (event_type == c.kCGEventTapDisabledByTimeout or event_type == c.kCGEventTapDisabledByUserInput) {
        log.warn("swipe tap disabled reason={s} enabled={} tracking={} fired={}", .{
            if (event_type == c.kCGEventTapDisabledByTimeout) "timeout" else "user_input",
            g_config.swipe.enabled,
            g_state.swipe.tracking,
            g_state.swipe.fired,
        });
        _ = reduceSwipeInput(.reset);
        if (g_config.swipe.enabled) {
            if (g_swipe_tap_port) |tap| cg_extra.CGEventTapEnable(tap, true);
            log.debug("swipe tap re-enabled", .{});
        }
        return event;
    }

    const protocol = state_mod.swipe;
    const before = g_state.swipe;
    const outer_type = cg_extra.CGEventGetIntegerValueField(event, protocol.Field.event_type);
    if (outer_type != protocol.event_type_gesture and outer_type != protocol.event_type_dock_control) {
        logSwipeEvent(event_type, event, before, null, "unsupported_outer_type");
        return event;
    }

    const is_our_synthetic = cg_extra.CGEventGetIntegerValueField(event, protocol.Field.source_user_data) ==
        skylight.dock_swipe_event_marker;
    if (!is_our_synthetic and cg_extra.CGEventGetIntegerValueField(event, protocol.Field.source_pid) != 0) {
        logSwipeEvent(event_type, event, before, null, "foreign_process_event");
        return event;
    }

    const input: state_mod.swipe.Input = if (is_our_synthetic)
        .synthetic_dock
    else if (outer_type == protocol.event_type_gesture)
        .gesture_companion
    else blk: {
        if (cg_extra.CGEventGetIntegerValueField(event, protocol.Field.hid_type) != protocol.hid_type_dock_swipe or
            cg_extra.CGEventGetIntegerValueField(event, protocol.Field.motion) != protocol.motion_horizontal)
        {
            logSwipeEvent(event_type, event, before, null, "not_horizontal_dock_swipe");
            return event;
        }
        break :blk .{ .dock = .{
            .phase = @fromBackingInt(@intCast(cg_extra.CGEventGetIntegerValueField(event, protocol.Field.phase))),
            .progress = cg_extra.CGEventGetDoubleValueField(event, protocol.Field.progress),
            .velocity_x = cg_extra.CGEventGetDoubleValueField(event, protocol.Field.velocity_x),
        } };
    };

    const reduction = reduceSwipeInput(input);
    if (reduction.workspace_target) |target| {
        bw_emit_event(shim.BW_HK_FOCUS_WORKSPACE, 0, target.workspace_id);
    }
    logSwipeEvent(event_type, event, before, reduction, "processed");
    return switch (reduction.result.disposition) {
        .pass_through => event,
        .consume => null,
        .sanitize_terminal => blk: {
            cg_extra.CGEventSetDoubleValueField(event, protocol.Field.progress, 0);
            cg_extra.CGEventSetDoubleValueField(event, protocol.Field.velocity_x, 0);
            cg_extra.CGEventSetDoubleValueField(event, protocol.Field.velocity_y, 0);
            break :blk event;
        },
    };
}

fn logSwipeEvent(
    event_type: c.CGEventType,
    event: c.CGEventRef,
    before: state_mod.swipe.State,
    reduction: ?state_mod.SwipeReduction,
    reason: []const u8,
) void {
    if (comptime !std.log.logEnabled(.debug, .bobrwm)) return;
    const protocol = state_mod.swipe;
    const phase = cg_extra.CGEventGetIntegerValueField(event, protocol.Field.phase);
    const outer_type = cg_extra.CGEventGetIntegerValueField(event, protocol.Field.event_type);
    const result: protocol.Result = if (reduction) |value| value.result else .{};
    const after = if (reduction) |value| value.state else before;
    // Ordinary motion and companion samples add no decisions. Retain orphaned
    // physical samples: they reveal a missed beginning or premature reset.
    if (result.lifecycle == .none) {
        if (outer_type == protocol.event_type_gesture and
            phase != @backingInt(protocol.Phase.began) and
            phase != @backingInt(protocol.Phase.ended) and
            phase != @backingInt(protocol.Phase.cancelled)) return;
        if (phase == @backingInt(protocol.Phase.changed) and (before.tracking or reduction == null)) return;
    }
    const target = if (reduction) |value| value.workspace_target else null;
    const display_id = g_state.focusedDisplay();
    log.debug("swipe event ts_ns={d} type={d} outer={d} pid={d} tag={x} hid={d} motion={d} phase={d} progress={d} vx={d} vy={d} reason={s} lifecycle={s} disposition={s} tracking={}->{} fired={}->{} direction={?s} source={?s} orphan={} boundary={} display={?d} observed={?d} desired={?d} target={?d} target_display={?d} pending_epoch={?d} pending_phase={?s} queued={?d} reverse={} macos={d}", .{
        cg_extra.CGEventGetTimestamp(event),
        event_type,
        outer_type,
        cg_extra.CGEventGetIntegerValueField(event, protocol.Field.source_pid),
        cg_extra.CGEventGetIntegerValueField(event, protocol.Field.source_user_data),
        cg_extra.CGEventGetIntegerValueField(event, protocol.Field.hid_type),
        cg_extra.CGEventGetIntegerValueField(event, protocol.Field.motion),
        phase,
        cg_extra.CGEventGetDoubleValueField(event, protocol.Field.progress),
        cg_extra.CGEventGetDoubleValueField(event, protocol.Field.velocity_x),
        cg_extra.CGEventGetDoubleValueField(event, protocol.Field.velocity_y),
        reason,
        @tagName(result.lifecycle),
        @tagName(result.disposition),
        before.tracking,
        after.tracking,
        before.fired,
        after.fired,
        if (result.direction) |value| @tagName(value) else null,
        if (result.detection_source) |value| @tagName(value) else null,
        reduction != null and outer_type == protocol.event_type_dock_control and !before.tracking and
            result.lifecycle == .none and
            (phase == @backingInt(protocol.Phase.changed) or phase == @backingInt(protocol.Phase.ended) or
                phase == @backingInt(protocol.Phase.cancelled)),
        result.direction != null and target == null and display_id != null and
            g_state.desiredWorkspace(display_id.?) != null,
        display_id,
        if (display_id) |id| g_state.observedWorkspace(id) else null,
        if (display_id) |id| g_state.desiredWorkspace(id) else null,
        if (target) |value| value.workspace_id else null,
        if (target) |value| value.display_id else null,
        if (g_state.pending_switch) |pending| pending.epoch else null,
        if (g_state.pending_switch) |pending| @tagName(pending.phase) else null,
        if (g_state.queued_switch) |queued| queued.target.workspace_id else null,
        g_config.swipe.reverse,
        skylight.macOSMajorVersion(),
    });
}

fn deinitMainRunLoopSources() void {
    // Invalidating a tap's mach port also invalidates the run loop source
    // created for it, which removes that source from the main run loop.
    for ([_]*c.CFMachPortRef{ &g_tap_port, &g_swipe_tap_port, &g_mouse_tap_port }) |port| {
        const tap = port.* orelse continue;
        c.CFMachPortInvalidate(tap);
        c.CFRelease(@ptrCast(tap));
        port.* = null;
    }
    if (g_waker_source.swap(null, .acq_rel)) |source| {
        c.CFRunLoopRemoveSource(c.CFRunLoopGetMain(), source, c.kCFRunLoopCommonModes);
        c.CFRelease(@ptrCast(source));
    }
    g_waker_pending.store(false, .seq_cst);
}

// Event bridge (called from ObjC shim)

// AX cannot observe this process. AppKit publishes our own menu lifecycle on
// the main thread so suspension takes effect before menu tracking continues.
export fn bw_core_menu_tracking_changed(is_open: bool) void {
    dispatchStateEvent(.{ .menu_tracking_observed = .{
        .process_id = std.c.getpid(),
        .is_open = is_open,
    } });
}

// Thread-safe: AX observer callbacks run on per-app background threads
// and push events here.  The os_unfair_lock serialises concurrent pushes
// while the main-thread consumer (pop) is wait-free.
export fn bw_emit_event(kind: u8, pid: i32, wid: u32) void {
    bw_emit_event_detail(kind, pid, wid, 0);
}

export fn bw_emit_event_detail(kind: u8, pid: i32, wid: u32, detail: u8) void {
    var event: event_mod.Event = .{
        .kind = @fromBackingInt(@intCast(kind)),
        .detail = detail,
        .pid = pid,
        .wid = wid,
    };

    var dropped_count: ?usize = null;
    c.os_unfair_lock_lock(&g_ring_lock);
    event.enqueued_ns = @truncate(nanoTimestamp());
    if (!g_event_queue.push(event)) {
        g_event_dropped += 1;
        g_event_overflowed.store(true, .release);
        dropped_count = g_event_dropped;
    }
    c.os_unfair_lock_unlock(&g_ring_lock);
    if (dropped_count) |total_dropped| {
        log.err("event queue full, dropped event kind={s} pid={d} wid={d} total_dropped={d}", .{
            @tagName(event.kind), event.pid, event.wid, total_dropped,
        });
    }
    signalWaker();
}

/// Callback target for BWObserver.appTerminated:.
fn workspaceAppTerminated(pid: i32) void {
    std.debug.assert(pid > 0);
    bw_emit_event(shim.BW_EVENT_APP_TERMINATED, pid, 0);
}

/// Callback target for BWObserver.appLaunched:.
fn workspaceAppLaunched(pid: i32) void {
    std.debug.assert(pid > 0);
    bw_emit_event(shim.BW_EVENT_APP_LAUNCHED, pid, 0);
}

/// Callback target for BWObserver.activeAppChanged:. The focused-window
/// answer arrives later as `window_focused`.
fn workspaceActiveAppChanged(pid: i32) void {
    std.debug.assert(pid > 0);
    dispatchStateEvent(.{ .app_activated = pid });
    focus_query.request(pid, .activated);
}

/// Callback target for BWObserver.appVisibilityChanged:.
fn workspaceAppVisibilityChanged() void {
    bw_emit_event(shim.BW_EVENT_APP_VISIBILITY_CHANGED, 0, 0);
}

/// Callback target for BWObserver.spaceChanged:.
fn workspaceSpaceChanged() void {
    bw_emit_event(shim.BW_EVENT_SPACE_CHANGED, 0, 0);
}

/// Callback target for BWObserver.displayChanged:.
fn workspaceDisplayChanged() void {
    bw_emit_event(shim.BW_EVENT_DISPLAY_CHANGED, 0, 0);
}

fn emitMouseDown() void {
    bw_emit_event(shim.BW_EVENT_MOUSE_DOWN, 0, 0);
}

fn emitMouseUp() void {
    bw_emit_event(shim.BW_EVENT_MOUSE_UP, 0, 0);
}

/// Mark the first actual pointer-drag event separately from mouse-down. A
/// click held while bobrwm retiles is not a user geometry change.
fn emitMouseDragged() void {
    bw_emit_event(shim.BW_EVENT_MOUSE_DRAGGED, 0, 0);
}

/// Accept the keybind table from config. Stores a reference to caller-owned
/// storage instead of copying, so the table has no fixed size cap. Called on
/// the main thread both at startup and when config is hot-reloaded.
export fn bw_set_keybinds(binds: ?[*]const shim.bw_keybind, count: u32) void {
    const src = binds orelse {
        g_hotkey_bindings = &.{};
        return;
    };

    g_hotkey_bindings = src[0..count];
}

/// Resolve a key press against current keybinds and emit matching action.
fn handleHotkeyKeyDown(keycode: u16, mods: u8) bool {
    for (g_hotkey_bindings) |binding| {
        if (binding.keycode != keycode) continue;
        if (binding.mods != mods) continue;

        switch (dispatchForHotkeyBinding(binding)) {
            .pass_through => return false,
            .emit => |emit| {
                bw_emit_event(emit.kind, 0, emit.arg);
                return true;
            },
        }
    }
    return false;
}

// Embedded application lifecycle

/// Start the Zig window-manager core after Swift has finished launching
/// NSApplication. All state mutation remains on this AppKit main thread.
export fn bw_core_start(config_path: ?[*:0]const u8) callconv(.c) c_int {
    if (g_core_lifecycle != .uninitialized) return 1;
    g_core_lifecycle = .starting;

    startCore(if (config_path) |path| std.mem.span(path) else null) catch |err| {
        log.err("core initialization failed: {}", .{err});
        stopCore();
        return 1;
    };

    g_core_lifecycle = .running;
    return 0;
}

/// Stop the core exactly once from NSApplicationDelegate.applicationWillTerminate.
export fn bw_core_stop() callconv(.c) void {
    if (g_core_lifecycle != .running) return;
    stopCore();
}

fn startCore(config_path_arg: ?[]const u8) !void {
    logging.init();
    log.info("bobrwm starting (log_level={s})...", .{@tagName(std_options.log_level)});

    // The embedded static library must not instantiate Zig's thread-local
    // DebugAllocator runtime: ld64 rejects its under-aligned Mach-O TLS section.
    // Ghostty's embedded core likewise uses a process-lifetime global allocator.
    g_allocator = std.heap.c_allocator;

    // Claim the single-instance endpoint before config reconciliation,
    // accessibility prompts, SkyLight, or window discovery can mutate any
    // external state. A losing second launch must be completely inert.
    g_ipc = ipc.Server.init(g_allocator) catch |err| {
        log.err("IPC init failed: {}", .{err});
        return err;
    };
    g_core_stage = .ipc;
    ipc.g_dispatch = ipcDispatch;

    // -- Config --
    g_config_paths = config_load.Paths.resolve(g_allocator, config_path_arg) catch null;
    g_core_stage = .config_path;
    g_config_runtime = try ConfigRuntime.init(g_allocator, g_config_paths, true);
    g_core_stage = .config;
    g_config = g_config_runtime.?.config;

    dispatchStateEvent(.{ .configure_layout_interaction = .{
        .split_mode = g_config.bsp_split,
        .insert_point = g_config.bsp_insert_point,
        .kind = g_config.layout,
        .insert_child = g_config.new_window_split,
        .split_ratio = g_config.bsp_split_ratio,
        .niri_options = g_config.niri.toLayoutOptions(),
    } });
    g_config.applyKeybinds(&g_config_runtime.?.keybind_table);
    g_animator.init(g_config.animation);
    g_niri_scroll.setParams(.{
        .stiffness = g_config.niri.spring_stiffness,
        .damping_ratio = g_config.niri.spring_damping_ratio,
    });
    multitouch.init(wakeNiriTrackpadScroll);
    configureNiriMultitouch();
    display_link.init(animationFrame);

    // Inactive-window dimming via SkyLight (SLSSetWindowListBrightness).
    dim.configure(g_config.dimmed_inactive);
    loginitem.reconcile(g_config.start_at_login);

    app_queue.start();
    ax_writer.init(geometryWriteFailed, setFrontProcessViaSkylight);
    ax_writer.setUnresponsiveCheck(isAppUnresponsiveViaSkylight);
    focus_query.init();
    window_readiness.init();
    app_windows.init();

    // -- Accessibility check --
    if (!ax_mod.isTrusted()) {
        log.warn("accessibility not trusted — prompting user", .{});
        log.warn("after granting access, quit from the menu bar and relaunch Bobrwm.app", .{});
        axPrompt();
    }

    // -- SkyLight --
    g_sky = skylight.SkyLight.init();
    if (g_sky == null or !g_sky.?.supportsNativeSpaces()) {
        log.err("required native Space APIs are unavailable", .{});
        return error.NativeSpacesUnavailable;
    }
    if (g_sky.?.transactionOps()) |tx_ops| {
        comptime {
            std.debug.assert(@sizeOf(dim.CGPoint) == @sizeOf(skylight.CGPoint));
            std.debug.assert(@alignOf(dim.CGPoint) == @alignOf(skylight.CGPoint));
            std.debug.assert(@offsetOf(dim.CGPoint, "x") == @offsetOf(skylight.CGPoint, "x"));
            std.debug.assert(@offsetOf(dim.CGPoint, "y") == @offsetOf(skylight.CGPoint, "y"));
        }
        dim.setSlsOps(.{
            .mainConnectionID = tx_ops.mainConnectionID,
            .transactionCreate = tx_ops.transactionCreate,
            .transactionCommit = tx_ops.transactionCommit,
            .transactionMoveWindow = @ptrCast(tx_ops.transactionMoveWindow),
            .transactionOrderWindow = tx_ops.transactionOrderWindow,
        });
    }
    if (g_config.focus_follows_mouse and !g_sky.?.supportsWindowHitTesting()) {
        log.warn("focus follows mouse: SLSFindWindowAndOwner fallback unavailable; event window IDs are required", .{});
    }

    // -- Core state --
    g_core_stage = .layout;
    refreshDisplays();
    warmDisplayLinks();
    if (!waitForNativeSpaceCapacity()) {
        log.err("could not reconcile Mission Control Space count", .{});
        return error.NativeSpaceCapacityUnavailable;
    }

    const primary_id = primaryDisplayId();
    // Capture WindowServer topology before discovering windows so native Space
    // membership and the deterministic logical mapping agree from startup.
    const topology = captureNativeTopology(.native_order) orelse {
        log.err("could not map configured workspaces to Mission Control Spaces", .{});
        return error.NativeSpaceMappingUnavailable;
    };
    dispatchStateEvent(.{ .initialize_native_topology = .{
        .topology = &topology,
        .focused_display_id = primary_id,
    } });

    // -- Signal transport (handler writes only; cleanup runs on main) --
    try signal_transport.init(requestAppTermination);
    g_core_stage = .signal_transport;

    // Discovery observes each app it finds. Adoption waits for the app's
    // readiness answer, so no window is managed yet to observe apps from later.
    ax_observer.init();
    g_core_stage = .ax_observer;

    // -- Discover existing windows and tile --
    placeHiddenWindowsByRule();
    captureWorkspaceApplicationInventory();
    // The app frontmost at launch never reports an activation.
    if (frontmostApplicationPid()) |pid| dispatchStateEvent(.{ .app_activated = pid });
    discoverWindows(.runtime);
    retileAllDisplays();

    // Register runtime ObjC classes (BWObserver / BWLaunchGate) before
    // any code does objc.getClass on them.
    objc_classes.register(g_allocator, .{
        .app_launched = workspaceAppLaunched,
        .app_terminated = workspaceAppTerminated,
        .active_app_changed = workspaceActiveAppChanged,
        .app_visibility_changed = workspaceAppVisibilityChanged,
        .space_changed = workspaceSpaceChanged,
        .display_changed = workspaceDisplayChanged,
    });
    initWorkspaceObservers();
    g_core_stage = .workspace_observer;
    // Discovery can block for seconds before the activation observer
    // exists, so an app switch in that window was never reported.
    if (frontmostApplicationPid()) |pid| {
        if (!isActiveProcess(pid)) workspaceActiveAppChanged(pid);
    }

    // -- Sources (CGEventTap, waker, IPC) --
    initWakerSource();
    configureSwipeEventTap(g_config.swipe.enabled);
    setupHotkeyEventTap();
    setMouseEventTapEnabled(g_config.focus_follows_mouse);
    setNativeSpaceTopologyPolling(true);
    setProcessSweep(true);
    watchdog.start();
    try g_ipc_transport.start(g_ipc.fd, signalWaker);
    g_core_stage = .ipc_transport;
    refreshRolePolling();

    // Status bar (zig-objc) --
    statusbar.init(
        workspaceCount(),
        &g_config,
        if (g_config_paths) |paths| paths.lua.ptr else null,
        .{
            .retile = statusBarRetile,
            .open_config = statusBarOpenConfig,
            .reload_config = statusBarReloadConfig,
            .set_settings = statusBarSetSettings,
            .set_app_rules = statusBarSetAppRules,
            .switch_to_workspace = statusBarSwitchToWorkspace,
            .quit = statusBarQuit,
        },
        g_allocator,
    );
    g_core_stage = .statusbar;
    // TODO(zon-migration): remove once config.zon users have migrated.
    warnIfUnmigrated();
    updateStatusBar();
    spaces_settings.start(if (g_sky) |*sky| sky else null);

    // Watch after the status bar exists: reloads update its menu. Startup can
    // no longer fail past this point, so a failed start never leaves sources
    // pointing at freed config state.
    syncConfigWatcher();

    log.info("core initialized", .{});
}

fn stopCore() void {
    if (g_core_lifecycle == .stopping or g_core_lifecycle == .stopped) return;
    g_core_lifecycle = .stopping;

    g_config_watcher.stop();
    g_settings_watcher.stop();
    g_module_watchers.deinit(g_allocator);
    if (coreReached(.statusbar)) {
        statusbar.deinit();
    }
    if (coreReached(.ipc_transport)) {
        g_ipc_transport.stop();
    }
    setRolePolling(false);
    setNativeSpaceTopologyPolling(false);
    setProcessSweep(false);
    spaces_settings.stop();
    watchdog.stop();
    if (coreReached(.ax_observer)) {
        setMouseEventTapEnabled(false);
    }
    display_link.invalidateAll();
    if (coreReached(.layout)) {
        g_animator.finishAll();
        g_niri_scroll.finishAll();
        multitouch.deinit();
    }
    // Stop and drain every background producer before releasing g_waker_source
    // so no in-flight callback can signal a freed CFRunLoopSourceRef.
    if (coreReached(.ax_observer)) {
        ax_observer.deinit();
    }
    app_queue.stop();
    deinitMainRunLoopSources();
    if (coreReached(.workspace_observer)) {
        deinitWorkspaceObservers();
        objc_classes.deinit();
    }
    resetDimming();
    dim.setSlsOps(null);
    g_bundle_ids.deinit(g_allocator);
    g_bundle_ids = .{};
    if (coreReached(.signal_transport)) {
        signal_transport.deinit();
    }
    if (coreReached(.layout)) {
        g_layout_entries.deinit(g_allocator);
        g_niri_entries.deinit(g_allocator);
    }
    if (coreReached(.config)) {
        g_config_runtime.?.deinit();
        g_config_runtime = null;
    }
    if (coreReached(.config_path)) {
        if (g_config_paths) |paths| paths.deinit(g_allocator);
        g_config_paths = null;
    }
    if (coreReached(.ipc)) {
        g_ipc.deinit(g_allocator);
        ipc.g_dispatch = null;
    }

    g_core_stage = .none;
    g_core_lifecycle = .stopped;
}

fn coreReached(stage: CoreStage) bool {
    std.debug.assert(stage != .none);
    return @backingInt(g_core_stage) >= @backingInt(stage);
}

// Exported callbacks (called from ObjC shim on main thread)

/// Drain the event ring buffer — called by the CFRunLoopSource waker.
fn drainEvents() void {
    std.debug.assert(!g_event_drain_active);
    g_event_drain_active = true;
    defer g_event_drain_active = false;
    g_waker_pending.store(false, .seq_cst);
    g_adoption_on_screen = null;
    defer g_adoption_on_screen = null;

    const drain_span = trace.begin("drain");
    const drain_scope = watchdog.begin("drain", 0, 0);
    defer watchdog.end(drain_scope);

    if (!nativeSwitchPending()) {
        const tabs_scope = watchdog.begin("refresh tab groups", 0, 0);
        refreshTabGroupActiveTabs();
        watchdog.end(tabs_scope);
    }

    var handled: u32 = 0;
    // Name the first event so timer-driven drains remain attributable.
    var first_kind: []const u8 = "none";
    while (g_event_queue.pop()) |ev| {
        if (handled == 0) first_kind = @tagName(ev.kind);
        if (ev.kind != .window_readiness_observed) g_adoption_on_screen = null;
        handleTracedEvent(&ev);
        handled += 1;
    }
    drainIpcRequests();

    if (g_event_overflowed.swap(false, .acq_rel)) {
        g_event_overflow_recovery_pending = true;
        refreshRolePolling();
    }
    recoverFromEventOverflow();

    // Flush retile before cleanup so visible windows are at their accepted
    // layout positions when cleanup checks WindowServer state.
    flushRetileRequests();

    flushCleanupRequests();
    flushRetileRequests();

    // Same settled point: dim inactive windows (diffed, no-op if unchanged).
    if (dim.enabled and g_dim_dirty) {
        pushDimSnapshot();
    }

    // Idle wakeups are frequent and would hide drains that did real work.
    if (handled == 0 and drain_span.cost().total() == 0) return;
    const elapsed_us = drain_span.elapsedUs();
    const spent = drain_span.cost();
    log.debug("drain: events={d} first={s} elapsed_us={d} ax={d} sky={d} cg={d}{s}", .{
        handled,
        first_kind,
        elapsed_us,
        spent.ax,
        spent.skylight,
        spent.window_list,
        if (elapsed_us >= trace.frame_budget_us) " SLOW" else "",
    });
}

/// Separate time queued behind earlier work from the event's own cost.
fn handleTracedEvent(ev: *const event_mod.Event) void {
    const span = trace.beginWindow(@tagName(ev.kind), ev.pid, ev.wid);
    const scope = watchdog.begin(@tagName(ev.kind), ev.pid, ev.wid);
    handleEvent(ev);
    watchdog.end(scope);

    const elapsed_us = span.elapsedUs();
    const spent = span.cost();

    // Suppress frequent poll ticks only when they did no platform work.
    const idle_tick = (ev.kind == .role_poll_tick or ev.kind == .native_topology_poll_tick) and
        elapsed_us < trace.frame_budget_us and spent.total() == 0;
    if (idle_tick) return;

    const queued_us: u64 = if (ev.enqueued_ns == 0) 0 else blk: {
        const waited_ns = @as(i64, @truncate(span.start_ns)) - ev.enqueued_ns;
        break :blk if (waited_ns <= 0) 0 else @intCast(@divTrunc(waited_ns, std.time.ns_per_us));
    };

    log.debug("event {s} pid={d} wid={d} queued_us={d} elapsed_us={d} ax={d} sky={d} cg={d}{s}", .{
        @tagName(ev.kind),
        ev.pid,
        ev.wid,
        queued_us,
        elapsed_us,
        spent.ax,
        spent.skylight,
        spent.window_list,
        if (elapsed_us >= trace.frame_budget_us) " SLOW" else "",
    });
}

/// A dropped event has unknown semantics, so recover from authoritative OS
/// state instead of guessing which individual mutation was lost. Cleanup is
/// deferred through workspace transitions while visibility is changing.
fn recoverFromEventOverflow() void {
    if (!g_event_overflow_recovery_pending) return;
    if (g_state.isWorkspaceTransitionActive()) return;

    g_event_overflow_recovery_pending = false;
    log.warn("event overflow: reconciling window, app, focus, and frame state", .{});

    // Mouse-up may be the lost event. Abandon transient drag state rather than
    // leaving every later AX move classified as a user drag indefinitely.
    dispatchStateEvent(.pointer_up);
    g_logged_drag_window_id = 0;
    cancelPendingMouseFocus(true, false);
    g_focus_follows_mouse.reset();
    dispatchStateEvent(.{ .geometry = .clear_intents });

    _ = sweepProcesses();
    spaces_settings.forgetLastReading();
    discoverWindows(.runtime);
    refreshTabGroupActiveTabs();
    reconcileVisibleFramesFromWindowServer();

    // The lost events may include activations.
    if (frontmostApplicationPid()) |pid| {
        dispatchStateEvent(.{ .app_activated = pid });
        focus_query.request(pid, .activated);
        requestCleanupForPid(pid);
    }
    requestOffscreenCleanup();
    requestRetileAllDisplays();
    refreshRolePolling();
}

/// Re-read WindowServer after AX notification delivery has settled. The
/// immediate event handler can still see the prior frame, and some apps emit
/// no follow-up notification after the physical geometry finally changes.
fn reconcileDueGeometryObservations() void {
    const now_ns = nanoTimestamp();
    var due_wids: [state_mod.max_managed_windows]u32 = undefined;
    const due_count = g_state.geometry.dueResamples(now_ns, &due_wids);

    for (due_wids[0..due_count]) |wid| {
        dispatchStateEvent(.{ .geometry = .{ .begin_resample = wid } });
        if (g_state.pointer_drag.active_window_id == wid) {
            dispatchStateEvent(.{ .geometry = .{ .defer_resample = .{
                .window_id = wid,
                .at_ns = now_ns,
            } } });
            continue;
        }

        const observed = liveWindowFrame(wid) orelse {
            if (g_state.geometry.get(wid)) |entry| {
                if (entry.intent) |intent| {
                    if (now_ns <= intent.settle_deadline_ns) {
                        dispatchStateEvent(.{ .geometry = .{ .defer_resample = .{
                            .window_id = wid,
                            .at_ns = now_ns,
                        } } });
                        continue;
                    }
                    if (reconcileDivergedGeometryIntent(wid, intent)) {
                        forgetGeometryIfUnmanaged(wid);
                        continue;
                    }
                }
            }
            forgetGeometryIfUnmanaged(wid);
            continue;
        };
        dispatchStateEvent(.{ .geometry = .{ .settle = .{
            .window_id = wid,
            .observed = observed,
            .at_ns = now_ns,
        } } });
    }
}

/// An accepted AX write can target a native-tab ID that disappeared from the
/// visible AX window set while the application simultaneously surfaced a new
/// focused ID. Ask the app for its focused window instead of retrying geometry:
/// the answer takes the tab-aware focus path, and reissuing the stale ID would
/// loop forever.
fn reconcileDivergedGeometryIntent(wid: u32, intent: geometry_mod.Intent) bool {
    switch (intent.source) {
        .tab_sync => return false,
        .layout, .floating_restore, .user_command, .animation => {},
    }

    const win = managedWindow(wid) orelse return false;
    const space = managedWindowSpace(win.wid) orelse return false;
    if (!spaceVisible(space)) return false;
    if (isInOnScreenWindowList(wid)) return false;

    log.debug("geometry: divergent intent wid={d} pid={d} source={s}", .{
        wid,
        win.pid,
        @tagName(intent.source),
    });
    focus_query.request(win.pid, .focus_changed);
    return true;
}

extern fn bw_app_terminate() callconv(.c) void;

/// Ask the Swift host to terminate NSApplication. Signal transport dispatches
/// this callback on the main queue, where AppKit lifecycle calls are valid.
fn requestAppTermination() void {
    bw_app_terminate();
}

fn handleIpcRequest(request: ipc_transport.Request) void {
    defer _ = std.c.close(request.fd);
    const started_ns = nanoTimestamp();
    const cmd = request.command();
    log.debug("[trace] ipc recv fd={} bytes={} cmd={s}", .{ request.fd, request.len, cmd });

    if (ipc.g_dispatch) |dispatch| {
        dispatch(cmd, request.fd);
        const elapsed_ms = @divTrunc(nanoTimestamp() - started_ns, std.time.ns_per_ms);
        log.debug("[trace] ipc handled fd={} cmd={s} elapsed_ms={}", .{ request.fd, cmd, elapsed_ms });
    } else {
        log.warn("ipc dispatch callback missing", .{});
    }
}

fn drainIpcRequests() void {
    const span = trace.begin("ipc");
    defer _ = span.endIfSlow();

    while (g_ipc_transport.pop()) |request| {
        handleIpcRequest(request);
    }
}

// Menu callbacks run on the main thread while AppKit dismisses the menu, so
// state mutations are safe here. Keeping them in the application root makes
// the UI adapter depend only on the callbacks it is given.
fn statusBarRetile() callconv(.c) void {
    const scope = watchdog.begin("menu retile", 0, 0);
    defer watchdog.end(scope);
    retile();
}

fn statusBarOpenConfig() callconv(.c) void {
    openConfigFile();
}

fn statusBarReloadConfig() callconv(.c) bool {
    return reloadConfig();
}

fn statusBarSetSettings(settings: *const statusbar.Settings) callconv(.c) bool {
    const paths = g_config_paths orelse {
        notifyConfigReloadFailed("Configuration path is unavailable");
        return false;
    };
    var next = g_config;
    next.layout = std.enums.fromInt(tiling.LayoutKind, settings.layout) orelse return invalidAppSettings();
    next.bsp_split = std.enums.fromInt(tiling.SplitMode, settings.bsp_split) orelse return invalidAppSettings();
    next.bsp_insert_point = std.enums.fromInt(tiling.InsertionPointPolicy, settings.bsp_insert_point) orelse return invalidAppSettings();
    next.bsp_split_ratio = settings.bsp_split_ratio;
    next.new_window_split = std.enums.fromInt(tiling.InsertChild, settings.new_window_split) orelse return invalidAppSettings();
    next.dimmed_inactive = .{
        .enabled = settings.dimming_enabled,
        .level = settings.dimming_level,
    };
    next.gaps = .{
        .inner = settings.inner_gap,
        .outer = .{
            .left = settings.outer_gap_left,
            .right = settings.outer_gap_right,
            .top = settings.outer_gap_top,
            .bottom = settings.outer_gap_bottom,
        },
    };
    next.animation = .{
        .enabled = settings.animation_enabled,
        .duration_ms = settings.animation_duration_ms,
        .easing = std.enums.fromInt(animation_mod.Easing, settings.animation_easing) orelse return invalidAppSettings(),
        .bezier = .{
            .x1 = settings.animation_bezier_x1,
            .y1 = settings.animation_bezier_y1,
            .x2 = settings.animation_bezier_x2,
            .y2 = settings.animation_bezier_y2,
        },
    };
    next.start_at_login = settings.start_at_login;
    next.focus_follows_mouse = settings.focus_follows_mouse;
    next.swipe = .{ .enabled = settings.swipe_enabled, .reverse = settings.swipe_reverse };
    next.follow_app_resizes = settings.follow_app_resizes;
    next.auto_reload_config = settings.auto_reload_config;

    return saveSettings(paths, &next);
}

// The settings window writes its own layer, `settings.json`, which overrides
// `init.lua`. Validates like a reload before writing, so a rejected change
// never reaches disk and comes back on restart.
fn saveSettings(paths: config_load.Paths, next: *const config_mod.Config) bool {
    var arena = std.heap.ArenaAllocator.init(g_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const existing = osutil.readFileAlloc(allocator, paths.json, 1024 * 1024);
    if (existing == null and osutil.pathExists(paths.json)) return settingsSaveFailed(error.ReadConfigFailed);
    const json = config_load.editSettings(allocator, existing, &g_config, next) catch |err|
        return settingsSaveFailed(err);
    return saveSettingsJson(allocator, paths, json);
}

fn saveSettingsJson(allocator: std.mem.Allocator, paths: config_load.Paths, json: []const u8) bool {
    var candidate = ConfigRuntime.initWithSettings(g_allocator, paths, json) catch |err|
        return settingsSaveFailed(err);
    if (!canApplyLive(&candidate.config)) {
        watchFailedModules(candidate.module_paths);
        candidate.deinit();
        return false;
    }

    if (!osutil.makePath(allocator, paths.dir) or !osutil.writeFileAtomically(allocator, paths.json, json)) {
        candidate.deinit();
        return settingsSaveFailed(error.WriteConfigFailed);
    }

    applyReloadedConfig(candidate);
    statusbar.setConfigStatus(true, "Settings saved");
    return true;
}

fn settingsSaveFailed(err: anyerror) bool {
    log.err("settings save failed: {}", .{err});
    notifyConfigReloadFailed("Could not save settings; previous settings kept");
    return false;
}

fn statusBarSetAppRules(rows: ?[*]const statusbar.AppRule, count: usize) callconv(.c) bool {
    const paths = g_config_paths orelse {
        notifyConfigReloadFailed("Configuration path is unavailable");
        return false;
    };
    var arena = std.heap.ArenaAllocator.init(g_allocator);
    defer arena.deinit();

    const rules = arena.allocator().alloc(config_mod.AppRule, count) catch |err| return settingsSaveFailed(err);
    if (count > 0) {
        for (rows.?[0..count], rules) |row, *rule| {
            rule.* = .{
                .app_id = std.mem.span(row.app_id),
                .workspace = if (row.workspace == 0) null else row.workspace,
                .float = row.floating,
            };
        }
    }

    var next = g_config;
    next.app_rules = rules;
    return saveSettings(paths, &next);
}

fn invalidAppSettings() bool {
    notifyConfigReloadFailed("Settings contain an unsupported value");
    return false;
}

fn statusBarSwitchToWorkspace(workspace_id: u8) callconv(.c) void {
    if (workspace_id == 0 or workspace_id > workspaceCount()) return;
    const scope = watchdog.begin("menu switch workspace", 0, 0);
    defer watchdog.end(scope);
    switchWorkspace(workspace_id);
}

fn statusBarQuit() callconv(.c) void {
    resetDimming();
    requestAppTermination();
}

fn openConfigFile() void {
    const paths = g_config_paths orelse {
        log.warn("cannot open config file because its path could not be resolved", .{});
        return;
    };
    const path = paths.lua;
    // A missing file has nothing to open; start one so the editor does.
    if (!osutil.pathExists(path)) {
        _ = osutil.makePath(g_allocator, paths.dir);
        if (!osutil.writeFile(path, config_load.starter_file)) log.warn("could not create {s}", .{path});
    }
    const NSWorkspace = objc.getClass("NSWorkspace") orelse return;
    const NSString = objc.getClass("NSString") orelse return;
    const NSURL = objc.getClass("NSURL") orelse return;
    const workspace = NSWorkspace.msgSend(objc.Object, "sharedWorkspace", .{});
    if (workspace.value == null) {
        log.warn("cannot open config file at {s}", .{path});
        return;
    }
    const ns_path = NSString.msgSend(objc.Object, "stringWithUTF8String:", .{path.ptr});
    if (ns_path.value == null) {
        log.warn("cannot open config file at {s}", .{path});
        return;
    }
    const url = NSURL.msgSend(objc.Object, "fileURLWithPath:", .{ns_path});
    if (url.value == null) {
        log.warn("cannot open config file at {s}", .{path});
        return;
    }
    if (!workspace.msgSend(bool, "openURL:", .{url})) {
        log.warn("failed to open config file at {s}", .{path});
    }
}

fn adoptWindowIdentity(
    win: window_mod.Window,
    space_key: state_mod.SpaceKey,
    tab_group: ?*const state_mod.WindowTabGroupObservation,
) bool {
    if (g_state.window(win.wid) != null) return false;

    dispatchStateEvent(.{ .adopt_window = .{
        .window_id = win.wid,
        .process_id = win.pid,
        .space_key = space_key,
        .frame = win.frame,
        .is_fullscreen = win.is_fullscreen,
        .mode = win.mode,
        .float_frame = win.float_frame,
        .tab_group = tab_group,
    } });
    const adopted = g_state.window(win.wid) orelse return false;
    return adopted.process_id == win.pid and adopted.space_key.eql(space_key);
}

fn observeWindowTabGroup(observation: *const state_mod.WindowTabGroupObservation) bool {
    dispatchStateEvent(.{ .observe_window_tab_group = observation });
    for (observation.members()) |member_wid| {
        const member = g_state.window(member_wid) orelse return false;
        if (member.tab_leader_window_id != observation.leader_window_id) return false;
        if (member.is_suppressed != (member_wid != observation.active_window_id)) return false;
    }
    return true;
}

fn attachWindowToTabGroup(sibling_window_id: u32, window_id: u32, active_window_id: u32) bool {
    const observation = tabGroupObservation(sibling_window_id, window_id, active_window_id) orelse return false;
    return observeWindowTabGroup(&observation);
}

fn tabGroupObservation(
    sibling_window_id: u32,
    window_id: u32,
    active_window_id: u32,
) ?state_mod.WindowTabGroupObservation {
    var observation: state_mod.WindowTabGroupObservation = .{
        .leader_window_id = g_state.windowTabLeader(sibling_window_id),
        .active_window_id = active_window_id,
    };
    if (g_state.windowTabGroup(sibling_window_id)) |group| {
        for (group.members()) |member_window_id| {
            if (!observation.addMember(member_window_id)) return null;
        }
    } else if (!observation.addMember(sibling_window_id)) {
        return null;
    }
    if (!observation.addMember(window_id)) return null;
    return observation;
}

fn detachWindowTab(window_id: u32) bool {
    if (g_state.window(window_id) == null) return false;
    dispatchStateEvent(.{ .detach_window_tab = .{ .window_id = window_id } });
    const detached = g_state.window(window_id) orelse return false;
    return detached.tab_leader_window_id == window_id and !detached.is_suppressed;
}

fn setTabGroupActive(wid: u32) void {
    const group = g_state.windowTabGroup(wid) orelse return;
    var observation: state_mod.WindowTabGroupObservation = .{
        .leader_window_id = group.leader_window_id,
        .active_window_id = wid,
    };
    for (group.members()) |member_window_id| {
        if (!observation.addMember(member_window_id)) return;
    }
    _ = observeWindowTabGroup(&observation);
}

fn assignManagedWindowSpace(wid: u32, space: state_mod.SpaceRef) bool {
    if (managedWindow(wid) == null) return false;
    const managed = g_state.window(wid) orelse return false;

    if (!managed.space_key.eql(space.key)) {
        dispatchStateEvent(.{ .assign_window_space = .{
            .window_id = wid,
            .space_key = space.key,
        } });
        const assigned = g_state.window(wid) orelse return false;
        if (!assigned.space_key.eql(space.key)) return false;
    }

    return true;
}

fn setTilingActive(space_key: state_mod.SpaceKey, wid: u32) void {
    const layout_wid = g_state.windowTabLeader(wid);
    if (!g_state.layout.contains(space_key, layout_wid)) return;
    dispatchStateEvent(.{ .layout = .{ .set_active = .{
        .space_key = space_key,
        .window_id = layout_wid,
    } } });
}

const FocusedLayoutContext = struct {
    focused_wid: u32,
    focused_win: window_mod.Window,
    workspace: state_mod.SpaceRef,
    layout_kind: tiling.LayoutKind,
};

fn focusedLayoutContext() ?FocusedLayoutContext {
    const ctx = actionContext() orelse return null;
    const layout_kind = g_state.layout.layoutKind(ctx.workspace.key) orelse return null;
    return .{
        .focused_wid = ctx.focused_wid,
        .focused_win = ctx.focused_win,
        .workspace = ctx.workspace,
        .layout_kind = layout_kind,
    };
}

fn clearDragPreview() void {
    dispatchStateEvent(.clear_drag_preview);
}

fn displayContentFrame(display_id: u32) ?window_mod.Window.Frame {
    const display_slot = displayIndexById(display_id) orelse return null;
    const display = g_displays[display_slot];
    return contentFrame(display.visible, display.settings.gaps.outer);
}

/// Display frame inset by the outer gaps: the root of the tiling layout.
fn contentFrame(display: shim.bw_frame, outer: config_mod.OuterGaps) window_mod.Window.Frame {
    return .{
        .x = display.x + @as(f64, @floatFromInt(outer.left)),
        .y = display.y + @as(f64, @floatFromInt(outer.top)),
        .width = display.w - @as(f64, @floatFromInt(@as(u32, outer.left) + @as(u32, outer.right))),
        .height = display.h - @as(f64, @floatFromInt(@as(u32, outer.top) + @as(u32, outer.bottom))),
    };
}

fn updateWindowMovePreview(wid: u32) void {
    if (g_config.layout != .bsp) {
        clearDragPreview();
        return;
    }

    const win = managedWindow(wid) orelse {
        clearDragPreview();
        return;
    };

    if (win.mode != .tiled or win.is_fullscreen) {
        clearDragPreview();
        return;
    }
    const space = managedWindowSpace(win.wid) orelse {
        clearDragPreview();
        return;
    };
    if (!spaceVisible(space)) {
        clearDragPreview();
        return;
    }

    if (g_state.layout.layoutKind(space.key) != .bsp) {
        clearDragPreview();
        return;
    }
    const display_frame = displayContentFrame(space.display_id) orelse {
        clearDragPreview();
        return;
    };

    const center_x = win.frame.x + win.frame.width / 2.0;
    const center_y = win.frame.y + win.frame.height / 2.0;
    const target_entry = g_state.layout.entryAtPoint(
        space.key,
        display_frame,
        displayInnerGap(space.display_id),
        center_x,
        center_y,
        wid,
    );

    if (target_entry) |entry| {
        dispatchStateEvent(.{ .drag_preview_observed = .{
            .source_window_id = wid,
            .target_window_id = entry.wid,
            .target_frame = entry.frame,
        } });
        return;
    }

    dispatchStateEvent(.{ .drag_preview_observed = .{
        .source_window_id = wid,
        .target_window_id = null,
        .target_frame = null,
    } });
}

fn dispatchLayoutCommand(event: tiling.Event, display_id: u32) void {
    dispatchStateEvent(.{ .layout_command = .{
        .event = event,
        .display_id = display_id,
    } });
}

fn requestRetileDisplay(display_id: u32) void {
    std.debug.assert(display_id != 0);
    const display_slot = displayIndexById(display_id) orelse return;
    dispatchStateEvent(.{ .request_retile_display = g_displays[display_slot].id });
}

fn requestRetileAllDisplays() void {
    dispatchStateEvent(.request_retile_all_displays);
}

fn flushRetileRequests() void {
    const span = trace.begin("flush retile");
    defer _ = span.endIfSlow();

    dispatchStateEvent(.flush_retile_requests);
}

fn retile() void {
    clearDragPreview();
    requestRetileAllDisplays();
    if (!g_event_drain_active) {
        flushRetileRequests();
    }
}

// Event handling

fn handleEvent(ev: *const event_mod.Event) void {
    processPendingFocusQueue();
    tickWorkspaceTransitionState();

    switch (ev.kind) {
        // -- Window / app events --
        .app_launched => {
            log.debug("app launched pid={}", .{ev.pid});
            observeProcess(ev.pid);
            discoverWindows(.runtime);
            ax_observer.observeApp(ev.pid);
            trackAppLaunchRetry(ev.pid);
            retile();
        },
        .app_terminated => {
            log.debug("app terminated pid={}", .{ev.pid});
            dispatchStateEvent(.{ .process_terminated = ev.pid });
            retile();
        },
        .window_focused => dispatchStateEvent(.{ .activation_focus_observed = .{
            .process_id = ev.pid,
            .window_id = ev.wid,
        } }),
        .focused_window_changed => {
            g_dim_dirty = true;
            const focused_wid_opt = focusEventWindowId("focused window changed", ev);
            if (!g_state.isWorkspaceTransitionActive()) {
                requestCleanupForPid(ev.pid);
                requestOffscreenCleanup();
            }
            const focused_wid = focused_wid_opt orelse {
                trackFocusRetry(ev.pid);
                return;
            };
            untrackFocusRetry(ev.pid);
            _ = confirmMouseFocus(ev.pid, focused_wid);
            reconcileFocusedWindow(ev.pid, focused_wid);
        },
        .window_created => {
            log.debug("window created pid={} wid={}", .{ ev.pid, ev.wid });

            if (g_state.hasPendingRoleWindow(ev.wid)) {
                log.debug("window created: role check already pending pid={} wid={}", .{ ev.pid, ev.wid });
                return;
            }

            // Electron browsers (Chrome, Edge, Brave) fire kAXWindowCreatedNotification
            // mid-drag during tab tear-out, before the window has settled. Defer these
            // into the existing deferred-candidate pipeline so they are picked up after
            // mouse-up, preventing a layout flash from tiling a half-positioned window.
            if (g_state.pointer_drag.is_down) {
                if (managedWindow(ev.wid) == null) {
                    // Mid-drag bounds may not be settled yet, so the inferred
                    // display can be wrong; fall back to the focused display
                    // and let processDeferredWindowCandidates re-derive on
                    // promotion (it goes through addNewWindowManaged again).
                    const display_id = inferDisplayIdForWindow(ev.wid) orelse focusedDisplayId();
                    const ws = windowCandidateSpace(ev.wid, display_id) orelse return;
                    trackDeferredWindowCandidate(ev.pid, ev.wid, ws);
                    log.debug("window created: deferred pid={} wid={} while mouse is down (tab tear-off guard)", .{ ev.pid, ev.wid });
                }
                return;
            }

            addNewWindow(ev.pid, ev.wid);
        },
        .window_destroyed => {
            log.debug("window destroyed wid={}", .{ev.wid});
            if (g_focus_follows_mouse.intent) |intent| {
                if (intent.window_id == ev.wid) cancelPendingMouseFocus(true, false);
            }
            // removeWindow only covers managed windows; a window still
            // waiting on readiness must leave the poll queues too. AX element
            // lifetime can diverge from the CG window, so confirm first.
            trace.countWindowList();
            if (!window_server.hasWindow(ev.wid)) {
                dispatchStateEvent(.{ .window_candidate_destroyed = ev.wid });
            }
            removeWindow(ev.wid);
            retile();
        },
        .window_minimized => {
            log.debug("window minimized wid={}", .{ev.wid});
            removeWindow(ev.wid);
            retile();
        },
        .window_deminimized => {
            log.debug("window deminimized wid={}", .{ev.wid});
            discoverWindows(.runtime);
            retile();
        },
        .display_changed => {
            // A link bound to a removed display may stop firing, which would
            // strand its animations mid-flight. Land them; the reconfigure
            // retile animates from the final frames.
            g_animator.finishAll();
            g_niri_scroll.finishAll();
            display_link.invalidateAll();
            const at_ms = nativeStateNowMs();
            dispatchStateEvent(.{ .display_changed = .{
                .at_ms = at_ms,
                .resettle_at_ms = at_ms +| display_settle_delay_ms,
            } });
        },
        .space_changed => {
            log.debug("native space changed", .{});
            dispatchStateEvent(.{ .native_space_changed = nativeStateNowMs() });
        },
        .geometry_resample_due => reconcileDueGeometryObservations(),
        .workspace_move_observation_due => {
            if (processDueNativeWorkspaceMoveObservation()) return;
            // Same rules as the native observation timer: a replaced timer
            // must not re-arm, and an early fire re-arms.
            if (ev.wid != g_workspace_move_observation_generation) return;
            g_scheduled_workspace_move_observation = null;
            scheduleNativeWorkspaceMoveObservation();
        },
        .geometry_write_failed => handleGeometryWriteFailed(ev.wid),
        .role_poll_tick => {
            reconcileDueGeometryObservations();
            processPendingNativeWindowMoves();
            _ = processDueNativeWorkspaceMoveObservation();
            if (processDueNativeStateObservation()) return;
            if (processDueDisplayResettle()) return;
            if (nativeSwitchPending()) return;
            processPendingRoleWindows();
            processDeferredWindowCandidates();
            processAppLaunchRetries();
            processFocusRetries();
            processPendingFocusQueue();
        },
        .native_topology_poll_tick => reconcileNativeSpaceTopologyIfNeeded(),
        .process_sweep_due => if (sweepProcesses()) retile(),
        .spaces_settings_observed => {
            const reading = spaces_settings.Reading.decode(ev.detail);
            dispatchStateEvent(.{ .spaces_settings_observed = .{
                .rearranges_automatically = reading.rearranges_automatically,
                .displays_share_spaces = reading.displays_share_spaces,
            } });
        },
        .focus_retry_observed => dispatchStateEvent(.{ .focus_retry_observed = .{
            .process_id = ev.pid,
            .focused_window_id = ev.wid,
        } }),
        .window_readiness_observed => applyReadiness(ev.pid, ev.wid, .decode(ev.detail)),
        .app_windows_observed => {
            const reasons = app_windows.decodeReasons(ev.detail);
            if (reasons.contains(.tab_bar)) applyTabBarObservation(ev.pid);
            if (reasons.contains(.offscreen_cleanup) or reasons.contains(.offscreen_tabs)) {
                dispatchStateEvent(.{ .offscreen_window_list_observed = ev.pid });
            }
        },
        .focus_retry_unanswered => dispatchStateEvent(.{ .focus_retry_observed = .{
            .process_id = ev.pid,
            .focused_window_id = 0,
            .has_answered = false,
        } }),
        .native_observation_due => {
            if (processDueNativeStateObservation()) return;
            // A replaced timer's fire must not re-arm: the current timer already
            // has its own fire pending, and each re-arm would add another.
            if (ev.wid != g_observation_generation) return;
            // GCD's monotonic clock can fire before the wall-clock due time
            // the model uses; re-arm instead of falling back to the role poll.
            g_scheduled_observation = null;
            scheduleNativeObservation();
        },
        .mouse_down => {
            cancelPendingMouseFocus(true, true);
            dispatchStateEvent(.{ .pointer_down = managedWindowAtPoint(g_mouse_down_location) });
        },
        .mouse_dragged => {
            dispatchStateEvent(.pointer_dragged);
            // A drag emits one of these per pointer sample. Only the moment
            // ownership changes carries information; repeating it for every
            // sample buries the events around it.
            const claimed = g_state.pointer_drag.active_window_id orelse 0;
            if (claimed != g_logged_drag_window_id) {
                g_logged_drag_window_id = claimed;
                if (claimed != 0) log.debug("geometry: pointer drag claimed wid={d}", .{claimed});
            }
        },
        .mouse_up => {
            dispatchStateEvent(.pointer_up);
            // Arm the drag log for the next drag, so dragging the same window
            // twice in a row still records the second one.
            g_logged_drag_window_id = 0;

            // Flush windows that were deferred during the drag (tab tear-off guard).
            // Processing them here avoids waiting for the next role_poll_tick.
            processDeferredWindowCandidates();
        },
        .mouse_moved => focusWindowUnderMouse(),
        .menu_opened, .menu_closed => {
            dispatchStateEvent(.{ .menu_tracking_observed = .{
                .process_id = ev.pid,
                .is_open = ev.kind == .menu_opened,
            } });
            log.debug("menu tracking pid={d} open={} active={}", .{
                ev.pid, ev.kind == .menu_opened, g_state.menu_tracking != null,
            });
        },
        .app_visibility_changed => {
            // Hidden apps give up their slots and are adopted back when shown.
            g_dim_dirty = true;
            requestOffscreenCleanup();
            discoverWindows(.runtime);
            retile();
        },
        .window_moved, .window_resized => {
            // Every animation tick sets the AX frame, which echoes back here
            // as moved/resized notifications (once per display refresh per
            // window). Ignore them: reacting would overwrite the stored target
            // frame with a mid-flight position and, for fullscreen windows,
            // trigger a full retile per tick.
            if (g_animator.isAnimatingWindow(ev.wid)) return;
            if (managedWindowSpace(ev.wid)) |ws_ref| {
                if (g_niri_scroll.isAnimatingOnDisplay(ws_ref.display_id)) return;
            }

            if (inWorkspaceTransition() and g_state.pointer_drag.active_window_id != ev.wid) {
                if (ev.kind == .window_resized) {
                    clearDragPreview();
                }
                return;
            }

            log.debug("window {s} wid={}", .{
                if (ev.kind == .window_moved) "moved" else "resized",
                ev.wid,
            });

            if (managedWindow(ev.wid) == null) return;
            const observed = liveWindowFrame(ev.wid) orelse return;
            dispatchStateEvent(.{ .geometry = .{ .observe = .{
                .process_id = ev.pid,
                .window_id = ev.wid,
                .observed = observed,
                .is_move = ev.kind == .window_moved,
                .at_ns = nanoTimestamp(),
                .dragged_window_id = g_state.pointer_drag.active_window_id,
            } } });
        },

        // -- Hotkey actions --
        .hk_focus_workspace => {
            const target: u8 = @intCast(ev.wid);
            log.debug("hotkey: focus workspace {}", .{target});
            switchWorkspace(target);
        },
        .hk_move_to_workspace => {
            const target: u8 = @intCast(ev.wid);
            log.debug("hotkey: move to workspace {}", .{target});
            moveWindowToWorkspace(target);
        },
        .hk_focus_previous_workspace => switchAdjacentWorkspace(.previous),
        .hk_focus_next_workspace => switchAdjacentWorkspace(.next),
        .hk_focus_left => focusDirection(.left),
        .hk_focus_right => focusDirection(.right),
        .hk_focus_up => focusDirection(.up),
        .hk_focus_down => focusDirection(.down),
        .hk_swap_left => swapDirection(.left),
        .hk_swap_right => swapDirection(.right),
        .hk_swap_up => swapDirection(.up),
        .hk_swap_down => swapDirection(.down),
        .hk_resize_grow, .hk_resize_shrink => {
            const ctx = focusedLayoutContext() orelse return;
            const step: f64 = switch (ctx.layout_kind) {
                .bsp => 0.05,
                .niri => g_config.niri.toLayoutOptions().resize_step,
                .monocle => return,
            };
            dispatchLayoutCommand(.{ .resize_window = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .delta = if (ev.kind == .hk_resize_grow) step else -step,
            } }, ctx.workspace.display_id);
        },
        .hk_niri_consume_left, .hk_niri_consume_right => {
            const ctx = focusedLayoutContext() orelse return;
            if (ctx.layout_kind != .niri) return;
            dispatchLayoutCommand(.{ .niri_consume = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .side = if (ev.kind == .hk_niri_consume_left) .left else .right,
            } }, ctx.workspace.display_id);
        },
        .hk_niri_expel_left, .hk_niri_expel_right => {
            const ctx = focusedLayoutContext() orelse return;
            if (ctx.layout_kind != .niri) return;
            dispatchLayoutCommand(.{ .niri_expel = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .side = if (ev.kind == .hk_niri_expel_left) .left else .right,
                .default_width = g_config.niri.default_column_width,
            } }, ctx.workspace.display_id);
        },
        .hk_niri_consume_or_expel_left, .hk_niri_consume_or_expel_right => {
            const ctx = focusedLayoutContext() orelse return;
            if (ctx.layout_kind != .niri) return;
            dispatchLayoutCommand(.{ .niri_consume_or_expel = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .side = if (ev.kind == .hk_niri_consume_or_expel_left) .left else .right,
                .default_width = g_config.niri.default_column_width,
            } }, ctx.workspace.display_id);
        },
        .hk_niri_cycle_width, .hk_niri_cycle_width_backward => {
            const ctx = focusedLayoutContext() orelse return;
            if (ctx.layout_kind != .niri) return;
            const niri_opts = g_config.niri.toLayoutOptions();
            dispatchLayoutCommand(.{ .niri_cycle_width = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .presets = niri_opts.width_presets,
                .preset_count = niri_opts.width_preset_count,
                .forward = ev.kind == .hk_niri_cycle_width,
            } }, ctx.workspace.display_id);
        },
        .hk_niri_toggle_maximize_column => {
            const ctx = focusedLayoutContext() orelse return;
            if (ctx.layout_kind != .niri) return;
            dispatchLayoutCommand(.{ .niri_toggle_maximize_column = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
            } }, ctx.workspace.display_id);
        },
        .hk_niri_expand_column => {
            const ctx = focusedLayoutContext() orelse return;
            if (ctx.layout_kind != .niri) return;
            const vp = displayContentFrame(ctx.workspace.display_id) orelse return;
            dispatchLayoutCommand(.{ .niri_expand_column = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .viewport_width = vp.width,
                .inner_gap = displayInnerGap(ctx.workspace.display_id),
                .options = g_config.niri.toLayoutOptions(),
            } }, ctx.workspace.display_id);
        },
        .hk_niri_center_column => {
            const ctx = focusedLayoutContext() orelse return;
            if (ctx.layout_kind != .niri) return;
            const vp = displayContentFrame(ctx.workspace.display_id) orelse return;
            dispatchLayoutCommand(.{ .niri_center_column = .{
                .space_key = ctx.workspace.key,
                .viewport_width = vp.width,
                .inner_gap = displayInnerGap(ctx.workspace.display_id),
                .options = g_config.niri.toLayoutOptions(),
            } }, ctx.workspace.display_id);
        },
        .niri_trackpad_scroll => handleNiriTrackpadScroll(),
        .hk_toggle_split => {
            dispatchStateEvent(.toggle_split_mode);
            log.debug("split mode: {s}", .{@tagName(g_state.bsp_split_mode)});
        },
        .hk_toggle_fullscreen => {
            const ctx = actionContext() orelse return;
            toggleWindowFullscreen(ctx.focused_wid);
        },
        .hk_move_workspace_to_display => {
            const arg: u8 = @intCast(ev.wid);
            if (arg == config_mod.next_display_arg) {
                log.debug("hotkey: move workspace to display next", .{});
                moveWorkspaceToDisplayNext();
            } else if (arg == config_mod.previous_display_arg) {
                log.debug("hotkey: move workspace to display prev", .{});
                moveWorkspaceToDisplayPrev();
            } else {
                log.debug("hotkey: move workspace to display {}", .{arg});
                moveWorkspaceToDisplay(@as(usize, arg) - 1);
            }
        },
        .hk_toggle_float => {
            const ctx = actionContext() orelse return;
            const target: window_mod.WindowMode = if (ctx.focused_win.mode != .tiled) .tiled else .floating;
            setWindowMode(ctx.focused_wid, target);
        },
        .hk_center_float => {
            const ctx = actionContext() orelse return;
            centerFloatingWindow(ctx.focused_wid);
        },
        .hk_reload_config => _ = reloadConfig(),
        .hk_toggle_dimming => {
            const on = dim.toggle();
            log.debug("hotkey: dimming {s}", .{if (on) "on" else "off"});
            // Re-apply immediately when enabling so overlays appear without
            // waiting for the next settled drain. Disabling already hid them.
            if (on) pushDimSnapshot();
        },
    }
}

// Window mode (tiled / floating / fullscreen)

fn setWindowMode(wid: u32, target: window_mod.WindowMode) void {
    if (managedWindow(wid) == null) return;
    dispatchStateEvent(.{ .set_window_mode = .{
        .window_id = wid,
        .mode = target,
    } });
}

/// Toggle fullscreen for a window. A tiled window gets its non-fullscreen
/// frame back from the BSP tree, but a floating window has no layout slot to
/// fall back to: capture where it was on the way in and write it back on the
/// way out, because retile only ever re-asserts the fullscreen frame.
///
/// `wid` is a tab-group leader when the window is grouped — the leader carries
/// the fullscreen intent because it owns the workspace slot, but the pixels
/// belong to the active tab.
fn toggleWindowFullscreen(wid: u32) void {
    const visible_wid = g_state.windowTabActive(wid);
    dispatchStateEvent(.{ .toggle_window_fullscreen = .{
        .window_id = wid,
        .observed_frame = liveWindowFrame(visible_wid),
    } });
}

/// Center a floating window on its display and remember the centered position
/// so a later hide/show restores it there. No-op for tiled or fullscreen
/// windows, whose geometry is owned by the layout.
fn centerFloatingWindow(wid: u32) void {
    const space = managedWindowSpace(wid) orelse return;
    const display_slot = displayIndexById(space.display_id) orelse return;
    const display = g_displays[display_slot].visible;
    const visible_wid = g_state.windowTabActive(wid);
    const win = managedWindow(visible_wid) orelse return;
    dispatchStateEvent(.{ .center_floating_window = .{
        .window_id = wid,
        .observed_frame = liveWindowFrame(visible_wid) orelse win.frame,
        .display_frame = .{
            .x = display.x,
            .y = display.y,
            .width = display.w,
            .height = display.h,
        },
    } });
}

// Window management helpers

fn refreshRolePolling() void {
    const has_pending = g_state.hasPendingDiscovery() or
        g_state.hasPendingNativeWindowMoves() or
        g_state.pendingNativeWorkspaceMove() != null or
        g_state.hasDeferredFollowFocus() or
        g_state.hasScheduledObservation() or
        g_state.isWorkspaceTransitionActive() or
        g_state.hasDisplayResettleScheduled() or
        g_event_overflow_recovery_pending or
        g_state.geometry.hasPendingResamples();
    setRolePolling(has_pending);
}

fn rollbackNativeWindowMove(wid: u32, pending: state_mod.PendingNativeWindowMove) bool {
    const win = managedWindow(wid) orelse return true;
    const current_space = managedWindowSpace(win.wid) orelse return true;
    if (!current_space.key.eql(pending.target.key)) return true;

    if (g_state.space(pending.source.key) == null) return false;
    if (g_state.space(pending.target.key) == null) return false;
    return moveTabGroupToNativeSpace(wid, pending.source);
}

fn processPendingNativeWindowMoves() void {
    if (!g_state.hasPendingNativeWindowMoves()) return;

    const snapshot = g_state.pending_native_window_moves;
    for (snapshot.items()) |pending| {
        const wid = pending.window_id;
        const win = managedWindow(wid);
        const managed = g_state.window(wid);
        const observation: state_mod.NativeWindowMoveObservation = if (win == null)
            .window_missing
        else if (managed == null or !managed.?.space_key.eql(pending.target.key))
            .ownership_changed
        else if (nativeTabGroupMoveConfirmed(wid, pending) == true)
            .confirmed
        else
            .pending;

        dispatchStateEvent(.{ .native_window_move_observed = .{
            .window_id = wid,
            .epoch = pending.epoch,
            .observation = observation,
        } });
    }
}

/// Submits every step of the move inside the key press, then reads the
/// topology right away. WindowServer applies the steps in order within a few
/// ms, so the move usually lands on that first read.
fn executeNativeWorkspaceMove(pending: state_mod.PendingNativeWorkspaceMove) void {
    const succeeded = submitSpaceMoveSteps(pending);
    if (!succeeded) log.warn("native workspace move: could not submit Space moves", .{});
    dispatchStateEvent(.{ .native_workspace_move_started = .{
        .epoch = pending.epoch,
        .succeeded = succeeded,
        .at_ms = nativeStateNowMs(),
    } });
    _ = processDueNativeWorkspaceMoveObservation();
}

/// Each display's Spaces in Mission Control order, updated as steps are
/// submitted so later steps index against where earlier ones put things,
/// before WindowServer reports them.
const SpaceOrder = struct {
    const spaces_max = 32;

    display_ids: [workspace_mod.max_displays]u32 = undefined,
    space_ids: [workspace_mod.max_displays][spaces_max]u64 = undefined,
    counts: [workspace_mod.max_displays]usize = @splat(0),
    display_count: usize = 0,

    fn capture() ?SpaceOrder {
        var snapshot = g_sky.?.nativeSpaceTopology() orelse return null;
        defer snapshot.deinit();
        var self: SpaceOrder = .{};
        for (g_displays[0..g_display_count]) |display| {
            const index = self.display_count;
            self.display_ids[index] = display.id;
            self.counts[index] = (snapshot.spaceIds(display.id, &self.space_ids[index]) orelse return null).len;
            self.display_count += 1;
        }
        return self;
    }

    fn locate(self: *const SpaceOrder, space_id: u64) ?struct { display: usize, index: usize } {
        for (0..self.display_count) |display| {
            const index = std.mem.indexOfScalar(u64, self.space_ids[display][0..self.counts[display]], space_id) orelse continue;
            return .{ .display = display, .index = index };
        }
        return null;
    }

    fn displayIndex(self: *const SpaceOrder, display_id: u32) ?usize {
        return std.mem.indexOfScalar(u32, self.display_ids[0..self.display_count], display_id);
    }

    fn remove(self: *SpaceOrder, space_id: u64) void {
        const location = self.locate(space_id) orelse return;
        const spaces = &self.space_ids[location.display];
        std.mem.copyForwards(u64, spaces[location.index .. self.counts[location.display] - 1], spaces[location.index + 1 .. self.counts[location.display]]);
        self.counts[location.display] -= 1;
    }

    fn insert(self: *SpaceOrder, display: usize, index: usize, space_id: u64) bool {
        const count = self.counts[display];
        if (count == spaces_max or index > count) return false;
        const spaces = &self.space_ids[display];
        std.mem.copyBackwards(u64, spaces[index + 1 .. count + 1], spaces[index..count]);
        spaces[index] = space_id;
        self.counts[display] += 1;
        return true;
    }
};

fn submitSpaceMoveSteps(pending: state_mod.PendingNativeWorkspaceMove) bool {
    const sky = &g_sky.?;
    var order = SpaceOrder.capture() orelse return false;
    var temporary_space_id: ?u64 = null;

    for (pending.stepList()) |step| {
        switch (step) {
            .create_temporary => |display_id| {
                const space_id = sky.createNativeSpace(display_id) orelse return false;
                temporary_space_id = space_id;
                const display = order.displayIndex(display_id) orelse return false;
                if (!order.insert(display, order.counts[display], space_id)) return false;
            },
            .destroy_temporary => {
                const space_id = temporary_space_id orelse return false;
                if (!sky.destroyNativeSpace(space_id)) return false;
                order.remove(space_id);
            },
            .move_before, .move_after => |placement| {
                const space_id = resolveSpaceOperand(placement.space, temporary_space_id) orelse return false;
                const anchor_id = resolveSpaceOperand(placement.anchor, temporary_space_id) orelse return false;
                order.remove(space_id);
                const anchor = order.locate(anchor_id) orelse return false;
                const index = if (step == .move_after) anchor.index + 1 else anchor.index;
                if (!submitSpaceMove(&order, space_id, anchor.display, index)) return false;
            },
            .move_to_end => |placement| {
                const space_id = resolveSpaceOperand(placement.space, temporary_space_id) orelse return false;
                order.remove(space_id);
                const display = order.displayIndex(placement.display_id) orelse return false;
                if (!submitSpaceMove(&order, space_id, display, order.counts[display])) return false;
            },
        }
    }
    return true;
}

fn resolveSpaceOperand(operand: state_mod.SpaceOperand, temporary_space_id: ?u64) ?u64 {
    return switch (operand) {
        .space => |space_id| space_id,
        .temporary => temporary_space_id,
    };
}

fn submitSpaceMove(order: *SpaceOrder, space_id: u64, display: usize, index: usize) bool {
    const display_id = order.display_ids[display];
    if (!order.insert(display, index, space_id)) return false;
    log.debug("native workspace move: Space {d} to display {d} index {d}", .{ space_id, display_id, index });
    return g_sky.?.moveNativeSpace(space_id, display_id, @intCast(index));
}

/// Read the topology when the model says the pending move is due a check.
/// Returns true when it read.
fn processDueNativeWorkspaceMoveObservation() bool {
    const now_ms = nativeStateNowMs();
    _ = g_state.dueNativeWorkspaceMoveObservation(now_ms) orelse return false;
    const pending = g_state.pendingNativeWorkspaceMove().?;
    const topology = captureNativeTopology(.preserve_space_ids);
    dispatchStateEvent(.{ .native_workspace_move_observed = .{
        .epoch = pending.epoch,
        .topology = if (topology) |*value| value else null,
        .at_ms = now_ms,
    } });
    return true;
}

var g_scheduled_workspace_move_observation: ?state_mod.ObservationTimer = null;
var g_workspace_move_observation_generation: u32 = 0;

/// Fire the move's next check at the time the model set. The role poll would
/// run it up to 100ms late.
fn scheduleNativeWorkspaceMoveObservation() void {
    const timer = g_state.nativeWorkspaceMoveObservation() orelse return;
    if (g_scheduled_workspace_move_observation) |scheduled| {
        if (std.meta.eql(scheduled, timer)) return;
    }
    g_scheduled_workspace_move_observation = timer;
    g_workspace_move_observation_generation +%= 1;

    const delay_ms = timer.due_at_ms -| nativeStateNowMs();
    c.dispatch_after_f(
        c.dispatch_time(c.DISPATCH_TIME_NOW, @intCast(delay_ms * std.time.ns_per_ms)),
        cg_extra.dispatch_get_main_queue(),
        @ptrFromInt(g_workspace_move_observation_generation),
        workspaceMoveObservationTimerFired,
    );
}

fn workspaceMoveObservationTimerFired(context: ?*anyopaque) callconv(.c) void {
    const generation: u32 = @intCast(@intFromPtr(context));
    bw_emit_event(shim.BW_EVENT_WORKSPACE_MOVE_OBSERVATION_DUE, 0, generation);
}

fn completeNativeWorkspaceMove(pending: state_mod.PendingNativeWorkspaceMove) void {
    // The moved workspace keeps its Space, now on the target display.
    const moved_ref = g_state.space(pending.source.key) orelse return;
    log.debug("native workspace move landed workspace={d} display={d} elapsed_ms={d}", .{
        moved_ref.workspace_id,
        moved_ref.display_id,
        nativeStateNowMs() -| pending.started_at_ms,
    });

    assertDisplayCoverage();
    retile();
    updateStatusBar();
    focusWorkspaceWindow(moved_ref);
}

/// Full reconcile after a topology change: rebuild display/workspace state,
/// pick up windows, retile, refresh the bar.
fn reconcileDisplays(cause: state_mod.DisplayReconcileCause) void {
    if (!reconcileDisplayChange(cause)) return;
    switch (cause) {
        .display_change => observeWindowPlacements(.display_changed),
        .topology_repair => observeWindowPlacements(.topology_changed),
    }
    discoverWindows(.runtime);
    retile();
    updateStatusBar();
}

const NativeSpaceCapacity = struct {
    total_count: u16,
    /// An excess Space that is safe to destroy, if any. Excess Spaces that are
    /// occupied, current, or bound to a workspace stay as unnumbered extras.
    excess_space_id: ?u64,

    /// Whether the Space count needs creating or removing a Space.
    fn needsRepair(self: NativeSpaceCapacity, required_count: u16, now_ms: state_mod.TimestampMs) bool {
        if (self.total_count < required_count) return true;
        // A Space that failed to go waits out the cooldown, so it does not
        // rerun reconciliation on every topology poll.
        const is_cooling_down = now_ms < g_native_space_capacity_retry_at_ms;
        return self.total_count > required_count and self.excess_space_id != null and !is_cooling_down;
    }
};

fn nativeSpaceCapacity() ?NativeSpaceCapacity {
    var snapshot = g_sky.?.nativeSpaceTopology() orelse return null;
    defer snapshot.deinit();

    return nativeSpaceCapacityFromSnapshot(&snapshot);
}

fn nativeSpaceCapacityFromSnapshot(snapshot: *const skylight.NativeSpaceTopology) ?NativeSpaceCapacity {
    var total: u16 = 0;
    var remaining_required: u16 = workspaceCount();
    var permitted_counts: [workspace_mod.max_displays]u16 = undefined;
    const display_indices = stableDisplayIndices();
    for (display_indices[0..g_display_count], 0..) |display_index, order_index| {
        const display = g_displays[display_index];
        const count: u16 = snapshot.ordinarySpaceCount(display.id) orelse return null;
        total = std.math.add(u16, total, count) catch return null;

        const later_display_count: u16 = @intCast(g_display_count - order_index - 1);
        if (remaining_required <= later_display_count) return null;
        const permitted_count = @min(count, remaining_required - later_display_count);
        remaining_required -= permitted_count;
        permitted_counts[order_index] = permitted_count;
    }
    if (total <= workspaceCount()) return .{ .total_count = total, .excess_space_id = null };

    var occupied: ?OccupiedNativeSpaces = null;
    for (display_indices[0..g_display_count], 0..) |display_index, order_index| {
        const display_id = g_displays[display_index].id;
        if (removableExcessSpace(snapshot, display_id, permitted_counts[order_index], &occupied)) |space_id| {
            return .{ .total_count = total, .excess_space_id = space_id };
        }
    }
    return .{ .total_count = total, .excess_space_id = null };
}

/// Destroying a Space makes macOS pile its windows onto another one, merging
/// two workspaces, and destroying a bound Space renumbers its workspace. Only
/// an empty, unbound Space past the display's share goes; the last ordinal
/// first, so Mission Control order of the rest is untouched.
fn removableExcessSpace(
    snapshot: *const skylight.NativeSpaceTopology,
    display_id: u32,
    permitted_count: u16,
    occupied: *?OccupiedNativeSpaces,
) ?u64 {
    const count = snapshot.ordinarySpaceCount(display_id) orelse return null;
    if (count <= permitted_count) return null;
    const current_space_id = snapshot.currentSpaceId(display_id) orelse return null;

    var ordinal: u8 = count;
    while (ordinal > 0) : (ordinal -= 1) {
        const space_id = snapshot.ordinarySpaceIdAtOrdinal(display_id, ordinal) orelse return null;
        if (space_id == current_space_id) continue;
        if (g_state.space(.{ .id = space_id }) != null) continue;
        if (occupied.* == null) occupied.* = OccupiedNativeSpaces.snapshot() orelse return null;
        if (occupied.*.?.contains(space_id)) continue;
        return space_id;
    }
    return null;
}

/// Native Spaces holding at least one real window, including windows on
/// inactive Spaces and minimized ones, which would spill if their Space went.
/// One batched Space query covers every window: this runs on each topology
/// poll while an extra Space is kept. A window on every Space marks them all
/// occupied, which only keeps an extra Space around. BobrWM's own windows do
/// not count: dim overlays join every Space, so counting them would keep
/// every extra Space forever. Neither do macOS's WindowManager windows, which
/// sit on every empty Space while Mission Control is open.
const OccupiedNativeSpaces = struct {
    space_ids: [256]u64 = undefined,
    count: usize = 0,

    /// Null when the window list is unavailable or too large to trust; callers
    /// then treat every Space as occupied.
    fn snapshot() ?OccupiedNativeSpaces {
        const options: cg_extra.CGWindowListOption = cg_extra.kCGWindowListOptionAll | cg_extra.kCGWindowListExcludeDesktopElements;
        trace.countWindowList();
        const list = cg_extra.CGWindowListCopyWindowInfo(options, cg_extra.kCGNullWindowID) orelse return null;
        defer c.CFRelease(@ptrCast(list));

        var wids: [skylight.space_query_window_capacity]u32 = undefined;
        var wid_count: usize = 0;
        const own_pid = std.c.getpid();
        const window_manager_name = c.CFStringCreateWithCString(null, "WindowManager", c.kCFStringEncodingUTF8) orelse return null;
        defer c.CFRelease(@ptrCast(window_manager_name));
        const total = c.CFArrayGetCount(list);
        std.debug.assert(total >= 0);
        var i: c.CFIndex = 0;
        while (i < total) : (i += 1) {
            const info: c.CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(list, i) orelse continue);
            if (!cgWindowInfoVisible(info)) continue;

            var owner_pid: i32 = 0;
            if (c.CFDictionaryGetValue(info, cg_extra.kCGWindowOwnerPID)) |owner_ref| {
                _ = c.CFNumberGetValue(@ptrCast(owner_ref), c.kCFNumberSInt32Type, &owner_pid);
            }
            if (owner_pid == own_pid) continue;
            if (c.CFDictionaryGetValue(info, cg_extra.kCGWindowOwnerName)) |owner_name| {
                if (c.CFEqual(owner_name, @ptrCast(window_manager_name)) != 0) continue;
            }

            var layer: i32 = 0;
            if (c.CFDictionaryGetValue(info, cg_extra.kCGWindowLayer)) |layer_ref| {
                _ = c.CFNumberGetValue(@ptrCast(layer_ref), c.kCFNumberSInt32Type, &layer);
            }
            if (layer != 0) continue;

            var bounds: c.CGRect = std.mem.zeroes(c.CGRect);
            if (c.CFDictionaryGetValue(info, cg_extra.kCGWindowBounds)) |bounds_ref| {
                _ = c.CGRectMakeWithDictionaryRepresentation(@ptrCast(bounds_ref), &bounds);
            }
            if (bounds.size.width < 1 or bounds.size.height < 1) continue;

            const wid_ref = c.CFDictionaryGetValue(info, cg_extra.kCGWindowNumber) orelse continue;
            var wid: u32 = 0;
            if (c.CFNumberGetValue(@ptrCast(wid_ref), c.kCFNumberSInt32Type, &wid) == 0) continue;
            if (wid_count == wids.len) return null;
            wids[wid_count] = wid;
            wid_count += 1;
        }

        var self: OccupiedNativeSpaces = .{};
        self.count = g_sky.?.spaceIdsForWindows(wids[0..wid_count], &self.space_ids) orelse return null;
        return self;
    }

    fn contains(self: *const OccupiedNativeSpaces, space_id: u64) bool {
        return std.mem.findScalar(u64, self.space_ids[0..self.count], space_id) != null;
    }
};

const NativeSpaceCapacityStep = enum { ready, pending, failed };

/// A Space create or destroy that WindowServer has not listed yet.
const NativeSpaceCapacityChange = struct {
    space_id: u64,
    is_create: bool,
    /// Ordinary Space count before the change.
    before_count: u16,
    deadline_ms: state_mod.TimestampMs,
};

var g_native_space_capacity_change: ?NativeSpaceCapacityChange = null;
var g_native_space_capacity_retry_at_ms: state_mod.TimestampMs = 0;

/// Take one step toward the configured Space count without waiting on
/// WindowServer: confirm the change in flight, or start the next one.
/// Callers retry on `.pending`; display reconciliation does so through its
/// resettle timer. Only missing Spaces hold reconciliation back: an extra
/// Space is not bound to a workspace, so failing to remove it is not fatal.
fn stepNativeSpaceCapacity() NativeSpaceCapacityStep {
    const now_ms = nativeStateNowMs();
    const capacity = nativeSpaceCapacity() orelse {
        // A snapshot can fail while WindowServer applies the change.
        const change = g_native_space_capacity_change orelse return .failed;
        return if (now_ms < change.deadline_ms) .pending else .failed;
    };

    if (g_native_space_capacity_change) |change| {
        const has_landed = if (change.is_create)
            capacity.total_count > change.before_count
        else
            capacity.total_count < change.before_count;
        if (!has_landed) {
            if (now_ms < change.deadline_ms) return .pending;

            log.warn("native Space {s} did not reach WindowServer space={d} before={d} available={d} required={d}", .{
                if (change.is_create) "creation" else "removal",
                change.space_id,
                change.before_count,
                capacity.total_count,
                workspaceCount(),
            });
            g_native_space_capacity_change = null;
            g_native_space_capacity_retry_at_ms = now_ms +| native_space_capacity_retry_ms;
            return if (change.is_create) .failed else .ready;
        }

        log.info("{s} Mission Control Space space={d} available={d}", .{
            if (change.is_create) "created" else "removed",
            change.space_id,
            capacity.total_count,
        });
        g_native_space_capacity_change = null;
    }

    const required_count: u16 = workspaceCount();
    const is_cooling_down = now_ms < g_native_space_capacity_retry_at_ms;
    if (capacity.total_count < required_count) {
        if (is_cooling_down) return .pending;

        const display_id = primaryDisplayId();
        const space_id = g_sky.?.createNativeSpace(display_id) orelse {
            log.warn("native Space creation failed display={d} required={d} available={d}", .{ display_id, required_count, capacity.total_count });
            g_native_space_capacity_retry_at_ms = now_ms +| native_space_capacity_retry_ms;
            return .failed;
        };
        startNativeSpaceCapacityChange(space_id, true, capacity.total_count, now_ms);
        return .pending;
    }

    if (capacity.total_count > required_count and !is_cooling_down) {
        const space_id = capacity.excess_space_id orelse {
            log.debug("keeping excess Mission Control Spaces required={d} available={d}", .{ required_count, capacity.total_count });
            return .ready;
        };
        if (!g_sky.?.destroyNativeSpace(space_id)) {
            log.warn("native Space removal failed space={d}", .{space_id});
            g_native_space_capacity_retry_at_ms = now_ms +| native_space_capacity_retry_ms;
            return .ready;
        }
        startNativeSpaceCapacityChange(space_id, false, capacity.total_count, now_ms);
        return .pending;
    }

    return .ready;
}

fn startNativeSpaceCapacityChange(space_id: u64, is_create: bool, before_count: u16, now_ms: state_mod.TimestampMs) void {
    std.debug.assert(g_native_space_capacity_change == null);
    g_native_space_capacity_change = .{
        .space_id = space_id,
        .is_create = is_create,
        .before_count = before_count,
        .deadline_ms = now_ms +| native_space_capacity_settle_ms,
    };
}

/// Startup only: nothing else runs on the main thread yet, and workspaces
/// cannot be mapped until the Spaces exist.
fn waitForNativeSpaceCapacity() bool {
    while (true) {
        switch (stepNativeSpaceCapacity()) {
            .ready => return true,
            .failed => return false,
            .pending => _ = c.usleep(native_space_capacity_poll_delay_us),
        }
    }
}

/// Read only; reconciliation rechecks before mutating state.
fn nativeSpaceTopologyDiverged() bool {
    if (nativeSwitchPending()) return false;
    if (g_state.hasPendingNativeWindowMoves()) return false;
    if (g_state.pendingNativeWorkspaceMove() != null) return false;
    if (g_state.isWorkspaceTransitionActive()) return false;
    if (g_state.hasDisplayResettleScheduled()) return false;

    const sky = g_sky orelse return false;
    var snapshot = sky.nativeSpaceTopology() orelse return false;
    defer snapshot.deinit();

    const capacity = nativeSpaceCapacityFromSnapshot(&snapshot) orelse return false;
    if (capacity.needsRepair(workspaceCount(), nativeStateNowMs())) return true;

    const topology = nativeTopologyFromSnapshot(&snapshot, .preserve_space_ids) orelse return false;
    return !g_state.native_topology.eql(&topology);
}

fn reconcileNativeSpaceTopologyIfNeeded() void {
    if (nativeSwitchPending()) return;
    if (g_state.hasPendingNativeWindowMoves()) return;
    if (g_state.pendingNativeWorkspaceMove() != null) return;
    if (g_state.isWorkspaceTransitionActive()) return;
    if (g_state.hasDisplayResettleScheduled()) return;

    // Capacity and topology must describe the same WindowServer observation.
    var snapshot = g_sky.?.nativeSpaceTopology() orelse return;
    defer snapshot.deinit();
    const capacity = nativeSpaceCapacityFromSnapshot(&snapshot) orelse return;
    if (capacity.needsRepair(workspaceCount(), nativeStateNowMs())) {
        log.debug("native Space count changed required={d} available={d}", .{
            workspaceCount(),
            capacity.total_count,
        });
        // Display reconciliation repairs the count a step at a time and
        // retries through its resettle timer until it lands.
        reconcileDisplays(.topology_repair);
        return;
    }

    const topology = nativeTopologyFromSnapshot(&snapshot, .preserve_space_ids) orelse return;
    if (g_state.native_topology.eql(&topology)) return;

    log.debug("native Space topology changed", .{});
    reconcileDisplays(.topology_repair);
}

fn captureNativeTopology(mapping: state_mod.NativeTopologyMapping) ?state_mod.NativeTopology {
    const sky = &g_sky.?;
    var snapshot = sky.nativeSpaceTopology() orelse {
        log.warn("native topology: WindowServer snapshot unavailable", .{});
        return null;
    };
    defer snapshot.deinit();

    return nativeTopologyFromSnapshot(&snapshot, mapping);
}

fn nativeTopologyFromSnapshot(snapshot: *const skylight.NativeSpaceTopology, mapping: state_mod.NativeTopologyMapping) ?state_mod.NativeTopology {
    var observation: state_mod.NativeTopologyObservation = .{};
    var captured_space_count: u16 = 0;
    const display_indices = stableDisplayIndices();
    for (display_indices[0..g_display_count]) |display_index| {
        const display = g_displays[display_index];
        const observed_space_id = snapshot.currentSpaceId(display.id) orelse {
            log.warn("native topology: current Space unavailable display={d}", .{display.id});
            return null;
        };
        const available_count = snapshot.ordinarySpaceCount(display.id) orelse {
            log.warn("native topology: ordinary Space count unavailable display={d}", .{display.id});
            return null;
        };
        const captured_count = @min(available_count, state_mod.max_spaces_per_display);
        if (captured_count == 0) {
            log.warn("native topology: display has no ordinary Spaces display={d}", .{display.id});
            return null;
        }
        captured_space_count += captured_count;

        var observed_display: state_mod.NativeDisplayObservation = .{
            .display_id = display.id,
            .observed_space_id = observed_space_id,
            .space_count = captured_count,
        };
        var ordinal: u8 = 1;
        while (ordinal <= captured_count) : (ordinal += 1) {
            observed_display.space_ids[ordinal - 1] = snapshot.ordinarySpaceIdAtOrdinal(display.id, ordinal) orelse {
                log.warn("native topology: Space unavailable display={d} ordinal={d}", .{ display.id, ordinal });
                return null;
            };
        }
        const current_is_ordinary = snapshot.currentSpaceIsOrdinary(display.id) orelse return null;
        if (current_is_ordinary and std.mem.indexOfScalar(u64, observed_display.space_ids[0..captured_count], observed_space_id) == null) {
            log.warn("native topology: observed Space outside managed range display={d} space={d} ordinary_count={d} captured_count={d} limit={d} captured_space_ids={any}", .{
                display.id,
                observed_space_id,
                available_count,
                captured_count,
                state_mod.max_spaces_per_display,
                observed_display.space_ids[0..captured_count],
            });
            return null;
        }
        observation.addDisplay(observed_display);
    }
    if (captured_space_count < workspaceCount()) {
        log.warn("native topology: configured workspaces exceed ordinary Spaces configured={d} available={d}", .{
            workspaceCount(),
            captured_space_count,
        });
        return null;
    }

    const topology = state_mod.mapNativeTopology(
        observation,
        &g_state.native_topology,
        &g_state.workspace_topology,
        &g_state.spaces,
        workspaceCount(),
        primaryDisplayId(),
        mapping,
    ) orelse {
        log.warn("native topology: workspace mapping failed mapping={s} configured={d} captured={d} displays={d} primary_display={d}", .{
            @tagName(mapping), workspaceCount(), captured_space_count, observation.display_count, primaryDisplayId(),
        });
        return null;
    };
    return topology;
}

fn dispatchStateEvent(event: state_mod.Event) void {
    const transition = state_mod.reduce(&g_state, event);
    g_dim_dirty = true;

    for (transition.effects[0..transition.effect_count]) |effect| {
        const is_queued = switch (effect) {
            .window_removed => |removal| g_window_removal_queue.push(removal),
            // Run now: a discovery pass can track more windows than the
            // effect queue holds.
            .request_pending_role_readiness => |candidate| {
                window_readiness.request(candidate.process_id, candidate.window_id, .pending_role);
                continue;
            },
            else => g_state_effect_queue.push(effect),
        };
        if (!is_queued) @panic("state effect queue overflow");
    }

    drainStateEffects();
}

fn drainStateEffects() void {
    if (g_state_effect_drain_active) return;

    g_state_effect_drain_active = true;
    defer g_state_effect_drain_active = false;

    // Removals release per-window shell state, which nothing else reads once
    // the window left the catalog, so running them after the other effects
    // is safe.
    while (true) {
        if (g_state_effect_queue.pop()) |effect| {
            executeStateEffect(effect);
            continue;
        }
        const removal = g_window_removal_queue.pop() orelse break;
        executeWindowRemoved(removal);
    }
    refreshRolePolling();
    scheduleNativeObservation();
    scheduleNativeWorkspaceMoveObservation();
    hideTransitioningDim();
}

/// Fire the native observation at its due time. The role poll would run it
/// up to 100ms late, and a switch re-observes every 50ms until it lands, so
/// that lag lands on every hop of a queued switch.
fn scheduleNativeObservation() void {
    const timer = g_state.observation_timer orelse return;
    if (g_scheduled_observation) |scheduled| {
        if (std.meta.eql(scheduled, timer)) return;
    }
    g_scheduled_observation = timer;
    g_observation_generation +%= 1;

    const delay_ms = timer.due_at_ms -| nativeStateNowMs();
    c.dispatch_after_f(
        c.dispatch_time(c.DISPATCH_TIME_NOW, @intCast(delay_ms * std.time.ns_per_ms)),
        cg_extra.dispatch_get_main_queue(),
        @ptrFromInt(g_observation_generation),
        nativeObservationTimerFired,
    );
}

/// Wake for the trailing sample instead of waiting for the next role poll,
/// which adds up to a full poll interval of visible lag between an app
/// finishing its own resize and bobrwm settling the layout around it. Every
/// notification postpones the sample, so wakes before the last one find
/// nothing due.
fn scheduleGeometryResample() void {
    // Past the resample deadline so the final wake never lands just short of it.
    const delay_ns = geometry_mod.default_resample_delay_ns + std.time.ns_per_ms;
    c.dispatch_after_f(
        c.dispatch_time(c.DISPATCH_TIME_NOW, @intCast(delay_ns)),
        cg_extra.dispatch_get_main_queue(),
        null,
        geometryResampleTimerFired,
    );
}

fn geometryResampleTimerFired(_: ?*anyopaque) callconv(.c) void {
    bw_emit_event(shim.BW_EVENT_GEOMETRY_RESAMPLE_DUE, 0, 0);
}

/// Called on an ax_writer queue. Hands the rejection to the main thread,
/// which owns the intent the write was recorded under.
fn geometryWriteFailed(pid: i32, wid: u32) void {
    bw_emit_event(shim.BW_EVENT_GEOMETRY_WRITE_FAILED, pid, wid);
}

/// Undo the optimistic bookkeeping for a write the app rejected. The intent
/// would otherwise classify the window's real frame as an in-flight echo, and
/// the stored target would make retile believe the window is already placed.
/// No retile is requested: an app that keeps rejecting must not be retried
/// in a loop, and the next retile repairs it as before.
fn handleGeometryWriteFailed(wid: u32) void {
    var win = managedWindow(wid) orelse return;
    log.debug("geometry: write rejected wid={d}", .{wid});
    dispatchStateEvent(.{ .geometry = .{ .drop_intent = wid } });
    win.frame = physicalFrame(wid, win.frame);
    _ = updateManagedWindow(win);
}

fn nativeObservationTimerFired(context: ?*anyopaque) callconv(.c) void {
    const generation: u32 = @intCast(@intFromPtr(context));
    bw_emit_event(shim.BW_EVENT_NATIVE_OBSERVATION_DUE, 0, generation);
}

fn executeStateEffect(effect: state_mod.Effect) void {
    switch (effect) {
        .switch_native_space => |value| executeNativeSwitch(value),
        .cancel_native_gesture => |direction| {
            if (!skylight.postDockSwipe(.ended, direction, 0)) log.warn("native gesture cancellation failed", .{});
        },
        .post_native_gesture => |value| executeNativeGesture(value),
        .schedule_native_gesture => |epoch| scheduleNativeGesture(epoch),
        .observe_native_topology => |epoch| observeNativeTopology(epoch),
        .native_switch_completed => |value| completeNativeSwitch(value.space, value.epoch),
        .native_switch_failed => |value| failNativeSwitch(value),
        .native_topology_changed => reconcileObservedNativeTopology(),
        .workspace_switch_ready => |workspace_switch| executeWorkspaceSwitch(workspace_switch),
        .native_switch_rejected => |space| log.warn("native workspace switch rejected display={d} workspace={d}", .{
            space.display_id,
            space.workspace_id,
        }),
        .window_catalog_rejected => |rejection| log.warn("window catalog rejected wid={d} reason={s}", .{
            rejection.window_id,
            @tagName(rejection.reason),
        }),
        .window_removed => unreachable, // Queued and run apart, see drainStateEffects.
        .request_pending_role_readiness => unreachable, // Run at dispatch, see dispatchStateEvent.
        .workspace_transition_started => |transition| executeWorkspaceTransitionStarted(transition),
        .workspace_transition_settled => |settlement| executeWorkspaceTransitionSettled(settlement),
        .move_native_window => |pending| executeNativeWindowMove(pending),
        .retry_native_window_move => |pending| retryNativeWindowMove(pending),
        .rollback_native_window_move => |pending| executeNativeWindowMoveRollback(pending),
        .native_window_move_confirmed => |pending| log.debug("native window move: confirmed wid={d} workspace={d}", .{
            pending.window_id,
            pending.target.workspace_id,
        }),
        .native_window_move_cancelled => |pending| log.debug("native window move: cancelled wid={d} workspace={d}", .{
            pending.window_id,
            pending.target.workspace_id,
        }),
        .native_window_move_rolled_back => |pending| completeNativeWindowMoveRollback(pending),
        .native_window_move_rollback_deferred => |pending| log.warn("native window move: rollback deferred wid={d} source={d} target={d}", .{
            pending.window_id,
            pending.source.workspace_id,
            pending.target.workspace_id,
        }),
        .native_window_move_rejected => |request| log.warn("native window move: tracking rejected wid={d} source={d} target={d}", .{
            request.window_id,
            request.source.workspace_id,
            request.target.workspace_id,
        }),
        .move_native_workspace_spaces => |pending| executeNativeWorkspaceMove(pending),
        .native_workspace_move_completed => |pending| completeNativeWorkspaceMove(pending),
        .focus_followed_window => |focus| {
            log.debug("focus followed window wid={d} pid={d}", .{ focus.window_id, focus.process_id });
            focusWindow(focus.process_id, focus.window_id);
        },
        .place_native_window => |placement| {
            g_adoption_on_screen = null;
            log.debug("native window placement wid={d} -> workspace={d} space={d}", .{
                placement.window_id,
                placement.target.workspace_id,
                placement.target.key.id,
            });
            if (!moveTabGroupToNativeSpace(placement.window_id, placement.target)) {
                log.warn("native window placement failed wid={d}", .{placement.window_id});
            }
        },
        .hide_native_spaces => |hidden| {
            if (!g_sky.?.hideNativeSpaces(hidden.slice())) log.warn("hide native Spaces failed count={d}", .{hidden.count});
        },
        .native_workspace_move_failed => |failure| {
            log.warn("native workspace move failed source={d} target={d}", .{
                failure.source.workspace_id,
                failure.target.workspace_id,
            });
            // Windows never left their Spaces; adopt wherever the Spaces are.
            reconcileNativeSpaceTopologyIfNeeded();
        },
        .native_workspace_move_rejected => |request| log.debug("native workspace move rejected target={any} source_display={?d}", .{
            request.target,
            request.source_display_id,
        }),
        .apply_pending_focus => |pending| applyPendingFocusEntry(pending),
        .window_focus_deferred => |deferred| executeWindowFocusDeferred(deferred),
        .window_focus_accepted => |accepted| executeWindowFocusAccepted(accepted),
        .follow_focus_ignored_during_native_switch => |ignored| log.debug("follow focus ignored during native switch wid={d} pid={d} workspace={d} target_workspace={d}", .{
            ignored.observation.window_id,
            ignored.observation.process_id,
            ignored.observation.target.workspace_id,
            ignored.pending_target.workspace_id,
        }),
        .follow_focus_ignored_inactive_app => |ignored| log.debug("follow focus ignored from inactive app wid={d} pid={d} workspace={d} active_pid={d}", .{
            ignored.window_id,
            ignored.process_id,
            ignored.target.workspace_id,
            g_state.active_process_id orelse 0,
        }),
        .activation_focus_accepted => |focus| applyActivationFocus(focus.process_id, focus.window_id),
        .activation_focus_stale => |stale| log.debug("window focused: stale activation pid={d} active_pid={d}", .{
            stale.process_id,
            stale.active_process_id orelse 0,
        }),
        .follow_focus_deferred => |deferred| log.debug("follow focus deferred wid={d} leader={d} pid={d} workspace={d} display={d} epoch={d} target_workspace={d} completion={s}", .{
            deferred.observation.window_id,
            deferred.observation.leader_window_id,
            deferred.observation.process_id,
            deferred.observation.target.workspace_id,
            deferred.observation.target.display_id,
            deferred.transition.epoch,
            deferred.transition.target.workspace_id,
            if (deferred.transition.completion_reason) |reason| @tagName(reason) else "none",
        }),
        .pending_role_ready => |ready| executePendingRoleReady(ready),
        .pending_role_expired => |candidate| log.warn("pending-role: retry budget exhausted pid={d} wid={d}", .{
            candidate.process_id,
            candidate.window_id,
        }),
        .deferred_window_ready => |ready| executeDeferredWindowReady(ready),
        .deferred_window_expired => |expired| {
            const message = "deferred-window: retry budget exhausted pid={d} wid={d} reason={s}";
            const args = .{
                expired.candidate.process_id,
                expired.candidate.window_id,
                @tagName(expired.reason),
            };
            // Off-screen candidates may legitimately stay hidden.
            switch (expired.reason) {
                .off_screen => log.debug(message, args),
                .role_pending, .unsettled_bounds => log.warn(message, args),
            }
        },
        .app_launch_retry_ready => |process_id| executeAppLaunchRetry(process_id),
        .focus_retry_resolved => |resolved| {
            log.debug("focus-retry: resolved pid={d} wid={d}", .{ resolved.process_id, resolved.window_id });
            _ = confirmMouseFocus(resolved.process_id, resolved.window_id);
            reconcileFocusedWindow(resolved.process_id, resolved.window_id);
        },
        .focus_retry_expired => |process_id| log.debug("focus-retry: gave up pid={d}", .{process_id}),
        .discovery_queue_full => |queue| if (!g_warned_full_discovery_queues.contains(queue)) {
            g_warned_full_discovery_queues.insert(queue);
            log.warn("discovery queue {s} full; dropping new entries until it drains", .{@tagName(queue)});
        },
        .process_ended => |process_id| releaseProcess(process_id),
        .process_replaced => |process_id| executeProcessReplaced(process_id),
        .process_table_full => |identity| if (!g_has_warned_process_table_full) {
            g_has_warned_process_table_full = true;
            log.warn("process table full limit={d} pid={d}; reused PIDs of untracked processes go undetected", .{
                state_mod.max_tracked_processes,
                identity.process_id,
            });
        },
        .display_resettle_due => {
            log.debug("display resettle", .{});
            reconcileDisplays(g_state.display_resettle_cause);
        },
        .reconcile_displays => {
            log.debug("display changed", .{});
            reconcileDisplays(.display_change);
        },
        .focus_window => |focus| {
            cancelPendingMouseFocus(false, false);
            focusWindow(focus.process_id, focus.window_id);
            const window = managedWindow(focus.window_id) orelse return;
            observeWindowFocus(window, .keyboard, null);
        },
        .windows_swapped => |swap| log.debug("swap {s}: wid={d} <-> wid={d}", .{
            @tagName(swap.direction),
            swap.first_window_id,
            swap.second_window_id,
        }),
        .window_mode_changed => |change| log.debug("window {d} mode: {s} → {s}", .{
            change.window_id,
            @tagName(change.previous),
            @tagName(change.current),
        }),
        .fullscreen_changed => |fullscreen| executeFullscreenChanged(fullscreen),
        .center_window => |center| executeCenterWindow(center),
        .window_moved => |move| executeWindowMoved(move),
        .show_drag_preview => |frame| tile_preview.show(frame.x, frame.y, frame.width, frame.height),
        .hide_drag_preview => tile_preview.hide(),
        .cancel_mouse_focus => cancelPendingMouseFocus(false, true),
        .pointer_drag_completed => |completion| {
            if (completion.swapped_window_ids) |swapped| {
                log.debug("window move swap wid={d} target={d}", .{ swapped.first, swapped.second });
            }
            if (completion.should_retile) retile();
        },
        .retile_requested => |request| executeRetileRequest(request),
        .cleanup_requested => |request| executeCleanupRequest(request),
        .clean_offscreen_windows => |cleanup| if (cleanupOffscreenWindows(&cleanup)) requestRetileAllDisplays(),
        .spaces_settings_changed => |settings| {
            if (settings.rearranges_automatically) {
                log.warn("macOS rearranges Spaces by recent use; workspace numbers can change when BobrWM restarts", .{});
            }
            if (settings.displays_share_spaces) {
                log.warn("\"Displays have separate Spaces\" is off; workspaces cannot be mapped per display", .{});
            }
            statusbar.setSpacesWarnings(settings.rearranges_automatically, settings.displays_share_spaces);
        },
        .cleanup_request_overflow => |process_id| {
            log.warn("cleanup: pid queue saturated, scheduling broad reconciliation pid={d}", .{process_id});
            g_event_overflow_recovery_pending = true;
        },
        .geometry => |geometry_effect| executeGeometryEffect(geometry_effect),
        .layout => |layout_effect| executeLayoutEffect(layout_effect),
    }
}

fn executeFullscreenChanged(fullscreen: state_mod.FullscreenEffect) void {
    if (fullscreen.restore_frame) |target| {
        const visible = managedWindow(fullscreen.window_id) orelse return;
        const succeeded = applyWindowFrame(
            fullscreen.process_id,
            fullscreen.window_id,
            visible.frame,
            target,
            false,
            .floating_restore,
        );
        dispatchStateEvent(.{ .window_frame_command_result = .{
            .leader_window_id = fullscreen.leader_window_id,
            .window_id = fullscreen.window_id,
            .target_frame = target,
            .should_save_float_frame = false,
            .succeeded = succeeded,
        } });
        if (succeeded) applyFrameToTabGroup(fullscreen.leader_window_id, target);
    }
    log.debug("fullscreen {s} wid={d} mode={s}", .{
        if (fullscreen.is_fullscreen) "on" else "off",
        fullscreen.leader_window_id,
        @tagName(fullscreen.mode),
    });
}

fn executeCenterWindow(center: state_mod.CenterWindowEffect) void {
    const succeeded = setWindowFrameTracked(center.process_id, center.window_id, center.target_frame, .user_command);
    dispatchStateEvent(.{ .window_frame_command_result = .{
        .leader_window_id = center.leader_window_id,
        .window_id = center.window_id,
        .target_frame = center.target_frame,
        .should_save_float_frame = true,
        .succeeded = succeeded,
    } });
    if (!succeeded) {
        log.warn("center floating: frame write rejected wid={d}", .{center.window_id});
        return;
    }
    applyFrameToTabGroup(center.leader_window_id, center.target_frame);
    log.debug("center floating wid={d} → x={d:.0} y={d:.0}", .{
        center.window_id,
        center.target_frame.x,
        center.target_frame.y,
    });
}

fn executeWindowMoved(move: state_mod.WindowMoveEffect) void {
    const current_space = managedWindowSpace(move.window_id) orelse return;
    if (!current_space.key.eql(move.target.key)) return;
    if (move.should_follow_focus) {
        const window = managedWindow(move.window_id) orelse return;
        observeWindowFocus(window, .keyboard, null);
    }
    log.debug("window moved wid={d} source={d} target={d}", .{
        move.window_id,
        move.source.workspace_id,
        move.target.workspace_id,
    });
}

fn executePendingRoleReady(ready: state_mod.ReadyWindowCandidate) void {
    const candidate = ready.candidate;
    if (!addNewWindowManaged(candidate.process_id, candidate.window_id, ready.is_resizable) and
        managedWindow(candidate.window_id) == null) return;

    retile();
    updateStatusBar();
}

fn executeDeferredWindowReady(ready: state_mod.ReadyWindowCandidate) void {
    const candidate = ready.candidate;
    if (addNewWindowManaged(candidate.process_id, candidate.window_id, ready.is_resizable) or
        managedWindow(candidate.window_id) != null)
    {
        untrackDeferredWindowCandidate(candidate.window_id);
        retile();
        updateStatusBar();
        return;
    }
    if (!g_state.hasDeferredWindowCandidate(candidate.window_id)) return;
    dispatchStateEvent(.{ .deferred_window_promotion_failed = candidate.window_id });
}

fn executeAppLaunchRetry(process_id: i32) void {
    log.debug("app-launch-retry: retrying discovery for pid={d}", .{process_id});
    ax_observer.observeApp(process_id);
    discoverWindows(.runtime);
    retile();
    updateStatusBar();
}

fn executeRetileRequest(request: state_mod.RetileRequest) void {
    if (request.all_displays) {
        retileAllDisplays();
        return;
    }
    for (request.display_ids[0..request.display_count]) |display_id| {
        retileDisplay(display_id);
    }
}

fn executeCleanupRequest(request: state_mod.CleanupRequest) void {
    var removed_any = false;
    for (request.process_ids[0..request.process_count]) |process_id| {
        if (cleanupWorkspaceWindowsForPid(process_id)) removed_any = true;
    }
    for (request.offscreen_process_ids[0..request.offscreen_process_count]) |process_id| {
        _ = app_windows.request(process_id, .offscreen_cleanup);
    }
    if (removed_any) requestRetileAllDisplays();
}

fn executeLayoutEffect(effect: tiling.Effect) void {
    switch (effect) {
        .rejected => |rejection| log.warn("layout state rejected wid={d} reason={s}", .{
            rejection.window_id orelse 0,
            @tagName(rejection.reason),
        }),
    }
}

fn executeGeometryEffect(effect: geometry_mod.Effect) void {
    switch (effect) {
        .observed => |observation| executeWindowGeometryObserved(observation),
        .settled => |observation| executeWindowGeometrySettled(observation),
        .rejected => |rejection| log.warn("geometry state rejected wid={d} reason={s}", .{
            rejection.window_id,
            @tagName(rejection.reason),
        }),
    }
}

fn executeWindowGeometryObserved(
    observation: @FieldType(geometry_mod.Effect, "observed"),
) void {
    if (observation.owner == .manager) {
        log.debug("geometry: ignored manager echo wid={d}", .{observation.window_id});
        return;
    }
    if (observation.owner == .external) {
        // Layout repair waits for the trailing sample, which every
        // notification pushes out. An app animating its own frame (Rex
        // resizing for its sidebar) then finishes before bobrwm writes once,
        // instead of both animating the window at the same time. Following
        // the resize into the splits happens live so neighbors move with it.
        if (isLayoutOwned(observation.window_id)) {
            fitLayoutToWindowFrame(observation.window_id, observation.frame);
            scheduleGeometryResample();
            return;
        }
        handleExternalWindowGeometry(observation.window_id, observation.frame, true);
        return;
    }

    const tab_dragged_out = checkTabDragOut(observation.process_id, observation.window_id);
    const layout_wid = g_state.windowTabLeader(observation.window_id);

    if (updateDraggedWindowGeometry(observation.window_id, observation.frame)) {
        retile();
        return;
    }
    if (tab_dragged_out) {
        if (managedWindow(layout_wid)) |win| {
            observeWindowFocus(win, .drag, null);
        }
        retile();
    }
    if (managedWindow(layout_wid)) |win| {
        if (win.is_fullscreen) {
            retile();
            return;
        }
    }
    if (g_state.pointer_drag.active_window_id == observation.window_id) {
        if (managedWindow(layout_wid)) |win| {
            const space = managedWindowSpace(win.wid) orelse return;
            if (win.mode == .tiled and !win.is_fullscreen and spaceVisible(space)) {
                dispatchStateEvent(.{ .pointer_geometry_reconcile_requested = observation.window_id });
            }
        }
    }
    if (observation.is_move) {
        updateWindowMovePreview(layout_wid);
    } else {
        clearDragPreview();
    }
}

fn executeWindowGeometrySettled(
    observation: @FieldType(geometry_mod.Effect, "settled"),
) void {
    switch (observation.owner) {
        .manager => return,
        .manager_unsettled, .manager_abandoned => {
            const intent = observation.pending_intent orelse return;
            if (reconcileDivergedGeometryIntent(observation.window_id, intent)) return;
            // An app that resized itself right after a manager write lands
            // here rather than on the external path; follow it the same way
            // instead of forcing the window back into its old tile.
            fitLayoutToWindowFrame(observation.window_id, observation.frame);
            if (observation.owner == .manager_unsettled and repairUnsettledLayoutGeometry(observation.window_id)) return;

            logUnsettledGeometry(observation, intent);
            return;
        },
        // The drop already reconciled a dragged window into its new slot;
        // only an app's own change may move the splits.
        .user => handleExternalWindowGeometry(observation.window_id, observation.frame, false),
        .external => handleExternalWindowGeometry(observation.window_id, observation.frame, true),
    }
}

/// Rewrite a layout-owned window whose frame diverged from the manager's
/// write. Notifications inside the settle interval are attributed to that
/// write, so an app frame animation that outlasts it (Rex growing or
/// shrinking for its sidebar) produces no external event to trigger repair.
fn repairUnsettledLayoutGeometry(wid: u32) bool {
    if (!isLayoutOwned(wid)) return false;
    const space = managedWindowSpace(wid) orelse return false;
    if (!spaceVisible(space)) return false;

    log.debug("geometry: unsettled layout write wid={d}; scheduling repair", .{wid});
    requestRetileDisplay(space.display_id);
    return true;
}

/// Whether retile owns the window's frame, so drift is repaired rather than
/// adopted as the window's new geometry.
fn isLayoutOwned(wid: u32) bool {
    const win = managedWindow(wid) orelse return false;
    return win.mode == .tiled or win.is_fullscreen;
}

fn logUnsettledGeometry(observation: @FieldType(geometry_mod.Effect, "settled"), intent: geometry_mod.Intent) void {
    const win = managedWindow(observation.window_id) orelse return;
    const space = managedWindowSpace(observation.window_id) orelse return;
    var app_buf: [256]u8 = undefined;
    const app = appBundleId(win.pid, &app_buf) orelse "unknown";
    switch (intent.target) {
        .frame => |target| log.warn("geometry: frame intent did not converge wid={d} pid={d} app={s} workspace={d} display={d} source={s} generation={d} target=({d:.0},{d:.0},{d:.0},{d:.0}) observed=({d:.0},{d:.0},{d:.0},{d:.0}) delta=({d:.0},{d:.0},{d:.0},{d:.0})", .{
            observation.window_id,          win.pid,                        app,                                    space.workspace_id,                       space.display_id,
            @tagName(intent.source),        intent.generation,              target.x,                               target.y,                                 target.width,
            target.height,                  observation.frame.x,            observation.frame.y,                    observation.frame.width,                  observation.frame.height,
            observation.frame.x - target.x, observation.frame.y - target.y, observation.frame.width - target.width, observation.frame.height - target.height,
        }),
        .position => |target| log.warn("geometry: position intent did not converge wid={d} pid={d} app={s} workspace={d} display={d} source={s} generation={d} target=({d:.0},{d:.0}) observed=({d:.0},{d:.0}) delta=({d:.0},{d:.0})", .{
            observation.window_id,   win.pid,                        app,                            space.workspace_id, space.display_id,
            @tagName(intent.source), intent.generation,              target.x,                       target.y,           observation.frame.x,
            observation.frame.y,     observation.frame.x - target.x, observation.frame.y - target.y,
        }),
    }
}

fn executeWindowFocusDeferred(deferred: @FieldType(state_mod.Effect, "window_focus_deferred")) void {
    const observation = deferred.observation;
    const transition = deferred.transition;
    log.debug("workspace transition focus deferred epoch={d} wid={d} pid={d} source={s} workspace={d} display={d} target_workspace={d} target_display={d} visible={}", .{
        transition.epoch,
        observation.window_id,
        observation.process_id,
        @tagName(observation.source),
        observation.target.workspace_id,
        observation.target.display_id,
        transition.target.workspace_id,
        transition.target.display_id,
        observation.is_target_visible,
    });
    if (observation.source == .keyboard) return;

    log.debug("workspace transition pending focus queued epoch={d} wid={d} pid={d} source={s} workspace={d} display={d} target_workspace={d} target_display={d} pending={d}", .{
        transition.epoch,
        observation.window_id,
        observation.process_id,
        @tagName(observation.source),
        observation.target.workspace_id,
        observation.target.display_id,
        transition.target.workspace_id,
        transition.target.display_id,
        deferred.pending_count,
    });
}

fn executeWindowFocusAccepted(accepted: @FieldType(state_mod.Effect, "window_focus_accepted")) void {
    const observation = accepted.observation;
    const transition = accepted.transition;
    log.debug("workspace transition focus accepted epoch={d} wid={d} pid={d} source={s} workspace={d} display={d} target_workspace={d} target_display={d}", .{
        transition.epoch,
        observation.window_id,
        observation.process_id,
        @tagName(observation.source),
        observation.target.workspace_id,
        observation.target.display_id,
        transition.target.workspace_id,
        transition.target.display_id,
    });
    if (transition.completion_reason != null) return;

    log.debug("workspace transition marked complete epoch={d} kind={s} workspace={d} display={d} reason={s}", .{
        transition.epoch,
        @tagName(transition.kind),
        transition.target.workspace_id,
        transition.target.display_id,
        @tagName(state_mod.WorkspaceTransitionCompletionReason.focus_accepted),
    });
}

fn executeNativeWindowMove(pending: state_mod.PendingNativeWindowMove) void {
    g_adoption_on_screen = null;
    if (moveTabGroupToNativeSpace(pending.window_id, pending.target)) return;

    log.warn("native window move: initial write failed wid={d} workspace={d}", .{
        pending.window_id,
        pending.target.workspace_id,
    });
    executeNativeWindowMoveRollback(pending);
}

fn retryNativeWindowMove(pending: state_mod.PendingNativeWindowMove) void {
    if (!moveTabGroupToNativeSpace(pending.window_id, pending.target)) {
        log.warn("native window move: retry failed wid={d} workspace={d}", .{
            pending.window_id,
            pending.target.workspace_id,
        });
        return;
    }
    log.debug("native window move: retry wid={d} workspace={d}", .{
        pending.window_id,
        pending.target.workspace_id,
    });
}

fn executeNativeWindowMoveRollback(pending: state_mod.PendingNativeWindowMove) void {
    const succeeded = rollbackNativeWindowMove(pending.window_id, pending);
    dispatchStateEvent(.{ .native_window_move_rollback_result = .{
        .window_id = pending.window_id,
        .epoch = pending.epoch,
        .succeeded = succeeded,
    } });
}

fn completeNativeWindowMoveRollback(pending: state_mod.PendingNativeWindowMove) void {
    log.warn("native window move: destination not confirmed; restored wid={d} workspace={d}", .{
        pending.window_id,
        pending.source.workspace_id,
    });
    retile();
    updateStatusBar();
}

fn executeWorkspaceTransitionStarted(transition: state_mod.WorkspaceTransition) void {
    const current = g_state.workspace_transition orelse return;
    if (current.epoch != transition.epoch) return;

    log.debug("workspace transition started epoch={d} kind={s} workspace={d} display={d}", .{
        transition.epoch,
        @tagName(transition.kind),
        transition.target.workspace_id,
        transition.target.display_id,
    });
}

fn executeWorkspaceTransitionSettled(settlement: state_mod.WorkspaceTransitionSettlement) void {
    if (g_state.workspace_transition != null) return;

    const transition = settlement.transition;
    if (settlement.reason == .completed) {
        const reason = transition.completion_reason.?;
        log.debug("workspace transition completed epoch={d} kind={s} workspace={d} display={d} reason={s}", .{
            transition.epoch,
            @tagName(transition.kind),
            transition.target.workspace_id,
            transition.target.display_id,
            @tagName(reason),
        });
    } else if (settlement.reason == .deadline_expired) {
        const front_pid = g_state.active_process_id orelse 0;
        const active_workspace_id = activeWorkspaceIdForDisplay(transition.target.display_id);
        log.warn(
            "workspace transition watchdog expired epoch={d} kind={s} workspace={d} display={d} active_workspace={d} focused_display={d} front_pid={d}",
            .{
                transition.epoch,
                @tagName(transition.kind),
                transition.target.workspace_id,
                transition.target.display_id,
                active_workspace_id,
                focusedDisplayId(),
                front_pid,
            },
        );
    } else {
        log.debug("workspace transition cancelled epoch={d} kind={s} workspace={d} display={d} reason={s}", .{
            transition.epoch,
            @tagName(transition.kind),
            transition.target.workspace_id,
            transition.target.display_id,
            @tagName(settlement.reason),
        });
    }

    reconcileVisibleFramesFromWindowServer();
    applyDeferredFollowFocus(settlement.deferred_follow_focus);
}

fn executeNativeSwitch(effect: @FieldType(state_mod.Effect, "switch_native_space")) void {
    const pending = g_state.pending_switch orelse return;
    if (pending.epoch != effect.epoch or pending.phase != .preparing) return;
    // Before WindowServer starts the slide; the effect drain's own hide runs
    // after the gesture is already posted.
    hideTransitioningDim();

    const request = effect.request;
    const native_space_id = request.target.key.id;
    if (effect.direct_source_space_id) |source_space_id| {
        if (g_sky.?.switchNativeSpaceDirect(request.target.display_id, source_space_id, native_space_id)) {
            dispatchStateEvent(.{ .native_direct_switch_dispatched = .{
                .epoch = effect.epoch,
                .at_ms = nativeStateNowMs(),
            } });
            log.debug("native workspace direct switch requested epoch={d} display={d} workspace={d} source={d} target={d}", .{
                effect.epoch,
                request.target.display_id,
                request.target.workspace_id,
                source_space_id,
                native_space_id,
            });
            updateStatusBar();
            return;
        }
    }

    const plan = g_sky.?.prepareNativeSpaceSwitch(request.target.display_id, native_space_id) orelse {
        dispatchStateEvent(.{ .native_switch_effect_failed = .{
            .epoch = effect.epoch,
            .at_ms = nativeStateNowMs(),
        } });
        return;
    };

    dispatchStateEvent(.{ .native_gesture_prepared = .{
        .epoch = effect.epoch,
        .plan = plan,
        .at_ms = nativeStateNowMs(),
    } });

    log.debug("native workspace switch requested epoch={d} display={d} workspace={d} space={d}", .{
        effect.epoch,
        request.target.display_id,
        request.target.workspace_id,
        native_space_id,
    });
    updateStatusBar();
}

fn executeNativeGesture(effect: @FieldType(state_mod.Effect, "post_native_gesture")) void {
    const pending = g_state.pending_switch orelse return;
    if (pending.epoch != effect.epoch or pending.phase != .delivering) return;
    const gesture = pending.gesture orelse return;
    if (gesture.phase != effect.phase or gesture.due_at_ms != null) return;

    const succeeded = skylight.postDockSwipe(effect.phase, effect.direction, effect.velocity);
    log.debug("native gesture delivery epoch={d} workspace={d} phase={s} direction={s} velocity={d} posted={}", .{
        effect.epoch,               pending.request.target.workspace_id, @tagName(effect.phase),
        @tagName(effect.direction), effect.velocity,                     succeeded,
    });
    dispatchStateEvent(.{ .native_gesture_posted = .{
        .epoch = effect.epoch,
        .phase = effect.phase,
        .succeeded = succeeded,
        .at_ms = nativeStateNowMs(),
    } });
}

fn scheduleNativeGesture(epoch: state_mod.Epoch) void {
    c.dispatch_after_f(
        c.dispatch_time(c.DISPATCH_TIME_NOW, @import("native_gesture.zig").phase_delay_ms * std.time.ns_per_ms),
        cg_extra.dispatch_get_main_queue(),
        @ptrFromInt(epoch),
        nativeGestureTimerFired,
    );
}

fn nativeGestureTimerFired(context: ?*anyopaque) callconv(.c) void {
    dispatchStateEvent(.{ .native_gesture_timer_fired = .{
        .epoch = @intFromPtr(context),
        .at_ms = nativeStateNowMs(),
    } });
}

fn executeWorkspaceSwitch(workspace_switch: state_mod.WorkspaceSwitchEffect) void {
    updateStatusBar();
    focusWorkspaceWindow(workspace_switch.target);
}

fn observeNativeTopology(epoch: state_mod.Epoch) void {
    const at_ms = nativeStateNowMs();
    const topology = captureNativeTopology(.preserve_space_ids) orelse {
        dispatchStateEvent(.{ .native_topology_unavailable = .{
            .epoch = epoch,
            .at_ms = at_ms,
        } });
        return;
    };
    var is_animating: ?bool = null;
    if (g_state.pending_switch) |pending| {
        is_animating = g_sky.?.nativeDisplayIsAnimating(pending.request.target.display_id);
        const display = topology.findDisplay(pending.request.target.display_id);
        log.debug("native switch observe epoch={d} phase={s} target_space={d} observed_space={?d} animating={?} queued={?d} remaining_ms={d}", .{
            pending.epoch,
            @tagName(pending.phase),
            pending.request.target.key.id,
            if (display) |value| value.observed_space_id else null,
            is_animating,
            if (g_state.queued_switch) |queued| queued.target.workspace_id else null,
            pending.deadline_at_ms -| at_ms,
        });
    }
    dispatchStateEvent(.{ .native_topology_observed = .{
        .topology = &topology,
        .epoch = epoch,
        .at_ms = at_ms,
        .is_animating = is_animating,
    } });
}

fn completeNativeSwitch(space: state_mod.SpaceRef, epoch: state_mod.Epoch) void {
    const started_ns = nanoTimestamp();
    if (g_state.space(space.key) == null) return;

    // Windows dragged between Spaces in Mission Control change no topology;
    // a shown Space is the first chance to see where they went.
    observeWindowPlacements(.settled);
    discoverWindows(.native_switch);
    clearDragPreview();
    requestRetileDisplay(space.display_id);
    if (!g_event_drain_active) flushRetileRequests();
    updateStatusBar();

    const elapsed_ms = @divTrunc(nanoTimestamp() - started_ns, std.time.ns_per_ms);
    log.debug("[trace] native workspace switch completed state_epoch={d} workspace={d} display={d} elapsed_ms={}", .{
        epoch,
        space.workspace_id,
        space.display_id,
        elapsed_ms,
    });
}

fn failNativeSwitch(failure: @FieldType(state_mod.Effect, "native_switch_failed")) void {
    log.warn("native workspace switch failed state_epoch={d} display={d} workspace={d} target_space={d} reason={s} actual_space={d} actual_workspace={d}", .{
        failure.epoch,
        failure.request.target.display_id,
        failure.request.target.workspace_id,
        failure.request.target.key.id,
        @tagName(failure.reason),
        if (failure.actual) |actual| actual.key.id else 0,
        if (failure.actual) |actual| actual.workspace_id else 0,
    });
    reconcileObservedNativeTopology();
}

fn reconcileObservedNativeTopology() void {
    const started_ns = nanoTimestamp();
    observeWindowPlacements(.settled);
    discoverWindows(.runtime);
    retile();
    updateStatusBar();

    const elapsed_ms = @divTrunc(nanoTimestamp() - started_ns, std.time.ns_per_ms);
    log.debug("[trace] native topology reconcile elapsed_ms={}", .{elapsed_ms});
}

fn observeWindowPlacements(reason: state_mod.WindowPlacementReason) void {
    var topology = g_sky.?.nativeSpaceTopology() orelse {
        log.warn("window placement: WindowServer snapshot unavailable reason={s}", .{@tagName(reason)});
        return;
    };
    defer topology.deinit();
    const on_screen = OnScreenWindows.snapshot();

    // Collected first: each observation can change the window catalog.
    var observations: [state_mod.max_managed_windows]state_mod.WindowPlacementObservation = undefined;
    var observation_count: usize = 0;
    for (g_state.windows.items()) |managed_window| {
        const wid = managed_window.window_id;
        if (g_state.windowTabLeader(wid) != wid) continue;
        const visible_wid = g_state.windowTabActive(wid);
        // Settling adopts only visible windows; skip the Space query for the rest.
        if (reason == .settled and (on_screen.truncated or !on_screen.contains(visible_wid))) continue;
        observations[observation_count] = .{
            .window_id = wid,
            .space_id = nativeSpaceIdForWindowInTopology(&topology, visible_wid),
            .is_on_screen = !on_screen.truncated and on_screen.contains(visible_wid),
            .reason = reason,
        };
        observation_count += 1;
    }

    for (observations[0..observation_count]) |observation| {
        dispatchStateEvent(.{ .window_placement_observed = observation });
    }
}

fn nativeSpaceIdForWindowInTopology(topology: *const skylight.NativeSpaceTopology, wid: u32) ?u64 {
    const sky = &g_sky.?;
    for (g_displays[0..g_display_count]) |display| {
        if (topology.spaceIdForWindow(sky, wid, display.id)) |space_id| return space_id;
    }
    return null;
}

fn processDueNativeStateObservation() bool {
    const now_ms = nativeStateNowMs();
    const timer = g_state.dueObservation(now_ms) orelse return false;
    dispatchStateEvent(.{ .observation_timer_fired = .{
        .epoch = timer.epoch,
        .at_ms = now_ms,
    } });
    return true;
}

/// On a role-poll tick, run the trailing reconcile once the arrangement has
/// been quiet for the settle delay. Returns true when it fired so the tick
/// skips the rest of its work this round.
fn processDueDisplayResettle() bool {
    const due_at_ms = g_state.display_resettle_due_at_ms orelse return false;
    const at_ms = nativeStateNowMs();
    if (at_ms < due_at_ms) return false;

    dispatchStateEvent(.{ .display_resettle_timer_fired = at_ms });
    return true;
}

/// Track a pid whose AX focused-window query returned nothing. Electron apps
/// (Discord) publish AXFocusedWindow late after activation; without a retry
/// the focus event is dropped and workspace focus state silently desyncs.
fn trackFocusRetry(pid: i32) void {
    std.debug.assert(pid > 0);
    dispatchStateEvent(.{ .track_focus_retry = .{
        .process_id = pid,
        .attempts_remaining = focus_retry_attempts_max,
        .unanswered_remaining = focus_retry_unanswered_max,
    } });
}

fn untrackFocusRetry(pid: i32) void {
    std.debug.assert(pid > 0);
    dispatchStateEvent(.{ .untrack_focus_retry = pid });
}

/// Re-query the AX focused window for tracked pids on the role-poll cadence.
/// Answers arrive as `focus_retry_observed`; ticks while a query is queued
/// collapse into it, so a hung app spends one attempt per answer, not per tick.
fn processFocusRetries() void {
    const retries = g_state.focus_retries;
    for (retries.items()) |retry| focus_query.request(retry.process_id, .retry);
}

fn trackAppLaunchRetry(pid: i32) void {
    std.debug.assert(pid > 0);
    dispatchStateEvent(.{ .track_app_launch_retry = .{
        .process_id = pid,
        .attempts_remaining = app_launch_retry_attempts_max,
    } });
}

fn processAppLaunchRetries() void {
    const retries = g_state.app_launch_retries;
    for (retries.items()) |retry| {
        dispatchStateEvent(.{ .app_launch_retry_timer_fired = retry.process_id });
    }
}

fn trackPendingRoleWindow(pid: i32, wid: u32, space: state_mod.SpaceRef) void {
    std.debug.assert(wid != 0);
    space.assertValid();
    dispatchStateEvent(.{ .track_pending_role_window = .{
        .process_id = pid,
        .window_id = wid,
        .space_key = space.key,
        .attempts_remaining = role_poll_attempts_max,
    } });
}

fn forgetGeometryIfUnmanaged(wid: u32) void {
    if (managedWindow(wid) != null) return;
    if (g_state.hasPendingRoleWindow(wid)) return;
    if (g_state.hasDeferredWindowCandidate(wid)) return;
    dispatchStateEvent(.{ .geometry = .{ .forget = wid } });
}

fn trackDeferredWindowCandidate(pid: i32, wid: u32, space: state_mod.SpaceRef) void {
    std.debug.assert(wid != 0);
    space.assertValid();
    dispatchStateEvent(.{ .track_deferred_window_candidate = .{
        .process_id = pid,
        .window_id = wid,
        .space_key = space.key,
        .attempts_remaining = role_poll_attempts_max,
    } });
}

fn untrackDeferredWindowCandidate(wid: u32) void {
    std.debug.assert(wid != 0);
    dispatchStateEvent(.{ .untrack_deferred_window_candidate = wid });
}

fn untrackWindowCandidatesForPid(pid: i32) void {
    dispatchStateEvent(.{ .untrack_window_candidates_for_process = pid });
}

/// Ask each candidate's app again; answers feed the reducer as they arrive.
fn processPendingRoleWindows() void {
    for (g_state.pending_role_windows.items()) |candidate| window_readiness.request(candidate.process_id, candidate.window_id, .pending_role);
}

fn processDeferredWindowCandidates() void {
    for (g_state.deferred_window_candidates.items()) |candidate| window_readiness.request(candidate.process_id, candidate.window_id, .deferred);
}

/// Report windows on hidden Spaces whose app rule names another workspace.
/// AX cannot reach them until their Space is shown, so they are not adopted
/// at startup; left alone, showing their Space reveals them where the rule
/// says they do not belong, and adoption then moves them away.
fn placeHiddenWindowsByRule() void {
    if (!g_config.hasAppWorkspaceRules()) return;

    var candidates: [256]shim.bw_window_info = undefined;
    const discovery = enumerateWindows(&candidates, false);
    if (discovery.truncated) log.debug("startup rule placement truncated limit={d}", .{candidates.len});

    var topology = g_sky.?.nativeSpaceTopology() orelse return;
    defer topology.deinit();

    for (candidates[0..discovery.count]) |candidate| {
        const rule_workspace_id = ruleWorkspaceId(candidate.pid) orelse continue;
        dispatchStateEvent(.{ .window_placement_observed = .{
            .window_id = candidate.wid,
            .space_id = nativeSpaceIdForWindowInTopology(&topology, candidate.wid),
            .rule_workspace_id = rule_workspace_id,
            .reason = .startup,
        } });
    }
}

/// Capture one trustworthy app-to-workspace association per process before
/// discovery. AX does not enumerate windows on inactive native Spaces, but it
/// still exposes each app's focused window. Matching that ID to the all-Space
/// CG snapshot avoids claiming unvalidated windows while letting Settings show
/// applications on workspaces that have not yet been visited.
fn captureWorkspaceApplicationInventory() void {
    g_workspace_application_inventory_count = 0;

    var candidates: [256]shim.bw_window_info = undefined;
    const discovery = enumerateWindows(&candidates, false);
    if (discovery.truncated) {
        log.debug("startup application inventory truncated limit={d}", .{candidates.len});
    }

    const started_ns = nanoTimestamp();
    const budget_ns = 500 * std.time.ns_per_ms;
    var queried_pids: [max_workspace_application_inventory]i32 = undefined;
    var queried_pid_count: usize = 0;

    // Discovery only sees on-screen windows, so an app whose windows are all
    // on hidden Spaces would go unobserved, and its new windows unnoticed.
    var observed_pids: [max_workspace_application_inventory]i32 = undefined;
    var observed_pid_count: usize = 0;
    for (candidates[0..discovery.count]) |candidate| {
        if (std.mem.findScalar(i32, observed_pids[0..observed_pid_count], candidate.pid) != null) continue;
        if (observed_pid_count == observed_pids.len) break;
        observed_pids[observed_pid_count] = candidate.pid;
        observed_pid_count += 1;
        observeProcess(candidate.pid);
        ax_observer.observeApp(candidate.pid);
    }

    for (candidates[0..discovery.count]) |candidate| {
        if (std.mem.findScalar(i32, queried_pids[0..queried_pid_count], candidate.pid) != null) continue;
        if (queried_pid_count == queried_pids.len) break;
        if (nanoTimestamp() - started_ns >= budget_ns) break;
        queried_pids[queried_pid_count] = candidate.pid;
        queried_pid_count += 1;

        const focused_window_id = focusedWindowId(candidate.pid, 0.025) orelse continue;
        const focused = findDiscoveredWindow(candidates[0..discovery.count], candidate.pid, focused_window_id) orelse continue;
        const display_id = displayIdForFrame(.{
            .x = focused.x,
            .y = focused.y,
            .width = focused.w,
            .height = focused.h,
        });
        const space = windowCandidateSpace(focused_window_id, display_id) orelse continue;
        if (g_workspace_application_inventory_count == g_workspace_application_inventory.len) break;
        g_workspace_application_inventory[g_workspace_application_inventory_count] = .{
            // Startup placement puts rule-pinned windows on their rule's Space.
            .workspace_id = ruleWorkspaceId(candidate.pid) orelse space.workspace_id,
            .process_id = candidate.pid,
        };
        g_workspace_application_inventory_count += 1;
    }

    log.debug("captured startup application inventory apps={d} queried={d}", .{
        g_workspace_application_inventory_count,
        queried_pid_count,
    });
}

fn findDiscoveredWindow(
    candidates: []const shim.bw_window_info,
    process_id: i32,
    window_id: u32,
) ?shim.bw_window_info {
    std.debug.assert(process_id > 0);
    std.debug.assert(window_id > 0);
    for (candidates) |candidate| {
        if (candidate.pid == process_id and candidate.wid == window_id) return candidate;
    }
    return null;
}

fn processManaged(process_id: i32) bool {
    std.debug.assert(process_id > 0);
    for (g_state.windows.items()) |managed_window| {
        if (managed_window.process_id == process_id) return true;
    }
    return false;
}

fn removeWorkspaceApplication(process_id: i32) void {
    std.debug.assert(process_id > 0);
    var write_index: usize = 0;
    for (g_workspace_application_inventory[0..g_workspace_application_inventory_count]) |application| {
        if (application.process_id == process_id) continue;
        g_workspace_application_inventory[write_index] = application;
        write_index += 1;
    }
    g_workspace_application_inventory_count = write_index;
}

const DiscoveryContext = enum {
    runtime,
    /// Landing on a native Space: refresh tab groups and defer observer setup.
    native_switch,
};

/// Queue every unmanaged on-screen window for adoption once its app reports
/// it ready.
fn discoverWindows(context: DiscoveryContext) void {
    // A multi-step native switch exposes intermediate Spaces long enough for
    // CG and AX discovery. Adopt only after SkyLight confirms the destination.
    if (nativeSwitchPending()) return;
    const started_ns = nanoTimestamp();

    const is_native_switch = context == .native_switch;
    const span = trace.begin("discover");
    var buf: [256]shim.bw_window_info = undefined;
    const discovery = enumerateWindows(&buf, true);
    const enumerated_ns = nanoTimestamp();
    if (discovery.truncated) {
        log.warn("window discovery truncated limit={d}; excess windows remain unmanaged", .{buf.len});
    }

    var observed_pids: [128]i32 = undefined;
    var observed_pid_count: usize = 0;

    // Requests are answered in order, so sorting by x keeps each app's
    // windows in their on-screen order.
    const slice = buf[0..discovery.count];
    std.mem.sortUnstable(shim.bw_window_info, slice, {}, struct {
        fn lessThan(_: void, a: shim.bw_window_info, b: shim.bw_window_info) bool {
            return a.x < b.x;
        }
    }.lessThan);

    for (slice) |info| {
        std.debug.assert(info.pid > 0);

        const already_observed = std.mem.findScalar(
            i32,
            observed_pids[0..observed_pid_count],
            info.pid,
        ) != null;

        // Observe the owning app even if this specific window is not yet
        // manageable (for example AX role/subrole is still pending).
        if (!already_observed) {
            observeProcess(info.pid);
            if (is_native_switch) {
                ax_observer.observeAppDeferred(info.pid);
            } else {
                ax_observer.observeApp(info.pid);
            }
            if (observed_pid_count < observed_pids.len) {
                observed_pids[observed_pid_count] = info.pid;
                observed_pid_count += 1;
            }
        }

        if (managedWindow(info.wid) != null) continue;

        const frame: window_mod.Window.Frame = .{ .x = info.x, .y = info.y, .width = info.w, .height = info.h };
        const discovered_display = displayIdForFrame(frame);
        const target_ws = windowCandidateSpace(info.wid, discovered_display) orelse {
            log.debug("discover: ignored pid={d} wid={d} on unmanaged native Space", .{ info.pid, info.wid });
            continue;
        };
        trackPendingRoleWindow(info.pid, info.wid, target_ws);
    }

    const completed_ns = nanoTimestamp();
    const spent = span.cost();
    log.debug("discover: candidates={d} enumerate_us={d} request_us={d} ax={d} sky={d} cg={d}", .{
        discovery.count,
        @divTrunc(enumerated_ns - started_ns, std.time.ns_per_us),
        @divTrunc(completed_ns - enumerated_ns, std.time.ns_per_us),
        spent.ax,
        spent.skylight,
        spent.window_list,
    });
}

/// Snapshot of the window ids CG reports on screen, excluding desktop elements
/// and fully transparent windows.
///
/// One copy answers for every window in a detection pass; asking per window
/// costs a full list copy each time.
const OnScreenWindows = struct {
    wids: [512]u32 = undefined,
    count: usize = 0,
    truncated: bool = false,

    fn snapshot() OnScreenWindows {
        var self: OnScreenWindows = .{};

        const options: cg_extra.CGWindowListOption =
            cg_extra.kCGWindowListOptionOnScreenOnly | cg_extra.kCGWindowListExcludeDesktopElements;
        trace.countWindowList();
        const list = cg_extra.CGWindowListCopyWindowInfo(options, cg_extra.kCGNullWindowID) orelse return self;
        defer c.CFRelease(@ptrCast(list));

        const total = c.CFArrayGetCount(list);
        std.debug.assert(total >= 0);
        var i: c.CFIndex = 0;
        while (i < total) : (i += 1) {
            const info_any = c.CFArrayGetValueAtIndex(list, i) orelse continue;
            const info: c.CFDictionaryRef = @ptrCast(info_any);
            const wid_ref_any = c.CFDictionaryGetValue(info, cg_extra.kCGWindowNumber) orelse continue;
            const wid_ref: c.CFNumberRef = @ptrCast(wid_ref_any);

            var wid: u32 = 0;
            if (c.CFNumberGetValue(wid_ref, c.kCFNumberSInt32Type, &wid) == 0) continue;
            if (!cgWindowInfoVisible(info)) continue;

            self.append(wid);
            if (self.truncated) break;
        }

        return self;
    }

    fn append(self: *OnScreenWindows, wid: u32) void {
        if (self.truncated) return;
        if (self.count < self.wids.len) {
            self.wids[self.count] = wid;
            self.count += 1;
            return;
        }

        self.truncated = true;
        if (g_on_screen_truncation_logged) return;
        log.warn("on-screen window snapshot truncated limit={d}", .{self.wids.len});
        g_on_screen_truncation_logged = true;
    }

    fn contains(self: *const OnScreenWindows, wid: u32) bool {
        return std.mem.findScalar(u32, self.wids[0..self.count], wid) != null;
    }
};

/// Snapshot the managed windows of `pid` used for tab detection.
///
/// Every OS query the heuristics need happens here, so the decisions themselves
/// stay pure. `owns_workspace_slot` is the inverse of suppression: a group's
/// leader holds the slot; its other members are suppressed.
fn tabCandidates(
    pid: i32,
    on_screen: *const OnScreenWindows,
    out: []tab_detect.Candidate,
    include_on_screen: bool,
) BoundedSnapshotResult {
    std.debug.assert(pid > 0);

    var count: usize = 0;
    var truncated = false;
    for (g_state.windows.items()) |managed_window| {
        const win = managed_window.snapshot();
        if (win.pid != pid) continue;
        const space = managedWindowSpace(win.wid) orelse continue;
        const on_visible_workspace = spaceVisible(space);
        const is_on_screen = on_visible_workspace and on_screen.contains(win.wid);
        // A visible window cannot be the slot replaced by a new tab.
        if (!include_on_screen and (is_on_screen or g_state.isWindowTabSuppressed(win.wid))) continue;
        if (count == out.len) {
            truncated = true;
            break;
        }
        out[count] = .{
            .wid = win.wid,
            .pid = win.pid,
            .live_frame = liveWindowFrame(win.wid),
            .is_visible_on_screen = is_on_screen,
            .owns_workspace_slot = !g_state.isWindowTabSuppressed(win.wid),
        };
        count += 1;
    }
    return .{ .count = count, .truncated = truncated };
}

/// Combine an app's captured AX window list with WindowServer and BobrWM facts.
fn appWindowSnapshot(
    listed: *const app_windows.Snapshot,
    on_screen: *const OnScreenWindows,
    out: []tab_detect.AppWindow,
) BoundedSnapshotResult {
    var count: usize = 0;
    var truncated = listed.is_truncated or listed.is_incomplete or listed.details != .tabs;
    for (listed.items()) |listed_window| {
        if (count == out.len) {
            truncated = true;
            break;
        }
        const wid = listed_window.wid;
        out[count] = .{
            .wid = wid,
            .live_frame = liveWindowFrame(wid),
            .is_on_screen = on_screen.contains(wid),
            .is_managed = managedWindow(wid) != null,
            .tab_count = listed_window.tab_count,
        };
        const frame = out[count].live_frame orelse window_mod.Window.Frame{ .x = 0, .y = 0, .width = 0, .height = 0 };
        log.debug("tab facts: pid={d} wid={d} tabs={d} on_screen={} managed={} bounds=({d:.0},{d:.0},{d:.0},{d:.0})", .{
            listed.pid,
            wid,
            out[count].tab_count,
            out[count].is_on_screen,
            out[count].is_managed,
            frame.x,
            frame.y,
            frame.width,
            frame.height,
        });
        count += 1;
    }
    return .{ .count = count, .truncated = truncated };
}

/// Whether a window should start floating when bobrwm begins managing it.
/// Startup discovery and window creation both use this, so a window gets the
/// same mode whether it existed before bobrwm started or appeared afterwards.
fn shouldFloatWindow(pid: i32, frame: window_mod.Window.Frame, is_resizable: bool) bool {
    // An app_rules entry with .float = true floats every window of that app.
    if (g_config.app_rules.len > 0) {
        var id_buf: [256]u8 = undefined;
        if (appBundleId(pid, &id_buf)) |bundle_id| {
            if (g_config.shouldFloatApp(bundle_id)) return true;
        }
    }

    // Non-resizable windows that are undersized (≤500px in either dimension)
    // are floated instead of tiled. This catches transient splash screens and
    // updater dialogs (e.g. Discord Updater at 300x300) that have standard
    // AX roles but are not real application windows.
    return !is_resizable and (frame.width <= 500 or frame.height <= 500);
}

fn adoptReadyWindow(
    pid: i32,
    wid: u32,
    candidate_space: state_mod.SpaceRef,
    is_resizable: bool,
) bool {
    const span = trace.beginWindow("addNewWindow", pid, wid);
    defer _ = span.end();

    candidate_space.assertValid();
    if (managedWindow(wid) != null) {
        log.debug("addNewWindow: already managed pid={d} wid={d}", .{ pid, wid });
        return false;
    }
    if (nativeSwitchPending()) {
        // A readiness answer left its queue before it got here, so a switch
        // that began after the request would otherwise lose the window.
        trackDeferredWindowCandidate(pid, wid, candidate_space);
        log.debug("addNewWindow: deferred pid={d} wid={d} during native switch", .{ pid, wid });
        return false;
    }

    // New windows from Electron-family apps can be created before WindowServer
    // reports them as on-screen. Queue them for bounded re-evaluation rather
    // than dropping them on a one-shot check.
    const on_screen = g_adoption_on_screen orelse OnScreenWindows.snapshot();
    if (g_event_drain_active) g_adoption_on_screen = on_screen;
    if (on_screen.truncated or !on_screen.contains(wid)) {
        trackDeferredWindowCandidate(pid, wid, candidate_space);
        log.debug("addNewWindow: deferred pid={d} wid={d} while off-screen or visibility unknown", .{ pid, wid });
        return false;
    }
    var window_frame: window_mod.Window.Frame = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    const display_id = candidate_space.display_id;
    if (g_sky) |sky| {
        var rect: skylight.CGRect = undefined;
        trace.countSkylight();
        if (sky.getWindowBounds(sky.mainConnectionID(), wid, &rect) == 0) {
            window_frame = .{
                .x = rect.origin.x,
                .y = rect.origin.y,
                .width = rect.size.width,
                .height = rect.size.height,
            };
        }
    }

    // On-screen but no settled SkyLight bounds yet means mid-construction.
    // Proceeding would record garbage geometry. Track before the untrack-defer
    // below so bounded re-evaluation survives this early return.
    if (g_sky != null and (window_frame.width <= 1 or window_frame.height <= 1)) {
        trackDeferredWindowCandidate(pid, wid, candidate_space);
        log.debug("addNewWindow: deferred pid={d} wid={d} unsettled bounds ({d:.0}x{d:.0})", .{
            pid, wid, window_frame.width, window_frame.height,
        });
        return false;
    }

    const source_display_id = inferDisplayIdForWindow(wid) orelse display_id;
    const source_ws = nativeWorkspaceForWindow(wid, source_display_id) orelse {
        trackDeferredWindowCandidate(pid, wid, candidate_space);
        log.debug("addNewWindow: deferred pid={d} wid={d} unsettled native Space", .{ pid, wid });
        return false;
    };

    // Its focus event may have arrived before it was managed.
    if (isActiveProcess(pid)) focus_query.request(pid, .activated);

    // Check if this new on-screen window replaces an existing same-PID window
    // that just went off-screen (i.e. a new tab was created and became active,
    // pushing the old tab to background). If so, form a tab group.
    const joined = tryFormTabGroupOnCreate(pid, wid, window_frame, &on_screen) orelse {
        trackDeferredWindowCandidate(pid, wid, candidate_space);
        return false;
    };
    defer untrackDeferredWindowCandidate(wid);
    if (joined) return false;

    dispatchStateEvent(.{ .adopt_new_window = .{
        .window_id = wid,
        .process_id = pid,
        .frame = window_frame,
        .mode = if (shouldFloatWindow(pid, window_frame, is_resizable)) .floating else .tiled,
        .native_space = source_ws,
        .rule_workspace_id = ruleWorkspaceId(pid),
        .at_ms = nativeStateNowMs(),
    } });
    const adopted = g_state.window(wid) orelse {
        log.err("addNewWindow: failed to adopt pid={d} wid={d}", .{ pid, wid });
        return false;
    };
    const ws = g_state.space(adopted.space_key).?;

    log.debug("addNewWindow: {s} pid={d} wid={d} on workspace {d} display {d} frame=({d:.0},{d:.0},{d:.0},{d:.0})", .{
        @tagName(adopted.mode), pid,
        wid,                    ws.workspace_id,
        ws.display_id,          window_frame.x,
        window_frame.y,         window_frame.width,
        window_frame.height,
    });
    return true;
}

fn addNewWindowManaged(pid: i32, wid: u32, is_resizable: bool) bool {
    // Prefer the window's actual on-screen position over the currently
    // focused display: a torn-off tab dropped on another monitor must land
    // on the workspace that owns the destination monitor, not on whichever
    // display happened to be focused when the window was created.
    const display_id = inferDisplayIdForWindow(wid) orelse focusedDisplayId();
    const ws = windowCandidateSpace(wid, display_id) orelse {
        log.debug("addNewWindow: ignored pid={d} wid={d} on unmanaged native Space", .{ pid, wid });
        return false;
    };
    return adoptReadyWindow(pid, wid, ws, is_resizable);
}

/// Queue `wid` for adoption once its app reports it ready.
fn addNewWindow(pid: i32, wid: u32) void {
    std.debug.assert(wid != 0);
    if (managedWindow(wid) != null) return;

    // Use the window's own display, not the focused one.
    const display_id = inferDisplayIdForWindow(wid) orelse focusedDisplayId();
    const ws = windowCandidateSpace(wid, display_id) orelse {
        log.debug("addNewWindow: ignored pid={d} wid={d} on unmanaged native Space", .{ pid, wid });
        return;
    };
    trackPendingRoleWindow(pid, wid, ws);
}

fn hasWindowTabGroups() bool {
    var leader_window_ids: [state_mod.max_managed_windows]u32 = undefined;
    return g_state.windowTabGroupLeaderIds(&leader_window_ids).len != 0;
}

/// Apps asked for their tab bar whose answer has not been applied. The drain
/// an answer starts checks the gate before applying it, so asking again then
/// would loop.
var g_tab_bar_pids: [app_queue.max_apps]i32 = undefined;
var g_tab_bar_pid_count: usize = 0;

/// Ask for the window list of each app whose tab group may have switched tabs;
/// `applyTabBarObservation` corrects the active tab when it arrives.
///
/// macOS emits no notification of any kind when the user switches native tabs,
/// so the recorded active tab is stale from that moment, and everything keyed
/// off it — parking, restoring, retiling, focusing — would act on a window that
/// is not on screen. The bar moves with the selection, so read it rather than
/// track it.
///
/// The cheap gate is the point: a group whose recorded active tab is still on
/// screen cannot have changed selection, so the app is only asked on an actual
/// switch. Only the active tab moves here; membership is decided elsewhere.
fn refreshTabGroupActiveTabs() void {
    var leader_window_ids: [state_mod.max_managed_windows]u32 = undefined;
    const group_leaders = g_state.windowTabGroupLeaderIds(&leader_window_ids);
    if (group_leaders.len == 0) return;

    const on_screen = OnScreenWindows.snapshot();
    if (on_screen.truncated) return;

    for (group_leaders) |leader_window_id| {
        const group = g_state.windowTabGroup(leader_window_id) orelse continue;
        if (!tabBarMayHaveMoved(&group, &on_screen)) continue;

        const pid = group.process_id;
        if (std.mem.findScalar(i32, g_tab_bar_pids[0..g_tab_bar_pid_count], pid) != null) continue;
        if (g_tab_bar_pid_count == g_tab_bar_pids.len) return;
        if (!app_windows.request(pid, .tab_bar)) continue;

        g_tab_bar_pids[g_tab_bar_pid_count] = pid;
        g_tab_bar_pid_count += 1;
    }
}

fn forgetTabBarRequest(pid: i32) void {
    const index = std.mem.findScalar(i32, g_tab_bar_pids[0..g_tab_bar_pid_count], pid) orelse return;
    g_tab_bar_pid_count -= 1;
    g_tab_bar_pids[index] = g_tab_bar_pids[g_tab_bar_pid_count];
}

fn tabBarMayHaveMoved(group: *const state_mod.WindowTabGroupSnapshot, on_screen: *const OnScreenWindows) bool {
    const leader = managedWindow(group.leader_window_id) orelse return false;
    const leader_space = managedWindowSpace(leader.wid) orelse return false;
    // A group on another physical Space is off-screen on purpose.
    if (!spaceVisible(leader_space)) return false;
    return !on_screen.contains(group.active_window_id);
}

/// Correct the active tab of `pid`'s groups from the tab bar in its window list.
fn applyTabBarObservation(pid: i32) void {
    forgetTabBarRequest(pid);
    // Intermediate Spaces show the wrong windows; the next drain asks again.
    if (nativeSwitchPending()) return;

    var listed: app_windows.Snapshot = undefined;
    if (!app_windows.latest(pid, &listed)) return;

    const on_screen = OnScreenWindows.snapshot();
    if (on_screen.truncated) return;
    var app_facts: [app_windows.max_windows]tab_detect.AppWindow = undefined;
    const app_snapshot = appWindowSnapshot(&listed, &on_screen, &app_facts);
    if (app_snapshot.truncated) {
        log.warn("tab refresh skipped: AX window snapshot truncated pid={d} limit={d}", .{ pid, app_facts.len });
        return;
    }

    var leader_window_ids: [state_mod.max_managed_windows]u32 = undefined;
    const group_leaders = g_state.windowTabGroupLeaderIds(&leader_window_ids);

    const Move = struct { leader_window_id: u32, active_window_id: u32, selected_window_id: u32 };
    var moves: [state_mod.max_managed_windows]Move = undefined;
    var move_count: usize = 0;
    for (group_leaders) |leader_window_id| {
        const group = g_state.windowTabGroup(leader_window_id) orelse continue;
        if (group.process_id != pid) continue;
        if (!tabBarMayHaveMoved(&group, &on_screen)) continue;

        const leader = managedWindow(group.leader_window_id) orelse continue;
        const selected = tab_detect.selectedTabWindow(
            app_facts[0..app_snapshot.count],
            leader.frame,
        ) orelse continue;
        if (selected == group.active_window_id) continue;

        moves[move_count] = .{
            .leader_window_id = group.leader_window_id,
            .active_window_id = group.active_window_id,
            .selected_window_id = selected,
        };
        move_count += 1;
    }

    for (moves[0..move_count]) |move| {
        const group = g_state.windowTabGroup(move.leader_window_id) orelse continue;
        const leader = managedWindow(group.leader_window_id) orelse continue;

        // The user can select a tab BobrWM has never seen: background tabs are
        // absent from AXWindows, so they are only discovered as they surface.
        if (managedWindow(move.selected_window_id) == null) {
            const leader_space = managedWindowSpace(leader.wid) orelse continue;
            const discovered: window_mod.Window = .{
                .wid = move.selected_window_id,
                .pid = group.process_id,
                .frame = leader.frame,
                .mode = leader.mode,
            };
            const observation = tabGroupObservation(
                group.leader_window_id,
                move.selected_window_id,
                move.selected_window_id,
            ) orelse continue;
            if (!adoptWindowIdentity(discovered, leader_space.key, &observation)) continue;
        }

        if (g_state.windowTabLeader(move.selected_window_id) != group.leader_window_id) continue;
        log.debug("tab group leader={d} active tab {d} → {d} (tab bar)", .{
            group.leader_window_id, move.active_window_id, move.selected_window_id,
        });
        setTabGroupActive(move.selected_window_id);
    }
}

/// Check whether a window about to be adopted is a native tab of an
/// already-managed window, and if so hand it the group's slot. True when it
/// joined a group; null when incomplete facts require another observation.
///
/// Reads the app's window list as captured with the window's readiness answer.
fn tryFormTabGroupOnCreate(
    pid: i32,
    new_wid: u32,
    new_frame: window_mod.Window.Frame,
    on_screen: *const OnScreenWindows,
) ?bool {
    const span = trace.beginWindow("tab detect", pid, new_wid);
    defer _ = span.end();

    var listed: app_windows.Snapshot = undefined;
    if (!app_windows.latest(pid, &listed)) {
        log.debug("tab detect: no window list pid={d} wid={d}", .{ pid, new_wid });
        return null;
    }
    const has_tab_group = listed.hasTabGroup() orelse return null;
    // Standalone discovery needs no further platform queries.
    if (!has_tab_group) return false;
    log.debug("tab detect: wid={d} bounds=({d:.0},{d:.0},{d:.0},{d:.0})", .{
        new_wid, new_frame.x, new_frame.y, new_frame.width, new_frame.height,
    });

    var candidates: [128]tab_detect.Candidate = undefined;
    const candidate_snapshot = tabCandidates(pid, on_screen, &candidates, false);
    if (candidate_snapshot.truncated) {
        log.warn("tab detect skipped: managed candidate snapshot truncated pid={d} limit={d}", .{ pid, candidates.len });
        return null;
    }

    // Collect before removal so the candidate snapshot stays valid.
    var stale_wids: [128]u32 = undefined;
    const stale_count = tab_detect.staleCandidates(pid, candidates[0..candidate_snapshot.count], &stale_wids);

    log.debug("tab detect: pid={d} wid={d} candidates={d} ax_windows={d} has_tab_group={} stale={d}", .{
        pid,          new_wid,       candidate_snapshot.count,
        listed.count, has_tab_group, stale_count,
    });

    const is_joined = switch (tab_detect.classifyNewWindow(pid, new_wid, new_frame, candidates[0..candidate_snapshot.count], has_tab_group)) {
        .standalone => blk: {
            log.debug("tab detect: wid={d} is standalone", .{new_wid});
            break :blk false;
        },
        .tab_of => |sibling_wid| joinTabGroup(pid, sibling_wid, new_wid, new_frame),
    };

    for (stale_wids[0..stale_count]) |stale_wid| {
        log.debug("tab detect: removing stale window wid={d}", .{stale_wid});
        removeWindow(stale_wid);
    }

    return is_joined;
}

/// Add `new_wid` to `sibling_wid`'s tab group as the active tab.
///
/// The sibling keeps the group's workspace and layout slot; the new window is
/// stored but suppressed, so nothing tiles, parks or dims it directly. Members
/// inherit the leader's mode — a member claiming to be tiled under a floating
/// leader would be inserted into the BSP tree the moment it inherited the slot.
fn joinTabGroup(pid: i32, sibling_wid: u32, new_wid: u32, new_frame: window_mod.Window.Frame) bool {
    const sibling = managedWindow(sibling_wid) orelse return false;
    const ws = managedWindowSpace(sibling.wid) orelse return false;
    std.debug.assert(managedWindow(new_wid) == null);

    const member: window_mod.Window = .{
        .wid = new_wid,
        .pid = pid,
        .frame = new_frame,
        .mode = sibling.mode,
    };
    const observation = tabGroupObservation(sibling_wid, new_wid, new_wid) orelse return false;
    if (!adoptWindowIdentity(member, ws.key, &observation)) return false;

    const leader = g_state.windowTabLeader(sibling_wid);
    const member_count = if (g_state.windowTabGroup(leader)) |group| group.member_count else 1;
    recordWorkspaceFocus(ws, leader);
    log.debug("tab group formed pid={d} leader={d} active={d} members={d}", .{
        pid,
        leader,
        new_wid,
        member_count,
    });
    return true;
}

fn removeWindow(wid: u32) void {
    const win = managedWindow(wid) orelse return;
    if (managedWindowSpace(win.wid) == null) return;
    dispatchStateEvent(.{ .remove_window = wid });
}

/// Release platform state keyed by a removed window's ID. Runs late when the
/// removal happened inside another effect handler, so skip a window that was
/// adopted again under the same ID in between: the state is its own again.
fn executeWindowRemoved(removal: WindowRemoval) void {
    if (managedWindow(removal.window_id) != null) return;
    g_animator.cancel(removal.window_id);
    evictCornerRadius(removal.window_id);
    ax_writer.forgetWindow(removal.window_id);
    ax_observer.forgetWindowIfGone(removal.process_id, removal.window_id);
}

/// Report a live process so the reducer can tell a reused PID from a known
/// process. A process that already exited is skipped; its termination
/// notification is on the way.
fn observeProcess(pid: i32) void {
    std.debug.assert(pid > 0);
    const started_at_us = (osutil.processStartTimeUs(pid) catch return) orelse return;
    dispatchStateEvent(.{ .process_observed = .{
        .process_id = pid,
        .started_at_us = started_at_us,
    } });
}

/// Bundle identifier of a process. Cached for processes in the table, whose
/// start time tells a reused PID apart; others are queried each time.
fn appBundleId(pid: i32, buf: *[osutil.BundleIdCache.max_len]u8) ?[]const u8 {
    const identity = g_state.processes.get(pid) orelse return osutil.appBundleId(pid, buf);
    if (g_bundle_ids.get(pid, identity.started_at_us, buf)) |bundle_id| return bundle_id;

    const bundle_id = osutil.appBundleId(pid, buf) orelse return null;
    g_bundle_ids.put(g_allocator, pid, identity.started_at_us, bundle_id);
    return bundle_id;
}

/// Release shell state keyed by an ended process's PID.
fn releaseProcess(pid: i32) void {
    std.debug.assert(pid > 0);
    g_bundle_ids.forget(pid);
    if (g_focus_follows_mouse.intent) |intent| {
        if (intent.process_id == pid) cancelPendingMouseFocus(false, false);
    }
    removeWorkspaceApplication(pid);
    ax_writer.forgetApp(pid);
    app_windows.forgetApp(pid);
    forgetTabBarRequest(pid);
    window_readiness.forgetApp(pid);
    app_queue.forget(pid);
    ax_observer.unobserveApp(pid);
    removeAppWindows(pid);
}

/// Release the ended process and bring the PID up as a new launch. Windows
/// the new process already had adopted are released too; the launch retry
/// rediscovers them.
fn executeProcessReplaced(pid: i32) void {
    log.info("process replaced pid={d}; the previous process ended unreported", .{pid});
    releaseProcess(pid);
    ax_observer.observeApp(pid);
    trackAppLaunchRetry(pid);
    retile();
}

fn removeAppWindows(pid: i32) void {
    untrackWindowCandidatesForPid(pid);
    clearDragPreview();
    var total_removed: usize = 0;

    // Iterate in batches because removeWindow mutates the catalog. Rescan until
    // no matching entries remain; the old single 128-entry batch silently
    // leaked every window above the cap after an app termination.
    while (true) {
        var wids: [128]u32 = undefined;
        var count: usize = 0;

        for (g_state.windows.items()) |managed_window| {
            if (managed_window.process_id != pid) continue;
            if (count == wids.len) break;
            wids[count] = managed_window.window_id;
            count += 1;
        }

        if (count == 0) break;
        for (wids[0..count]) |wid| removeWindow(wid);
        total_removed += count;
    }

    if (total_removed > 128) {
        log.warn("app termination cleanup exceeded one batch pid={d} removed={d}", .{ pid, total_removed });
    }
}

/// Report every process the manager holds state for as alive or gone, so a
/// termination lost to event overflow or a missed notification still releases
/// the app. Windows of processes the table could not hold count through their
/// owning PID. True when a process ended.
fn sweepProcesses() bool {
    // Snapshot first: each report can shrink the table and window catalog.
    var process_ids: [state_mod.max_tracked_processes + state_mod.max_managed_windows]i32 = undefined;
    var process_count: usize = 0;
    for (g_state.processes.items()) |identity| {
        process_ids[process_count] = identity.process_id;
        process_count += 1;
    }
    for (g_state.windows.items()) |managed_window| {
        if (std.mem.findScalar(i32, process_ids[0..process_count], managed_window.process_id) != null) continue;
        process_ids[process_count] = managed_window.process_id;
        process_count += 1;
    }

    var has_ended = false;
    for (process_ids[0..process_count]) |pid| {
        // A failed query proves nothing; the next sweep asks again.
        const lookup = osutil.processStartTimeUs(pid) catch continue;
        const started_at_us = lookup orelse {
            log.debug("process sweep: pid={d} is gone", .{pid});
            dispatchStateEvent(.{ .process_terminated = pid });
            has_ended = true;
            continue;
        };
        dispatchStateEvent(.{ .process_observed = .{
            .process_id = pid,
            .started_at_us = started_at_us,
        } });
    }
    return has_ended;
}

/// Remove stale or ineligible managed windows for a single app process.
///
/// This catches cases where AX/WindowServer event ordering misses a
/// destroy notification and a ghost window remains in workspace state.
fn cleanupWorkspaceWindowsForPid(pid: i32) bool {
    const sky = g_sky orelse return false;
    const conn = sky.mainConnectionID();

    var stale_wids: [128]u32 = undefined;
    var stale_count: usize = 0;
    var truncated = false;

    for (g_state.spaces.spaces[0..g_state.spaces.space_count]) |ws| {
        // macOS keeps windows on inactive Spaces off-screen. Only validate the
        // visible Space so native visibility is not mistaken for destruction.
        if (!spaceVisible(ws)) continue;

        const windows = workspaceWindows(ws);
        for (windows.items()) |wid| {
            const win = managedWindow(wid) orelse continue;
            if (win.pid != pid) continue;

            var rect: skylight.CGRect = undefined;
            trace.countSkylight();
            if (sky.getWindowBounds(conn, wid, &rect) != 0) {
                log.debug("cleanup: removing wid={d} pid={d} reason=missing-windowserver", .{ wid, pid });
            } else {
                // The app answers on its queue, and a rejected window is
                // removed then.
                window_readiness.request(pid, wid, .cleanup);
                continue;
            }

            if (stale_count < stale_wids.len) {
                stale_wids[stale_count] = wid;
                stale_count += 1;
            } else {
                truncated = true;
            }
        }
    }

    if (truncated) {
        log.warn("cleanup: stale-wid batch truncated pid={d} queued={d}", .{ pid, stale_count });
    }

    for (stale_wids[0..stale_count]) |wid| {
        removeWindow(wid);
    }

    return stale_count > 0;
}

/// Ask each app with a standalone window on a visible Space for its window
/// list. Cleanup for the app runs when it arrives.
/// Remove `pid`'s managed windows that are no longer physically on-screen, and
/// hand a slot held by a background tab back to the tab group it belongs to.
///
/// Some Electron apps (Discord) close-to-background without emitting AX
/// destroy/minimize notifications. This catches those ghost entries.
///
/// A background tab looks the same to WindowServer, so every suspect goes
/// through adoptWindowAsBackgroundTab, which keeps a window the app still lists,
/// adopts a genuine background tab into its group, and reaps the rest.
fn cleanupOffscreenWindows(cleanup: *const state_mod.OffscreenCleanup) bool {
    const pid = cleanup.process_id;
    var listed: app_windows.Snapshot = undefined;
    if (!app_windows.latest(pid, &listed)) return false;
    if (listed.is_incomplete or listed.is_truncated) return false;
    const on_screen = OnScreenWindows.snapshot();
    if (on_screen.truncated) return false;

    // A window the app stopped listing may be a native background tab, which
    // tab facts tell apart. Keep every window until the app answers with them.
    for (cleanup.windowIds()) |wid| {
        if (listed.listsWindow(wid) or listed.details == .tabs) continue;
        _ = app_windows.request(pid, .offscreen_tabs);
        return false;
    }

    // Mutations are deferred so the snapshots above stay valid.
    var mutated = false;
    for (cleanup.windowIds()) |wid| {
        const win = managedWindow(wid) orelse continue;
        // A window whose native tab bar moved on can stay on screen under its
        // old ID while its app stops listing it: give its slot to its group.
        if (!listed.listsWindow(wid)) switch (adoptWindowAsBackgroundTab(win, &listed, &on_screen)) {
            .adopt => {
                mutated = true;
                continue;
            },
            .keep => continue,
            .reap => {},
        };
        // On screen, it is not a ghost however little its app admits to it.
        if (on_screen.contains(wid)) continue;

        dispatchStateEvent(.{ .window_offscreen_observed = wid });
        if (managedWindow(wid) != null) {
            log.debug("cleanup: keeping off-screen wid={d} pid={d}", .{ wid, pid });
            continue;
        }
        log.debug("cleanup: removed wid={d} pid={d} reason=offscreen", .{ wid, pid });
        mutated = true;
    }

    return mutated;
}

/// Adopt a managed window as a member of an on-screen sibling's tab group.
/// Returns true when adoption happened.
///
/// Tab groups are inferred heuristically at window-creation / focus time;
/// when that inference is missed (event races, mid-animation bounds, events
/// dropped during workspace transitions) a background tab remains managed as
/// a standalone window holding a slot of its own. Reaping it would lose the tab,
/// and leaving it there gives one physical window two slots that fight over its
/// geometry.
///
/// A window qualifies when its app's AXWindows list has dropped it (which is
/// what a background tab looks like, and also what a destroyed ghost looks like)
/// and an on-screen managed sibling occupies the same frame — the active tab.
fn adoptWindowAsBackgroundTab(
    win: window_mod.Window,
    listed: *const app_windows.Snapshot,
    on_screen: *const OnScreenWindows,
) tab_detect.OffscreenOutcomeKind {
    if (listed.listsWindow(win.wid)) return .keep;
    const has_tab_group = listed.hasTabGroup() orelse return .keep;
    if (!has_tab_group) return .reap;
    const frame = liveWindowFrame(win.wid);

    var candidates: [128]tab_detect.Candidate = undefined;
    const candidate_snapshot = tabCandidates(win.pid, on_screen, &candidates, true);
    if (candidate_snapshot.truncated) {
        log.warn("background-tab adoption skipped: candidate snapshot truncated pid={d} limit={d}", .{ win.pid, candidates.len });
        return .keep;
    }

    const sibling_wid = switch (tab_detect.classifyOffscreenManaged(
        win.wid,
        win.pid,
        frame,
        false,
        has_tab_group,
        candidates[0..candidate_snapshot.count],
    )) {
        .keep => return .keep,
        .reap => return .reap,
        .adopt_into => |sibling_wid| sibling_wid,
    };

    if (managedWindow(sibling_wid) == null) return .reap;
    if (!attachWindowToTabGroup(sibling_wid, win.wid, sibling_wid)) return .reap;

    var updated = win;
    if (frame) |f| updated.frame = f;
    _ = updateManagedWindow(updated);

    log.debug("cleanup: adopted wid={d} as background tab, leader={d} pid={d}", .{
        win.wid, g_state.windowTabLeader(sibling_wid), win.pid,
    });
    return .adopt;
}

/// Adopt geometry from the exact window claimed by a real pointer drag while
/// mutating ownership and layout through its native-tab group leader.
/// Returns true when display ownership changed and callers should retile.
fn updateDraggedWindowGeometry(dragged_wid: u32, frame: window_mod.Window.Frame) bool {
    if (g_state.pointer_drag.active_window_id != dragged_wid) return false;
    const leader_wid = g_state.windowTabLeader(dragged_wid);
    const leader = managedWindow(leader_wid) orelse return false;
    const leader_space = managedWindowSpace(leader.wid) orelse return false;
    const next_display_id = displayIdForFrame(frame);
    if (next_display_id == leader_space.display_id) {
        adoptDraggedFrame(dragged_wid, leader_wid, frame);
        return false;
    }

    // Only reassign display while its workspace is visible. A notification
    // from a hidden window must not transfer ownership to the visible display.
    if (!spaceVisible(leader_space)) {
        adoptDraggedFrame(dragged_wid, leader_wid, frame);
        return false;
    }

    if (!reassignManagedWindowToDisplay(leader_wid, next_display_id, false)) return false;
    adoptDraggedFrame(dragged_wid, leader_wid, frame);

    if (managedWindow(leader_wid)) |updated| {
        observeWindowFocus(updated, .drag, null);
    }
    log.debug("window moved to display dragged_wid={d} leader={d} display={d}", .{
        dragged_wid,
        leader_wid,
        next_display_id,
    });
    return true;
}

/// Keep the physical tab and its layout owner in sync after accepting a real
/// pointer sample. Other members are placed from the canonical frame by the
/// next retile; writing them during the drag would fight AppKit's tab motion.
fn adoptDraggedFrame(
    dragged_wid: u32,
    leader_wid: u32,
    frame: window_mod.Window.Frame,
) void {
    if (managedWindow(dragged_wid)) |dragged| {
        var updated = dragged;
        updated.frame = frame;
        if (updated.mode == .floating and !updated.is_fullscreen) updated.float_frame = frame;
        _ = updateManagedWindow(updated);
    }
    if (leader_wid != dragged_wid) {
        if (managedWindow(leader_wid)) |leader| {
            var updated = leader;
            updated.frame = frame;
            if (updated.mode == .floating and !updated.is_fullscreen) updated.float_frame = frame;
            _ = updateManagedWindow(updated);
        }
    }
}

/// Apply ownership policy to geometry changed without an active pointer drag.
/// Layout-owned windows are repaired from their desired frame, after fitting
/// the splits to it when the app made the change; floating windows accept
/// same-display changes as their new restore frame.
fn handleExternalWindowGeometry(wid: u32, frame: window_mod.Window.Frame, app_driven: bool) void {
    var win = managedWindow(wid) orelse return;
    const space = managedWindowSpace(win.wid) orelse return;

    if (!spaceVisible(space)) {
        // Never let trailing AX events from an inactive physical Space retile
        // the visible workspace or overwrite floating restore state.
        log.debug("geometry: ignored external sample for hidden wid={d}", .{wid});
        return;
    }

    if (isLayoutOwned(wid)) {
        if (app_driven) fitLayoutToWindowFrame(wid, frame);
        log.debug("geometry: external layout drift wid={d}; scheduling retile", .{wid});
        requestRetileDisplay(space.display_id);
        return;
    }

    const next_display_id = displayIdForFrame(frame);
    if (next_display_id != space.display_id) {
        // Workspace/display ownership changes only through the pointer-drag or
        // explicit move paths, which update every correlated data structure.
        // Accepting just the frame here would strand the floating window on a
        // display where its workspace is not visible.
        log.debug("geometry: external floating cross-display drift wid={d}; scheduling restore", .{wid});
        requestRetileDisplay(space.display_id);
        return;
    }

    win.frame = frame;
    win.float_frame = frame;
    _ = updateManagedWindow(win);
}

/// Move the splits around a tiled window to the size its app gave it, when
/// `follow_app_resizes` is on. Edges the layout cannot move are left for the
/// following retile to restore.
fn fitLayoutToWindowFrame(wid: u32, frame: window_mod.Window.Frame) void {
    if (!g_config.follow_app_resizes) return;
    const leader_wid = g_state.windowTabLeader(wid);
    const leader = managedWindow(leader_wid) orelse return;
    if (leader.mode != .tiled or leader.is_fullscreen) return;
    const space = managedWindowSpace(leader_wid) orelse return;
    if (!spaceVisible(space)) return;
    const display_slot = displayIndexById(space.display_id) orelse return;
    const gaps = g_displays[display_slot].settings.gaps;

    log.debug("geometry: fitting layout to app resize wid={d} leader={d}", .{ wid, leader_wid });
    dispatchLayoutCommand(.{ .fit_window = .{
        .space_key = space.key,
        .window_id = leader_wid,
        .root_frame = contentFrame(g_displays[display_slot].visible, gaps.outer),
        .inner_gap = @floatFromInt(gaps.inner),
        .observed = frame,
    } }, space.display_id);

    // The app already put the window here. Record it so the retile only
    // writes it when the layout could not absorb the change; a redundant
    // write would leave a manager intent that swallows the app's next resize.
    if (managedWindow(wid)) |win| {
        var updated = win;
        updated.frame = frame;
        _ = updateManagedWindow(updated);
    }
}

/// Reconciles workspace/display state after monitor topology changes.
///
/// Workspaces keep their Space IDs across display changes, even when macOS
/// restores Spaces at different ordinals, so a workspace number always names
/// the same windows.
fn reconcileDisplayChange(cause: state_mod.DisplayReconcileCause) bool {
    const focused_uuid: ?[16]u8 = blk: {
        const slot = displayIndexById(focusedDisplayId()) orelse break :blk null;
        break :blk g_displays[slot].uuid;
    };

    const previous_displays = g_displays;
    const previous_display_count = g_display_count;
    refreshDisplays();

    const restored_focused_display_id = displayIdForUuid(focused_uuid) orelse primaryDisplayId();
    const native_topology = (if (stepNativeSpaceCapacity() == .ready) captureNativeTopology(.preserve_space_ids) else null) orelse {
        g_displays = previous_displays;
        g_display_count = previous_display_count;
        publishDisplayLayouts();
        dispatchStateEvent(.{ .display_reconcile_unavailable = .{
            .at_ms = nativeStateNowMs(),
            .cause = cause,
        } });
        log.debug("display reconcile deferred until native Space topology is available", .{});
        return false;
    };
    dispatchStateEvent(.{ .initialize_native_topology = .{
        .topology = &native_topology,
        .focused_display_id = restored_focused_display_id,
        .at_ms = nativeStateNowMs(),
    } });
    assertDisplayCoverage();
    refreshRolePolling();
    warmDisplayLinks();
    return true;
}

/// Apply a target frame to a window, moving without a resize whenever the
/// stored size already matches so no AXSize write (and its flash/reflow)
/// fires. `two_pass` (fullscreen) always writes the full frame and re-issues
/// it once: the stored size records intent, not what macOS actually granted,
/// and clamped fullscreen sizes must be re-asserted even when the model
/// believes they already match. Returns whether the write was queued so
/// callers can avoid recording frames that will never be applied; a write the
/// app later rejects comes back as `geometry_write_failed`.
fn applyWindowFrame(
    pid: i32,
    wid: u32,
    current: window_mod.Window.Frame,
    target: window_mod.Window.Frame,
    two_pass: bool,
    source: geometry_mod.IntentSource,
) bool {
    const physical = physicalFrame(wid, current);
    const tolerance = window_mod.Window.Frame.tolerance;
    const is_size_unknown = if (g_state.geometry.get(wid)) |entry| entry.is_size_unknown else false;
    if (!two_pass and !is_size_unknown and physical.sizeApproxEqual(target, tolerance)) {
        return setWindowPositionTracked(pid, wid, target, source);
    }
    // Already at the target origin, so the layout frame fits where the
    // window is and one AXSize write suffices. Each extra size write is a
    // round trip into the app and, in Chromium apps, a full relayout (~4ms).
    const kind: ax_writer.Write = if (two_pass)
        .{ .position = true, .size = true, .guarded = true, .repeat = true }
    else if (!is_size_unknown and @abs(physical.x - target.x) <= tolerance and @abs(physical.y - target.y) <= tolerance)
        .size_only
    else
        .frame;
    const ok = ax_writer.write(pid, wid, target, kind);
    if (ok) recordFrameIntent(wid, target, source);
    return ok;
}

/// Last WindowServer frame sampled for `wid`, or `stored` when none exists.
/// Writes must choose between move and resize from this, not the stored
/// target: external resize drift (an app growing itself for a sidebar) leaves
/// the model equal to the desired layout while WindowServer has a different
/// size, and a move-only write would then permanently leave the bad size.
fn physicalFrame(wid: u32, stored: window_mod.Window.Frame) window_mod.Window.Frame {
    const entry = g_state.geometry.get(wid) orelse return stored;
    return entry.observed orelse stored;
}

fn setWindowFrameTracked(
    pid: i32,
    wid: u32,
    target: window_mod.Window.Frame,
    source: geometry_mod.IntentSource,
) bool {
    const ok = ax_writer.write(pid, wid, target, .frame);
    if (ok) recordFrameIntent(wid, target, source);
    return ok;
}

/// Move without resizing. Takes the whole target frame because a queued
/// resize for the same window merges with this write and needs its size.
fn setWindowPositionTracked(
    pid: i32,
    wid: u32,
    target: window_mod.Window.Frame,
    source: geometry_mod.IntentSource,
) bool {
    const ok = ax_writer.write(pid, wid, target, .position_only);
    if (ok) {
        dispatchStateEvent(.{ .geometry = .{ .accept_position = .{
            .window_id = wid,
            .x = target.x,
            .y = target.y,
            .source = source,
            .at_ns = nanoTimestamp(),
        } } });
    }
    return ok;
}

fn recordFrameIntent(wid: u32, target: window_mod.Window.Frame, source: geometry_mod.IntentSource) void {
    dispatchStateEvent(.{ .geometry = .{ .accept_frame = .{
        .window_id = wid,
        .target = target,
        .source = source,
        .at_ns = nanoTimestamp(),
    } } });
}

fn recordAnimationIntent(wid: u32, target: window_mod.Window.Frame) void {
    const animation_ns = @as(i128, @intCast(g_config.animation.duration_ms)) * std.time.ns_per_ms;
    const settle_ns = animation_ns + geometry_mod.default_settle_interval_ns;
    dispatchStateEvent(.{ .geometry = .{ .accept_frame = .{
        .window_id = wid,
        .target = target,
        .source = .animation,
        .at_ns = nanoTimestamp(),
        .settle_interval_ns = settle_ns,
    } } });
}

fn clampFrameToDisplay(frame: window_mod.Window.Frame, display: shim.bw_frame) window_mod.Window.Frame {
    const max_x = display.x + display.w - frame.width;
    const max_y = display.y + display.h - frame.height;
    return .{
        .x = std.math.clamp(frame.x, display.x, @max(display.x, max_x)),
        .y = std.math.clamp(frame.y, display.y, @max(display.y, max_y)),
        .width = frame.width,
        .height = frame.height,
    };
}

fn centeredFrame(width: f64, height: f64, display: shim.bw_frame) window_mod.Window.Frame {
    return .{
        .x = display.x + (display.w - width) / 2.0,
        .y = display.y + (display.h - height) / 2.0,
        .width = width,
        .height = height,
    };
}

/// Restore floating windows of a shown workspace to their remembered position.
/// Only acts when live bounds are off-display, so it never fights a placement
/// the user set while the workspace was visible.
///
/// Fullscreen floating windows are the exception: they own the whole content
/// frame, so they are placed regardless of where they currently sit. `content`
/// is the display frame inset by the outer gaps, matching what retileDisplay
/// hands tiled fullscreen windows.
fn restoreFloatingWindows(ws: state_mod.SpaceRef, display: shim.bw_frame, content: window_mod.Window.Frame) void {
    const sky = g_sky orelse return;
    const conn = sky.mainConnectionID();

    const snapshot = workspaceWindows(ws);
    for (snapshot.items()) |leader_wid| {
        const leader = managedWindow(leader_wid) orelse continue;
        if (leader.mode != .floating) continue;

        // The leader owns the workspace slot and mode/fullscreen intent, but
        // the active tab is the window contributing pixels.
        const wid = g_state.windowTabActive(leader_wid);
        var win = managedWindow(wid) orelse continue;

        // Mirrors the tiled fullscreen path in retileDisplay: gate on the
        // accepted frame so our own AX write echoing back as a resize does not
        // re-enter here forever, but write two-pass because macOS clamps
        // fullscreen sizes mid-flight.
        if (leader.is_fullscreen) {
            if (!framesEqual(win.frame, content) or g_state.geometry.needsRepair(wid, content, nanoTimestamp())) {
                if (applyWindowFrame(win.pid, wid, win.frame, content, true, .floating_restore)) {
                    win.frame = content;
                    _ = updateManagedWindow(win);
                }
                log.debug("fullscreen floating wid={d} → x={d:.0} y={d:.0} w={d:.0} h={d:.0}", .{
                    wid, content.x, content.y, content.width, content.height,
                });
            }
            applyFrameToTabGroup(leader_wid, content);
            continue;
        }

        var rect: skylight.CGRect = undefined;
        trace.countSkylight();
        if (sky.getWindowBounds(conn, wid, &rect) != 0) continue;

        const center_x = rect.origin.x + rect.size.width / 2.0;
        const center_y = rect.origin.y + rect.size.height / 2.0;
        const on_x = center_x >= display.x and center_x <= display.x + display.w;
        const on_y = center_y >= display.y and center_y <= display.y + display.h;
        if (on_x and on_y) continue;

        const target = if (win.float_frame) |f|
            clampFrameToDisplay(f, display)
        else
            centeredFrame(rect.size.width, rect.size.height, display);

        if (!setWindowFrameTracked(win.pid, wid, target, .floating_restore)) {
            log.warn("restore floating: frame write rejected wid={d}", .{wid});
            continue;
        }
        win.frame = target;
        _ = updateManagedWindow(win);
        applyFrameToTabGroup(leader_wid, target);
        log.debug("restore floating wid={d} → x={d:.0} y={d:.0} w={d:.0} h={d:.0}", .{
            wid, target.x, target.y, target.width, target.height,
        });
    }
}

/// Push a leader's frame onto every member of its tab group. Members hold no
/// workspace or layout slot, so nothing else ever places them, and a member
/// left at a stale frame surfaces at the wrong geometry the moment the app
/// makes it the active tab. Members already at the frame — normally whichever
/// one the caller just wrote — are skipped. No-op when wid does not lead a
/// group.
fn applyFrameToTabGroup(leader_wid: u32, frame: window_mod.Window.Frame) void {
    const group = g_state.windowTabGroup(leader_wid) orelse return;
    if (group.leader_window_id != leader_wid) return;

    for (group.members()) |member_wid| {
        const member = managedWindow(member_wid) orelse continue;
        if (framesEqual(member.frame, frame) and !g_state.geometry.needsRepair(member_wid, frame, nanoTimestamp())) continue;

        if (applyWindowFrame(member.pid, member_wid, member.frame, frame, false, .tab_sync)) {
            var updated = member;
            updated.frame = frame;
            _ = updateManagedWindow(updated);
        }
    }
}

fn retileDisplay(display_id: u32) void {
    // Fullscreen belongs to macOS; never resize the hidden desktop behind it.
    if (g_state.native_topology.observedWorkspace(display_id) == null) return;
    const ws_id = activeWorkspaceIdForDisplay(display_id);
    const ws = spaceForWorkspace(display_id, ws_id) orelse return;
    const display_slot = displayIndexById(display_id) orelse return;
    const display = g_displays[display_slot].visible;
    const gaps = g_displays[display_slot].settings.gaps;

    const span = trace.begin("retile display");
    defer _ = span.endIfSlow();

    const frame = contentFrame(display, gaps.outer);

    restoreFloatingWindows(ws, display, frame);
    const following_app_resize = followingAppResize(ws.key);

    const window_count = g_state.layout.windowCount(ws.key);
    if (window_count == 0) return;

    if (g_state.layout.layoutKind(ws.key) == .niri) {
        retileNiriDisplay(display_id, ws, frame, @floatFromInt(gaps.inner), window_count);
        return;
    }

    g_layout_entries.clearRetainingCapacity();
    g_layout_entries.ensureTotalCapacity(g_allocator, window_count) catch {
        log.err("retile: layout buffer reserve failed display={d} windows={d}", .{ display_id, window_count });
        return;
    };
    g_state.layout.computeLayout(ws.key, frame, @floatFromInt(gaps.inner), &g_layout_entries);
    std.debug.assert(g_layout_entries.items.len == window_count);

    for (g_layout_entries.items) |entry| {
        const win = managedWindow(entry.wid) orelse continue;
        const window_space = managedWindowSpace(win.wid) orelse continue;

        if (!window_space.key.eql(ws.key)) {
            log.warn("retile: skipping drifted window wid={d} display {d} (tree {d}) workspace {d} (tree {d})", .{
                entry.wid, window_space.display_id, display_id, window_space.workspace_id, ws_id,
            });
            continue;
        }

        // The leaf is the tab-group leader, which owns the slot and carries the
        // mode and fullscreen intent, but the pixels belong to the group's
        // active tab — and a leader whose group made another tab active is a
        // background tab, which macOS drops from AXWindows entirely, so a write
        // addressed to it reaches nothing. Place the tab that is showing, as
        // restoreFloatingWindows does; applyFrameToTabGroup carries the frame
        // to the rest of the group afterwards.
        const visible_wid = g_state.windowTabActive(entry.wid);
        var visible = managedWindow(visible_wid) orelse continue;

        // While an app is still resizing its own window, only its neighbors
        // follow. Writing the window too would fight the app's animation;
        // the trailing sample retiles it once the app is done.
        if (g_config.follow_app_resizes and g_state.geometry.externalChangePending(visible_wid)) continue;

        // Fullscreen windows fill the outer-gap-inset frame, skipping BSP splits and inner gaps
        const target_frame = if (win.is_fullscreen) frame else entry.frame;

        if (!framesEqual(visible.frame, target_frame) or
            g_state.geometry.needsRepair(visible_wid, target_frame, nanoTimestamp()))
        {
            const current_frame = physicalFrame(visible_wid, visible.frame);
            const crosses_display = !frameOnDisplay(current_frame, display_id);
            // Fullscreen windows and cross-display moves are never animated:
            // macOS clamps oversized intermediate frames back onto the source
            // display and stalls shared-PID apps on scale-factor redraws.
            var applied = true;
            if (g_config.animation.enabled and !win.is_fullscreen and !following_app_resize and !crosses_display) {
                applied = g_animator.animate(display_id, visible.pid, visible_wid, current_frame, target_frame);
                if (applied) recordAnimationIntent(visible_wid, target_frame);
                ensureAnimationFrames(display_id);
            } else {
                // The window may have entered fullscreen or crossed displays
                // mid-animation; stop the in-flight animation so it doesn't fight.
                g_animator.cancel(visible_wid);
                applied = applyWindowFrame(visible.pid, visible_wid, visible.frame, target_frame, win.is_fullscreen, .layout);
            }

            // Record the target only when the write was accepted (animation
            // converges on the target on its own). Recording a rejected frame
            // would make the next retile's framesEqual check skip the repair.
            if (applied) {
                visible.frame = target_frame;
                _ = updateManagedWindow(visible);
            }
        }

        applyFrameToTabGroup(entry.wid, target_frame);
    }
}

fn collectOtherDisplays(display_id: u32, buf: *[workspace_mod.max_displays]window_mod.Window.Frame) []const window_mod.Window.Frame {
    var count: usize = 0;
    for (g_displays[0..g_display_count]) |display| {
        if (display.id == display_id) continue;
        buf[count] = .{
            .x = display.visible.x,
            .y = display.visible.y,
            .width = display.visible.w,
            .height = display.visible.h,
        };
        count += 1;
    }
    return buf[0..count];
}

/// Retile a Niri workspace. Pure camera scrolls are driven by an analytical
/// spring on `CADisplayLink` and applied in a single atomic `SLSTransaction`
/// per refresh, syncing AX once on settle.
fn retileNiriDisplay(
    display_id: u32,
    ws: state_mod.SpaceRef,
    frame: window_mod.Window.Frame,
    inner_gap: f64,
    window_count: usize,
) void {
    const niri_opts = g_config.niri.toLayoutOptions();
    dispatchStateEvent(.{ .layout = .{ .niri_settle_camera = .{
        .space_key = ws.key,
        .viewport_width = frame.width,
        .inner_gap = inner_gap,
        .options = niri_opts,
    } } });
    const target_camera_x = g_state.layout.niriTargetCameraX(ws.key, frame.width, inner_gap, niri_opts) orelse return;

    var other_buf: [workspace_mod.max_displays]window_mod.Window.Frame = undefined;
    const other_displays = collectOtherDisplays(display_id, &other_buf);

    g_niri_entries.clearRetainingCapacity();
    g_niri_entries.ensureTotalCapacity(g_allocator, window_count) catch {
        log.err("retile niri: buffer reserve failed display={d} windows={d}", .{ display_id, window_count });
        return;
    };

    const scrolling = g_config.animation.enabled and g_niri_scroll.scrollTo(display_id, ws.key, target_camera_x);
    if (scrolling) {
        // Apply any size changes immediately at the live camera X so columns
        // resize cleanly while the strip glides at 120Hz via SLSTransaction.
        const live_camera_x = g_niri_scroll.currentCameraX(display_id, ws.key) orelse target_camera_x;
        g_state.layout.projectNiriAtCameraX(ws.key, frame, inner_gap, niri_opts, live_camera_x, other_displays, &g_niri_entries);
        applyNiriSizesOnly(ws.key, frame);
        ensureAnimationFrames(display_id);
        return;
    }

    g_niri_scroll.snapTo(display_id, ws.key, target_camera_x);
    g_state.layout.projectNiriAtCameraX(ws.key, frame, inner_gap, niri_opts, target_camera_x, other_displays, &g_niri_entries);

    // Batch pure-translation moves in one atomic SLSTransaction for zero-tear
    // snap, then issue AX sync / size updates via applyWindowFrame.
    var sls_moves: [tiling.niri_layout.max_windows]skylight.WindowMove = undefined;
    var sls_count: usize = 0;

    for (g_niri_entries.items) |entry| {
        const win = managedWindow(entry.wid) orelse continue;
        const window_space = managedWindowSpace(win.wid) orelse continue;
        if (!window_space.key.eql(ws.key)) continue;

        const visible_wid = g_state.windowTabActive(entry.wid);
        const visible = managedWindow(visible_wid) orelse continue;
        const target_frame = if (win.is_fullscreen) frame else entry.frame;

        if (!win.is_fullscreen and
            @abs(visible.frame.width - target_frame.width) <= window_mod.Window.Frame.tolerance and
            @abs(visible.frame.height - target_frame.height) <= window_mod.Window.Frame.tolerance and
            (@abs(visible.frame.x - target_frame.x) > window_mod.Window.Frame.tolerance or
                @abs(visible.frame.y - target_frame.y) > window_mod.Window.Frame.tolerance))
        {
            if (sls_count < sls_moves.len) {
                sls_moves[sls_count] = .{ .wid = visible_wid, .x = target_frame.x, .y = target_frame.y };
                sls_count += 1;
            }
        }
    }

    if (sls_count > 0) {
        if (g_sky) |*sky| _ = sky.batchMoveWindows(sls_moves[0..sls_count]);
    }

    for (g_niri_entries.items) |entry| {
        const win = managedWindow(entry.wid) orelse continue;
        const window_space = managedWindowSpace(win.wid) orelse continue;
        if (!window_space.key.eql(ws.key)) continue;

        const visible_wid = g_state.windowTabActive(entry.wid);
        var visible = managedWindow(visible_wid) orelse continue;
        const target_frame = if (win.is_fullscreen) frame else entry.frame;

        if (!framesEqual(visible.frame, target_frame) or
            g_state.geometry.needsRepair(visible_wid, target_frame, nanoTimestamp()))
        {
            g_animator.cancel(visible_wid);
            if (applyWindowFrame(visible.pid, visible_wid, visible.frame, target_frame, win.is_fullscreen, .layout)) {
                visible.frame = target_frame;
                _ = updateManagedWindow(visible);
            }
        }
        applyFrameToTabGroup(entry.wid, target_frame);
    }
}

fn applyNiriSizesOnly(space_key: state_mod.SpaceKey, viewport: window_mod.Window.Frame) void {
    const tol = window_mod.Window.Frame.tolerance;
    for (g_niri_entries.items) |entry| {
        const win = managedWindow(entry.wid) orelse continue;
        const window_space = managedWindowSpace(win.wid) orelse continue;
        if (!window_space.key.eql(space_key)) continue;

        const visible_wid = g_state.windowTabActive(entry.wid);
        var visible = managedWindow(visible_wid) orelse continue;
        const target_frame = if (win.is_fullscreen) viewport else entry.frame;

        const size_changed = @abs(visible.frame.width - target_frame.width) > tol or
            @abs(visible.frame.height - target_frame.height) > tol;
        if (!size_changed) continue;

        g_animator.cancel(visible_wid);
        if (applyWindowFrame(visible.pid, visible_wid, visible.frame, target_frame, win.is_fullscreen, .layout)) {
            visible.frame = target_frame;
            _ = updateManagedWindow(visible);
        }
        applyFrameToTabGroup(entry.wid, target_frame);
    }
}

/// Called on every `CADisplayLink` tick while a Niri strip is scrolling.
/// Projects all columns at `tick.camera_x` with zero allocations and commits
/// every window move across all PIDs in a single atomic `SLSTransaction`.
fn applyNiriScrollTick(display_id: u32, tick: niri_scroll.TickResult) void {
    const display_slot = displayIndexById(display_id) orelse return;
    const display = g_displays[display_slot].visible;
    const gaps = g_displays[display_slot].settings.gaps;
    const frame = contentFrame(display, gaps.outer);
    const inner_gap: f64 = @floatFromInt(gaps.inner);
    const niri_opts = g_config.niri.toLayoutOptions();

    const window_count = g_state.layout.windowCount(tick.space_key);
    if (window_count == 0) return;

    var other_buf: [workspace_mod.max_displays]window_mod.Window.Frame = undefined;
    const other_displays = collectOtherDisplays(display_id, &other_buf);

    g_niri_entries.clearRetainingCapacity();
    g_niri_entries.ensureTotalCapacity(g_allocator, window_count) catch return;
    g_state.layout.projectNiriAtCameraX(
        tick.space_key,
        frame,
        inner_gap,
        niri_opts,
        tick.camera_x,
        other_displays,
        &g_niri_entries,
    );

    var moves: [tiling.niri_layout.max_windows]skylight.WindowMove = undefined;
    var dim_frames: [tiling.niri_layout.max_windows]window_mod.Window.Frame = undefined;
    var move_count: usize = 0;

    for (g_niri_entries.items) |entry| {
        const win = managedWindow(entry.wid) orelse continue;
        if (win.is_fullscreen) continue;
        const window_space = managedWindowSpace(win.wid) orelse continue;
        if (!window_space.key.eql(tick.space_key)) continue;

        const visible_wid = g_state.windowTabActive(entry.wid);
        if (managedWindow(visible_wid) == null) continue;

        // Intermediate 120Hz ticks never mutate g_state; settled frames are
        // committed once through the reducer in syncNiriAxPositions.
        if (move_count < moves.len) {
            moves[move_count] = .{ .wid = visible_wid, .x = entry.frame.x, .y = entry.frame.y };
            dim_frames[move_count] = entry.frame;
            move_count += 1;
        }
    }

    var committed = (move_count == 0);
    if (move_count > 0) {
        if (g_sky) |*sky| {
            if (sky.beginTransaction()) |tx_val| {
                var tx = tx_val;
                for (moves[0..move_count]) |m| {
                    tx.moveWindow(m.wid, m.x, m.y);
                }
                if (dim.enabled) {
                    var dim_batch = dim.Batch.beginBorrowed(tx.ref);
                    for (moves[0..move_count], dim_frames[0..move_count]) |m, f| {
                        dim_batch.follow(m.wid, f.x, f.y, f.width, f.height);
                    }
                    dim_batch.commit();
                }
                tx.commit();
                committed = true;
            }
        }
    }

    // Fallback to quiet per-app AX position writes only if SLSTransaction is unavailable.
    if (!committed) {
        for (g_niri_entries.items) |entry| {
            const win = managedWindow(entry.wid) orelse continue;
            if (win.is_fullscreen) continue;
            const visible_wid = g_state.windowTabActive(entry.wid);
            const visible = managedWindow(visible_wid) orelse continue;
            _ = ax_writer.write(visible.pid, visible_wid, entry.frame, .{ .position = true, .size = false, .quiet = true });
        }
    }

    if (tick.settled) {
        syncNiriAxPositions(tick.space_key);
    }
}

/// Sync AX positions once after a SkyLight-driven Niri scroll settles so AppKit,
/// Electron, and Chromium update their internal hit-test and popup geometry.
fn syncNiriAxPositions(space_key: state_mod.SpaceKey) void {
    for (g_niri_entries.items) |entry| {
        const win = managedWindow(entry.wid) orelse continue;
        if (win.is_fullscreen) continue;
        const window_space = managedWindowSpace(win.wid) orelse continue;
        if (!window_space.key.eql(space_key)) continue;

        const visible_wid = g_state.windowTabActive(entry.wid);
        var visible = managedWindow(visible_wid) orelse continue;
        if (ax_writer.write(visible.pid, visible_wid, entry.frame, .position_only)) {
            visible.frame = entry.frame;
            _ = updateManagedWindow(visible);
        }
        applyFrameToTabGroup(entry.wid, entry.frame);
    }
}

fn wakeNiriTrackpadScroll() void {
    bw_emit_event(@backingInt(event_mod.EventKind.niri_trackpad_scroll), 0, 0);
}

fn configureNiriMultitouch() void {
    const enabled = g_config.layout == .niri and g_config.niri.trackpad_scroll;
    multitouch.configure(enabled, .{
        .fingers = std.math.clamp(g_config.niri.trackpad_scroll_fingers, 2, 4),
        .reverse = g_config.niri.trackpad_scroll_reverse,
    });
}

/// Apply 1:1 finger-tracked trackpad deltas to the focused Niri display via
/// atomic `SLSTransaction` and snap with velocity-preserving spring on release.
fn handleNiriTrackpadScroll() void {
    const update = multitouch.drain();
    if (update.phase == .none) return;

    const ws = activeWorkspace();
    if (g_state.layout.layoutKind(ws.key) != .niri) return;
    if (g_state.layout.windowCount(ws.key) == 0) return;

    const display_slot = displayIndexById(ws.display_id) orelse return;
    const display = g_displays[display_slot].visible;
    const gaps = g_displays[display_slot].settings.gaps;
    const frame = contentFrame(display, gaps.outer);
    const inner_gap: f64 = @floatFromInt(gaps.inner);
    const niri_opts = g_config.niri.toLayoutOptions();
    const sensitivity = std.math.clamp(g_config.niri.trackpad_scroll_sensitivity, 0.1, 5.0);
    const scale = frame.width * sensitivity;

    const fallback_x = g_state.layout.niriTargetCameraX(ws.key, frame.width, inner_gap, niri_opts) orelse 0.0;
    const delta_px = update.delta_x * scale;
    const vel_px_s = update.velocity_x * scale;

    switch (update.phase) {
        .none => return,
        .began, .changed => {
            const live_x = g_niri_scroll.applyGestureDelta(ws.display_id, ws.key, fallback_x, delta_px, vel_px_s);
            applyNiriScrollTick(ws.display_id, .{
                .space_key = ws.key,
                .camera_x = live_x,
                .settled = false,
            });
        },
        .ended => {
            const current_x = g_niri_scroll.currentCameraX(ws.display_id, ws.key) orelse fallback_x;
            const projected_x = niri_scroll.ScrollAnimator.projectedLandingX(current_x, vel_px_s);
            if (g_state.layout.niri.closestColumnWindowForCameraX(ws.key, frame.width, inner_gap, niri_opts, projected_x)) |target_wid| {
                dispatchStateEvent(.{ .niri_snap_focus = .{
                    .space_key = ws.key,
                    .window_id = target_wid,
                    .viewport_width = frame.width,
                    .inner_gap = inner_gap,
                    .options = niri_opts,
                } });
            } else {
                dispatchStateEvent(.{ .layout = .{ .niri_settle_camera = .{
                    .space_key = ws.key,
                    .viewport_width = frame.width,
                    .inner_gap = inner_gap,
                    .options = niri_opts,
                } } });
            }
            const target_x = g_state.layout.niriTargetCameraX(ws.key, frame.width, inner_gap, niri_opts) orelse current_x;
            if (g_config.animation.enabled and g_niri_scroll.endGestureTo(ws.display_id, ws.key, target_x, vel_px_s)) {
                ensureAnimationFrames(ws.display_id);
            } else {
                g_niri_scroll.snapTo(ws.display_id, ws.key, target_x);
                applyNiriScrollTick(ws.display_id, .{
                    .space_key = ws.key,
                    .camera_x = target_x,
                    .settled = true,
                });
            }
        },
    }
}

/// Whether an app is still resizing one of the layout's windows itself.
/// Neighbors then track each step directly: an animation restarted on every
/// app frame eases from scratch each time and trails visibly behind.
fn followingAppResize(space_key: state_mod.SpaceKey) bool {
    if (!g_config.follow_app_resizes) return false;
    for (g_state.windows.items()) |managed_window| {
        if (!managed_window.space_key.eql(space_key)) continue;
        if (managed_window.mode != .tiled) continue;
        if (g_state.geometry.externalChangePending(managed_window.window_id)) return true;
    }
    return false;
}

fn retileAllDisplays() void {
    for (g_displays[0..g_display_count]) |display| {
        retileDisplay(display.id);
    }
}

fn resetDimming() void {
    dim.resetAll();
}

// Tab group reconciliation

/// Called on kAXFocusedWindowChangedNotification — detects tab switches and
/// forms/updates tab groups so only the active tab occupies a layout slot.
fn reconcileFocusedWindow(pid: i32, focused_wid: u32) void {
    std.debug.assert(pid > 0);
    std.debug.assert(focused_wid != 0);

    const span = trace.beginWindow("reconcile", pid, focused_wid);
    defer _ = span.endIfSlow();

    if (nativeSwitchPending() and managedWindow(focused_wid) == null) {
        log.debug("reconcile: deferred unknown wid={d} during native switch", .{focused_wid});
        return;
    }

    const is_managed = managedWindow(focused_wid) != null;
    const suppressed = g_state.isWindowTabSuppressed(focused_wid);
    const in_group = g_state.windowTabGroup(focused_wid) != null;
    log.debug("reconcile: pid={d} wid={d} managed={} suppressed={} in_group={}", .{
        pid, focused_wid, is_managed, suppressed, in_group,
    });

    if (syncFocusStateForWindowId(focused_wid, .ax)) {
        const leader = g_state.windowTabLeader(focused_wid);
        if (suppressed) {
            log.debug("reconcile case 2: tab switch, active={d} leader={d}", .{ focused_wid, leader });
        } else {
            log.debug("reconcile case 1: known window, leader={d}", .{leader});
        }
        return;
    }

    // Case 3: focused wid is unknown — a new tab becoming active, or a new
    // window. Same decision as the creation path, so it runs the same code.
    log.debug("reconcile case 3: unknown wid={d}", .{focused_wid});

    addNewWindow(pid, focused_wid);
}

/// Called on window_moved / window_resized — detects tab drag-out.
/// When a suppressed tab's bounds diverge from its group's canonical frame,
/// promote it to a standalone tiled window.
fn checkTabDragOut(_: i32, wid: u32) bool {
    const group = g_state.windowTabGroup(wid) orelse return false;
    if (group.active_window_id == wid) return false;
    const leader = managedWindow(group.leader_window_id) orelse return false;

    const frame = liveWindowFrame(wid) orelse return false;
    switch (tab_detect.classifyMember(frame, leader.frame, isVisibleOnScreen(wid))) {
        .keep => return false,
        .promote_to_standalone => {},
    }

    log.debug("tab drag-out detected: wid={d} promoted to standalone", .{wid});
    if (!detachWindowTab(wid)) return false;

    if (managedWindow(wid)) |win| {
        var updated = win;
        updated.frame = frame;
        if (!updateManagedWindow(updated)) return false;
    }

    const win = managedWindow(wid) orelse return false;
    const ws = managedWindowSpace(win.wid) orelse return false;
    recordWorkspaceFocus(ws, wid);

    return true;
}

// Workspace resolution (config-based app → workspace mapping)

fn ruleWorkspaceId(pid: i32) ?u8 {
    if (!g_config.hasAppWorkspaceRules()) return null;
    var id_buf: [256]u8 = undefined;
    const bundle_id = appBundleId(pid, &id_buf) orelse return null;
    return g_config.workspaceForApp(bundle_id);
}

// Bookkeeping for a window awaiting adoption; the reducer decides where it is
// adopted.
fn windowCandidateSpace(wid: u32, display_id: u32) ?state_mod.SpaceRef {
    const native_space_id = g_sky.?.nativeSpaceIdForWindow(wid, display_id);
    if (native_space_id) |space_id| {
        if (g_state.space(.{ .id = space_id }) == null) return null;
    }

    // A fullscreen window has no ordinary membership. Do not let the
    // active-workspace fallback adopt it into the hidden desktop.
    if (native_space_id == null and g_state.native_topology.observedWorkspace(display_id) == null) return null;
    if (native_space_id) |space_id| {
        if (g_state.space(.{ .id = space_id })) |ws| return ws;
    }
    const ws_id = activeWorkspaceIdForDisplay(display_id);
    return spaceForWorkspace(display_id, ws_id) orelse unreachable;
}

fn nativeWorkspaceForWindow(wid: u32, display_id: u32) ?state_mod.SpaceRef {
    const space_id = g_sky.?.nativeSpaceIdForWindow(wid, display_id) orelse return null;
    return g_state.space(.{ .id = space_id });
}

// Workspace switching

fn switchWorkspace(target_id: u8) void {
    const target_ws = spaceForCommand(focusedDisplayId(), target_id) orelse return;
    dispatchStateEvent(.{ .request_workspace_switch = .{
        .target = target_ws,
        .at_ms = nativeStateNowMs(),
    } });
}

/// Focus the remembered (or first available) window on a workspace.
fn focusWorkspaceWindow(ws: state_mod.SpaceRef) void {
    if (g_state.native_topology.observedWorkspace(ws.display_id) == null) return;
    var focus_wid = focusedWorkspaceWindow(ws);
    if (focus_wid) |fwid| {
        if (managedWindow(fwid) == null) focus_wid = null;
    }
    if (focus_wid == null) {
        const snapshot = workspaceWindows(ws);
        for (snapshot.items()) |wid| {
            if (managedWindow(wid) == null) continue;
            focus_wid = wid;
            break;
        }
    }
    if (focus_wid) |fwid| {
        const actual_wid = g_state.windowTabActive(fwid);
        if (managedWindow(actual_wid)) |win| {
            if (g_state.windowTabGroup(fwid)) |group| {
                log.debug("workspace focus target workspace={d} focused_wid={d} actual_wid={d} group_leader={d} group_active={d} members={d}", .{
                    ws.workspace_id,
                    fwid,
                    actual_wid,
                    group.leader_window_id,
                    group.active_window_id,
                    group.member_count,
                });
            } else {
                log.debug("workspace focus target workspace={d} focused_wid={d} actual_wid={d} group=none", .{
                    ws.workspace_id,
                    fwid,
                    actual_wid,
                });
            }
            focusWindow(win.pid, actual_wid);
            recordWorkspaceFocus(ws, fwid);
            observeWindowFocus(win, .keyboard, null);
        }
    }

    if (focus_wid == null) {
        log.debug("workspace focus target workspace={d} focused_wid=0 actual_wid=0 reason=empty", .{ws.workspace_id});
        if (g_state.workspace_transition) |transition| {
            if (transition.target.key.eql(ws.key)) {
                markWorkspaceTransitionComplete(.empty_workspace);
            }
        }
    }
}

fn moveWindowToWorkspace(target_id: u8) void {
    const ctx = actionContext() orelse {
        log.debug("move workspace skipped: no visible AX-focused managed window", .{});
        return;
    };
    const wid = ctx.focused_wid;
    const win = ctx.focused_win;
    const ws = ctx.workspace;
    if (target_id == ws.workspace_id and ws.display_id == focusedDisplayId()) return;

    log.debug("move workspace target wid={d} pid={d} source={d} target={d}", .{ wid, win.pid, ws.workspace_id, target_id });

    const target_ws = spaceForCommand(ws.display_id, target_id) orelse return;
    dispatchStateEvent(.{ .request_window_move = .{
        .window_id = wid,
        .target = target_ws,
        .should_move_native = true,
    } });
}

/// Update every ownership structure for a cross-display move. The caller owns
/// focus policy and the final retile so pointer drags can first adopt the
/// physical tab's latest frame.
fn reassignManagedWindowToDisplay(wid: u32, target_display_id: u32, should_follow_focus: bool) bool {
    std.debug.assert(wid != 0);
    std.debug.assert(target_display_id != 0);

    const win = managedWindow(wid) orelse return false;
    const source_ws = managedWindowSpace(win.wid) orelse return false;
    if (source_ws.display_id == target_display_id) return false;

    const target_workspace_id = activeWorkspaceIdForDisplay(target_display_id);
    std.debug.assert(target_workspace_id > 0 and target_workspace_id <= workspaceCount());

    const target_ws = spaceForWorkspace(target_display_id, target_workspace_id) orelse return false;
    dispatchStateEvent(.{ .request_window_move = .{
        .window_id = wid,
        .target = target_ws,
        .should_move_native = false,
        .should_follow_focus = should_follow_focus,
    } });
    return managedWindowSpace(wid).?.key.eql(target_ws.key);
}

/// Move a managed window to a target display and map it onto the target
/// display's active workspace so it stays visible after the move.
fn moveManagedWindowToDisplay(wid: u32, target_display_id: u32) bool {
    return reassignManagedWindowToDisplay(wid, target_display_id, true);
}

/// Moves the currently focused managed window to another display slot.
fn moveWindowToDisplay(target_display_slot: u8) void {
    if (target_display_slot == 0) return;
    const slot: usize = @intCast(target_display_slot - 1);
    if (slot >= g_display_count) return;

    const target_display_id = g_displays[slot].id;
    const ctx = actionContext() orelse return;
    _ = moveManagedWindowToDisplay(ctx.focused_wid, target_display_id);
}

/// The reducer resolves the source and target when the move starts, which
/// can be after earlier queued moves have shifted focus.
fn requestWorkspaceMove(target: state_mod.DisplayChoice) void {
    if (!g_sky.?.supportsNativeSpaceMoves()) {
        log.warn("move workspace to display needs native Space moves, unavailable on this macOS", .{});
        return;
    }
    var order: state_mod.DisplayOrder = .{};
    for (g_displays[0..g_display_count]) |display| {
        order.display_ids[order.display_count] = display.id;
        order.display_count += 1;
    }
    dispatchStateEvent(.{ .request_native_workspace_move = .{
        .command = .{ .target = target, .display_order = order },
        .at_ms = nativeStateNowMs(),
    } });
}

fn moveWorkspaceToDisplay(target_display_slot: usize) void {
    if (target_display_slot > std.math.maxInt(u8)) return;
    requestWorkspaceMove(.{ .slot = @intCast(target_display_slot) });
}

fn moveWorkspaceToDisplayNext() void {
    requestWorkspaceMove(.next);
}

fn moveWorkspaceToDisplayPrev() void {
    requestWorkspaceMove(.previous);
}

fn swapDirection(direction: state_mod.FocusDirection) void {
    const ctx = actionContext() orelse return;
    dispatchStateEvent(.{ .swap_direction = .{
        .window_id = ctx.focused_wid,
        .direction = direction,
    } });
}

fn focusDirection(direction: state_mod.FocusDirection) void {
    const ctx = actionContext() orelse return;
    dispatchStateEvent(.{ .focus_direction = .{
        .window_id = ctx.focused_wid,
        .direction = direction,
    } });
}

fn focusDirectionFromIpc(direction: ipc.IpcCommand.FocusDir) state_mod.FocusDirection {
    return switch (direction) {
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
    };
}

// IPC command dispatch

fn ipcDispatch(cmd: []const u8, client_fd: posix.socket_t) void {
    const started_ns = nanoTimestamp();
    defer {
        const elapsed_ms = @divTrunc(nanoTimestamp() - started_ns, std.time.ns_per_ms);
        log.debug("[trace] ipc dispatch cmd={s} elapsed_ms={}", .{ cmd, elapsed_ms });
    }

    const command = ipc.IpcCommand.parse(cmd) orelse {
        ipc.writeResponse(client_fd, "err: unknown or invalid command\n");
        return;
    };

    switch (command) {
        .retile => {
            retile();
            ipc.writeResponse(client_fd, "ok\n");
        },
        .reload_config => {
            if (!reloadConfig()) {
                ipc.writeResponse(client_fd, "err: config reload failed; current config kept\n");
            }
        },
        .toggle_split => {
            dispatchStateEvent(.toggle_split_mode);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .focus => |dir| {
            focusDirection(focusDirectionFromIpc(dir));
            ipc.writeResponse(client_fd, "ok\n");
        },
        .focus_workspace => |target| {
            switch (target) {
                .prev => {
                    if (!switchAdjacentWorkspaceHandled(.previous)) {
                        ipc.writeResponse(client_fd, "pass\n");
                        return;
                    }
                },
                .next => {
                    if (!switchAdjacentWorkspaceHandled(.next)) {
                        ipc.writeResponse(client_fd, "pass\n");
                        return;
                    }
                },
                .index => |n| switchWorkspace(n),
            }
            ipc.writeResponse(client_fd, "ok\n");
        },
        .move_to_workspace => |n| {
            moveWindowToWorkspace(n);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .move_to_display => |n| {
            moveWindowToDisplay(n);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .move_workspace_to_display => |target| switch (target) {
            .next => {
                moveWorkspaceToDisplayNext();
                ipc.writeResponse(client_fd, "ok\n");
            },
            .prev => {
                moveWorkspaceToDisplayPrev();
                ipc.writeResponse(client_fd, "ok\n");
            },
            .index => |n| {
                if (n == 0) {
                    ipc.writeResponse(client_fd, "err: display number starts at 1\n");
                    return;
                }
                moveWorkspaceToDisplay(@as(usize, n) - 1);
                ipc.writeResponse(client_fd, "ok\n");
            },
        },
        .bsp_ratio_rel => |delta| {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .bsp) {
                ipc.writeResponse(client_fd, "err: not in bsp mode\n");
                return;
            }
            if (!g_state.layout.hasParentSplit(ctx.workspace.key, ctx.focused_wid)) {
                ipc.writeResponse(client_fd, "err: no parent split\n");
                return;
            }
            dispatchLayoutCommand(.{ .adjust_parent_ratio = .{
                .space_key = ctx.workspace.key,
                .window_id = ctx.focused_wid,
                .delta = delta,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .bsp_ratio_abs => |ratio| {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .bsp) {
                ipc.writeResponse(client_fd, "err: not in bsp mode\n");
                return;
            }
            if (!g_state.layout.hasParentSplit(ctx.workspace.key, ctx.focused_wid)) {
                ipc.writeResponse(client_fd, "err: no parent split\n");
                return;
            }
            dispatchLayoutCommand(.{ .set_parent_ratio = .{
                .space_key = ctx.workspace.key,
                .window_id = ctx.focused_wid,
                .ratio = ratio,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .bsp_insert_point => |point| {
            dispatchStateEvent(.{ .set_insert_point = point });
            ipc.writeResponse(client_fd, "ok\n");
        },
        .bsp_mirror => |axis| {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .bsp) {
                ipc.writeResponse(client_fd, "err: not in bsp mode\n");
                return;
            }
            dispatchLayoutCommand(.{ .mirror = .{
                .space_key = ctx.workspace.key,
                .axis = axis,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .bsp_equalize => {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .bsp) {
                ipc.writeResponse(client_fd, "err: not in bsp mode\n");
                return;
            }
            dispatchLayoutCommand(.{ .equalize = .{
                .space_key = ctx.workspace.key,
                .ratio = g_config.bsp_split_ratio,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .bsp_balance => {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .bsp) {
                ipc.writeResponse(client_fd, "err: not in bsp mode\n");
                return;
            }
            dispatchLayoutCommand(.{ .balance = ctx.workspace.key }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .bsp_rotate => |degrees| {
            if (!(degrees == 90 or degrees == 180 or degrees == 270)) {
                ipc.writeResponse(client_fd, "err: expected 90|180|270\n");
                return;
            }
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .bsp) {
                ipc.writeResponse(client_fd, "err: not in bsp mode\n");
                return;
            }
            dispatchLayoutCommand(.{ .rotate = .{
                .space_key = ctx.workspace.key,
                .degrees = degrees,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .niri_consume_window => |side| {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .niri) {
                ipc.writeResponse(client_fd, "err: not in niri mode\n");
                return;
            }
            dispatchLayoutCommand(.{ .niri_consume = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .side = side,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .niri_expel_window => |side| {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .niri) {
                ipc.writeResponse(client_fd, "err: not in niri mode\n");
                return;
            }
            dispatchLayoutCommand(.{ .niri_expel = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .side = side,
                .default_width = g_config.niri.default_column_width,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .niri_consume_or_expel_window => |side| {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .niri) {
                ipc.writeResponse(client_fd, "err: not in niri mode\n");
                return;
            }
            dispatchLayoutCommand(.{ .niri_consume_or_expel = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .side = side,
                .default_width = g_config.niri.default_column_width,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .niri_cycle_width => |forward| {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .niri) {
                ipc.writeResponse(client_fd, "err: not in niri mode\n");
                return;
            }
            const niri_opts = g_config.niri.toLayoutOptions();
            dispatchLayoutCommand(.{ .niri_cycle_width = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .presets = niri_opts.width_presets,
                .preset_count = niri_opts.width_preset_count,
                .forward = forward,
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .niri_toggle_maximize_column => {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .niri) {
                ipc.writeResponse(client_fd, "err: not in niri mode\n");
                return;
            }
            dispatchLayoutCommand(.{ .niri_toggle_maximize_column = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .niri_expand_column => {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .niri) {
                ipc.writeResponse(client_fd, "err: not in niri mode\n");
                return;
            }
            const vp = displayContentFrame(ctx.workspace.display_id) orelse {
                ipc.writeResponse(client_fd, "err: display unavailable\n");
                return;
            };
            dispatchLayoutCommand(.{ .niri_expand_column = .{
                .space_key = ctx.workspace.key,
                .window_id = g_state.windowTabLeader(ctx.focused_wid),
                .viewport_width = vp.width,
                .inner_gap = displayInnerGap(ctx.workspace.display_id),
                .options = g_config.niri.toLayoutOptions(),
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .niri_center_column => {
            const ctx = focusedLayoutContext() orelse {
                ipc.writeResponse(client_fd, "err: no focused managed window\n");
                return;
            };
            if (ctx.layout_kind != .niri) {
                ipc.writeResponse(client_fd, "err: not in niri mode\n");
                return;
            }
            const vp = displayContentFrame(ctx.workspace.display_id) orelse {
                ipc.writeResponse(client_fd, "err: display unavailable\n");
                return;
            };
            dispatchLayoutCommand(.{ .niri_center_column = .{
                .space_key = ctx.workspace.key,
                .viewport_width = vp.width,
                .inner_gap = displayInnerGap(ctx.workspace.display_id),
                .options = g_config.niri.toLayoutOptions(),
            } }, ctx.workspace.display_id);
            ipc.writeResponse(client_fd, "ok\n");
        },
        .query_windows => |format| ipcQueryWindows(client_fd, format),
        .query_workspaces => |format| ipcQueryWorkspaces(client_fd, format),
        .query_displays => |format| ipcQueryDisplays(client_fd, format),
        .query_apps => |format| ipcQueryApps(client_fd, format),
    }
}

fn ipcQueryWindows(fd: posix.socket_t, format: ipc.IpcCommand.QueryFormat) void {
    const started_ns = nanoTimestamp();
    const ws = activeWorkspace();
    var out: std.Io.Writer.Allocating = .init(g_allocator);
    defer out.deinit();
    const w = &out.writer;
    var written: usize = 0;
    const snapshot = workspaceWindows(ws);

    switch (format) {
        .text => for (snapshot.items()) |wid| {
            if (managedWindow(wid)) |win| {
                var id_buf: [256]u8 = undefined;
                const id_len = if (appBundleId(win.pid, &id_buf)) |id| id.len else 0;
                const bundle_id: []const u8 = if (id_len > 0) id_buf[0..id_len] else "(unknown)";

                w.print("{d} {d} {s} {d} {d} {d:.0} {d:.0} {d:.0} {d:.0}\n", .{
                    win.wid,     win.pid,     bundle_id,       ws.workspace_id,  ws.display_id,
                    win.frame.x, win.frame.y, win.frame.width, win.frame.height,
                }) catch break;
                written += 1;
            }
        },
        .json => {
            var json: std.json.Stringify = .{ .writer = w };
            json.beginArray() catch {};
            for (snapshot.items()) |wid| {
                if (managedWindow(wid)) |win| {
                    var id_buf: [256]u8 = undefined;
                    const id_len = if (appBundleId(win.pid, &id_buf)) |id| id.len else 0;
                    const bundle_id: []const u8 = if (id_len > 0) id_buf[0..id_len] else "(unknown)";

                    writeWindowJson(&json, win, ws, bundle_id) catch break;
                    written += 1;
                }
            }
            json.endArray() catch {};
            w.writeByte('\n') catch {};
        },
    }

    const payload = out.written();
    ipc.writeResponse(fd, payload);
    const elapsed_ms = @divTrunc(nanoTimestamp() - started_ns, std.time.ns_per_ms);
    log.debug("[trace] query windows rows={} bytes={} elapsed_ms={}", .{ written, payload.len, elapsed_ms });
}

fn ipcQueryApps(fd: posix.socket_t, format: ipc.IpcCommand.QueryFormat) void {
    const started_ns = nanoTimestamp();
    var out: std.Io.Writer.Allocating = .init(g_allocator);
    defer out.deinit();
    const w = &out.writer;

    var seen_pids: [256]i32 = undefined;
    var seen_count: usize = 0;
    var written: usize = 0;

    var json: std.json.Stringify = .{ .writer = w };
    if (format == .json) json.beginArray() catch {};

    for (g_state.spaces.spaces[0..g_state.spaces.space_count]) |ws| {
        const snapshot = workspaceWindows(ws);
        for (snapshot.items()) |wid| {
            if (managedWindow(wid)) |win| {
                // Deduplicate by PID
                if (std.mem.findScalar(i32, seen_pids[0..seen_count], win.pid) != null) continue;
                if (seen_count >= seen_pids.len) break;
                seen_pids[seen_count] = win.pid;
                seen_count += 1;

                var id_buf: [256]u8 = undefined;
                const id_len = if (appBundleId(win.pid, &id_buf)) |id| id.len else 0;
                const bundle_id: []const u8 = if (id_len > 0) id_buf[0..id_len] else "(unknown)";

                switch (format) {
                    .text => w.print("{s}\t{d}\n", .{ bundle_id, win.pid }) catch break,
                    .json => {
                        json.beginObject() catch break;
                        json.objectField("bundle_id") catch break;
                        json.write(bundle_id) catch break;
                        json.objectField("process_id") catch break;
                        json.write(win.pid) catch break;
                        json.endObject() catch break;
                    },
                }
                written += 1;
            }
        }
    }

    if (format == .json) {
        json.endArray() catch {};
        w.writeByte('\n') catch {};
    }

    const payload = out.written();
    ipc.writeResponse(fd, payload);
    const elapsed_ms = @divTrunc(nanoTimestamp() - started_ns, std.time.ns_per_ms);
    log.debug("[trace] query apps rows={} unique_pids={} bytes={} elapsed_ms={}", .{ written, seen_count, payload.len, elapsed_ms });
}

fn ipcQueryWorkspaces(fd: posix.socket_t, format: ipc.IpcCommand.QueryFormat) void {
    const started_ns = nanoTimestamp();
    var out: std.Io.Writer.Allocating = .init(g_allocator);
    defer out.deinit();
    const w = &out.writer;

    switch (format) {
        .text => writeWorkspaceText(w),
        .json => writeWorkspaceJson(w),
    }

    const payload = out.written();
    ipc.writeResponse(fd, payload);
    const elapsed_ms = @divTrunc(nanoTimestamp() - started_ns, std.time.ns_per_ms);
    log.debug("[trace] query workspaces rows={} bytes={} elapsed_ms={}", .{ workspaceCount(), payload.len, elapsed_ms });
}

fn writeWorkspaceText(writer: *std.Io.Writer) void {
    var workspace_id: u8 = 1;
    while (workspace_id <= workspaceCount()) : (workspace_id += 1) {
        const space = g_state.logicalWorkspace(workspace_id) orelse unreachable;
        var window_ids: [state_mod.max_managed_windows]u32 = undefined;
        const windows = g_state.workspaceWindowIds(space.key, &window_ids);
        writer.print("{d} {s} {d} {d}\n", .{
            workspace_id,
            if (spaceVisible(space)) "visible" else "hidden",
            g_state.focusedWorkspaceWindow(workspace_id) orelse 0,
            windows.len,
        }) catch return;
    }
}

fn writeWorkspaceJson(writer: *std.Io.Writer) void {
    var json: std.json.Stringify = .{ .writer = writer };
    json.beginArray() catch return;

    var workspace_id: u8 = 1;
    while (workspace_id <= workspaceCount()) : (workspace_id += 1) {
        const space = g_state.logicalWorkspace(workspace_id) orelse unreachable;
        writeWorkspaceJsonEntry(&json, space) catch break;
    }
    json.endArray() catch {};
    writer.writeByte('\n') catch {};
}

fn writeWorkspaceJsonEntry(json: *std.json.Stringify, space: state_mod.SpaceRef) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("workspace_id");
    try json.write(space.workspace_id);
    try json.objectField("visible");
    try json.write(spaceVisible(space));
    try json.objectField("focused_window");
    try json.write(g_state.focusedWorkspaceWindow(space.workspace_id));
    try json.objectField("windows");
    try json.beginArray();

    var window_ids: [state_mod.max_managed_windows]u32 = undefined;
    for (g_state.workspaceWindowIds(space.key, &window_ids)) |wid| {
        const win = managedWindow(wid) orelse continue;
        var id_buf: [256]u8 = undefined;
        const id_len = if (appBundleId(win.pid, &id_buf)) |id| id.len else 0;
        const bundle_id: []const u8 = if (id_len > 0) id_buf[0..id_len] else "(unknown)";
        try writeWindowJson(json, win, space, bundle_id);
    }
    try json.endArray();
    try json.endObject();
}

fn ipcQueryDisplays(fd: posix.socket_t, format: ipc.IpcCommand.QueryFormat) void {
    var out: std.Io.Writer.Allocating = .init(g_allocator);
    defer out.deinit();
    const w = &out.writer;

    switch (format) {
        .text => for (g_displays[0..g_display_count], 0..) |display, slot| {
            const workspace_id = activeWorkspaceIdForDisplay(g_displays[slot].id);
            w.print("{d} {d} {d:.0} {d:.0} {d:.0} {d:.0} {d}\n", .{
                slot + 1,
                display.id,
                display.visible.x,
                display.visible.y,
                display.visible.w,
                display.visible.h,
                workspace_id,
            }) catch break;
        },
        .json => {
            var json: std.json.Stringify = .{ .writer = w };
            json.beginArray() catch {};
            for (g_displays[0..g_display_count], 0..) |display, slot| {
                const workspace_id = activeWorkspaceIdForDisplay(g_displays[slot].id);
                json.beginObject() catch break;
                json.objectField("display_num") catch break;
                json.write(slot + 1) catch break;
                json.objectField("display_id") catch break;
                json.write(display.id) catch break;
                json.objectField("workspace_id") catch break;
                json.write(workspace_id) catch break;
                json.objectField("visible_frame") catch break;
                json.beginObject() catch break;
                json.objectField("x") catch break;
                json.print("{d:.0}", .{display.visible.x}) catch break;
                json.objectField("y") catch break;
                json.print("{d:.0}", .{display.visible.y}) catch break;
                json.objectField("width") catch break;
                json.print("{d:.0}", .{display.visible.w}) catch break;
                json.objectField("height") catch break;
                json.print("{d:.0}", .{display.visible.h}) catch break;
                json.endObject() catch break;
                json.endObject() catch break;
            }
            json.endArray() catch {};
            w.writeByte('\n') catch {};
        },
    }

    ipc.writeResponse(fd, out.written());
}

fn writeWindowJson(
    json: *std.json.Stringify,
    win: window_mod.Window,
    space: state_mod.SpaceRef,
    bundle_id: []const u8,
) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("window_id");
    try json.write(win.wid);
    try json.objectField("process_id");
    try json.write(win.pid);
    try json.objectField("bundle_id");
    try json.write(bundle_id);
    try json.objectField("workspace_id");
    try json.write(space.workspace_id);
    try json.objectField("display_id");
    try json.write(space.display_id);
    try json.objectField("frame");
    try json.beginObject();
    try json.objectField("x");
    try json.print("{d:.0}", .{win.frame.x});
    try json.objectField("y");
    try json.print("{d:.0}", .{win.frame.y});
    try json.objectField("width");
    try json.print("{d:.0}", .{win.frame.width});
    try json.objectField("height");
    try json.print("{d:.0}", .{win.frame.height});
    try json.endObject();
    try json.endObject();
}

test {
    _ = ax_mod;
    _ = app_windows;
}
