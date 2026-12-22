# bobrwm

A tiling window manager for macOS, written in Zig.

The state-engine design and its invariants are defined in
[ARCHITECTURE.md](ARCHITECTURE.md).

## Installation

```
brew trust bobrwm/tap
brew install --cask bobrwm/tap/bobrwm
```

Homebrew 6 refuses to load casks from third-party taps until you trust them, so
the first command is required rather than advisory.

This installs `Bobrwm.app` and symlinks the `bobrwm` client onto your `PATH`.
The build is signed, notarized and stapled, so Gatekeeper lets it run without
a detour through System Settings.

The cask tracks `main`: every push publishes a fresh build and updates the
cask, so `brew upgrade` picks it up. There are no tagged releases to wait for.

BobrWM is still in early development. To build it yourself, see
[Development](#development); `zig build` produces `zig-out/Bobrwm.app`.

### Upgrading from the formula

bobrwm used to install as a formula that built from source. It ships as an app
bundle now, so replace it.

If you ran `bobrwm service install`, remove that launchd agent first. It points
at the old binary and `bobrwm service uninstall` is gone, so it has to go by
hand — otherwise launchd keeps trying to start a binary Homebrew is about to
delete:

```
launchctl bootout gui/$(id -u)/com.bobrwm.bobrwm
rm ~/Library/LaunchAgents/com.bobrwm.bobrwm.plist
```

Then swap the package:

```
brew uninstall --formula bobrwm
brew trust bobrwm/tap
brew install --cask bobrwm/tap/bobrwm
```

macOS ties Accessibility grants to a code signature, and the bundle is a
different subject than the old bare binary, so you will have to grant access
once more in System Settings > Privacy & Security > Accessibility.

## Usage

`bobrwm` is a client. It never starts the window manager itself — that is
`Bobrwm.app`, which runs as a menu-bar agent. Every command below is forwarded
to the running app over a unix socket.

```
bobrwm                    # show help
bobrwm query windows      # IPC: list managed windows
bobrwm query windows --json  # IPC: list managed windows as JSON
bobrwm query workspaces   # IPC: list workspaces
bobrwm query workspaces --json # IPC: list workspaces as JSON
bobrwm query displays     # IPC: list connected displays
bobrwm query displays --json # IPC: list connected displays as JSON
bobrwm query apps         # IPC: list observed apps
bobrwm query apps --json  # IPC: list observed apps as JSON
bobrwm focus-workspace next # IPC: switch to next workspace without wrapping
bobrwm focus-workspace prev # IPC: switch to previous workspace without wrapping
bobrwm move-to-display 2  # IPC: move focused window to display slot 2
bobrwm bsp insert-point min_depth     # IPC: focused | first | last | min_depth
bobrwm bsp ratio rel 0.05             # IPC: adjust focused parent split ratio
bobrwm bsp ratio abs 0.6              # IPC: set focused parent split ratio
bobrwm bsp mirror horizontal          # IPC: horizontal | vertical
bobrwm bsp equalize                   # IPC: set all split ratios to config ratio
bobrwm bsp balance                    # IPC: proportional balance by subtree size
bobrwm bsp rotate 90                  # IPC: 90 | 180 | 270
```

### Starting and stopping

Launch `Bobrwm.app` from Finder or Spotlight, or with `open -a Bobrwm`. Quit
from the menu-bar item. To run it at login, set `.start_at_login = true` in
your config; there is no launchd agent to install by hand.

### Logging

The window manager sends logs to macOS unified logging and stderr. Both
destinations honor the configured log level, including debug in optimized
builds. Stream all BobrWM records with:

```bash
log stream --level debug --predicate 'subsystem == "com.bobrwm.bobrwm"'
```

`BOBRWM_LOG` controls destinations with `stderr`, `macos`, `no-stderr`, and
`no-macos`; `true` enables both and `false` disables both.

Log level is compile-time configurable and applies to both binaries. Default
follows build mode (`debug` in Debug, `info` otherwise).

```bash
zig build -Dlog_level=debug
LOG_LEVEL=debug zig build
LOG_LEVEL=trace zig build   # alias of debug (extra trace-style diagnostics)
```

## Configuration

bobrwm is configured in Lua, in `init.lua`, loaded from (in order):

1. `-c` / `--config` CLI argument
2. `$XDG_CONFIG_HOME/bobrwm/init.lua`
3. `~/.config/bobrwm/init.lua`

If there is no `init.lua`, built-in defaults are used. Other Lua files beside
it can be loaded with `require`, so `require("keys")` runs `keys.lua`.

```lua
bobrwm.settings.set("workspace_names", { "term", "web", "code", "chat" })
bobrwm.settings.set{ gaps = { inner = 4, outer = { left = 4, right = 4, top = 4, bottom = 4 } } }

bobrwm.keymap.set("alt+h", "focus_left")
bobrwm.keymap.set("alt+1", "focus_workspace", { workspace = 1 })
bobrwm.keymap.del("alt+shift+r")

bobrwm.app_rules.add{ app = "com.apple.Safari", workspace = 2 }
bobrwm.app_rules.add{ app = "com.apple.systempreferences", float = true }
```

Settings changed in the settings window are saved to `settings.json` beside
`init.lua`, and override what `init.lua` sets. Lua runs sandboxed: there is no
`io`, `os`, or `package`, and a runaway loop is stopped.

To start from every option with its documentation and the default keybinds:

```bash
bobrwm show-config --default --docs > ~/.config/bobrwm/init.lua
```

`bobrwm show-config` prints the config bobrwm would load, `bobrwm check-config`
reports mistakes with the file and line they are on, and
`bobrwm list-actions --docs` lists every keybind action.

A bad `bobrwm.*` call is skipped and the rest of the file still loads. A Lua
error, such as a syntax error, or a value outside the documented bounds fails
the whole load: bobrwm keeps the last valid configuration and shows a temporary
error in its menu-bar item, with details in the error log.

Press `Alt+Shift+R` (the default `reload_config` binding) or run
`bobrwm reload-config` to apply changes without restarting, or set
`auto_reload_config = true` to reload whenever `init.lua`, `settings.json`,
or a module loaded with `require` changes. Deleting `settings.json` removes its
overrides; fixing or creating a required module retries a failed reload.
`bobrwm reload-config` is silent on success and exits non-zero with an error
message when the new config cannot be loaded.

### Upgrading from `config.zon`

bobrwm used to read `config.zon` and no longer does. When it finds
`config.zon` and no `init.lua`, it starts with the defaults and warns you to
run `bobrwm migrate-config`, which writes an equivalent `init.lua` and leaves
`config.zon` in place. `bobrwm migrate-config --print` shows the conversion
without writing it.

### Workspaces

BobrWM workspaces are virtual. One ordinary macOS desktop per display is
enough. BobrWM doesn't create, delete or switch Mission Control Spaces, and
its workspaces don't appear as separate desktops in Mission Control. A display
showing a native full-screen app can't switch virtual workspaces until you
return to an ordinary desktop.

By default there are 10 unnamed workspaces, numbered globally from 1. A
nonempty `workspace_names` list sets both the names and the count. Restart
BobrWM after changing the count. Allow at least one workspace per display.

Each managed display has its own active workspace. At startup, the primary
display gets workspace 1, other displays get one each, and the remaining
workspaces stay on the primary display. Select a number to focus that
workspace on its display. `Ctrl+Left` and `Ctrl+Right` step through only the
focused display's workspaces, without wrapping. `move_workspace_to_display`
moves the active workspace and its windows without changing its number. If
it's the source display's only workspace, the two displays swap workspaces.

### Window parking and recovery

When you switch, BobrWM moves inactive windows to the screen edge instead of
minimizing them. A thin strip may remain visible. These are still ordinary
windows, so macOS features such as Mission Control may show them together.

Quit from the menu bar to let BobrWM restore parked windows. If BobrWM stops
unexpectedly, relaunch it to retry recovery. BobrWM saves window positions
before parking and restores only windows that still match the recorded app
process and parked position. This recovers window positions, not a saved
workspace session.

### Tiling layouts

By default, BobrWM uses **BSP** and splits the focused tile. `bsp_insert_point`
chooses which tile to split and `bsp_split` controls the axis. **Dwindle**
keeps splitting the newest tile, alternating left/right and top/bottom.
Both use `bsp_split_ratio` for new splits (default `0.5`) and leave floating
windows outside the layout. To select Dwindle in `init.lua`:

```lua
bobrwm.settings.set("layout", "dwindle")
```

### Trackpad swipes

Trackpad switching is off by default. To enable it in `init.lua`:

```lua
bobrwm.settings.set{ swipe = { enabled = true, reverse = false } }
```

On an ordinary desktop, each horizontal swipe steps at most one workspace on
the focused display. At either end, swiping past the boundary does nothing
instead of switching macOS Spaces. Set `reverse = true` to flip direction.

BobrWM uses its existing Accessibility grant. macOS recognizes the gesture
and sends BobrWM the same horizontal swipe event for either finger count.
Choose three fingers, four fingers, or both where available in
**System Settings → Trackpad → More Gestures → Swipe between full-screen
applications**. Vertical Mission Control and App Exposé gestures pass through,
as do swipes when the focused display shows a native full-screen app.

## Development

`zig build` assembles `zig-out/Bobrwm.app`. The build system writes the bundle
tree itself, so no Xcode project is involved. Swift owns the AppKit application
and statically links the Zig window-manager core. `zig build run` execs the
executable inside the bundle rather than `open`ing the app, which keeps logs on
the terminal while still giving the process its bundle identity.

```
Bobrwm.app/Contents/MacOS/
  Bobrwm         # native Swift app with the embedded Zig core
  bobrwm-cli     # the client; links libSystem only
```

The two binaries share nothing at runtime but the socket, so the client starts
in roughly a third of the time the combined binary took. `bobrwm-cli` is what
the Homebrew cask symlinks into `PATH` as `bobrwm`. The window manager accepts
only `-c` / `--config`.

macOS ties Accessibility grants to a binary's code signature. Ad-hoc and
unsigned builds get a signature derived from the code hash, so every rebuild
looks like a new application and loses the grant you just approved. Create a
stable self-signed identity once:

```bash
script/dev-identity.sh
```

The script prompts for keychain authorization while marking the certificate as
trusted for code signing. The first build that signs with it also raises a
keychain prompt — choose *Always Allow* so later builds run unattended.

Then point builds at it:

```bash
zig build -Dcodesign-identity="bobrwm Development"
```

The grant survives from then on. Builds without `-Dcodesign-identity` are left
unsigned and need re-approval in System Settings after every rebuild.
