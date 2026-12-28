--!nonstrict
-- Built-in command tree.
--
-- Node fields:
--   id, title, subtitle?, glyph?, keywords? (extra search words), kind:
--     "category" - children = { ... } (static) and/or load(cb) (dynamic, cb(children))
--     "action"   - run(ctx); close = false keeps the palette open; confirm = true asks twice
--     "toggle"   - get(cb(bool)), set(bool, ctx)
--     "number"   - get(cb(number)), set(number, ctx), min, max, step, unit
--     "text"     - get(cb(string)), set(string, ctx), password?
--     "choice"   - get(cb(value)), set(value, ctx), options = { {value,label} } or options(cb)
--     "info"     - display only
--   preload = true    - load dynamic children on open so the root search finds them
--   deepSearch = false - only searched while inside this category
-- ctx (from the panel): ctx.reload() re-loads the current dynamic category,
-- ctx.refresh() re-reads values, ctx.close() closes the palette.

local U = require("./util.luau")

local M = {}

-- ── builders ────────────────────────────────────────────────────────────────

local function cat(id, title, glyph, children, extra)
  local n = { id = id, title = title, glyph = glyph, kind = "category", children = children or {} }
  for k, v in pairs(extra or {}) do
    n[k] = v
  end
  return n
end

local function act(id, title, glyph, run, extra)
  local n = { id = id, title = title, glyph = glyph, kind = "action", run = run }
  for k, v in pairs(extra or {}) do
    n[k] = v
  end
  return n
end

-- Action that sends `noctalia msg <args>`.
local function ipc(id, title, glyph, args, extra)
  return act(id, title, glyph, function()
    U.msg(args)
  end, extra)
end

-- Same, but delayed so the palette is gone first (screenshots, overlays, panels).
local function ipcLater(id, title, glyph, args, extra)
  return act(id, title, glyph, function()
    local argv = { U.NOCTALIA, "msg" }
    for w in string.gmatch(args, "%S+") do
      table.insert(argv, w)
    end
    U.runDelayed(argv, 280)
  end, extra)
end

local function panelOpen(id, title, glyph, panelId, context, extra)
  return ipcLater(id, title, glyph, "panel-open " .. panelId .. (context and (" " .. context) or ""), extra)
end

local function tog(id, title, glyph, get, set, extra)
  local n = { id = id, title = title, glyph = glyph, kind = "toggle", get = get, set = set }
  for k, v in pairs(extra or {}) do
    n[k] = v
  end
  return n
end

-- Toggle backed by "<status>" -> on/off and two IPC commands.
local function ipcToggle(id, title, glyph, statusArgs, onArgs, offArgs, extra)
  return tog(id, title, glyph, function(cb)
    U.msg(statusArgs, function(out)
      cb(U.truthy(out))
    end)
  end, function(v)
    U.msg(v and onArgs or offArgs)
  end, extra)
end

local function num(id, title, glyph, get, set, extra)
  local n = { id = id, title = title, glyph = glyph, kind = "number", get = get, set = set, min = 0, max = 100, step = 5, unit = "%" }
  for k, v in pairs(extra or {}) do
    n[k] = v
  end
  return n
end

local function choice(id, title, glyph, options, get, set, extra)
  local n = { id = id, title = title, glyph = glyph, kind = "choice", options = options, get = get, set = set }
  for k, v in pairs(extra or {}) do
    n[k] = v
  end
  return n
end

local function info(title, subtitle, glyph)
  return { id = "info-" .. U.slug(title), title = title, subtitle = subtitle, glyph = glyph or "info-circle", kind = "info" }
end

-- Noctalia config value helpers (read synchronously, write via config-set).
local function configGet(path)
  return function(cb)
    cb(noctalia.getSetting(path))
  end
end

local function configSet(path, kind)
  return function(v)
    local literal
    if kind == "string" then
      literal = U.tomlString(v)
    elseif kind == "bool" then
      literal = v and "true" or "false"
    else
      literal = tostring(v)
    end
    U.msg({ "config-set", path, literal })
  end
end

local function opts(list)
  local out = {}
  for _, v in ipairs(list) do
    if type(v) == "table" then
      table.insert(out, { value = v[1], label = v[2] })
    else
      table.insert(out, { value = v, label = v })
    end
  end
  return out
end

-- ── audio ───────────────────────────────────────────────────────────────────

local function wpVolume(target)
  return function(cb)
    U.run({ "wpctl", "get-volume", target }, function(out)
      local v = string.match(out, "Volume:%s*([%d%.]+)")
      cb(v and math.floor(tonumber(v) * 100 + 0.5) or nil)
    end)
  end
