//! Virtual workspace placement and focus transitions.

const std = @import("std");
const model_mod = @import("../model.zig");
const pointer_reducer = @import("pointer.zig");
const window_reducer = @import("window.zig");

const workspace_transition_settle_ms = model_mod.workspace_transition_settle_ms;
const DisplayId = model_mod.DisplayId;
const WorkspaceId = model_mod.WorkspaceId;
const SpaceKey = model_mod.SpaceKey;
const SpaceRef = model_mod.SpaceRef;
const SpaceCatalog = model_mod.SpaceCatalog;
const Epoch = model_mod.Epoch;
const TimestampMs = model_mod.TimestampMs;
const WindowId = model_mod.WindowId;
const FollowFocusObservation = model_mod.FollowFocusObservation;
const WindowFocusObservation = model_mod.WindowFocusObservation;
const WorkspaceTransitionKind = model_mod.WorkspaceTransitionKind;
const WorkspaceTransitionCompletionReason = model_mod.WorkspaceTransitionCompletionReason;
const WorkspaceTransition = model_mod.WorkspaceTransition;
const WorkspaceTransitionSettlementReason = model_mod.WorkspaceTransitionSettlementReason;
const NewWindowAdoption = model_mod.NewWindowAdoption;
const OffscreenCleanup = model_mod.OffscreenCleanup;
const WorkspaceMoveCommand = model_mod.WorkspaceMoveCommand;
const PendingFocus = model_mod.PendingFocus;
const WindowCandidate = model_mod.WindowCandidate;
const WindowCandidates = model_mod.WindowCandidates;
const Model = model_mod.Model;
const Event = model_mod.Event;
const Transition = model_mod.Transition;

/// Only reducing the configured count can invalidate a logical key. Keep
/// groups together and transfer just the leader's layout slot.
pub fn migrateRemovedWorkspaces(model: *Model, fallback: SpaceRef) void {
    for (model.windows.items()) |window| {
        if (window.tab_leader_window_id != window.window_id or model.space(window.space_key) != null) continue;
        var transition: Transition = .{ .model = model };
        window_reducer.reduceWindowSpaceAssigned(&transition, .{ .window_id = window.window_id, .space_key = fallback.key });
        std.debug.assert(transition.effect_count == 0);
        if (model.focusedWorkspaceWindow(fallback.workspace_id) == null) {
            model.workspace_focus[fallback.workspace_id - 1].record(window.window_id);
        }
    }
    pruneWindowCandidates(&model.pending_role_windows, &model.spaces);
    pruneWindowCandidates(&model.deferred_window_candidates, &model.spaces);
    refreshWorkspaceFocus(model);
}

pub fn reduceWorkspaceSwitchRequest(transition: *Transition, request: @FieldType(Event, "request_workspace_switch")) void {
    const target = transition.model.space(request.target.key) orelse return;
    activate(transition, .switch_workspace, .{ .target = target, .land_pointer = request.land_pointer }, request.at_ms);
}

pub fn reduceWorkspaceMoveRequest(transition: *Transition, request: @FieldType(Event, "request_workspace_move")) void {
    const model = transition.model;
    const source = model.focusedDisplay() orelse return;
    const destination = resolveTargetDisplay(request.command, source) orelse return;
    if (destination == source) return;
    const moving = model.activeWorkspace(source) orelse return;
    const displaced = model.activeWorkspace(destination) orelse return;
    const replacement = model.adjacentWorkspace(source, .next) orelse model.adjacentWorkspace(source, .previous);

    // A display cannot lose its final workspace. In that case exchange the
    // visible pair; otherwise the displaced workspace stays on its display.
    const previous = model.spaces;
    for (model.spaces.spaces[0..model.spaces.space_count]) |*placement| {
        if (placement.workspace_id == moving) placement.display_id = destination;
        if (replacement == null and placement.workspace_id == displaced) placement.display_id = source;
    }
    _ = model.workspace_topology.setActiveWorkspace(source, if (replacement) |other| other.workspace_id else displaced);
    model.invalidateMovedWindows(&previous);
    activate(transition, .move_workspace_to_display, .{ .target = model.logicalWorkspace(moving).? }, request.at_ms);
}

fn activate(transition: *Transition, kind: WorkspaceTransitionKind, effect: model_mod.WorkspaceSwitchEffect, at_ms: TimestampMs) void {
    const model = transition.model;
    const target = effect.target;
    if (!model.workspace_topology.setActiveWorkspace(target.display_id, target.workspace_id)) return;
    model.workspace_topology.focused_display_id = target.display_id;
    if (effect.follow_window_id) |wid| {
        window_reducer.reduceWorkspaceFocusRecorded(transition, .{ .workspace_id = target.workspace_id, .window_id = wid });
    }
    startWorkspaceTransition(transition, kind, target, at_ms);
    if (firstWorkspaceWindow(model, target.key) == null) {
        completeWorkspaceTransition(model, model.workspace_transition.?.epoch, .empty_workspace, at_ms);
    }
    pointer_reducer.clearDragPreview(transition);
    transition.addEffect(.{ .workspace_switch_ready = effect });
}

