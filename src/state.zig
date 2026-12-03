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
pub const native_switch_timeout_ms = model_mod.native_switch_timeout_ms;
pub const native_window_move_attempts_max = model_mod.native_window_move_attempts_max;
pub const display_event_debounce_ms = model_mod.display_event_debounce_ms;
pub const DisplayId = model_mod.DisplayId;
pub const NativeSpaceId = model_mod.NativeSpaceId;
pub const WorkspaceId = model_mod.WorkspaceId;
pub const SpaceKey = model_mod.SpaceKey;
pub const SpaceRef = model_mod.SpaceRef;
pub const WorkspaceTopology = model_mod.WorkspaceTopology;
pub const SpaceCatalog = model_mod.SpaceCatalog;
pub const Space = model_mod.Space;
pub const DisplayTopology = model_mod.DisplayTopology;
pub const NativeTopology = model_mod.NativeTopology;
pub const NativeDisplayObservation = model_mod.NativeDisplayObservation;
pub const NativeTopologyObservation = model_mod.NativeTopologyObservation;
pub const NativeTopologyMapping = model_mod.NativeTopologyMapping;
pub const DisplayReconcileCause = model_mod.DisplayReconcileCause;
pub const mapNativeTopology = model_mod.mapNativeTopology;
pub const WindowTabGroupObservation = model_mod.WindowTabGroupObservation;
pub const WindowTabGroupSnapshot = model_mod.WindowTabGroupSnapshot;
pub const Epoch = model_mod.Epoch;
pub const TimestampMs = model_mod.TimestampMs;
pub const WindowId = model_mod.WindowId;
pub const FocusEventSource = model_mod.FocusEventSource;
pub const SpacesSettings = model_mod.SpacesSettings;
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
pub const PendingNativeWindowMove = model_mod.PendingNativeWindowMove;
pub const PendingNativeWorkspaceMove = model_mod.PendingNativeWorkspaceMove;
pub const SpaceMoveStep = model_mod.SpaceMoveStep;
pub const WindowPlacementObservation = model_mod.WindowPlacementObservation;
pub const WindowPlacementReason = model_mod.WindowPlacementReason;
pub const NewWindowAdoption = model_mod.NewWindowAdoption;
pub const OffscreenCleanup = model_mod.OffscreenCleanup;
pub const SpaceOperand = model_mod.SpaceOperand;
pub const DisplayChoice = model_mod.DisplayChoice;
pub const DisplayOrder = model_mod.DisplayOrder;
pub const WorkspaceMoveCommand = model_mod.WorkspaceMoveCommand;
pub const NativeWindowMoveObservation = model_mod.NativeWindowMoveObservation;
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
pub const ObservationTimer = model_mod.ObservationTimer;
pub const LayoutInsertion = model_mod.LayoutInsertion;
pub const DisplayLayouts = model_mod.DisplayLayouts;
pub const Model = model_mod.Model;
pub const Event = model_mod.Event;
pub const SwitchFailureReason = model_mod.SwitchFailureReason;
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
            workspace_reducer.refreshPendingNativeWindowMoves(transition.model);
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
        .activate_workspace => |activation| {
            _ = transition.model.workspace_topology.setActiveWorkspace(
                activation.display_id,
                activation.workspace_id,
            );
        },
        .initialize_native_topology => |initialization| {
            const previous_catalog = transition.model.spaces;
            const workspace_transition = transition.model.workspace_transition;
            const requested = transition.model.queued_switch orelse if (transition.model.pending_switch) |pending| pending.request else null;
            workspace_reducer.cancelGesture(&transition);
            transition.model.native_topology = initialization.topology.*;
            transition.model.pending_switch = null;
            transition.model.queued_switch = null;
            transition.model.observation_timer = null;
            transition.model.pending_native_window_moves.count = 0;
            transition.model.pending_native_workspace_move = null;
            if (workspace_transition) |current| {
                workspace_reducer.finalizeWorkspaceTransition(&transition, current, .topology_reinitialized);
            } else {
                transition.model.pending_focus.clear();
                transition.model.deferred_follow_focus = null;
            }
            workspace_reducer.syncNativeWorkspaceTopology(&transition);
            workspace_reducer.remapWorkspaceFocus(transition.model, &previous_catalog);
            if (initialization.focused_display_id) |display_id| {
                if (transition.model.workspace_topology.findDisplay(display_id) != null) {
                    transition.model.workspace_topology.focused_display_id = display_id;
                }
            }
            if (requested) |request| {
                if (transition.model.logicalWorkspace(request.target.workspace_id)) |target| {
                    workspace_reducer.reduceWorkspaceSwitchRequest(&transition, .{ .target = target, .at_ms = initialization.at_ms });
                }
            }
            should_refresh_workspace_focus = true;
        },
        .request_workspace_switch => |request| workspace_reducer.reduceWorkspaceSwitchRequest(&transition, request),
        .request_native_switch => |request| workspace_reducer.reduceSwitchRequest(&transition, request),
        .native_space_changed => |at_ms| workspace_reducer.reduceSpaceChanged(&transition, at_ms),
        .observation_timer_fired => |timer| workspace_reducer.reduceObservationTimer(&transition, timer),
        .native_topology_observed => |observation| {
            workspace_reducer.reduceTopologyObserved(&transition, observation);
            should_refresh_workspace_focus = true;
        },
        .native_topology_unavailable => |unavailable| workspace_reducer.reduceTopologyUnavailable(&transition, unavailable),
        .native_switch_effect_failed => |failure| workspace_reducer.reduceSwitchEffectFailed(&transition, failure),
        .native_direct_switch_dispatched => |dispatched| workspace_reducer.reduceDirectSwitchDispatched(&transition, dispatched),
        .native_gesture_prepared => |prepared| workspace_reducer.reduceGesturePrepared(&transition, prepared),
        .native_gesture_posted => |posted| workspace_reducer.reduceGesturePosted(&transition, posted),
        .native_gesture_timer_fired => |timer| workspace_reducer.reduceGestureTimer(&transition, timer),
        .start_workspace_transition => |start| workspace_reducer.reduceWorkspaceTransitionStart(&transition, start),
        .complete_workspace_transition => |completion| workspace_reducer.reduceWorkspaceTransitionCompletion(&transition, completion),
        .workspace_transition_timer_fired => |timer| workspace_reducer.reduceWorkspaceTransitionTimer(&transition, timer),
        .track_native_window_move => |request| workspace_reducer.reduceNativeWindowMoveTracked(&transition, request),
        .window_placement_observed => |observation| {
            workspace_reducer.reduceWindowPlacementObserved(&transition, observation);
            should_refresh_workspace_focus = true;
        },
        .adopt_new_window => |adoption| workspace_reducer.reduceNewWindowAdopted(&transition, adoption),
        .window_offscreen_observed => |window_id| {
            workspace_reducer.reduceWindowOffscreenObserved(&transition, window_id);
            should_refresh_workspace_focus = true;
        },
        .cancel_native_window_move => |window_id| {
            _ = transition.model.pending_native_window_moves.remove(window_id);
        },
        .native_window_move_observed => |observation| workspace_reducer.reduceNativeWindowMoveObserved(&transition, observation),
        .native_window_move_rollback_result => |result| workspace_reducer.reduceNativeWindowMoveRollbackResult(&transition, result),
        .request_native_workspace_move => |request| workspace_reducer.reduceNativeWorkspaceMoveRequest(&transition, request),
        .native_workspace_move_started => |result| workspace_reducer.reduceNativeWorkspaceMoveStarted(&transition, result),
        .native_workspace_move_observed => |observation| {
            workspace_reducer.reduceNativeWorkspaceMoveObserved(&transition, observation);
            should_refresh_workspace_focus = true;
        },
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
        .spaces_settings_observed => |settings| reduceSpacesSettingsObserved(&transition, settings),
        .app_activated => |process_id| {
            if (process_id > 0) transition.model.active_process_id = process_id;
        },
        .activation_focus_observed => |focus| reduceActivationFocusObserved(&transition, focus),
        .display_changed => |change| {
            transition.model.display_resettle_due_at_ms = change.resettle_at_ms;
            transition.model.display_resettle_cause = .display_change;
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
        .display_reconcile_unavailable => |failure| {
            transition.model.display_resettle_due_at_ms = failure.at_ms +| display_event_debounce_ms;
            transition.model.display_resettle_cause = failure.cause;
        },
        .configure_layout_interaction => |configuration| {
            transition.model.bsp_split_mode = configuration.split_mode;
            transition.model.bsp_insert_point = configuration.insert_point;
            transition.model.layout_kind = configuration.kind;
            transition.model.layout_insert_child = configuration.insert_child;
            transition.model.layout_split_ratio = configuration.split_ratio;
            transition.model.niri_options = configuration.niri_options;
        },
        .observe_display_layouts => |display_layouts| transition.model.display_layouts = display_layouts.*,
        .toggle_split_mode => transition.model.bsp_split_mode = switch (transition.model.bsp_split_mode) {
            .auto => .horizontal,
            .horizontal => .vertical,
            .vertical => .auto,
        },
        .set_insert_point => |insert_point| transition.model.bsp_insert_point = insert_point,
        .focus_direction => |command| command_reducer.reduceFocusDirection(&transition, command),
        .niri_snap_focus => |command| command_reducer.reduceNiriSnapFocus(&transition, command),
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

fn reduceSpacesSettingsObserved(transition: *Transition, settings: SpacesSettings) void {
    if (transition.model.spaces_settings) |current| {
        if (std.meta.eql(current, settings)) return;
    }
    transition.model.spaces_settings = settings;
    transition.addEffect(.{ .spaces_settings_changed = settings });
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

fn testTopology(first_observed: NativeSpaceId, second_observed: ?NativeSpaceId) NativeTopology {
    var topology: NativeTopology = .{};
    var first = DisplayTopology.init(1, first_observed);
    first.addSpace(.{ .id = 101, .workspace_id = 1 });
    first.addSpace(.{ .id = 102, .workspace_id = 2 });
    first.addSpace(.{ .id = 103, .workspace_id = 3 });
    topology.addDisplay(first);

    if (second_observed) |observed| {
        var second = DisplayTopology.init(2, observed);
        second.addSpace(.{ .id = 201, .workspace_id = 4 });
        second.addSpace(.{ .id = 202, .workspace_id = 5 });
        second.addSpace(.{ .id = 203, .workspace_id = 6 });
        topology.addDisplay(second);
    }
    return topology;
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

fn initializedModel(topology: NativeTopology) Model {
    return reduceCopy(.{}, .{ .initialize_native_topology = .{ .topology = &topology } }).model;
}

fn switchRequest(model: *const Model, display_id: DisplayId, workspace_id: WorkspaceId, at_ms: TimestampMs) Event {
    return .{ .request_native_switch = .{
        .target = model.spaceForWorkspace(display_id, workspace_id).?,
        .at_ms = at_ms,
    } };
}

fn deliverTestSwitch(initial: Model, at_ms: TimestampMs) Model {
    const epoch = initial.pending_switch.?.epoch;
    var model = reduceCopy(initial, .{ .native_topology_observed = .{
        .topology = &initial.native_topology,
        .epoch = epoch,
        .at_ms = at_ms,
        .is_animating = false,
    } }).model;
    model = reduceCopy(model, .{ .native_gesture_prepared = .{
        .epoch = epoch,
        .at_ms = at_ms,
        .plan = .{ .direction = .right, .steps = 1, .velocity = 2000, .is_paced = false },
    } }).model;
    for ([_]model_mod.native_gesture.Phase{ .began, .changed, .ended }) |phase| {
        model = reduceCopy(model, .{ .native_gesture_posted = .{
            .epoch = epoch,
            .phase = phase,
            .succeeded = true,
            .at_ms = at_ms,
        } }).model;
    }
    return model;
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

fn trackNativeWindowMove(model: *const Model, window_id: WindowId, source_workspace_id: WorkspaceId, target_workspace_id: WorkspaceId) Event {
    return .{ .track_native_window_move = .{
        .window_id = window_id,
        .source = model.spaceForWorkspace(1, source_workspace_id).?,
        .target = model.spaceForWorkspace(1, target_workspace_id).?,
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
    catalog.add(.{ .key = .{ .id = 101 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 201 }, .workspace_id = 2, .display_id = 22 });
    catalog.add(.{ .key = .{ .id = 102 }, .workspace_id = 3, .display_id = 11 });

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
        .space_key = .{ .id = 101 },
    } }).model;
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 201,
        .process_id = 2001,
        .space_key = .{ .id = 201 },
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
    catalog.add(.{ .key = .{ .id = 101 }, .workspace_id = 1, .display_id = 11 });
    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;

    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 101,
        .process_id = 1001,
        .space_key = .{ .id = 101 },
    } }).model;
    try testing.expectEqual(@as(?WindowId, 101), model.focusedWorkspaceWindow(1));

    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 102,
        .process_id = 1002,
        .space_key = .{ .id = 101 },
    } }).model;
    try testing.expectEqual(@as(?WindowId, 101), model.focusedWorkspaceWindow(1));
}

