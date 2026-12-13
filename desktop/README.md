# Desktop shell

This directory contains the Quickshell application. Start here for setup,
commands and source locations; the [design guide](docs/DESIGN_GUIDE.md) records
cross-component constraints, design reasons and known regressions. Exact colors,
sizes, timings and key bindings belong in their source files, not duplicate
reference tables.

## Source layout and responsibilities

| Location | Responsibility |
|---|---|
| [shell.qml](shell.qml) | One set of domain controllers and a bar per screen |
| [shell/](shell/) | Presentation, focus, IPC and messenger surfaces |
| [bar/](bar/) | Bar layout and central capsule transitions |
| [features/](features/) | Domain state and views, grouped by feature |
| [ui/](ui/) | Theme and reusable visual/input components |
| [tests/](tests/), [previews/](previews/) | Isolated regression fixtures and visual previews |
| [tools/](../tools/README.md) | Go/Rust/script helpers and their own protocol documentation |
| [packages/quickshell/](../packages/quickshell/) | Runtime dependencies, source filtering and pinned helper paths |
| [home_manager/quickshell.nix](../home_manager/quickshell.nix) | Installation and user-service configuration |

The installed config is `top-bar`, the IPC target is `topbar`, and the service
is `quickshell.service`. Runtime paths such as `quickshell/top-bar` and
`quickshell-beeper` are independent of the source layout.

### Battery sources

Set `programs.quickshell.phoneBatteryServiceUuid` to the public UUID from the
[Battery Relay app](../tools/battery-relay/README.md). That guide also covers
Fitbit setup and Google OAuth.

For Pixel Buds, follow the [pairing and recovery guide](../tools/battery-relay/pairing/README.md).
Keep the private Account Key outside the repository at
`programs.quickshell.earbudsAccountKeyFile`. The dial shows case charge.
The check mark requires both the configured `earbudsBluetoothAddress` in BlueZ
and a ready audio output in PipeWire.

Rebuild NixOS to pick up the receiver and BlueZ settings together. Inspect
the shared receiver with `qs ipc -c top-bar call topbar batteryStatus` without
starting a second subscriber.

## Build, preview and test

Run these commands from the repository root.

```sh
# Build without activating the session.
nix build --no-link .#quickshellRuntime .#quickshellDesktop .#quickshellBeeperPreview

# Fictional conversations; no Beeper connection or credentials.
nix run .#quickshellBeeperPreview

# Local regressions with pinned Qt, D-Bus and backend dependencies.
nix develop .#desktop -c node desktop/tests/run.mjs

# Messenger and shared model tests.
DESKTOP_TEST_FILTER='Beeper|Messenger|KeyedListModel' nix develop .#desktop -c node desktop/tests/run.mjs

# Real Wayland object graph in a private nested compositor.
nix develop .#desktop -c node desktop/tests/messenger-wayland_test.mjs qs --desktop

# Bar shortcuts and chat over a real fullscreen client, on a private display.
nix develop .#desktop -c node desktop/tests/messenger-wayland_test.mjs qs --fullscreen
```

Use the wrapped runtime, which supplies Qt Multimedia, SVG and
image-format plugins. The `desktop` shell sets `QMLTESTRUNNER` and
`BEEPER_TEST_BACKEND`; the runner reports optional skips. It is a local runner,
not a flake check or CI job. If dependencies are already available:

```sh
quickshell_runtime=$(nix build --no-link --print-out-paths .#quickshellRuntime)
node desktop/tests/run.mjs "$quickshell_runtime/bin/quickshell"
```

The Wayland harness needs an existing Wayland session, Hyprland and D-Bus.
For desktop and messenger-host tests on a crowded tiled workspace, `QS_TEST_FLOAT=1` floats
and sizes only the harness's temporary compositor window; it does not change
rules or move existing application windows. This keeps full-screen dimming
and bar geometry checks independent of the test window's allocated tile size.
Without `--desktop` it only compiles the graph; with it, the real composition
runs with `servicesEnabled: false`. Do not launch a second `shell.qml` merely
to test compilation: that starts real helpers and services. Controller fixtures
inject providers and fake transports; update/auth tests must never invoke a
real installer, cleaner or Polkit challenge.

These commands cover notifications, media and performance.

```sh
nix develop .#desktop -c bash desktop/tests/notifications_test.sh
nix develop .#desktop -c node desktop/tests/messenger-wayland_test.mjs qs --video
nix develop .#desktop -c node desktop/tests/messenger-wayland_test.mjs qs --sidebar
nix develop .#desktop -c node desktop/tests/messenger-wayland_test.mjs qs --performance
git diff --check
```