pub fn reduceWorkspaceTransitionStart(
    transition: *Transition,
    event: @FieldType(Event, "start_workspace_transition"),
) void {
    const target = transition.model.space(event.target.key) orelse return;
    startWorkspaceTransition(transition, event.kind, target, event.at_ms);
}

pub fn reduceWorkspaceTransitionCompletion(
    transition: *Transition,
    event: @FieldType(Event, "complete_workspace_transition"),
) void {
    const current = transition.model.workspace_transition orelse return;
    if (current.epoch != event.epoch) return;
    if (current.completion_reason != null) return;

    var completed = current;
    completed.completion_reason = event.reason;
    completed.deadline_at_ms = event.at_ms +| workspace_transition_settle_ms;
    transition.model.workspace_transition = completed;
}

pub fn reduceWorkspaceTransitionTimer(
    transition: *Transition,
    event: @FieldType(Event, "workspace_transition_timer_fired"),
) void {
    const current = transition.model.workspace_transition orelse return;
    if (current.epoch != event.epoch) return;
    if (event.at_ms < current.deadline_at_ms) return;

    finalizeWorkspaceTransition(
        transition,
        current,
        if (current.completion_reason == null) .deadline_expired else .completed,
    );
}

pub fn reduceNewWindowAdopted(transition: *Transition, adoption: NewWindowAdoption) void {
    const source = transition.model.space(adoption.source.key) orelse {
        transition.addEffect(.{ .window_catalog_rejected = .{
            .window_id = adoption.window_id,
            .reason = .space_missing,
        } });
        return;
    };
    const rule_space = if (adoption.rule_workspace_id) |workspace_id| transition.model.logicalWorkspace(workspace_id) else null;
    const target = rule_space orelse source;

    window_reducer.reduceWindowAdopted(transition, .{
        .window_id = adoption.window_id,
        .process_id = adoption.process_id,
        .space_key = target.key,
        .frame = adoption.frame,
        .mode = adoption.mode,
    });
    if (transition.effect_count != 0 or target.key.eql(source.key)) return;
    if (transition.model.active_process_id == adoption.process_id) {
        activate(transition, .switch_workspace, .{ .target = target, .follow_window_id = adoption.window_id }, adoption.at_ms);
    }
}

pub fn reduceCleanupRequestsFlushed(transition: *Transition) void {
    const model = transition.model;
    var request = model.cleanup_request;
    model.cleanup_request = .{};
    if (model.isWorkspaceTransitionActive()) return;

    if (request.should_clean_offscreen) {
        for (model.windows.items()) |window| {
            if (!model.isOffscreenCleanupCandidate(window.window_id)) continue;
            const process_ids = request.offscreen_process_ids[0..request.offscreen_process_count];
            if (std.mem.findScalar(i32, process_ids, window.process_id) != null) continue;
            if (request.offscreen_process_count == request.offscreen_process_ids.len) break;
            request.offscreen_process_ids[request.offscreen_process_count] = window.process_id;
            request.offscreen_process_count += 1;
        }
    }
    if (request.process_count == 0 and request.offscreen_process_count == 0) return;
    transition.addEffect(.{ .cleanup_requested = request });
}

/// The answer can arrive after a workspace transition began.
pub fn reduceOffscreenWindowListObserved(transition: *Transition, process_id: i32) void {
    const model = transition.model;
    if (model.isWorkspaceTransitionActive()) return;

    var cleanup: OffscreenCleanup = .{ .process_id = process_id };
    for (model.windows.items()) |window| {
        if (window.process_id != process_id) continue;
        if (!model.isOffscreenCleanupCandidate(window.window_id)) continue;
        if (cleanup.window_count == cleanup.window_ids.len) break;
        cleanup.window_ids[cleanup.window_count] = window.window_id;
        cleanup.window_count += 1;
    }
    if (cleanup.window_count == 0) return;
    transition.addEffect(.{ .clean_offscreen_windows = cleanup });
}

/// The app closed the window to the background without telling anyone, or
/// hid itself. Like a minimized window it gives up its slot until it is back.
pub fn reduceWindowOffscreenObserved(transition: *Transition, window_id: WindowId) void {
    if (!transition.model.isOffscreenCleanupCandidate(window_id)) return;
    window_reducer.reduceWindowRemoved(transition, window_id);
}

