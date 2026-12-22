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
    placement: bool = false,
};

const InFlight = struct {
    wid: u32 = 0,
    // Invalidation revokes publication, but busy must still cover the AX call.
    readback_pid: ?i32 = null,
};

const Readback = struct { pid: i32, wid: u32, frame: Frame };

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
var g_in_flight: [app_queue.max_apps]InFlight = @splat(.{});
var g_readbacks: [@import("state/window_catalog.zig").max_managed_windows]Readback = undefined;
var g_readback_count: usize = 0;
var g_on_failure: ?FailureFn = null;
var g_activate: ?ActivateFn = null;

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
    return submit(.{ .pid = pid, .wid = wid, .frame = frame, .write = kind });
}

/// Workspace placements replace pending geometry. The caller verifies the
/// result after busy clears; a failed park must not replace the layout frame.
pub fn place(pid: i32, wid: u32, frame: Frame, position_only: bool) bool {
    return submit(.{ .pid = pid, .wid = wid, .frame = frame, .write = if (position_only) .position_only else .frame, .placement = true });
}

/// Includes writes already removed from the pending table but still in AX.
pub fn busy(wid: u32) bool {
    std.debug.assert(wid > 0);
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);
    for (&g_in_flight) |flight| if (flight.wid == wid) return true;
    return pendingIndex(wid) != null;
}

/// Success reports AX acceptance, not whether the app clamped the result.
pub const Restore = struct {
    pid: i32,
    wid: u32,
    frame: Frame,
    success: bool = false,
};

/// Only before normal writes start or after app_queue.stop(). Join the batch
/// before discovery or teardown can race restoration of journaled windows.
pub fn restoreBatch(requests: []Restore) void {
    for (requests) |*request| request.success = false;
    if (requests.len == 0) return;
    const group = c.dispatch_group_create() orelse return;
    defer c.dispatch_release(.{ ._dg = group });

    // Limit simultaneous queue reservations even for a large journal.
    var remaining = requests;
    while (remaining.len != 0) {
        const batch = remaining[0..@min(remaining.len, app_queue.max_apps)];
        var queues: [app_queue.max_apps]c.dispatch_queue_t = @splat(null);
        for (batch, 0..) |*request, index| {
            if (request.pid <= 0 or request.wid == 0) continue;
            const queue = app_queue.retainRecoveryQueue(request.pid) orelse continue;
            queues[index] = queue;
            c.dispatch_group_async_f(group, queue, request, runRestore);
        }
        _ = c.dispatch_group_wait(group, c.DISPATCH_TIME_FOREVER);
        for (queues) |queue| if (queue != null) app_queue.releaseQueue(queue);
        remaining = remaining[batch.len..];
    }
}

fn runRestore(context: ?*anyopaque) callconv(.c) void {
    const request: *Restore = @ptrCast(@alignCast(context.?));
    request.success = restoreWindow(request.pid, request.wid, request.frame);
}

fn restoreWindow(pid: i32, wid: u32, frame: Frame) bool {
    if (pid <= 0 or wid == 0 or frame.width <= 0 or frame.height <= 0) return false;
    const strings = ax.strings() orelse return false;
    const ax_app = c.AXUIElementCreateApplication(pid) orelse return false;
    defer c.CFRelease(@ptrCast(ax_app));
    if (c.AXUIElementSetMessagingTimeout(ax_app, 0.1) != c.kAXErrorSuccess) return false;

    var state: App = .{};
    const suspended = suspendEnhancedUi(&state, ax_app, strings);
    defer if (suspended) {
        _ = c.AXUIElementSetAttributeValue(ax_app, strings.enhanced_ui_attr, c.kCFBooleanTrue);
    };
    var observed: ?Frame = null;
    if (!applyPlacement(ax_app, strings, .{ .pid = pid, .wid = wid, .frame = frame, .write = .frame, .placement = true }, 0.1, &observed)) return false;
    return (observed orelse return false).approxEqual(frame, Frame.tolerance);
}

/// Snapshot of the latest placement, never a synchronous AX query.
pub fn readFrame(pid: i32, wid: u32) ?Frame {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);
    for (g_readbacks[0..g_readback_count]) |entry| {
        if (entry.pid == pid and entry.wid == wid) return entry.frame;
    }
    return null;
}

