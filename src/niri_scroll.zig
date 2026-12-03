//! Analytical spring physics and per-display strip camera controller for Niri
//! smooth scrolling.
//!
//! Each display animating a Niri strip tracks one scalar camera X position with
//! velocity-preserving retargeting. On every `CADisplayLink` tick, the main
//! loop evaluates `camera_x` in nanoseconds, projects all columns without
//! allocation, and commits every window move in one atomic `SLSTransaction`.

const std = @import("std");
const space_mod = @import("space.zig");
const workspace = @import("workspace.zig");

const SpaceKey = space_mod.Key;

/// Default critically damped spring matching Niri's crisp, overshoot-free feel.
pub const default_stiffness: f64 = 800.0;
pub const default_damping_ratio: f64 = 1.0;

const position_epsilon: f64 = 0.25;
const velocity_epsilon: f64 = 1.0;
const max_spring_duration_s: f64 = 2.0;

pub const SpringParams = struct {
    stiffness: f64 = default_stiffness,
    damping_ratio: f64 = default_damping_ratio,
};

/// Closed-form damped harmonic oscillator from `initial` to `target` with
/// initial velocity `v0`. Preserves exact velocity when retargeted mid-flight.
pub const Spring = struct {
    target: f64 = 0.0,
    /// Initial displacement `x(0) - target`.
    x0: f64 = 0.0,
    /// Initial velocity `x'(0)`.
    v0: f64 = 0.0,
    omega: f64 = @sqrt(default_stiffness),
    zeta: f64 = default_damping_ratio,

    pub fn init(from: f64, to: f64, initial_velocity: f64, params: SpringParams) Spring {
        const k = if (std.math.isFinite(params.stiffness) and params.stiffness > 1.0)
            params.stiffness
        else
            default_stiffness;
        const z = if (std.math.isFinite(params.damping_ratio) and params.damping_ratio > 0.05)
            params.damping_ratio
        else
            default_damping_ratio;
        return .{
            .target = to,
            .x0 = from - to,
            .v0 = initial_velocity,
            .omega = @sqrt(k),
            .zeta = z,
        };
    }

    pub const Sample = struct {
        value: f64,
        velocity: f64,
        settled: bool,
    };

    pub fn evaluate(self: Spring, elapsed_s: f64) Sample {
        if (elapsed_s <= 0.0) {
            const settled = @abs(self.x0) < position_epsilon and @abs(self.v0) < velocity_epsilon;
            return .{
                .value = if (settled) self.target else self.target + self.x0,
                .velocity = if (settled) 0.0 else self.v0,
                .settled = settled,
            };
        }
        if (elapsed_s >= max_spring_duration_s) {
            return .{ .value = self.target, .velocity = 0.0, .settled = true };
        }

        const t = elapsed_s;
        const w = self.omega;
        const z = self.zeta;
        var disp: f64 = 0.0;
        var vel: f64 = 0.0;

        if (@abs(z - 1.0) < 1e-4) {
            // Critically damped: x(t) = (A + B*t) * e^(-w*t)
            const a = self.x0;
            const b = self.v0 + w * self.x0;
            const decay = @exp(-w * t);
            disp = (a + b * t) * decay;
            vel = (b - w * (a + b * t)) * decay;
        } else if (z < 1.0) {
            // Underdamped: x(t) = e^(-z*w*t) * (A*cos(wd*t) + B*sin(wd*t))
            const wd = w * @sqrt(1.0 - z * z);
            const a = self.x0;
            const b = (self.v0 + z * w * self.x0) / wd;
            const decay = @exp(-z * w * t);
            const cos_t = @cos(wd * t);
            const sin_t = @sin(wd * t);
            disp = decay * (a * cos_t + b * sin_t);
            vel = decay * ((-z * w * a + wd * b) * cos_t + (-z * w * b - wd * a) * sin_t);
        } else {
            // Overdamped: x(t) = c1*e^(r1*t) + c2*e^(r2*t)
            const root = w * @sqrt(z * z - 1.0);
            const r1 = -z * w + root;
            const r2 = -z * w - root;
            const c1 = (self.v0 - r2 * self.x0) / (r1 - r2);
            const c2 = self.x0 - c1;
            const e1 = @exp(r1 * t);
            const e2 = @exp(r2 * t);
            disp = c1 * e1 + c2 * e2;
            vel = c1 * r1 * e1 + c2 * r2 * e2;
        }

        const settled = @abs(disp) < position_epsilon and @abs(vel) < velocity_epsilon;
        return .{
            .value = if (settled) self.target else self.target + disp,
            .velocity = if (settled) 0.0 else vel,
            .settled = settled,
        };
    }
};

pub const TickResult = struct {
    space_key: SpaceKey,
    camera_x: f64,
    settled: bool,
};

