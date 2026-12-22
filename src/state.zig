//! Deterministic application state and transitions.

const std = @import("std");
const geometry_mod = @import("geometry.zig");
const invariants = @import("state/invariants.zig");
const model_mod = @import("state/model.zig");
const command_reducer = @import("state/reducer/command.zig");
const discovery_reducer = @import("state/reducer/discovery.zig");
const layout_reducer = @import("state/reducer/layout.zig");
const pointer_reducer = @import("state/reducer/pointer.zig");
const process_reducer = @import("state/reducer/process.zig");
const swipe_reducer = @import("state/reducer/swipe.zig");
const window_reducer = @import("state/reducer/window.zig");
const workspace_reducer = @import("state/reducer/workspace.zig");
const tiling_mod = @import("tiling.zig");
const window_mod = @import("window.zig");

pub const max_managed_windows = model_mod.max_managed_windows;
pub const max_tracked_processes = model_mod.max_tracked_processes;
pub const max_spaces_per_display = model_mod.max_spaces_per_display;
pub const display_event_debounce_ms = model_mod.display_event_debounce_ms;
pub const DisplayId = model_mod.DisplayId;
pub const WorkspaceId = model_mod.WorkspaceId;
pub const SpaceKey = model_mod.SpaceKey;
pub const SpaceRef = model_mod.SpaceRef;
pub const WorkspaceTopology = model_mod.WorkspaceTopology;
pub const SpaceCatalog = model_mod.SpaceCatalog;
pub const WindowTabGroupObservation = model_mod.WindowTabGroupObservation;
pub const WindowTabGroupSnapshot = model_mod.WindowTabGroupSnapshot;
pub const Epoch = model_mod.Epoch;
pub const TimestampMs = model_mod.TimestampMs;
pub const WindowId = model_mod.WindowId;
pub const FocusEventSource = model_mod.FocusEventSource;
pub const FocusDirection = model_mod.FocusDirection;
pub const swipe = model_mod.swipe;
pub const SwipeInput = model_mod.SwipeInput;
pub const DeferredFollowFocus = model_mod.DeferredFollowFocus;
pub const WorkspaceSummary = model_mod.WorkspaceSummary;
pub const WorkspaceTransitionKind = model_mod.WorkspaceTransitionKind;
pub const WorkspaceTransitionCompletionReason = model_mod.WorkspaceTransitionCompletionReason;
pub const WorkspaceTransition = model_mod.WorkspaceTransition;
pub const WorkspaceTransitionSettlementReason = model_mod.WorkspaceTransitionSettlementReason;
pub const WorkspaceTransitionSettlement = model_mod.WorkspaceTransitionSettlement;
pub const NewWindowAdoption = model_mod.NewWindowAdoption;
pub const OffscreenCleanup = model_mod.OffscreenCleanup;
pub const DisplayChoice = model_mod.DisplayChoice;
pub const DisplayOrder = model_mod.DisplayOrder;
pub const WorkspaceMoveCommand = model_mod.WorkspaceMoveCommand;
pub const DeferredWindowExpiryReason = model_mod.DeferredWindowExpiryReason;
pub const WorkspaceSwitchEffect = model_mod.WorkspaceSwitchEffect;
pub const FullscreenEffect = model_mod.FullscreenEffect;
pub const CenterWindowEffect = model_mod.CenterWindowEffect;
pub const WindowMoveEffect = model_mod.WindowMoveEffect;
pub const PendingFocus = model_mod.PendingFocus;
pub const WindowReadiness = model_mod.WindowReadiness;
pub const WindowCandidate = model_mod.WindowCandidate;
pub const ReadyWindowCandidate = model_mod.ReadyWindowCandidate;
pub const ProcessRetry = model_mod.ProcessRetry;
pub const ProcessIdentity = model_mod.ProcessIdentity;
pub const DiscoveryQueue = model_mod.DiscoveryQueue;
pub const RetileRequest = model_mod.RetileRequest;
pub const CleanupRequest = model_mod.CleanupRequest;
pub const LayoutRebuild = model_mod.LayoutRebuild;
pub const LayoutInsertion = model_mod.LayoutInsertion;
pub const DisplayLayouts = model_mod.DisplayLayouts;
pub const Model = model_mod.Model;
pub const Event = model_mod.Event;
pub const WindowCatalogRejectionReason = model_mod.WindowCatalogRejectionReason;
pub const Effect = model_mod.Effect;
pub const max_effects = model_mod.max_effects;
pub const Transition = model_mod.Transition;
pub const SwipeReduction = model_mod.SwipeReduction;

/// Event taps need an immediate consume/pass result. This reducer copies only
/// its tiny protocol state rather than the complete application model.
pub fn reduceSwipeInput(model: *const Model, input: SwipeInput) SwipeReduction {
    const reduction = swipe_reducer.reduceInput(model, input);
    reduction.state.assertValid();
    return reduction;
}

/// Apply `event` to `model` in place. The returned transition borrows `model`
/// and carries the effects the dispatcher must run.
pub fn reduce(model: *Model, event: Event) Transition {
    var transition: Transition = .{ .model = model };
    var should_refresh_workspace_focus = false;

    switch (event) {
        .replace_space_catalog => |catalog| {
            transition.model.spaces = catalog.*;
            workspace_reducer.pruneWindowCandidates(&transition.model.pending_role_windows, catalog);
            workspace_reducer.pruneWindowCandidates(&transition.model.deferred_window_candidates, catalog);
            workspace_reducer.refreshWorkspaceTransition(&transition);
            should_refresh_workspace_focus = true;
        },
        .adopt_window => |adoption| window_reducer.reduceWindowAdopted(&transition, adoption),
        .update_window => |update| window_reducer.reduceWindowUpdated(&transition, update),
        .remove_window => |window_id| {
            window_reducer.reduceWindowRemoved(&transition, window_id);
            should_refresh_workspace_focus = true;
        },
        .assign_window_space => |assignment| {
            window_reducer.reduceWindowSpaceAssigned(&transition, assignment);
            should_refresh_workspace_focus = true;
        },
        .observe_window_tab_group => |observation| {
            window_reducer.reduceWindowTabGroupObserved(&transition, observation);
            should_refresh_workspace_focus = true;
        },
        .select_window_tab => |wid| transition.model.windows.selectTab(wid),
        .detach_window_tab => |detachment| {
            window_reducer.reduceWindowTabDetached(&transition, detachment);
            should_refresh_workspace_focus = true;
        },
        .record_workspace_focus => |focus| window_reducer.reduceWorkspaceFocusRecorded(&transition, focus),
        .replace_workspace_topology => |topology| {
            transition.model.workspace_topology = topology;
        },
        .focus_display => |display_id| {
            if (transition.model.workspace_topology.findDisplay(display_id) != null) {
                transition.model.workspace_topology.focused_display_id = display_id;
            }
        },
        .request_workspace_switch => |request| workspace_reducer.reduceWorkspaceSwitchRequest(&transition, request),
        .start_workspace_transition => |start| workspace_reducer.reduceWorkspaceTransitionStart(&transition, start),
        .complete_workspace_transition => |completion| workspace_reducer.reduceWorkspaceTransitionCompletion(&transition, completion),
        .workspace_transition_timer_fired => |timer| workspace_reducer.reduceWorkspaceTransitionTimer(&transition, timer),
        .adopt_new_window => |adoption| workspace_reducer.reduceNewWindowAdopted(&transition, adoption),
        .window_offscreen_observed => |window_id| {
            workspace_reducer.reduceWindowOffscreenObserved(&transition, window_id);
            should_refresh_workspace_focus = true;
        },
        .request_workspace_move => |request| workspace_reducer.reduceWorkspaceMoveRequest(&transition, request),
        .window_focus_observed => |observation| workspace_reducer.reduceWindowFocusObserved(&transition, observation),
        .request_pending_focus => workspace_reducer.reducePendingFocusRequest(&transition),
        .follow_focus_observed => |observation| workspace_reducer.reduceFollowFocusObserved(&transition, observation),
        .track_pending_role_window => |candidate| discovery_reducer.reducePendingRoleTracked(&transition, candidate),
        .pending_role_observed => |observation| discovery_reducer.reducePendingRoleObserved(&transition, observation),
        .track_deferred_window_candidate => |candidate| discovery_reducer.reduceDeferredWindowTracked(&transition, candidate),
        .untrack_deferred_window_candidate => |window_id| {
            _ = transition.model.deferred_window_candidates.remove(window_id);
        },
        .deferred_window_observed => |observation| discovery_reducer.reduceDeferredWindowObserved(&transition, observation),
        .deferred_window_promotion_failed => |window_id| discovery_reducer.reduceDeferredWindowPromotionFailed(&transition, window_id),
        .window_candidate_destroyed => |window_id| discovery_reducer.reduceWindowCandidateDestroyed(&transition, window_id),
        .untrack_window_candidates_for_process => |process_id| {
            transition.model.pending_role_windows.removeProcess(process_id);
            transition.model.deferred_window_candidates.removeProcess(process_id);
        },
        .track_app_launch_retry => |retry| discovery_reducer.reduceProcessRetryTracked(
            &transition,
            &transition.model.app_launch_retries,
            .app_launch_retries,
            retry,
        ),
        .app_launch_retry_timer_fired => |process_id| discovery_reducer.reduceAppLaunchRetryTimer(&transition, process_id),
        .track_focus_retry => |retry| discovery_reducer.reduceProcessRetryTracked(
            &transition,
            &transition.model.focus_retries,
            .focus_retries,
            retry,
        ),
        .untrack_focus_retry => |process_id| {
            _ = transition.model.focus_retries.remove(process_id);
        },
        .focus_retry_observed => |observation| discovery_reducer.reduceFocusRetryObserved(&transition, observation),
        .process_observed => |identity| process_reducer.reduceProcessObserved(&transition, identity),
        .process_terminated => |process_id| process_reducer.reduceProcessTerminated(&transition, process_id),
        .app_activated => |process_id| {
            if (process_id > 0) transition.model.active_process_id = process_id;
        },
        .activation_focus_observed => |focus| reduceActivationFocusObserved(&transition, focus),
        .display_changed => |change| {
            transition.model.display_resettle_due_at_ms = change.resettle_at_ms;
            const is_debounced = if (transition.model.last_display_change_at_ms) |previous|
                change.at_ms < previous +| display_event_debounce_ms
            else
                false;
            if (!is_debounced) {
                transition.model.last_display_change_at_ms = change.at_ms;
                transition.addEffect(.reconcile_displays);
            }
        },
        .display_resettle_timer_fired => |at_ms| workspace_reducer.reduceDisplayResettleTimer(&transition, at_ms),
        .configure_layout_interaction => |configuration| {
            transition.model.bsp_split_mode = configuration.split_mode;
            transition.model.bsp_insert_point = configuration.insert_point;
            transition.model.layout_kind = configuration.kind;
            transition.model.layout_insert_child = configuration.insert_child;
            transition.model.layout_split_ratio = configuration.split_ratio;
        },
        .observe_display_layouts => |display_layouts| transition.model.display_layouts = display_layouts.*,
        .toggle_split_mode => transition.model.bsp_split_mode = switch (transition.model.bsp_split_mode) {
            .auto => .horizontal,
            .horizontal => .vertical,
            .vertical => .auto,
        },
        .set_insert_point => |insert_point| transition.model.bsp_insert_point = insert_point,
        .focus_direction => |command| command_reducer.reduceFocusDirection(&transition, command),
        .swap_direction => |command| command_reducer.reduceSwapDirection(&transition, command),
        .set_window_mode => |command| command_reducer.reduceWindowModeCommand(&transition, command),
        .toggle_window_fullscreen => |command| command_reducer.reduceFullscreenCommand(&transition, command),
        .center_floating_window => |command| command_reducer.reduceCenterWindowCommand(&transition, command),
        .window_frame_command_result => |result| command_reducer.reduceWindowFrameCommandResult(&transition, result),
        .request_window_move => |request| command_reducer.reduceWindowMoveRequest(&transition, request),
        .pointer_down => |candidate_window_id| pointer_reducer.reducePointerDown(&transition, candidate_window_id),
        .pointer_dragged => pointer_reducer.reducePointerDragged(&transition),
        .pointer_geometry_reconcile_requested => |window_id| {
            if (transition.model.pointer_drag.active_window_id == window_id) {
                transition.model.pointer_drag.should_reconcile_on_drop = true;
            }
        },
        .drag_preview_observed => |observation| pointer_reducer.reduceDragPreviewObserved(&transition, observation),
        .clear_drag_preview => pointer_reducer.clearDragPreview(&transition),
        .pointer_up => pointer_reducer.reducePointerUp(&transition),
        .menu_tracking_observed => |observation| pointer_reducer.reduceMenuTrackingObserved(&transition, observation),
        .request_retile_all_displays => {
            transition.model.retile_request.all_displays = true;
            transition.model.retile_request.display_count = 0;
        },
        .request_retile_display => |display_id| workspace_reducer.reduceRetileDisplayRequested(transition.model, display_id),
        .flush_retile_requests => {
            const request = transition.model.retile_request;
            if (request.all_displays or request.display_count > 0) {
                transition.model.retile_request = .{};
                transition.addEffect(.{ .retile_requested = request });
            }
        },
        .request_cleanup_process => |process_id| reduceCleanupProcessRequested(&transition, process_id),
        .request_offscreen_cleanup => transition.model.cleanup_request.should_clean_offscreen = true,
        // The answer can arrive after a workspace transition began.
        .offscreen_window_list_observed => |process_id| workspace_reducer.reduceOffscreenWindowListObserved(&transition, process_id),
        .clear_cleanup_requests => transition.model.cleanup_request = .{},
        .flush_cleanup_requests => workspace_reducer.reduceCleanupRequestsFlushed(&transition),
        .rebuild_layout => |rebuild| layout_reducer.rebuild(&transition, rebuild),
        .layout_command => |command| {
            if (layout_reducer.applyEvent(&transition, command.event)) {
                workspace_reducer.reduceRetileDisplayRequested(transition.model, command.display_id);
            }
        },
        .geometry => |geometry_event| {
            if (geometry_mod.reduce(&transition.model.geometry, geometry_event)) |effect| {
                transition.addEffect(.{ .geometry = effect });
            }
        },
        .layout => |layout_event| {
            _ = layout_reducer.applyEvent(&transition, layout_event);
        },
    }

    if (should_refresh_workspace_focus) workspace_reducer.refreshWorkspaceFocus(transition.model);
    invariants.assertModel(transition.model);
    return transition;
}

