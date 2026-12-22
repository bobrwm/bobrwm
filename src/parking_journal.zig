//! Single-writer recovery snapshot. Save a whole batch before dispatching AX.

const std = @import("std");
const osutil = @import("osutil.zig");
const capacity = @import("state/window_catalog.zig").max_managed_windows;
const Frame = @import("window.zig").Window.Frame;

pub const Entry = struct {
    wid: u32,
    pid: i32,
    start_us: u64,
    original: Frame,
    parked: Frame,

    /// The caller must independently check the window's current owner PID.
    pub fn matchesProcess(self: Entry) bool {
        if (self.pid <= 0) return false;
        const start = osutil.processStartTimeUs(self.pid) catch return false;
        return start == self.start_us;
    }

    /// A crash can precede readback. Allow the upward AX clamp from a
    /// bottom corner to a bottom-aligned strip, not an arbitrary edge.
    pub fn matchesFootprint(self: Entry, actual: Frame) bool {
        return validFrame(actual) and actual.sizeApproxEqual(self.parked, Frame.tolerance) and
            @abs(actual.x - self.parked.x) <= Frame.tolerance and
            actual.y <= self.parked.y + Frame.tolerance and
            actual.y >= self.parked.y - self.parked.height + 1 - Frame.tolerance;
    }

    fn valid(self: Entry) bool {
        return self.wid != 0 and self.pid > 0 and self.start_us != 0 and
            validFrame(self.original) and validFrame(self.parked);
    }
};

/// Refuse to journal a move that cannot later be attributed to this process.
pub fn entryFor(wid: u32, pid: i32, original: Frame, parked: Frame) ?Entry {
    if (pid <= 0) return null;
    const start = osutil.processStartTimeUs(pid) catch return null;
    const entry: Entry = .{ .wid = wid, .pid = pid, .start_us = start orelse return null, .original = original, .parked = parked };
    return if (entry.valid()) entry else null;
}

/// Neither geometry planning nor recovery can trust malformed observations.
pub fn validFrame(f: Frame) bool {
    return f.width >= 1 and f.height >= 1 and std.math.isFinite(f.x) and std.math.isFinite(f.y) and
        std.math.isFinite(f.x + f.width) and std.math.isFinite(f.y + f.height);
}

const Snapshot = struct { version: u32, entries: []const Entry };
// The main-thread writer never overlaps a load or another save. Bound output
// by the same limit as recovery so we never publish an unreadable journal.
var snapshot_buffer: [1024 * 1024]u8 = undefined;

pub const Journal = struct {
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    dirty: bool = false,

    /// Only a missing file counts as empty. On error keep the previous
    /// in-memory snapshot; do not overwrite the unresolved recovery file.
    pub fn load(self: *Journal) !void {
        var buf: [std.c.PATH_MAX]u8 = undefined;
        try self.loadFrom(try path(&buf));
    }

    /// Even an empty snapshot replaces the old one atomically.
    pub fn flush(self: *Journal) !void {
        if (self.dirty) try self.save();
    }

    fn save(self: *Journal) !void {
        var buf: [std.c.PATH_MAX]u8 = undefined;
        try self.saveTo(try path(&buf));
        self.dirty = false;
    }

    fn append(self: *Journal, entry: Entry) !void {
        if (!entry.valid()) return error.InvalidEntry;
        if (self.len == capacity) return error.JournalFull;
        self.entries[self.len] = entry;
        self.len += 1;
    }

    /// Forget in memory only; the caller decides when restoration is settled.
    pub fn remove(self: *Journal, wid: u32) void {
        const i = self.index(wid) orelse return;
        self.len -= 1;
        self.entries[i] = self.entries[self.len];
        self.dirty = true;
    }

    /// AppKit transfers the parked frame to the next tab without an AX write.
    pub fn replaceId(self: *Journal, wid: u32, successor: u32) void {
        std.debug.assert(successor != 0 and self.index(successor) == null);
        self.entries[self.index(wid).?].wid = successor;
        self.dirty = true;
    }

    pub fn begin(self: *Journal) Batch {
        return .{ .journal = self, .initial_len = self.len };
    }

    /// A parking pass visits each active ID once. New entries live in the
    /// unused tail; only changed footprints need undo storage until save.
    pub const Batch = struct {
        journal: *Journal,
        initial_len: usize,
        undo: [capacity]struct { slot: usize, parked: Frame } = undefined,
        count: usize = 0,

        pub fn stage(self: *Batch, entry: Entry) !void {
            const j = self.journal;
            if (j.index(entry.wid)) |i| {
                const old = &j.entries[i];
                std.debug.assert(i < self.initial_len and old.pid == entry.pid and std.meta.eql(old.original, entry.original));
                if (old.start_us != entry.start_us) return error.StaleWindow;
                if (std.meta.eql(old.parked, entry.parked)) return;
                self.undo[self.count] = .{ .slot = i, .parked = old.parked };
                self.count += 1;
                old.parked = entry.parked;
            } else try j.append(entry);
        }

        /// Only staged writes require a synchronous save before AX dispatch.
        /// Unrelated removals can wait until the end of reconciliation.
        pub fn commit(self: *const Batch) !void {
            if (self.journal.len != self.initial_len or self.count != 0) try self.journal.save();
        }

        pub fn rollback(self: *Batch) void {
            self.journal.len = self.initial_len;
            for (self.undo[0..self.count]) |change| self.journal.entries[change.slot].parked = change.parked;
        }
    };

    /// Return a copy so a subsequent mutation cannot invalidate it.
    pub fn get(self: *const Journal, wid: u32) ?Entry {
        return self.entries[self.index(wid) orelse return null];
    }

    /// Borrowed until any mutation; removal does not preserve order.
    pub fn slice(self: *const Journal) []const Entry {
        return self.entries[0..self.len];
    }

    fn index(self: *const Journal, wid: u32) ?usize {
        for (self.slice(), 0..) |entry, i| if (entry.wid == wid) return i;
        return null;
    }

    fn path(buf: []u8) ![:0]const u8 {
        if (osutil.getenv("XDG_STATE_HOME")) |dir| {
            if (std.fs.path.isAbsolute(dir)) return std.fmt.bufPrintSentinel(buf, "{s}/bobrwm/parking.json", .{dir}, 0);
        }
        const home = osutil.getenv("HOME") orelse return error.MissingHome;
        if (!std.fs.path.isAbsolute(home)) return error.MissingHome;
        return std.fmt.bufPrintSentinel(buf, "{s}/.local/state/bobrwm/parking.json", .{home}, 0);
    }

    fn loadFrom(self: *Journal, file: [:0]const u8) !void {
        var stat: std.c.Stat = undefined;
        switch (std.c.errno(std.c.stat(file.ptr, &stat))) {
            .SUCCESS => {},
            .NOENT => {
                self.* = .{};
                return;
            },
            else => return error.ReadJournalFailed,
        }
        const allocator = std.heap.c_allocator;
        const bytes = osutil.readFileAlloc(allocator, file, snapshot_buffer.len) orelse return error.ReadJournalFailed;
        defer allocator.free(bytes);
        const parsed = try std.json.parseFromSlice(Snapshot, allocator, bytes, .{});
        defer parsed.deinit();
        if (parsed.value.version != 1) return error.UnsupportedJournalVersion;
        var next: Journal = .{};
        for (parsed.value.entries) |entry| {
            if (next.index(entry.wid) != null) return error.DuplicateWindow;
            try next.append(entry);
        }
        self.* = next;
    }

    fn saveTo(self: *const Journal, file: [:0]const u8) !void {
        var paths: [std.c.PATH_MAX * 3]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&paths);
        const allocator = scratch.allocator();
        const snapshot: Snapshot = .{ .version = 1, .entries = self.slice() };
        var writer = std.Io.Writer.fixed(&snapshot_buffer);
        try std.json.Stringify.value(snapshot, .{}, &writer);
        if (!osutil.makePath(allocator, std.fs.path.dirname(file).?) or
            !osutil.writeFileAtomically(allocator, file, writer.buffered())) return error.WriteJournalFailed;
    }
};