test "workspace process ids are deduplicated and exclude suppressed windows" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 101 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 102 }, .workspace_id = 2, .display_id = 11 });

    var model: Model = .{ .spaces = catalog };
    try testing.expect(model.windows.put(.{
        .window_id = 1,
        .process_id = 1001,
        .space_key = .{ .id = 101 },
    }));
    try testing.expect(model.windows.put(.{
        .window_id = 2,
        .process_id = 1001,
        .space_key = .{ .id = 101 },
    }));
    try testing.expect(model.windows.put(.{
        .window_id = 3,
        .process_id = 2002,
        .space_key = .{ .id = 101 },
        .is_suppressed = true,
    }));
    try testing.expect(model.windows.put(.{
        .window_id = 4,
        .process_id = 3003,
        .space_key = .{ .id = 102 },
    }));

    var process_ids: [max_managed_windows]i32 = undefined;
    const first = model.workspaceProcessIds(1, &process_ids);
    try testing.expectEqualSlices(i32, &.{1001}, first);

    const second = model.workspaceProcessIds(2, &process_ids);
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
        .kind = .monocle,
        .split_mode = .horizontal,
        .insert_child = .second,
        .insert_point = .last,
        .split_ratio = 0.5,
    };
    try testing.expect(rebuild.addSpace(space_key, .{ .x = 0, .y = 0, .width = 1000, .height = 800 }, 8));
    var transition = reduceCopy(model, .{ .rebuild_layout = &rebuild });

    try testing.expectEqual(tiling_mod.LayoutKind.monocle, transition.model.layout.layoutKind(space_key).?);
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
    // The space's layout is BSP; a monocle insertion cannot join it.
    model.layout_kind = .monocle;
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

    var window_ids: [max_managed_windows]WindowId = undefined;
    const workspace_windows = model.workspaceWindowIds(.{ .id = 2 }, &window_ids);
    try testing.expectEqual(@as(usize, 1), workspace_windows.len);
    try testing.expectEqual(@as(WindowId, 101), workspace_windows[0]);

    group.active_window_id = 103;
    model = reduceCopy(model, .{ .observe_window_tab_group = &group }).model;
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

test "switch request preserves observed Space until confirmation" {
    const testing = std.testing;
    const model = initializedModel(testTopology(101, null));

    const transition = reduceCopy(model, switchRequest(&model, 1, 2, 100));

    try testing.expectEqual(@as(?WorkspaceId, 1), transition.model.observedWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 2), transition.model.desiredWorkspace(1));
    try testing.expect(transition.model.isNativeSwitchPending());
    try testing.expectEqual(transition.model.pending_switch.?.epoch, transition.model.workspace_transition.?.epoch);
    try testing.expectEqual(@as(u8, 2), transition.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).workspace_transition_started, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(std.meta.Tag(Effect).observe_native_topology, std.meta.activeTag(transition.effects[1]));
}

test "captured macOS 27 swipe advances from the first workspace" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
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
    try testing.expectEqual(@as(WorkspaceId, 2), target.workspace_id);

    const transition = reduceCopy(model, .{ .request_workspace_switch = .{ .target = target, .at_ms = 110 } });
    try testing.expectEqual(@as(?WorkspaceId, 2), transition.model.desiredWorkspace(1));
    try testing.expect(transition.effect_count > 0);
}

test "swipes follow keyboard pending and queued workspace intent" {
    const testing = std.testing;
    const settings: swipe.Settings = .{ .reverse = false, .macos_major = 27 };
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, .{ .request_workspace_switch = .{
        .target = model.logicalWorkspace(2).?,
        .at_ms = 100,
    } }).model;
    try testing.expectEqual(@as(?WorkspaceId, 1), model.observedWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 2), model.desiredWorkspace(1));

    model.swipe = reduceSwipeInput(&model, .{
        .event = .{ .dock = .{ .phase = .began, .progress = 0, .velocity_x = 0 } },
        .settings = settings,
    }).state;
    const synthetic = reduceSwipeInput(&model, .{ .event = .synthetic_dock, .settings = settings });
    model.swipe = synthetic.state;
    try testing.expect(synthetic.workspace_target == null);
    const next = reduceSwipeInput(&model, .{
        .event = .{ .dock = .{ .phase = .changed, .progress = 0.1, .velocity_x = 0 } },
        .settings = settings,
    });
    try testing.expectEqual(@as(WorkspaceId, 3), next.workspace_target.?.workspace_id);

    model = reduceCopy(model, .{ .request_workspace_switch = .{
        .target = next.workspace_target.?,
        .at_ms = 110,
    } }).model;
    try testing.expectEqual(@as(?WorkspaceId, 3), model.desiredWorkspace(1));
    model.swipe = reduceSwipeInput(&model, .{
        .event = .{ .dock = .{ .phase = .began, .progress = 0, .velocity_x = 0 } },
        .settings = settings,
    }).state;
    const previous = reduceSwipeInput(&model, .{
        .event = .{ .dock = .{ .phase = .changed, .progress = -0.1, .velocity_x = 0 } },
        .settings = settings,
    });
    try testing.expectEqual(@as(WorkspaceId, 2), previous.workspace_target.?.workspace_id);
}

test "swipe reduction consumes native gesture at a workspace boundary" {
    const testing = std.testing;
    const settings: swipe.Settings = .{ .reverse = false, .macos_major = 27 };
    var model = initializedModel(testTopology(102, null));
    model = reduceCopy(model, .{ .request_workspace_switch = .{
        .target = model.logicalWorkspace(1).?,
        .at_ms = 100,
    } }).model;
    try testing.expectEqual(@as(?WorkspaceId, 2), model.observedWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 1), model.desiredWorkspace(1));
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

test "observed target completes native switch" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    var transition = reduceCopy(model, switchRequest(&model, 1, 2, 100));
    model = deliverTestSwitch(transition.model, 110);
    const epoch = model.pending_switch.?.epoch;

    transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(102, null),
        .epoch = epoch,
        .at_ms = 200,
        .is_animating = false,
    } });

    try testing.expectEqual(@as(?WorkspaceId, 2), transition.model.observedWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 2), transition.model.activeWorkspace(1));
    try testing.expect(!transition.model.isNativeSwitchPending());
    try testing.expect(transition.model.isWorkspaceTransitionActive());
    try testing.expectEqual(WorkspaceTransitionCompletionReason.native_space_changed, transition.model.workspace_transition.?.completion_reason.?);
    try testing.expectEqual(@as(TimestampMs, 600), transition.model.workspace_transition.?.deadline_at_ms);
    try testing.expectEqual(@as(u8, 1), transition.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).native_switch_completed, std.meta.activeTag(transition.effects[0]));
}

test "unexpected landing retries once then commits observation and fails request" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    var transition = reduceCopy(model, switchRequest(&model, 1, 2, 100));
    model = deliverTestSwitch(transition.model, 110);
    var pending = model.pending_switch.?;

    transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = pending.epoch,
        .at_ms = pending.deadline_at_ms,
        .is_animating = false,
    } });
    model = transition.model;
    try testing.expect(model.pending_switch.?.has_retried);
    try testing.expect(model.pending_switch.?.epoch != pending.epoch);
    try testing.expectEqual(@as(?WorkspaceId, 2), model.desiredWorkspace(1));
    try testing.expectEqual(std.meta.Tag(Effect).observe_native_topology, std.meta.activeTag(transition.effects[transition.effect_count - 1]));
    model = deliverTestSwitch(model, pending.deadline_at_ms + 1);
    pending = model.pending_switch.?;

    transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = pending.epoch,
        .at_ms = pending.deadline_at_ms,
        .is_animating = false,
    } });

    try testing.expectEqual(@as(?WorkspaceId, 3), transition.model.observedWorkspace(1));
    try testing.expect(!transition.model.isNativeSwitchPending());
    try testing.expectEqual(std.meta.Tag(Effect).workspace_transition_settled, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(WorkspaceTransitionSettlementReason.native_switch_failed, transition.effects[0].workspace_transition_settled.reason);
    try testing.expectEqual(std.meta.Tag(Effect).native_switch_failed, std.meta.activeTag(transition.effects[1]));
    try testing.expectEqual(SwitchFailureReason.unexpected_space, transition.effects[1].native_switch_failed.reason);
}

test "intermediate Space becomes observed while request remains pending" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    var transition = reduceCopy(model, switchRequest(&model, 1, 2, 100));
    model = deliverTestSwitch(transition.model, 110);
    const pending = model.pending_switch.?;

    transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = pending.epoch,
        .at_ms = 200,
        .is_animating = false,
    } });

    try testing.expectEqual(@as(?WorkspaceId, 3), transition.model.observedWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 2), transition.model.desiredWorkspace(1));
    try testing.expect(transition.model.isNativeSwitchPending());
    try testing.expect(transition.model.hasScheduledObservation());
}

test "switch replans at once when the display settles off the swipe path" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, switchRequest(&model, 1, 2, 100)).model;
    model = deliverTestSwitch(model, 110);
    const pending = model.pending_switch.?;

    // Still on the start Space: the Dock may yet act on the swipe.
    var transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = pending.epoch,
        .at_ms = 150,
        .is_animating = false,
    } });
    try testing.expectEqual(pending.epoch, transition.model.pending_switch.?.epoch);

    // Past the target: something else moved the display.
    transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = pending.epoch,
        .at_ms = 200,
        .is_animating = false,
    } });
    const replanned = transition.model.pending_switch.?;
    try testing.expect(replanned.epoch != pending.epoch);
    try testing.expect(replanned.has_retried);
    try testing.expect(replanned.request.target.key.eql(.{ .id = 102 }));
}

fn placementObservation(window_id: WindowId, space_id: NativeSpaceId, reason: WindowPlacementReason) Event {
    return .{ .window_placement_observed = .{
        .window_id = window_id,
        .space_id = space_id,
        .is_on_screen = true,
        .reason = reason,
    } };
}

test "startup places an unmanaged hidden window on its rule's Space" {
    const model = initializedModel(testTopology(101, null));
    var observation = placementObservation(900, 102, .startup);
    observation.window_placement_observed.rule_workspace_id = 3;
    var copy = model;
    try expectEffectTags(reduce(&copy, observation), &.{.place_native_window});

    // The user can see it: adoption places it and follows.
    var visible = observation;
    visible.window_placement_observed.space_id = 101;
    copy = model;
    try expectEffectTags(reduce(&copy, visible), &.{});

    var in_place = observation;
    in_place.window_placement_observed.rule_workspace_id = 2;
    copy = model;
    try expectEffectTags(reduce(&copy, in_place), &.{});

    var settled = observation;
    settled.window_placement_observed.reason = .settled;
    copy = model;
    try expectEffectTags(reduce(&copy, settled), &.{});
}

test "settled placement adopts a managed window where the user put it" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    adoptTestWindows(&model, &.{102});

    var copy = model;
    _ = reduce(&copy, placementObservation(102, 103, .settled));
    try testing.expect(copy.window(102).?.space_key.eql(.{ .id = 103 }));
    try testing.expectEqual(@as(?WindowId, 102), copy.focusedWorkspaceWindow(3));

    // Off screen, the reported Space may be one it is leaving.
    var off_screen = placementObservation(102, 103, .settled);
    off_screen.window_placement_observed.is_on_screen = false;
    copy = model;
    _ = reduce(&copy, off_screen);
    try testing.expect(copy.window(102).?.space_key.eql(.{ .id = 102 }));

    off_screen.window_placement_observed.reason = .topology_changed;
    copy = model;
    _ = reduce(&copy, off_screen);
    try testing.expect(copy.window(102).?.space_key.eql(.{ .id = 103 }));

    // Mid-switch placement is transitional.
    copy = model;
    _ = reduce(&copy, switchRequest(&copy, 1, 2, 100));
    _ = reduce(&copy, placementObservation(102, 103, .settled));
    try testing.expect(copy.window(102).?.space_key.eql(.{ .id = 102 }));
}

