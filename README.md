# Command Palette

A keyboard-driven, searchable palette for Noctalia settings and commands. Type to
find a setting (for example `wifi`), press Enter to open its category one level
deeper in the same panel, and change values in place: toggles, numbers, text
fields and choices. The command tree covers most `noctalia msg` features and can
be extended with your own commands through a JSON file. It also ships a
single-monitor mode that blacks out every monitor except the focused one.

![Command palette](screenshots/root.png)

## Plugin

| Field | Value |
| --- | --- |
| ID | `emmmmllll/command-palette` |
| Entries | Panel: `panel`; service: `service`; layer: `blackout` |

## Requirements

- `nmcli` (NetworkManager): Wi-Fi networks, VPN and connections.
- `bluetoothctl` (BlueZ): Bluetooth devices.
- `wpctl` (WirePlumber) and `pactl` (PipeWire/PulseAudio): volume, mute and audio devices.
- `powerprofilesctl` (power-profiles-daemon): power profile.
- `brightnessctl`: reading the brightness value.
- `niri`: focusing monitors. Single-monitor mode follows focus through the niri event
  stream; on other compositors it falls back to polling the focused output once per second.

A missing tool only disables the items that need it.

## Usage

Open or close the palette. Bind this to a key in your compositor, for example
`Mod+P` in niri:

```sh
noctalia msg plugin emmmmllll/command-palette:service all toggle
```

```kdl
Mod+P { spawn "noctalia" "msg" "plugin" "emmmmllll/command-palette:service" "all" "toggle"; }
```

The panel can also be toggled directly:

```sh
noctalia msg panel-toggle emmmmllll/command-palette:panel
```

### Keys

| Key | Action |
| --- | --- |
| typing | Search. At the top level the whole tree is searched; inside a category only that category. |
| Up / Down, Tab / Shift+Tab, Ctrl+N / Ctrl+P, Ctrl+J / Ctrl+K | Move the selection |
| Page Up / Page Down | Jump |
| Left | Back one level |
| Right | Open a category or a choice list |
| Enter | Open a category, run an action, flip a toggle, open a choice list, or edit a text or number field |
| In a field: Enter | Save. Nothing is written before Enter |
| In a field: Up / Down | Leave the field without saving |
| In a number field: Left / Right | Step the value; applied immediately (e.g. volume) |
| Alt+Left / Alt+Up | Back |
| Ctrl+R | Reload the current list and re-read values |
| Escape | Close the palette |

With the mouse: click a row to activate it; toggles and sliders work directly; the
header has back and close buttons.

### Screenshots

| Network | Audio | Display |
| --- | --- | --- |
| ![Network](screenshots/network.png) | ![Audio](screenshots/audio.png) | ![Display](screenshots/display.png) |

### Built-in categories

Network (Wi-Fi, networks with password entry, VPN, connections), Bluetooth (power,
devices, scan), Audio (volume, mute, output/input device), Media, Display (single-monitor
mode, night light, brightness, monitors, caffeine), Appearance (dark mode, bar, dock,
desktop widgets, OSD), Wallpaper, Notifications (do not disturb), Power & Session (with
confirmation for destructive actions, power profile), Screenshot, and Noctalia (settings
sections, control center tabs, panels, plugins, log level, generic `config-set`).

### Custom commands

Add your own entries under **Command Palette › Manage custom commands**:

- **Add command**: type a title and press Enter; open the new entry to configure it.
- Opening an entry shows an editor with the fields for its type (title, type, the
  category it appears in, icon, commands, config path, range, options, …).
  Categories can be edited recursively, including their children.
- **Move to** moves an entry to the top level or into another custom category (not into
  itself or its own sub-categories). Entries moved into a category drop their "Show in"
  placement, which only applies to top-level entries.
- **Delete command** removes it (press Enter twice).

Changes are saved to the JSON file named by the `commands_file` setting (default
`~/.config/noctalia/command-palette.json`) immediately; the command tree picks them up
the next time the palette opens. The file is created from
[`commands.example.json`](commands.example.json) the first time it is missing, and it can
also be edited by hand:

```json
{
  "items": [
    { "parent": "session", "title": "Reboot to Windows", "type": "action", "confirm": true,
      "run": "pkexec efibootmgr --bootnext 0001 && systemctl reboot" },
    { "parent": "appearance", "title": "Bar end margin", "type": "number",
      "config": "bar.default.margin_ends", "min": 0, "max": 40, "step": 2, "unit": " px" },
    { "title": "Docker service", "type": "toggle", "get": "systemctl is-active docker",
      "on": "pkexec systemctl start docker", "off": "pkexec systemctl stop docker" }
  ]
}
```