end

local function wpMuted(target)
  return function(cb)
    U.run({ "wpctl", "get-volume", target }, function(out)
      cb(string.find(out, "MUTED", 1, true) ~= nil)
    end)
  end
end

local function pactlDevices(kind)
  -- kind: "sinks" | "sources"
  return function(cb)
    U.run({ "pactl", "-f", "json", "list", kind }, function(out)
      local list = noctalia.json.decode(out) or {}
      local res = {}
      for _, d in ipairs(list) do
        local name = d.name or ""
        local skip = kind == "sources" and string.find(name, "%.monitor$") ~= nil
        if not skip then
          table.insert(res, { value = name, label = d.description or name })
        end
      end
      cb(res)
    end)
  end
end

local function pactlDefault(which)
  return function(cb)
    U.run({ "pactl", which }, function(out)
      cb(U.trim(out))
    end)
  end
end

-- ── network ─────────────────────────────────────────────────────────────────

local function signalGlyph(sig)
  sig = tonumber(sig) or 0
  if sig >= 67 then
    return "wifi"
  elseif sig >= 34 then
    return "wifi-2"
  end
  return "wifi-1"
end

local function connectWifi(ssid, password, ctx)
  local argv = { "nmcli", "device", "wifi", "connect", ssid }
  if password and password ~= "" then
    table.insert(argv, "password")
    table.insert(argv, password)
  end
  U.notify("Wi-Fi", "Connecting to " .. ssid .. " …")
  U.run(argv, function(out, code, r)
    if code == 0 then
      U.notify("Wi-Fi", "Connected to " .. ssid)
    else
      noctalia.notifyError("Wi-Fi", U.trim(r.stderr ~= "" and r.stderr or out))
    end
    if ctx then
      ctx.reload()
    end
  end, 60000)
end

local function loadWifi(cb)
  U.run({ "nmcli", "-t", "-f", "NAME,TYPE", "connection", "show" }, function(savedOut)
    local saved = {}
    for _, line in ipairs(U.lines(savedOut)) do
      local f = U.nmcliFields(line)
      if f[2] == "802-11-wireless" then
        saved[f[1]] = true
      end
    end
    U.run({ "nmcli", "-t", "-f", "IN-USE,SSID,SIGNAL,SECURITY", "device", "wifi", "list", "--rescan", "no" }, function(out)
      local seen, nodes = {}, {}
      for _, line in ipairs(U.lines(out)) do
        local f = U.nmcliFields(line)
        local inUse, ssid, sig, sec = f[1] == "*", f[2] or "", tonumber(f[3]) or 0, f[4] or ""
        if ssid ~= "" and not seen[ssid] then
          seen[ssid] = true
          local secured = sec ~= "" and sec ~= "--"
          local sub = tostring(sig) .. "%" .. (secured and (" · " .. sec) or " · open") .. (saved[ssid] and " · saved" or "")
          local node
          if inUse or saved[ssid] or not secured then
            node = tog("ssid-" .. U.slug(ssid), ssid, signalGlyph(sig), function(c)
              c(inUse)
            end, function(v, ctx)
              if v then
                if saved[ssid] then
                  U.run({ "nmcli", "connection", "up", "id", ssid }, function(_, code, r)
                    if code ~= 0 then
                      noctalia.notifyError("Wi-Fi", U.trim(r.stderr))
                    end
                    ctx.reload()
                  end, 60000)
                else
                  connectWifi(ssid, nil, ctx)
                end
              else
                U.run({ "nmcli", "connection", "down", "id", ssid }, function()
                  ctx.reload()
                end)
              end
            end, { subtitle = sub, sortKey = (inUse and 0 or 1) * 1000 + (100 - sig) })
          else
            node = {
              id = "ssid-" .. U.slug(ssid),
              title = ssid,
              glyph = signalGlyph(sig),
              kind = "text",
              password = true,
              placeholder = "Password for " .. ssid,
              subtitle = sub .. " · Enter: type password",
              sortKey = 1000 + (100 - sig),
              get = function(c)
                c("")
              end,
              set = function(pw, ctx)
                connectWifi(ssid, pw, ctx)
              end,
            }
          end
          table.insert(nodes, node)
        end
      end
      table.sort(nodes, function(a, b)
        return a.sortKey < b.sortKey
      end)
      if #nodes == 0 then
        table.insert(nodes, info("No networks found", "Wi-Fi off? Try “Rescan”", "wifi-off"))
      end
      cb(nodes)
    end)
  end)
