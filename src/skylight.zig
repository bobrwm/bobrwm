//! SkyLight window operations and read-only observation of physical Spaces.

const std = @import("std");
const cg_extra = @import("cg_extra");
const c = @import("c");
const trace = @import("trace.zig");
const log = std.log.scoped(.skylight);

const CFArrayRef = *const anyopaque;
const CFDictionaryRef = *const anyopaque;
const CFStringRef = *const anyopaque;

const CopyManagedDisplaySpacesFn = *const fn (c_int) callconv(.c) ?CFArrayRef;
const CopySpacesForWindowsFn = *const fn (c_int, c_int, CFArrayRef) callconv(.c) ?CFArrayRef;
const FindWindowAndOwnerFn = *const fn (
    c_int,
    c_int,
    c_int,
    c_int,
    *c.CGPoint,
    *c.CGPoint,
    *u32,
    *c_int,
) callconv(.c) c_int;

var g_macos_major_version: ?u32 = null;

pub const CGRect = extern struct {
    origin: CGPoint,
    size: CGSize,
};

pub const CGPoint = extern struct {
    x: f64,
    y: f64,
};

pub const CGSize = extern struct {
    width: f64,
    height: f64,
};

pub const ProcessSerialNumber = extern struct {
    high: u32,
    low: u32,
};

pub const SetFrontProcessFn = *const fn (*ProcessSerialNumber, u32, u32) callconv(.c) c_int;
pub const PostEventRecordFn = *const fn (*ProcessSerialNumber, [*]u8) callconv(.c) c_int;

pub const TransactionRef = *anyopaque;
// Verified against macOS 27.2.1 ARM64 SkyLight: transaction setters and
// SLSTransactionCommit return void (leaving unrelated bytes in w0).
pub const TransactionCreateFn = *const fn (c_int) callconv(.c) ?TransactionRef;
pub const TransactionCommitFn = *const fn (TransactionRef, c_int) callconv(.c) void;
pub const TransactionMoveWindowFn = *const fn (TransactionRef, u32, CGPoint) callconv(.c) void;
pub const TransactionOrderWindowFn = *const fn (TransactionRef, u32, c_int, u32) callconv(.c) void;

pub const TransactionOps = struct {
    mainConnectionID: *const fn () callconv(.c) c_int,
    transactionCreate: TransactionCreateFn,
    transactionCommit: TransactionCommitFn,
    transactionMoveWindow: TransactionMoveWindowFn,
    transactionOrderWindow: TransactionOrderWindowFn,
};

