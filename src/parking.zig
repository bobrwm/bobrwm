//! Position-only parking in global, downward-positive screen points.

const std = @import("std");
const journal = @import("parking_journal.zig");
const valid = journal.validFrame;
const Frame = @import("window.zig").Window.Frame;

pub const Journal = journal.Journal;
pub const Entry = journal.Entry;
pub const entryFor = journal.entryFor;

/// Prefer bottom corners, but AX may pull the whole window up onto the
/// display. Reject a corner if any intermediate position spills elsewhere.
pub fn plan(original: Frame, home: usize, displays: []const Frame) ?Frame {
    if (home >= displays.len or !valid(original)) return null;
    for (displays) |display| if (!valid(display)) return null;
    const host = displays[home];
    const bottom = host.y + host.height;
    const held = @max(host.y, bottom - original.height);
    var strip: ?Frame = null;
    for ([_]f64{ host.x + host.width - 1, host.x + 1 - original.width }) |x| {
        var target = original;
        target.x = x;
        target.y = bottom - 1;
        var sweep = target;
        sweep.y = held;
        sweep.height += target.y - held;
        if (safe(sweep, home, displays) and safe(target, home, displays)) return target;

        // The lowest strip in any remaining gap ends at the host bottom
        // or at a neighbor's top. Try both sides before settling for one.
        target.y = held;
        if (safe(target, home, displays)) strip = target;
        for (displays) |display| {
            target.y = display.y - target.height;
            if (target.y < host.y or target.y >= held) continue;
            if (strip != null and target.y <= strip.?.y) continue;
            if (safe(target, home, displays)) strip = target;
        }
    }
    return strip;
}

/// Check the observed frame against full display bounds, never work areas.
/// Even a fractional spill on a neighbor is disqualifying.
pub fn safe(actual: Frame, home: usize, displays: []const Frame) bool {
    if (home >= displays.len or !valid(actual)) return false;
    const right = actual.x + actual.width;
    const bottom = actual.y + actual.height;
    for (displays, 0..) |display, i| {
        if (!valid(display)) return false;
        const vertical = actual.y < display.y + display.height and bottom > display.y;
        const horizontal = actual.x < display.x + display.width and right > display.x;
        if (i == home) {
            if (!vertical or right < display.x or actual.x > display.x + display.width) return false;
            if (right > display.x + 1 and actual.x < display.x + display.width - 1) return false;
        } else if (vertical and horizontal) return false;
    }
    return true;
}

/// Keep intentional straddling if there's still a draggable piece of the
/// title bar. After unplug, fit onto the nearest survivor without resizing.
pub fn reachable(original: Frame, displays: []const Frame) Frame {
    var best = original;
    var distance = std.math.inf(f64);
    for (displays) |d| {
        if (!valid(d)) continue;
        const width = @min(original.x + original.width, d.x + d.width) - @max(original.x, d.x);
        if (width >= @min(64, original.width) and original.y >= d.y and
            original.y + @min(24, original.height) <= d.y + d.height) return original;
        const x = @max(d.x, @min(original.x, d.x + d.width - original.width));
        const y = @max(d.y, @min(original.y, d.y + d.height - original.height));
        const delta = @abs(original.x - x) + @abs(original.y - y);
        if (delta < distance) {
            distance = delta;
            best.x = x;
            best.y = y;
        }
    }
    return best;
}

const screen: Frame = .{ .x = 0, .y = 0, .width = 1000, .height = 800 };
const window: Frame = .{ .x = 50, .y = 20, .width = 500, .height = 300 };

test "parking rejects a surrounded home and clamp sweep through a staggered neighbor" {
    const left: Frame = .{ .x = -1000, .y = 0, .width = 1000, .height = 800 };
    const right: Frame = .{ .x = 1000, .y = 0, .width = 1000, .height = 800 };
    const below: Frame = .{ .x = 0, .y = 800, .width = 1000, .height = 800 };
    try std.testing.expect(plan(window, 1, &.{ left, screen, right, below }) == null);
    const staggered: Frame = .{ .x = 1000, .y = 400, .width = 1000, .height = 390 };
    const strip = plan(window, 0, &.{ screen, left, staggered }).?;
    try std.testing.expectEqual(999, strip.x);
    try std.testing.expectEqual(100, strip.y);
    const corner = plan(window, 0, &.{ screen, staggered }).?;
    try std.testing.expectEqual(-499, corner.x);
    try std.testing.expectEqual(799, corner.y);
    try std.testing.expectEqual(500, plan(window, 0, &.{ screen, below }).?.y);
}

test "parking readback permits vertical clamp but no extra horizontal exposure" {
    var actual = plan(window, 0, &.{screen}).?;
    actual.y = 500;
    try std.testing.expect(safe(actual, 0, &.{screen}));
    actual.x -= 0.01;
    try std.testing.expect(!safe(actual, 0, &.{screen}));
    actual.x = std.math.nan(f64);
    try std.testing.expect(!safe(actual, 0, &.{screen}));
    try std.testing.expect(plan(window, 0, &.{}) == null);
}

test "parking reachability preserves straddling but rescues a sliver or lost title bar" {
    var f = window;
    f.x = -200;
    try std.testing.expectEqual(f, reachable(f, &.{screen}));
    f.x = -499;
    try std.testing.expectEqual(0, reachable(f, &.{screen}).x);
    f.y = -1000;
    f.width = 2000;
    const result = reachable(f, &.{screen});
    try std.testing.expectEqual(0, result.y);
    try std.testing.expectEqual(f.width, result.width);
}

test "parking randomized topologies preserve size and never expose foreign area" {
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    for (0..3000) |_| {
        var displays: [5]Frame = undefined;
        for (&displays) |*d| d.* = .{
            .x = @floatFromInt(random.intRangeAtMost(i32, -2000, 2000)),
            .y = @floatFromInt(random.intRangeAtMost(i32, -2000, 2000)),
            .width = @floatFromInt(random.intRangeAtMost(u16, 300, 2000)),
            .height = @floatFromInt(random.intRangeAtMost(u16, 300, 2000)),
        };
        const home = random.intRangeAtMost(usize, 0, displays.len - 1);
        const f = plan(window, home, &displays) orelse continue;
        try std.testing.expect(window.sizeApproxEqual(f, 0));
        try std.testing.expect(safe(f, home, &displays));
        for (displays, 0..) |d, i| {
            const w = @min(f.x + f.width, d.x + d.width) - @max(f.x, d.x);
            const h = @min(f.y + f.height, d.y + d.height) - @max(f.y, d.y);
            try std.testing.expect(if (i == home) w == 1 and h > 0 else w <= 0 or h <= 0);
        }
    }
}

test {
    std.testing.refAllDecls(Journal);
}
