//! AX geometry writes and window focus run on a serial queue per app.
//!
//! An AX write blocks until the target app answers, so to prevent it from
//! stalling our own main thread, we queue up the writes and run them on a
//! dedicated queue for that app. The main thread only owns the queue tables
//! and the layout state.

const std = @import("std");
const c = @import("c");
const app_queue = @import("app_queue.zig");
const ax = @import("ax.zig");
const osutil = @import("osutil.zig");
const window_mod = @import("window.zig");

const log = std.log.scoped(.ax_writer);

const Frame = window_mod.Window.Frame;

extern fn _AXUIElementGetWindow(element: c.AXUIElementRef, wid: *u32) c.AXError;

/// Which parts of the frame a write applies. Queued writes for a window merge
/// by union, so a later position-only write cannot drop an earlier resize.
pub const Write = packed struct(u8) {
    position: bool = false,
    size: bool = false,
    /// Size-position-size: survives macOS clamping a size at an origin where
    /// it does not fit. Without it a combined write is one size then one
    /// position, enough for animation steps that the next tick overwrites.
    guarded: bool = false,
    /// Issue the guarded write twice: macOS can clamp fullscreen sizes on the
    /// first pass, so they must be re-asserted.
    repeat: bool = false,
    /// Do not report rejection. Animation steps are superseded on the next
    /// tick; only their final placement decides whether the intent holds.
    quiet: bool = false,
    _padding: u3 = 0,

    pub const frame: Write = .{ .position = true, .size = true, .guarded = true };
    pub const position_only: Write = .{ .position = true };
    pub const size_only: Write = .{ .size = true };

    fn merge(older: Write, newer: Write) Write {
        var merged: Write = @bitCast(@as(u8, @bitCast(older)) | @as(u8, @bitCast(newer)));
        merged.quiet = older.quiet and newer.quiet;
        return merged;
    }
};

pub const FailureFn = *const fn (pid: i32, wid: u32) void;
/// Makes the window's app frontmost with the window keyed. Called on the
/// app's queue, so it must be safe off the main thread.
pub const ActivateFn = *const fn (pid: i32, wid: u32) bool;
/// Optional fast WindowServer check for hung/beachballing apps. Called on the
/// app's queue before blocking on AX IPC.
pub const IsUnresponsiveFn = *const fn (pid: i32) bool;

/// Bounds how long a hung app can hold its own queue. AX defaults to six
/// seconds; a write that slow is already useless as feedback.
const messaging_timeout_seconds: f32 = 1.0;
/// Mirrors the main-thread cache in ax.zig: half a second spans a burst of
/// writes while bounding how long an external change goes unnoticed.
const enhanced_ui_false_ttl_ns: i128 = 500 * std.time.ns_per_ms;

const max_pending = 256;
const element_slots = 32;

const Pending = struct {
    pid: i32,
    wid: u32,
    frame: Frame,
    write: Write,
};

const CachedElement = struct {
    wid: u32,
    element: c.AXUIElementRef,
};

/// Per-app state, indexed by the app's queue slot and confined to its queue.
const App = struct {
    generation: u32 = 0,
    elements: [element_slots]?CachedElement = @splat(null),
    enhanced_ui_false_at_ns: ?i128 = null,
    /// True while this queue is holding `AXEnhancedUserInterface = false`
    /// across animation ticks or a multi-burst drain.
    enhanced_ui_suspended: bool = false,

    fn dropElements(self: *App) void {
        for (&self.elements) |*slot| {
            const entry = slot.* orelse continue;
            c.CFRelease(@ptrCast(entry.element));
            slot.* = null;
        }
        self.enhanced_ui_false_at_ns = null;
        self.enhanced_ui_suspended = false;
    }
};

const AnimationHold = struct {
    pid: i32 = 0,
    /// Active animated windows for `pid`.
    active_count: u32 = 0,
    /// Set by `runWrites` when it leaves `AXEnhancedUserInterface` suspended
    /// so `endAnimation` knows to wake the queue if the animation is cancelled
    /// without a final geometry write.
    enhanced_ui_suspended: bool = false,
};