test "following a window the user moved adopts it where it is" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    adoptTestWindows(&model, &.{102});
    model.active_process_id = 1102;
    const observation: Event = .{ .follow_focus_observed = .{
        .process_id = 1102,
        .window_id = 102,
        .leader_window_id = 102,
        .source = .ax,
        .target = model.space(.{ .id = 102 }).?,
        .is_target_visible = false,
        .at_ms = 100,
        .space_id = 103,
    } };

    var copy = model;
    _ = reduce(&copy, observation);
    try testing.expect(copy.window(102).?.space_key.eql(.{ .id = 103 }));
    try testing.expect(copy.pending_switch.?.request.target.key.eql(.{ .id = 103 }));

    // bobrwm is moving it to workspace 3 itself: the old Space is expected.
    copy = model;
    _ = reduce(&copy, .{ .assign_window_space = .{ .window_id = 102, .space_key = .{ .id = 103 } } });
    _ = reduce(&copy, trackNativeWindowMove(&copy, 102, 2, 3));
    var stale = observation;
    stale.follow_focus_observed.target = copy.space(.{ .id = 103 }).?;
    stale.follow_focus_observed.space_id = 102;
    _ = reduce(&copy, stale);
    try testing.expect(copy.window(102).?.space_key.eql(.{ .id = 103 }));
}

test "display change sends a piled window back to its workspace's Space" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    adoptTestWindows(&model, &.{102});

    try expectEffectTags(reduce(&model, placementObservation(102, 101, .display_changed)), &.{.move_native_window});
    try testing.expect(model.window(102).?.space_key.eql(.{ .id = 102 }));
    try testing.expect(model.pendingNativeWindowMove(102).?.target.key.eql(.{ .id = 102 }));

    // A Space no workspace owns has no move to roll back to.
    var unowned = initializedModel(testTopology(101, null));
    adoptTestWindows(&unowned, &.{102});
    try expectEffectTags(reduce(&unowned, placementObservation(102, 999, .display_changed)), &.{.place_native_window});
}

test "off-screen cleanup judges only windows on a settled, shown Space" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    adoptTestWindows(&model, &.{ 101, 102 });

    var copy = model;
    const listed = reduce(&copy, .{ .offscreen_window_list_observed = 1101 });
    try testing.expectEqualSlices(WindowId, &.{101}, listed.effects[0].clean_offscreen_windows.windowIds());
    copy = model;
    try expectEffectTags(reduce(&copy, .{ .offscreen_window_list_observed = 1102 }), &.{});

    // Apps list only windows on shown Spaces.
    copy = model;
    _ = reduce(&copy, .{ .window_offscreen_observed = 102 });
    try testing.expect(copy.window(102) != null);

    // The display may have just moved: wait for the topology.
    copy = model;
    _ = reduce(&copy, .{ .native_space_changed = 100 });
    _ = reduce(&copy, .{ .window_offscreen_observed = 101 });
    try testing.expect(copy.window(101) != null);

    copy = model;
    _ = reduce(&copy, .{ .window_offscreen_observed = 101 });
    try testing.expect(copy.window(101) == null);
}

test "new window joins its rule's workspace, followed when its app is active" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    // Workspace 2 remembers another window until the followed one lands.
    adoptTestWindows(&model, &.{102});
    const adoption: NewWindowAdoption = .{
        .window_id = 500,
        .process_id = 1500,
        .frame = .{ .x = 0, .y = 0, .width = 800, .height = 600 },
        .mode = .tiled,
        .native_space = model.space(.{ .id = 101 }).?,
        .rule_workspace_id = 2,
        .at_ms = 100,
    };

    model.active_process_id = 1;
    var background = reduceCopy(model, .{ .adopt_new_window = adoption }).model;
    try testing.expect(background.window(500).?.space_key.eql(.{ .id = 102 }));
    try testing.expect(background.pendingNativeWindowMove(500) != null);
    try testing.expect(background.pending_switch == null);

    var unruled = adoption;
    unruled.rule_workspace_id = null;
    background = reduceCopy(model, .{ .adopt_new_window = unruled }).model;
    try testing.expect(background.window(500).?.space_key.eql(.{ .id = 101 }));
    try testing.expect(background.pendingNativeWindowMove(500) == null);

    model.active_process_id = 1500;
    model = reduceCopy(model, .{ .adopt_new_window = adoption }).model;
    try testing.expectEqual(@as(?WindowId, 500), model.pending_switch.?.request.follow_window_id);
    model = deliverTestSwitch(model, 110);

    // macOS moved the display past the target; the replan keeps the window.
    model = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = model.pending_switch.?.epoch,
        .at_ms = 200,
        .is_animating = false,
    } }).model;
    try testing.expectEqual(@as(?WindowId, 500), model.pending_switch.?.request.follow_window_id);

    const landed = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(102, null),
        .epoch = model.pending_switch.?.epoch,
        .at_ms = 300,
        .is_animating = false,
    } });
    var focus: ?@FieldType(Effect, "focus_followed_window") = null;
    for (landed.effects[0..landed.effect_count]) |effect| {
        if (effect == .focus_followed_window) focus = effect.focus_followed_window;
    }
    try testing.expectEqual(@as(i32, 1500), focus.?.process_id);
    try testing.expectEqual(@as(WindowId, 500), focus.?.window_id);
    try testing.expectEqual(@as(?WindowId, 500), landed.model.focusedWorkspaceWindow(2));
}

test "native workspace placement is globally unique across displays" {
    const testing = std.testing;
    const model = initializedModel(testTopology(102, 202));
    const first = model.spaceForWorkspace(1, 2).?;
    const second = model.spaceForWorkspace(2, 5).?;

    try testing.expectEqual(@as(?WorkspaceId, 2), model.observedWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 5), model.observedWorkspace(2));
    try testing.expectEqual(@as(?NativeSpaceId, 102), model.native_topology.findDisplay(1).?.spaceForWorkspace(2));
    try testing.expectEqual(@as(?NativeSpaceId, 202), model.native_topology.findDisplay(2).?.spaceForWorkspace(5));
    try testing.expect(first.key.eql(.{ .id = 102 }));
    try testing.expect(second.key.eql(.{ .id = 202 }));
    try testing.expect(!first.key.eql(second.key));

    const summaries = model.workspaceSummaries(6);
    try testing.expect(summaries[1].is_active);
    try testing.expect(summaries[1].is_focused);
    try testing.expect(summaries[4].is_active);
    try testing.expect(!summaries[4].is_focused);
}

test "native topology preserves uneven per-display Space counts" {
    const testing = std.testing;
    var topology: NativeTopology = .{};
    var primary = DisplayTopology.init(1, 102);
    primary.addSpace(.{ .id = 101, .workspace_id = 1 });
    primary.addSpace(.{ .id = 102, .workspace_id = 2 });
    topology.addDisplay(primary);
    var secondary = DisplayTopology.init(2, 201);
    secondary.addSpace(.{ .id = 201, .workspace_id = 3 });
    topology.addDisplay(secondary);

    const model = initializedModel(topology);

    try testing.expectEqual(@as(u8, 3), model.spaces.space_count);
    try testing.expect(model.spaceForWorkspace(1, 2).?.key.eql(.{ .id = 102 }));
    try testing.expect(model.spaceForWorkspace(2, 3).?.key.eql(.{ .id = 201 }));
    try testing.expect(model.spaceForWorkspace(2, 2) == null);
}

test "native topology mapping assigns one global workspace per physical slot" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 1 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 1 });
    catalog.add(.{ .key = .{ .id = 3 }, .workspace_id = 3, .display_id = 2 });
    var workspace_topology: WorkspaceTopology = .{};
    workspace_topology.addDisplay(.{ .display_id = 1, .active_workspace_id = 1 });
    workspace_topology.addDisplay(.{ .display_id = 2, .active_workspace_id = 3 });

    var observation: NativeTopologyObservation = .{};
    var primary: NativeDisplayObservation = .{
        .display_id = 1,
        .observed_space_id = 102,
        .space_count = 3,
    };
    primary.space_ids[0] = 101;
    primary.space_ids[1] = 102;
    primary.space_ids[2] = 103;
    observation.addDisplay(primary);
    var secondary: NativeDisplayObservation = .{
        .display_id = 2,
        .observed_space_id = 201,
        .space_count = 1,
    };
    secondary.space_ids[0] = 201;
    observation.addDisplay(secondary);

    const previous: NativeTopology = .{};
    const mapped = mapNativeTopology(observation, &previous, &workspace_topology, &catalog, 3, 1, .preserve_space_ids).?;

    try testing.expectEqual(@as(?WorkspaceId, 1), mapped.observedWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 3), mapped.observedWorkspace(2));
    try testing.expectEqual(@as(?NativeSpaceId, 101), mapped.findDisplay(1).?.spaceForWorkspace(2));
    try testing.expect(mapped.findDisplay(1).?.workspaceForSpace(103) == null);
}

test "native topology mapping ignores an activated extra Space" {
    const testing = std.testing;
    var previous: NativeTopology = .{};
    var primary = DisplayTopology.init(1, 102);
    primary.addSpace(.{ .id = 101, .workspace_id = 1 });
    primary.addSpace(.{ .id = 102, .workspace_id = 2 });
    previous.addDisplay(primary);
    var secondary = DisplayTopology.init(2, 201);
    secondary.addSpace(.{ .id = 201, .workspace_id = 3 });
    previous.addDisplay(secondary);

    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 101 }, .workspace_id = 1, .display_id = 1 });
    catalog.add(.{ .key = .{ .id = 102 }, .workspace_id = 2, .display_id = 1 });
    catalog.add(.{ .key = .{ .id = 201 }, .workspace_id = 3, .display_id = 2 });
    var workspace_topology: WorkspaceTopology = .{};
    workspace_topology.addDisplay(.{ .display_id = 1, .active_workspace_id = 2 });
    workspace_topology.addDisplay(.{ .display_id = 2, .active_workspace_id = 3 });

    var observation: NativeTopologyObservation = .{};
    var observed_primary: NativeDisplayObservation = .{
        .display_id = 1,
        .observed_space_id = 103,
        .space_count = 3,
    };
    observed_primary.space_ids[0] = 101;
    observed_primary.space_ids[1] = 102;
    observed_primary.space_ids[2] = 103;
    observation.addDisplay(observed_primary);
    var observed_secondary: NativeDisplayObservation = .{
        .display_id = 2,
        .observed_space_id = 201,
        .space_count = 1,
    };
    observed_secondary.space_ids[0] = 201;
    observation.addDisplay(observed_secondary);

    const mapped = mapNativeTopology(observation, &previous, &workspace_topology, &catalog, 3, 1, .preserve_space_ids).?;

    try testing.expect(mapped.eql(&previous));
    try testing.expect(mapped.findDisplay(1).?.workspaceForSpace(103) == null);
}

test "initial topology mapping binds logical workspaces to physical Spaces" {
    const testing = std.testing;
    var observation: NativeTopologyObservation = .{};
    var secondary: NativeDisplayObservation = .{
        .display_id = 22,
        .observed_space_id = 201,
        .space_count = 2,
    };
    secondary.space_ids[0] = 201;
    secondary.space_ids[1] = 202;
    observation.addDisplay(secondary);

    var primary: NativeDisplayObservation = .{
        .display_id = 11,
        .observed_space_id = 102,
        .space_count = 3,
    };
    primary.space_ids[0] = 101;
    primary.space_ids[1] = 102;
    primary.space_ids[2] = 103;
    observation.addDisplay(primary);

    const previous: NativeTopology = .{};
    const workspace_topology: WorkspaceTopology = .{};
    const catalog: SpaceCatalog = .{};
    const mapped = mapNativeTopology(
        observation,
        &previous,
        &workspace_topology,
        &catalog,
        4,
        11,
        .native_order,
    ).?;

    try testing.expectEqual(@as(?WorkspaceId, 2), mapped.observedWorkspace(11));
    try testing.expectEqual(@as(?WorkspaceId, 4), mapped.observedWorkspace(22));
    try testing.expectEqual(@as(?NativeSpaceId, 101), mapped.findDisplay(11).?.spaceForWorkspace(1));
    try testing.expectEqual(@as(?NativeSpaceId, 102), mapped.findDisplay(11).?.spaceForWorkspace(2));
    try testing.expectEqual(@as(?NativeSpaceId, 103), mapped.findDisplay(11).?.spaceForWorkspace(3));
    try testing.expectEqual(@as(?NativeSpaceId, 201), mapped.findDisplay(22).?.spaceForWorkspace(4));
    try testing.expect(mapped.findDisplay(22).?.workspaceForSpace(202) == null);

    var alternate_observation = observation;
    alternate_observation.displays[1].observed_space_id = 103;
    const alternate = mapNativeTopology(
        alternate_observation,
        &previous,
        &workspace_topology,
        &catalog,
        4,
        11,
        .native_order,
    ).?;
    var workspace_id: WorkspaceId = 1;
    while (workspace_id <= 4) : (workspace_id += 1) {
        try testing.expectEqual(
            mapped.spaceForWorkspace(workspace_id).?.key.id,
            alternate.spaceForWorkspace(workspace_id).?.key.id,
        );
    }
}