test "parking journal round trip, explicit batch boundaries and failed load" {
    var buf: [128]u8 = undefined;
    const pid = std.c.getpid();
    const file = try std.fmt.bufPrintSentinel(&buf, "/tmp/bobrwm-parking-{d}-{d}.json", .{ pid, osutil.nanoTimestamp() }, 0);
    defer osutil.deleteFile(file.ptr);
    const original: Frame = .{ .x = -900.5, .y = 30, .width = 500, .height = 300 };
    var parked: Frame = .{ .x = -1, .y = 799, .width = 500, .height = 300 };
    var entry = entryFor(11, pid, original, parked).?;
    try std.testing.expect(entry.matchesProcess());
    parked.y = 500;
    try std.testing.expect(entry.matchesFootprint(parked));
    parked.y = 100;
    try std.testing.expect(!entry.matchesFootprint(parked));
    var journal: Journal = .{};
    try journal.loadFrom(file);
    try journal.append(entry);
    var batch = journal.begin();
    entry.parked.x += 100;
    try batch.stage(entry);
    entry.wid = 12;
    try batch.stage(entry);
    try std.testing.expectEqual(entry.parked, journal.get(11).?.parked);
    batch.rollback();
    try std.testing.expectEqual(-1, journal.get(11).?.parked.x);
    try std.testing.expect(journal.get(12) == null);
    try journal.append(entry);
    journal.replaceId(12, 13);
    try std.testing.expect(journal.get(12) == null);
    try std.testing.expectEqual(entry.parked, journal.get(13).?.parked);
    try std.testing.expectEqual(original, journal.get(13).?.original);
    try journal.saveTo(file);
    journal.remove(11);
    entry.start_us += 1;
    try std.testing.expect(!entry.matchesProcess());
    try std.testing.expectEqual(1, journal.slice().len);
    try journal.loadFrom(file);
    try std.testing.expectEqual(2, journal.slice().len);
    try std.testing.expectEqual(original, journal.get(11).?.original);
    try std.testing.expect(journal.get(13).?.matchesProcess());
    try std.testing.expect(osutil.writeFile(file.ptr, "{\"version\":2,\"entries\":[]}"));
    try std.testing.expectError(error.UnsupportedJournalVersion, journal.loadFrom(file));
    try std.testing.expectEqual(2, journal.slice().len);
    journal.remove(11);
    journal.remove(13);
    try journal.saveTo(file);
    try journal.append(entry);
    try journal.loadFrom(file);
    try std.testing.expectEqual(0, journal.slice().len);
}
