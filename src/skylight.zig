const std = @import("std");
const cg_extra = @import("cg_extra");
const c = @import("c");
const objc = @import("objc");
const native_gesture = @import("native_gesture.zig");
const trace = @import("trace.zig");
const log = std.log.scoped(.skylight);

const CFArrayRef = *const anyopaque;
const CFDictionaryRef = *const anyopaque;
const CFStringRef = *const anyopaque;

const CopyManagedDisplaySpacesFn = *const fn (c_int) callconv(.c) ?CFArrayRef;
const CopySpacesForWindowsFn = *const fn (c_int, c_int, CFArrayRef) callconv(.c) ?CFArrayRef;
const MoveWindowsToManagedSpaceFn = *const fn (c_int, CFArrayRef, u64) callconv(.c) void;
const PerformBridgedMoveFn = *const fn (?*anyopaque) callconv(.c) i64;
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

const DockSwipeDirection = native_gesture.Direction;
const DockSwipePhase = native_gesture.Phase;
const ManagedDisplayIsAnimatingFn = *const fn (c_int, c.CFStringRef) callconv(.c) bool;
const GetSpaceManagementModeFn = *const fn (c_int) callconv(.c) c_int;

const NativeSpaceSwitchPlan = struct {
    direction: DockSwipeDirection,
    steps: u8,
};

const dock_swipe_velocity: f64 = 2000.0;
const dock_swipe_progress: f64 = 1.401298464324817e-45;
const dock_swipe_modern_progress: f64 = 0.000016;
const serialized_event_capacity: usize = 4096;
const native_window_batch_capacity: usize = 256;
const hidden_space_batch_capacity: usize = 8;
pub const space_query_window_capacity: usize = 1024;

/// Identifies our synthetic gestures without relying on event arrival order.
pub const dock_swipe_event_marker: i64 = 0x424f425253574950;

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
pub const AppUnresponsiveStatusFn = *const fn (c_int, *const ProcessSerialNumber, ?*f64, *u32) callconv(.c) c_int;
pub const WindowQueryWindowsFn = *const fn (c_int, CFArrayRef, usize) callconv(.c) ?*const anyopaque;
pub const WindowQueryResultCopyWindowsFn = *const fn (*const anyopaque) callconv(.c) ?*const anyopaque;
pub const WindowIteratorAdvanceFn = *const fn (*const anyopaque) callconv(.c) bool;
pub const WindowIteratorGetWindowIdFn = *const fn (*const anyopaque) callconv(.c) u32;
pub const WindowIteratorGetCornerRadiiFn = *const fn (*const anyopaque, isize) callconv(.c) ?CFArrayRef;

extern "c" fn GetProcessForPID(pid: i32, psn: *ProcessSerialNumber) i32;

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

pub const WindowMove = struct {
    wid: u32,
    x: f64,
    y: f64,
};

/// Scoped WindowServer `SLSTransaction` allowing callers (such as Niri scroll
/// + dimming overlays) to encode moves across multiple subsystems and commit
/// them in one atomic vsync frame.
pub const TransactionScope = struct {
    ref: TransactionRef,
    move_fn: TransactionMoveWindowFn,
    commit_fn: TransactionCommitFn,

    pub fn moveWindow(self: *const TransactionScope, wid: u32, x: f64, y: f64) void {
        self.move_fn(self.ref, wid, .{ .x = x, .y = y });
    }

    pub fn commit(self: *TransactionScope) void {
        self.commit_fn(self.ref, 0);
        c.CFRelease(self.ref);
    }
};