const Slot = struct {
    occupied: bool = false,
    display_id: u32 = 0,
    space_key: SpaceKey = .{ .id = 0 },
    current_x: f64 = 0.0,
    current_vel: f64 = 0.0,
    target_x: f64 = 0.0,
    spring: Spring = .{},
    start_time_ns: ?i128 = null,
    active: bool = false,
};

/// Tracks smooth Niri camera positions across displays.
pub const ScrollAnimator = struct {
    slots: [workspace.max_displays]Slot = @splat(.{}),
    params: SpringParams = .{},

    pub fn setParams(self: *ScrollAnimator, params: SpringParams) void {
        self.params = params;
    }

    pub fn currentCameraX(self: *const ScrollAnimator, display_id: u32, space_key: SpaceKey) ?f64 {
        const slot = self.find(display_id) orelse return null;
        if (!slot.space_key.eql(space_key)) return null;
        return slot.current_x;
    }

    pub fn isAnimatingOnDisplay(self: *const ScrollAnimator, display_id: u32) bool {
        const slot = self.find(display_id) orelse return false;
        return slot.active;
    }

    /// Snap the camera for `(display_id, space_key)` immediately with zero
    /// velocity (used when animations are disabled or on initial layout).
    pub fn snapTo(self: *ScrollAnimator, display_id: u32, space_key: SpaceKey, camera_x: f64) void {
        const slot = self.ensureSlot(display_id) orelse return;
        slot.* = .{
            .occupied = true,
            .display_id = display_id,
            .space_key = space_key,
            .current_x = camera_x,
            .current_vel = 0.0,
            .target_x = camera_x,
            .active = false,
        };
    }

    /// Animate the camera for `(display_id, space_key)` to `target_x`,
    /// preserving live velocity if already scrolling on the same space.
    /// Returns true if an animation is now active and needs display-link ticks.
    pub fn scrollTo(self: *ScrollAnimator, display_id: u32, space_key: SpaceKey, target_x: f64) bool {
        const slot = self.ensureSlot(display_id) orelse return false;

        if (!slot.occupied or !slot.space_key.eql(space_key)) {
            // First time seeing this space on this display: snap cleanly.
            slot.* = .{
                .occupied = true,
                .display_id = display_id,
                .space_key = space_key,
                .current_x = target_x,
                .current_vel = 0.0,
                .target_x = target_x,
                .active = false,
            };
            return false;
        }

        if (@abs(target_x - slot.current_x) < position_epsilon and !slot.active) {
            slot.current_x = target_x;
            slot.target_x = target_x;
            return false;
        }

        if (slot.active and @abs(target_x - slot.target_x) < position_epsilon) {
            return true;
        }

        slot.spring = Spring.init(slot.current_x, target_x, slot.current_vel, self.params);
        slot.target_x = target_x;
        slot.start_time_ns = null;
        slot.active = true;
        return true;
    }

    /// Project where a momentum scroll at `current_x` with `velocity_px_s`
    /// would naturally coast to rest (macOS standard 0.997 deceleration rate).
    pub fn projectedLandingX(current_x: f64, velocity_px_s: f64) f64 {
        // decay_rate = 1000 * ln(0.997) ≈ -3.004509
        const decay_rate: f64 = -3.004509;
        return current_x - (velocity_px_s / decay_rate);
    }

    /// Apply a live 1:1 trackpad gesture delta in pixels, pausing any running
    /// spring and returning the updated `camera_x` for immediate rendering.
    pub fn applyGestureDelta(
        self: *ScrollAnimator,
        display_id: u32,
        space_key: SpaceKey,
        fallback_x: f64,
        delta_px: f64,
        velocity_px_s: f64,
    ) f64 {
        const slot = self.ensureSlot(display_id) orelse return fallback_x + delta_px;
        if (!slot.occupied or !slot.space_key.eql(space_key)) {
            slot.* = .{
                .occupied = true,
                .display_id = display_id,
                .space_key = space_key,
                .current_x = fallback_x,
                .target_x = fallback_x,
            };
        }
        slot.active = false;
        slot.start_time_ns = null;
        slot.current_x += delta_px;
        slot.target_x = slot.current_x;
        slot.current_vel = velocity_px_s;
        return slot.current_x;
    }

    /// Finish a trackpad gesture by launching a velocity-preserving spring from
    /// the live gesture position to `target_x`.
    pub fn endGestureTo(
        self: *ScrollAnimator,
        display_id: u32,
        space_key: SpaceKey,
        target_x: f64,
        velocity_px_s: f64,
    ) bool {
        const slot = self.ensureSlot(display_id) orelse return false;
        if (!slot.occupied or !slot.space_key.eql(space_key)) {
            self.snapTo(display_id, space_key, target_x);
            return false;
        }
        slot.current_vel = velocity_px_s;
        if (@abs(target_x - slot.current_x) < position_epsilon and @abs(velocity_px_s) < velocity_epsilon) {
            slot.current_x = target_x;
            slot.target_x = target_x;
            slot.current_vel = 0.0;
            slot.active = false;
            return false;
        }
        slot.spring = Spring.init(slot.current_x, target_x, velocity_px_s, self.params);
        slot.target_x = target_x;
        slot.start_time_ns = null;
        slot.active = true;
        return true;
    }

    /// Advance the scroll spring for `display_id` to `target_ns`.
    pub fn tick(self: *ScrollAnimator, display_id: u32, anchor_ns: i128, target_ns: i128) ?TickResult {
        const slot = self.findMut(display_id) orelse return null;
        if (!slot.active) return null;

        const start_ns = slot.start_time_ns orelse blk: {
            slot.start_time_ns = anchor_ns;
            break :blk anchor_ns;
        };
        const elapsed_ns = @max(target_ns - start_ns, 0);
        const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, std.time.ns_per_s);

        const sample = slot.spring.evaluate(elapsed_s);
        slot.current_x = sample.value;
        slot.current_vel = sample.velocity;
        if (sample.settled) {
            slot.current_x = slot.target_x;
            slot.current_vel = 0.0;
            slot.active = false;
            slot.start_time_ns = null;
        }
        return .{
            .space_key = slot.space_key,
            .camera_x = slot.current_x,
            .settled = sample.settled,
        };
    }

    pub fn cancelDisplay(self: *ScrollAnimator, display_id: u32) void {
        const slot = self.findMut(display_id) orelse return;
        slot.active = false;
        slot.current_vel = 0.0;
        slot.start_time_ns = null;
    }

    pub fn finishAll(self: *ScrollAnimator) void {
        for (&self.slots) |*slot| {
            if (!slot.occupied) continue;
            slot.current_x = slot.target_x;
            slot.current_vel = 0.0;
            slot.active = false;
            slot.start_time_ns = null;
        }
    }

    fn find(self: *const ScrollAnimator, display_id: u32) ?*const Slot {
        for (&self.slots) |*slot| {
            if (slot.occupied and slot.display_id == display_id) return slot;
        }
        return null;
    }

    fn findMut(self: *ScrollAnimator, display_id: u32) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.occupied and slot.display_id == display_id) return slot;
        }
        return null;
    }

    fn ensureSlot(self: *ScrollAnimator, display_id: u32) ?*Slot {
        if (self.findMut(display_id)) |slot| return slot;
        for (&self.slots) |*slot| {
            if (!slot.occupied) return slot;
        }
        return null;
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "critically damped spring converges smoothly without overshoot" {
    const spring = Spring.init(0.0, 500.0, 0.0, .{ .stiffness = 800.0, .damping_ratio = 1.0 });
    var prev: f64 = 0.0;
    for (1..60) |step| {
        const t = @as(f64, @floatFromInt(step)) / 120.0;
        const s = spring.evaluate(t);
        try testing.expect(s.value >= prev - 1e-6);
        try testing.expect(s.value <= 500.0 + 1e-6);
        prev = s.value;
    }
    const end = spring.evaluate(0.6);
    try testing.expect(end.settled);
    try testing.expectApproxEqAbs(@as(f64, 500.0), end.value, 0.001);
}

test "retargeting mid-flight preserves velocity continuity" {
    var anim: ScrollAnimator = .{};
    const key: SpaceKey = .{ .id = 1 };
    anim.snapTo(1, key, 0.0);
    try testing.expect(anim.scrollTo(1, key, 500.0));

    const dt_ns: i128 = @intFromFloat((1.0 / 120.0) * std.time.ns_per_s);
    const first = anim.tick(1, 0, dt_ns).?;
    try testing.expect(!first.settled);
    try testing.expect(first.camera_x > 0.0);

    // Retarget further right mid-flight: velocity must stay positive and smooth.
    try testing.expect(anim.scrollTo(1, key, 1000.0));
    const after = anim.tick(1, dt_ns, dt_ns * 2).?;
    try testing.expect(after.camera_x > first.camera_x);
}

test "underdamped and overdamped springs both settle at exact target" {
    const under = Spring.init(0.0, 400.0, 0.0, .{ .stiffness = 600.0, .damping_ratio = 0.7 });
    const over = Spring.init(0.0, 400.0, 0.0, .{ .stiffness = 600.0, .damping_ratio = 1.5 });
    try testing.expect(under.evaluate(1.5).settled);
    try testing.expect(over.evaluate(1.5).settled);
    try testing.expectApproxEqAbs(@as(f64, 400.0), under.evaluate(1.5).value, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 400.0), over.evaluate(1.5).value, 0.001);
}
