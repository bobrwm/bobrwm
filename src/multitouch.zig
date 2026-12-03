//! 120Hz raw trackpad gesture listener using private `MultitouchSupport.framework`.
//!
//! Binds `MTDeviceCreateList` / `MTRegisterContactFrameCallbackWithRefcon` on
//! built-in and external Apple trackpads without disabling SIP. The real-time
//! HID callback thread performs zero allocations and zero AppKit calls: it runs
//! a lock-free gesture tracker, publishes horizontal strip deltas and fling
//! velocity into a lock-protected mailbox, and signals the main run loop.

const std = @import("std");
const c = @import("c");

const log = std.log.scoped(.multitouch);

// Verified MTTouch record layout on macOS arm64 (including macOS 27.2.1).
const touch_stride: usize = 96;
const state_offset: usize = 20;
const pos_x_offset: usize = 32;
const pos_y_offset: usize = 36;
const major_axis_offset: usize = 60;
const touching_state: i32 = 4;
const max_palm_major_axis: f32 = 14.0;

pub const GesturePhase = enum(u8) {
    none = 0,
    began = 1,
    changed = 2,
    ended = 3,
};

pub const GestureUpdate = struct {
    phase: GesturePhase = .none,
    /// Accumulated horizontal delta in normalized trackpad units since last drain.
    delta_x: f64 = 0.0,
    /// Instantaneous horizontal velocity in normalized trackpad units / second.
    velocity_x: f64 = 0.0,
};

pub const Config = struct {
    fingers: u8 = 3,
    reverse: bool = false,
};

pub const Contact = struct {
    x: f32,
    y: f32,
    major_axis: f32,
    state: i32,
};

const VelocitySample = struct {
    dx: f64 = 0.0,
    dt_s: f64 = 0.0,
    timestamp_s: f64 = 0.0,
};