pub const SkyLight = struct {
    mainConnectionID: *const fn () callconv(.c) c_int,
    getWindowBounds: *const fn (c_int, u32, *CGRect) callconv(.c) c_int,
    findWindowAndOwner: ?FindWindowAndOwnerFn,
    /// Private focus-activation symbols (yabai's path). Optional: if either is
    /// missing the caller falls back to Cocoa activation.
    setFrontProcessWithOptions: ?SetFrontProcessFn,
    postEventRecordTo: ?PostEventRecordFn,
    copyManagedDisplaySpaces: ?CopyManagedDisplaySpacesFn,
    copySpacesForWindows: ?CopySpacesForWindowsFn,
    transactionCreate: ?TransactionCreateFn,
    transactionCommit: ?TransactionCommitFn,
    transactionMoveWindow: ?TransactionMoveWindowFn,
    transactionOrderWindow: ?TransactionOrderWindowFn,

    pub fn init() ?SkyLight {
        var lib = std.DynLib.open("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight") catch {
            log.err("failed to load SkyLight.framework", .{});
            return null;
        };

        const conn_id = lib.lookup(
            *const fn () callconv(.c) c_int,
            "SLSMainConnectionID",
        ) orelse {
            log.err("failed to resolve SLSMainConnectionID", .{});
            lib.close();
            return null;
        };

        const get_bounds = lib.lookup(
            *const fn (c_int, u32, *CGRect) callconv(.c) c_int,
            "SLSGetWindowBounds",
        ) orelse {
            log.err("failed to resolve SLSGetWindowBounds", .{});
            lib.close();
            return null;
        };

        const set_front = lib.lookup(SetFrontProcessFn, "SLPSSetFrontProcessWithOptions");
        const post_event = lib.lookup(PostEventRecordFn, "SLPSPostEventRecordTo");
        if (set_front == null or post_event == null) {
            log.warn("SkyLight focus-activation symbols unavailable; using Cocoa activation fallback", .{});
        }

        const copy_managed_display_spaces = lib.lookup(CopyManagedDisplaySpacesFn, "SLSCopyManagedDisplaySpaces");
        const copy_spaces_for_windows = lib.lookup(CopySpacesForWindowsFn, "SLSCopySpacesForWindows");

        log.info("SkyLight.framework loaded", .{});

        return .{
            .mainConnectionID = conn_id,
            .getWindowBounds = get_bounds,
            .findWindowAndOwner = lib.lookup(FindWindowAndOwnerFn, "SLSFindWindowAndOwner"),
            .setFrontProcessWithOptions = set_front,
            .postEventRecordTo = post_event,
            .copyManagedDisplaySpaces = copy_managed_display_spaces,
            .copySpacesForWindows = copy_spaces_for_windows,
            .transactionCreate = lib.lookup(TransactionCreateFn, "SLSTransactionCreate"),
            .transactionCommit = lib.lookup(TransactionCommitFn, "SLSTransactionCommit"),
            .transactionMoveWindow = lib.lookup(TransactionMoveWindowFn, "SLSTransactionMoveWindowWithGroup"),
            .transactionOrderWindow = lib.lookup(TransactionOrderWindowFn, "SLSTransactionOrderWindow"),
        };
    }

    pub fn supportsWindowHitTesting(self: *const SkyLight) bool {
        return self.findWindowAndOwner != null;
    }

    /// Return the resolved `SLSTransaction*` function table for batching
    /// owned-window moves and ordering, or null if any symbol is unavailable.
    pub fn transactionOps(self: *const SkyLight) ?TransactionOps {
        return .{
            .mainConnectionID = self.mainConnectionID,
            .transactionCreate = self.transactionCreate orelse return null,
            .transactionCommit = self.transactionCommit orelse return null,
            .transactionMoveWindow = self.transactionMoveWindow orelse return null,
            .transactionOrderWindow = self.transactionOrderWindow orelse return null,
        };
    }

    /// Return the frontmost WindowServer window at a global screen point.
    /// BobrWM-owned overlay panels are skipped so dimming and drag previews do
    /// not hide the managed window beneath them from pointer hit-testing.
    pub fn windowAtPoint(self: *const SkyLight, point: c.CGPoint) ?u32 {
        const find = self.findWindowAndOwner orelse return null;
        const connection_id = self.mainConnectionID();
        var screen_point = point;
        var window_point: c.CGPoint = undefined;
        var window_id: u32 = 0;
        var owner_connection_id: c_int = 0;

        trace.countSkylight();
        if (find(
            connection_id,
            0,
            1,
            0,
            &screen_point,
            &window_point,
            &window_id,
            &owner_connection_id,
        ) != 0 or window_id == 0) return null;

        if (owner_connection_id == connection_id) {
            trace.countSkylight();
            if (find(
                connection_id,
                @bitCast(window_id),
                -1,
                0,
                &screen_point,
                &window_point,
                &window_id,
                &owner_connection_id,
            ) != 0 or window_id == 0) return null;
        }
        return window_id;
    }

    /// Copy the native Space topology for reuse across one reconciliation pass.
    pub fn nativeSpaceTopology(self: *const SkyLight) ?NativeSpaceTopology {
        const copy_spaces = self.copyManagedDisplaySpaces orelse return null;
        trace.countSkylight();
        const displays = copy_spaces(self.mainConnectionID()) orelse return null;
        return NativeSpaceTopology.init(displays) orelse {
            c.CFRelease(displays);
            return null;
        };
    }

    /// Return the unique ordinary native Space containing a window.
    pub fn nativeSpaceIdForWindow(self: *const SkyLight, wid: u32, display_id: u32) ?u64 {
        var topology = self.nativeSpaceTopology() orelse return null;
        defer topology.deinit();
        return topology.spaceIdForWindow(self, wid, display_id);
    }
};