fn readPlacement(element: c.AXUIElementRef, strings: *const ax.AxStrings) ?Frame {
    if (c.AXUIElementSetMessagingTimeout(element, 0.02) != c.kAXErrorSuccess) return null;
    var position: c.CFTypeRef = null;
    if (c.AXUIElementCopyAttributeValue(element, strings.position_attr, &position) != c.kAXErrorSuccess or position == null) return null;
    defer c.CFRelease(position);
    var size: c.CFTypeRef = null;
    if (c.AXUIElementCopyAttributeValue(element, strings.size_attr, &size) != c.kAXErrorSuccess or size == null) return null;
    defer c.CFRelease(size);
    if (c.CFGetTypeID(position) != c.AXValueGetTypeID() or c.CFGetTypeID(size) != c.AXValueGetTypeID()) return null;
    var point: c.CGPoint = undefined;
    var extent: c.CGSize = undefined;
    if (c.AXValueGetValue(@ptrCast(position), c.kAXValueTypeCGPoint, &point) == 0 or
        c.AXValueGetValue(@ptrCast(size), c.kAXValueTypeCGSize, &extent) == 0) return null;
    return .{ .x = point.x, .y = point.y, .width = extent.width, .height = extent.height };
}

fn submit(request: Pending) bool {
    std.debug.assert(request.pid > 0);
    std.debug.assert(request.wid > 0);
    std.debug.assert(request.write.position or request.write.size);
    if (request.write.size and (request.frame.width <= 0 or request.frame.height <= 0)) return false;

    if (!queuePending(request)) return false;
    if (app_queue.submit(request.pid, .write)) return true;

    forgetWindow(request.wid);
    return false;
}

fn queuePending(request: Pending) bool {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);

    invalidateWindowLocked(request.wid);
    if (pendingIndex(request.wid)) |index| {
        const older = g_pending[index];
        g_pending[index] = request;
        // Never carry a resize into a park, or a parked origin into a resize.
        if (!older.placement and !request.placement) g_pending[index].write = older.write.merge(request.write);
    } else {
        if (g_pending_count == max_pending) {
            log.warn("writer queue full; dropping write wid={d} pid={d}", .{ request.wid, request.pid });
            return false;
        }
        g_pending[g_pending_count] = request;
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

/// An empty workspace has no replacement focus job to supersede the last
/// one. Invalidate both queued requests and delayed same-app activation.
pub fn cancelFocus() void {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);
    g_focus_sequence += 1;
    g_focus = null;
}

/// Drop writes still queued for a destroyed window. One already executing
/// fails against the dead element without being reported for a new owner.
pub fn forgetWindow(wid: u32) void {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);
    invalidateWindowLocked(wid);
    if (pendingIndex(wid)) |index| removePending(index);
}

fn invalidateWindowLocked(wid: u32) void {
    for (&g_in_flight) |*flight| {
        if (flight.wid == wid) flight.readback_pid = null;
    }
    for (g_readbacks[0..g_readback_count], 0..) |entry, index| {
        if (entry.wid == wid) return removeReadback(index);
    }
}

