//! Workspace placement has its own lifetime: a park is never layout geometry.

const Self = @This();
const std = @import("std");
const writer = @import("ax_writer.zig");
const parking = @import("parking.zig");
const state = @import("state.zig");
const Frame = @import("window.zig").Window.Frame;
const log = std.log.scoped(.visibility);

const Placement = struct {
    wid: u32,
    target: Frame,
    hide: bool,
    attempts: u8 = 0,
    check_after: u64 = 0,
    confirmed: bool = false,
    settling: bool = false,
};

journal: parking.Journal = .{},
placements: [state.max_managed_windows]Placement = undefined,
count: usize = 0,

pub fn remove(self: *Self, wid: u32) void {
    self.suspendPlacement(wid);
    self.journal.remove(wid);
}

/// The successor inherits the recovery frame, never the old AX confirmation.
pub fn replaceTab(self: *Self, old: u32, successor: u32) void {
    self.suspendPlacement(old);
    self.journal.replaceId(old, successor);
}

/// Minimized windows and background tabs cannot answer placement checks.
pub fn suspendPlacement(self: *Self, wid: u32) void {
    if (self.find(wid)) |p| {
        self.count -= 1;
        p.* = self.placements[self.count];
    }
}

pub fn pending(self: *const Self) bool {
    for (self.placements[0..self.count]) |p| if (!p.confirmed and p.attempts <= 2) return true;
    return false;
}

pub const Result = enum { waiting, parked, restored, failed };

/// Grid snapping or minimum sizes are layout concerns. Once the title bar is
/// reachable again on its home display, layout can negotiate the final size.
pub fn reachable(actual: Frame, home: Frame) bool {
    const overlap = @min(actual.x + actual.width, home.x + home.width) - @max(actual.x, home.x);
    return overlap >= @min(64, actual.width) and actual.y >= home.y and
        actual.y + @min(24, actual.height) <= home.y + home.height;
}

/// Decide before querying WindowServer. Reversals must bypass the previous
/// write's delay: both writes serialize on the same app lane.
pub fn begin(self: *Self, wid: u32, target: Frame, hide: bool, now: u64) ?*Placement {
    const p = self.intent(wid, target, hide);
    if (p.attempts > 0 and (now < p.check_after or writer.busy(wid))) return null;
    return p;
}

pub fn reconcile(p: *Placement, entry: parking.Entry, actual: Frame, home: usize, displays: []const Frame, now: u64) Result {
    std.debug.assert(p.wid == entry.wid);
    const hide = p.hide;
    const target = p.target;
    if (p.attempts > 0) {
        const matches = if (hide) entry.matchesFootprint(actual) and parking.safe(actual, home, displays) else reachable(actual, displays[home]);
        if (matches) {
            if (p.confirmed) return .parked;
            if (p.settling) return .restored;
            if (writer.readFrame(entry.pid, entry.wid)) |ax| {
                if (ax.approxEqual(actual, 1) and (!hide or parking.safe(ax, home, displays))) {
                    if (!hide) {
                        // A late compositor commit can follow the AX reply.
                        p.settling = true;
                        p.check_after = now +| 75;
                        return .waiting;
                    }
                    p.confirmed = true;
                    p.attempts = 1;
                    return .parked;
                }
            }
        }
        if (p.attempts > 2) p.attempts = 0;
        if (p.attempts == 2) {
            p.attempts += 1;
            p.check_after = now +| 2000;
            log.warn("workspace placement failed wid={d} hide={} target={any} actual={any}", .{ entry.wid, hide, target, actual });
            return .failed;
        }
    }
    p.confirmed = false;
    p.settling = false;
    p.attempts += 1;
    p.check_after = now +| 75;
    if (!writer.place(entry.pid, entry.wid, target, hide)) return .failed;
    return .waiting;
}

fn intent(self: *Self, wid: u32, target: Frame, hide: bool) *Placement {
    const next: Placement = .{ .wid = wid, .hide = hide, .target = target };
    if (self.find(wid)) |p| {
        if (p.hide != hide or !std.meta.eql(target, p.target)) p.* = next;
        return p;
    }
    std.debug.assert(self.count < self.placements.len);
    const p = &self.placements[self.count];
    p.* = next;
    self.count += 1;
    return p;
}

fn find(self: *Self, wid: u32) ?*Placement {
    for (self.placements[0..self.count]) |*p| if (p.wid == wid) return p;
    return null;
}

test "A B A never reuses an old placement confirmation" {
    var self: Self = .{};
    const frame: Frame = .{ .x = 100, .y = 100, .width = 200, .height = 300 };
    self.intent(1, frame, false).confirmed = true;
    self.intent(2, frame, true).confirmed = true;
    const park = self.begin(1, frame, true, 0).?;
    park.attempts = 1;
    park.check_after = 75;
    try std.testing.expect(self.begin(1, frame, true, 74) == null);
    const reveal = self.begin(1, frame, false, 74).?;
    try std.testing.expect(!reveal.confirmed and reveal.attempts == 0);
    self.remove(1);
    try std.testing.expect(self.find(2).?.confirmed);
}

test "a grid-snapped restore releases layout but the parked strip does not" {
    const home: Frame = .{ .x = -1000, .y = 0, .width = 1000, .height = 800 };
    var actual: Frame = .{ .x = -995, .y = 39, .width = 997, .height = 754 };
    try std.testing.expect(reachable(actual, home));
    actual.x = -1;
    try std.testing.expect(!reachable(actual, home));
}