/// Each app answers on its own queue, so an earlier activation's answer can
/// arrive after a later activation.
fn reduceActivationFocusObserved(transition: *Transition, focus: @FieldType(Event, "activation_focus_observed")) void {
    const active_process_id = transition.model.active_process_id;
    if (active_process_id == null or active_process_id.? != focus.process_id) {
        transition.addEffect(.{ .activation_focus_stale = .{
            .process_id = focus.process_id,
            .active_process_id = active_process_id,
        } });
        return;
    }
    transition.addEffect(.{ .activation_focus_accepted = .{
        .process_id = focus.process_id,
        .window_id = focus.window_id,
    } });
}

fn reduceCleanupProcessRequested(transition: *Transition, process_id: i32) void {
    if (process_id <= 0) return;
    for (transition.model.cleanup_request.process_ids[0..transition.model.cleanup_request.process_count]) |existing| {
        if (existing == process_id) return;
    }
    if (transition.model.cleanup_request.process_count == transition.model.cleanup_request.process_ids.len) {
        transition.model.cleanup_request.should_clean_offscreen = true;
        transition.addEffect(.{ .cleanup_request_overflow = process_id });
        return;
    }
    transition.model.cleanup_request.process_ids[transition.model.cleanup_request.process_count] = process_id;
    transition.model.cleanup_request.process_count += 1;
}

// Value-in/value-out view of `reduce`, so tests can keep chaining models and
// comparing before/after states.
const TestTransition = struct {
    model: Model,
    effects: [model_mod.max_effects]model_mod.Effect,
    effect_count: u8,
};

fn reduceCopy(model: Model, event: Event) TestTransition {
    var next = model;
    const transition = reduce(&next, event);
    return .{ .model = next, .effects = transition.effects, .effect_count = transition.effect_count };
}

fn initializedModel(ids: []const DisplayId, count: u8) Model {
    var model: Model = .{};
    model.configureWorkspaces(ids, count);
    return model;
}

fn switchRequest(model: *const Model, display_id: DisplayId, workspace_id: WorkspaceId, at_ms: TimestampMs) Event {
    return .{ .request_workspace_switch = .{
        .target = model.spaceForWorkspace(display_id, workspace_id).?,
        .at_ms = at_ms,
    } };
}

fn followFocusObservation(model: *const Model, target_key: SpaceKey, is_target_visible: bool) Event {
    return .{ .follow_focus_observed = .{
        .process_id = 10,
        .window_id = 41,
        .leader_window_id = 40,
        .source = .ax,
        .target = model.space(target_key).?,
        .is_target_visible = is_target_visible,
        .at_ms = 100,
    } };
}

fn windowFocusObservation(
    model: *const Model,
    process_id: i32,
    window_id: WindowId,
    source: FocusEventSource,
    target_key: SpaceKey,
    is_target_visible: bool,
    pending_transition_epoch: ?Epoch,
) Event {
    return .{ .window_focus_observed = .{
        .process_id = process_id,
        .window_id = window_id,
        .source = source,
        .target = model.space(target_key).?,
        .is_target_visible = is_target_visible,
        .at_ms = 300,
        .pending_transition_epoch = pending_transition_epoch,
    } };
}

fn testLayoutInsertion(kind: tiling_mod.LayoutKind) LayoutInsertion {
    return .{
        .kind = kind,
        .options = .{
            .split_mode = .horizontal,
            .child = .second,
        },
    };
}

test "workspace summaries preserve globally unique active workspaces" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 22 });
    catalog.add(.{ .key = .{ .id = 3 }, .workspace_id = 3, .display_id = 11 });

    var topology: WorkspaceTopology = .{};
    topology.addDisplay(.{ .display_id = 11, .active_workspace_id = 1 });
    topology.addDisplay(.{ .display_id = 22, .active_workspace_id = 2 });
    topology.focused_display_id = 22;

    var model: Model = .{
        .spaces = catalog,
        .workspace_topology = topology,
    };
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = .{ .id = 1 },
    } }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 201,
        .process_id = 2001,
        .space_key = .{ .id = 2 },
    } }).model;
    const summaries = model.workspaceSummaries(3);

    try testing.expectEqual(@as(u32, 1), summaries[0].window_count);
    try testing.expect(summaries[0].is_active);
    try testing.expect(!summaries[0].is_focused);
    try testing.expectEqual(@as(u32, 1), summaries[1].window_count);
    try testing.expect(summaries[1].is_active);
    try testing.expect(summaries[1].is_focused);
}

test "adoption fills empty workspace focus without replacing it" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;

    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = .{ .id = 1 },
    } }).model;
    try testing.expectEqual(@as(?WindowId, 101), model.focusedWorkspaceWindow(1));

    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 1002,
        .space_key = .{ .id = 1 },
    } }).model;
    try testing.expectEqual(@as(?WindowId, 101), model.focusedWorkspaceWindow(1));
}

test "workspace process ids are deduplicated and exclude suppressed windows" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });

    var model: Model = .{ .spaces = catalog };
    try testing.expect(model.windows.put(.{
        .window_id = 1,
        .process_id = 1001,
        .space_key = .{ .id = 1 },
    }));
    try testing.expect(model.windows.put(.{
        .window_id = 2,
        .process_id = 1001,
        .space_key = .{ .id = 1 },
    }));
    try testing.expect(model.windows.put(.{
        .window_id = 3,
        .process_id = 2002,
        .space_key = .{ .id = 1 },
        .is_suppressed = true,
    }));
    try testing.expect(model.windows.put(.{
        .window_id = 4,
        .process_id = 3003,
        .space_key = .{ .id = 2 },
    }));

    var process_ids: [2]i32 = undefined;
    const first = model.workspaceProcessIds(1, &process_ids);
    const second = model.workspaceProcessIds(2, process_ids[first.len..]);
    try testing.expectEqualSlices(i32, &.{1001}, first);
    try testing.expectEqualSlices(i32, &.{3003}, second);
}