fn removeReadback(index: usize) void {
    g_readback_count -= 1;
    g_readbacks[index] = g_readbacks[g_readback_count];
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
    for (&g_in_flight) |*flight| {
        if (flight.readback_pid == pid) flight.readback_pid = null;
    }
    index = 0;
    while (index < g_readback_count) {
        if (g_readbacks[index].pid == pid) removeReadback(index) else index += 1;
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

fn takePending(app: app_queue.App) ?Pending {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);
    std.debug.assert(g_in_flight[app.index].wid == 0);
    for (g_pending[0..g_pending_count], 0..) |pending, index| {
        if (pending.pid != app.pid) continue;
        g_in_flight[app.index] = .{ .wid = pending.wid, .readback_pid = if (pending.placement) app.pid else null };
        removePending(index);
        return pending;
    }
    return null;
}

fn finishWrite(index: usize, readback: ?Frame) void {
    c.os_unfair_lock_lock(&g_lock);
    defer c.os_unfair_lock_unlock(&g_lock);
    const flight = g_in_flight[index];
    g_in_flight[index] = .{};
    const pid = flight.readback_pid orelse return;
    const frame = readback orelse return;
    if (g_readback_count == g_readbacks.len) removeReadback(0);
    g_readbacks[g_readback_count] = .{ .pid = pid, .wid = flight.wid, .frame = frame };
    g_readback_count += 1;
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
    const state = appState(app);
    const strings = ax.strings().?;
    const ax_app = c.AXUIElementCreateApplication(app.pid) orelse {
        // No burst will resubmit this work. Don't leave busy stuck forever.
        while (takePending(app)) |request| {
            defer finishWrite(app.index, null);
            if (!request.placement and !request.write.quiet) reportFailure(request);
        }
        return;
    };
    defer c.CFRelease(@ptrCast(ax_app));
    _ = c.AXUIElementSetMessagingTimeout(ax_app, messaging_timeout_seconds);

    // Some apps silently reject geometry writes or stall accessibility layout
    // while AXEnhancedUserInterface is on. Hold it off across the full burst
    // and across animation ticks, restoring it once both drain.
    const deadline_ns = osutil.nanoTimestamp() + 8 * std.time.ns_per_ms;
    for (0..8) |_| {
        const write_request = takePending(app) orelse break;
        var readback: ?Frame = null;
        defer finishWrite(app.index, readback);

        if (!state.enhanced_ui_suspended) {
            state.enhanced_ui_suspended = suspendEnhancedUi(state, ax_app, strings);
        }
        if (write_request.placement) {
            if (!applyPlacement(ax_app, strings, write_request, messaging_timeout_seconds, &readback))
                log.debug("placement skipped or rejected wid={d} pid={d}", .{ write_request.wid, app.pid });
        } else if (!applyPending(state, app.pid, strings, write_request) and !write_request.write.quiet) {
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

fn applyPlacement(ax_app: c.AXUIElementRef, strings: *const ax.AxStrings, pending: Pending, timeout: f32, readback: *?Frame) bool {
    // A cached window can now be a background tab. Check the current AXWindows
    // list and visibility at execution time, not when the request was queued.
    const element = resolveWindow(pending.pid, pending.wid, timeout) orelse return false;
    defer c.CFRelease(@ptrCast(element));
    if (!attributeOff(ax_app, strings.hidden_attr) or !attributeOff(element, strings.minimized_attr) or
        !attributeOff(element, strings.fullscreen_attr)) return false;
    const result = writeGeometry(element, strings, pending.frame, pending.write);
    readback.* = readPlacement(element, strings);
    return result == c.kAXErrorSuccess;
}

fn attributeOff(element: c.AXUIElementRef, attr: c.CFStringRef) bool {
    var value: c.CFTypeRef = null;
    const err = c.AXUIElementCopyAttributeValue(element, attr, &value);
    // Some windows lack fullscreen support. A timeout is not evidence of that.
    if (err == c.kAXErrorAttributeUnsupported) return attr == ax.strings().?.fullscreen_attr;
    if (err != c.kAXErrorSuccess) return false;
    const ref = value orelse return false;
    defer c.CFRelease(ref);
    return c.CFEqual(ref, @ptrCast(c.kCFBooleanFalse)) != 0;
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
    const resolved = resolveWindow(pid, wid, messaging_timeout_seconds) orelse return null;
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
fn resolveWindow(pid: i32, wid: u32, timeout: f32) ?c.AXUIElementRef {
    const strings = ax.strings().?;
    const ax_app = c.AXUIElementCreateApplication(pid) orelse return null;
    defer c.CFRelease(@ptrCast(ax_app));
    if (c.AXUIElementSetMessagingTimeout(ax_app, timeout) != c.kAXErrorSuccess) return null;

    var windows: c.CFArrayRef = null;
    if (c.AXUIElementCopyAttributeValue(ax_app, strings.windows_attr, @ptrCast(&windows)) != c.kAXErrorSuccess) return null;
    const windows_ref = windows orelse return null;
    defer c.CFRelease(@ptrCast(windows_ref));

    const count = c.CFArrayGetCount(windows_ref);
    const deadline = osutil.nanoTimestamp() + @as(i128, @intFromFloat(timeout * std.time.ns_per_s));
    var index: c.CFIndex = 0;
    while (index < count) : (index += 1) {
        if (osutil.nanoTimestamp() >= deadline) return null;
        const candidate: c.AXUIElementRef = @ptrCast(c.CFArrayGetValueAtIndex(windows_ref, index) orelse continue);
        if (c.AXUIElementSetMessagingTimeout(candidate, timeout) != c.kAXErrorSuccess) continue;
        var candidate_wid: u32 = 0;
        if (_AXUIElementGetWindow(candidate, &candidate_wid) != c.kAXErrorSuccess) continue;
        if (candidate_wid != wid) continue;
        _ = c.CFRetain(@ptrCast(candidate));
        return candidate;
    }
    return null;
}

test "empty workspace supersedes queued and in-flight focus without a replacement" {
    const request: Focus = .{ .pid = 9013, .wid = 42, .is_same_process = true, .sequence = g_focus_sequence };
    g_focus = request;
    cancelFocus();
    try std.testing.expect(takeFocus(request.pid) == null);
    try std.testing.expect(g_focus_sequence != request.sequence);
}

test "placement replaces queued resize while ordinary writes still merge" {
    const app: app_queue.App = .{ .pid = 9010, .index = 0, .generation = 1 };
    defer forgetApp(app.pid);
    defer finishWrite(app.index, null);
    const frame: Frame = .{ .x = 10, .y = 10, .width = 400, .height = 300 };
    var request: Pending = .{ .pid = app.pid, .wid = 42, .frame = frame, .write = .frame };
    try std.testing.expect(queuePending(request));
    request.placement = true;
    request.write = .position_only;
    request.frame.x = -399;
    try std.testing.expect(queuePending(request));
    try std.testing.expectEqual(request, takePending(app).?);
    finishWrite(app.index, null);

    request.placement = false;
    request.frame = frame;
    request.write = .size_only;
    try std.testing.expect(queuePending(request));
    request.write = .position_only;
    try std.testing.expect(queuePending(request));
    const merged = takePending(app).?;
    try std.testing.expect(merged.write.position and merged.write.size);
}

test "busy has no gap across dequeue, replacement and completion" {
    const app: app_queue.App = .{ .pid = 9011, .index = 0, .generation = 1 };
    defer forgetApp(app.pid);
    defer finishWrite(app.index, null);
    const frame: Frame = .{ .x = 10, .y = 10, .width = 400, .height = 300 };
    var request: Pending = .{ .pid = app.pid, .wid = 43, .frame = frame, .write = .frame };
    try std.testing.expect(queuePending(request));
    try std.testing.expect(busy(request.wid));
    _ = takePending(app).?;
    try std.testing.expect(busy(request.wid));
    request.placement = true;
    request.frame.x = -399;
    request.write = .position_only;
    try std.testing.expect(queuePending(request));
    request.frame = frame;
    request.write = .frame;
    try std.testing.expect(queuePending(request));
    finishWrite(app.index, null);
    try std.testing.expect(busy(request.wid));
    try std.testing.expectEqual(request, takePending(app).?);
    forgetWindow(request.wid);
    try std.testing.expect(busy(request.wid));
    finishWrite(app.index, null);
    try std.testing.expect(!busy(request.wid));
}

test "readback belongs only to the latest placement and live owner" {
    const app: app_queue.App = .{ .pid = 9012, .index = 0, .generation = 1 };
    defer forgetApp(app.pid);
    defer finishWrite(app.index, null);
    const home: Frame = .{ .x = 10, .y = 10, .width = 400, .height = 300 };
    var request: Pending = .{ .pid = app.pid, .wid = 44, .frame = home, .write = .frame, .placement = true };
    try std.testing.expect(queuePending(request));
    _ = takePending(app).?;
    finishWrite(app.index, home);
    try std.testing.expectEqual(home, readFrame(app.pid, request.wid).?);
    try std.testing.expect(readFrame(app.pid + 1, request.wid) == null);
    try std.testing.expect(readFrame(app.pid, request.wid + 1) == null);

    request.frame.x = -399;
    try std.testing.expect(queuePending(request));
    try std.testing.expect(readFrame(app.pid, request.wid) == null);
    const park = takePending(app).?;
    request.frame = home;
    try std.testing.expect(queuePending(request));
    finishWrite(app.index, park.frame);
    try std.testing.expect(readFrame(app.pid, request.wid) == null);
    _ = takePending(app).?;
    forgetWindow(request.wid);
    finishWrite(app.index, home);
    try std.testing.expect(readFrame(app.pid, request.wid) == null);
}

test "recovery after drain rejects invalid frames without reopening submission" {
    app_queue.stop();
    defer app_queue.start();
    const pid = 9013;
    defer app_queue.forget(pid);
    // Zero width fails worker validation before any AX calls.
    const invalid: Frame = .{ .x = 10, .y = 10, .width = 0, .height = 300 };
    var requests = [_]Restore{
        .{ .pid = pid, .wid = 45, .frame = invalid, .success = true },
        .{ .pid = pid, .wid = 46, .frame = invalid, .success = true },
    };
    restoreBatch(&requests);
    for (requests) |request| try std.testing.expect(!request.success);
    try std.testing.expect(app_queue.retainQueue(pid) == null);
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