end

local function loadConnections(filter)
  return function(cb)
    U.run({ "nmcli", "-t", "-f", "NAME,TYPE,ACTIVE,DEVICE", "connection", "show" }, function(out)
      local nodes = {}
      for _, line in ipairs(U.lines(out)) do
        local f = U.nmcliFields(line)
        local name, typ, active, dev = f[1], f[2] or "", f[3] == "yes", f[4] or ""
        if name and name ~= "" and typ ~= "loopback" and filter(typ) then
          local glyph = (typ == "vpn" or typ == "wireguard") and "shield-lock"
            or (typ == "802-11-wireless") and "wifi"
            or (typ == "802-3-ethernet") and "network"
            or "plug-connected"
          table.insert(nodes, tog("con-" .. U.slug(name), name, glyph, function(c)
            c(active)
          end, function(v, ctx)
            U.run({ "nmcli", "connection", v and "up" or "down", "id", name }, function(_, code, r)
              if code ~= 0 then
                noctalia.notifyError(name, U.trim(r.stderr))
              end
              ctx.reload()
            end, 60000)
          end, { subtitle = typ .. (dev ~= "" and (" · " .. dev) or "") }))
        end
      end
      if #nodes == 0 then
        table.insert(nodes, info("Nothing configured", "Add connections with nmcli / nm-connection-editor"))
      end
      cb(nodes)
    end)
  end
end

-- ── bluetooth ───────────────────────────────────────────────────────────────

local function btSet(argsByMac)
  local res = {}
  for _, line in ipairs(U.lines(argsByMac)) do
    local mac = string.match(line, "^Device%s+(%S+)")
    if mac then
      res[mac] = true
    end
  end
  return res
end

local function loadBluetooth(cb)
  U.run({ "bluetoothctl", "devices", "Connected" }, function(conOut)
    local connected = btSet(conOut)
    U.run({ "bluetoothctl", "devices", "Paired" }, function(pairOut)
      local paired = btSet(pairOut)
      U.run({ "bluetoothctl", "devices" }, function(out)
        local nodes = {}
        for _, line in ipairs(U.lines(out)) do
          local mac, name = string.match(line, "^Device%s+(%S+)%s+(.*)$")
          if mac then
            local isCon, isPaired = connected[mac] == true, paired[mac] == true
            local sub = mac .. (isCon and " · connected" or isPaired and " · paired" or " · not paired")
            table.insert(nodes, tog("bt-" .. U.slug(mac), name, isCon and "bluetooth-connected" or "bluetooth", function(c)
              c(isCon)
            end, function(v, ctx)
              local cmd
              if v and not isPaired then
                cmd = "bluetoothctl pair " .. mac .. " && bluetoothctl trust " .. mac .. " && bluetoothctl connect " .. mac
              else
                cmd = "bluetoothctl " .. (v and "connect " or "disconnect ") .. mac
              end
              U.run(cmd, function(o, code)
                if code ~= 0 then
                  noctalia.notifyError("Bluetooth", name .. ": " .. U.trim(o))
                end
                ctx.reload()
              end, 30000)
            end, { subtitle = sub, sortKey = (isCon and 0 or isPaired and 1 or 2) }))
          end
        end
        table.sort(nodes, function(a, b)
          if a.sortKey ~= b.sortKey then
            return a.sortKey < b.sortKey
          end
          return a.title < b.title
        end)
        if #nodes == 0 then
          table.insert(nodes, info("No devices", "Use “Scan for devices”", "bluetooth-off"))
        end
        cb(nodes)
      end)
    end)
  end)
end

-- ── misc loaders ────────────────────────────────────────────────────────────

local IMAGE_EXT = { jpg = true, jpeg = true, png = true, webp = true, bmp = true, gif = true, jxl = true, avif = true }

local function loadWallpapers(cb)
  local dir = noctalia.wallpaperDirectory()
  local nodes = {}
  if dir then
    local files = noctalia.listDir(dir) or {}
    table.sort(files)
    for _, f in ipairs(files) do
      local ext = string.lower(string.match(f, "%.([%w]+)$") or "")
      if IMAGE_EXT[ext] then
        local path = dir .. "/" .. f
        table.insert(nodes, act("wp-" .. U.slug(f), f, "photo", function()
          noctalia.setWallpaper(path)
        end, { close = false, subtitle = "Set as wallpaper" }))
      end
    end
  end
  if #nodes == 0 then
    table.insert(nodes, info("No wallpapers", "Wallpaper directory is empty or unset"))
  end
  cb(nodes)
end