/// Owned native Space topology snapshot.
pub const NativeSpaceTopology = struct {
    displays: CFArrayRef,
    keys: NativeSpaceKeys,

    fn init(displays: CFArrayRef) ?NativeSpaceTopology {
        const keys = NativeSpaceKeys.init() orelse return null;
        return .{ .displays = displays, .keys = keys };
    }

    /// Release the copied topology and its lookup keys.
    pub fn deinit(self: *NativeSpaceTopology) void {
        self.keys.deinit();
        c.CFRelease(self.displays);
        self.* = undefined;
    }

    /// Return the current native Space ID.
    pub fn currentSpaceId(self: *const NativeSpaceTopology, display_id: u32) ?u64 {
        const display = self.managedDisplayInfo(display_id) orelse return null;
        const current_space: CFDictionaryRef = @ptrCast(c.CFDictionaryGetValue(@ptrCast(display), self.keys.current_space) orelse return null);
        return spaceId(current_space, self.keys.id);
    }

    /// Fullscreen Spaces are not desktops where BobrWM can tile windows.
    pub fn currentSpaceIsOrdinary(self: *const NativeSpaceTopology, display_id: u32) ?bool {
        const display = self.managedDisplayInfo(display_id) orelse return null;
        const current_space: CFDictionaryRef = @ptrCast(c.CFDictionaryGetValue(@ptrCast(display), self.keys.current_space) orelse return null);
        const type_ref = c.CFDictionaryGetValue(@ptrCast(current_space), self.keys.space_type) orelse return null;
        var space_type: i32 = -1;
        if (c.CFNumberGetValue(@ptrCast(type_ref), c.kCFNumberSInt32Type, &space_type) == 0) return null;
        return space_type == 0;
    }

    /// Return the unique ordinary native Space containing a window.
    pub fn spaceIdForWindow(
        self: *const NativeSpaceTopology,
        sky: *const SkyLight,
        wid: u32,
        display_id: u32,
    ) ?u64 {
        const copy_window_spaces = sky.copySpacesForWindows orelse return null;
        const number = c.CFNumberCreate(null, c.kCFNumberSInt32Type, &wid) orelse return null;
        defer c.CFRelease(number);
        var values = [_]?*const anyopaque{number};
        const windows = c.CFArrayCreate(null, &values, 1, &c.kCFTypeArrayCallBacks) orelse return null;
        defer c.CFRelease(windows);
        const window_spaces = copy_window_spaces(sky.mainConnectionID(), 0x7, windows) orelse return null;
        defer c.CFRelease(window_spaces);

        const display = self.managedDisplayInfo(display_id) orelse return null;
        const spaces = self.spacesForDisplay(display) orelse return null;
        return spaceIdForWindowSpaces(window_spaces, spaces, self.keys.id, self.keys.space_type);
    }

    fn managedDisplayInfo(self: *const NativeSpaceTopology, display_id: u32) ?CFDictionaryRef {
        return managedDisplay(self.displays, display_id, self.keys.display);
    }

    fn spacesForDisplay(self: *const NativeSpaceTopology, display: CFDictionaryRef) ?CFArrayRef {
        return @ptrCast(c.CFDictionaryGetValue(@ptrCast(display), self.keys.spaces) orelse return null);
    }
};

const NativeSpaceKeys = struct {
    display: CFStringRef,
    spaces: CFStringRef,
    current_space: CFStringRef,
    id: CFStringRef,
    space_type: CFStringRef,

    fn init() ?NativeSpaceKeys {
        const names = [_][*:0]const u8{ "Display Identifier", "Spaces", "Current Space", "id64", "type" };
        var refs: [names.len]CFStringRef = undefined;
        for (names, 0..) |name, index| {
            refs[index] = cfString(name) orelse {
                var created_count = index;
                while (created_count > 0) : (created_count -= 1) c.CFRelease(refs[created_count - 1]);
                return null;
            };
        }
        return .{
            .display = refs[0],
            .spaces = refs[1],
            .current_space = refs[2],
            .id = refs[3],
            .space_type = refs[4],
        };
    }

    fn deinit(self: *NativeSpaceKeys) void {
        const refs = [_]CFStringRef{ self.space_type, self.id, self.current_space, self.spaces, self.display };
        for (refs) |ref| c.CFRelease(ref);
        self.* = undefined;
    }
};