test "fullscreen observation preserves ordinary mapping through startup and topology changes" {
    const testing = std.testing;
    var observation: NativeTopologyObservation = .{};
    var primary: NativeDisplayObservation = .{
        .display_id = 1,
        .observed_space_id = 65,
        .space_count = 2,
    };
    primary.space_ids[0] = 57;
    primary.space_ids[1] = 58;
    observation.addDisplay(primary);
    var secondary: NativeDisplayObservation = .{
        .display_id = 2,
        .observed_space_id = 3,
        .space_count = 1,
    };
    secondary.space_ids[0] = 3;
    observation.addDisplay(secondary);
    const empty: NativeTopology = .{};
    const workspace_topology: WorkspaceTopology = .{};
    const catalog: SpaceCatalog = .{};
    const initial = mapNativeTopology(observation, &empty, &workspace_topology, &catalog, 3, 1, .native_order).?;
    var model = initializedModel(initial);
    try testing.expectEqual(@as(NativeSpaceId, 65), model.native_topology.findDisplay(1).?.observed_space_id);
    try testing.expectEqual(@as(?WorkspaceId, null), model.observedWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 1), model.activeWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 3), model.activeWorkspace(2));
    try testing.expect(model.space(.{ .id = 65 }) == null);

    observation.displays[0].observed_space_id = 58;
    const desktop = mapNativeTopology(observation, &initial, &model.workspace_topology, &model.spaces, 3, 1, .preserve_space_ids).?;
    model = reduceCopy(model, .{ .native_topology_observed = .{ .topology = &desktop, .epoch = 0, .at_ms = 10 } }).model;
    try testing.expectEqual(@as(?WorkspaceId, 2), model.activeWorkspace(1));

    observation.displays[0].observed_space_id = 65;
    const fullscreen = mapNativeTopology(observation, &desktop, &model.workspace_topology, &model.spaces, 3, 1, .preserve_space_ids).?;
    model = reduceCopy(model, .{ .native_topology_observed = .{ .topology = &fullscreen, .epoch = 0, .at_ms = 20 } }).model;
    try testing.expectEqual(@as(NativeSpaceId, 65), model.native_topology.findDisplay(1).?.observed_space_id);
    try testing.expectEqual(@as(?WorkspaceId, 2), model.activeWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, null), model.observedWorkspace(1));

    // A replaced ordinary desktop forces the non-stable mapping path while
    // fullscreen is visible; it must not require fullscreen in the catalog.
    observation.displays[0].space_ids[0] = 59;
    const replaced = mapNativeTopology(observation, &fullscreen, &model.workspace_topology, &model.spaces, 3, 1, .preserve_space_ids).?;
    try testing.expectEqual(@as(?NativeSpaceId, 59), replaced.findDisplay(1).?.spaceForWorkspace(1));
    try testing.expectEqual(@as(?NativeSpaceId, 58), replaced.findDisplay(1).?.spaceForWorkspace(2));
    try testing.expectEqual(@as(NativeSpaceId, 65), replaced.findDisplay(1).?.observed_space_id);
}

test "secondary fullscreen retains workspace and explicit switch leaves fullscreen" {
    const testing = std.testing;
    const desktop = testTopology(102, 202);
    var model = initializedModel(desktop);
    const fullscreen = testTopology(102, 65);
    model = reduceCopy(model, .{ .native_topology_observed = .{ .topology = &fullscreen, .epoch = 0, .at_ms = 10 } }).model;
    try testing.expectEqual(@as(?WorkspaceId, 2), model.activeWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 5), model.activeWorkspace(2));
    try testing.expectEqual(@as(?WorkspaceId, null), model.observedWorkspace(2));

    const requested = reduceCopy(model, .{ .request_workspace_switch = .{
        .target = model.spaceForWorkspace(2, 5).?,
        .at_ms = 20,
    } });
    try testing.expect(requested.model.pending_switch != null);
    try testing.expectEqual(@as(NativeSpaceId, 202), requested.model.pending_switch.?.request.target.key.id);

    const returned = reduceCopy(model, .{ .native_topology_observed = .{ .topology = &desktop, .epoch = 0, .at_ms = 30 } });
    try testing.expectEqual(@as(?WorkspaceId, 5), returned.model.observedWorkspace(2));
    try testing.expectEqual(@as(?WorkspaceId, 5), returned.model.activeWorkspace(2));
    try testing.expectEqual(@as(u8, 6), returned.model.spaces.space_count);
}

test "switch effect preserves target Space identity across displays" {
    const testing = std.testing;
    var model = initializedModel(testTopology(102, 201));
    model = reduceCopy(model, switchRequest(&model, 2, 5, 100)).model;
    const transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &model.native_topology,
        .epoch = model.pending_switch.?.epoch,
        .at_ms = 110,
        .is_animating = false,
    } });
    const effect = transition.effects[0].switch_native_space;

    try testing.expect(effect.request.target.key.eql(.{ .id = 202 }));
    try testing.expectEqual(@as(DisplayId, 2), effect.request.target.display_id);
    try testing.expectEqual(@as(WorkspaceId, 5), effect.request.target.workspace_id);
}

/// A move key press for the focused display's workspace, with displays
/// numbered in topology order.
fn workspaceMoveRequest(model: *const Model, target: DisplayChoice, at_ms: TimestampMs) Event {
    var order: DisplayOrder = .{};
    for (model.native_topology.displays[0..model.native_topology.display_count]) |display| {
        order.display_ids[order.display_count] = display.display_id;
        order.display_count += 1;
    }
    return .{ .request_native_workspace_move = .{
        .command = .{ .target = target, .display_order = order },
        .at_ms = at_ms,
    } };
}

/// One window per listed Space, with the Space's ID, focused on its workspace.
fn adoptTestWindows(model: *Model, space_ids: []const NativeSpaceId) void {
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

/// Displays 1, 2, ... with the listed Spaces, numbered in order and each
/// showing its first Space.
fn testDisplays(displays: []const []const NativeSpaceId) NativeTopology {
    var topology: NativeTopology = .{};
    var workspace_id: WorkspaceId = 1;
    for (displays, 1..) |space_ids, display_id| {
        var display = DisplayTopology.init(@intCast(display_id), space_ids[0]);
        for (space_ids) |space_id| {
            display.addSpace(.{ .id = space_id, .workspace_id = workspace_id });
            workspace_id += 1;
        }
        topology.addDisplay(display);
    }
    return topology;
}

/// Displays 1, 2, ... each listing `{ space_id, workspace_id }` pairs in
/// Mission Control order and showing its first Space.
fn observedTopology(displays: []const []const [2]u64) NativeTopology {
    var topology: NativeTopology = .{};
    for (displays, 1..) |spaces, display_id| {
        var display = DisplayTopology.init(@intCast(display_id), spaces[0][0]);
        for (spaces) |space| display.addSpace(.{ .id = space[0], .workspace_id = @intCast(space[1]) });
        topology.addDisplay(display);
    }
    return topology;
}

fn startTestWorkspaceMove(model: *Model, at_ms: TimestampMs) void {
    const pending = model.pending_native_workspace_move.?;
    _ = reduce(model, .{ .native_workspace_move_started = .{ .epoch = pending.epoch, .succeeded = true, .at_ms = at_ms } });
}

fn observeTestWorkspaceMove(model: *Model, topology: ?*const NativeTopology, at_ms: TimestampMs) Transition {
    return reduce(model, .{ .native_workspace_move_observed = .{
        .epoch = model.pending_native_workspace_move.?.epoch,
        .topology = topology,
        .at_ms = at_ms,
    } });
}

fn expectEffectTags(transition: Transition, expected: []const std.meta.Tag(Effect)) !void {
    try std.testing.expectEqual(expected.len, transition.effect_count);
    for (expected, transition.effects[0..transition.effect_count]) |tag, effect| {
        try std.testing.expectEqual(tag, std.meta.activeTag(effect));
    }
}

fn expectSteps(pending: PendingNativeWorkspaceMove, expected: []const SpaceMoveStep) !void {
    try std.testing.expectEqual(expected.len, pending.step_count);
    for (expected, pending.stepList()) |want, got| try std.testing.expectEqualDeep(want, got);
}

/// Workspace 1 (Space 101) moves from display 1 onto display 2, which shows
/// workspace 4 (Space 201), and lands.
fn landTestWorkspaceMove(model: *Model) !Transition {
    model.* = initializedModel(testTopology(101, 201));
    adoptTestWindows(model, &.{ 101, 102, 201 });
    _ = reduce(model, workspaceMoveRequest(model, .{ .slot = 1 }, 100));
    startTestWorkspaceMove(model, 105);
    const landed = observedTopology(&.{
        &.{ .{ 102, 2 }, .{ 103, 3 } },
        &.{ .{ 101, 1 }, .{ 201, 4 }, .{ 202, 5 }, .{ 203, 6 } },
    });
    return observeTestWorkspaceMove(model, &landed, 110);
}

test "workspace move hands the target display over to the moving Space" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    try expectEffectTags(
        reduce(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100)),
        &.{ .workspace_transition_started, .move_native_workspace_spaces },
    );
    const pending = model.pending_native_workspace_move.?;
    try testing.expect(pending.backfill == null);
    // The transition guards the moving workspace, not the displaced one.
    try testing.expect(model.workspace_transition.?.target.key.eql(.{ .id = 101 }));
    try expectSteps(pending, &.{
        .{ .move_before = .{ .space = .{ .space = 101 }, .anchor = .{ .space = 201 } } },
        .{ .move_to_end = .{ .space = .{ .space = 201 }, .display_id = 1 } },
        .{ .move_after = .{ .space = .{ .space = 201 }, .anchor = .{ .space = 101 } } },
    });
}

test "workspace move lands when the target display shows the moved Space" {
    const testing = std.testing;
    var model: Model = undefined;
    const transition = try landTestWorkspaceMove(&model);

    try expectEffectTags(transition, &.{ .native_workspace_move_completed, .hide_native_spaces });
    // The displaced Space stepped off the target display while current.
    try testing.expectEqualSlices(NativeSpaceId, &.{201}, transition.effects[1].hide_native_spaces.slice());
    try testing.expect(model.pending_native_workspace_move == null);
    // It followed the moved Space to the target display.
    const settling = model.workspace_transition.?;
    try testing.expect(settling.target.key.eql(.{ .id = 101 }));
    try testing.expectEqual(@as(DisplayId, 2), settling.target.display_id);
    try testing.expectEqual(@as(WorkspaceId, 1), settling.target.workspace_id);
    try testing.expectEqual(@as(?WorkspaceId, 2), model.activeWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 1), model.activeWorkspace(2));
    try testing.expectEqual(@as(?DisplayId, 2), model.focusedDisplay());
    try testing.expectEqual(@as(DisplayId, 2), model.space(.{ .id = 101 }).?.display_id);
    try testing.expectEqual(@as(WorkspaceId, 1), model.space(.{ .id = 101 }).?.workspace_id);
    const target_display = model.native_topology.findDisplay(2).?;
    try testing.expectEqual(@as(NativeSpaceId, 101), target_display.spaces[0].id);
    try testing.expectEqual(@as(NativeSpaceId, 201), target_display.spaces[1].id);
    // Windows and layouts stay keyed by their Space.
    try testing.expect(model.window(101).?.space_key.eql(.{ .id = 101 }));
    try testing.expect(model.window(201).?.space_key.eql(.{ .id = 201 }));
    try testing.expect(model.layout.contains(.{ .id = 101 }, 101));
    // Both crossed displays; Space 102 stayed put.
    try testing.expect(model.geometry.get(101).?.is_size_unknown);
    try testing.expect(model.geometry.get(201).?.is_size_unknown);
    try testing.expect(!model.geometry.get(102).?.is_size_unknown);
    try testing.expectEqual(@as(?WindowId, 101), model.focusedWorkspaceWindow(1));
    try testing.expectEqual(@as(?WindowId, 201), model.focusedWorkspaceWindow(4));
}

