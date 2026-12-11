## reference youtube channel
https://youtube.com/@vimjoyer?feature=shared

## clone configuration repository
```bash
sudo nix-shell -p git --run "git clone https://github.com/ian-pge/nixos.git /tmp/nixos"
```

## disko formatting command
replace `'"/dev/nvme0n1"'` with your drive
```bash
sudo nix --experimental-features "nix-command flakes" run github:nix-community/disko -- --mode disko /tmp/nixos/system/disko.nix --arg device '"/dev/nvme0n1"'
```

## generate initial config
```bash
sudo nixos-generate-config --no-filesystems --root /mnt
```

## replace hardware conf with the generated one
```bash
sudo mv -f /mnt/etc/nixos/hardware-configuration.nix /tmp/nixos/system
sudo rm -r /mnt/etc/nixos
```

## move config
```bash
sudo mv /tmp/nixos /mnt/etc/
```

## installing nixos
```bash
sudo nixos-install --root /mnt --flake /mnt/etc/nixos
```

## updating nixos config
```bash
sudo nixos-rebuild switch --flake /etc/nixos
```

## Development environments

From this repository, enter `nix develop .#rust`, `nix develop .#cpp`,
`nix develop .#go`, `nix develop .#android`, or `nix develop .#threejs`. The Go shell provides Go,
gopls, Delve and golangci-lint; each Go project keeps its own `go.mod` and
`go.sum`. The Three.js shell provides Node.js/npm; browser
dependencies are local to each project's lockfile, never installed globally.
The [glass shape viewer](tools/liquid-glass/viewer/README.md) uses this shell
and has its own `.envrc`. No NixOS rebuild is needed for these environments.

The Android shell provides JDK 17, SDK platform 36, build tools 35.0.0, ADB
and Gradle without Android Studio, an emulator or an NDK. SDK license acceptance
is scoped to that environment. [Battery Relay](tools/battery-relay/README.md)
is the initial Android/Bluetooth development project.

## Beeper messaging in Quickshell

Review the design in a standalone window with
`nix run .#quickshellBeeperPreview`. This uses fictional conversations and needs
neither Beeper nor an API token; it does not change or restart the desktop.

The Quickshell messenger uses a Go backend and Beeper Desktop's public local
API. Beeper Desktop must be running with the API enabled. Account connections
remain configured there; conversations and notifications use Quickshell.
Disable Beeper Desktop's own desktop notifications and sounds to avoid duplicate
alerts. The API token belongs in the system keyring, never in Nix configuration.

The backend lives in `tools/quickshell/beeper/`, whose `.envrc` selects the Go
shell. Build it without activating the desktop using
`nix build .#quickshellBeeper`. Home Manager installs the command and adds Qt
Multimedia's QML imports and plugins to Quickshell for media playback and voice
recording. Drafts and prepared attachments under
`~/.local/state/quickshell-beeper` survive reboots through impermanence; the
existing keyring and cache persistence retain credentials and downloaded media.

## Voice dictation

`home_manager/voxtype.nix` uses Home Manager's `services.voxtype` module and
Nixpkgs' Vulkan package. The pinned `large-v3-turbo` model remains in the Nix
store. Settings explicitly preserve the previous generated configuration,
including French transcription, media pause, silent feedback and the
`wtype`/clipboard output order. Hyprland's dictation shortcuts use that same
package. The local SQLite build dependency can be removed once Nixpkgs adds it
to Voxtype's recipe.

## Local language models

`system/llama-cpp.nix` runs `llama-server` (llama.cpp built with CUDA, from the
signed `cache.nixos-cuda.org` binary cache) with Qwen4-35B-A3B. Its
OpenAI-compatible API listens on `127.0.0.1:8012` (model alias `qwen4`).
SC117's abliterated `UD-Q8_K_XL` GGUF (Unsloth's, with 78 middle-layer tensors
abliterated; two shards, about 62 GB) is a pinned Nix package,
`packages/qwen4-gguf.nix`: it lives in the Nix store, so it survives reboots
without a persisted state directory. `--fit` keeps attention on the GPU and
moves as many expert weights to RAM as the 12 GB of VRAM require; the context
is 32k tokens. Text only: llama.cpp does not read Qwen 4's images yet.

After rebuilding the system:

```bash
systemctl status llama-cpp.service
journalctl -u llama-cpp.service -f
curl -s 127.0.0.1:8012/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":"Bonjour"}]}'
```

The server also serves a chat page at <http://127.0.0.1:8012>. In the desktop,
the bottom notch's Qwen 4 conversation (Ctrl+Tab) drives it through pi, and it
corrects spelling locally with Ctrl+Alt+Tab, without reasoning;
Alt+Tab uses Gemini, and Cmd+I opens the Gemini chat in the bottom notch (see
[the desktop README](desktop/README.md)).

## Workspace navigation

Alt + Super (Cmd) + H/L cycles backwards/forwards through workspaces 1–8,
including empty ones, and wraps at both ends. Focus follows the destination's
monitor: 1–4 on DP-2 and 5–8 on eDP-1 when both are connected. Windows and
workspace assignments are not moved. Special workspaces are excluded; navigation
uses the underlying normal workspace. From an out-of-range workspace, H returns
to 8 and L to 1.

To test the generated bindings without switching the live desktop (requires Lua):

```bash
set -o pipefail
nix eval --raw '.#nixosConfigurations.nixos.config.home-manager.users.ian.xdg.configFile."hypr/hyprland.lua".text' |
  lua home_manager/hyprland/tests/workspace-navigation_test.lua /dev/stdin
```

## Chrome

`system/chrome.nix` installs Google Chrome, AdBlock and the Catppuccin theme through
Chrome's managed policies. These extensions cannot be removed from Chrome's UI
while declared here; Chrome may display "Managed by your organization".
Check `chrome://policy` to see the applied `ExtensionInstallForcelist`.

Avoid extensions that inject an iframe into every page, such as Surfingkeys (blocked
by policy; keyboard navigation comes from `tools/vim-navigation`):
the Chrome DevTools MCP used by the Gemini chat waits for that frame to load,
loses track of it, and its `new_page` / `navigate_page` calls time out.