/// Pure, allocation-free horizontal multi-finger swipe state machine.
pub const Tracker = struct {
    const history_len = 16;
    const axis_lock_threshold: f64 = 0.008;
    const axis_ratio: f64 = 1.35;
    const velocity_window_s: f64 = 0.08;

    tracking: bool = false,
    locked_horizontal: bool = false,
    rejected_vertical: bool = false,
    start_x: f64 = 0.0,
    start_y: f64 = 0.0,
    last_x: f64 = 0.0,
    last_timestamp_s: f64 = 0.0,
    history: [history_len]VelocitySample = @splat(.{}),
    history_head: usize = 0,
    history_count: usize = 0,

    pub fn reset(self: *Tracker) void {
        self.* = .{};
    }

    /// Process one raw multitouch frame. Returns a `GestureUpdate` when a
    /// horizontal Niri scroll gesture starts, moves, or ends.
    pub fn processContacts(self: *Tracker, contacts: []const Contact, timestamp_s: f64, cfg: Config) GestureUpdate {
        const required: usize = @max(cfg.fingers, 2);
        var sum_x: f64 = 0.0;
        var sum_y: f64 = 0.0;
        var valid: usize = 0;

        for (contacts) |contact| {
            if (contact.state != touching_state) continue;
            if (!std.math.isFinite(contact.x) or !std.math.isFinite(contact.y)) continue;
            if (std.math.isFinite(contact.major_axis) and contact.major_axis > max_palm_major_axis) continue;
            sum_x += @as(f64, @floatCast(contact.x));
            sum_y += @as(f64, @floatCast(contact.y));
            valid += 1;
        }

        if (valid != required) {
            if (self.locked_horizontal) {
                const vel = self.currentVelocity(timestamp_s);
                self.reset();
                return .{ .phase = .ended, .delta_x = 0.0, .velocity_x = vel };
            }
            self.reset();
            return .{};
        }

        const avg_x = sum_x / @as(f64, @floatFromInt(valid));
        const avg_y = sum_y / @as(f64, @floatFromInt(valid));

        if (!self.tracking) {
            self.tracking = true;
            self.start_x = avg_x;
            self.start_y = avg_y;
            self.last_x = avg_x;
            self.last_timestamp_s = timestamp_s;
            return .{};
        }

        if (self.rejected_vertical) return .{};

        const raw_dx = avg_x - self.last_x;
        const dt_s = @max(timestamp_s - self.last_timestamp_s, 0.0);
        self.last_x = avg_x;
        self.last_timestamp_s = timestamp_s;

        const sign: f64 = if (cfg.reverse) 1.0 else -1.0;

        if (!self.locked_horizontal) {
            const total_dx = @abs(avg_x - self.start_x);
            const total_dy = @abs(avg_y - self.start_y);
            if (total_dy > axis_lock_threshold and total_dy > total_dx * axis_ratio) {
                self.rejected_vertical = true;
                return .{};
            }
            if (total_dx > axis_lock_threshold and total_dx > total_dy * axis_ratio) {
                self.locked_horizontal = true;
                const signed_dx = (avg_x - self.start_x) * sign;
                self.recordVelocity(signed_dx, dt_s, timestamp_s);
                return .{
                    .phase = .began,
                    .delta_x = signed_dx,
                    .velocity_x = self.currentVelocity(timestamp_s),
                };
            }
            return .{};
        }

        const signed_dx = raw_dx * sign;
        self.recordVelocity(signed_dx, dt_s, timestamp_s);
        return .{
            .phase = .changed,
            .delta_x = signed_dx,
            .velocity_x = self.currentVelocity(timestamp_s),
        };
    }

    fn recordVelocity(self: *Tracker, dx: f64, dt_s: f64, timestamp_s: f64) void {
        self.history[self.history_head] = .{ .dx = dx, .dt_s = dt_s, .timestamp_s = timestamp_s };
        self.history_head = (self.history_head + 1) % history_len;
        if (self.history_count < history_len) self.history_count += 1;
    }

    fn currentVelocity(self: *const Tracker, now_s: f64) f64 {
        var total_dx: f64 = 0.0;
        var total_dt: f64 = 0.0;
        for (0..self.history_count) |i| {
            const s = self.history[i];
            if (now_s - s.timestamp_s > velocity_window_s) continue;
            total_dx += s.dx;
            total_dt += s.dt_s;
        }
        if (total_dt < 0.002) return 0.0;
        return total_dx / total_dt;
    }
};

// ============================================================================
// Runtime binding to MultitouchSupport.framework
// ============================================================================

const MTDeviceRef = *anyopaque;
const ContactCallbackFn = *const fn (
    MTDeviceRef,
    ?[*]const u8,
    i32,
    f64,
    i32,
    ?*anyopaque,
) callconv(.c) i32;

const CreateListFn = *const fn () callconv(.c) ?*const anyopaque;
const DeviceStartFn = *const fn (MTDeviceRef, i32) callconv(.c) i32;
const DeviceStopFn = *const fn (MTDeviceRef) callconv(.c) i32;
const RegisterCallbackFn = *const fn (MTDeviceRef, ContactCallbackFn, ?*anyopaque) callconv(.c) i32;
const UnregisterCallbackFn = *const fn (MTDeviceRef, ContactCallbackFn) callconv(.c) i32;

const WakeFn = *const fn () void;

const max_devices = 8;

var g_lib: ?std.DynLib = null;
var g_create_list: ?CreateListFn = null;
var g_start: ?DeviceStartFn = null;
var g_stop: ?DeviceStopFn = null;
var g_register: ?RegisterCallbackFn = null;
var g_unregister: ?UnregisterCallbackFn = null;

var g_device_list: ?*const anyopaque = null;
var g_devices: [max_devices]MTDeviceRef = undefined;
var g_device_count: usize = 0;
var g_running: bool = false;
var g_wake: ?WakeFn = null;

var g_lock: c.os_unfair_lock = .{};
var g_config: Config = .{};
var g_tracker: Tracker = .{};
var g_mailbox: GestureUpdate = .{};

pub fn init(wake_fn: WakeFn) void {
    g_wake = wake_fn;
}

