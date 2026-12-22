# Architecture

BobrWM is a deterministic state engine surrounded by macOS adapters.

The operating system is asynchronous, partially observable, and occasionally
inconsistent. BobrWM must not spread that nondeterminism through its model.
AX, CG, WindowServer, SkyLight, AppKit, timers, and IPC live at the leaves. The
core consumes explicit facts and produces explicit intent.

This document defines the target architecture and the rules for migrating to
it. New window-management work should move the code toward this model.

## Core equation

```text
reduce(model, event) -> { next_model, effects }
```

Given the same initial model and event sequence, the reducer must produce the
same models and effects.

The reducer does not call macOS, read a clock, wait, allocate hidden authority,
or mutate process globals. Time arrives as an event. OS observations arrive as
events. Requested OS work leaves as effects, and its result returns as another
event.

```text
macOS callbacks ──> observations ──> reducer ──> effects ──> macOS adapters
                                      │   ▲
                                      └───┘ effect results and timer events
```

The main thread owns the model and is the only place where reduction occurs.
Background AX callbacks may enqueue observations, never mutate model state.

## Native application boundary

Swift owns `NSApplication` and process lifecycle. After AppKit finishes
launching, the application delegate starts the statically linked Zig core; it
stops the core from `applicationWillTerminate`. Signals and menu actions ask
the Swift host to terminate normally rather than stopping AppKit from Zig.

This boundary keeps future settings and onboarding UI in the native app while
preserving one state owner: all Zig initialization, event draining, reduction,
effects, IPC, and status-bar callbacks execute on AppKit's main thread. Only
the dedicated AX observer and IPC transport perform background work, and they
may only enqueue facts for the main-thread drain.

## State is truth, intent, or memory

Every field must have one of three meanings:

- **Observed truth** — the latest accepted fact from an authoritative source.
- **Requested intent** — an operation BobrWM wants the OS to perform.
- **Internal memory** — layout, focus history, configuration, and bookkeeping
  owned entirely by BobrWM.

The reducer owns the active virtual workspace. Selecting it does not imply
that AX has focused its window or that WindowServer has applied its frames.

When sources disagree, the disagreement is represented in the model and
resolved by a transition. It is not hidden by updating several containers in
an arbitrary order.

## Virtual workspaces and display placement

`SpaceKey.id` is the global, one-based workspace number, not a native Space
ID. `SpaceCatalog` maps each workspace to one display. Window ownership,
layout and focus history follow the workspace, not the display.

`WorkspaceTopology` tracks one active workspace per managed display and the
focused display. Configuration reserves surviving selections first, then
assigns distinct workspaces to new displays in stable order, primary first.
Remaining workspaces keep their display if possible or fall back to the
primary. Moving the active workspace leaves the next or previous workspace
active on the source. If neither exists, the displays exchange selections
and the corresponding workspace placements.

SkyLight reports whether each display currently shows an ordinary desktop.
That observation gates visibility and switching; it never assigns workspace
numbers. Native full-screen Spaces and unknown desktops are ineligible.
BobrWM neither manages the native Space count nor switches Spaces to reveal
a virtual workspace.

## Events and effects

Events are complete inputs to a state transition. Examples include:

- a hotkey or IPC command;
- a focused-window observation;
- a window creation, update, or destruction observation;
- a complete display and native Space topology snapshot;
- a configuration replacement;
- an effect result;
- a timer firing for a named transition epoch.

Effects describe work without performing it. Examples include:

- query AX, CG, or SkyLight;
- focus, move, resize, or raise a window;
- apply a virtual workspace switch;
- publish menu bar or dimming state;
- schedule a timer.

Every asynchronous effect carries an identity or epoch. Late results from an
obsolete transition are ignored deterministically.

## Commands resolve one action context

Every command that acts on a window uses the same resolved context:

```text
ActionContext:
  focused visible window
  tab-group layout leader
  owning SpaceKey
  display
  layout
```

Resolution is a pure decision over the model and an explicit focus
observation. Individual commands must not choose independently between live AX
focus, workspace focus history, a global active workspace, or a tab cache.

If the context is incomplete, stale, or belongs to a workspace that is not
visible, the reducer returns a deliberate result: request a fresh
observation, defer behind a transition, or reject with a reason. A silent
fallback to another window is not allowed for mutating actions. A no-op is an
explicit output, not accidental control flow.

## Workspace transitions