var g_lock: c.os_unfair_lock = .{};
var g_apps: [app_queue.max_apps]App = @splat(.{});
var g_animation_holds: [app_queue.max_apps]AnimationHold = @splat(.{});
var g_pending: [max_pending]Pending = undefined;
var g_pending_count: usize = 0;
var g_on_failure: ?FailureFn = null;
var g_activate: ?ActivateFn = null;
var g_is_unresponsive: ?IsUnresponsiveFn = null;

const Focus = struct {
    pid: i32,
    wid: u32,
    is_same_process: bool,
    sequence: u64,
};

// Guarded by g_lock. The newest request until its app's queue takes it, and
// the sequence of the newest request ever made.
var g_focus: ?Focus = null;
var g_focus_sequence: u64 = 0;

/// Must run on the main thread before the first write: the interned AX
/// strings are created lazily without synchronization.
pub fn init(on_failure: FailureFn, activate: ActivateFn) void {
    _ = ax.strings();
    g_on_failure = on_failure;
    g_activate = activate;
    app_queue.setHandler(.write, runWrites);
    app_queue.setHandler(.focus, runFocus);
    app_queue.setStopHandler(stopApp);
}

/// Register an optional WindowServer responsiveness probe so hung apps skip
/// blocking AX bursts immediately instead of waiting on the 1s timeout.
pub fn setUnresponsiveCheck(check: ?IsUnresponsiveFn) void {
    g_is_unresponsive = check;
}

fn stopApp(app: app_queue.App) void {
    const state = appState(app);
    // Shutdown discards pending geometry, including the final animation write.
    // Restore on this same serial lane after any in-flight burst has returned.
    if (state.enhanced_ui_suspended) {
        if (c.AXUIElementCreateApplication(app.pid)) |ax_app| {
            defer c.CFRelease(@ptrCast(ax_app));
            _ = c.AXUIElementSetMessagingTimeout(ax_app, messaging_timeout_seconds);
            if (c.AXUIElementSetAttributeValue(ax_app, ax.strings().?.enhanced_ui_attr, c.kCFBooleanTrue) != c.kAXErrorSuccess) {
                log.warn("failed to restore enhanced UI during shutdown pid={d}", .{app.pid});
            }
        }
    }
    state.dropElements();
    forgetApp(app.pid);
}

/// Queue `frame` for `wid`. Returns false only when the tables are full, in
/// which case nothing was queued and the caller must not record an intent.
pub fn write(pid: i32, wid: u32, frame: Frame, kind: Write) bool {
    std.debug.assert(pid > 0);
    std.debug.assert(wid > 0);
    std.debug.assert(kind.position or kind.size);
    if (kind.size and (frame.width <= 0 or frame.height <= 0)) return false;

    if (!queuePending(pid, wid, frame, kind)) return false;
    if (app_queue.submit(pid, .write)) return true;

    forgetWindow(wid);
    return false;
}

fn queuePending(pid: i32, wid: u32, frame: Frame, kind: Write) bool {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);

    if (pendingIndex(wid)) |index| {
        const pending = &g_pending[index];
        pending.frame = frame;
        pending.write = pending.write.merge(kind);
        pending.pid = pid;
    } else {
        if (g_pending_count == max_pending) {
            log.warn("writer queue full; dropping write wid={d} pid={d}", .{ wid, pid });
            return false;
        }
        g_pending[g_pending_count] = .{ .pid = pid, .wid = wid, .frame = frame, .write = kind };
        g_pending_count += 1;
    }
    return true;
}

/// Raise and focus `wid`, replacing any focus request not yet applied.
/// `is_same_process` delays activation for apps that mishandle an instant
/// switch between their own windows. Returns false only when the app table
/// is full, in which case nothing was queued.
pub fn focus(pid: i32, wid: u32, is_same_process: bool) bool {
    std.debug.assert(pid > 0);
    std.debug.assert(wid > 0);

    c.os_unfair_lock_lock(&g_lock);
    g_focus_sequence += 1;
    g_focus = .{
        .pid = pid,
        .wid = wid,
        .is_same_process = is_same_process,
        .sequence = g_focus_sequence,
    };
    c.os_unfair_lock_unlock(&g_lock);

    if (app_queue.submit(pid, .focus)) return true;

    c.os_unfair_lock_lock(&g_lock);
    if (hasFocusFor(pid)) g_focus = null;
    c.os_unfair_lock_unlock(&g_lock);
    return false;
}