test "workspace move waits through intermediate topologies" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    _ = reduce(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100));
    startTestWorkspaceMove(&model, 105);

    // The target already shows W, but X has not returned to it yet.
    const midway = observedTopology(&.{
        &.{ .{ 102, 2 }, .{ 103, 3 }, .{ 201, 4 } },
        &.{ .{ 101, 1 }, .{ 202, 5 }, .{ 203, 6 } },
    });
    try expectEffectTags(observeTestWorkspaceMove(&model, &midway, 110), &.{});
    try testing.expectEqual(@as(?TimestampMs, 120), model.pending_native_workspace_move.?.observe_at_ms);
    try testing.expectEqual(@as(?WorkspaceId, 1), model.activeWorkspace(1));
}

test "only workspace trades displays, even when a workspace is empty" {
    const testing = std.testing;
    var model = initializedModel(testDisplays(&.{ &.{101}, &.{ 201, 202 } }));
    adoptTestWindows(&model, &.{ 101, 201 });

    _ = reduce(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100));
    const pending = model.pending_native_workspace_move.?;
    try testing.expect(pending.isExchange());
    try expectSteps(pending, &.{
        .{ .create_temporary = 1 },
        .{ .move_before = .{ .space = .{ .space = 101 }, .anchor = .{ .space = 201 } } },
        .{ .move_to_end = .{ .space = .{ .space = 201 }, .display_id = 1 } },
        .{ .move_to_end = .{ .space = .temporary, .display_id = 2 } },
        .destroy_temporary,
    });

    startTestWorkspaceMove(&model, 105);
    const landed = observedTopology(&.{ &.{.{ 201, 2 }}, &.{ .{ 101, 1 }, .{ 202, 3 } } });
    try expectEffectTags(observeTestWorkspaceMove(&model, &landed, 110), &.{.native_workspace_move_completed});
    try testing.expectEqual(@as(?WorkspaceId, 2), model.activeWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 1), model.activeWorkspace(2));
    try testing.expect(model.window(101).?.space_key.eql(.{ .id = 101 }));
    try testing.expect(model.window(201).?.space_key.eql(.{ .id = 201 }));
}

test "move key pressed while a move is in flight is rejected" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    _ = reduce(&model, workspaceMoveRequest(&model, .next, 100));
    const epoch = model.pending_native_workspace_move.?.epoch;

    try expectEffectTags(reduce(&model, workspaceMoveRequest(&model, .next, 105)), &.{.native_workspace_move_rejected});
    try testing.expectEqual(epoch, model.pending_native_workspace_move.?.epoch);
}

test "move key pressed right after a move lands moves it back in order" {
    const testing = std.testing;
    var model: Model = undefined;
    _ = try landTestWorkspaceMove(&model);

    // The first move's transition is still settling; the second supersedes it.
    try expectEffectTags(reduce(&model, workspaceMoveRequest(&model, .next, 120)), &.{
        .workspace_transition_settled,
        .workspace_transition_started,
        .move_native_workspace_spaces,
    });
    const next = model.pending_native_workspace_move.?;
    try testing.expect(next.source.key.eql(.{ .id = 101 }));
    try testing.expect(next.target.key.eql(.{ .id = 102 }));
    try expectSteps(next, &.{
        .{ .move_before = .{ .space = .{ .space = 101 }, .anchor = .{ .space = 102 } } },
        .{ .move_to_end = .{ .space = .{ .space = 102 }, .display_id = 2 } },
        .{ .move_after = .{ .space = .{ .space = 102 }, .anchor = .{ .space = 101 } } },
    });
}

test "move to a display that does not exist is rejected" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    const transition = reduce(&model, workspaceMoveRequest(&model, .{ .slot = 7 }, 100));
    try expectEffectTags(transition, &.{.native_workspace_move_rejected});
    try testing.expect(model.pending_native_workspace_move == null);
}

test "workspace move fails when its steps cannot be submitted" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    const original = model.native_topology;
    _ = reduce(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100));
    const pending = model.pending_native_workspace_move.?;

    const transition = reduce(&model, .{ .native_workspace_move_started = .{ .epoch = pending.epoch, .succeeded = false, .at_ms = 110 } });
    try expectEffectTags(transition, &.{ .workspace_transition_settled, .native_workspace_move_failed });
    try testing.expect(model.pending_native_workspace_move == null);
    try testing.expect(model.workspace_transition == null);
    try testing.expect(model.native_topology.eql(&original));
}

test "workspace move that never lands fails at its deadline" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    const original = model.native_topology;
    _ = reduce(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100));
    startTestWorkspaceMove(&model, 105);
    const deadline_at_ms = model.pending_native_workspace_move.?.deadline_at_ms;

    try expectEffectTags(observeTestWorkspaceMove(&model, &original, deadline_at_ms - 1), &.{});
    try expectEffectTags(observeTestWorkspaceMove(&model, null, deadline_at_ms), &.{
        .workspace_transition_settled,
        .native_workspace_move_failed,
    });
    try testing.expect(model.pending_native_workspace_move == null);
    try testing.expect(model.native_topology.eql(&original));
}

test "workspace move is observed when it starts, then fast, then at the slow pace" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    _ = reduce(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100));
    try testing.expect(model.nativeWorkspaceMoveObservation() == null);

    startTestWorkspaceMove(&model, 105);
    try testing.expectEqual(@as(TimestampMs, 105), model.dueNativeWorkspaceMoveObservation(105).?.due_at_ms);

    _ = observeTestWorkspaceMove(&model, null, 105);
    try testing.expect(model.dueNativeWorkspaceMoveObservation(114) == null);
    try testing.expectEqual(@as(TimestampMs, 115), model.dueNativeWorkspaceMoveObservation(115).?.due_at_ms);

    _ = observeTestWorkspaceMove(&model, null, 200);
    try testing.expectEqual(@as(TimestampMs, 300), model.nativeWorkspaceMoveObservation().?.due_at_ms);

    const deadline_at_ms = model.pending_native_workspace_move.?.deadline_at_ms;
    _ = observeTestWorkspaceMove(&model, null, deadline_at_ms - 1);
    try testing.expectEqual(deadline_at_ms, model.nativeWorkspaceMoveObservation().?.due_at_ms);
}

test "space changes during a workspace move do not schedule their own observation" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    _ = reduce(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100));
    try expectEffectTags(reduce(&model, .{ .native_space_changed = 105 }), &.{});
    try testing.expect(model.observation_timer == null);
}

test "topology observed during a workspace move is not adopted" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    _ = reduce(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100));
    const before = model.native_topology;

    const midway = observedTopology(&.{
        &.{ .{ 102, 2 }, .{ 103, 3 }, .{ 201, 4 } },
        &.{ .{ 101, 1 }, .{ 202, 5 }, .{ 203, 6 } },
    });
    try expectEffectTags(reduce(&model, .{ .native_topology_observed = .{
        .topology = &midway,
        .epoch = 0,
        .at_ms = 105,
        .is_animating = false,
    } }), &.{});
    try testing.expect(model.native_topology.eql(&before));
}

test "Space catalog preserves physical identity when placement changes" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 22 });

    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    catalog.spaces[1].display_id = 11;
    model = reduceCopy(model, .{ .replace_space_catalog = &catalog }).model;

    const moved = model.space(.{ .id = 2 }).?;
    try testing.expectEqual(@as(DisplayId, 11), moved.display_id);
    try testing.expect(moved.key.eql(.{ .id = 2 }));
}

test "workspace and focused display are reducer owned" {
    const testing = std.testing;
    var topology: WorkspaceTopology = .{};
    topology.addDisplay(.{ .display_id = 11, .active_workspace_id = 1 });
    topology.addDisplay(.{ .display_id = 22, .active_workspace_id = 2 });

    var transition = reduceCopy(.{}, .{ .replace_workspace_topology = topology });
    transition = reduceCopy(transition.model, .{ .activate_workspace = .{
        .display_id = 11,
        .workspace_id = 3,
    } });
    transition = reduceCopy(transition.model, .{ .focus_display = 22 });

    try testing.expectEqual(@as(?WorkspaceId, 3), transition.model.activeWorkspace(11));
    try testing.expectEqual(@as(?WorkspaceId, 2), transition.model.activeWorkspace(22));
    try testing.expectEqual(@as(?DisplayId, 22), transition.model.focusedDisplay());
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
}

test "off-screen cleanup waits out a workspace transition" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    adoptTestWindows(&model, &.{101});

    var transition = reduceCopy(model, .{ .offscreen_window_list_observed = 1101 });
    try testing.expectEqual(@as(i32, 1101), transition.effects[0].clean_offscreen_windows.process_id);

    const switching = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .switch_workspace,
        .target = model.space(.{ .id = 102 }).?,
        .at_ms = 100,
    } }).model;
    transition = reduceCopy(switching, .{ .offscreen_window_list_observed = 1101 });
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

test "display move transition follows stable Space identity" {
    const testing = std.testing;
    var catalog: SpaceCatalog = .{};
    catalog.add(.{ .key = .{ .id = 1 }, .workspace_id = 1, .display_id = 11 });
    catalog.add(.{ .key = .{ .id = 2 }, .workspace_id = 2, .display_id = 22 });

    var model = reduceCopy(.{}, .{ .replace_space_catalog = &catalog }).model;
    model = reduceCopy(model, .{ .start_workspace_transition = .{
        .kind = .move_workspace_to_display,
        .target = model.space(.{ .id = 2 }).?,
        .at_ms = 100,
    } }).model;

    catalog.spaces[1].display_id = 11;
    model = reduceCopy(model, .{ .replace_space_catalog = &catalog }).model;

    try testing.expect(model.workspace_transition.?.target.key.eql(.{ .id = 2 }));
    try testing.expectEqual(@as(DisplayId, 11), model.workspace_transition.?.target.display_id);
    try testing.expectEqual(WorkspaceTransitionKind.move_workspace_to_display, model.workspace_transition.?.kind);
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
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, switchRequest(&model, 1, 2, 100)).model;
    const epoch = model.workspace_transition.?.epoch;

    model = reduceCopy(model, windowFocusObservation(&model, 10, 41, .ax, .{ .id = 102 }, false, null)).model;
    model = reduceCopy(model, windowFocusObservation(&model, 20, 42, .drag, .{ .id = 101 }, false, null)).model;
    model = reduceCopy(model, windowFocusObservation(&model, 10, 41, .drag, .{ .id = 102 }, false, null)).model;

    try testing.expectEqual(@as(u8, 2), model.pendingFocusCount());
    var transition = reduceCopy(model, .request_pending_focus);
    const pending = transition.effects[0].apply_pending_focus;
    try testing.expectEqual(@as(WindowId, 41), pending.window_id);
    try testing.expectEqual(FocusEventSource.drag, pending.source);
    try testing.expectEqual(epoch, pending.transition_epoch);
    try testing.expectEqual(@as(u8, 1), transition.model.pendingFocusCount());

    transition = reduceCopy(
        transition.model,
        windowFocusObservation(&transition.model, 10, 41, .drag, .{ .id = 102 }, true, epoch),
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

test "native switch ignores follow focus until Space observation" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, switchRequest(&model, 1, 2, 100)).model;
    model = reduceCopy(model, .{ .app_activated = 10 }).model;
    const transition = reduceCopy(model, followFocusObservation(&model, .{ .id = 101 }, false));

    try testing.expect(!transition.model.hasDeferredFollowFocus());
    try testing.expectEqual(std.meta.Tag(Effect).follow_focus_ignored_during_native_switch, std.meta.activeTag(transition.effects[0]));
}