local function loadMonitors(cb)
  local nodes = {}
  for _, o in ipairs(noctalia.outputs()) do
    local name = o.name
    table.insert(nodes, act("mon-" .. U.slug(name), name, "device-desktop", function()
      U.run({ "niri", "msg", "action", "focus-monitor", name })
    end, {
      subtitle = string.format("%s · %dx%d @ %d,%d%s", o.description or "", o.width, o.height, o.x, o.y, o.focused and " · focused" or ""),
    }))
  end
  cb(nodes)
end

local function loadPlugins(cb)
  U.msg("plugins list", function(out)
    local nodes = {}
    for _, line in ipairs(U.lines(out)) do
      local id, src, ver, state = string.match(line, "^(%S+)%s+%[(%S+)%]%s+(%S+)%s+(%S+)")
      if id then
        local enabled = state == "enabled"
        table.insert(nodes, tog("plg-" .. U.slug(id), id, "puzzle", function(c)
          c(enabled)
        end, function(v, ctx)
          U.msg({ "plugins", v and "enable" or "disable", id }, function()
            ctx.reload()
          end)
        end, { subtitle = src .. " · " .. ver, sortKey = enabled and 0 or 1, keywords = "plugin" }))
      end
    end
    table.sort(nodes, function(a, b)
      if a.sortKey ~= b.sortKey then
        return a.sortKey < b.sortKey
      end
      return a.title < b.title
    end)
    cb(nodes)
  end)
end

local SETTINGS_SECTIONS = {
  { "appearance", "Appearance" }, { "bar", "Bar" }, { "control-center", "Control Center" }, { "desktop", "Desktop" },
  { "dock", "Dock" }, { "launcher", "Launcher" }, { "lock-screen", "Lock Screen" }, { "notifications", "Notifications" },
  { "osd", "OSD" }, { "panels", "Panels" }, { "plugins", "Plugins" }, { "popups", "Popups" }, { "power", "Power" },
  { "screenshot", "Screenshot" }, { "security", "Privacy & Security" }, { "services", "Services" }, { "shell", "Shell" },
  { "system", "System" }, { "templates", "Templates" }, { "wallpaper", "Wallpaper" }, { "keybinds", "Keybinds" },
  { "hooks", "Hooks" }, { "location", "Location" }, { "calendar", "Calendar" }, { "accessibility", "Accessibility" },
  { "backdrop", "Backdrop" }, { "niri", "Niri" },
}

local CC_TABS = {
  { "home", "Home", "home" }, { "audio", "Audio", "volume" }, { "network", "Network", "wifi" },
  { "bluetooth", "Bluetooth", "bluetooth" }, { "media", "Media", "music" }, { "notifications", "Notifications", "bell" },
  { "calendar", "Calendar", "calendar" }, { "weather", "Weather", "cloud" }, { "monitor", "System Monitor", "activity" },
  { "power", "Power", "battery" }, { "system", "System", "settings" }, { "screen-time", "Screen Time", "hourglass" },
}

local function settingsSections()
  local out = {}
  for _, s in ipairs(SETTINGS_SECTIONS) do
    table.insert(out, ipcLater("settings-" .. s[1], s[2], "settings", "settings-open " .. s[1], { subtitle = "Open Noctalia settings" }))
  end
  return out
end

local function ccTabs()
  local out = {}
  for _, t in ipairs(CC_TABS) do
    table.insert(out, panelOpen("cc-" .. t[1], t[2], t[3], "control-center", t[1], { subtitle = "Control Center tab" }))
  end
  return out
end

-- ── state readers for toggles ───────────────────────────────────────────────

-- Noctalia's caffeine holds a logind "idle" inhibitor with the reason "Caffeine".
local function caffeineState(cb)
  U.run({ "systemd-inhibit", "--list", "--no-pager", "--no-legend" }, function(out, code)
    if code ~= 0 then
      cb(nil)
      return
    end
    for _, line in ipairs(U.lines(out)) do
      if string.find(line, "noctalia", 1, true) and string.find(line, "%sidle%s") and string.find(line, "Caffeine", 1, true) then
        cb(true)
        return
      end
    end
    cb(false)
  end)
end

local function networkConnected(cb)
  U.run({ "nmcli", "-t", "-f", "STATE", "general" }, function(out, code)
    cb(code == 0 and string.sub(U.trim(out), 1, 9) == "connected")
  end)
end