test "window catalog owns identity and Space membership" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });
    const model: Model = .{ .spaces = catalog };

    const first = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = .{ .id = 1 },
        .frame = .{ .x = 10, .y = 20, .width = 800, .height = 600 },
        .mode = .floating,
        .float_frame = .{ .x = 10, .y = 20, .width = 800, .height = 600 },
    } });
    const second = reduceCopy(first.model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 1002,
        .space_key = .{ .id = 1 },
    } });

    try testing.expect(model.window(101) == null);
    try testing.expectEqual(@as(u16, 2), second.model.windows.countInSpace(.{ .id = 1 }));
    try testing.expectEqual(@as(i32, 1001), second.model.window(101).?.process_id);
    const initial_snapshot = second.model.windowSnapshot(101).?;
    try testing.expectEqual(window_mod.WindowMode.floating, initial_snapshot.mode);
    try testing.expectEqual(@as(f64, 800), initial_snapshot.frame.width);
    try testing.expect(second.model.geometry.get(101).?.observed.?.approxEqual(
        initial_snapshot.frame,
        window_mod.Window.Frame.tolerance,
    ));

    var updated_window = initial_snapshot;
    updated_window.frame.x = 30;
    updated_window.is_fullscreen = true;
    const updated = reduceCopy(second.model, .{ .update_window = .{ .window = updated_window } });
    try testing.expectEqual(@as(f64, 30), updated.model.window(101).?.frame.x);
    try testing.expect(updated.model.window(101).?.is_fullscreen);

    const assigned = reduceCopy(updated.model, .{ .assign_window_space = .{
        .window_id = 101,
        .space_key = .{ .id = 2 },
    } });
    try testing.expectEqual(@as(u16, 1), assigned.model.windows.countInSpace(.{ .id = 1 }));
    try testing.expectEqual(@as(u16, 1), assigned.model.windows.countInSpace(.{ .id = 2 }));
    try testing.expect(assigned.model.window(101).?.space_key.eql(.{ .id = 2 }));

    const removed = reduceCopy(assigned.model, .{ .remove_window = 102 });
    try testing.expect(removed.model.window(102) == null);
    try testing.expect(removed.model.geometry.get(102) == null);
    try testing.expectEqual(@as(u16, 1), removed.model.windows.count);
    try testing.expectEqual(@as(u8, 1), removed.effect_count);
    try testing.expectEqual(@as(WindowId, 102), removed.effects[0].window_removed.window_id);
    try testing.expectEqual(@as(i32, 1002), removed.effects[0].window_removed.process_id);

    const unknown = reduceCopy(removed.model, .{ .remove_window = 102 });
    try testing.expectEqual(@as(u8, 0), unknown.effect_count);
}

test "window lifecycle transitions update catalog geometry focus and layout atomically" {
    const testing = std.testing;
    const first_space: SpaceKey = .{ .id = 1 };
    const second_space: SpaceKey = .{ .id = 2 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = first_space, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = second_space, .workspace_id = 2, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };

    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = first_space,
        .frame = .{ .x = 10, .y = 20, .width = 800, .height = 600 },
    } }).model;
    try testing.expect(model.window(101) != null);
    try testing.expect(model.geometry.get(101) != null);
    try testing.expect(model.layout.contains(first_space, 101));

    var window = model.windowSnapshot(101).?;
    window.mode = .floating;
    model = reduceCopy(model, .{ .update_window = .{ .window = window } }).model;
    try testing.expectEqual(window_mod.WindowMode.floating, model.window(101).?.mode);
    try testing.expect(!model.layout.contains(first_space, 101));

    window.mode = .tiled;
    model = reduceCopy(model, .{ .update_window = .{
        .window = window,
    } }).model;
    model = reduceCopy(model, .{ .record_workspace_focus = .{
        .workspace_id = 1,
        .window_id = 101,
    } }).model;
    try testing.expectEqual(window_mod.WindowMode.tiled, model.window(101).?.mode);
    try testing.expect(model.layout.contains(first_space, 101));

    model = reduceCopy(model, .{ .assign_window_space = .{
        .window_id = 101,
        .space_key = second_space,
    } }).model;
    try testing.expect(model.window(101).?.space_key.eql(second_space));
    try testing.expect(!model.layout.contains(first_space, 101));
    try testing.expect(model.layout.contains(second_space, 101));
    try testing.expectEqual(@as(?WindowId, null), model.focusedWorkspaceWindow(1));

    model = reduceCopy(model, .{ .record_workspace_focus = .{
        .workspace_id = 2,
        .window_id = 101,
    } }).model;
    try testing.expectEqual(@as(?WindowId, 101), model.focusedWorkspaceWindow(2));

    model = reduceCopy(model, .{ .remove_window = 101 }).model;
    try testing.expect(model.window(101) == null);
    try testing.expect(model.geometry.get(101) == null);
    try testing.expect(!model.layout.contains(second_space, 101));
    try testing.expectEqual(@as(?WindowId, null), model.focusedWorkspaceWindow(2));
}

test "layout rebuild replaces every Space atomically" {
    const testing = std.testing;
    const space_key: SpaceKey = .{ .id = 1 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = space_key, .workspace_id = 1, .display_id = 11 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;

    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = space_key,
    } }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 1002,
        .space_key = space_key,
    } }).model;

    var rebuild: LayoutRebuild = .{
        .kind = .dwindle,
        .split_mode = .horizontal,
        .insert_child = .second,
        .insert_point = .last,
        .split_ratio = 0.5,
    };
    try testing.expect(rebuild.addSpace(space_key, .{ .x = 0, .y = 0, .width = 1000, .height = 800 }, 8));
    var transition = reduceCopy(model, .{ .rebuild_layout = &rebuild });

    try testing.expectEqual(tiling_mod.LayoutKind.dwindle, transition.model.layout.layoutKind(space_key).?);
    try testing.expect(transition.model.layout.contains(space_key, 101));
    try testing.expect(transition.model.layout.contains(space_key, 102));

    try testing.expect(rebuild.addSpace(.{ .id = 2 }, null, 8));
    transition = reduceCopy(model, .{ .rebuild_layout = &rebuild });
    try testing.expectEqual(tiling_mod.LayoutKind.bsp, transition.model.layout.layoutKind(space_key).?);
    try testing.expect(transition.model.layout.contains(space_key, 101));
    try testing.expect(transition.model.layout.contains(space_key, 102));
}

test "layout rejection leaves window adoption unchanged" {
    const testing = std.testing;
    const space_key: SpaceKey = .{ .id = 1 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = space_key, .workspace_id = 1, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };

    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = space_key,
    } }).model;
    // The space's layout is BSP; a dwindle insertion cannot join it.
    model.layout_kind = .dwindle;
    const rejected = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 1002,
        .space_key = space_key,
    } });

    try testing.expectEqual(@as(u8, 1), rejected.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).layout, std.meta.activeTag(rejected.effects[0]));
    try testing.expect(rejected.model.window(102) == null);
    try testing.expect(rejected.model.geometry.get(102) == null);
    try testing.expect(rejected.model.layout.contains(space_key, 101));
    try testing.expect(!rejected.model.layout.contains(space_key, 102));
    try testing.expectEqual(@as(usize, 1), rejected.model.layout.windowCount(space_key));
}

test "cross-domain validation rejects ownership divergence" {
    const testing = std.testing;
    const first_space: SpaceKey = .{ .id = 1 };
    const second_space: SpaceKey = .{ .id = 2 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = first_space, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = second_space, .workspace_id = 2, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = first_space,
    } }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 1001,
        .space_key = first_space,
    } }).model;
    try testing.expect(invariants.crossDomainStateIsValid(&model));

    var invalid = model;
    invalid.geometry.forget(101);
    try testing.expect(!invariants.crossDomainStateIsValid(&invalid));

    invalid = model;
    try invalid.geometry.seedObserved(999, .{ .x = 0, .y = 0, .width = 1, .height = 1 });
    try testing.expect(!invariants.crossDomainStateIsValid(&invalid));

    invalid = model;
    invalid.windows.entries[0].space_key = second_space;
    try testing.expect(!invariants.crossDomainStateIsValid(&invalid));

    invalid = model;
    invalid.windows.entries[0].space_key = .{ .id = 99 };
    try testing.expect(!invariants.crossDomainStateIsValid(&invalid));

    invalid = model;
    invalid.windows.entries[0].mode = .floating;
    try testing.expect(!invariants.crossDomainStateIsValid(&invalid));

    var group: WindowTabGroupObservation = .{
        .leader_window_id = 101,
        .active_window_id = 102,
    };
    try testing.expect(group.addMember(101));
    try testing.expect(group.addMember(102));
    model = reduceCopy(model, .{ .observe_window_tab_group = &group }).model;
    try testing.expect(invariants.crossDomainStateIsValid(&model));

    invalid = model;
    try testing.expect(tiling_mod.reduce(&invalid.layout, .{ .insert = .{
        .space_key = first_space,
        .kind = .bsp,
        .window_id = 102,
        .options = testLayoutInsertion(.bsp).options,
    } }) == null);
    try testing.expect(!invariants.crossDomainStateIsValid(&invalid));
}

test "tab transitions transfer layout ownership atomically" {
    const testing = std.testing;
    const space_key: SpaceKey = .{ .id = 1 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = space_key, .workspace_id = 1, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };

    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = space_key,
    } }).model;
    var group: WindowTabGroupObservation = .{
        .leader_window_id = 101,
        .active_window_id = 102,
    };
    try testing.expect(group.addMember(101));
    try testing.expect(group.addMember(102));
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 1001,
        .space_key = space_key,
        .tab_group = &group,
    } }).model;

    try testing.expectEqual(@as(usize, 1), model.layout.windowCount(space_key));
    try testing.expect(model.layout.contains(space_key, 101));
    try testing.expect(!model.layout.contains(space_key, 102));
    try testing.expectEqual(@as(WindowId, 101), model.windowTabLeader(102));

    model = reduceCopy(model, .{ .detach_window_tab = .{
        .window_id = 102,
    } }).model;
    try testing.expectEqual(@as(usize, 2), model.layout.windowCount(space_key));
    try testing.expect(model.layout.contains(space_key, 101));
    try testing.expect(model.layout.contains(space_key, 102));
    try testing.expectEqual(@as(WindowId, 102), model.windowTabLeader(102));

    model = reduceCopy(model, .{ .observe_window_tab_group = &group }).model;
    model = reduceCopy(model, .{ .remove_window = 101 }).model;
    try testing.expectEqual(@as(usize, 1), model.layout.windowCount(space_key));
    try testing.expect(!model.layout.contains(space_key, 101));
    try testing.expect(model.layout.contains(space_key, 102));
    try testing.expectEqual(@as(WindowId, 102), model.windowTabLeader(102));
}