fn resolveTargetDisplay(command: WorkspaceMoveCommand, source_display_id: DisplayId) ?DisplayId {
    const display_ids = command.display_order.ids();
    if (display_ids.len < 2) return null;
    const source_index = std.mem.indexOfScalar(DisplayId, display_ids, source_display_id) orelse return null;
    const target_index = switch (command.target) {
        .slot => |slot| slot,
        .next => (source_index + 1) % display_ids.len,
        .previous => (source_index + display_ids.len - 1) % display_ids.len,
    };
    if (target_index >= display_ids.len) return null;
    return display_ids[target_index];
}

pub fn reduceWindowFocusObserved(
    transition: *Transition,
    event: WindowFocusObservation,
) void {
    if (event.process_id <= 0 or event.window_id == 0) return;
    var observation = event;
    observation.target = transition.model.space(event.target.key) orelse return;

    const workspace_transition = transition.model.workspace_transition;
    if (observation.pending_transition_epoch) |epoch| {
        const current = workspace_transition orelse return;
        if (current.epoch != epoch) return;
    }

    const is_accepted = observation.is_target_visible and
        (observation.source == .keyboard or
            workspace_transition == null or
            observation.target.key.eql(workspace_transition.?.target.key));
    if (is_accepted) {
        if (transition.model.workspace_topology.findDisplay(observation.target.display_id) != null) {
            transition.model.workspace_topology.focused_display_id = observation.target.display_id;
        }
        if (workspace_transition) |current| {
            transition.addEffect(.{ .window_focus_accepted = .{
                .observation = observation,
                .transition = current,
            } });
            if (current.completion_reason == null) {
                completeWorkspaceTransition(
                    transition.model,
                    current.epoch,
                    .focus_accepted,
                    observation.at_ms,
                );
            }
            if (observation.source == .keyboard or observation.pending_transition_epoch != null) {
                transition.model.pending_focus.clear();
            }
        }
        return;
    }

    const current = workspace_transition orelse return;
    if (observation.source != .keyboard) {
        const pending: PendingFocus = .{
            .process_id = observation.process_id,
            .window_id = observation.window_id,
            .source = observation.source,
            .space_key = observation.target.key,
            .transition_epoch = current.epoch,
            .sequence = transition.model.pending_focus.takeSequence(),
        };
        transition.model.pending_focus.insertOrReplace(pending);
    }

    transition.addEffect(.{ .window_focus_deferred = .{
        .observation = observation,
        .transition = current,
        .pending_count = transition.model.pending_focus.count,
    } });
}

pub fn reducePendingFocusRequest(transition: *Transition) void {
    const workspace_transition = transition.model.workspace_transition orelse {
        transition.model.pending_focus.clear();
        return;
    };
    const pending = transition.model.pending_focus.takeLatest() orelse return;
    if (pending.transition_epoch != workspace_transition.epoch) return;

    transition.addEffect(.{ .apply_pending_focus = pending });
}

pub fn reduceDisplayResettleTimer(transition: *Transition, at_ms: TimestampMs) void {
    const due_at_ms = transition.model.display_resettle_due_at_ms orelse return;
    if (at_ms < due_at_ms) return;
    transition.model.display_resettle_due_at_ms = null;
    transition.addEffect(.display_resettle_due);
}

pub fn reduceRetileDisplayRequested(model: *Model, display_id: DisplayId) void {
    if (display_id == 0 or model.retile_request.all_displays) return;
    for (model.retile_request.display_ids[0..model.retile_request.display_count]) |existing| {
        if (existing == display_id) return;
    }
    if (model.retile_request.display_count == model.retile_request.display_ids.len) {
        model.retile_request.all_displays = true;
        model.retile_request.display_count = 0;
        return;
    }
    model.retile_request.display_ids[model.retile_request.display_count] = display_id;
    model.retile_request.display_count += 1;
}

pub fn windowCandidateIsValid(model: *const Model, candidate: WindowCandidate) bool {
    return candidate.process_id > 0 and
        candidate.window_id != 0 and
        model.space(candidate.space_key) != null;
}

pub fn pruneWindowCandidates(candidates: *WindowCandidates, spaces: *const SpaceCatalog) void {
    var index: usize = 0;
    while (index < candidates.count) {
        if (spaces.find(candidates.entries[index].space_key) != null) {
            index += 1;
            continue;
        }
        _ = candidates.remove(candidates.entries[index].window_id);
    }
}