/// Drop writes still queued for a destroyed window. One already executing
/// fails against the dead element without being reported for a new owner.
pub fn forgetWindow(wid: u32) void {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);
    if (pendingIndex(wid)) |index| removePending(index);
}

/// Drop queued writes and focus for a terminated app. Its cached elements are
/// dropped when its queue slot passes to another process.
pub fn forgetApp(pid: i32) void {
    std.debug.assert(pid > 0);
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);

    var index: usize = 0;
    while (index < g_pending_count) {
        if (g_pending[index].pid == pid) removePending(index) else index += 1;
    }
    if (hasFocusFor(pid)) g_focus = null;
    if (findAnimationHoldLocked(pid)) |hold| hold.* = .{};
}

/// Mark that a window belonging to `pid` is actively animating so its queue
/// keeps `AXEnhancedUserInterface` suspended across ticks instead of flipping
/// it off and back on every frame. Must be paired with `endAnimation(pid)`.
pub fn beginAnimation(pid: i32) void {
    std.debug.assert(pid > 0);
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);

    if (ensureAnimationHoldLocked(pid)) |hold| {
        hold.active_count += 1;
    }
}

/// Release one active animation for `pid`. When the app's last animation ends
/// and `AXEnhancedUserInterface` was held suspended, schedules a write pass so
/// it is restored even if the animation was cancelled without a final write.
pub fn endAnimation(pid: i32) void {
    std.debug.assert(pid > 0);
    const should_wake = blk: {
        c.os_unfair_lock_lock(&g_lock);
        defer c.os_unfair_lock_unlock(&g_lock);

        const hold = findAnimationHoldLocked(pid) orelse break :blk false;
        if (hold.active_count > 0) hold.active_count -= 1;
        if (hold.active_count > 0) break :blk false;
        if (!hold.enhanced_ui_suspended) {
            hold.* = .{};
            break :blk false;
        }
        break :blk !hasPendingLocked(pid);
    };
    if (should_wake) _ = app_queue.submit(pid, .write);
}

fn hasFocusFor(pid: i32) bool {
    if (pid == 0) return false;
    const request = g_focus orelse return false;
    return request.pid == pid;
}

fn takeFocus(pid: i32) ?Focus {
    if (!hasFocusFor(pid)) return null;
    const request = g_focus.?;
    g_focus = null;
    return request;
}

fn pendingIndex(wid: u32) ?usize {
    for (g_pending[0..g_pending_count], 0..) |pending, index| {
        if (pending.wid == wid) return index;
    }
    return null;
}

fn removePending(index: usize) void {
    g_pending_count -= 1;
    if (index != g_pending_count) g_pending[index] = g_pending[g_pending_count];
}

fn takePending(pid: i32) ?Pending {
    for (g_pending[0..g_pending_count], 0..) |pending, index| {
        if (pending.pid != pid) continue;
        removePending(index);
        return pending;
    }
    return null;
}

/// The app's queue-confined state, reset when its slot passed to a new
/// process: PIDs are recycled, and a new process must not inherit elements.
fn appState(app: app_queue.App) *App {
    const state = &g_apps[app.index];
    if (state.generation != app.generation) {
        state.dropElements();
        state.generation = app.generation;
    }
    return state;
}

/// Stop after eight writes or eight milliseconds so focus and query jobs
/// get a turn too. One slow AX write can take longer than eight milliseconds.
fn runWrites(app: app_queue.App) void {
    if (g_is_unresponsive) |is_unresponsive| {
        if (is_unresponsive(app.pid)) {
            log.debug("skipping AX write burst for unresponsive pid={d}", .{app.pid});
            while (true) {
                c.os_unfair_lock_lock(&g_lock);
                const pending = takePending(app.pid);
                c.os_unfair_lock_unlock(&g_lock);
                const write_request = pending orelse break;
                if (!write_request.write.quiet) reportFailure(write_request);
            }
            return;
        }
    }
    const state = appState(app);
    const strings = ax.strings().?;
    const ax_app = c.AXUIElementCreateApplication(app.pid) orelse return;
    defer c.CFRelease(@ptrCast(ax_app));
    _ = c.AXUIElementSetMessagingTimeout(ax_app, messaging_timeout_seconds);

    // Some apps silently reject geometry writes or stall accessibility layout
    // while AXEnhancedUserInterface is on. Hold it off across the full burst
    // and across animation ticks, restoring it once both drain.
    const deadline_ns = osutil.nanoTimestamp() + 8 * std.time.ns_per_ms;
    for (0..8) |_| {
        c.os_unfair_lock_lock(&g_lock);
        const pending = takePending(app.pid);
        c.os_unfair_lock_unlock(&g_lock);
        const write_request = pending orelse break;

        if (!state.enhanced_ui_suspended) {
            state.enhanced_ui_suspended = suspendEnhancedUi(state, ax_app, strings);
        }
        if (!applyPending(state, app.pid, strings, write_request) and !write_request.write.quiet) {
            reportFailure(write_request);
        }
        if (osutil.nanoTimestamp() >= deadline_ns) break;
    }

    const disposition = finishWriteBurst(app.pid, state.enhanced_ui_suspended);
    if (disposition.restore_enhanced_ui) {
        state.enhanced_ui_suspended = false;
        _ = c.AXUIElementSetAttributeValue(ax_app, strings.enhanced_ui_attr, c.kCFBooleanTrue);
    }
    if (disposition.resubmit) _ = app_queue.submit(app.pid, .write);
}

