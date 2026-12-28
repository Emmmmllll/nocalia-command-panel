# Command Palette

A keyboard-driven, searchable palette for Noctalia settings and commands. Type to
find a setting (for example `wifi`), press Enter to open its category one level
deeper in the same panel, and change values in place: toggles, numbers, text
fields and choices. The command tree covers most `noctalia msg` features, and every
entry - built-in or your own - can be renamed, moved, disabled or replaced from inside the
palette. It also ships a
single-monitor mode that blacks out every monitor except the focused one.

![Command palette](screenshots/root.png)

## Plugin

| Field | Value |
| --- | --- |
| ID | `emmmmllll/command-palette` |
| Entries | Panel: `panel`; service: `service`; layer: `blackout` |

## Requirements

Only Noctalia itself is required. Every external tool below is **optional**: when one is
not installed, the entries that need it are shown greyed out at the end of their list
("Requires … (not installed)") and do nothing; everything else keeps working. Tools are
looked up each time the palette opens, so installing one takes effect on the next open.

| Tool | Used for |
| --- | --- |
| `nmcli` (NetworkManager) | Wi-Fi networks, VPN, connections, "Network connected" |
| `nm-connection-editor` | "Connection editor" |
| `bluetoothctl` (BlueZ) | Bluetooth devices and scanning |
| `wpctl` (WirePlumber) | Volume and mute for output and microphone |
| `pactl` (PipeWire/PulseAudio) | Output and input device |
| `powerprofilesctl` (power-profiles-daemon) | Power profile |
| `brightnessctl` | Reading the brightness value |
| `systemd-inhibit` (systemd) | Reading whether caffeine is on (Noctalia's caffeine holds a logind idle inhibitor) |
| `niri` | "Focus monitor", the keyboard layout choice; single-monitor mode follows focus through the niri event stream and falls back to polling the focused output elsewhere |

Custom commands can declare their own optional tools with `requires`.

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
| In a field: Enter | Save and leave the field |
| In a field: Up / Down, Tab / Shift+Tab | Save, leave the field and move the selection |
| In a number field: Left / Right | Step the value; applied immediately (e.g. volume) |
| Alt+Left / Alt+Up | Back |
| Ctrl+R | Reload the current list and re-read values |
| Escape | Close the palette. A field being edited is **not** saved: typed text is dropped and a stepped number goes back to its value from before editing |

With the mouse: click a row to activate it; toggles and sliders work directly; the
header has back and close buttons. While a number is edited, the `‹` `›` buttons next to
the field step it and the slider stays visible. Clicking anywhere else on the row, or on
another row, saves the field and leaves it.

Changes to the palette's own settings (see [Settings](#settings)) are written when the
palette closes, because Noctalia reloads a plugin whenever its settings change, which would
close the open palette.

### Screenshots

| Network | Audio |
| --- | --- |
| ![Network](screenshots/network.png) | ![Audio](screenshots/audio.png) |

| Display | Manage commands |
| --- | --- |
| ![Display](screenshots/display.png) | ![Manage commands](screenshots/manage.png) |

### Built-in categories

Network (Wi-Fi, connected state, networks with password entry, VPN, connections), Bluetooth (power,
devices, scan), Audio (volume, mute, output/input device), Media, Display (single-monitor
mode, night light, brightness, monitors, caffeine), Appearance (dark mode, bar, dock,
desktop widgets, OSD popups), Wallpaper, Notifications (do not disturb), Power & Session (with
confirmation for destructive actions, power profile), Screenshot, and Noctalia (settings
sections, control center tabs, panels, plugins, log level, generic `config-set`).

### Managing commands

Every entry - built-in or your own - can be changed under
**Command Palette › Manage commands**. The list mirrors the palette: open a category,
then **Sub commands**, then an entry (for example
Manage commands › Display › Sub commands › Single monitor mode).

- **Enabled**: disabled entries are hidden in the palette. A category without any
  enabled entry is hidden too; Manage still shows everything.
- **Category** (commands only): moves the entry to the top level or into any category,
  built-in or custom. The open path follows the entry to its new place.
- **Title, Subtitle, Icon, Search keywords**: for built-ins these override the defaults;
  clear a field to go back to the default.
- **Replace with custom command** (built-ins): keeps title, icon and place, and turns the
  entry into a custom one whose behaviour you define.
- **Add command** (at the top of every list) creates a custom entry there. Custom entries
  have a type (action, toggle, number, text, choice or category) with matching fields.
- **Delete** removes an entry (press Enter twice). Deleted built-ins can be brought back
  with **Restore built-in commands** at the end of the top-level list.

Changes are saved immediately; the palette shows them the next time it opens.

### The commands file

The whole command tree lives in the JSON file named by the `commands_file` setting (default
`~/.config/noctalia/command-palette.json`). Built-in entries are references to behaviour in
the plugin and store only what you changed; built-ins missing from the file are added at
their default place automatically (so plugin updates bring new commands along), unless you
deleted them. The file is created on first use, including the extras from
[`commands.example.json`](commands.example.json), and can also be edited by hand:

```json
{
  "version": 2,
  "items": [
    { "builtin": "display", "children": [
      { "builtin": "display/single-monitor", "title": "One screen" },
      { "builtin": "display/caffeine", "enabled": false },
      { "id": "niri-overview", "title": "Toggle niri overview", "type": "action",
        "run": ["niri", "msg", "action", "toggle-overview"] }
    ] },
    { "id": "dev", "title": "Dev", "type": "category", "children": [
      { "id": "docker", "title": "Docker service", "type": "toggle",
        "get": "systemctl is-active docker",
        "on": "pkexec systemctl start docker", "off": "pkexec systemctl stop docker" }
    ] }
  ],
  "removed": ["media/media-stop"]
}
```

| Field | Meaning |
| --- | --- |
| `builtin` | Key of a built-in entry (its id path, e.g. `network/wifi`). Built-ins only store overrides |
| `id` | Unique id of a custom entry (assigned automatically when missing) |
| `enabled` | `false` hides the entry |
| `children` | Entries of a category |
| `title`, `subtitle`, `glyph`, `keywords` | Display and search; for built-ins they override the defaults. `glyph` is a Tabler icon name |
| `type` | Custom entries: `action`, `toggle`, `number`, `text`, `choice` or `category` |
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
| `requires` | Commands the entry needs, e.g. `["docker"]`; when one is missing the entry is greyed out |
| `parent` | Only for top-level entries in hand-written files: the built-in key or custom id of the category to move the entry into on the next load |
| `removed` | Built-in keys you deleted; they are not added back |

Files from earlier versions are migrated automatically on first load.

### Single-monitor mode

**Display › Single monitor mode** (search `toggle-single-monitor`), or the IPC events below.
Every monitor except the focused one is covered by a black overlay, and the overlay follows
monitor focus. The state survives restarts.

## Settings

Edit them in the palette under **Command Palette › Settings**, or in Noctalia's settings
window (Settings › Plugins, gear icon on this plugin). Both write the same values.
Changes made in the palette are saved when it closes; until then the palette shows the new
values, and a changed blackout opacity is already previewed on the dimmed monitors.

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
- **Files:** reads the commands file and the wallpaper directory. Writes the commands file
  when it is created or migrated, when built-ins are auto-added, and whenever you change an
  entry in the palette, `state.json` (single-monitor on/off) in the plugin data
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
