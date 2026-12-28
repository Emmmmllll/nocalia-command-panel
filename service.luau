--!nonstrict
-- Headless part of the command palette.
--
-- IPC: noctalia msg plugin emmmmllll/command-palette:service all <event> [payload]
--   toggle                  open/close the palette (bind this to Super+P)
--   open [path]             open the palette, optionally at a category path ("network/vpn")
--   single-monitor-toggle | single-monitor-on | single-monitor-off
--
-- Shared state:
--   "single"       { enabled, active }  published for the panel and the blackout layer
--   "closeIntent"  ms timestamp; the panel treats a close shortly after it as intentional
--   "reopen"       ms timestamp; set by the panel after an Escape-back, we reopen it
--   "cmd"          { action, nonce }    commands from the panel

local U = require("./lib/util.luau")

local single = { enabled = false, active = nil }
local workspaces = {} -- niri workspace id -> output name
local subscription = nil

-- ── persistence ─────────────────────────────────────────────────────────────

local function stateFile()
  local dir = noctalia.pluginDataDir()
  return dir and (dir .. "/state.json") or nil
end

local function loadState()
  local f = stateFile()
  local raw = f and noctalia.readFile(f)
  local data = raw and noctalia.json.decode(raw)
  if type(data) == "table" then
    single.enabled = data.singleMonitor == true
  end
end

local function saveState()
  local f = stateFile()
  if f then
    noctalia.writeFile(f, noctalia.json.encode({ singleMonitor = single.enabled }) or "{}")
  end
end

-- ── single monitor mode ─────────────────────────────────────────────────────

local function publish()
  noctalia.state.set("single", { enabled = single.enabled, active = single.active })
end

local function setActive(output)
  if output and output ~= single.active then
    single.active = output
    if single.enabled then
      noctalia.log("single monitor: active output " .. output)
    end
    publish()
  end
end

local function setEnabled(on, quiet)
  single.enabled = on
  if not single.active then
    single.active = noctalia.focusedOutputName()
  end
  if on then
    noctalia.layer.show("blackout")
  else
    noctalia.layer.hide("blackout")
  end
  publish()
  saveState()
  if not quiet then
    noctalia.osd.show("device-desktop", on and "Single monitor: on" or "Single monitor: off", { inactive = not on })
  end
end

local function onCompositorEvent(event, data)
  if event == "reset" then
    workspaces = {}
    return
  end
  if type(data) ~= "table" then
    return
  end
  if event == "WorkspacesChanged" then
    workspaces = {}
    for _, ws in ipairs(data.workspaces or {}) do
      if ws.id ~= nil then
        workspaces[ws.id] = ws.output
        if ws.is_focused then
          setActive(ws.output)
        end
      end
    end
  elseif event == "WorkspaceActivated" then
    if data.focused then
      setActive(workspaces[data.id] or noctalia.focusedOutputName())
    end
  end
end

local function subscribe()
  if noctalia.compositor.name() == "niri" then
    subscription = noctalia.compositor.subscribe(nil, onCompositorEvent)
  end
end

-- Fallback for compositors without an event stream (and a safety net on niri).
function update()
  if single.enabled then
    setActive(noctalia.focusedOutputName())
  end
end

function onOutputsChanged()
  if single.enabled then
    -- New outputs are covered by the layer automatically; re-evaluate focus.
    setActive(noctalia.focusedOutputName())
    publish()
  end
end

-- ── palette open/close ──────────────────────────────────────────────────────

local function markIntent()
  noctalia.state.set("closeIntent", noctalia.nowMs())
end

local function togglePalette()
  markIntent()
  noctalia.togglePanel(U.PANEL)
end

local function openPalette(path)
  local argv = { U.NOCTALIA, "msg", "panel-open", U.PANEL }
  if path and path ~= "" then
    table.insert(argv, path)
  end
  U.run(argv)
end

-- After an Escape-back the panel asks to be reopened one level up. Skip it when
-- another panel has taken over in the meantime (control center, launcher, ...).
local lastReopen = 0
noctalia.state.watch("reopen", function(ts)
  if type(ts) ~= "number" or ts <= lastReopen or noctalia.nowMs() - ts > 2000 then
    return
  end
  lastReopen = ts
  U.msg("status", function(out)
    local s = noctalia.json.decode(out)
    if type(s) == "table" and s.panelOpen and s.activePanelId and s.activePanelId ~= U.PANEL then
      return
    end
    U.run({ U.NOCTALIA, "msg", "panel-open", U.PANEL, "__reopen" })
  end, 3000)
end)

noctalia.state.watch("cmd", function(cmd)
  if type(cmd) ~= "table" or type(cmd.nonce) ~= "number" or noctalia.nowMs() - cmd.nonce > 5000 then
    return
  end
  if cmd.action == "single-on" then
    setEnabled(true)
  elseif cmd.action == "single-off" then
    setEnabled(false)
  elseif cmd.action == "single-toggle" then
    setEnabled(not single.enabled)
  end
end)

function onIpc(event, payload)
  payload = payload and U.trim(payload) or nil
  if event == "toggle" then
    togglePalette()
  elseif event == "open" then
    openPalette(payload)
  elseif event == "single-monitor-toggle" or event == "toggle-single-monitor" then
    setEnabled(not single.enabled)
  elseif event == "single-monitor-on" then
    setEnabled(true)
  elseif event == "single-monitor-off" then
    setEnabled(false)
  else
    noctalia.log("unknown ipc event: " .. tostring(event))
  end
end

function onExit(_signal, reason)
  if reason == "disable" or reason == "uninstall" then
    noctalia.layer.hide("blackout")
  end
end

noctalia.setUpdateInterval(1000)
loadState()
single.active = noctalia.focusedOutputName()
subscribe()
setEnabled(single.enabled, true)