const BurstDisposition = struct {
    restore_enhanced_ui: bool = false,
    resubmit: bool = false,
};

/// Decide whether `runWrites` should restore `AXEnhancedUserInterface` now or
/// keep it suspended across ongoing animations / remaining queued writes.
fn finishWriteBurst(pid: i32, enhanced_ui_suspended: bool) BurstDisposition {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);

    const more_pending = hasPendingLocked(pid);
    const hold = findAnimationHoldLocked(pid);
    const animating = if (hold) |entry| entry.active_count > 0 else false;

    if (enhanced_ui_suspended) {
        if (animating or more_pending) {
            if (ensureAnimationHoldLocked(pid)) |entry| {
                entry.enhanced_ui_suspended = true;
            }
            return .{ .restore_enhanced_ui = false, .resubmit = more_pending };
        }
        if (hold) |entry| entry.* = .{};
        return .{ .restore_enhanced_ui = true, .resubmit = false };
    }

    if (hold) |entry| {
        if (entry.active_count == 0) entry.* = .{};
    }
    return .{ .restore_enhanced_ui = false, .resubmit = more_pending };
}

fn hasPendingLocked(pid: i32) bool {
    for (g_pending[0..g_pending_count]) |pending| {
        if (pending.pid == pid) return true;
    }
    return false;
}

fn findAnimationHoldLocked(pid: i32) ?*AnimationHold {
    for (&g_animation_holds) |*hold| {
        if (hold.pid == pid) return hold;
    }
    return null;
}

fn ensureAnimationHoldLocked(pid: i32) ?*AnimationHold {
    if (findAnimationHoldLocked(pid)) |existing| return existing;
    for (&g_animation_holds) |*hold| {
        if (hold.pid == 0) {
            hold.* = .{ .pid = pid };
            return hold;
        }
    }
    return null;
}

fn runFocus(app: app_queue.App) void {
    c.os_unfair_lock_lock(&g_lock);
    const request = takeFocus(app.pid);
    c.os_unfair_lock_unlock(&g_lock);

    applyFocus(appState(app), app.pid, ax.strings().?, request orelse return);
}

/// Report a rejected write unless a newer one for the same window is already
/// queued: that one carries the current intent and may still succeed.
fn reportFailure(pending: Pending) void {
    c.os_unfair_lock_lock(&g_lock);
    const superseded = pendingIndex(pending.wid) != null;
    c.os_unfair_lock_unlock(&g_lock);
    if (superseded) return;

    log.debug("write rejected wid={d} pid={d}", .{ pending.wid, pending.pid });
    if (g_on_failure) |on_failure| on_failure(pending.pid, pending.wid);
}

fn suspendEnhancedUi(app: *App, ax_app: c.AXUIElementRef, strings: *const ax.AxStrings) bool {
    const now_ns = osutil.nanoTimestamp();
    if (app.enhanced_ui_false_at_ns) |checked_at_ns| {
        if (now_ns >= checked_at_ns and now_ns - checked_at_ns < enhanced_ui_false_ttl_ns) return false;
    }

    var value: c.CFTypeRef = null;
    if (c.AXUIElementCopyAttributeValue(ax_app, strings.enhanced_ui_attr, &value) != c.kAXErrorSuccess) return false;
    const value_ref = value orelse return false;
    defer c.CFRelease(value_ref);

    if (c.CFEqual(value_ref, @ptrCast(c.kCFBooleanTrue)) == 0) {
        app.enhanced_ui_false_at_ns = now_ns;
        return false;
    }
    app.enhanced_ui_false_at_ns = null;
    _ = c.AXUIElementSetAttributeValue(ax_app, strings.enhanced_ui_attr, c.kCFBooleanFalse);
    return true;
}