test "adoption with a rejected tab group leaves the model untouched" {
    const testing = std.testing;
    const space_key: SpaceKey = .{ .id = 1 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = space_key, .workspace_id = 1, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };

    _ = reduce(&model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = space_key,
    } });
    // The new window belongs to another process, so the group is invalid.
    var group: WindowTabGroupObservation = .{
        .leader_window_id = 101,
        .active_window_id = 102,
    };
    try testing.expect(group.addMember(101));
    try testing.expect(group.addMember(102));

    const before = model;
    const transition = reduce(&model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 2002,
        .space_key = space_key,
        .tab_group = &group,
    } });

    try testing.expectEqual(@as(u8, 1), transition.effect_count);
    try testing.expectEqual(model_mod.WindowCatalogRejectionReason.invalid_tab_group, transition.effects[0].window_catalog_rejected.reason);
    try testing.expectEqual(@as(WindowId, 102), transition.effects[0].window_catalog_rejected.window_id);
    try testing.expect(model.window(102) == null);
    try testing.expect(model.geometry.get(102) == null);
    try testing.expect(!model.layout.contains(space_key, 102));
    try testing.expectEqual(before.windows.count, model.windows.count);
    try testing.expectEqual(before.layout.windowCount(space_key), model.layout.windowCount(space_key));
}

test "tab grouping reconciles workspace and layout ownership atomically" {
    const testing = std.testing;
    const first_space: SpaceKey = .{ .id = 1 };
    const second_space: SpaceKey = .{ .id = 2 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = first_space, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = second_space, .workspace_id = 2, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = first_space,
    } }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 1001,
        .space_key = second_space,
    } }).model;

    var group: WindowTabGroupObservation = .{
        .leader_window_id = 101,
        .active_window_id = 101,
    };
    try testing.expect(group.addMember(101));
    try testing.expect(group.addMember(102));
    model = reduceCopy(model, .{ .observe_window_tab_group = &group }).model;

    try testing.expect(model.window(102).?.space_key.eql(first_space));
    try testing.expectEqual(@as(WindowId, 101), model.windowTabLeader(102));
    try testing.expect(model.layout.contains(first_space, 101));
    try testing.expect(!model.layout.contains(second_space, 102));
    try testing.expectEqual(@as(usize, 0), model.layout.windowCount(second_space));
}

test "workspace focus memory follows window lifecycle" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };

    for ([_]WindowId{ 101, 102 }) |window_id| {
        model = reduceCopy(model, .{ .adopt_window = .{
            .window_id = window_id,
            .process_id = 1001,
            .space_key = .{ .id = 1 },
        } }).model;
        model = reduceCopy(model, .{ .record_workspace_focus = .{
            .workspace_id = 1,
            .window_id = window_id,
        } }).model;
    }

    model = reduceCopy(model, .{ .remove_window = 102 }).model;
    try testing.expectEqual(@as(?WindowId, 101), model.focusedWorkspaceWindow(1));

    model = reduceCopy(model, .{ .assign_window_space = .{
        .window_id = 101,
        .space_key = .{ .id = 2 },
    } }).model;
    try testing.expectEqual(@as(?WindowId, null), model.focusedWorkspaceWindow(1));
    try testing.expectEqual(@as(?WindowId, null), model.focusedWorkspaceWindow(2));

    model = reduceCopy(model, .{ .record_workspace_focus = .{
        .workspace_id = 2,
        .window_id = 101,
    } }).model;
    try testing.expectEqual(@as(?WindowId, 101), model.focusedWorkspaceWindow(2));
}

test "window catalog rejects invalid lifecycle events" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    const model: Model = .{ .spaces = catalog };

    const invalid = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 0,
        .process_id = 1001,
        .space_key = .{ .id = 1 },
    } });
    try testing.expectEqual(@as(u8, 1), invalid.effect_count);
    try testing.expectEqual(
        WindowCatalogRejectionReason.invalid_window,
        invalid.effects[0].window_catalog_rejected.reason,
    );

    const missing_space = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = .{ .id = 2 },
    } });
    try testing.expectEqual(
        WindowCatalogRejectionReason.space_missing,
        missing_space.effects[0].window_catalog_rejected.reason,
    );

    const missing_window = reduceCopy(model, .{ .assign_window_space = .{
        .window_id = 101,
        .space_key = .{ .id = 1 },
    } });
    try testing.expectEqual(
        WindowCatalogRejectionReason.window_missing,
        missing_window.effects[0].window_catalog_rejected.reason,
    );

    const adopted = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = .{ .id = 1 },
    } });
    const duplicate = reduceCopy(adopted.model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = .{ .id = 1 },
    } });
    try testing.expectEqual(
        WindowCatalogRejectionReason.window_exists,
        duplicate.effects[0].window_catalog_rejected.reason,
    );
}

test "window catalog owns tab identity and group Space assignment" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };
    for ([_]WindowId{ 101, 102, 103 }) |window_id| {
        model = reduceCopy(model, .{ .adopt_window = .{
            .window_id = window_id,
            .process_id = 1001,
            .space_key = .{ .id = 1 },
        } }).model;
    }

    var group: WindowTabGroupObservation = .{
        .leader_window_id = 101,
        .active_window_id = 102,
    };
    try testing.expect(group.addMember(101));
    try testing.expect(group.addMember(102));
    try testing.expect(group.addMember(103));
    model = reduceCopy(model, .{ .observe_window_tab_group = &group }).model;

    try testing.expectEqual(@as(WindowId, 101), model.window(103).?.tab_leader_window_id);
    try testing.expect(model.window(101).?.is_suppressed);
    try testing.expect(!model.window(102).?.is_suppressed);
    try testing.expect(model.window(103).?.is_suppressed);

    model = reduceCopy(model, .{ .assign_window_space = .{
        .window_id = 103,
        .space_key = .{ .id = 2 },
    } }).model;
    try testing.expectEqual(@as(u16, 3), model.windows.countInSpace(.{ .id = 2 }));

    model = reduceCopy(model, .{ .select_window_tab = 103 }).model;
    var leaders = model.windows.leaders(.{ .id = 2 });
    try testing.expectEqual(@as(WindowId, 101), leaders.next().?.window_id);
    try testing.expect(leaders.next() == null);
    var window_ids: [max_managed_windows]WindowId = undefined;
    try testing.expectEqualSlices(WindowId, &.{101}, model.windowTabGroupLeaderIds(&window_ids));
    try testing.expectEqual(@as(WindowId, 103), model.windowTabActive(101));
    try testing.expect(model.window(102).?.is_suppressed);
    try testing.expect(!model.window(103).?.is_suppressed);

    model = reduceCopy(model, .{ .detach_window_tab = .{ .window_id = 102 } }).model;
    try testing.expectEqual(@as(WindowId, 102), model.windowTabLeader(102));
    try testing.expect(!model.window(102).?.is_suppressed);
    try testing.expectEqual(@as(WindowId, 101), model.windowTabLeader(103));
    try testing.expectEqual(@as(WindowId, 103), model.windowTabActive(101));
}

test "removing a tab leader leaves valid standalone identities" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };
    for ([_]WindowId{ 101, 102 }) |window_id| {
        model = reduceCopy(model, .{ .adopt_window = .{
            .window_id = window_id,
            .process_id = 1001,
            .space_key = .{ .id = 1 },
        } }).model;
    }
    var group: WindowTabGroupObservation = .{
        .leader_window_id = 101,
        .active_window_id = 102,
    };
    try testing.expect(group.addMember(101));
    try testing.expect(group.addMember(102));
    model = reduceCopy(model, .{ .observe_window_tab_group = &group }).model;

    model = reduceCopy(model, .{ .remove_window = 101 }).model;

    const survivor = model.window(102).?;
    try testing.expectEqual(@as(WindowId, 102), survivor.tab_leader_window_id);
    try testing.expect(!survivor.is_suppressed);
}

test "removing a tab leader preserves a surviving group" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    var model: Model = .{ .spaces = catalog };
    for ([_]WindowId{ 101, 102, 103 }) |window_id| {
        model = reduceCopy(model, .{ .adopt_window = .{
            .window_id = window_id,
            .process_id = 1001,
            .space_key = .{ .id = 1 },
        } }).model;
    }
    var group: WindowTabGroupObservation = .{
        .leader_window_id = 101,
        .active_window_id = 103,
    };
    try testing.expect(group.addMember(101));
    try testing.expect(group.addMember(102));
    try testing.expect(group.addMember(103));
    model = reduceCopy(model, .{ .observe_window_tab_group = &group }).model;

    model = reduceCopy(model, .{ .remove_window = 101 }).model;

    try testing.expectEqual(@as(WindowId, 102), model.windowTabLeader(103));
    try testing.expectEqual(@as(WindowId, 103), model.windowTabActive(102));
    const snapshot = model.windowTabGroup(102).?;
    try testing.expectEqual(@as(u16, 2), snapshot.member_count);
}

test "captured macOS 27 swipe advances past another display's workspace" {
    const testing = std.testing;
    var model = initializedModel(&.{ 1, 2 }, 3);
    const settings: swipe.Settings = .{ .reverse = false, .macos_major = 27 };
    var swipe_reduction = reduceSwipeInput(&model, .{
        .event = .{ .dock = .{ .phase = .began, .progress = 0.015228271484375, .velocity_x = 0 } },
        .settings = settings,
    });
    model.swipe = swipe_reduction.state;
    swipe_reduction = reduceSwipeInput(&model, .{
        .event = .{ .dock = .{ .phase = .changed, .progress = 0.046661376953125, .velocity_x = 0 } },
        .settings = settings,
    });
    try testing.expectEqual(swipe.Disposition.consume, swipe_reduction.result.disposition);
    try testing.expectEqual(swipe.Direction.next, swipe_reduction.result.direction.?);
    const target = swipe_reduction.workspace_target.?;
    try testing.expectEqual(@as(WorkspaceId, 3), target.workspace_id);

    const transition = reduceCopy(model, .{ .request_workspace_switch = .{ .target = target, .at_ms = 110 } });
    try testing.expectEqual(@as(?WorkspaceId, 3), transition.model.activeWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 2), transition.model.activeWorkspace(2));
    try testing.expect(transition.effect_count > 0);
}