pub fn configure(enabled: bool, cfg: Config) void {
    c.os_unfair_lock_lock(&g_lock);
    g_config = cfg;
    c.os_unfair_lock_unlock(&g_lock);

    if (enabled and !g_running) {
        start();
    } else if (!enabled and g_running) {
        stop();
    }
}

pub fn deinit() void {
    stop();
    if (g_lib) |*lib| {
        lib.close();
        g_lib = null;
    }
}

/// Drain the accumulated gesture update on the main thread.
pub fn drain() GestureUpdate {
    c.os_unfair_lock_lock(&g_lock);
    const update = g_mailbox;
    g_mailbox = .{};
    c.os_unfair_lock_unlock(&g_lock);
    return update;
}

fn loadFramework() bool {
    if (g_lib != null) return g_create_list != null;
    var lib = std.DynLib.open("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport") catch {
        log.warn("MultitouchSupport.framework unavailable", .{});
        return false;
    };
    g_create_list = lib.lookup(CreateListFn, "MTDeviceCreateList");
    g_start = lib.lookup(DeviceStartFn, "MTDeviceStart");
    g_stop = lib.lookup(DeviceStopFn, "MTDeviceStop");
    g_register = lib.lookup(RegisterCallbackFn, "MTRegisterContactFrameCallbackWithRefcon");
    g_unregister = lib.lookup(UnregisterCallbackFn, "MTUnregisterContactFrameCallback");
    g_lib = lib;
    return g_create_list != null and g_start != null and g_stop != null and g_register != null and g_unregister != null;
}

fn start() void {
    if (g_running) return;
    if (!loadFramework()) return;

    const list = g_create_list.?() orelse return;
    const count_raw = c.CFArrayGetCount(@ptrCast(list));
    if (count_raw <= 0) {
        c.CFRelease(list);
        return;
    }

    g_device_list = list;
    g_device_count = 0;

    const count: usize = @min(@as(usize, @intCast(count_raw)), max_devices);
    for (0..count) |i| {
        const ptr = c.CFArrayGetValueAtIndex(@ptrCast(list), @intCast(i)) orelse continue;
        const dev: MTDeviceRef = @constCast(ptr);
        _ = g_register.?(dev, onContactFrame, null);
        _ = g_start.?(dev, 0);
        g_devices[g_device_count] = dev;
        g_device_count += 1;
    }

    g_running = g_device_count > 0;
    if (!g_running) {
        c.CFRelease(list);
        g_device_list = null;
    } else {
        log.info("multitouch Niri scroll started on {d} device(s)", .{g_device_count});
    }
}

fn stop() void {
    if (!g_running) return;
    for (g_devices[0..g_device_count]) |dev| {
        if (g_unregister) |unreg| _ = unreg(dev, onContactFrame);
        if (g_stop) |stop_fn| _ = stop_fn(dev);
    }
    g_device_count = 0;
    if (g_device_list) |list| {
        c.CFRelease(list);
        g_device_list = null;
    }
    g_running = false;

    c.os_unfair_lock_lock(&g_lock);
    g_tracker.reset();
    g_mailbox = .{};
    c.os_unfair_lock_unlock(&g_lock);
}

fn readUnaligned(comptime T: type, ptr: [*]const u8, offset: usize) T {
    var val: T = undefined;
    @memcpy(std.mem.asBytes(&val), ptr[offset .. offset + @sizeOf(T)]);
    return val;
}