fn applyPending(app: *App, pid: i32, strings: *const ax.AxStrings, pending: Pending) bool {
    const cached = windowElement(app, pid, pending.wid) orelse return false;
    const err = writeGeometry(cached, strings, pending.frame, pending.write);
    if (err == c.kAXErrorSuccess) return true;
    if (err != c.kAXErrorInvalidUIElement and err != c.kAXErrorCannotComplete) return false;

    // The cached element died with its window or the app replaced it.
    forgetElement(app, pending.wid);
    const fresh = windowElement(app, pid, pending.wid) orelse return false;
    return writeGeometry(fresh, strings, pending.frame, pending.write) == c.kAXErrorSuccess;
}

/// Raise the window, then activate its app unless a newer request superseded
/// this one while the raise ran.
fn applyFocus(app: *App, pid: i32, strings: *const ax.AxStrings, request: Focus) void {
    // Some apps keep the focus ring or keyboard input on the previous window
    // after an instant switch between their own windows.
    const same_process_delay_us: c_uint = 40_000;

    const element = windowElement(app, pid, request.wid) orelse {
        log.debug("focus target not found wid={d} pid={d}", .{ request.wid, pid });
        return;
    };
    _ = c.AXUIElementPerformAction(element, strings.raise_action);
    _ = c.AXUIElementSetAttributeValue(element, strings.main_attr, c.kCFBooleanTrue);
    if (request.is_same_process) _ = c.usleep(same_process_delay_us);

    c.os_unfair_lock_lock(&g_lock);
    const is_superseded = g_focus_sequence != request.sequence;
    c.os_unfair_lock_unlock(&g_lock);
    if (is_superseded) return;

    const activate = g_activate orelse return;
    if (!activate(pid, request.wid)) log.debug("focus activation failed wid={d} pid={d}", .{ request.wid, pid });
}

fn writeGeometry(element: c.AXUIElementRef, strings: *const ax.AxStrings, frame: Frame, kind: Write) c.AXError {
    const position: c.CGPoint = .{ .x = frame.x, .y = frame.y };
    const position_value = c.AXValueCreate(c.kAXValueTypeCGPoint, &position) orelse return c.kAXErrorFailure;
    defer c.CFRelease(@ptrCast(position_value));
    const size: c.CGSize = .{ .width = frame.width, .height = frame.height };
    const size_value = c.AXValueCreate(c.kAXValueTypeCGSize, &size) orelse return c.kAXErrorFailure;
    defer c.CFRelease(@ptrCast(size_value));

    const set = c.AXUIElementSetAttributeValue;
    if (kind.position and kind.size) {
        if (!kind.guarded) {
            const size_err = set(element, strings.size_attr, @ptrCast(size_value));
            const position_err = set(element, strings.position_attr, @ptrCast(position_value));
            return if (position_err != c.kAXErrorSuccess) position_err else size_err;
        }
        var result: c.AXError = c.kAXErrorSuccess;
        const passes: usize = if (kind.repeat) 2 else 1;
        for (0..passes) |_| {
            _ = set(element, strings.size_attr, @ptrCast(size_value));
            const position_err = set(element, strings.position_attr, @ptrCast(position_value));
            const size_err = set(element, strings.size_attr, @ptrCast(size_value));
            result = if (position_err != c.kAXErrorSuccess) position_err else size_err;
        }
        return result;
    }
    if (kind.size) return set(element, strings.size_attr, @ptrCast(size_value));
    return set(element, strings.position_attr, @ptrCast(position_value));
}