pub fn reduceFollowFocusObserved(
    transition: *Transition,
    event: FollowFocusObservation,
) void {
    if (event.process_id <= 0 or event.window_id == 0 or event.leader_window_id == 0) return;
    var observation = event;
    observation.target = transition.model.space(event.target.key) orelse return;

    // Only the active app's focus says where the user is. A background app's
    // focused window changes on its own, and its AX answer can arrive after
    // the user has moved on; following it would pull the display to its Space.
    const is_from_active_app = if (transition.model.active_process_id) |active| active == observation.process_id else false;
    if (observation.source == .ax and !is_from_active_app) {
        transition.addEffect(.{ .follow_focus_ignored_inactive_app = observation });
        return;
    }

    const workspace_transition = transition.model.workspace_transition;
    if (observation.is_target_visible) {
        if (workspace_transition == null) transition.model.deferred_follow_focus = null;
        return;
    }

    const current = workspace_transition orelse {
        transition.model.deferred_follow_focus = null;
        activate(transition, .switch_workspace, .{ .target = observation.target, .follow_window_id = observation.window_id }, observation.at_ms);
        return;
    };

    transition.model.deferred_follow_focus = .{
        .process_id = observation.process_id,
        .window_id = observation.window_id,
        .source = observation.source,
        .transition_epoch = current.epoch,
    };
    transition.addEffect(.{ .follow_focus_deferred = .{
        .observation = observation,
        .transition = current,
    } });
}

pub fn startWorkspaceTransition(
    transition: *Transition,
    kind: WorkspaceTransitionKind,
    target: SpaceRef,
    at_ms: TimestampMs,
) void {
    target.assertValid();

    const transition_epoch = takeEpoch(transition.model);
    const workspace_transition: WorkspaceTransition = .{
        .kind = kind,
        .target = target,
        .epoch = transition_epoch,
        .started_at_ms = at_ms,
        .deadline_at_ms = at_ms +| workspace_transition_settle_ms,
    };
    transition.model.workspace_transition = workspace_transition;
    transition.model.pending_focus.clear();
    transition.model.deferred_follow_focus = null;
    transition.addEffect(.{ .workspace_transition_started = workspace_transition });
}

pub fn completeWorkspaceTransition(
    model: *Model,
    epoch: Epoch,
    reason: WorkspaceTransitionCompletionReason,
    at_ms: TimestampMs,
) void {
    const current = model.workspace_transition orelse return;
    if (current.epoch != epoch) return;

    var completed = current;
    completed.completion_reason = reason;
    completed.deadline_at_ms = at_ms +| workspace_transition_settle_ms;
    model.workspace_transition = completed;
}

pub fn finalizeWorkspaceTransition(
    transition: *Transition,
    current: WorkspaceTransition,
    reason: WorkspaceTransitionSettlementReason,
) void {
    transition.model.workspace_transition = null;
    transition.model.pending_focus.clear();
    const deferred_follow_focus = transition.model.deferred_follow_focus;
    transition.model.deferred_follow_focus = null;
    transition.addEffect(.{ .workspace_transition_settled = .{
        .transition = current,
        .reason = reason,
        .deferred_follow_focus = deferred_follow_focus,
    } });
}

pub fn refreshWorkspaceTransition(transition: *Transition) void {
    var current = transition.model.workspace_transition orelse return;
    current.target = transition.model.space(current.target.key) orelse {
        finalizeWorkspaceTransition(transition, current, .target_unavailable);
        return;
    };
    transition.model.workspace_transition = current;
}

pub fn takeEpoch(model: *Model) Epoch {
    const epoch = model.next_epoch;
    model.next_epoch +%= 1;
    if (model.next_epoch == 0) model.next_epoch = 1;
    return epoch;
}

pub fn refreshWorkspaceFocus(model: *Model) void {
    for (&model.workspace_focus, 0..) |*focus, index| {
        const had_focus = focus.focused_window_id != null;
        const history = focus.history;
        const history_count = focus.history_count;
        focus.* = .{};

        const workspace_id: WorkspaceId = @intCast(index + 1);
        const space = model.logicalWorkspace(workspace_id) orelse continue;
        for (history[0..history_count]) |window_id| {
            const window = model.window(window_id) orelse continue;
            const leader = model.window(window.tab_leader_window_id).?;
            if (!leader.space_key.eql(space.key)) continue;
            focus.record(leader.window_id);
        }
        if (focus.focused_window_id == null and had_focus) {
            if (firstWorkspaceWindow(model, space.key)) |window_id| focus.record(window_id);
        }
    }
}

pub fn firstWorkspaceWindow(model: *const Model, space_key: SpaceKey) ?WindowId {
    for (model.windows.items()) |window| {
        if (!window.space_key.eql(space_key)) continue;
        if (window.tab_leader_window_id != window.window_id) continue;
        return window.window_id;
    }
    return null;
}