The notification launcher uses a private bus and silent fake audio; do not run
its QML fixture on the session bus. Sidebar/performance timings are diagnostics,
not portable pass/fail thresholds. `BEEPER_SIDEBAR_SOURCE` and
`BEEPER_PERFORMANCE_SOURCE` can point to older packaged components for comparison.
Other render modes are documented at the top of the Wayland harness.
With `--desktop`, set `QS_TEST_GRIM=/path/to/grim` and
`QS_TOOLTIP_DIAGNOSTIC=/tmp/tooltip.png` to capture the percentage tooltip using
native pointer motion in the private compositor.
Backend build/test commands live in each [tool's README](../tools/README.md).

## Activation and diagnostics

Workspace digits adapt to the connected displays: Cmd+1…0 selects all ten
workspaces on the laptop alone. With an external screen, Cmd+1…5 targets that
display and Cmd+6…0 targets the laptop. Unplugging the external display brings
all ten workspaces onto the laptop, preserving each window's workspace; plugging
it back in restores the split. A lone external display retains five slots and
merges windows from 6…10 into the corresponding 1…5 slots. Cmd+Alt+H/L cycles
within the current screen's range; Shift moves a window to the selected workspace. See the
[workspace policy](../home_manager/hyprland/workspace-policy.lua).

Cmd+Space maximizes a window while keeping the bar and widgets visible.
Cmd+Shift+Space enters true fullscreen and hides the resting bar.
This also applies to videos in visible named/special workspaces; a hidden
special workspace does not hide the normal desktop's bar.
During fullscreen playback, shortcuts reveal the bar's widgets and chat above
the video until they close. The bar stays hidden otherwise, including on mouse
hover or incoming notifications. Its surface uses a stable Overlay layer: changing a hidden Top surface's
layer can stall while the compositor withholds frame callbacks.

Validate the generated Lua with
`lua home_manager/hyprland/tests/workspace-navigation_test.lua GENERATED_HYPRLAND_LUA`.
`node home_manager/hyprland/tests/workspace-hotplug_test.mjs` exercises real
window migration on private virtual outputs; it never disconnects a real screen.
`node desktop/tests/workspaces_test.mjs` verifies the bar through isolated IPC.

Building does not activate NixOS or restart Quickshell. To apply the current
Home Manager configuration deliberately (including its other pending changes):

```sh
activation=$(nix build --print-out-paths --no-link \
  '.#nixosConfigurations.nixos.config.home-manager.users.ian.home.activationPackage' \
  | tail -1)
"$activation/activate"
systemctl --user restart quickshell.service
hyprctl reload
```

Check the running service, logs, monitor geometry and active border with these commands.

```sh
systemctl --user is-active quickshell.service
qs log -c top-bar --no-color
hyprctl -j monitors | jq 'map({name,reserved})'
hyprctl getoption general:col.active_border -j
```

The reserved area must stay stable through animations and the normal active
window border must return after closing an overlay. IPC methods live in
[shell/ShellIntegration.qml](shell/ShellIntegration.qml), for example
`qs --config top-bar ipc call topbar toggleWifi`. Some methods perform real
actions: use the fixtures for update/cleanup tests.

## Shared icons

Use [Icon](ui/Icon.qml) with a Lucide `name`, or set `iconName` on
`BarCell`, `BarDial`, `Pill` and `BeeperButton`. Keep accessible labels on
the owning control. For loading indicators use `loader-circle` with
`spinning: true` and stop it while hidden.

The local SVG catalogue includes its upstream license. Only
[regeneration](ui/icons/update-lucide.mjs) needs Node, `tar` and a download.

## Storage

Cmd+R or a click on the storage capsule opens the disk report. The shell prepares
it in the background at startup, even while the panel is closed, reusing a
recent report if available. Rebooting clears the runtime cache and starts a new scan.
The fixed system service and shortcut require a NixOS rebuild; the preview
cannot install them. The panel offers no deletion action. Its chart is an
estimate, especially on Btrfs; physical free space is reported separately.
See the [storage constraints](docs/DESIGN_GUIDE.md#stockage) and
[collector documentation](../tools/quickshell/system-stats/README.md#on-demand-storage-breakdown).

## Messages

Keep Beeper Desktop running with its local API enabled. Enter the integration
token in Quickshell's connection screen. The helper uses GNOME Keyring.
Disable Beeper Desktop's notification sounds and banners to avoid duplicate
alerts. Muting a conversation also mutes it in Quickshell.
See the [service setup](../home_manager/beeper/README.md).

Press `?` in the messenger for shortcuts. **Ctrl+N** starts a conversation
by network and contact. **Ctrl+Space** expands the composer. **Ctrl+F**
in the composer opens Yazi. Files are sent in selection order, with the caption
on the first one. A partial failure keeps the remaining files for recovery.
Drafts, staged attachments and recovery data live in
`~/.local/state/quickshell-beeper`.

The [backend guide](../tools/quickshell/beeper/README.md) covers the API,
credentials and recovery. The [design guide](docs/DESIGN_GUIDE.md#messagerie)
explains focus, unread state, pagination and media lifetimes.
Set `BEEPER_PREVIEW_MEDIA=1` to add fictional audio to the standalone preview.

### Spelling correction

In a composer or a supported Chrome field, **Alt+Tab** sends the selection
(or the entire field) to Gemini. **Ctrl+Alt+Tab** uses local Qwen.
The request contains only that text. **Enter** applies the preview and
**Escape** cancels, including during generation. Changes to the text, cursor
or selection cancel replacement. **Ctrl+Alt+Shift+Tab** undoes a correction
while the corrected text is unchanged.

After a NixOS rebuild, open `chrome://extensions`, enable Developer mode and
load `~/.local/share/quickshell-spelling-extension` as an unpacked extension.
Home Manager installs the native messaging host. Password fields, internal
Chrome pages, closed shadow roots and some custom editors are excluded.
Undo stays in page memory.

## Gemini in the bottom notch

**Cmd+I** or a right click on the clock opens the assistant. Left click opens
the calendar. **Ctrl+Tab** switches between Gemini through Antigravity and
[local Qwen](../README.md#local-language-models) through pi. **Ctrl+L**
toggles fast and deep modes. Each model keeps its own history, draft and
mode in `~/.local/state/quickshell-assistant`. Closing the panel lets a reply
finish. **Ctrl+S** stops the reply and resets the conversation and ACP session
while preserving the draft.

While Gemini controls Chrome, the notch shows its latest action. Reopen
the chat to inspect the steps. When a permission card appears, **Enter**
approves and **Escape** rejects. See the [Qwen permissions](../packages/quickshell/pi-agent/permissions.json)
and the [assistant guide](../tools/quickshell/assistant/README.md) for tool
configuration and persistence. Gemini's private MCP settings live in
`~/.gemini/config/mcp_config.json`.

Press `?` for navigation and editing shortcuts. **Ctrl+Shift+V** pastes
an image. In the photo viewer, `h` and `l` step through images and `d` saves
a copy. Copying an entire answer preserves Markdown. Copying selected text
preserves the TeX source of formulas, rendered locally by MathJax.

## Plan limits

The dials show remaining Codex, Claude and Gemini quotas. For Claude and
Gemini the outer ring covers five hours and the inner ring covers the week.
Hover for percentages. A `?` badge means the Claude reset balance could
not be read. An unused Antigravity account can report rolling reset times.

The shared controller uses the signed-in CLIs. Inspect attempts and failures
with `qs ipc -c top-bar call topbar usageStatus` without making a new request.
See [usage limits](docs/DESIGN_GUIDE.md#limites-dutilisation) for refresh,
authentication and rate limiting.

## HHKB shortcut sheet

The held overlay uses Hyprland custom events rather than taking keyboard focus.
[KeyboardLayout.js](features/keyboard/KeyboardLayout.js) is the reference
for labels; keep it aligned with
[Hyprland bindings](../home_manager/hyprland/bindings.nix) and the configured XKB
layout. See the [input constraints](docs/DESIGN_GUIDE.md#clavier-et-saisie)
for release ordering and Lafayette's dead keys.

Run the keyboard-specific checks from the repository root, with generated
keymap/Lua paths supplied explicitly:

```sh
node desktop/tests/keyboard-symbols_test.mjs KEYMAP PYTHON LIBXKBCOMMON
lua desktop/tests/keyboard-cheatsheet_test.lua GENERATED_HYPRLAND_LUA
```

The Qt view checks are included in the desktop runner; these additional checks
validate the actual XKB behavior and generated bindings without injecting
keystrokes into the desktop.

Spelling corrections open the bottom AI panel without stealing the source field’s focus. Accepted replacements are red, with short French explanations. Chrome and the composers show no spelling toast. The Chrome extension is installed in a real persistent directory so its unpacked path stays stable across Nix builds.