pub const SkyLight = struct {
    mainConnectionID: *const fn () callconv(.c) c_int,
    getWindowBounds: *const fn (c_int, u32, *CGRect) callconv(.c) c_int,
    findWindowAndOwner: ?FindWindowAndOwnerFn,
    /// Private focus-activation symbols (yabai's path). Optional: if either is
    /// missing the caller falls back to Cocoa activation.
    setFrontProcessWithOptions: ?SetFrontProcessFn,
    postEventRecordTo: ?PostEventRecordFn,
    appUnresponsiveStatus: ?AppUnresponsiveStatusFn,
    windowQueryWindows: ?WindowQueryWindowsFn,
    windowQueryResultCopyWindows: ?WindowQueryResultCopyWindowsFn,
    windowIteratorAdvance: ?WindowIteratorAdvanceFn,
    windowIteratorGetWindowId: ?WindowIteratorGetWindowIdFn,
    windowIteratorGetCornerRadii: ?WindowIteratorGetCornerRadiiFn,
    windowIteratorGetResolvedCornerRadii: ?WindowIteratorGetCornerRadiiFn,
    copyManagedDisplaySpaces: ?CopyManagedDisplaySpacesFn,
    managedDisplayIsAnimating: ?ManagedDisplayIsAnimatingFn,
    getSpaceManagementMode: ?GetSpaceManagementModeFn,
    copySpacesForWindows: ?CopySpacesForWindowsFn,
    moveWindowsToManagedSpace: ?MoveWindowsToManagedSpaceFn,
    transactionCreate: ?TransactionCreateFn,
    transactionCommit: ?TransactionCommitFn,
    transactionMoveWindow: ?TransactionMoveWindowFn,
    transactionOrderWindow: ?TransactionOrderWindowFn,
    bridgedSpaceCreateClass: ?objc.Class,
    bridgedSpaceCreateSelectorSupported: bool,
    bridgedSpaceDestroyClass: ?objc.Class,
    bridgedSpaceDestroySelectorSupported: bool,
    bridgedSpaceMoveClass: ?objc.Class,
    bridgedSpaceMoveSelectorSupported: bool,
    bridgedSpaceHideClass: ?objc.Class,
    bridgedSpaceHideSelectorSupported: bool,
    bridgedSpaceShowClass: ?objc.Class,
    bridgedSpaceShowSelectorSupported: bool,
    bridgedSpaceWillSwitchClass: ?objc.Class,
    bridgedSpaceWillSwitchSelectorSupported: bool,
    bridgedSpaceSetCurrentClass: ?objc.Class,
    bridgedSpaceSetCurrentSelectorSupported: bool,
    performBridgedMove: ?PerformBridgedMoveFn,
    bridgedMoveClass: ?objc.Class,
    bridgedMoveSelectorSupported: bool,
    nativeSpacesSupported: bool,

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
        const move_windows_to_managed_space = lib.lookup(MoveWindowsToManagedSpaceFn, "SLSMoveWindowsToManagedSpace");
        const perform_bridged_move = resolveBridgedMove();
        const bridged_space_create_class = objc.getClass("SLSBridgedSpaceCreateOperation");
        const bridged_space_create_selector_supported = supportsPerformWithWMBridgeDelegate(bridged_space_create_class);
        const bridged_space_destroy_class = objc.getClass("SLSBridgedSpaceDestroyOperation");
        const bridged_space_destroy_selector_supported = supportsPerformWithWMBridgeDelegate(bridged_space_destroy_class);
        const bridged_space_move_class = objc.getClass("SLSBridgedMoveManagedSpaceToDisplayIndexOperation");
        const bridged_space_move_selector_supported = supportsPerformWithWMBridgeDelegate(bridged_space_move_class);
        const bridged_space_hide_class = objc.getClass("SLSBridgedHideSpacesOperation");
        const bridged_space_hide_selector_supported = supportsPerformWithWMBridgeDelegate(bridged_space_hide_class);
        const bridged_space_show_class = objc.getClass("SLSBridgedShowSpacesOperation");
        const bridged_space_show_selector_supported = supportsPerformWithWMBridgeDelegate(bridged_space_show_class);
        const bridged_space_will_switch_class = objc.getClass("SLSBridgedWillSwitchSpacesOperation");
        const bridged_space_will_switch_selector_supported = supportsPerformWithWMBridgeDelegate(bridged_space_will_switch_class);
        const bridged_space_set_current_class = objc.getClass("SLSBridgedManagedDisplaySetCurrentSpaceOperation");
        const bridged_space_set_current_selector_supported = supportsPerformWithWMBridgeDelegate(bridged_space_set_current_class);
        const bridged_move_class = objc.getClass("SLSBridgedMoveWindowsToManagedSpaceOperation");
        const bridged_move_selector_supported = supportsPerformWithWMBridgeDelegate(bridged_move_class);
        const native_spaces_supported = copy_managed_display_spaces != null and
            copy_spaces_for_windows != null and
            ((bridged_move_class != null and
                (perform_bridged_move != null or bridged_move_selector_supported)) or
                move_windows_to_managed_space != null);

        log.info("SkyLight.framework loaded", .{});

        return .{
            .mainConnectionID = conn_id,
            .getWindowBounds = get_bounds,
            .findWindowAndOwner = lib.lookup(FindWindowAndOwnerFn, "SLSFindWindowAndOwner"),
            .setFrontProcessWithOptions = set_front,
            .postEventRecordTo = post_event,
            .appUnresponsiveStatus = lib.lookup(AppUnresponsiveStatusFn, "SLSEventAppUnresponsiveStatus"),
            .windowQueryWindows = lib.lookup(WindowQueryWindowsFn, "SLSWindowQueryWindows"),
            .windowQueryResultCopyWindows = lib.lookup(WindowQueryResultCopyWindowsFn, "SLSWindowQueryResultCopyWindows"),
            .windowIteratorAdvance = lib.lookup(WindowIteratorAdvanceFn, "SLSWindowIteratorAdvance"),
            .windowIteratorGetWindowId = lib.lookup(WindowIteratorGetWindowIdFn, "SLSWindowIteratorGetWindowID"),
            .windowIteratorGetCornerRadii = lib.lookup(WindowIteratorGetCornerRadiiFn, "SLSWindowIteratorGetCornerRadii"),
            .windowIteratorGetResolvedCornerRadii = lib.lookup(WindowIteratorGetCornerRadiiFn, "SLSWindowIteratorGetResolvedCornerRadii"),
            .copyManagedDisplaySpaces = copy_managed_display_spaces,
            .managedDisplayIsAnimating = lib.lookup(ManagedDisplayIsAnimatingFn, "SLSManagedDisplayIsAnimating"),
            .getSpaceManagementMode = lib.lookup(GetSpaceManagementModeFn, "SLSGetSpaceManagementMode"),
            .copySpacesForWindows = copy_spaces_for_windows,
            .moveWindowsToManagedSpace = move_windows_to_managed_space,
            .transactionCreate = lib.lookup(TransactionCreateFn, "SLSTransactionCreate"),
            .transactionCommit = lib.lookup(TransactionCommitFn, "SLSTransactionCommit"),
            .transactionMoveWindow = lib.lookup(TransactionMoveWindowFn, "SLSTransactionMoveWindowWithGroup"),
            .transactionOrderWindow = lib.lookup(TransactionOrderWindowFn, "SLSTransactionOrderWindow"),
            .bridgedSpaceCreateClass = bridged_space_create_class,
            .bridgedSpaceCreateSelectorSupported = bridged_space_create_selector_supported,
            .bridgedSpaceDestroyClass = bridged_space_destroy_class,
            .bridgedSpaceDestroySelectorSupported = bridged_space_destroy_selector_supported,
            .bridgedSpaceMoveClass = bridged_space_move_class,
            .bridgedSpaceMoveSelectorSupported = bridged_space_move_selector_supported,
            .bridgedSpaceHideClass = bridged_space_hide_class,
            .bridgedSpaceHideSelectorSupported = bridged_space_hide_selector_supported,
            .bridgedSpaceShowClass = bridged_space_show_class,
            .bridgedSpaceShowSelectorSupported = bridged_space_show_selector_supported,
            .bridgedSpaceWillSwitchClass = bridged_space_will_switch_class,
            .bridgedSpaceWillSwitchSelectorSupported = bridged_space_will_switch_selector_supported,
            .bridgedSpaceSetCurrentClass = bridged_space_set_current_class,
            .bridgedSpaceSetCurrentSelectorSupported = bridged_space_set_current_selector_supported,
            .performBridgedMove = perform_bridged_move,
            .bridgedMoveClass = bridged_move_class,
            .bridgedMoveSelectorSupported = bridged_move_selector_supported,
            .nativeSpacesSupported = native_spaces_supported,
        };
    }

    /// Whether the running session gives each display its own Spaces. The
    /// "Displays have separate Spaces" preference only applies after logging
    /// out, so this can differ from it. Null when the mode is unavailable.
    pub fn displaysHaveSeparateSpaces(self: *const SkyLight) ?bool {
        const get_mode = self.getSpaceManagementMode orelse return null;
        return switch (get_mode(self.mainConnectionID())) {
            0 => false,
            1 => true,
            else => null,
        };
    }

    pub fn supportsNativeSpaces(self: *const SkyLight) bool {
        return self.nativeSpacesSupported;
    }

    pub fn supportsWindowHitTesting(self: *const SkyLight) bool {
        return self.findWindowAndOwner != null;
    }

    /// Ask WindowServer whether `pid` is currently unresponsive (beachballing).
    /// Returns false if the symbol is unavailable or the PID cannot be resolved.
    pub fn isAppUnresponsive(self: *const SkyLight, pid: i32) bool {
        if (pid <= 0) return false;
        const status_fn = self.appUnresponsiveStatus orelse return false;
        var psn: ProcessSerialNumber = .{ .high = 0, .low = 0 };
        if (GetProcessForPID(pid, &psn) != 0) return false;
        const cid = self.mainConnectionID();
        if (cid == 0) return false;
        var flags: u32 = 0;
        if (status_fn(cid, &psn, null, &flags) != 0) return false;
        return (flags & 2) != 0;
    }

    /// Batch-query WindowServer for the exact rendered corner radii of `wids`
    /// in a single `SLSWindowQueryWindows` call (prefers macOS 26/27
    /// `SLSWindowIteratorGetResolvedCornerRadii`, falling back to
    /// `SLSWindowIteratorGetCornerRadii`). Entries not found remain `null`.
    pub fn queryWindowCornerRadii(self: *const SkyLight, wids: []const u32, out_radii: []?f64) void {
        std.debug.assert(wids.len == out_radii.len);
        @memset(out_radii, null);
        if (wids.len == 0) return;

        const query_fn = self.windowQueryWindows orelse return;
        const copy_fn = self.windowQueryResultCopyWindows orelse return;
        const advance_fn = self.windowIteratorAdvance orelse return;
        const get_wid_fn = self.windowIteratorGetWindowId orelse return;
        if (self.windowIteratorGetResolvedCornerRadii == null and self.windowIteratorGetCornerRadii == null) return;

        var num_refs: [64]?*const anyopaque = undefined;
        const count = @min(wids.len, num_refs.len);
        var created: usize = 0;
        defer for (num_refs[0..created]) |ref| {
            if (ref) |ptr| c.CFRelease(ptr);
        };

        for (wids[0..count]) |wid| {
            var wid_val: i32 = @bitCast(wid);
            const num = c.CFNumberCreate(null, c.kCFNumberSInt32Type, &wid_val) orelse return;
            num_refs[created] = @ptrCast(num);
            created += 1;
        }

        const arr = c.CFArrayCreate(null, &num_refs, @intCast(created), &c.kCFTypeArrayCallBacks) orelse return;
        defer c.CFRelease(@ptrCast(arr));

        const query = query_fn(self.mainConnectionID(), @ptrCast(arr), 0) orelse return;
        defer c.CFRelease(query);

        const iter = copy_fn(query) orelse return;
        defer c.CFRelease(iter);

        while (advance_fn(iter)) {
            const wid = get_wid_fn(iter);
            const radius = self.readIteratorCornerRadius(iter) orelse continue;
            for (wids[0..count], 0..) |wanted, i| {
                if (wanted == wid) out_radii[i] = radius;
            }
        }
    }

    fn readIteratorCornerRadius(self: *const SkyLight, iter: *const anyopaque) ?f64 {
        if (self.windowIteratorGetResolvedCornerRadii) |resolved_fn| {
            if (resolved_fn(iter, 0)) |radii_arr| {
                defer c.CFRelease(radii_arr);
                if (firstPositiveRadius(radii_arr)) |r| return r;
            }
        }
        if (self.windowIteratorGetCornerRadii) |raw_fn| {
            if (raw_fn(iter, 0)) |radii_arr| {
                defer c.CFRelease(radii_arr);
                if (firstPositiveRadius(radii_arr)) |r| return r;
            }
        }
        return null;
    }

    /// Query WindowServer for `wid`'s exact rendered corner radius in points
    /// (prefers macOS 26/27 `SLSWindowIteratorGetResolvedCornerRadii`, falling
    /// back to `SLSWindowIteratorGetCornerRadii`). Returns null if unavailable.
    pub fn windowCornerRadius(self: *const SkyLight, wid: u32) ?f64 {
        if (wid == 0) return null;
        var out = [_]?f64{null};
        self.queryWindowCornerRadii(&.{wid}, &out);
        return out[0];
    }

    fn firstPositiveRadius(radii_arr: CFArrayRef) ?f64 {
        const count = c.CFArrayGetCount(@ptrCast(radii_arr));
        if (count <= 0) return null;
        var i: c.CFIndex = 0;
        while (i < count) : (i += 1) {
            const elem = c.CFArrayGetValueAtIndex(@ptrCast(radii_arr), i) orelse continue;
            var val: f64 = 0.0;
            if (c.CFNumberGetValue(@ptrCast(elem), c.kCFNumberFloat64Type, &val) != 0) {
                if (std.math.isFinite(val) and val >= 0.0 and val <= 64.0) return val;
            }
        }
        return null;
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

    /// Open a scoped `SLSTransaction` so callers can batch foreign-window moves
    /// and owned-overlay updates into a single atomic WindowServer commit.
    pub fn beginTransaction(self: *const SkyLight) ?TransactionScope {
        const create = self.transactionCreate orelse return null;
        const move = self.transactionMoveWindow orelse return null;
        const commit_fn = self.transactionCommit orelse return null;
        const tx = create(self.mainConnectionID()) orelse return null;
        return .{
            .ref = tx,
            .move_fn = move,
            .commit_fn = commit_fn,
        };
    }

    /// Move all windows in `moves` in a single atomic WindowServer
    /// `SLSTransaction` (`SLSTransactionMoveWindowWithGroup`), eliminating
    /// per-app AX IPC and inter-column tearing during 120Hz Niri scrolling.
    /// Returns false if `SLSTransaction` symbols are unavailable.
    pub fn batchMoveWindows(self: *const SkyLight, moves: []const WindowMove) bool {
        if (moves.len == 0) return true;
        const create = self.transactionCreate orelse return false;
        const move = self.transactionMoveWindow orelse return false;
        const commit = self.transactionCommit orelse return false;

        const tx = create(self.mainConnectionID()) orelse return false;
        defer c.CFRelease(tx);

        for (moves) |item| {
            move(tx, item.wid, .{ .x = item.x, .y = item.y });
        }
        commit(tx, 0);
        return true;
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

    /// Create an ordinary native Space on a display.
    pub fn createNativeSpace(self: *const SkyLight, display_id: u32) ?u64 {
        const bridged_class = self.bridgedSpaceCreateClass orelse return null;
        if (!self.bridgedSpaceCreateSelectorSupported) return null;

        const display_uuid = cg_extra.CGDisplayCreateUUIDFromDisplayID(display_id) orelse return null;
        defer c.CFRelease(display_uuid);
        const display_name = c.CFUUIDCreateString(null, display_uuid) orelse return null;
        defer c.CFRelease(display_name);

        const type_key = cfString("type") orelse return null;
        defer c.CFRelease(type_key);
        const display_key = cfString("Display Identifier") orelse return null;
        defer c.CFRelease(display_key);
        var space_type: i32 = 0;
        const type_value = c.CFNumberCreate(null, c.kCFNumberSInt32Type, &space_type) orelse return null;
        defer c.CFRelease(type_value);

        var keys = [_]?*const anyopaque{ type_key, display_key };
        var values = [_]?*const anyopaque{ type_value, display_name };
        const attributes = c.CFDictionaryCreate(
            null,
            &keys,
            &values,
            keys.len,
            &c.kCFTypeDictionaryKeyCallBacks,
            &c.kCFTypeDictionaryValueCallBacks,
        ) orelse return null;
        defer c.CFRelease(attributes);

        const allocated = bridged_class.msgSend(objc.Object, "alloc", .{});
        if (allocated.value == null) return null;
        const operation = allocated.msgSend(objc.Object, "initWithOptions:values:", .{
            @as(u32, 0),
            objc.Object.fromId(@constCast(attributes)),
        });
        if (operation.value == null) return null;
        defer operation.msgSend(void, "release", .{});

        const result = operation.msgSend(objc.Object, "performWithWMBridgeDelegate", .{});
        if (result.value == null) return null;
        const space_id = result.msgSend(u64, "spaceID", .{});
        return if (space_id == 0) null else space_id;
    }

    /// Destroy an ordinary native Space.
    pub fn destroyNativeSpace(self: *const SkyLight, space_id: u64) bool {
        if (space_id == 0) return false;
        const bridged_class = self.bridgedSpaceDestroyClass orelse return false;
        if (!self.bridgedSpaceDestroySelectorSupported) return false;

        const allocated = bridged_class.msgSend(objc.Object, "alloc", .{});
        if (allocated.value == null) return false;
        const operation = allocated.msgSend(objc.Object, "initWithSpaceID:", .{space_id});
        if (operation.value == null) return false;
        defer operation.msgSend(void, "release", .{});

        operation.msgSend(void, "performWithWMBridgeDelegate", .{});
        return true;
    }

    /// Whether whole Spaces can move between displays and positions, which
    /// workspace moves need.
    pub fn supportsNativeSpaceMoves(self: *const SkyLight) bool {
        return self.bridgedSpaceMoveClass != null and self.bridgedSpaceMoveSelectorSupported and
            self.bridgedSpaceCreateSelectorSupported and self.bridgedSpaceDestroySelectorSupported;
    }

    /// Move a Space, with its windows, to `index` among `display_id`'s Spaces.
    /// WindowServer applies the move asynchronously but in submission order.
    /// Moving a display's current Space away makes that display show the
    /// Space before it, or after it when it was first, without animating.
    pub fn moveNativeSpace(self: *const SkyLight, space_id: u64, display_id: u32, index: u32) bool {
        if (space_id == 0) return false;
        const bridged_class = self.bridgedSpaceMoveClass orelse return false;
        if (!self.bridgedSpaceMoveSelectorSupported) return false;

        const display_uuid = cg_extra.CGDisplayCreateUUIDFromDisplayID(display_id) orelse return false;
        defer c.CFRelease(display_uuid);
        const display_name = c.CFUUIDCreateString(null, display_uuid) orelse return false;
        defer c.CFRelease(display_name);

        const allocated = bridged_class.msgSend(objc.Object, "alloc", .{});
        if (allocated.value == null) return false;
        const operation = allocated.msgSend(objc.Object, "initWithSpaceID:displayIdentifier:index:", .{
            space_id,
            objc.Object.fromId(@constCast(display_name)),
            index,
        });
        if (operation.value == null) return false;
        defer operation.msgSend(void, "release", .{});

        _ = operation.msgSend(objc.Object, "performWithWMBridgeDelegate", .{});
        return true;
    }

    /// Order out the windows of Spaces that are not current. WindowServer can
    /// keep drawing a window after it, or its Space, moves to a hidden Space.
    pub fn hideNativeSpaces(self: *const SkyLight, space_ids: []const u64) bool {
        if (!self.bridgedSpaceHideSelectorSupported) return false;
        const bridged_class = self.bridgedSpaceHideClass orelse return false;
        return performBridgedSpacesOp(bridged_class, space_ids);
    }

    /// Whether ordinary Spaces can switch directly through WindowManager's
    /// bridged Space operations without synthetic Dock swipes.
    pub fn supportsDirectNativeSpaceSwitch(self: *const SkyLight) bool {
        return self.bridgedSpaceShowClass != null and self.bridgedSpaceShowSelectorSupported and
            self.bridgedSpaceWillSwitchClass != null and self.bridgedSpaceWillSwitchSelectorSupported and
            self.bridgedSpaceSetCurrentClass != null and self.bridgedSpaceSetCurrentSelectorSupported and
            self.bridgedSpaceHideClass != null and self.bridgedSpaceHideSelectorSupported;
    }

    /// Switch directly between two ordinary Spaces on a display in one
    /// WindowServer transition, avoiding multi-hop Dock swipe animations.
    /// `source_space_id` comes from the reducer's latest topology observation
    /// so we avoid an extra `SLSCopyManagedDisplaySpaces` IPC here.
    pub fn switchNativeSpaceDirect(
        self: *const SkyLight,
        display_id: u32,
        source_space_id: u64,
        target_space_id: u64,
    ) bool {
        if (source_space_id == 0 or target_space_id == 0 or source_space_id == target_space_id) return false;
        if (!self.supportsDirectNativeSpaceSwitch()) return false;

        const target_array = createSpaceIdArray(&.{target_space_id}) orelse return false;
        defer c.CFRelease(target_array);

        if (!performBridgedSpacesArrayOp(self.bridgedSpaceShowClass.?, target_array)) return false;
        if (!performBridgedSpacesArrayOp(self.bridgedSpaceWillSwitchClass.?, target_array) or
            !self.setCurrentNativeSpace(display_id, target_space_id))
        {
            // Hide the target Space we just ordered in so both Spaces are not left visible.
            _ = performBridgedSpacesArrayOp(self.bridgedSpaceHideClass.?, target_array);
            return false;
        }
        _ = self.hideNativeSpaces(&.{source_space_id});
        return true;
    }

    fn setCurrentNativeSpace(self: *const SkyLight, display_id: u32, space_id: u64) bool {
        const bridged_class = self.bridgedSpaceSetCurrentClass orelse return false;
        if (!self.bridgedSpaceSetCurrentSelectorSupported) return false;

        const display_uuid = cg_extra.CGDisplayCreateUUIDFromDisplayID(display_id) orelse return false;
        defer c.CFRelease(display_uuid);
        const display_name = c.CFUUIDCreateString(null, display_uuid) orelse return false;
        defer c.CFRelease(display_name);

        const allocated = bridged_class.msgSend(objc.Object, "alloc", .{});
        if (allocated.value == null) return false;
        const operation = allocated.msgSend(objc.Object, "initWithDisplayIdentifier:spaceID:", .{
            objc.Object.fromId(@constCast(display_name)),
            space_id,
        });
        if (operation.value == null) return false;
        defer operation.msgSend(void, "release", .{});

        operation.msgSend(void, "performWithWMBridgeDelegate", .{});
        return true;
    }

    /// Observe WindowServer's native Space animation state.
    pub fn nativeDisplayIsAnimating(self: *const SkyLight, display_id: u32) ?bool {
        const query = self.managedDisplayIsAnimating orelse return null;
        const uuid = cg_extra.CGDisplayCreateUUIDFromDisplayID(display_id) orelse return null;
        defer c.CFRelease(uuid);
        const name = c.CFUUIDCreateString(null, uuid) orelse return null;
        defer c.CFRelease(name);
        return query(self.mainConnectionID(), name);
    }

    /// Prepare a gesture without posting any phases.
    pub fn prepareNativeSpaceSwitch(self: *const SkyLight, display_id: u32, target_space_id: u64) ?native_gesture.Plan {
        if (!cg_extra.CGPreflightPostEventAccess()) {
            log.warn("native Space switching requires Accessibility permission to post events", .{});
            return null;
        }

        var topology = self.nativeSpaceTopology() orelse return null;
        defer topology.deinit();
        const plan = topology.switchPlanToId(display_id, target_space_id) orelse return null;
        if (plan.steps > 0 and !routeDockSwipeToDisplay(display_id)) return null;
        return .{
            .direction = plan.direction,
            .steps = plan.steps,
            .velocity = dock_swipe_velocity * @as(f64, @floatFromInt(plan.steps)),
            .is_paced = requiresEventAugmentation(),
        };
    }

    pub fn moveWindowToNativeSpace(self: *const SkyLight, wid: u32, space_id: u64) bool {
        return self.moveWindowsToNativeSpace(&.{wid}, space_id);
    }

    pub fn moveWindowsToNativeSpace(self: *const SkyLight, wids: []const u32, space_id: u64) bool {
        if (wids.len == 0 or wids.len > native_window_batch_capacity) return false;

        var values: [native_window_batch_capacity]?*const anyopaque = undefined;
        var value_count: usize = 0;
        defer for (values[0..value_count]) |value| c.CFRelease(value);

        for (wids) |*wid| {
            const number = c.CFNumberCreate(null, c.kCFNumberSInt32Type, wid) orelse return false;
            values[value_count] = number;
            value_count += 1;
        }

        const windows = c.CFArrayCreate(null, &values, @intCast(value_count), &c.kCFTypeArrayCallBacks) orelse return false;
        defer c.CFRelease(windows);

        if (self.bridgedMoveClass) |cls| {
            const allocated = cls.msgSend(objc.Object, "alloc", .{});
            if (allocated.value == null) return false;
            const operation = allocated.msgSend(objc.Object, "initWithWindows:spaceID:", .{ windows, space_id });
            if (operation.value == null) return false;
            defer operation.msgSend(void, "release", .{});
            // The operation's own bridge keeps the move durable across later
            // Space switches; the local symbol remains a compatibility path.
            if (self.bridgedMoveSelectorSupported) {
                operation.msgSend(void, "performWithWMBridgeDelegate", .{});
                return true;
            }
            if (self.performBridgedMove) |perform| {
                _ = perform(operation.value);
                return true;
            }
        }

        const move = self.moveWindowsToManagedSpace orelse return false;
        move(self.mainConnectionID(), windows, space_id);
        return true;
    }

    pub fn nativeWindowMoveConfirmed(self: *const SkyLight, wid: u32, target_sid: u64, source_sid: u64) ?bool {
        const copy_spaces = self.copySpacesForWindows orelse return null;
        const number = c.CFNumberCreate(null, c.kCFNumberSInt32Type, &wid) orelse return null;
        defer c.CFRelease(number);
        var values = [_]?*const anyopaque{number};
        const windows = c.CFArrayCreate(null, &values, 1, &c.kCFTypeArrayCallBacks) orelse return null;
        defer c.CFRelease(windows);
        const spaces = copy_spaces(self.mainConnectionID(), 0x7, windows) orelse return null;
        defer c.CFRelease(spaces);

        var is_on_target = false;
        var is_on_source = false;
        const count = c.CFArrayGetCount(@ptrCast(spaces));
        for (0..@intCast(count)) |index| {
            const space = c.CFArrayGetValueAtIndex(@ptrCast(spaces), @intCast(index)) orelse continue;
            var candidate_sid: i64 = 0;
            if (c.CFNumberGetValue(@ptrCast(space), c.kCFNumberSInt64Type, &candidate_sid) == 0) continue;
            if (candidate_sid <= 0) continue;
            const candidate: u64 = @intCast(candidate_sid);
            if (candidate == target_sid) is_on_target = true;
            if (source_sid != 0 and candidate == source_sid) is_on_source = true;
        }
        return is_on_target and !is_on_source;
    }

    /// Collect every Space holding any of `wids` into `out`, deduplicated.
    /// Returns null when the query fails or `out` is too small, so callers can
    /// fall back to treating Spaces as occupied.
    pub fn spaceIdsForWindows(self: *const SkyLight, wids: []const u32, out: []u64) ?usize {
        if (wids.len == 0) return 0;
        const copy_spaces = self.copySpacesForWindows orelse return null;
        if (wids.len > space_query_window_capacity) return null;
        var values: [space_query_window_capacity]?*const anyopaque = undefined;
        var value_count: usize = 0;
        defer for (values[0..value_count]) |value| c.CFRelease(value);
        for (wids) |*wid| {
            values[value_count] = c.CFNumberCreate(null, c.kCFNumberSInt32Type, wid) orelse return null;
            value_count += 1;
        }
        const windows = c.CFArrayCreate(null, &values, @intCast(value_count), &c.kCFTypeArrayCallBacks) orelse return null;
        defer c.CFRelease(windows);
        const spaces = copy_spaces(self.mainConnectionID(), 0x7, windows) orelse return null;
        defer c.CFRelease(spaces);

        var count: usize = 0;
        const space_count = c.CFArrayGetCount(@ptrCast(spaces));
        for (0..@intCast(space_count)) |index| {
            const space = c.CFArrayGetValueAtIndex(@ptrCast(spaces), @intCast(index)) orelse continue;
            var sid: i64 = 0;
            if (c.CFNumberGetValue(@ptrCast(space), c.kCFNumberSInt64Type, &sid) == 0 or sid <= 0) continue;
            const space_id: u64 = @intCast(sid);
            if (std.mem.findScalar(u64, out[0..count], space_id) != null) continue;
            if (count == out.len) return null;
            out[count] = space_id;
            count += 1;
        }
        return count;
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

    /// Fullscreen Spaces remain visible without joining the desktop mapping.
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

    /// Return an ordinary native Space ID by its display-local observation ordinal.
    pub fn ordinarySpaceIdAtOrdinal(self: *const NativeSpaceTopology, display_id: u32, ordinal: u8) ?u64 {
        const display = self.managedDisplayInfo(display_id) orelse return null;
        const spaces = self.spacesForDisplay(display) orelse return null;
        return spaceAtOrdinal(spaces, ordinal, self.keys.id, self.keys.space_type);
    }

    /// Every Space on a display in Mission Control order, fullscreen ones
    /// included, which is the order Space move indices count in.
    pub fn spaceIds(self: *const NativeSpaceTopology, display_id: u32, out: []u64) ?[]u64 {
        const display = self.managedDisplayInfo(display_id) orelse return null;
        const spaces = self.spacesForDisplay(display) orelse return null;
        const count: usize = @intCast(c.CFArrayGetCount(@ptrCast(spaces)));
        if (count > out.len) return null;
        for (0..count) |index| {
            const space: CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(@ptrCast(spaces), @intCast(index)) orelse return null);
            out[index] = spaceId(space, self.keys.id) orelse return null;
        }
        return out[0..count];
    }

    /// Return the number of ordinary native Spaces observed on a display.
    pub fn ordinarySpaceCount(self: *const NativeSpaceTopology, display_id: u32) ?u8 {
        const display = self.managedDisplayInfo(display_id) orelse return null;
        const spaces = self.spacesForDisplay(display) orelse return null;
        return countOrdinarySpaces(spaces, self.keys.space_type);
    }

    fn switchPlanToId(self: *const NativeSpaceTopology, display_id: u32, target_space_id: u64) ?NativeSpaceSwitchPlan {
        const display = self.managedDisplayInfo(display_id) orelse return null;
        const current_sid = self.currentSpaceId(display_id) orelse return null;
        const spaces = self.spacesForDisplay(display) orelse return null;
        return switchPlanForSpaceId(spaces, current_sid, target_space_id, self.keys.id);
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

extern fn _dyld_image_count() u32;
extern fn _dyld_get_image_name(image_index: u32) ?[*:0]const u8;
extern fn _dyld_get_image_header(image_index: u32) ?*const std.macho.mach_header_64;
extern fn _dyld_get_image_vmaddr_slide(image_index: u32) isize;

fn resolveBridgedMove() ?PerformBridgedMoveFn {
    const symbol = "__ZL54SLSPerformAsynchronousBridgedWindowManagementOperationP47SLSAsynchronousBridgedWindowManagementOperation";
    const address = findSkyLightLocalSymbol(symbol) orelse return null;
    return @ptrFromInt(address);
}

fn findSkyLightLocalSymbol(name: []const u8) ?usize {
    const image_count = _dyld_image_count();
    var image_index: u32 = 0;
    while (image_index < image_count) : (image_index += 1) {
        const image_name = _dyld_get_image_name(image_index) orelse continue;
        if (!std.mem.endsWith(u8, std.mem.span(image_name), "/SkyLight")) continue;

        const header = _dyld_get_image_header(image_index) orelse return null;
        const slide = _dyld_get_image_vmaddr_slide(image_index);
        var linkedit: ?*const std.macho.segment_command_64 = null;
        var symtab: ?*const std.macho.symtab_command = null;

        var command_offset: usize = 0;
        var command_index: u32 = 0;
        while (command_index < header.ncmds) : (command_index += 1) {
            if (command_offset + @sizeOf(std.macho.load_command) > header.sizeofcmds) return null;
            const command_address = @intFromPtr(header) + @sizeOf(std.macho.mach_header_64) + command_offset;
            const command: *const std.macho.load_command = @ptrFromInt(command_address);
            if (command.cmdsize < @sizeOf(std.macho.load_command) or
                command_offset + command.cmdsize > header.sizeofcmds)
            {
                return null;
            }
            if (command.cmd == .SEGMENT_64) {
                const segment: *const std.macho.segment_command_64 = @ptrFromInt(command_address);
                if (std.mem.eql(u8, std.mem.sliceTo(&segment.segname, 0), "__LINKEDIT")) linkedit = segment;
            } else if (command.cmd == .SYMTAB) {
                symtab = @ptrFromInt(command_address);
            }
            command_offset += command.cmdsize;
        }

        const segment = linkedit orelse return null;
        const table = symtab orelse return null;
        if (segment.vmaddr < segment.fileoff) return null;
        const base = applyImageSlide(@intCast(segment.vmaddr - segment.fileoff), slide) orelse return null;
        const strings: [*]const u8 = @ptrFromInt(base + table.stroff);
        const symbols: [*]const std.macho.nlist_64 = @ptrFromInt(base + table.symoff);

        var symbol_index: u32 = 0;
        while (symbol_index < table.nsyms) : (symbol_index += 1) {
            const symbol = symbols[symbol_index];
            if (symbol.n_strx == 0 or symbol.n_strx >= table.strsize or symbol.n_value == 0) continue;
            const available = strings[symbol.n_strx..table.strsize];
            const terminator = std.mem.indexOfScalar(u8, available, 0) orelse continue;
            if (!std.mem.eql(u8, available[0..terminator], name)) continue;
            return applyImageSlide(@intCast(symbol.n_value), slide);
        }
        return null;
    }
    return null;
}

fn applyImageSlide(value: usize, slide: isize) ?usize {
    if (slide >= 0) return std.math.add(usize, value, @intCast(slide)) catch null;
    const partial_magnitude: usize = @intCast(-(slide + 1));
    const magnitude = std.math.add(usize, partial_magnitude, 1) catch return null;
    return std.math.sub(usize, value, magnitude) catch null;
}

fn supportsPerformWithWMBridgeDelegate(class: ?objc.Class) bool {
    const cls = class orelse return false;
    return objc.c.class_getInstanceMethod(cls.value, objc.sel("performWithWMBridgeDelegate").value) != null;
}

fn createSpaceIdArray(space_ids: []const u64) ?CFArrayRef {
    if (space_ids.len == 0 or space_ids.len > hidden_space_batch_capacity) return null;

    var values: [hidden_space_batch_capacity]?*const anyopaque = undefined;
    var value_count: usize = 0;
    defer for (values[0..value_count]) |value| c.CFRelease(value);

    for (space_ids) |*space_id| {
        const number = c.CFNumberCreate(null, c.kCFNumberSInt64Type, space_id) orelse return null;
        values[value_count] = number;
        value_count += 1;
    }

    return c.CFArrayCreate(null, &values, @intCast(value_count), &c.kCFTypeArrayCallBacks);
}

fn performBridgedSpacesArrayOp(bridged_class: objc.Class, spaces: CFArrayRef) bool {
    const allocated = bridged_class.msgSend(objc.Object, "alloc", .{});
    if (allocated.value == null) return false;
    const operation = allocated.msgSend(objc.Object, "initWithSpaces:", .{spaces});
    if (operation.value == null) return false;
    defer operation.msgSend(void, "release", .{});

    operation.msgSend(void, "performWithWMBridgeDelegate", .{});
    return true;
}

fn performBridgedSpacesOp(bridged_class: objc.Class, space_ids: []const u64) bool {
    const spaces = createSpaceIdArray(space_ids) orelse return false;
    defer c.CFRelease(spaces);
    return performBridgedSpacesArrayOp(bridged_class, spaces);
}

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

fn spaceAtOrdinal(spaces: CFArrayRef, ordinal: u8, id_key: CFStringRef, type_key: CFStringRef) ?u64 {
    var ordinary_index: u8 = 0;
    const count = c.CFArrayGetCount(@ptrCast(spaces));
    for (0..@intCast(count)) |i| {
        const space: CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(@ptrCast(spaces), @intCast(i)) orelse continue);
        const type_ref = c.CFDictionaryGetValue(@ptrCast(space), type_key) orelse continue;
        var space_type: i32 = -1;
        if (c.CFNumberGetValue(@ptrCast(type_ref), c.kCFNumberSInt32Type, &space_type) == 0 or space_type != 0) continue;
        ordinary_index += 1;
        if (ordinary_index != ordinal) continue;
        const id_ref = c.CFDictionaryGetValue(@ptrCast(space), id_key) orelse return null;
        var sid: i64 = 0;
        if (c.CFNumberGetValue(@ptrCast(id_ref), c.kCFNumberSInt64Type, &sid) == 0 or sid <= 0) return null;
        return @intCast(sid);
    }
    return null;
}

fn countOrdinarySpaces(spaces: CFArrayRef, type_key: CFStringRef) ?u8 {
    var ordinary_count: u8 = 0;
    const count = c.CFArrayGetCount(@ptrCast(spaces));
    for (0..@intCast(count)) |index| {
        const space: CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(@ptrCast(spaces), @intCast(index)) orelse continue);
        const type_ref = c.CFDictionaryGetValue(@ptrCast(space), type_key) orelse continue;
        var space_type: i32 = -1;
        if (c.CFNumberGetValue(@ptrCast(type_ref), c.kCFNumberSInt32Type, &space_type) == 0 or space_type != 0) continue;
        ordinary_count = std.math.add(u8, ordinary_count, 1) catch return null;
    }
    return ordinary_count;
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

fn switchPlanForSpaceId(spaces: CFArrayRef, current_sid: u64, target_sid: u64, id_key: CFStringRef) ?NativeSpaceSwitchPlan {
    var current_position: ?usize = null;
    var target_position: ?usize = null;

    const count = c.CFArrayGetCount(@ptrCast(spaces));
    for (0..@intCast(count)) |position| {
        const space: CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(@ptrCast(spaces), @intCast(position)) orelse continue);
        const candidate_sid = spaceId(space, id_key) orelse continue;
        if (candidate_sid == current_sid) current_position = position;
        if (candidate_sid == target_sid) target_position = position;
    }

    return makeSwitchPlan(current_position orelse return null, target_position orelse return null);
}

fn makeSwitchPlan(current_position: usize, target_position: usize) NativeSpaceSwitchPlan {
    const direction: DockSwipeDirection = if (target_position >= current_position) .right else .left;
    const steps = if (target_position >= current_position)
        target_position - current_position
    else
        current_position - target_position;
    return .{ .direction = direction, .steps = @intCast(steps) };
}

/// Post one reducer-owned native Space gesture phase.
pub fn postDockSwipe(phase: DockSwipePhase, direction: DockSwipeDirection, velocity: f64) bool {
    const event = cg_extra.CGEventCreate(null) orelse {
        log.debug("swipe synthetic post failed stage=create phase={s} direction={s}", .{ @tagName(phase), @tagName(direction) });
        return false;
    };
    defer c.CFRelease(event);

    const sign = direction.sign();
    const is_augmented = requiresEventAugmentation();
    const progress = if (is_augmented) dock_swipe_modern_progress else dock_swipe_progress;
    const event_sign = if (is_augmented) -sign else sign;

    cg_extra.CGEventSetIntegerValueField(event, 55, 30);
    cg_extra.CGEventSetIntegerValueField(event, 110, 23);
    cg_extra.CGEventSetIntegerValueField(event, 123, 1);
    cg_extra.CGEventSetIntegerValueField(event, 132, @backingInt(phase));
    cg_extra.CGEventSetDoubleValueField(event, 124, event_sign * progress);

    if (is_augmented) {
        cg_extra.CGEventSetIntegerValueField(event, 134, @backingInt(phase));
        cg_extra.CGEventSetDoubleValueField(event, 138, 3.0);
        cg_extra.CGEventSetDoubleValueField(event, 169, @floatFromInt(cg_extra.mach_absolute_time()));
        cg_extra.CGEventSetDoubleValueField(event, 125, 0.1);
        if (phase == .ended) {
            cg_extra.CGEventSetDoubleValueField(event, 129, event_sign * velocity);
        }

        const augmented = augmentDockSwipeEvent(event, phase, event_sign * progress, event_sign * velocity) orelse {
            log.debug("swipe synthetic post failed stage=augment phase={s} direction={s}", .{ @tagName(phase), @tagName(direction) });
            return false;
        };
        defer c.CFRelease(augmented);
        // CGEventCreateFromData drops source user data. Tag the reconstructed
        // event, not the input to augmentation, so our tap sees its identity.
        cg_extra.CGEventSetIntegerValueField(augmented, c.kCGEventSourceUserData, dock_swipe_event_marker);
        if (comptime std.log.logEnabled(.debug, .skylight)) {
            log.debug("swipe synthetic post pre_post_ts_ns={d} phase={s} direction={s} progress={d} vx={d} vy={d} augmented=true tag={x}", .{
                cg_extra.CGEventGetTimestamp(augmented),                                   @tagName(phase),                                     @tagName(direction),
                cg_extra.CGEventGetDoubleValueField(augmented, 124),                       cg_extra.CGEventGetDoubleValueField(augmented, 129), cg_extra.CGEventGetDoubleValueField(augmented, 130),
                cg_extra.CGEventGetIntegerValueField(augmented, c.kCGEventSourceUserData),
            });
        }
        cg_extra.CGEventPost(c.kCGSessionEventTap, augmented);
        return true;
    }

    cg_extra.CGEventSetDoubleValueField(event, 129, sign * velocity);
    cg_extra.CGEventSetDoubleValueField(event, 130, sign * velocity);
    cg_extra.CGEventSetIntegerValueField(event, c.kCGEventSourceUserData, dock_swipe_event_marker);
    if (comptime std.log.logEnabled(.debug, .skylight)) {
        log.debug("swipe synthetic post pre_post_ts_ns={d} phase={s} direction={s} progress={d} vx={d} vy={d} augmented=false tag={x}", .{
            cg_extra.CGEventGetTimestamp(event),                                   @tagName(phase),                                 @tagName(direction),
            cg_extra.CGEventGetDoubleValueField(event, 124),                       cg_extra.CGEventGetDoubleValueField(event, 129), cg_extra.CGEventGetDoubleValueField(event, 130),
            cg_extra.CGEventGetIntegerValueField(event, c.kCGEventSourceUserData),
        });
    }
    cg_extra.CGEventPost(c.kCGSessionEventTap, event);
    return true;
}

fn augmentDockSwipeEvent(event: c.CGEventRef, phase: DockSwipePhase, progress: f64, velocity: f64) c.CGEventRef {
    const data = cg_extra.CGEventCreateData(null, event) orelse return null;
    defer c.CFRelease(data);

    const original_length_raw = c.CFDataGetLength(data);
    if (original_length_raw < 4) return null;
    const original_length: usize = @intCast(original_length_raw);
    const original_bytes = c.CFDataGetBytePtr(data);
    if (original_bytes[0] != 0 or original_bytes[1] != 0 or original_bytes[2] != 0 or original_bytes[3] != 2) return null;

    var payload: [96]u8 = @splat(0);
    const payload_length = makeDockSwipePayload(&payload, event, phase, progress, velocity);

    var serialized: [serialized_event_capacity]u8 = undefined;
    const new_length = injectDockSwipePayload(
        original_bytes[0..original_length],
        payload[0..payload_length],
        &serialized,
    ) orelse return null;

    const augmented_data = c.CFDataCreate(null, serialized[0..new_length].ptr, @intCast(new_length)) orelse return null;
    defer c.CFRelease(augmented_data);
    return cg_extra.CGEventCreateFromData(null, augmented_data);
}

fn injectDockSwipePayload(original: []const u8, payload: []const u8, output: []u8) ?usize {
    if (original.len < 4) return null;
    if (original[0] != 0 or original[1] != 0 or original[2] != 0 or original[3] != 2) return null;
    if (output.len < 4) return null;

    @memcpy(output[0..4], original[0..4]);
    var read_offset: usize = 4;
    var write_offset: usize = 4;
    var has_payload = false;

    while (read_offset < original.len) {
        if (read_offset + 4 > original.len) return null;

        const size_words = readU16Big(original[read_offset..][0..2]);
        const tag_and_field = readU16Big(original[read_offset + 2 ..][0..2]);
        const tag: u2 = @truncate(tag_and_field >> 14);
        const field_id = tag_and_field & 0x3fff;
        const field_payload_length: usize = switch (tag) {
            0 => if (size_words == 1) 8 else if (size_words > 1) size_words else return null,
            1, 3 => @as(usize, size_words) * 4,
            else => return null,
        };
        const field_length = 4 + field_payload_length;
        if (read_offset + field_length > original.len) return null;

        if (field_id == 4205) {
            if (write_offset + 4 + payload.len > output.len) return null;
            writeU16Big(output[write_offset..][0..2], @intCast(payload.len));
            writeU16Big(output[write_offset + 2 ..][0..2], 4205);
            @memcpy(output[write_offset + 4 .. write_offset + 4 + payload.len], payload);
            write_offset += 4 + payload.len;
            has_payload = true;
        } else {
            if (write_offset + field_length > output.len) return null;
            @memcpy(output[write_offset .. write_offset + field_length], original[read_offset .. read_offset + field_length]);
            write_offset += field_length;
        }

        read_offset += field_length;
    }

    if (has_payload) return write_offset;
    if (write_offset + 4 + payload.len > output.len) return null;

    writeU16Big(output[write_offset..][0..2], @intCast(payload.len));
    writeU16Big(output[write_offset + 2 ..][0..2], 4205);
    @memcpy(output[write_offset + 4 .. write_offset + 4 + payload.len], payload);
    return write_offset + 4 + payload.len;
}

fn makeDockSwipePayload(output: *[96]u8, event: c.CGEventRef, phase: DockSwipePhase, progress: f64, velocity: f64) usize {
    @memset(output, 0);

    const has_velocity = phase == .ended;
    const payload_length: usize = if (has_velocity) 96 else 68;
    var timestamp = cg_extra.CGEventGetTimestamp(event);
    if (timestamp == 0) timestamp = cg_extra.mach_absolute_time();

    writeU64Little(output[0..8], timestamp);
    writeU32Little(output[24..28], if (has_velocity) 2 else 1);

    writeU32Little(output[28..32], 40);
    writeU32Little(output[32..36], 23);
    writeU32Little(output[36..40], @as(u32, @intCast(@backingInt(phase))) << 24);
    writeI32Little(output[44..48], fixed1616(0.1));
    writeU16Little(output[60..62], 1);
    writeU16Little(output[62..64], 3);
    writeI32Little(output[64..68], fixed1616(progress));

    if (!has_velocity) return payload_length;

    writeU32Little(output[68..72], 28);
    writeU32Little(output[72..76], 9);
    output[80] = 1;
    writeI32Little(output[84..88], fixed1616(velocity));
    return payload_length;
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

pub fn requiresEventAugmentation() bool {
    return macOSMajorVersion() >= 27;
}

fn fixed1616(value: f64) i32 {
    const scaled = value * 65536.0;
    const fixed: i32 = @intFromFloat(scaled);
    if (fixed != 0 or value == 0) return fixed;
    return if (value > 0) 1 else -1;
}

fn writeU16Little(output: []u8, value: u16) void {
    std.debug.assert(output.len == 2);
    output[0] = @truncate(value);
    output[1] = @truncate(value >> 8);
}

fn writeU32Little(output: []u8, value: u32) void {
    std.debug.assert(output.len == 4);
    output[0] = @truncate(value);
    output[1] = @truncate(value >> 8);
    output[2] = @truncate(value >> 16);
    output[3] = @truncate(value >> 24);
}

fn writeI32Little(output: []u8, value: i32) void {
    writeU32Little(output, @bitCast(value));
}

fn writeU64Little(output: []u8, value: u64) void {
    std.debug.assert(output.len == 8);
    for (output, 0..) |*byte, shift| {
        byte.* = @truncate(value >> @intCast(shift * 8));
    }
}

fn writeU16Big(output: []u8, value: u16) void {
    std.debug.assert(output.len == 2);
    output[0] = @truncate(value >> 8);
    output[1] = @truncate(value);
}

fn readU16Big(input: []const u8) u16 {
    std.debug.assert(input.len == 2);
    return (@as(u16, input[0]) << 8) | input[1];
}

fn routeDockSwipeToDisplay(display_id: u32) bool {
    const cursor_event = cg_extra.CGEventCreate(null) orelse return false;
    const cursor_location = cg_extra.CGEventGetLocation(cursor_event);
    c.CFRelease(cursor_event);

    var cursor_displays: [1]u32 = undefined;
    var cursor_display_count: u32 = 0;
    if (cg_extra.CGGetDisplaysWithPoint(cursor_location, cursor_displays.len, &cursor_displays, &cursor_display_count) != c.kCGErrorSuccess) return false;
    if (cursor_display_count > 0 and cursor_displays[0] == display_id) return true;

    const bounds = cg_extra.CGDisplayBounds(display_id);
    const center: c.CGPoint = .{
        .x = bounds.origin.x + bounds.size.width / 2.0,
        .y = bounds.origin.y + bounds.size.height / 2.0,
    };
    return c.CGWarpMouseCursorPosition(center) == c.kCGErrorSuccess;
}

test "native Space switch plan uses physical positions" {
    const right = makeSwitchPlan(1, 5);
    try std.testing.expectEqual(DockSwipeDirection.right, right.direction);
    try std.testing.expectEqual(@as(u8, 4), right.steps);

    const left = makeSwitchPlan(6, 2);
    try std.testing.expectEqual(DockSwipeDirection.left, left.direction);
    try std.testing.expectEqual(@as(u8, 4), left.steps);

    const same = makeSwitchPlan(3, 3);
    try std.testing.expectEqual(@as(u8, 0), same.steps);
}

test "macOS 27 gesture values survive fixed point encoding" {
    try std.testing.expectEqual(@as(i32, 1), fixed1616(dock_swipe_modern_progress));
    try std.testing.expectEqual(@as(i32, -1), fixed1616(-dock_swipe_modern_progress));
    try std.testing.expectEqual(@as(i32, 131_072_000), fixed1616(dock_swipe_velocity));
}

test "serialized gesture payload is appended or replaced" {
    const version = [_]u8{ 0, 0, 0, 2 };
    const payload = [_]u8{ 1, 2, 3 };
    var appended: [32]u8 = undefined;
    const appended_length = injectDockSwipePayload(&version, &payload, &appended).?;
    try std.testing.expectEqual(@as(usize, 11), appended_length);
    try std.testing.expectEqualSlices(u8, &.{ 0, 3, 0x10, 0x6d, 1, 2, 3 }, appended[4..appended_length]);

    const existing = [_]u8{ 0, 0, 0, 2, 0, 3, 0x10, 0x6d, 9, 9, 9 };
    const replacement = [_]u8{ 4, 5, 6, 7 };
    var replaced: [32]u8 = undefined;
    const replaced_length = injectDockSwipePayload(&existing, &replacement, &replaced).?;
    try std.testing.expectEqual(@as(usize, 12), replaced_length);
    try std.testing.expectEqualSlices(u8, &.{ 0, 4, 0x10, 0x6d, 4, 5, 6, 7 }, replaced[4..replaced_length]);
}