test "swipe reduction consumes native gesture at a workspace boundary" {
    const testing = std.testing;
    const settings: swipe.Settings = .{ .reverse = false, .macos_major = 27 };
    var model = initializedModel(&.{1}, 3);
    model = reduceCopy(model, .{ .request_workspace_switch = .{
        .target = model.logicalWorkspace(1).?,
        .at_ms = 100,
    } }).model;
    try testing.expectEqual(@as(?WorkspaceId, 1), model.activeWorkspace(1));
    var swipe_reduction = reduceSwipeInput(&model, .{
        .event = .{ .dock = .{ .phase = .began, .progress = 0, .velocity_x = 0 } },
        .settings = settings,
    });
    model.swipe = swipe_reduction.state;
    swipe_reduction = reduceSwipeInput(&model, .{
        .event = .{ .dock = .{ .phase = .changed, .progress = -0.1, .velocity_x = 0 } },
        .settings = settings,
    });
    try testing.expectEqual(swipe.Disposition.consume, swipe_reduction.result.disposition);
    try testing.expectEqual(swipe.Direction.previous, swipe_reduction.result.direction.?);
    try testing.expect(swipe_reduction.workspace_target == null);
}

test "off-screen cleanup judges only windows on a settled, shown Space" {
    const testing = std.testing;
    var model = initializedModel(&.{1}, 3);
    adoptTestWindows(&model, &.{ 1, 2 });

    var copy = model;
    const listed = reduce(&copy, .{ .offscreen_window_list_observed = 1001 });
    try testing.expectEqualSlices(WindowId, &.{1}, listed.effects[0].clean_offscreen_windows.windowIds());
    copy = model;
    try expectEffectTags(reduce(&copy, .{ .offscreen_window_list_observed = 1002 }), &.{});

    // Apps list only windows on shown Spaces.
    copy = model;
    _ = reduce(&copy, .{ .window_offscreen_observed = 2 });
    try testing.expect(copy.window(2) != null);

    // The display may have just moved: wait for the topology.
    copy = model;
    _ = reduce(&copy, .{ .display_changed = .{ .at_ms = 100, .resettle_at_ms = 200 } });
    _ = reduce(&copy, .{ .window_offscreen_observed = 1 });
    try testing.expect(copy.window(1) != null);

    copy = model;
    _ = reduce(&copy, .{ .window_offscreen_observed = 1 });
    try testing.expect(copy.window(1) == null);
}

test "new window joins its rule's workspace, followed when its app is active" {
    const testing = std.testing;
    var model = initializedModel(&.{1}, 3);
    // Workspace 2 remembers another window until the followed one lands.
    adoptTestWindows(&model, &.{2});
    const adoption: NewWindowAdoption = .{
        .window_id = 500,
        .process_id = 1500,
        .frame = .{ .x = 0, .y = 0, .width = 800, .height = 600 },
        .mode = .tiled,
        .source = model.space(.{ .id = 1 }).?,
        .rule_workspace_id = 2,
        .at_ms = 100,
    };

    model.active_process_id = 1;
    var background = reduceCopy(model, .{ .adopt_new_window = adoption }).model;
    try testing.expect(background.window(500).?.space_key.eql(.{ .id = 2 }));
    try testing.expect(background.workspace_transition == null);

    var unruled = adoption;
    unruled.rule_workspace_id = null;
    background = reduceCopy(model, .{ .adopt_new_window = unruled }).model;
    try testing.expect(background.window(500).?.space_key.eql(.{ .id = 1 }));

    model.active_process_id = 1500;
    const followed = reduce(&model, .{ .adopt_new_window = adoption });
    try expectEffectTags(followed, &.{ .workspace_transition_started, .workspace_switch_ready });
    try testing.expectEqual(@as(?WindowId, 500), followed.effects[1].workspace_switch_ready.follow_window_id);
    try testing.expectEqual(@as(?WindowId, 500), model.focusedWorkspaceWindow(2));
    try testing.expectEqual(@as(?WorkspaceId, 2), model.activeWorkspace(1));
}

fn workspaceMoveRequest(model: *const Model, target: DisplayChoice, at_ms: TimestampMs) Event {
    var order: DisplayOrder = .{};
    for (model.workspace_topology.displays[0..model.workspace_topology.display_count]) |display| {
        order.display_ids[order.display_count] = display.display_id;
        order.display_count += 1;
    }
    return .{ .request_workspace_move = .{
        .command = .{ .target = target, .display_order = order },
        .at_ms = at_ms,
    } };
}

/// One window per listed Space, with the Space's ID, focused on its workspace.
fn adoptTestWindows(model: *Model, space_ids: []const u64) void {
    for (space_ids) |space_id| {
        const window_id: WindowId = @intCast(space_id);
        _ = reduce(model, .{ .adopt_window = .{
            .window_id = window_id,
            .process_id = @intCast(space_id + 1000),
            .space_key = .{ .id = space_id },
        } });
        _ = reduce(model, .{ .record_workspace_focus = .{
            .workspace_id = model.space(.{ .id = space_id }).?.workspace_id,
            .window_id = window_id,
        } });
    }
}

fn expectEffectTags(transition: Transition, expected: []const std.meta.Tag(Effect)) !void {
    try std.testing.expectEqual(expected.len, transition.effect_count);
    for (expected, transition.effects[0..transition.effect_count]) |tag, effect| {
        try std.testing.expectEqual(tag, std.meta.activeTag(effect));
    }
}

test "switches commit immediately and traversal stays on the focused display" {
    const testing = std.testing;
    var model = initializedModel(&.{ 11, 22 }, 4);
    try testing.expectEqual(@as(u64, 3), model.adjacentWorkspace(11, .next).?.key.id);
    try testing.expect(model.adjacentWorkspace(22, .next) == null);
    const switched = reduce(&model, switchRequest(&model, 11, 3, 100));
    try expectEffectTags(switched, &.{ .workspace_transition_started, .workspace_switch_ready });
    try testing.expectEqual(WorkspaceTransitionCompletionReason.empty_workspace, model.workspace_transition.?.completion_reason.?);
    try testing.expectEqual(@as(u64, 1), model.adjacentWorkspace(11, .previous).?.key.id);
    _ = reduce(&model, switchRequest(&model, 11, 4, 110));
    try testing.expectEqual(@as(?WorkspaceId, 4), model.activeWorkspace(11));
    try testing.expectEqual(@as(?WorkspaceId, 2), model.activeWorkspace(22));
}

test "workspace move backfills or trades the last workspace without rekeying windows" {
    const testing = std.testing;
    var model = initializedModel(&.{ 11, 22 }, 3);
    adoptTestWindows(&model, &.{ 1, 2, 3 });
    const moved = reduce(&model, workspaceMoveRequest(&model, .next, 100));
    try expectEffectTags(moved, &.{ .workspace_transition_started, .workspace_switch_ready });
    try testing.expectEqual(@as(?DisplayId, 22), model.focusedDisplay());
    try testing.expectEqual(@as(?WorkspaceId, 3), model.activeWorkspace(11));
    try testing.expectEqual(@as(?WorkspaceId, 1), model.activeWorkspace(22));
    try testing.expectEqual(@as(DisplayId, 22), model.logicalWorkspace(2).?.display_id);
    _ = reduce(&model, .{ .focus_display = 11 });
    _ = reduce(&model, workspaceMoveRequest(&model, .previous, 110));
    try testing.expectEqual(@as(?WorkspaceId, 1), model.activeWorkspace(11));
    try testing.expectEqual(@as(?WorkspaceId, 3), model.activeWorkspace(22));
    try testing.expect(model.layout.contains(.{ .id = 3 }, 3));
    try testing.expectEqual(@as(?WindowId, 3), model.focusedWorkspaceWindow(3));
    try expectEffectTags(reduce(&model, workspaceMoveRequest(&model, .{ .slot = 4 }, 120)), &.{});
}

test "hotplug preserves surviving displays, focus, and layout by workspace number" {
    const testing = std.testing;
    var model = initializedModel(&.{ 11, 22 }, 4);
    adoptTestWindows(&model, &.{ 1, 2, 3, 4 });
    _ = reduce(&model, switchRequest(&model, 11, 3, 100));
    model.configureWorkspaces(&.{ 22, 11 }, 4);
    try testing.expectEqual(@as(?DisplayId, 11), model.focusedDisplay());
    try testing.expectEqual(@as(?WorkspaceId, 3), model.activeWorkspace(11));
    try testing.expectEqual(@as(DisplayId, 11), model.logicalWorkspace(4).?.display_id);
    model.configureWorkspaces(&.{11}, 4);
    try testing.expectEqual(@as(DisplayId, 11), model.logicalWorkspace(2).?.display_id);
    try testing.expect(model.layout.contains(.{ .id = 2 }, 2));
    model.configureWorkspaces(&.{ 11, 33 }, 4);
    try testing.expectEqual(@as(?WorkspaceId, 3), model.activeWorkspace(11));
    try testing.expectEqual(@as(?WorkspaceId, 4), model.activeWorkspace(33));
    model.configureWorkspaces(&.{11}, 1);
    try testing.expectEqual(@as(usize, 4), model.layout.windowCount(.{ .id = 1 }));
    try testing.expect(model.workspace_transition == null);
    invariants.assertModel(&model);
}

test "workspace and focused display are reducer owned" {
    const testing = std.testing;
    var model = initializedModel(&.{ 11, 22 }, 3);
    _ = reduce(&model, switchRequest(&model, 11, 3, 100));
    const transition = reduceCopy(model, .{ .focus_display = 22 });

    try testing.expectEqual(@as(?WorkspaceId, 3), transition.model.activeWorkspace(11));
    try testing.expectEqual(@as(?WorkspaceId, 2), transition.model.activeWorkspace(22));
    try testing.expectEqual(@as(?DisplayId, 22), transition.model.focusedDisplay());
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
}

test "off-screen cleanup waits out a workspace transition" {
    const testing = std.testing;
    var model = initializedModel(&.{1}, 3);
    adoptTestWindows(&model, &.{1});

    var transition = reduceCopy(model, .{ .offscreen_window_list_observed = 1001 });
    try testing.expectEqual(@as(i32, 1001), transition.effects[0].clean_offscreen_windows.process_id);

    const switching = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 2 }).?,
        .at_ms = 100,
    } }).model;
    transition = reduceCopy(switching, .{ .offscreen_window_list_observed = 1001 });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
}