-- niri lists the configured layouts; elsewhere only cycling is available.
local function keyboardLayout()
  if noctalia.compositor.name() ~= "niri" then
    return ipc("kb-layout", "Next keyboard layout", "keyboard", "keyboard-layout-cycle", { close = false, keywords = "tastatur" })
  end
  local function query(cb)
    U.run({ "niri", "msg", "-j", "keyboard-layouts" }, function(out)
      cb(noctalia.json.decode(out))
    end)
  end
  return choice("kb-layout", "Keyboard layout", "keyboard", function(cb)
    query(function(d)
      local res = {}
      for i, name in ipairs((type(d) == "table" and d.names) or {}) do
        table.insert(res, { value = tostring(i - 1), label = name })
      end
      cb(res)
    end)
  end, function(cb)
    query(function(d)
      cb(type(d) == "table" and d.current_idx ~= nil and tostring(d.current_idx) or nil)
    end)
  end, function(v)
    U.run({ "niri", "msg", "action", "switch-layout", v })
  end, { keywords = "tastatur layout sprache", hideOptionValues = true })
end

-- ── optional tools ──────────────────────────────────────────────────────────

-- External tools are optional: an entry whose tools are missing is shown greyed out
-- ("Requires … (not installed)") instead of failing. Keys are built-in keys (id paths).
local REQUIRES = {
  ["network/wifi-networks"] = { "nmcli" },
  ["network/vpn"] = { "nmcli" },
  ["network/connections"] = { "nmcli" },
  ["network/network-toggle"] = { "nmcli" },
  ["network/nm-editor"] = { "nm-connection-editor" },
  ["bluetooth/bt-devices"] = { "bluetoothctl" },
  ["audio/volume"] = { "wpctl" },
  ["audio/mute"] = { "wpctl" },
  ["audio/mic-volume"] = { "wpctl" },
  ["audio/mic-mute"] = { "wpctl" },
  ["audio/sink"] = { "pactl" },
  ["audio/source"] = { "pactl" },
  ["display/brightness"] = { "brightnessctl" },
  ["display/monitors"] = { "niri" },
  ["display/caffeine"] = { "systemd-inhibit" },
  ["session/power-profile"] = { "powerprofilesctl" },
}

local function applyRequires(root)
  local function walk(node, prefix)
    for _, c in ipairs(node.children or {}) do
      local key = prefix and (prefix .. "/" .. c.id) or c.id
      if REQUIRES[key] then
        c.requires = REQUIRES[key]
      end
      walk(c, key)
    end
  end
  walk(root, nil)
  -- The niri layout choice needs niri; the cycling fallback only needs Noctalia.
  for _, cat in ipairs(root.children) do
    for _, c in ipairs(cat.children or {}) do
      if c.id == "kb-layout" and c.kind == "choice" then
        c.requires = { "niri" }
      end
    end
  end
end

-- ── tree ────────────────────────────────────────────────────────────────────