fn onContactFrame(
    _: MTDeviceRef,
    raw_data: ?[*]const u8,
    num_fingers: i32,
    timestamp_s: f64,
    _: i32,
    _: ?*anyopaque,
) callconv(.c) i32 {
    var contacts: [16]Contact = undefined;
    var count: usize = 0;

    if (raw_data) |bytes| {
        if (num_fingers > 0) {
            const n: usize = @min(@as(usize, @intCast(num_fingers)), contacts.len);
            for (0..n) |i| {
                const base = bytes + i * touch_stride;
                contacts[count] = .{
                    .state = readUnaligned(i32, base, state_offset),
                    .x = readUnaligned(f32, base, pos_x_offset),
                    .y = readUnaligned(f32, base, pos_y_offset),
                    .major_axis = readUnaligned(f32, base, major_axis_offset),
                };
                count += 1;
            }
        }
    }

    c.os_unfair_lock_lock(&g_lock);
    const update = g_tracker.processContacts(contacts[0..count], timestamp_s, g_config);
    var should_wake = false;
    if (update.phase != .none) {
        // Coalesce deltas if multiple HID frames arrive before the main loop drains.
        if (update.phase == .ended) {
            g_mailbox.phase = .ended;
            g_mailbox.velocity_x = update.velocity_x;
        } else if (g_mailbox.phase != .ended) {
            if (g_mailbox.phase == .none) {
                g_mailbox.phase = update.phase;
            }
            g_mailbox.delta_x += update.delta_x;
            g_mailbox.velocity_x = update.velocity_x;
        }
        should_wake = true;
    }
    c.os_unfair_lock_unlock(&g_lock);

    if (should_wake) {
        if (g_wake) |wake| wake();
    }
    return 0;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn makeThreeFingers(x: f32, y: f32) [3]Contact {
    return .{
        .{ .x = x - 0.05, .y = y, .major_axis = 6.0, .state = touching_state },
        .{ .x = x, .y = y, .major_axis = 6.0, .state = touching_state },
        .{ .x = x + 0.05, .y = y, .major_axis = 6.0, .state = touching_state },
    };
}

test "tracker locks horizontal 3-finger swipe, emits deltas, and reports fling velocity" {
    var tracker: Tracker = .{};
    const cfg: Config = .{ .fingers = 3, .reverse = false };

    const f0 = makeThreeFingers(0.50, 0.50);
    try testing.expectEqual(GesturePhase.none, tracker.processContacts(&f0, 1.000, cfg).phase);

    const f1 = makeThreeFingers(0.53, 0.50);
    const began = tracker.processContacts(&f1, 1.016, cfg);
    try testing.expectEqual(GesturePhase.began, began.phase);
    try testing.expect(began.delta_x < 0.0);

    const f2 = makeThreeFingers(0.56, 0.50);
    const moved = tracker.processContacts(&f2, 1.032, cfg);
    try testing.expectEqual(GesturePhase.changed, moved.phase);
    try testing.expect(moved.delta_x < 0.0);
    try testing.expect(moved.velocity_x < 0.0);

    // Lift fingers -> ended with negative velocity preserved.
    const ended = tracker.processContacts(&.{}, 1.040, cfg);
    try testing.expectEqual(GesturePhase.ended, ended.phase);
    try testing.expect(ended.velocity_x < 0.0);
}

test "tracker rejects vertical swipes and filters palms" {
    var tracker: Tracker = .{};
    const cfg: Config = .{ .fingers = 3, .reverse = false };

    const f0 = makeThreeFingers(0.50, 0.50);
    _ = tracker.processContacts(&f0, 1.000, cfg);

    // Move vertically (Mission Control gesture): must not lock horizontally.
    const f1 = makeThreeFingers(0.50, 0.55);
    try testing.expectEqual(GesturePhase.none, tracker.processContacts(&f1, 1.016, cfg).phase);
    const f2 = makeThreeFingers(0.55, 0.55);
    try testing.expectEqual(GesturePhase.none, tracker.processContacts(&f2, 1.032, cfg).phase);

    // Palm contact (major_axis > 14) is ignored so 2 fingers + 1 palm != 3 fingers.
    tracker.reset();
    const with_palm = [_]Contact{
        .{ .x = 0.4, .y = 0.5, .major_axis = 6.0, .state = touching_state },
        .{ .x = 0.5, .y = 0.5, .major_axis = 6.0, .state = touching_state },
        .{ .x = 0.8, .y = 0.2, .major_axis = 22.0, .state = touching_state },
    };
    try testing.expectEqual(GesturePhase.none, tracker.processContacts(&with_palm, 2.000, cfg).phase);
}