/// Cached element for `wid`, resolving through the app's window list on a
/// miss. Borrowed: the app's cache owns the reference.
fn windowElement(app: *App, pid: i32, wid: u32) ?c.AXUIElementRef {
    const slot = &app.elements[wid % element_slots];
    if (slot.*) |entry| {
        if (entry.wid == wid) return entry.element;
    }
    const resolved = resolveWindow(pid, wid) orelse return null;
    if (slot.*) |evicted| c.CFRelease(@ptrCast(evicted.element));
    slot.* = .{ .wid = wid, .element = resolved };
    return resolved;
}

fn forgetElement(app: *App, wid: u32) void {
    const slot = &app.elements[wid % element_slots];
    const entry = slot.* orelse return;
    if (entry.wid != wid) return;
    c.CFRelease(@ptrCast(entry.element));
    slot.* = null;
}

/// Retained element for `wid` from the app's AXWindows list. Kept separate
/// from ax.findWindow, whose call accounting belongs to the main thread.
fn resolveWindow(pid: i32, wid: u32) ?c.AXUIElementRef {
    const strings = ax.strings().?;
    const ax_app = c.AXUIElementCreateApplication(pid) orelse return null;
    defer c.CFRelease(@ptrCast(ax_app));
    _ = c.AXUIElementSetMessagingTimeout(ax_app, messaging_timeout_seconds);

    var windows: c.CFArrayRef = null;
    if (c.AXUIElementCopyAttributeValue(ax_app, strings.windows_attr, @ptrCast(&windows)) != c.kAXErrorSuccess) return null;
    const windows_ref = windows orelse return null;
    defer c.CFRelease(@ptrCast(windows_ref));

    const count = c.CFArrayGetCount(windows_ref);
    var index: c.CFIndex = 0;
    while (index < count) : (index += 1) {
        const candidate: c.AXUIElementRef = @ptrCast(c.CFArrayGetValueAtIndex(windows_ref, index) orelse continue);
        var candidate_wid: u32 = 0;
        if (_AXUIElementGetWindow(candidate, &candidate_wid) != c.kAXErrorSuccess) continue;
        if (candidate_wid != wid) continue;
        _ = c.CFRetain(@ptrCast(candidate));
        _ = c.AXUIElementSetMessagingTimeout(candidate, messaging_timeout_seconds);
        return candidate;
    }
    return null;
}

test "finishWriteBurst holds AXEnhancedUserInterface suspended across animations and restores after end" {
    const testing = std.testing;
    const pid: i32 = 9001;
    defer forgetApp(pid);

    // Non-animated burst restores immediately when no writes remain.
    try testing.expectEqual(
        BurstDisposition{ .restore_enhanced_ui = true, .resubmit = false },
        finishWriteBurst(pid, true),
    );

    // While two windows of the same app are animating, enhanced UI stays suspended.
    beginAnimation(pid);
    beginAnimation(pid);
    try testing.expectEqual(
        BurstDisposition{ .restore_enhanced_ui = false, .resubmit = false },
        finishWriteBurst(pid, true),
    );
    try testing.expect(findAnimationHoldLocked(pid).?.enhanced_ui_suspended);

    // Ending only one window keeps it suspended for the other.
    endAnimation(pid);
    try testing.expectEqual(
        BurstDisposition{ .restore_enhanced_ui = false, .resubmit = false },
        finishWriteBurst(pid, true),
    );

    // Ending the last window triggers restore on the next burst (and clears the slot).
    const Probe = struct {
        var woken: std.atomic.Value(bool) = .init(false);
        fn handler(_: app_queue.App) void {
            woken.store(true, .release);
        }
    };
    app_queue.start();
    app_queue.setHandler(.write, Probe.handler);
    defer {
        app_queue.stop();
        app_queue.start();
    }

    endAnimation(pid);
    try testing.expectEqual(
        BurstDisposition{ .restore_enhanced_ui = true, .resubmit = false },
        finishWriteBurst(pid, true),
    );
    try testing.expectEqual(@as(?*AnimationHold, null), findAnimationHoldLocked(pid));
}

test "endAnimation without suspended enhanced UI clears slot without waking queue" {
    const testing = std.testing;
    const pid: i32 = 9002;
    defer forgetApp(pid);

    beginAnimation(pid);
    try testing.expectEqual(
        BurstDisposition{ .restore_enhanced_ui = false, .resubmit = false },
        finishWriteBurst(pid, false),
    );
    endAnimation(pid);
    try testing.expectEqual(@as(?*AnimationHold, null), findAnimationHoldLocked(pid));
}