test "workspace transition settles from explicit focus and time events" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });

    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    var transition = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 2 }).?,
        .at_ms = 100,
    } });
    model = transition.model;
    const epoch = model.workspace_transition.?.epoch;

    try testing.expect(model.workspace_transition.?.target.key.eql(.{ .id = 2 }));
    try testing.expectEqual(@as(TimestampMs, 500), model.workspace_transition.?.deadline_at_ms);
    try testing.expectEqual(std.meta.Tag(Effect).workspace_transition_started, std.meta.activeTag(transition.effects[0]));

    transition = reduceCopy(model, .{ .complete_workspace_transition = .{
        .epoch = epoch,
        .reason = .focus_accepted,
        .at_ms = 250,
    } });
    model = transition.model;
    try testing.expectEqual(WorkspaceTransitionCompletionReason.focus_accepted, model.workspace_transition.?.completion_reason.?);
    try testing.expectEqual(@as(TimestampMs, 650), model.workspace_transition.?.deadline_at_ms);

    transition = reduceCopy(model, .{ .workspace_transition_timer_fired = .{
        .epoch = epoch,
        .at_ms = 649,
    } });
    try testing.expect(transition.model.isWorkspaceTransitionActive());
    try testing.expectEqual(@as(u8, 0), transition.effect_count);

    transition = reduceCopy(transition.model, .{ .workspace_transition_timer_fired = .{
        .epoch = epoch,
        .at_ms = 650,
    } });
    try testing.expect(!transition.model.isWorkspaceTransitionActive());
    try testing.expectEqual(std.meta.Tag(Effect).workspace_transition_settled, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(WorkspaceTransitionSettlementReason.completed, transition.effects[0].workspace_transition_settled.reason);
}

test "stale workspace transition timer cannot settle newer intent" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });

    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 1 }).?,
        .at_ms = 100,
    } }).model;
    const stale_epoch = model.workspace_transition.?.epoch;

    model = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 2 }).?,
        .at_ms = 200,
    } }).model;
    const current_epoch = model.workspace_transition.?.epoch;

    const transition = reduceCopy(model, .{ .workspace_transition_timer_fired = .{
        .epoch = stale_epoch,
        .at_ms = 1000,
    } });

    try testing.expectEqual(current_epoch, transition.model.workspace_transition.?.epoch);
    try testing.expect(transition.model.workspace_transition.?.target.key.eql(.{ .id = 2 }));
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
}

test "pending focus queue replaces by window and applies newest intent" {
    const testing = std.testing;
    var model = initializedModel(&.{1}, 3);
    model = reduceCopy(model, switchRequest(&model, 1, 2, 100)).model;
    const epoch = model.workspace_transition.?.epoch;

    model = reduceCopy(model, windowFocusObservation(&model, 10, 41, .ax, .{ .id = 2 }, false, null)).model;
    model = reduceCopy(model, windowFocusObservation(&model, 20, 42, .drag, .{ .id = 1 }, false, null)).model;
    model = reduceCopy(model, windowFocusObservation(&model, 10, 41, .drag, .{ .id = 2 }, false, null)).model;

    try testing.expectEqual(@as(u8, 2), model.pendingFocusCount());
    var transition = reduceCopy(model, .request_pending_focus);
    const pending = transition.effects[0].apply_pending_focus;
    try testing.expectEqual(@as(WindowId, 41), pending.window_id);
    try testing.expectEqual(FocusEventSource.drag, pending.source);
    try testing.expectEqual(epoch, pending.transition_epoch);
    try testing.expectEqual(@as(u8, 1), transition.model.pendingFocusCount());

    transition = reduceCopy(
        transition.model,
        windowFocusObservation(&transition.model, 10, 41, .drag, .{ .id = 2 }, true, epoch),
    );
    try testing.expect(!transition.model.hasPendingFocus());
    try testing.expectEqual(std.meta.Tag(Effect).window_focus_accepted, std.meta.activeTag(transition.effects[0]));
}

test "new workspace transition rejects stale pending focus observation" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });

    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 1 }).?,
        .at_ms = 100,
    } }).model;
    model = reduceCopy(model, windowFocusObservation(&model, 10, 41, .ax, .{ .id = 1 }, false, null)).model;
    const stale_epoch = model.workspace_transition.?.epoch;

    model = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 2 }).?,
        .at_ms = 200,
    } }).model;
    model = reduceCopy(model, windowFocusObservation(&model, 20, 42, .ax, .{ .id = 2 }, false, null)).model;

    const current_epoch = model.workspace_transition.?.epoch;
    const transition = reduceCopy(
        model,
        windowFocusObservation(&model, 10, 41, .ax, .{ .id = 1 }, true, stale_epoch),
    );

    try testing.expectEqual(current_epoch, transition.model.workspace_transition.?.epoch);
    try testing.expectEqual(@as(u8, 1), transition.model.pendingFocusCount());
}

test "keyboard focus accepts a visible non-target and clears pending focus" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });

    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 2 }).?,
        .at_ms = 100,
    } }).model;
    model = reduceCopy(model, windowFocusObservation(&model, 10, 41, .ax, .{ .id = 1 }, false, null)).model;

    const transition = reduceCopy(
        model,
        windowFocusObservation(&model, 10, 41, .keyboard, .{ .id = 1 }, true, null),
    );

    try testing.expect(!transition.model.hasPendingFocus());
    try testing.expectEqual(WorkspaceTransitionCompletionReason.focus_accepted, transition.model.workspace_transition.?.completion_reason.?);
    try testing.expectEqual(std.meta.Tag(Effect).window_focus_accepted, std.meta.activeTag(transition.effects[0]));
}

test "deferred follow focus leaves the model with transition settlement" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 11 });

    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 2 }).?,
        .at_ms = 100,
    } }).model;
    model = reduceCopy(model, .{ .app_activated = 10 }).model;
    const epoch = model.workspace_transition.?.epoch;

    var transition = reduceCopy(model, followFocusObservation(&model, .{ .id = 1 }, false));
    model = transition.model;
    try testing.expect(model.hasDeferredFollowFocus());
    try testing.expectEqual(epoch, model.deferred_follow_focus.?.transition_epoch);
    try testing.expectEqual(std.meta.Tag(Effect).follow_focus_deferred, std.meta.activeTag(transition.effects[0]));

    transition = reduceCopy(model, followFocusObservation(&model, .{ .id = 2 }, true));
    model = transition.model;
    try testing.expect(model.hasDeferredFollowFocus());
    try testing.expectEqual(@as(u8, 0), transition.effect_count);

    transition = reduceCopy(model, .{ .workspace_transition_timer_fired = .{
        .epoch = epoch,
        .at_ms = 500,
    } });
    const settlement = transition.effects[0].workspace_transition_settled;
    try testing.expect(!transition.model.hasDeferredFollowFocus());
    try testing.expectEqual(@as(WindowId, 41), settlement.deferred_follow_focus.?.window_id);
    try testing.expectEqual(epoch, settlement.deferred_follow_focus.?.transition_epoch);
}

test "hidden focus without a transition requests a workspace switch" {
    const testing = std.testing;
    const model = reduceCopy(initializedModel(&.{1}, 3), .{ .app_activated = 10 }).model;
    const transition = reduceCopy(model, followFocusObservation(&model, .{ .id = 2 }, false));

    try testing.expect(transition.model.workspace_transition.?.target.key.eql(.{ .id = 2 }));
    try testing.expectEqual(std.meta.Tag(Effect).workspace_transition_started, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(@as(?WindowId, 41), transition.effects[1].workspace_switch_ready.follow_window_id);
    try testing.expect(!transition.model.hasDeferredFollowFocus());
}

test "activation focus is accepted only from the active app" {
    const testing = std.testing;
    var transition = reduceCopy(.{}, .{ .activation_focus_observed = .{ .process_id = 10, .window_id = 40 } });
    try testing.expectEqual(@as(?i32, null), transition.effects[0].activation_focus_stale.active_process_id);

    var model = reduceCopy(.{}, .{ .app_activated = 10 }).model;
    model = reduceCopy(model, .{ .app_activated = 11 }).model;
    model = reduceCopy(model, .{ .app_activated = 0 }).model;
    try testing.expectEqual(@as(?i32, 11), model.active_process_id);

    transition = reduceCopy(model, .{ .activation_focus_observed = .{ .process_id = 10, .window_id = 40 } });
    try testing.expectEqual(@as(u8, 1), transition.effect_count);
    try testing.expectEqual(@as(?i32, 11), transition.effects[0].activation_focus_stale.active_process_id);

    transition = reduceCopy(model, .{ .activation_focus_observed = .{ .process_id = 11, .window_id = 0 } });
    try testing.expectEqual(@as(u8, 1), transition.effect_count);
    try testing.expectEqual(@as(WindowId, 0), transition.effects[0].activation_focus_accepted.window_id);
}

test "hidden AX focus from an inactive app does not switch workspace" {
    const testing = std.testing;
    const model = reduceCopy(initializedModel(&.{1}, 3), .{ .app_activated = 11 }).model;
    const transition = reduceCopy(model, followFocusObservation(&model, .{ .id = 2 }, false));

    try testing.expect(transition.model.workspace_transition == null);
    try testing.expect(!transition.model.hasDeferredFollowFocus());
    try testing.expectEqual(@as(usize, 1), transition.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).follow_focus_ignored_inactive_app, std.meta.activeTag(transition.effects[0]));
}

test "hidden focus from user input switches workspace for an inactive app" {
    const testing = std.testing;
    const model = reduceCopy(initializedModel(&.{1}, 3), .{ .app_activated = 11 }).model;
    var event = followFocusObservation(&model, .{ .id = 2 }, false);
    event.follow_focus_observed.source = .keyboard;
    const transition = reduceCopy(model, event);

    try testing.expect(transition.model.workspace_transition.?.target.key.eql(.{ .id = 2 }));
    try testing.expectEqual(std.meta.Tag(Effect).workspace_transition_started, std.meta.activeTag(transition.effects[0]));
}