test "hidden focus without a transition requests a workspace switch" {
    const testing = std.testing;
    const model = reduceCopy(initializedModel(testTopology(101, null)), .{ .app_activated = 10 }).model;
    const transition = reduceCopy(model, followFocusObservation(&model, .{ .id = 102 }, false));

    try testing.expect(transition.model.pending_switch.?.request.target.key.eql(.{ .id = 102 }));
    try testing.expectEqual(std.meta.Tag(Effect).workspace_transition_started, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(std.meta.Tag(Effect).observe_native_topology, std.meta.activeTag(transition.effects[1]));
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

test "Spaces settings report their first reading and each change" {
    const testing = std.testing;
    const defaults: SpacesSettings = .{ .rearranges_automatically = true, .displays_share_spaces = false };
    var transition = reduceCopy(.{}, .{ .spaces_settings_observed = defaults });
    try testing.expectEqual(@as(?SpacesSettings, defaults), transition.model.spaces_settings);
    try testing.expectEqual(@as(u8, 1), transition.effect_count);
    try testing.expectEqual(defaults, transition.effects[0].spaces_settings_changed);

    transition = reduceCopy(transition.model, .{ .spaces_settings_observed = defaults });
    try testing.expectEqual(@as(u8, 0), transition.effect_count);

    const shared: SpacesSettings = .{ .rearranges_automatically = true, .displays_share_spaces = true };
    transition = reduceCopy(transition.model, .{ .spaces_settings_observed = shared });
    try testing.expectEqual(@as(u8, 1), transition.effect_count);
    try testing.expectEqual(shared, transition.effects[0].spaces_settings_changed);
}

test "hidden AX focus from an inactive app does not switch workspace" {
    const testing = std.testing;
    const model = reduceCopy(initializedModel(testTopology(101, null)), .{ .app_activated = 11 }).model;
    const transition = reduceCopy(model, followFocusObservation(&model, .{ .id = 102 }, false));

    try testing.expect(transition.model.pending_switch == null);
    try testing.expect(!transition.model.hasDeferredFollowFocus());
    try testing.expectEqual(@as(usize, 1), transition.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).follow_focus_ignored_inactive_app, std.meta.activeTag(transition.effects[0]));
}

test "hidden focus from user input switches workspace for an inactive app" {
    const testing = std.testing;
    const model = reduceCopy(initializedModel(testTopology(101, null)), .{ .app_activated = 11 }).model;
    var event = followFocusObservation(&model, .{ .id = 102 }, false);
    event.follow_focus_observed.source = .keyboard;
    const transition = reduceCopy(model, event);

    try testing.expect(transition.model.pending_switch.?.request.target.key.eql(.{ .id = 102 }));
    try testing.expectEqual(std.meta.Tag(Effect).workspace_transition_started, std.meta.activeTag(transition.effects[0]));
}

test "native window move retries then requests rollback" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    var transition = reduceCopy(model, trackNativeWindowMove(&model, 42, 1, 2));
    model = transition.model;
    const epoch = model.pendingNativeWindowMove(42).?.epoch;

    try testing.expectEqual(@as(u16, 1), model.pending_native_window_moves.count);
    try testing.expectEqual(@as(u8, native_window_move_attempts_max), model.pendingNativeWindowMove(42).?.attempts_remaining);

    transition = reduceCopy(model, .{ .native_window_move_observed = .{
        .window_id = 42,
        .epoch = epoch,
        .observation = .pending,
    } });
    model = transition.model;
    try testing.expect(model.pendingNativeWindowMove(42).?.has_retried);
    try testing.expectEqual(std.meta.Tag(Effect).retry_native_window_move, std.meta.activeTag(transition.effects[0]));

    var checks_remaining: u8 = native_window_move_attempts_max - 1;
    while (checks_remaining > 0) : (checks_remaining -= 1) {
        transition = reduceCopy(model, .{ .native_window_move_observed = .{
            .window_id = 42,
            .epoch = epoch,
            .observation = .pending,
        } });
        model = transition.model;
        try testing.expectEqual(@as(u8, 0), transition.effect_count);
    }

    transition = reduceCopy(model, .{ .native_window_move_observed = .{
        .window_id = 42,
        .epoch = epoch,
        .observation = .pending,
    } });
    try testing.expectEqual(std.meta.Tag(Effect).rollback_native_window_move, std.meta.activeTag(transition.effects[0]));
}

test "native window move rollback result is epoch checked" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, trackNativeWindowMove(&model, 42, 1, 2)).model;
    const stale_epoch = model.pendingNativeWindowMove(42).?.epoch;
    model = reduceCopy(model, trackNativeWindowMove(&model, 42, 1, 3)).model;
    const current_epoch = model.pendingNativeWindowMove(42).?.epoch;

    var transition = reduceCopy(model, .{ .native_window_move_rollback_result = .{
        .window_id = 42,
        .epoch = stale_epoch,
        .succeeded = true,
    } });
    try testing.expectEqual(current_epoch, transition.model.pendingNativeWindowMove(42).?.epoch);
    try testing.expectEqual(@as(u8, 0), transition.effect_count);

    transition = reduceCopy(transition.model, .{ .native_window_move_rollback_result = .{
        .window_id = 42,
        .epoch = current_epoch,
        .succeeded = false,
    } });
    try testing.expect(transition.model.pendingNativeWindowMove(42) != null);
    try testing.expectEqual(std.meta.Tag(Effect).native_window_move_rollback_deferred, std.meta.activeTag(transition.effects[0]));

    transition = reduceCopy(transition.model, .{ .native_window_move_rollback_result = .{
        .window_id = 42,
        .epoch = current_epoch,
        .succeeded = true,
    } });
    try testing.expect(transition.model.pendingNativeWindowMove(42) == null);
    try testing.expectEqual(std.meta.Tag(Effect).native_window_move_rolled_back, std.meta.activeTag(transition.effects[0]));
}

test "native window move confirmation and ownership change terminate intent" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, trackNativeWindowMove(&model, 42, 1, 2)).model;
    var epoch = model.pendingNativeWindowMove(42).?.epoch;

    var transition = reduceCopy(model, .{ .native_window_move_observed = .{
        .window_id = 42,
        .epoch = epoch,
        .observation = .confirmed,
    } });
    try testing.expect(transition.model.pendingNativeWindowMove(42) == null);
    try testing.expectEqual(std.meta.Tag(Effect).native_window_move_confirmed, std.meta.activeTag(transition.effects[0]));
    // Workspace 2 is not shown, so its Space is ordered out behind the window.
    try testing.expectEqualSlices(NativeSpaceId, &.{102}, transition.effects[1].hide_native_spaces.slice());

    model = reduceCopy(transition.model, trackNativeWindowMove(&transition.model, 42, 1, 2)).model;
    epoch = model.pendingNativeWindowMove(42).?.epoch;
    transition = reduceCopy(model, .{ .native_window_move_observed = .{
        .window_id = 42,
        .epoch = epoch,
        .observation = .ownership_changed,
    } });
    try testing.expect(transition.model.pendingNativeWindowMove(42) == null);
    try testing.expectEqual(std.meta.Tag(Effect).native_window_move_cancelled, std.meta.activeTag(transition.effects[0]));
}

test "pending native window move follows Space identity across ordinal changes" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, trackNativeWindowMove(&model, 42, 1, 2)).model;

    var topology: NativeTopology = .{};
    var display = DisplayTopology.init(1, 101);
    display.addSpace(.{ .id = 101, .workspace_id = 1 });
    display.addSpace(.{ .id = 103, .workspace_id = 2 });
    display.addSpace(.{ .id = 102, .workspace_id = 3 });
    topology.addDisplay(display);

    const transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &topology,
        .epoch = 99,
        .at_ms = 100,
    } });
    const pending = transition.model.pendingNativeWindowMove(42).?;

    try testing.expect(pending.target.key.eql(.{ .id = 102 }));
    try testing.expectEqual(@as(WorkspaceId, 3), pending.target.workspace_id);
}

test "stale timer cannot observe for newer switch" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    var transition = reduceCopy(model, switchRequest(&model, 1, 2, 100));
    model = transition.model;
    const stale_epoch = model.pending_switch.?.epoch;

    transition = reduceCopy(model, .{ .native_switch_effect_failed = .{
        .epoch = stale_epoch,
        .at_ms = 110,
    } });
    model = transition.model;
    transition = reduceCopy(model, switchRequest(&model, 1, 3, 120));
    model = transition.model;

    transition = reduceCopy(model, .{ .observation_timer_fired = .{
        .epoch = stale_epoch,
        .at_ms = 1000,
    } });

    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    try testing.expectEqual(@as(?WorkspaceId, 3), transition.model.desiredWorkspace(1));
}

test "rapid switch requests keep only latest target" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    var transition = reduceCopy(model, switchRequest(&model, 1, 2, 100));
    model = transition.model;
    transition = reduceCopy(model, switchRequest(&model, 1, 3, 110));
    model = transition.model;
    transition = reduceCopy(model, switchRequest(&model, 1, 1, 120));

    try testing.expectEqual(@as(?WorkspaceId, 1), transition.model.desiredWorkspace(1));
    try testing.expectEqual(@as(?WorkspaceId, 1), if (transition.model.queued_switch) |queued| queued.target.workspace_id else null);
}

test "workspace hotkeys queue the observed workspace without replacing the pending transition" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, .{ .request_workspace_switch = .{
        .target = model.spaceForWorkspace(1, 2).?,
        .at_ms = 100,
    } }).model;
    const epoch = model.pending_switch.?.epoch;
    model = reduceCopy(model, .{ .request_workspace_switch = .{
        .target = model.spaceForWorkspace(1, 3).?,
        .at_ms = 110,
    } }).model;
    const transition = reduceCopy(model, .{ .request_workspace_switch = .{
        .target = model.spaceForWorkspace(1, 1).?,
        .at_ms = 120,
    } });

    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    try testing.expectEqual(epoch, transition.model.workspace_transition.?.epoch);
    try testing.expectEqual(@as(WorkspaceId, 1), transition.model.queued_switch.?.target.workspace_id);
}

test "unexpected landing recovers toward latest queued target" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, switchRequest(&model, 1, 2, 100)).model;
    model = deliverTestSwitch(model, 105);
    const pending = model.pending_switch.?;
    model = reduceCopy(model, switchRequest(&model, 1, 3, 110)).model;
    var transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = pending.epoch,
        .at_ms = pending.deadline_at_ms,
        .is_animating = false,
    } });

    model = transition.model;
    try testing.expectEqual(@as(?WorkspaceId, 3), model.desiredWorkspace(1));
    try testing.expect(model.queued_switch == null);
    try testing.expect(!model.pending_switch.?.has_retried);
    model = deliverTestSwitch(model, pending.deadline_at_ms + 1);
    const recovered = model.pending_switch.?;
    transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = recovered.epoch,
        .at_ms = recovered.deadline_at_ms - 1,
        .is_animating = false,
    } });
    try testing.expect(!transition.model.isNativeSwitchPending());
    try testing.expectEqual(@as(?WorkspaceId, 3), transition.model.activeWorkspace(1));
    try testing.expectEqual(std.meta.Tag(Effect).native_switch_completed, std.meta.activeTag(transition.effects[0]));
}

test "native switch waits for idle before preparing gestures" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, switchRequest(&model, 1, 2, 100)).model;
    const epoch = model.pending_switch.?.epoch;
    for ([_]?bool{ true, null }) |is_animating| {
        const transition = reduceCopy(model, .{ .native_topology_observed = .{
            .topology = &testTopology(101, null),
            .epoch = epoch,
            .at_ms = 200,
            .is_animating = is_animating,
        } });
        try testing.expectEqual(@as(u8, 0), transition.effect_count);
        try testing.expectEqual(.waiting_for_idle, transition.model.pending_switch.?.phase);
        try testing.expect(transition.model.hasScheduledObservation());
    }
    const transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = epoch,
        .at_ms = 250,
        .is_animating = false,
    } });
    try testing.expectEqual(.preparing, transition.model.pending_switch.?.phase);
    try testing.expectEqual(std.meta.Tag(Effect).switch_native_space, std.meta.activeTag(transition.effects[0]));
}

fn expectTestEffect(model: *Model, event: Event, expected: ?std.meta.Tag(Effect)) !void {
    const transition = reduceCopy(model.*, event);
    model.* = transition.model;
    if (expected) |tag| {
        try std.testing.expect(transition.effect_count > 0);
        try std.testing.expectEqual(tag, std.meta.activeTag(transition.effects[0]));
        return;
    }
    try std.testing.expectEqual(@as(u8, 0), transition.effect_count);
}