The workspace reducer sets the active workspace and focused display, starts
a new transition epoch and emits `workspace_switch_ready`. Accepted target
focus marks the transition complete; an empty target completes immediately.
Completion starts a short settling interval so move and resize notifications
from parking and retiling don't become user edits. The timer settles the
current epoch or expires a transition that never completed. A stale timer
cannot settle a newer switch.

The optional event tap intercepts horizontal Dock swipes on ordinary
desktops. macOS recognizes the configured three- or four-finger gesture.
`swipe.zig` ignores initial drift, commits once at 4% cumulative progress,
and checks release distance then velocity for short flicks. The reducer looks up a neighbor on the
focused display and routes it through the usual workspace command. A boundary
gesture has no target. On macOS 27 and later the tap forwards the tracked
end event with progress and velocities zeroed. It never synthesizes a swipe.

## Parking and recovery

`parking.zig` plans position-only moves to a screen edge, checking full
display bounds so a parked window won't spill onto a neighboring screen.
`visibility.zig` keeps these temporary positions separate from layout frames.
It serializes writes through the app's AX queue and checks the resulting
geometry against WindowServer and AX. CG presence alone doesn't mean a
window belongs to a visible workspace.

Before submitting parking moves, the adapter saves the outgoing batch in an
atomic recovery snapshot. Each entry records the window ID, PID, process
start time, original frame and parking target. At shutdown and next startup,
recovery checks the live owner, process lifetime and parked footprint before
restoring a reachable frame. It verifies the result before clearing a restored
entry. The snapshot is not a source of workspace ownership or focus history.

## Invariants

The reducer checks invariants at its boundary in debug builds. At minimum:

1. Every managed window leader belongs to exactly one workspace.
2. Every layout leaf references a live leader owned by that layout's workspace.
3. Suppressed tab members own no workspace-list or layout slot.
4. Window ownership, workspace membership, focus history, and layout membership
   cannot contradict one another after a transition.
5. A display's active workspace is placed on that display.
6. Requested state never changes observed state without a confirming event.
7. A window action targets a window on a visible workspace.
8. A `WorkspaceId` has exactly one placement, and active workspace IDs are
   unique across displays.
9. Stale events and effect results cannot mutate a newer transition epoch.
10. Derived views such as menu rows and IPC queries cannot become authorities.

An invariant violation is a model bug. It should fail near the transition that
created it rather than being repaired later by unrelated code.

## Pure layout

Layout is a pure projection:

```text
layout(workspace, display frame, ordered windows, config) -> frame assignments
```

BSP and Dwindle share a binary split tree per workspace. BSP selects an
insertion leaf by policy and splits it on a configured or shape-dependent
axis. Dwindle follows the nested branch and alternates split axes, restoring
that alternation when removal shortens the chain. Both use `bsp_split_ratio`
for new splits. Floating windows own no leaf.

Applying those assignments is an effect. AX acceptance and later WindowServer
geometry are observations. Apps that clamp or reject frames therefore produce
new facts for the reducer instead of mutating layout ownership implicitly.

## Testing and diagnostics

Pure transitions are tested with tables and event sequences. Important races
become deterministic fixtures:

- a new switch supersedes an old transition's settle timer;
- focus changes during a switch;
- a window is destroyed before an effect completes;
- native tabs replace a window ID;
- moving the only workspace on a display exchanges the visible pair;
- recovery encounters a reused PID or a window moved since parking;
- display topology changes while work is pending.

Production diagnostics should be serializable as an initial model plus event
sequence. Replaying that sequence must reproduce the same state and effects.
Adapters receive separate integration tests for translating macOS behavior
into events and effects.

## Migration rules

The migration is incremental, but each step must remove an old authority:

1. Introduce pure model, event, effect, and reducer modules that mirror current
   behavior without calling platform APIs.
2. Centralize action-context resolution and route every window keybind through
   it.
3. Keep ownership, layout and focus history keyed by virtual workspace.
4. Separate workspace selection from observed desktop and window visibility.
5. Move parking, focus and geometry writes behind effects.
6. Translate callbacks, timers, IPC, and config reloads into events.
7. Delete the corresponding globals, side channels, repair paths, and special
   cases as their authority moves into the reducer.

Do not add a new timing flag, pending global, cached ownership path, or focus
fallback unless it is represented as model state with a transition test. Do
not preserve two writable representations of the same fact during migration.

The goal is not abstraction for its own sake. The goal is one deterministic
place where BobrWM decides what is true and what should happen next.