test "window discovery retries are reducer owned" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    const candidate: WindowCandidate = .{
        .process_id = 42,
        .window_id = 100,
        .space_key = .{ .id = 1 },
        .attempts_remaining = 1,
    };

    var transition = reduceCopy(model, .{ .track_pending_role_window = candidate });
    try testing.expectEqual(candidate, transition.effects[0].request_pending_role_readiness);
    model = transition.model;
    transition = reduceCopy(model, .{ .pending_role_observed = .{
        .window_id = candidate.window_id,
        .readiness = .pending,
        .is_resizable = true,
    } });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    try testing.expectEqual(@as(u8, 0), transition.model.pending_role_windows.get(candidate.window_id).?.attempts_remaining);

    transition = reduceCopy(transition.model, .{ .pending_role_observed = .{
        .window_id = candidate.window_id,
        .readiness = .pending,
        .is_resizable = true,
    } });
    try testing.expectEqual(@as(?WindowCandidate, null), transition.model.pending_role_windows.get(candidate.window_id));
    try testing.expectEqual(std.meta.Tag(Effect).pending_role_expired, std.meta.activeTag(transition.effects[0]));

    model = reduceCopy(transition.model, .{ .track_deferred_window_candidate = candidate }).model;
    transition = reduceCopy(model, .{ .deferred_window_observed = .{
        .window_id = candidate.window_id,
        .readiness = .ready,
        .is_visible = true,
        .is_resizable = false,
    } });
    try testing.expect(transition.model.hasDeferredWindowCandidate(candidate.window_id));
    try testing.expect(!transition.effects[0].deferred_window_ready.is_resizable);

    transition = reduceCopy(transition.model, .{ .deferred_window_promotion_failed = candidate.window_id });
    try testing.expectEqual(@as(u8, 0), transition.model.deferred_window_candidates.get(candidate.window_id).?.attempts_remaining);
    transition = reduceCopy(transition.model, .{ .deferred_window_promotion_failed = candidate.window_id });
    try testing.expect(!transition.model.hasDeferredWindowCandidate(candidate.window_id));
    try testing.expectEqual(DeferredWindowExpiryReason.unsettled_bounds, transition.effects[0].deferred_window_expired.reason);
}

test "destroyed window candidates leave both queues without expiring" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    const candidate: WindowCandidate = .{
        .process_id = 42,
        .window_id = 100,
        .space_key = .{ .id = 1 },
        .attempts_remaining = 5,
    };
    const survivor: WindowCandidate = .{
        .process_id = 42,
        .window_id = 101,
        .space_key = .{ .id = 1 },
        .attempts_remaining = 5,
    };

    model = reduceCopy(model, .{ .track_pending_role_window = candidate }).model;
    model = reduceCopy(model, .{ .track_deferred_window_candidate = candidate }).model;
    model = reduceCopy(model, .{ .track_pending_role_window = survivor }).model;

    const transition = reduceCopy(model, .{ .window_candidate_destroyed = candidate.window_id });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    try testing.expect(!transition.model.hasPendingRoleWindow(candidate.window_id));
    try testing.expect(!transition.model.hasDeferredWindowCandidate(candidate.window_id));
    try testing.expect(transition.model.hasPendingRoleWindow(survivor.window_id));
}

test "full discovery queues drop new entries instead of panicking" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;

    for (0..model_mod.max_pending_window_candidates) |index| {
        const candidate: WindowCandidate = .{
            .process_id = 42,
            .window_id = @intCast(index + 1),
            .space_key = .{ .id = 1 },
            .attempts_remaining = 5,
        };
        _ = reduce(&model, .{ .track_pending_role_window = candidate });
        _ = reduce(&model, .{ .track_deferred_window_candidate = candidate });
    }
    for (0..model_mod.max_process_retries) |index| {
        _ = reduce(&model, .{ .track_focus_retry = .{
            .process_id = @intCast(index + 1),
            .attempts_remaining = 3,
        } });
    }

    const extra: WindowCandidate = .{
        .process_id = 42,
        .window_id = 9_000,
        .space_key = .{ .id = 1 },
        .attempts_remaining = 5,
    };
    var transition = reduceCopy(model, .{ .track_pending_role_window = extra });
    try testing.expectEqual(DiscoveryQueue.pending_role_windows, transition.effects[0].discovery_queue_full);
    try testing.expect(!transition.model.hasPendingRoleWindow(extra.window_id));

    transition = reduceCopy(model, .{ .track_deferred_window_candidate = extra });
    try testing.expectEqual(DiscoveryQueue.deferred_window_candidates, transition.effects[0].discovery_queue_full);

    transition = reduceCopy(model, .{ .track_focus_retry = .{ .process_id = 9_000, .attempts_remaining = 3 } });
    try testing.expectEqual(DiscoveryQueue.focus_retries, transition.effects[0].discovery_queue_full);

    // A tracked entry still updates in place when the queue is full.
    transition = reduceCopy(model, .{ .track_focus_retry = .{ .process_id = 1, .attempts_remaining = 7 } });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
}

test "process retry outcomes are reducer owned" {
    const testing = std.testing;
    const retry: ProcessRetry = .{ .process_id = 42, .attempts_remaining = 1 };
    var model = reduceCopy(.{}, .{ .track_app_launch_retry = retry }).model;

    var transition = reduceCopy(model, .{ .app_launch_retry_timer_fired = retry.process_id });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    transition = reduceCopy(transition.model, .{ .app_launch_retry_timer_fired = retry.process_id });
    try testing.expectEqual(@as(?ProcessRetry, null), transition.model.app_launch_retries.get(retry.process_id));
    try testing.expectEqual(std.meta.Tag(Effect).app_launch_retry_ready, std.meta.activeTag(transition.effects[0]));

    model = reduceCopy(transition.model, .{ .track_focus_retry = retry }).model;
    transition = reduceCopy(model, .{ .focus_retry_observed = .{
        .process_id = retry.process_id,
        .focused_window_id = 100,
    } });
    try testing.expectEqual(@as(?ProcessRetry, null), transition.model.focus_retries.get(retry.process_id));
    try testing.expectEqual(@as(WindowId, 100), transition.effects[0].focus_retry_resolved.window_id);
}

test "unanswered focus retries spend their own budget" {
    const testing = std.testing;
    const retry: ProcessRetry = .{ .process_id = 42, .attempts_remaining = 1, .unanswered_remaining = 1 };
    const model = reduceCopy(.{}, .{ .track_focus_retry = retry }).model;
    const unanswered: @FieldType(Event, "focus_retry_observed") = .{
        .process_id = retry.process_id,
        .focused_window_id = 0,
        .has_answered = false,
    };

    // A launching app that has not answered yet keeps its answered attempts.
    var transition = reduceCopy(model, .{ .focus_retry_observed = unanswered });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    try testing.expectEqual(@as(u8, 1), transition.model.focus_retries.get(retry.process_id).?.attempts_remaining);

    transition = reduceCopy(transition.model, .{ .focus_retry_observed = unanswered });
    try testing.expectEqual(retry.process_id, transition.effects[0].focus_retry_expired);
    try testing.expectEqual(@as(?ProcessRetry, null), transition.model.focus_retries.get(retry.process_id));

    // An answer without a focused window spends the regular attempts.
    const answered_empty: @FieldType(Event, "focus_retry_observed") = .{
        .process_id = retry.process_id,
        .focused_window_id = 0,
    };
    transition = reduceCopy(model, .{ .focus_retry_observed = answered_empty });
    try testing.expectEqual(@as(u8, 1), transition.model.focus_retries.get(retry.process_id).?.unanswered_remaining);
    transition = reduceCopy(transition.model, .{ .focus_retry_observed = answered_empty });
    try testing.expectEqual(retry.process_id, transition.effects[0].focus_retry_expired);
}

test "process table tells a reused PID from a known process" {
    const testing = std.testing;
    const first: ProcessIdentity = .{ .process_id = 500, .started_at_us = 1_000 };
    var transition = reduceCopy(.{}, .{ .process_observed = first });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    transition = reduceCopy(transition.model, .{ .process_observed = first });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);

    const retry: ProcessRetry = .{ .process_id = first.process_id, .attempts_remaining = 3 };
    var model = reduceCopy(transition.model, .{ .track_app_launch_retry = retry }).model;
    model = reduceCopy(model, .{ .track_focus_retry = retry }).model;

    // Same PID, later start: the first process ended without a termination.
    const reused: ProcessIdentity = .{ .process_id = first.process_id, .started_at_us = 2_000 };
    transition = reduceCopy(model, .{ .process_observed = reused });
    try testing.expectEqual(@as(u8, 1), transition.effect_count);
    try testing.expectEqual(first.process_id, transition.effects[0].process_replaced);
    try testing.expectEqual(@as(?ProcessIdentity, reused), transition.model.processes.get(first.process_id));
    try testing.expectEqual(@as(?ProcessRetry, null), transition.model.app_launch_retries.get(first.process_id));
    try testing.expectEqual(@as(?ProcessRetry, null), transition.model.focus_retries.get(first.process_id));

    transition = reduceCopy(transition.model, .{ .process_terminated = first.process_id });
    try testing.expectEqual(first.process_id, transition.effects[0].process_ended);
    try testing.expectEqual(@as(u16, 0), transition.model.processes.count);

    // The shell may hold state for a PID it never identified.
    transition = reduceCopy(transition.model, .{ .process_terminated = 600 });
    try testing.expectEqual(@as(i32, 600), transition.effects[0].process_ended);
}

test "full process table reports the identity it could not track" {
    const testing = std.testing;
    var model: Model = .{};
    for (0..max_tracked_processes) |index| {
        _ = reduce(&model, .{ .process_observed = .{
            .process_id = @intCast(index + 1),
            .started_at_us = 1,
        } });
    }

    const extra: ProcessIdentity = .{ .process_id = 9_000, .started_at_us = 1 };
    const transition = reduceCopy(model, .{ .process_observed = extra });
    try testing.expectEqual(extra, transition.effects[0].process_table_full);
    try testing.expectEqual(@as(?ProcessIdentity, null), transition.model.processes.get(extra.process_id));
}

test "display settle timer is reducer owned" {
    const testing = std.testing;
    const model = reduceCopy(.{}, .{ .display_changed = .{
        .at_ms = 100,
        .resettle_at_ms = 500,
    } }).model;
    var transition = reduceCopy(model, .{ .display_resettle_timer_fired = 499 });
    try testing.expect(transition.model.hasDisplayResettleScheduled());
    transition = reduceCopy(transition.model, .{ .display_resettle_timer_fired = 500 });
    try testing.expect(!transition.model.hasDisplayResettleScheduled());
    try testing.expectEqual(std.meta.Tag(Effect).display_resettle_due, std.meta.activeTag(transition.effects[0]));
}

test "nested menus suspend hover focus until the owning app finishes tracking" {
    const testing = std.testing;
    var transition = reduceCopy(.{}, .{ .menu_tracking_observed = .{ .process_id = 42, .is_open = true } });
    try testing.expect(transition.model.menu_tracking != null);
    try testing.expectEqual(@as(u8, 1), transition.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).cancel_mouse_focus, std.meta.activeTag(transition.effects[0]));
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 42, .is_open = true } });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 42, .is_open = false } });
    try testing.expect(transition.model.menu_tracking != null);
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 73, .is_open = false } });
    try testing.expect(transition.model.menu_tracking != null);
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 42, .is_open = false } });
    try testing.expect(transition.model.menu_tracking == null);
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 42, .is_open = false } });
    try testing.expect(transition.model.menu_tracking == null);

    // A missing close must not keep hover focus disabled after the app exits.
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 73, .is_open = true } });
    transition = reduceCopy(transition.model, .{ .process_terminated = 42 });
    try testing.expect(transition.model.menu_tracking != null);
    transition = reduceCopy(transition.model, .{ .process_terminated = 73 });
    try testing.expect(transition.model.menu_tracking == null);
}