-- The default command tree. Its static nodes become built-in entries of the commands
-- file (keyed by id path, e.g. "display/single-monitor"); see tree.luau.
-- env.singleMonitor = { get(cb), set(bool) } (talks to the service).
function M.build(env)
  local root = cat("root", "Command Palette", "command", {
    cat("network", "Network", "network", {
      ipcToggle("wifi", "Wi-Fi", "wifi", "wifi-status", "wifi-enable", "wifi-disable", { keywords = "wlan wireless funk" }),
      cat("wifi-networks", "Wi-Fi networks", "wifi", {}, {
        load = loadWifi,
        preload = true,
        keywords = "wlan ssid connect verbinden",
        actions = function()
          return {
            act("wifi-rescan", "Rescan", "refresh", function(ctx)
              U.run({ "nmcli", "device", "wifi", "rescan" }, function()
                ctx.reload()
              end, 15000)
            end, { close = false, subtitle = "Search for networks" }),
          }
        end,
      }),
      cat("vpn", "VPN", "shield-lock", {}, {
        load = loadConnections(function(t)
          return t == "vpn" or t == "wireguard"
        end),
        preload = true,
        keywords = "wireguard tunnel",
      }),
      cat("connections", "Connections", "plug-connected", {}, {
        load = loadConnections(function()
          return true
        end),
        preload = true,
        keywords = "ethernet lan profile verbindungen",
      }),
      tog("network-toggle", "Network connected", "plug-connected", networkConnected, function(v)
        -- network-toggle disconnects the active network or reconnects when none is up;
        -- only send it when the wanted state differs from the current one.
        networkConnected(function(cur)
          if cur ~= v then
            U.msg("network-toggle")
          end
        end)
      end, { keywords = "disconnect reconnect trennen verbinden" }),
      panelOpen("network-panel", "Open network panel", "layout-sidebar-right", "control-center", "network"),
      act("nm-editor", "Connection editor", "edit", function()
        U.run({ "nm-connection-editor" })
      end, { subtitle = "nm-connection-editor" }),
    }, { keywords = "netzwerk internet" }),

    cat("bluetooth", "Bluetooth", "bluetooth", {
      ipcToggle("bluetooth-power", "Bluetooth", "bluetooth", "bluetooth-status", "bluetooth-enable", "bluetooth-disable"),
      cat("bt-devices", "Devices", "devices", {}, {
        load = loadBluetooth,
        preload = true,
        keywords = "headphones kopfhörer pair koppeln",
        actions = function()
          return {
            act("bt-scan", "Scan for devices (8 s)", "radar", function(ctx)
              U.notify("Bluetooth", "Scanning for 8 seconds …")
              U.run({ "bluetoothctl", "--timeout", "8", "scan", "on" }, function()
                ctx.reload()
              end, 15000)
            end, { close = false }),
          }
        end,
      }),
      panelOpen("bt-panel", "Open Bluetooth panel", "layout-sidebar-right", "control-center", "bluetooth"),
    }),

    cat("audio", "Audio", "volume", {
      num("volume", "Output volume", "volume", wpVolume("@DEFAULT_AUDIO_SINK@"), function(v)
        U.msg({ "volume-set", tostring(v) })
      end, { keywords = "lautstärke sound ton" }),
      tog("mute", "Mute output", "volume-off", wpMuted("@DEFAULT_AUDIO_SINK@"), function(v)
        U.run({ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", v and "1" or "0" })
      end, { keywords = "stumm" }),
      choice("sink", "Output device", "device-speaker", pactlDevices("sinks"), pactlDefault("get-default-sink"), function(v)
        U.run({ "pactl", "set-default-sink", v })
      end, { keywords = "speaker headphones lautsprecher ausgabe" }),
      num("mic-volume", "Microphone volume", "microphone", wpVolume("@DEFAULT_AUDIO_SOURCE@"), function(v)
        U.msg({ "mic-volume-set", tostring(v) })
      end, { keywords = "mikrofon input" }),
      tog("mic-mute", "Mute microphone", "microphone-off", wpMuted("@DEFAULT_AUDIO_SOURCE@"), function(v)
        U.run({ "wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", v and "1" or "0" })
      end),
      choice("source", "Input device", "microphone", pactlDevices("sources"), pactlDefault("get-default-source"), function(v)
        U.run({ "pactl", "set-default-source", v })
      end, { keywords = "mikrofon eingabe" }),
      panelOpen("audio-panel", "Open audio panel", "layout-sidebar-right", "control-center", "audio"),
    }, { keywords = "sound ton" }),

    cat("media", "Media", "music", {
      tog("media-toggle", "Playing", "player-play", function(cb)
        local p = noctalia.mediaPlayer()
        cb(p ~= nil and p.status == "Playing")
      end, function(v)
        U.msg(v and "media play" or "media pause")
      end, { keywords = "play pause abspielen" }),
      ipc("media-next", "Next track", "player-skip-forward", "media next", { close = false }),
      ipc("media-prev", "Previous track", "player-skip-back", "media previous", { close = false }),
      ipc("media-stop", "Stop", "player-stop", "media stop", { close = false }),
      ipc("media-next-player", "Next player", "switch-horizontal", "media next-player", { close = false }),
      panelOpen("media-panel", "Open media panel", "layout-sidebar-right", "control-center", "media"),
    }, { keywords = "musik player" }),

    cat("display", "Display", "device-desktop", {
      tog("single-monitor", "Single monitor mode", "device-desktop", env.singleMonitor.get, env.singleMonitor.set, {
        keywords = "toggle-single-monitor focus fokus blackout monitor aus",
        subtitle = "Only the focused monitor shows content; it follows focus",
      }),
      tog("nightlight", "Night light", "moon", function(cb)
        cb(noctalia.nightlight.state().enabled)
      end, function(v)
        noctalia.nightlight.setEnabled(v)
      end, { keywords = "nachtlicht blue light" }),
      tog("nightlight-force", "Force night light", "moon-stars", function(cb)
        cb(noctalia.nightlight.state().force)
      end, function(v)
        noctalia.nightlight.setForce(v)
      end),
      num("brightness", "Brightness", "brightness-up", function(cb)
        -- -c backlight: without it brightnessctl may pick a keyboard LED.
        -- false = no backlight device (desktop monitors), shown as "n/a".
        U.run({ "brightnessctl", "-m", "-c", "backlight", "info" }, function(out, code)
          local pct = code == 0 and string.match(out, ",(%d+)%%,") or nil
          cb(pct and tonumber(pct) or false)
        end)
      end, function(v)
        U.msg({ "brightness-set", tostring(v) .. "%" })
      end, { keywords = "helligkeit" }),
      cat("monitors", "Focus monitor", "device-desktop", {}, { load = loadMonitors, preload = true }),
      tog("caffeine", "Caffeine (keep awake)", "coffee", caffeineState, function(v)
        U.msg(v and "caffeine-enable" or "caffeine-disable")
      end, { keywords = "idle inhibit wach toggle-caffeine" }),
      ipcLater("dpms-off", "Turn all monitors off", "power", "dpms-off", { keywords = "dpms bildschirm aus" }),
    }, { keywords = "monitor bildschirm screen" }),

    cat("appearance", "Appearance", "palette", {
      tog("dark-mode", "Dark mode", "moon", function(cb)
        U.msg("theme-mode-get", function(out)
          cb(U.trim(out) == "dark")
        end)
      end, function(v)
        U.msg({ "theme-mode-set", v and "dark" or "light" })
      end, { keywords = "theme dunkel hell light" }),
      tog("bar-visible", "Bar visible", "layout-navbar", function(cb)
        U.msg("status", function(out)
          local s = noctalia.json.decode(out)
          cb(s and s.barVisible)
        end)
      end, function(v)
        U.msg(v and "bar-show" or "bar-hide")
      end),
      choice("bar-position", "Bar position", "layout-navbar", opts({ "top", "bottom", "left", "right" }),
        configGet("bar.default.position"), configSet("bar.default.position", "string")),
      tog("bar-capsule", "Bar capsules", "pill", configGet("bar.default.capsule"), configSet("bar.default.capsule", "bool")),
      -- dock-show / dock-hide persist into dock.enabled, so the config value is the state.
      tog("dock-toggle", "Dock", "layout-bottombar", configGet("dock.enabled"), function(v)
        U.msg(v and "dock-show" or "dock-hide")
      end),
      -- The IPC toggles for desktop widgets and OSD are runtime-only and unreadable;
      -- the saved settings are, so these switches use them.
      tog("desktop-widgets-toggle", "Desktop widgets", "layout-dashboard", configGet("desktop_widgets.enabled"),
        configSet("desktop_widgets.enabled", "bool")),
      ipcLater("desktop-widgets-edit", "Edit desktop widgets", "edit", "desktop-widgets-edit"),
      tog("osd-toggle", "OSD popups", "badge", configGet("osd.enabled"), configSet("osd.enabled", "bool")),
      ipc("templates-apply", "Apply theme templates", "template", "templates-apply"),
    }, { keywords = "theme design aussehen" }),

    cat("wallpaper", "Wallpaper", "photo", {
      ipc("wp-next", "Next wallpaper", "arrow-right", "wallpaper-next", { close = false }),
      ipc("wp-prev", "Previous wallpaper", "arrow-left", "wallpaper-previous", { close = false }),
      ipc("wp-random", "Random wallpaper", "arrows-shuffle", "wallpaper-random", { close = false }),
      cat("wp-list", "Choose wallpaper", "photo-search", {}, { load = loadWallpapers }),
      panelOpen("wp-panel", "Open wallpaper picker", "layout-grid", "wallpaper"),
      ipcLater("wp-settings", "Wallpaper settings", "settings", "settings-open wallpaper"),
    }, { keywords = "hintergrund background" }),

    cat("notifications", "Notifications", "bell", {
      ipcToggle("dnd", "Do not disturb", "bell-off", "notification-dnd-status", "notification-dnd-set on", "notification-dnd-set off", { keywords = "dnd nicht stören" }),
      ipc("notif-clear", "Dismiss active notifications", "bell-x", "notification-clear-active", { close = false }),
      ipc("notif-clear-history", "Clear notification history", "trash", "notification-clear-history", { close = false, confirm = true }),
      ipc("notif-invoke", "Open latest notification", "bell-ringing", "notification-invoke-latest"),
      panelOpen("notif-panel", "Open notification history", "layout-sidebar-right", "control-center", "notifications"),
    }, { keywords = "benachrichtigungen" }),

    cat("session", "Power & Session", "power", {
      ipc("lock", "Lock", "lock", "session lock", { keywords = "sperren" }),
      ipc("suspend", "Suspend", "zzz", "session suspend", { keywords = "sleep standby" }),
      ipc("lock-suspend", "Lock and suspend", "lock-pause", "session lock-and-suspend"),
      ipc("logout", "Log out", "logout", "session logout", { confirm = true, keywords = "abmelden" }),
      ipc("reboot", "Reboot", "refresh", "session reboot", { confirm = true, keywords = "neustart restart" }),
      ipc("reboot-uefi", "Reboot to UEFI setup", "cpu", "session reboot-uefi", { confirm = true, keywords = "bios firmware" }),
      ipc("shutdown", "Shut down", "power", "session shutdown", { confirm = true, destructive = true, keywords = "ausschalten poweroff herunterfahren" }),
      choice("power-profile", "Power profile", "bolt", function(cb)
        U.run({ "powerprofilesctl", "list" }, function(out)
          local res = {}
          for _, line in ipairs(U.lines(out)) do
            local p = string.match(line, "^%*?%s*([%w%-]+):%s*$")
            if p then
              table.insert(res, { value = p, label = p })
            end
          end
          cb(res)
        end)
      end, function(cb)
        U.run({ "powerprofilesctl", "get" }, function(out)
          cb(U.trim(out))
        end)
      end, function(v)
        U.msg({ "power-set", v })
      end, { keywords = "energie performance balanced" }),
      panelOpen("session-panel", "Open session menu", "layout-grid", "session"),
    }, { keywords = "energie sitzung" }),

    cat("screenshot", "Screenshot", "camera", {
      ipcLater("ss-region", "Region", "crop", "screenshot-region"),
      ipcLater("ss-full", "Focused monitor", "device-desktop", "screenshot-fullscreen"),
      ipcLater("ss-window", "Focused window", "app-window", "screenshot-window"),
      ipcLater("ss-annotate", "Annotate screen", "pencil", "screenshot-annotate"),
      ipcLater("annotate", "Draw over screen", "brush", "annotate"),
    }, { keywords = "bildschirmfoto capture" }),

    cat("noctalia", "Noctalia", "adjustments", {
      cat("settings", "Settings", "settings", settingsSections(), { keywords = "einstellungen preferences" }),
      cat("control-center", "Control Center", "layout-sidebar-right", ccTabs()),
      cat("panels", "Panels", "app-window", {
        panelOpen("p-launcher", "App launcher", "rocket", "launcher"),
        panelOpen("p-clipboard", "Clipboard history", "clipboard", "clipboard"),
        panelOpen("p-session", "Session menu", "power", "session"),
        panelOpen("p-wallpaper", "Wallpaper picker", "photo", "wallpaper"),
        panelOpen("p-cc", "Control center", "layout-sidebar-right", "control-center"),
        ipcLater("p-switcher", "Window switcher", "switch-horizontal", "window-switcher"),
      }),
      cat("plugins", "Plugins", "puzzle", {}, { load = loadPlugins, deepSearch = false }),
      ipc("clipboard-clear", "Clear clipboard history", "clipboard-x", "clipboard-clear", { close = false, confirm = true }),
      keyboardLayout(),
      ipc("config-reload", "Reload config", "refresh", "config-reload", { close = false }),
      ipc("greeter-sync", "Sync greeter", "user-circle", "greeter-sync", { close = false }),
      choice("log-level", "Log level", "file-text", opts({ "debug", "info", "warn", "error" }), function(cb)
        U.msg("log-level-status", function(out)
          cb(U.trim(out))
        end)
      end, function(v)
        U.msg({ "log-level-set", v })
      end),
      {
        id = "config-set",
        title = "Set config value",
        glyph = "code",
        kind = "text",
        placeholder = "path = value   (e.g. bar.default.position = 'bottom')",
        subtitle = "Runs noctalia msg config-set <path> <toml value>",
        get = function(cb)
          cb("")
        end,
        set = function(text)
          local path, value = string.match(text, "^%s*([^=%s]+)%s*=%s*(.-)%s*$")
          if not path then
            noctalia.notifyError("Config", "Expected: path = value")
            return
          end
          U.msg({ "config-set", path, value }, function(out, code)
            if code ~= 0 or string.find(out, "^error") then
              noctalia.notifyError("Config", U.trim(out))
            else
              U.notify("Config", path .. " = " .. value)
            end
          end)
        end,
      },
    }, { keywords = "shell" }),
  })
  applyRequires(root)
  return root
end

M.cat, M.act, M.tog, M.num, M.choice, M.info, M.ipc, M.ipcLater = cat, act, tog, num, choice, info, ipc, ipcLater
M.configGet, M.configSet = configGet, configSet

return M