fn cfString(value: [*:0]const u8) ?CFStringRef {
    return c.CFStringCreateWithCString(null, value, c.kCFStringEncodingUTF8);
}

fn managedDisplay(displays: CFArrayRef, display_id: u32, display_key: CFStringRef) ?CFDictionaryRef {
    const display_uuid = cg_extra.CGDisplayCreateUUIDFromDisplayID(display_id) orelse return null;
    defer c.CFRelease(display_uuid);
    const display_name = c.CFUUIDCreateString(null, display_uuid) orelse return null;
    defer c.CFRelease(display_name);

    const count = c.CFArrayGetCount(@ptrCast(displays));
    for (0..@intCast(count)) |index| {
        const display: CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(@ptrCast(displays), @intCast(index)) orelse continue);
        const identifier = c.CFDictionaryGetValue(@ptrCast(display), display_key) orelse continue;
        if (c.CFEqual(identifier, display_name) != 0) return display;
    }
    return null;
}

fn spaceId(space: CFDictionaryRef, id_key: CFStringRef) ?u64 {
    const id_ref = c.CFDictionaryGetValue(@ptrCast(space), id_key) orelse return null;
    var sid: i64 = 0;
    if (c.CFNumberGetValue(@ptrCast(id_ref), c.kCFNumberSInt64Type, &sid) == 0 or sid <= 0) return null;
    return @intCast(sid);
}

fn spaceIdForWindowSpaces(
    window_spaces: CFArrayRef,
    display_spaces: CFArrayRef,
    id_key: CFStringRef,
    type_key: CFStringRef,
) ?u64 {
    var matched_space_id: ?u64 = null;
    const count = c.CFArrayGetCount(@ptrCast(window_spaces));
    for (0..@intCast(count)) |index| {
        const space = c.CFArrayGetValueAtIndex(@ptrCast(window_spaces), @intCast(index)) orelse continue;
        var sid: i64 = 0;
        if (c.CFNumberGetValue(@ptrCast(space), c.kCFNumberSInt64Type, &sid) == 0 or sid <= 0) continue;

        const space_id: u64 = @intCast(sid);
        if (!isOrdinarySpaceId(display_spaces, space_id, id_key, type_key)) continue;
        if (matched_space_id) |matched| {
            if (matched != space_id) return null;
        } else {
            matched_space_id = space_id;
        }
    }
    return matched_space_id;
}

fn isOrdinarySpaceId(
    spaces: CFArrayRef,
    target_sid: u64,
    id_key: CFStringRef,
    type_key: CFStringRef,
) bool {
    const count = c.CFArrayGetCount(@ptrCast(spaces));
    for (0..@intCast(count)) |index| {
        const space: CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(@ptrCast(spaces), @intCast(index)) orelse continue);
        const type_ref = c.CFDictionaryGetValue(@ptrCast(space), type_key) orelse continue;
        var space_type: i32 = -1;
        if (c.CFNumberGetValue(@ptrCast(type_ref), c.kCFNumberSInt32Type, &space_type) == 0 or space_type != 0) continue;

        const candidate_space_id = spaceId(space, id_key) orelse continue;
        if (candidate_space_id == target_sid) return true;
    }
    return false;
}

pub fn macOSMajorVersion() u32 {
    if (g_macos_major_version) |major| return major;

    var version: [32]u8 = @splat(0);
    var version_length = version.len;
    if (cg_extra.sysctlbyname("kern.osproductversion", @ptrCast(&version), &version_length, null, 0) != 0) {
        g_macos_major_version = 0;
        return 0;
    }

    var major: u32 = 0;
    for (version[0..@min(version_length, version.len)]) |byte| {
        if (byte < '0' or byte > '9') break;
        major = major * 10 + byte - '0';
    }

    g_macos_major_version = major;
    return major;
}

pub fn cursorLocation() ?c.CGPoint {
    const cursor_event = cg_extra.CGEventCreate(null) orelse return null;
    defer c.CFRelease(cursor_event);
    return cg_extra.CGEventGetLocation(cursor_event);
}