test "late menu closes from a previous app cannot resume hover focus" {
    const testing = std.testing;
    var transition = reduceCopy(.{}, .{ .menu_tracking_observed = .{ .process_id = 42, .is_open = true } });
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 73, .is_open = true } });
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 42, .is_open = false } });
    try testing.expectEqual(@as(i32, 73), transition.model.menu_tracking.?.process_id);
    transition = reduceCopy(transition.model, .{ .menu_tracking_observed = .{ .process_id = 73, .is_open = false } });
    try testing.expect(transition.model.menu_tracking == null);
}

test "pointer drop swaps layout inside the reducer" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 100,
        .process_id = 42,
        .space_key = .{ .id = 1 },
        .frame = .{ .x = 0, .y = 0, .width = 500, .height = 500 },
    } }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 200,
        .process_id = 43,
        .space_key = .{ .id = 1 },
        .frame = .{ .x = 500, .y = 0, .width = 500, .height = 500 },
    } }).model;

    model = reduceCopy(model, .{ .pointer_down = 100 }).model;
    model = reduceCopy(model, .pointer_dragged).model;
    var transition = reduceCopy(model, .{ .drag_preview_observed = .{
        .source_window_id = 100,
        .target_window_id = 200,
        .target_frame = .{ .x = 500, .y = 0, .width = 500, .height = 500 },
    } });
    try testing.expectEqual(std.meta.Tag(Effect).show_drag_preview, std.meta.activeTag(transition.effects[0]));

    transition = reduceCopy(transition.model, .pointer_up);
    try testing.expectEqual(@as(?WindowId, 200), transition.model.layout.firstWid(.{ .id = 1 }));
    try testing.expect(!transition.model.pointer_drag.is_down);
    try testing.expectEqual(std.meta.Tag(Effect).hide_drag_preview, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(@as(WindowId, 100), transition.effects[1].pointer_drag_completed.swapped_window_ids.?.first);
}

test "directional commands resolve focus and layout in the reducer" {
    const testing = std.testing;
    const space_key: SpaceKey = .{ .id = 1 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = space_key, .workspace_id = 1, .display_id = 11 });
    var topology: WorkspaceTopology = .{};
    topology.addDisplay(.{ .display_id = 11, .active_workspace_id = 1 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .replace_workspace_topology = topology }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 100,
        .process_id = 42,
        .space_key = space_key,
        .frame = .{ .x = 0, .y = 0, .width = 500, .height = 500 },
    } }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 200,
        .process_id = 43,
        .space_key = space_key,
        .frame = .{ .x = 500, .y = 0, .width = 500, .height = 500 },
    } }).model;

    var transition = reduceCopy(model, .{ .focus_direction = .{
        .window_id = 100,
        .direction = .right,
    } });
    try testing.expectEqual(@as(?WindowId, 200), transition.model.focusedWorkspaceWindow(1));
    try testing.expectEqual(std.meta.Tag(Effect).focus_window, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(@as(WindowId, 200), transition.effects[0].focus_window.window_id);

    transition = reduceCopy(transition.model, .{ .swap_direction = .{
        .window_id = 200,
        .direction = .left,
    } });
    try testing.expectEqual(@as(?WindowId, 200), transition.model.layout.firstWid(space_key));
    try testing.expectEqual(@as(u8, 1), transition.model.retile_request.display_count);
    try testing.expectEqual(std.meta.Tag(Effect).windows_swapped, std.meta.activeTag(transition.effects[0]));
}

test "resize command leaves fullscreen layout unchanged and resumes after exit" {
    const testing = std.testing;
    const space_key: SpaceKey = .{ .id = 1 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = space_key, .workspace_id = 1, .display_id = 11 });
    var topology: WorkspaceTopology = .{};
    topology.addDisplay(.{ .display_id = 11, .active_workspace_id = 1 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .replace_workspace_topology = topology }).model;
    for ([_]WindowId{ 100, 200 }) |window_id| {
        model = reduceCopy(model, .{ .adopt_window = .{
            .window_id = window_id,
            .process_id = 42,
            .space_key = space_key,
            .frame = .{ .x = 0, .y = 0, .width = 500, .height = 500 },
        } }).model;
    }
    model = reduceCopy(model, .{ .toggle_window_fullscreen = .{
        .window_id = 100,
        .observed_frame = null,
    } }).model;
    model = reduceCopy(model, .flush_retile_requests).model;
    try testing.expect(model.window(100).?.is_fullscreen);
    try testing.expectEqual(window_mod.WindowMode.tiled, model.window(100).?.mode);

    for ([_]f64{ 0.05, -0.05 }) |delta| {
        const command: Event = .{ .layout_command = .{
            .event = .{ .resize_window = .{ .space_key = space_key, .window_id = 100, .delta = delta } },
            .display_id = 11,
        } };
        const blocked = reduceCopy(model, command);
        try testing.expectEqualDeep(model.layout, blocked.model.layout);
        try testing.expectEqual(@as(u8, 0), blocked.model.retile_request.display_count);

        const restored = reduceCopy(model, .{ .toggle_window_fullscreen = .{
            .window_id = 100,
            .observed_frame = null,
        } }).model;
        const resized = reduceCopy(restored, command);
        try testing.expect(!std.meta.eql(restored.layout, resized.model.layout));
    }
}

test "window presentation commands reduce intent before platform effects" {
    const testing = std.testing;
    const space_key: SpaceKey = .{ .id = 1 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = space_key, .workspace_id = 1, .display_id = 11 });
    var topology: WorkspaceTopology = .{};
    topology.addDisplay(.{ .display_id = 11, .active_workspace_id = 1 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .replace_workspace_topology = topology }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 100,
        .process_id = 42,
        .space_key = space_key,
        .frame = .{ .x = 10, .y = 20, .width = 400, .height = 300 },
    } }).model;

    var transition = reduceCopy(model, .{ .set_window_mode = .{
        .window_id = 100,
        .mode = .floating,
    } });
    try testing.expectEqual(window_mod.WindowMode.floating, transition.model.window(100).?.mode);
    try testing.expect(!transition.model.layout.contains(space_key, 100));
    try testing.expectEqual(std.meta.Tag(Effect).window_mode_changed, std.meta.activeTag(transition.effects[0]));

    transition = reduceCopy(transition.model, .{ .toggle_window_fullscreen = .{
        .window_id = 100,
        .observed_frame = .{ .x = 30, .y = 40, .width = 500, .height = 350 },
    } });
    try testing.expect(transition.model.window(100).?.is_fullscreen);
    try testing.expectEqual(@as(f64, 30), transition.model.window(100).?.float_frame.?.x);

    transition = reduceCopy(transition.model, .{ .toggle_window_fullscreen = .{
        .window_id = 100,
        .observed_frame = null,
    } });
    try testing.expect(!transition.model.window(100).?.is_fullscreen);
    try testing.expectEqual(@as(f64, 30), transition.effects[0].fullscreen_changed.restore_frame.?.x);

    transition = reduceCopy(transition.model, .{ .center_floating_window = .{
        .window_id = 100,
        .observed_frame = .{ .x = 30, .y = 40, .width = 500, .height = 350 },
        .display_frame = .{ .x = 0, .y = 0, .width = 1000, .height = 800 },
    } });
    const center = transition.effects[0].center_window;
    try testing.expectEqual(@as(f64, 250), center.target_frame.x);
    try testing.expectEqual(@as(f64, 225), center.target_frame.y);

    transition = reduceCopy(transition.model, .{ .window_frame_command_result = .{
        .leader_window_id = 100,
        .window_id = 100,
        .target_frame = center.target_frame,
        .should_save_float_frame = true,
        .succeeded = true,
    } });
    try testing.expectEqual(@as(f64, 250), transition.model.window(100).?.frame.x);
    try testing.expectEqual(@as(f64, 250), transition.model.window(100).?.float_frame.?.x);
}

test "window move command commits ownership layout and intent atomically" {
    const testing = std.testing;
    const source_key: SpaceKey = .{ .id = 1 };
    const target_key: SpaceKey = .{ .id = 2 };
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = source_key, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = target_key, .workspace_id = 2, .display_id = 11 });
    var topology: WorkspaceTopology = .{};
    topology.addDisplay(.{ .display_id = 11, .active_workspace_id = 1 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .replace_workspace_topology = topology }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 100,
        .process_id = 42,
        .space_key = source_key,
    } }).model;
    model = reduceCopy(model, .{ .record_workspace_focus = .{
        .workspace_id = 1,
        .window_id = 100,
    } }).model;

    const transition = reduceCopy(model, .{ .request_window_move = .{
        .window_id = 100,
        .target = catalog.find(target_key).?,
    } });
    try testing.expect(transition.model.window(100).?.space_key.eql(target_key));
    try testing.expect(!transition.model.layout.contains(source_key, 100));
    try testing.expect(transition.model.layout.contains(target_key, 100));
    try testing.expectEqual(@as(?WindowId, null), transition.model.focusedWorkspaceWindow(1));
    try testing.expectEqual(@as(?WindowId, 100), transition.model.focusedWorkspaceWindow(2));
    try testing.expect(transition.model.retile_request.all_displays);
    try testing.expectEqual(std.meta.Tag(Effect).window_moved, std.meta.activeTag(transition.effects[0]));
}

test "cross-display move to a visible workspace invalidates size" {
    const testing = std.testing;
    var model = initializedModel(&.{ 1, 2 }, 3);
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 500,
        .process_id = 55,
        .space_key = .{ .id = 1 },
    } }).model;

    const to_visible_other = reduceCopy(model, .{ .request_window_move = .{
        .window_id = 500,
        .target = model.space(.{ .id = 2 }).?,
    } });
    try testing.expectEqual(@as(u8, 1), to_visible_other.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).window_moved, std.meta.activeTag(to_visible_other.effects[0]));
    try testing.expect(to_visible_other.model.geometry.get(500).?.is_size_unknown);
}