test "gesture delivery and animation settlement gate queued switches" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    try expectTestEffect(&model, switchRequest(&model, 1, 2, 100), .workspace_transition_started);
    const epoch = model.pending_switch.?.epoch;
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = epoch,
        .at_ms = 110,
        .is_animating = false,
    } }, .switch_native_space);
    try expectTestEffect(&model, .{ .native_gesture_prepared = .{
        .epoch = epoch,
        .at_ms = 110,
        .plan = .{ .direction = .right, .steps = 2, .velocity = 4000, .is_paced = true },
    } }, .post_native_gesture);
    try expectTestEffect(&model, switchRequest(&model, 1, 3, 115), null);

    var at_ms: u64 = 120;
    for (0..2) |step| {
        for ([_]model_mod.native_gesture.Phase{ .began, .changed, .ended }) |phase| {
            try expectTestEffect(&model, .{ .native_topology_observed = .{
                .topology = &testTopology(102, null),
                .epoch = epoch,
                .at_ms = at_ms,
                .is_animating = false,
            } }, null);
            try testing.expectEqual(epoch, model.pending_switch.?.epoch);
            try expectTestEffect(&model, .{ .native_gesture_posted = .{
                .epoch = epoch,
                .phase = phase,
                .succeeded = true,
                .at_ms = at_ms,
            } }, if (step == 1 and phase == .ended) .observe_native_topology else if (phase == .ended) .post_native_gesture else .schedule_native_gesture);
            if (model.pending_switch.?.phase == .observing) break;
            if (phase == .ended) continue;
            try expectTestEffect(&model, .{ .native_gesture_timer_fired = .{ .epoch = epoch, .at_ms = at_ms + 9 } }, null);
            at_ms += 10;
            try expectTestEffect(&model, .{ .native_gesture_timer_fired = .{ .epoch = epoch, .at_ms = at_ms } }, .post_native_gesture);
        }
    }
    try testing.expectEqual(.observing, model.pending_switch.?.phase);
    for ([_]?bool{ true, null }) |is_animating| {
        try expectTestEffect(&model, .{ .native_topology_observed = .{
            .topology = &testTopology(102, null),
            .epoch = epoch,
            .at_ms = 300,
            .is_animating = is_animating,
        } }, null);
        try testing.expectEqual(epoch, model.pending_switch.?.epoch);
    }
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &testTopology(102, null),
        .epoch = epoch,
        .at_ms = 350,
        .is_animating = false,
    } }, .workspace_transition_started);
    try testing.expect(model.pending_switch.?.epoch != epoch);
    try testing.expectEqual(@as(WorkspaceId, 3), model.pending_switch.?.request.target.workspace_id);
    try testing.expectEqual(.waiting_for_idle, model.pending_switch.?.phase);
}

test "unpaced multi-space delivery reaches the target before completing" {
    var model = initializedModel(testTopology(101, null));
    try expectTestEffect(&model, switchRequest(&model, 1, 3, 100), .workspace_transition_started);
    const epoch = model.pending_switch.?.epoch;
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = epoch,
        .at_ms = 110,
        .is_animating = false,
    } }, .switch_native_space);
    try expectTestEffect(&model, .{ .native_gesture_prepared = .{
        .epoch = epoch,
        .at_ms = 110,
        .plan = .{ .direction = .right, .steps = 2, .velocity = 4000, .is_paced = false },
    } }, .post_native_gesture);
    for (0..2) |step| {
        for ([_]model_mod.native_gesture.Phase{ .began, .changed, .ended }) |phase| {
            try expectTestEffect(&model, .{ .native_gesture_posted = .{
                .epoch = epoch,
                .phase = phase,
                .succeeded = true,
                .at_ms = 120,
            } }, if (step == 1 and phase == .ended) .observe_native_topology else .post_native_gesture);
        }
    }
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &testTopology(102, null),
        .epoch = epoch,
        .at_ms = 130,
        .is_animating = false,
    } }, null);
    try std.testing.expectEqual(.observing, model.pending_switch.?.phase);
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = epoch,
        .at_ms = 140,
        .is_animating = false,
    } }, .native_switch_completed);
    try std.testing.expect(model.pending_switch == null);
}

test "late gesture failure cancels delivery and stale callbacks cannot affect its successor" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, switchRequest(&model, 1, 2, 100)).model;
    const epoch = model.pending_switch.?.epoch;
    model = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = epoch,
        .at_ms = 110,
        .is_animating = false,
    } }).model;
    model = reduceCopy(model, .{ .native_gesture_prepared = .{
        .epoch = epoch,
        .at_ms = 110,
        .plan = .{ .direction = .right, .steps = 1, .velocity = 2000, .is_paced = false },
    } }).model;
    model = reduceCopy(model, .{ .native_gesture_posted = .{
        .epoch = epoch,
        .phase = .began,
        .succeeded = true,
        .at_ms = 110,
    } }).model;
    model = reduceCopy(model, switchRequest(&model, 1, 3, 115)).model;
    var transition = reduceCopy(model, .{ .native_gesture_posted = .{
        .epoch = epoch,
        .phase = .changed,
        .succeeded = false,
        .at_ms = 120,
    } });
    try testing.expectEqual(std.meta.Tag(Effect).cancel_native_gesture, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(SwitchFailureReason.effect_failed, transition.effects[2].native_switch_failed.reason);
    model = transition.model;
    const next_epoch = model.pending_switch.?.epoch;
    for ([_]Event{
        .{ .native_gesture_timer_fired = .{ .epoch = epoch, .at_ms = 200 } },
        .{ .native_gesture_posted = .{ .epoch = epoch, .phase = .ended, .succeeded = true, .at_ms = 200 } },
        .{ .native_topology_observed = .{ .topology = &testTopology(102, null), .epoch = epoch, .at_ms = 200, .is_animating = false } },
    }) |event| {
        transition = reduceCopy(model, event);
        try testing.expectEqual(@as(u8, 0), transition.effect_count);
        try testing.expectEqual(next_epoch, transition.model.pending_switch.?.epoch);
        try testing.expectEqual(@as(?WorkspaceId, 1), transition.model.observedWorkspace(1));
    }
}

test "unknown or stuck animation fails without pretending settlement" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, switchRequest(&model, 1, 2, 100)).model;
    model = deliverTestSwitch(model, 110);
    const pending = model.pending_switch.?;
    const timer = reduceCopy(model, .{ .workspace_transition_timer_fired = .{
        .epoch = pending.epoch,
        .at_ms = pending.deadline_at_ms,
    } });
    try testing.expect(timer.model.isWorkspaceTransitionActive());
    for ([_]?bool{ true, null }) |is_animating| {
        const transition = reduceCopy(model, .{ .native_topology_observed = .{
            .topology = &testTopology(102, null),
            .epoch = pending.epoch,
            .at_ms = pending.deadline_at_ms,
            .is_animating = is_animating,
        } });
        try testing.expect(!transition.model.isNativeSwitchPending());
        try testing.expectEqual(std.meta.Tag(Effect).native_switch_failed, std.meta.activeTag(transition.effects[1]));
        try testing.expectEqual(if (is_animating == null) SwitchFailureReason.observation_unavailable else .animation_timeout, transition.effects[1].native_switch_failed.reason);
    }
}

test "queued observed target still waits for idle after a failed switch" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    try expectTestEffect(&model, switchRequest(&model, 1, 2, 100), .workspace_transition_started);
    const epoch = model.pending_switch.?.epoch;
    try expectTestEffect(&model, switchRequest(&model, 1, 1, 110), null);
    try expectTestEffect(&model, .{ .native_switch_effect_failed = .{ .epoch = epoch, .at_ms = 120 } }, .workspace_transition_settled);
    const next_epoch = model.pending_switch.?.epoch;
    try testing.expect(next_epoch != epoch);
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = next_epoch,
        .at_ms = 130,
        .is_animating = true,
    } }, null);
    try testing.expect(model.isNativeSwitchPending());
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = next_epoch,
        .at_ms = 140,
        .is_animating = false,
    } }, .native_switch_completed);
    try testing.expect(!model.isNativeSwitchPending());
}

test "workspace hotkeys wait for cross-display moves and follow logical identity" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    try expectTestEffect(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100), .workspace_transition_started);
    const pending = model.pending_native_workspace_move.?;
    try expectTestEffect(&model, .{ .native_workspace_move_started = .{ .epoch = pending.epoch, .succeeded = true, .at_ms = 110 } }, null);
    try expectTestEffect(&model, .{ .request_workspace_switch = .{ .target = model.spaceForWorkspace(1, 2).?, .at_ms = 120 } }, null);
    try expectTestEffect(&model, .{ .request_workspace_switch = .{ .target = model.spaceForWorkspace(1, 1).?, .at_ms = 130 } }, null);
    try testing.expectEqual(pending.epoch, model.workspace_transition.?.epoch);
    try testing.expect(model.pending_switch == null);
    try expectTestEffect(&model, .{ .workspace_transition_timer_fired = .{ .epoch = pending.epoch, .at_ms = pending.deadline_at_ms - 1 } }, null);
    try testing.expect(model.workspace_transition != null);
    const landed = observedTopology(&.{
        &.{ .{ 102, 2 }, .{ 103, 3 } },
        &.{ .{ 101, 1 }, .{ 201, 4 }, .{ 202, 5 }, .{ 203, 6 } },
    });
    try expectTestEffect(&model, .{ .native_workspace_move_observed = .{ .epoch = pending.epoch, .topology = &landed, .at_ms = 200 } }, .native_workspace_move_completed);
    try testing.expect(model.pending_native_workspace_move == null);
    try testing.expectEqual(@as(DisplayId, 2), model.workspace_transition.?.target.display_id);
    try testing.expectEqual(@as(WorkspaceId, 1), model.workspace_transition.?.target.workspace_id);
    try testing.expect(model.queued_switch == null);
}

test "ordinary observations preserve surviving workspace shortcut identities" {
    const testing = std.testing;
    const model = initializedModel(testTopology(101, null));
    var observation: NativeTopologyObservation = .{};
    var new_display: NativeDisplayObservation = .{ .display_id = 2, .observed_space_id = 201, .space_count = 1 };
    new_display.space_ids[0] = 201;
    observation.addDisplay(new_display);
    var old_display: NativeDisplayObservation = .{ .display_id = 1, .observed_space_id = 102, .space_count = 2 };
    old_display.space_ids[0] = 101;
    old_display.space_ids[1] = 102;
    observation.addDisplay(old_display);
    const mapped = mapNativeTopology(observation, &model.native_topology, &model.workspace_topology, &model.spaces, 3, 2, .preserve_space_ids).?;
    try testing.expectEqual(@as(?NativeSpaceId, 101), mapped.findDisplay(1).?.spaceForWorkspace(1));
    try testing.expectEqual(@as(?NativeSpaceId, 102), mapped.findDisplay(1).?.spaceForWorkspace(2));
    try testing.expectEqual(@as(?NativeSpaceId, 201), mapped.findDisplay(2).?.spaceForWorkspace(3));
}

test "reconnected display with a fresh Space takes the highest workspace without renumbering the rest" {
    const testing = std.testing;
    var previous: NativeTopology = .{};
    var laptop = DisplayTopology.init(1, 102);
    for (0..5) |index| laptop.addSpace(.{ .id = 101 + index, .workspace_id = @intCast(index + 1) });
    previous.addDisplay(laptop);
    var model = initializedModel(previous);
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 42,
        .process_id = 10,
        .space_key = .{ .id = 105 },
    } }).model;

    // Workspace 5 kept its windows on the laptop while unplugged, so its Space
    // survived; macOS gives the returning display a new, empty Space.
    var observation: NativeTopologyObservation = .{};
    var observed_laptop: NativeDisplayObservation = .{ .display_id = 1, .observed_space_id = 102, .space_count = 5 };
    for (0..5) |index| observed_laptop.space_ids[index] = 101 + index;
    observation.addDisplay(observed_laptop);
    var external: NativeDisplayObservation = .{ .display_id = 2, .observed_space_id = 201, .space_count = 1 };
    external.space_ids[0] = 201;
    observation.addDisplay(external);

    const mapped = mapNativeTopology(observation, &model.native_topology, &model.workspace_topology, &model.spaces, 5, 1, .preserve_space_ids).?;
    for (1..5) |workspace_id| {
        try testing.expectEqual(@as(?NativeSpaceId, 100 + workspace_id), mapped.findDisplay(1).?.spaceForWorkspace(@intCast(workspace_id)));
    }
    try testing.expectEqual(@as(?NativeSpaceId, 201), mapped.findDisplay(2).?.spaceForWorkspace(5));
    try testing.expectEqual(@as(?WorkspaceId, null), mapped.findDisplay(1).?.workspaceForSpace(105));

    // The window follows its workspace, so display reconciliation moves it
    // to the new Space and leaves 105 empty for removal.
    model = reduceCopy(model, .{ .initialize_native_topology = .{ .topology = &mapped } }).model;
    try testing.expectEqual(@as(NativeSpaceId, 201), model.window(42).?.space_key.id);
    try testing.expectEqual(@as(?WorkspaceId, 2), model.activeWorkspace(1));
}