| Field | Meaning |
| --- | --- |
| `type` | `action`, `toggle`, `number`, `text`, `choice` or `category` (with `children`) |
| `parent` | Id path of a built-in category, e.g. `network`, `network/vpn`, `audio`, `display`, `appearance`, `wallpaper`, `notifications`, `session`, `screenshot`, `noctalia`, `noctalia/panels`. Omitted: top level |
| `title`, `subtitle`, `glyph`, `keywords`, `id` | Display and search. `glyph` is a Tabler icon name |
| `run` | Action: a shell string or an argv array |
| `ipc` | Action: arguments for `noctalia msg` |
| `confirm`, `close` | Ask for a second Enter; `close: false` keeps the palette open |
| `config` | Read and write a Noctalia config path (`noctalia msg config-set`) |
| `get` | Shell command whose output is the current value. For toggles, `on`/`true`/`1`/`yes`/`active`/`enabled` means on, or set `"get_exit": true` to use the exit code |
| `set` | Command that applies a value; `{value}` is substituted (shell-quoted inside strings) |
| `on`, `off` | Toggle: commands to switch on and off, instead of `set` |
| `min`, `max`, `step`, `unit` | Number |
| `options`, `options_cmd` | Choice: a list (strings or `{ "value", "label" }`), or a command printing one option per line |
| `password`, `placeholder` | Text |
| `builtin` | Toggle wired to a feature of this plugin instead of commands. Currently `single-monitor` |

### Single-monitor mode

The example commands file adds **Display › Single monitor mode** (search
`toggle-single-monitor`) as a custom toggle with `"builtin": "single-monitor"`, so it can be
moved, renamed or removed like any other custom command. The IPC events below work
regardless. Every monitor
except the focused one is covered by a black overlay, and the overlay follows monitor
focus. The state survives restarts.

## Settings

Edit them in the palette under **Command Palette › Settings**, or in Noctalia's settings
window (Settings › Plugins, gear icon on this plugin). Both write the same values.

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `commands_file` | `file` | `~/.config/noctalia/command-palette.json` | JSON file with custom entries |
| `close_after_action` | `bool` | `true` | Close the palette after running an action. Toggles, numbers and choices always keep it open |
| `max_results` | `int` | `80` | Maximum number of results listed |
| `blackout_opacity` | `double` | `1.0` | Opacity of the single-monitor overlay; values below 1 only dim inactive monitors |

## IPC

```sh
noctalia msg plugin emmmmllll/command-palette:service all toggle
noctalia msg plugin emmmmllll/command-palette:service all open network/vpn
noctalia msg plugin emmmmllll/command-palette:service all single-monitor-toggle
noctalia msg plugin emmmmllll/command-palette:service all single-monitor-on
noctalia msg plugin emmmmllll/command-palette:service all single-monitor-off
```

`open` takes an optional category id path and opens the palette there.

## Notes

- **Processes:** the palette spawns `noctalia msg`, `nmcli`, `bluetoothctl`, `wpctl`,
  `pactl`, `powerprofilesctl`, `brightnessctl` and `niri msg` to read and change state,
  plus whatever your custom commands run. While the palette is open, visible values are
  re-read every 3 seconds. Nothing runs in the background except the service, which reads
  the niri event stream.
- **Files:** reads the custom commands file and the wallpaper directory. Writes the custom
  commands file when it is missing (copied from the example) and whenever you add, edit or
  delete a command in the palette, `state.json` (single-monitor on/off) in the plugin data
  directory, and the plugin settings through `noctalia msg config-set`.
- **Network:** none.
- **Closing:** Escape, an outside click, Super+P (or whatever runs `toggle`) and running an
  action close the palette; it always reopens at the top level.
- **Single-monitor mode is a blackout, not a power-off.** niri has no per-output DPMS, and
  turning an output off would remove it, so focus could no longer move to it. The overlay
  is click-through, so clicking a dark monitor focuses it.
- While a text field is being edited, Left and Right are captured by the palette (Noctalia
  cannot change captured keys at runtime); use Home, End, Ctrl+Left / Ctrl+Right or the mouse
  to move the cursor.
- **Automation:** `noctalia msg plugin emmmmllll/command-palette:panel all key <chord>` presses
  a captured key (e.g. `Down`, `Return`, `Right`) in the open palette.

## AI disclosure

This plugin was written with substantial help from an AI coding assistant (Anthropic's
Claude, used through Claude Code). The AI was used to:

- study the Noctalia plugin API, documentation and source code;
- design the plugin and write all of its Luau code, the manifest, the example
  configuration and this README;
- debug it against a running Noctalia session (log analysis and IPC-driven tests).

The author specified the features, tested the plugin on their own desktop (niri,
Noctalia 5.6), reported bugs, and reviewed and published the result. Please report
problems through the repository's issue tracker.