test "replaced native Spaces retain window and layout ownership" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 42,
        .process_id = 10,
        .space_key = .{ .id = 103 },
    } }).model;
    var topology: NativeTopology = .{};
    var first = DisplayTopology.init(1, 101);
    first.addSpace(.{ .id = 101, .workspace_id = 1 });
    first.addSpace(.{ .id = 102, .workspace_id = 2 });
    topology.addDisplay(first);
    var second = DisplayTopology.init(2, 201);
    second.addSpace(.{ .id = 201, .workspace_id = 3 });
    topology.addDisplay(second);
    model = reduceCopy(model, .{ .initialize_native_topology = .{ .topology = &topology } }).model;
    try testing.expect(model.window(42).?.space_key.eql(.{ .id = 201 }));
    try testing.expect(model.layout.contains(.{ .id = 201 }, 42));
    try testing.expect(!model.layout.contains(.{ .id = 103 }, 42));
    model = reduceCopy(model, .{ .initialize_native_topology = .{ .topology = &testTopology(101, null) } }).model;
    try testing.expect(model.window(42).?.space_key.eql(.{ .id = 103 }));
    try testing.expect(model.layout.contains(.{ .id = 103 }, 42));
}

test "failed display observation schedules another settle attempt" {
    const testing = std.testing;
    const transition = reduceCopy(initializedModel(testTopology(101, null)), .{ .display_reconcile_unavailable = .{
        .at_ms = 500,
        .cause = .topology_repair,
    } });
    try testing.expect(transition.model.display_resettle_due_at_ms.? > 500);
    try testing.expectEqual(DisplayReconcileCause.topology_repair, transition.model.display_resettle_cause);
    try testing.expectEqual(@as(?WorkspaceId, 1), transition.model.activeWorkspace(1));
}

test "display reconnect preserves the latest requested workspace with a new epoch" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    try expectTestEffect(&model, switchRequest(&model, 1, 2, 100), .workspace_transition_started);
    const stale_epoch = model.pending_switch.?.epoch;
    try expectTestEffect(&model, switchRequest(&model, 2, 5, 110), null);
    const topology = testTopology(101, 201);
    try expectTestEffect(&model, .{ .initialize_native_topology = .{
        .topology = &topology,
        .at_ms = 500,
    } }, .workspace_transition_settled);
    try testing.expectEqual(@as(WorkspaceId, 5), model.pending_switch.?.request.target.workspace_id);
    try testing.expect(model.pending_switch.?.epoch != stale_epoch);
    try testing.expectEqual(@as(TimestampMs, 500 + native_switch_timeout_ms), model.pending_switch.?.deadline_at_ms);
    try expectTestEffect(&model, .{ .native_gesture_timer_fired = .{ .epoch = stale_epoch, .at_ms = 600 } }, null);
}

test "disconnect cancels a workspace move before its transition becomes invalid" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    try expectTestEffect(&model, workspaceMoveRequest(&model, .{ .slot = 1 }, 100), .workspace_transition_started);
    const epoch = model.pending_native_workspace_move.?.epoch;
    try expectTestEffect(&model, switchRequest(&model, 1, 2, 110), null);
    var topology: NativeTopology = .{};
    var display = DisplayTopology.init(1, 101);
    for ([_]NativeSpaceId{ 101, 102, 103, 201, 202, 203 }, 0..) |space_id, index| {
        display.addSpace(.{ .id = space_id, .workspace_id = @intCast(index + 1) });
    }
    topology.addDisplay(display);
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &topology,
        .epoch = epoch,
        .at_ms = 120,
        .is_animating = false,
    } }, .workspace_transition_settled);
    try testing.expect(model.pending_native_workspace_move == null);
    try testing.expectEqual(@as(WorkspaceId, 2), model.pending_switch.?.request.target.workspace_id);
    try expectTestEffect(&model, .{ .native_workspace_move_started = .{ .epoch = epoch, .succeeded = true, .at_ms = 130 } }, null);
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
        .should_move_native = false,
    } });
    try testing.expect(transition.model.window(100).?.space_key.eql(target_key));
    try testing.expect(!transition.model.layout.contains(source_key, 100));
    try testing.expect(transition.model.layout.contains(target_key, 100));
    try testing.expectEqual(@as(?WindowId, null), transition.model.focusedWorkspaceWindow(1));
    try testing.expectEqual(@as(?WindowId, 100), transition.model.focusedWorkspaceWindow(2));
    try testing.expect(transition.model.retile_request.all_displays);
    try testing.expectEqual(std.meta.Tag(Effect).window_moved, std.meta.activeTag(transition.effects[0]));
}

test "direct native Space switch observes quickly, hands off focus, and retries on timeout" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));

    try expectTestEffect(&model, switchRequest(&model, 1, 3, 100), .workspace_transition_started);
    const epoch = model.pending_switch.?.epoch;
    var transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = epoch,
        .at_ms = 105,
        .is_animating = false,
    } });
    try testing.expectEqual(std.meta.Tag(Effect).switch_native_space, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(@as(?NativeSpaceId, 101), transition.effects[0].switch_native_space.direct_source_space_id);
    model = transition.model;

    transition = reduceCopy(model, .{ .native_direct_switch_dispatched = .{
        .epoch = epoch,
        .at_ms = 106,
    } });
    model = transition.model;
    try testing.expectEqual(@as(u8, 0), transition.effect_count);
    try testing.expect(model.pending_switch.?.is_direct);
    try testing.expectEqual(
        @as(TimestampMs, 106 + model_mod.native_direct_switch_fast_observe_ms),
        model.observation_timer.?.due_at_ms,
    );
    try testing.expectEqual(
        @as(TimestampMs, 106 + model_mod.native_direct_switch_timeout_ms),
        model.pending_switch.?.deadline_at_ms,
    );

    // Unlanded observation after the fast window falls back to the standard 50ms cadence.
    transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = epoch,
        .at_ms = 220,
        .is_animating = false,
    } });
    try testing.expectEqual(
        @as(TimestampMs, 220 + model_mod.native_observation_delay_ms),
        transition.model.observation_timer.?.due_at_ms,
    );

    // Timeout retries once with has_retried set; the retry omits direct_source_space_id
    // so the shell falls back to Dock swipes without inspecting reducer internals.
    const timed_out = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = epoch,
        .at_ms = model.pending_switch.?.deadline_at_ms,
        .is_animating = false,
    } });
    try testing.expect(timed_out.model.pending_switch != null);
    try testing.expect(timed_out.model.pending_switch.?.has_retried);
    try testing.expect(!timed_out.model.pending_switch.?.is_direct);
    const retry_epoch = timed_out.model.pending_switch.?.epoch;
    const retry_prepare = reduceCopy(timed_out.model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = retry_epoch,
        .at_ms = model.pending_switch.?.deadline_at_ms + 5,
        .is_animating = false,
    } });
    try testing.expectEqual(std.meta.Tag(Effect).switch_native_space, std.meta.activeTag(retry_prepare.effects[0]));
    try testing.expectEqual(@as(?NativeSpaceId, null), retry_prepare.effects[0].switch_native_space.direct_source_space_id);

    // Switching away from a native fullscreen Space (not mapped to any workspace)
    // also omits direct_source_space_id so Dock handles the fullscreen exit.
    var fullscreen_model = initializedModel(testTopology(101, null));
    try expectTestEffect(&fullscreen_model, switchRequest(&fullscreen_model, 1, 3, 100), .workspace_transition_started);
    const fs_epoch = fullscreen_model.pending_switch.?.epoch;
    const fs_prepare = reduceCopy(fullscreen_model, .{ .native_topology_observed = .{
        .topology = &testTopology(999, null),
        .epoch = fs_epoch,
        .at_ms = 105,
        .is_animating = false,
    } });
    try testing.expectEqual(std.meta.Tag(Effect).switch_native_space, std.meta.activeTag(fs_prepare.effects[0]));
    try testing.expectEqual(@as(?NativeSpaceId, null), fs_prepare.effects[0].switch_native_space.direct_source_space_id);

    // Landing on the target completes and emits workspace_switch_ready to hand off focus.
    transition = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = epoch,
        .at_ms = 116,
        .is_animating = false,
    } });
    try testing.expect(transition.model.pending_switch == null);
    try testing.expectEqual(@as(u8, 2), transition.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).native_switch_completed, std.meta.activeTag(transition.effects[0]));
    try testing.expectEqual(std.meta.Tag(Effect).workspace_switch_ready, std.meta.activeTag(transition.effects[1]));
    try testing.expectEqual(@as(WorkspaceId, 3), transition.effects[1].workspace_switch_ready.target.workspace_id);
}

test "direct native Space switch preserves follow-focus target over workspace focus" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, null));
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 700,
        .process_id = 77,
        .space_key = .{ .id = 103 },
    } }).model;
    model.active_process_id = 77;

    try expectTestEffect(&model, .{ .follow_focus_observed = .{
        .process_id = 77,
        .window_id = 700,
        .leader_window_id = 700,
        .source = .ax,
        .target = model.spaceForWorkspace(1, 3).?,
        .is_target_visible = false,
        .at_ms = 100,
    } }, .workspace_transition_started);
    const epoch = model.pending_switch.?.epoch;
    try expectTestEffect(&model, .{ .native_topology_observed = .{
        .topology = &testTopology(101, null),
        .epoch = epoch,
        .at_ms = 105,
        .is_animating = false,
    } }, .switch_native_space);
    model = reduceCopy(model, .{ .native_direct_switch_dispatched = .{
        .epoch = epoch,
        .at_ms = 106,
    } }).model;

    const landed = reduceCopy(model, .{ .native_topology_observed = .{
        .topology = &testTopology(103, null),
        .epoch = epoch,
        .at_ms = 116,
        .is_animating = false,
    } });
    try testing.expectEqual(@as(u8, 2), landed.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).native_switch_completed, std.meta.activeTag(landed.effects[0]));
    try testing.expectEqual(std.meta.Tag(Effect).focus_followed_window, std.meta.activeTag(landed.effects[1]));
    try testing.expectEqual(@as(WindowId, 700), landed.effects[1].focus_followed_window.window_id);

    // A followed window may close or move away before the Space lands.
    // Both cases still need the normal workspace focus handoff.
    for ([_]bool{ false, true }) |moved_away| {
        var missing = reduceCopy(model, .{ .remove_window = 700 }).model;
        if (moved_away) missing = reduceCopy(missing, .{ .adopt_window = .{
            .window_id = 700,
            .process_id = 77,
            .space_key = .{ .id = 101 },
        } }).model;
        const fallback = reduceCopy(missing, .{ .native_topology_observed = .{
            .topology = &testTopology(103, null),
            .epoch = epoch,
            .at_ms = 116,
            .is_animating = false,
        } });
        try testing.expectEqual(@as(u8, 2), fallback.effect_count);
        try testing.expectEqual(std.meta.Tag(Effect).workspace_switch_ready, std.meta.activeTag(fallback.effects[1]));
        try testing.expectEqual(@as(WorkspaceId, 3), fallback.effects[1].workspace_switch_ready.target.workspace_id);
    }
}

test "cross-display move to a visible workspace skips native Space move" {
    const testing = std.testing;
    var model = initializedModel(testTopology(101, 201));
    model = reduceCopy(model, .{ .adopt_window = .{
        .window_id = 500,
        .process_id = 55,
        .space_key = .{ .id = 101 },
    } }).model;

    // Display 2's Space 201 is already shown: frame placement moves the window
    // onto Display 2 naturally, so no move_native_window effect should fire.
    const to_visible_other = reduceCopy(model, .{ .request_window_move = .{
        .window_id = 500,
        .target = model.space(.{ .id = 201 }).?,
        .should_move_native = true,
    } });
    try testing.expectEqual(@as(u8, 1), to_visible_other.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).window_moved, std.meta.activeTag(to_visible_other.effects[0]));
    try testing.expect(to_visible_other.model.pendingNativeWindowMove(500) == null);
    try testing.expect(to_visible_other.model.geometry.get(500).?.is_size_unknown);

    // Moving to a hidden Space on the other display (202) still uses native Space move.
    const to_hidden_other = reduceCopy(model, .{ .request_window_move = .{
        .window_id = 500,
        .target = model.space(.{ .id = 202 }).?,
        .should_move_native = true,
    } });
    try testing.expectEqual(@as(u8, 2), to_hidden_other.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).move_native_window, std.meta.activeTag(to_hidden_other.effects[0]));
    try testing.expectEqual(std.meta.Tag(Effect).window_moved, std.meta.activeTag(to_hidden_other.effects[1]));

    // Same-display move to a hidden Space (102) still uses native Space move.
    const to_hidden_same = reduceCopy(model, .{ .request_window_move = .{
        .window_id = 500,
        .target = model.space(.{ .id = 102 }).?,
        .should_move_native = true,
    } });
    try testing.expectEqual(@as(u8, 2), to_hidden_same.effect_count);
    try testing.expectEqual(std.meta.Tag(Effect).move_native_window, std.meta.activeTag(to_hidden_same.effects[0]));
}
