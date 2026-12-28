--!nonstrict
-- Command palette panel.
--
-- Keys (captured in plugin.toml):
--   Up/Down, Tab/Shift+Tab, Ctrl+N/P, Ctrl+J/K  select
--   Page_Up/Page_Down                           jump
--   Left / Right                                back one level / open a category or choice list
--   Enter                                       open / run / toggle / edit; in a field: save
--   In a number field: Left/Right step the value live; Up/Down leave the field
--   Alt+Left / Alt+Up                           back
--   Ctrl+R                                      reload the current list
--   Escape                                      close (host-owned)

local U = require("./lib/util.luau")
local Catalog = require("./lib/catalog.luau")
local Tree = require("./lib/tree.luau")
local Manage = require("./lib/manage.luau")

local ROW_H = 50
local MAX_ROWS = 9
local LIST_SLACK = 12 -- the scroll's own insets; without it a full list shows a scrollbar
local REPEAT_DELAY = 320
local REPEAT_RATE = 45
local REFRESH_MS = 3000

local root = nil
local stack = {} -- { node, sel, query }
local values = {} -- uid -> value
local setAt = {} -- uid -> ms of last local change (ignore stale reads)
local pendingGet = {}
local loaded = {} -- uid -> dynamic children
local loading = {}
local optionCache = {} -- uid -> { {value,label} }
local items = {} -- visible entries { node, uid, chain = {ancestor nodes}, path }
local hiddenCount = 0
local editing = nil -- { uid, entry, text, gen }
local cfg -- plugin setting incl. unsaved palette changes (defined below)
local confirmUid = nil
local searchGen = 0
local isOpen = false
local closing = false
local held = nil -- { chord, since, last }
local lastRefresh = 0
local customError = nil
local itemsDirty = true
local pendingOpen = nil -- context of an open whose tree is not built yet
local finishOpen -- forward (defined in the lifecycle section)
local renderQueued = false
local WINDOW = 36

-- ── tree helpers ────────────────────────────────────────────────────────────

local function assignUids(node, parentUid)
  node._uid = parentUid and (parentUid .. "/" .. node.id) or node.id
  for _, c in ipairs(node.children or {}) do
    assignUids(c, node._uid)
  end
end

local function childrenOf(node)
  local out = {}
  for _, c in ipairs(node.children or {}) do
    table.insert(out, c)
  end
  if node.actions then
    if not node._actions then
      node._actions = node.actions()
      for _, a in ipairs(node._actions) do
        assignUids(a, node._uid)
      end
    end
    for _, a in ipairs(node._actions) do
      table.insert(out, a)
    end
  end
  local dyn = loaded[node._uid]
  if dyn then
    for _, c in ipairs(dyn) do
      table.insert(out, c)
    end
  elseif node.load then
    table.insert(out, {
      id = "loading",
      _uid = node._uid .. "/__loading",
      title = "Loading …",
      glyph = "loader-2",
      kind = "info",
    })
  end
  return out
end

local render -- forward
local pop -- forward

-- Async results arrive in bursts; coalesce them into one render per frame
-- (every callback has a 12 ms CPU budget).
local function requestRender()
  if isOpen and not renderQueued then
    renderQueued = true
    panel.setNeedsFrameTick(true)
  end
end

-- Optional external tools (node.requires). Looked up once per open, so a tool
-- installed while the shell runs is picked up the next time the palette opens.
local toolCache = {}

local function missingTools(node)
  if not node.requires then
    return nil
  end
  local missing = nil
  for _, tool in ipairs(node.requires) do
    local ok = toolCache[tool]
    if ok == nil then
      ok = noctalia.commandExists(tool)
      toolCache[tool] = ok
    end
    if not ok then
      missing = missing or {}
      table.insert(missing, tool)
    end
  end
  return missing
end

local function ensureLoaded(node, force)
  if not node.load or loading[node._uid] or missingTools(node) then
    return
  end
  if loaded[node._uid] and not force then
    return
  end
  loading[node._uid] = true
  local uid = node._uid
  local ok, err = pcall(node.load, function(list)
    loading[uid] = false
    for _, c in ipairs(list or {}) do
      assignUids(c, uid)
    end
    loaded[uid] = list or {}
    itemsDirty = true
    requestRender()
  end)
  if not ok then
    loading[uid] = false
    loaded[uid] = { { id = "error", _uid = uid .. "/__error", title = "Failed to load", subtitle = tostring(err), glyph = "alert-triangle", kind = "info" } }
  end
end

local function preload(node)
  for _, c in ipairs(node.children or {}) do
    if c.kind == "category" then
      if c.preload then
        ensureLoaded(c, true)
      end
      preload(c)
    end
  end
end

local function top()
  return stack[#stack]
end

-- ── values ──────────────────────────────────────────────────────────────────

-- Unavailable entries are greyed out, sorted last and inert: a required tool is
-- missing, or a getter reported "not available here" by returning false (e.g.
-- brightness without a backlight). For toggles false simply means "off".
local function isUnavailable(uid, node)
  if missingTools(node) then
    return true
  end
  return values[uid] == false and node.kind ~= "toggle"
end

local function fetchValue(entry, force)
  local n, uid = entry.node, entry.uid
  if not n.get or pendingGet[uid] or missingTools(n) then
    return
  end
  if values[uid] ~= nil and not force then
    return
  end
  pendingGet[uid] = true
  local requestedAt = noctalia.nowMs()
  local ok = pcall(n.get, function(v)
    pendingGet[uid] = nil
    if setAt[uid] and setAt[uid] > requestedAt - 1500 then
      return -- a local change happened meanwhile; keep the optimistic value
    end
    if values[uid] ~= v then
      local wasUnavailable = isUnavailable(uid, n)
      values[uid] = v
      if isUnavailable(uid, n) ~= wasUnavailable then
        itemsDirty = true -- re-sort: unavailable entries go last
      end
      requestRender()
    end
  end)
  if not ok then
    pendingGet[uid] = nil
  end
end

local function loadOptions(entry, cb)
  local n, uid = entry.node, entry.uid
  if type(n.options) == "table" then
    optionCache[uid] = n.options
    if cb then
      cb(n.options)
    end
    return
  end
  if type(n.options) == "function" then
    n.options(function(list)
      optionCache[uid] = list or {}
      if cb then
        cb(optionCache[uid])
      end
      requestRender()
    end)
  end
end

local function makeCtx(entry)
  return {
    reload = function()
      local f = top()
      if f then
        ensureLoaded(f.node, true)
      end
    end,
    refresh = function()
      if entry then
        fetchValue(entry, true)
      end
    end,
    close = function()
      closing = true
      panel.close()
    end,
    -- Leave the current level (e.g. after deleting the item it edits).
    back = function()
      pop()
      render()
    end,
    -- Rebuild the path below "Manage commands" from node ids (after an entry moved),
    -- without visible intermediate steps.
    relocate = function(ids)
      local base = nil
      for i = #stack, 1, -1 do
        if stack[i].node.id == "manage-commands" then
          base = i
          break
        end
      end
      if not base then
        return
      end
      while #stack > base do
        table.remove(stack)
      end
      ensureLoaded(stack[base].node, true)
      for _, id in ipairs(ids) do
        local found = nil
        for _, c in ipairs(childrenOf(top().node)) do
          if c.id == id then
            found = c
            break
          end
        end
        if not found then
          break
        end
        table.insert(stack, { node = found, sel = 1, query = "" })
        ensureLoaded(found, true)
      end
      itemsDirty = true
      searchGen += 1
      confirmUid = nil
      render()
    end,
  }
end

local function setValue(entry, v)
  values[entry.uid] = v
  setAt[entry.uid] = noctalia.nowMs()
  local ok, err = pcall(entry.node.set, v, makeCtx(entry))
  if not ok then
    noctalia.notifyError(entry.node.title, tostring(err))
  end
  render()
end

-- ── search ──────────────────────────────────────────────────────────────────

local function norm(s)
  return (string.gsub(string.lower(s or ""), "[^%w]", ""))
end

-- Lower-cased / normalized strings are computed once per node (search runs over the
-- whole tree on every keystroke, inside a 12 ms callback budget).
local function searchCache(n)
  local c = n._search
  if not c then
    local title = string.lower(n.title or "")
    local kw = string.lower((n.keywords or "") .. " " .. (n.id or "") .. " " .. (n.subtitle or ""))
    local kwWords = {}
    for word in string.gmatch(kw, "[%w%-]+") do
      table.insert(kwWords, norm(word))
    end
    c = { title = title, nt = norm(title), kwWords = kwWords, nkw = norm(kw) }
    n._search = c
  end
  return c
end

local function wordScore(w, n, path)
  local c = searchCache(n)
  local title, nt, nw = c.title, c.nt, norm(w)
  if nw == "" then
    return 0
  end
  if string.sub(nt, 1, #nw) == nw then
    return 1000
  end
  for word in string.gmatch(title, "[%w]+") do
    if string.sub(word, 1, #nw) == nw then
      return 800
    end
  end
  if string.find(nt, nw, 1, true) then
    return 600
  end
  for _, word in ipairs(c.kwWords) do
    if string.sub(word, 1, #nw) == nw then
      return 450
    end
  end
  if string.find(c.nkw, nw, 1, true) then
    return 350
  end
  if string.find(norm(path), nw, 1, true) then
    return 60
  end
  local f = noctalia.fuzzyScore(w, n.title or "")
  if f then
    return 20
  end
  return nil
end

local function scoreNode(q, n, path, depth)
  local total = 0
  local matchedOwn = false
  for w in string.gmatch(q, "%S+") do
    local s = wordScore(w, n, path)
    if not s then
      return nil
    end
    if s > 60 then
      matchedOwn = true
    end
    total += s
  end
  if not matchedOwn then
    return nil -- only matched through the path: would flood results with children
  end
  if n.kind == "category" then
    total += 15
  end
  return total - depth * 8
end

local function collect(node, chain, pathTitles, depth, q, out)
  for _, c in ipairs(childrenOf(node)) do
    if c.kind ~= "info" or depth == 0 then
      local path = table.concat(pathTitles, " › ")
      local s = scoreNode(q, c, path, depth)
      if s then
        table.insert(out, { node = c, uid = c._uid, chain = chain, path = path, score = s })
      end
    end
    if c.kind == "category" and c.deepSearch ~= false then
      local nextChain = table.clone(chain)
      table.insert(nextChain, c)
      local nextPath = table.clone(pathTitles)
      table.insert(nextPath, c.title)
      collect(c, nextChain, nextPath, depth + 1, q, out)
    end
  end
end

local function computeItems()
  local f = top()
  if not itemsDirty then
    return
  end
  itemsDirty = false
  local q = U.trim(f.query or "")
  local out = {}
  if q == "" then
    for _, c in ipairs(childrenOf(f.node)) do
      table.insert(out, { node = c, uid = c._uid, chain = {}, path = nil })
    end
  else
    collect(f.node, {}, {}, 0, string.lower(q), out)
    table.sort(out, function(a, b)
      if a.score ~= b.score then
        return a.score > b.score
      end
      return (a.node.title or "") < (b.node.title or "")
    end)
  end
  -- Stable partition: entries that are not available on this system go last.
  local available, unavailable = {}, {}
  for _, e in ipairs(out) do
    table.insert(isUnavailable(e.uid, e.node) and unavailable or available, e)
  end
  for _, e in ipairs(unavailable) do
    table.insert(available, e)
  end
  out = available
  local limit = cfg("max_results") or 80
  hiddenCount = math.max(0, #out - limit)
  while #out > limit do
    table.remove(out)
  end
  items = out
end

local function clampSel()
  local f = top()
  if f.sel > #items then
    f.sel = math.max(1, #items)
  end
  if f.sel < 1 then
    f.sel = 1
  end
end

-- ── navigation ──────────────────────────────────────────────────────────────

local function pushNode(node)
  itemsDirty = true
  table.insert(stack, { node = node, sel = 1, query = "" })
  ensureLoaded(node, true)
end

local function pushEntry(entry)
  for _, anc in ipairs(entry.chain or {}) do
    pushNode(anc)
  end
  pushNode(entry.node)
  searchGen += 1
  confirmUid = nil
end

pop = function()
  if #stack > 1 then
    table.remove(stack)
    -- Dynamic lists are re-read on the way back, so edits made below show up.
    ensureLoaded(top().node, true)
    itemsDirty = true
    searchGen += 1
    confirmUid = nil
    return true
  end
  return false
end

local function closePalette()
  closing = true
  panel.close()
end

local function resetToRoot()
  stack = { { node = root, sel = 1, query = "" } }
  itemsDirty = true
  editing = nil
  confirmUid = nil
  searchGen += 1
end

-- Plugin settings, editable from the palette and from Noctalia's settings window
-- (both write [plugin_settings."<id>"] in settings.toml).
local function settingPath(key)
  return 'plugin_settings."' .. U.PLUGIN .. '".' .. key
end

-- Changing plugin settings makes Noctalia reload the whole plugin, which would kill
-- the open panel. Changes made in the palette are therefore kept here and written
-- when the panel closes; cfg() returns the pending value meanwhile.
local pendingSettings = {} -- key -> { literal = toml, value = lua value }
local pendingOrder = {}

cfg = function(key)
  local p = pendingSettings[key]
  if p then
    return p.value
  end
  return noctalia.getConfig(key)
end

local function writeSetting(key, literal, value)
  local saved = noctalia.getConfig(key)
  local same = saved == value or (type(saved) == "number" and type(value) == "number" and math.abs(saved - value) < 1e-6)
  if same then
    -- Back at the saved value: nothing to write (avoids a needless plugin reload).
    if pendingSettings[key] then
      pendingSettings[key] = nil
      table.remove(pendingOrder, table.find(pendingOrder, key))
    end
    return
  end
  if not pendingSettings[key] then
    table.insert(pendingOrder, key)
  end
  pendingSettings[key] = { literal = literal, value = value }
end

local function flushSettings()
  if #pendingOrder == 0 then
    return
  end
  -- One shell command: the first config-set already triggers the plugin reload,
  -- and the remaining writes must not depend on this runtime surviving it.
  local parts = {}
  for _, key in ipairs(pendingOrder) do
    table.insert(parts, U.shq(U.NOCTALIA) .. " msg config-set " .. U.shq(settingPath(key)) .. " " .. U.shq(pendingSettings[key].literal))
  end
  local preview = noctalia.state.get("opacity-preview")
  if type(preview) == "table" then
    -- Keep previewing until the reloaded layers read the written value.
    noctalia.state.set("opacity-preview", { value = preview.value, untilMs = noctalia.nowMs() + 5000 })
  end
  pendingSettings, pendingOrder = {}, {}
  U.run(table.concat(parts, " && "), function(out, code)
    if code ~= 0 or string.find(out, "^error") then
      noctalia.notifyError("Palette settings", U.trim(out))
    end
  end)
end

local function settingsCategory()
  return Catalog.cat("settings", "Settings", "settings", {
    {
      id = "commands-file",
      title = "Custom commands file",
      glyph = "file-code",
      kind = "text",
      placeholder = "~/.config/noctalia/command-palette.json",
      subtitle = "Created from the example the first time it is missing",
      get = function(cb)
        cb(cfg("commands_file") or "")
      end,
      set = function(v)
        v = U.trim(v)
        if v ~= "" then
          writeSetting("commands_file", U.tomlString(v), v)
        end
      end,
    },
    Catalog.tog("close-after-action", "Close after running an action", "door-exit", function(cb)
      cb(cfg("close_after_action") ~= false)
    end, function(v)
      writeSetting("close_after_action", v and "true" or "false", v == true)
    end, { subtitle = "Toggles, numbers and choices always keep the palette open" }),
    Catalog.num("max-results", "Maximum results", "list-numbers", function(cb)
      cb(cfg("max_results") or 80)
    end, function(v)
      writeSetting("max_results", tostring(math.floor(v)), math.floor(v))
    end, { min = 10, max = 400, step = 10, unit = "" }),
    Catalog.num("blackout-opacity", "Single monitor: blackout opacity", "contrast", function(cb)
      cb(math.floor((cfg("blackout_opacity") or 1.0) * 100 + 0.5))
    end, function(v)
      writeSetting("blackout_opacity", string.format("%.2f", v / 100), v / 100)
      -- Live preview on the blackout layers until the setting is written.
      noctalia.state.set("opacity-preview", { value = v / 100, untilMs = noctalia.nowMs() + 24 * 3600 * 1000 })
    end, { min = 30, max = 100, step = 5, unit = "%", subtitle = "Below 100 % the inactive monitors are only dimmed" }),
    Catalog.act("open-noctalia-settings", "Open in Noctalia settings", "external-link", function()
      noctalia.openSettings()
    end),
  }, { keywords = "settings einstellungen options preferences" })
end

local SINGLE_MONITOR = {
  get = function(cb)
    local s = noctalia.state.get("single")
    cb(type(s) == "table" and s.enabled == true)
  end,
  set = function(v)
    noctalia.state.set("cmd", { action = v and "single-on" or "single-off", nonce = noctalia.nowMs() })
  end,
}

-- Built once per panel runtime: the default catalog (closures only, no state).
local defaultsCache = nil
-- The runtime tree is reused while the commands file is unchanged (same decoded
-- table from the cache), so opening the palette allocates almost nothing; the
-- incremental GC otherwise bills that garbage to the next callbacks.
local builtFrom = nil

local function buildRoot()
  if not defaultsCache then
    local defaultsRoot = Catalog.build({ singleMonitor = SINGLE_MONITOR })
    local byKey, order = Tree.indexDefaults(defaultsRoot)
    defaultsCache = { root = defaultsRoot, byKey = byKey, order = order }
  end
  local defaults, order = defaultsCache.byKey, defaultsCache.order
  local file = cfg("commands_file") or "~/.config/noctalia/command-palette.json"
  local data, err = Tree.load(file, order, (noctalia.pluginDir() or "") .. "/commands.example.json")
  if root and data and builtFrom and builtFrom.data == data and builtFrom.file == file then
    return
  end
  builtFrom = data and { data = data, file = file } or nil
  customError = err
  root = Catalog.cat("root", "Command Palette", "command", data and Tree.buildRuntime(data, defaults) or defaultsCache.root.children)
  -- Fixed, outside the file: the palette's own management must always be reachable.
  table.insert(root.children, Catalog.cat("palette", "Command Palette", "command", {
    Manage.category({ file = file, defaults = defaults, order = order }),
    settingsCategory(),
  }, { keywords = "custom commands palette manage settings" }))
  if customError then
    table.insert(root.children, 1, Catalog.info("Commands file: " .. customError, file .. " · showing the defaults", "alert-triangle"))
  end
  assignUids(root, nil)
end

-- ── activation ──────────────────────────────────────────────────────────────

local function selectedEntry()
  local f = top()
  return items[f.sel]
end

local function startEdit(entry)
  local n = entry.node
  local v = values[entry.uid]
  local text = ""
  if n.kind == "number" then
    text = type(v) == "number" and tostring(v) or ""
  elseif n.kind == "text" and not n.password then
    text = v ~= nil and tostring(v) or ""
  end
  searchGen += 1
  -- orig: value before editing (number steps are applied live and reverted on close);
  -- origText: what the field started with (unchanged fields are not saved again).
  editing = { uid = entry.uid, entry = entry, text = text, gen = searchGen, orig = v, origText = text }
end

-- Enter, Up/Down/Tab and clicking elsewhere save the field. With onlyIfChanged an
-- untouched field is left without running its setter.
local function commitEdit(onlyIfChanged)
  local e = editing
  editing = nil
  searchGen += 1
  if not e then
    return
  end
  local n = e.entry.node
  if onlyIfChanged and e.text == e.origText then
    render()
    return
  end
  if n.kind == "number" then
    local v = tonumber(e.text)
    if v then
      v = math.max(n.min or v, math.min(n.max or v, v))
      setValue(e.entry, v)
      return
    end
  else
    setValue(e.entry, e.text)
    if n.password then
      values[e.uid] = ""
    end
    return
  end
  render()
end

local function optionIndex(entry, list)
  local cur = values[entry.uid]
  for i, o in ipairs(list) do
    if o.value == cur then
      return i
    end
  end
  return 0
end

local function openChoice(entry)
  local owner = entry
  local n = entry.node
  local virtual = {
    id = n.id .. "-options",
    title = n.title,
    glyph = n.glyph,
    kind = "category",
    load = function(cb)
      local function build(list)
        local out = {}
        for _, o in ipairs(list) do
          local isCur = o.value == values[owner.uid]
          table.insert(out, {
            id = "opt-" .. U.slug(tostring(o.value)),
            title = o.label or tostring(o.value),
            subtitle = (not n.hideOptionValues and o.label ~= o.value) and tostring(o.value) or nil,
            glyph = isCur and "check" or "point",
            kind = "action",
            close = false,
            run = function()
              local frame = top()
              setValue(owner, o.value)
              -- A setter may have re-routed the navigation (ctx.relocate); only leave
              -- the option list if it is still the current level.
              if top() == frame then
                pop()
              end
            end,
          })
        end
        cb(out)
      end
      loadOptions(owner, build)
    end,
  }
  assignUids(virtual, entry.uid)
  loaded[virtual._uid] = nil
  table.insert(stack, { node = virtual, sel = 1, query = "" })
  itemsDirty = true
  ensureLoaded(virtual, true)
  searchGen += 1
end

local function activate(entry)
  if not entry or isUnavailable(entry.uid, entry.node) then
    return
  end
  local n = entry.node
  if n.kind == "category" then
    pushEntry(entry)
  elseif n.kind == "action" then
    if n.confirm and confirmUid ~= entry.uid then
      confirmUid = entry.uid
      render()
      return
    end
    confirmUid = nil
    local closeAfter = n.close ~= false and cfg("close_after_action") ~= false
    local ctx = makeCtx(entry)
    if closeAfter then
      closePalette()
    end
    local ok, err = pcall(n.run, ctx)
    if not ok then
      noctalia.notifyError(n.title, tostring(err))
    end
    if closeAfter then
      return
    end
  elseif n.kind == "toggle" then
    setValue(entry, not (values[entry.uid] == true))
    return
  elseif n.kind == "number" or n.kind == "text" then
    startEdit(entry)
  elseif n.kind == "choice" then
    openChoice(entry)
  end
  render()
end

local function move(delta)
  local f = top()
  if #items == 0 then
    return
  end
  local s = f.sel + delta
  if math.abs(delta) == 1 then
    if s < 1 then
      s = #items
    elseif s > #items then
      s = 1
    end
  else
    s = math.max(1, math.min(#items, s))
  end
  f.sel = s
  confirmUid = nil
  render()
end

-- ── rendering ───────────────────────────────────────────────────────────────

local function valueText(entry)
  local n, v = entry.node, values[entry.uid]
  if n.kind == "number" then
    if v == false then
      return "n/a"
    end
    return v ~= nil and (tostring(v) .. (n.unit or "")) or "…"
  elseif n.kind == "choice" then
    if v == nil then
      return "…"
    end
    for _, o in ipairs(optionCache[entry.uid] or {}) do
      if o.value == v then
        return o.label or tostring(v)
      end
    end
    return tostring(v)
  elseif n.kind == "text" then
    if n.password then
      return ""
    end
    return v ~= nil and tostring(v) or "…"
  end
  return ""
end

-- One step of a number entry (arrow keys in the editor, or the < > buttons).
local function stepNumber(entry, dir)
  local n, uid = entry.node, entry.uid
  local e = (editing and editing.uid == uid) and editing or nil
  local cur = (e and tonumber(e.text)) or values[uid]
  if type(cur) ~= "number" then
    return
  end
  local step = n.step or 1
  local nv = math.max(n.min or -math.huge, math.min(n.max or math.huge, cur + dir * step))
  nv = math.floor(nv / step + 0.5) * step
  if nv ~= values[uid] then
    setValue(entry, nv)
  end
  if e then
    -- ui.input is uncontrolled: a fresh key re-seeds it with the new value.
    searchGen += 1
    e.text = tostring(nv)
    e.gen = searchGen
  end
  render()
end

local function stepButton(entry, dir, enabled)
  return ui.button({
    glyph = dir < 0 and "chevron-left" or "chevron-right",
    variant = "ghost",
    controlSize = "sm",
    enabled = enabled,
    onClick = function()
      stepNumber(entry, dir)
    end,
  })
end

-- Width of the number editor: enough for the longest value in range (incl. the
-- decimals the step needs), at most the former fixed width.
local function numberFieldWidth(n)
  local decimals = 0
  local step = tostring(n.step or 1)
  local frac = string.match(step, "%.(%d+)$")
  if frac then
    decimals = #frac
  end
  local function len(x)
    return #string.format("%." .. decimals .. "f", x)
  end
  local chars = math.max(len(n.min or 0), len(n.max or 100))
  return math.min(90, math.max(48, chars * 9 + 38))
end

-- Slider plus value. Viewing: "slider  value". Editing: "slider  < [field] >"; the
-- slider keeps showing where the value sits in the range.
local function numberControl(entry, selected)
  local n, uid = entry.node, entry.uid
  local v = values[uid]
  local known = type(v) == "number"
  local e = (editing and editing.uid == uid) and editing or nil
  local slider = ui.slider({
    key = "sl-" .. uid,
    min = n.min or 0,
    max = n.max or 100,
    step = n.step or 1,
    value = known and v or (n.min or 0),
    enabled = known,
    width = e and 110 or 150,
    controlSize = "sm",
    onChange = function(s)
      local nv = tonumber(s)
      if nv and nv ~= values[uid] then
        values[uid] = nv
        setAt[uid] = noctalia.nowMs()
        if editing and editing.uid == uid then
          -- Re-seed the (uncontrolled) field with the dragged value.
          searchGen += 1
          editing.text = tostring(nv)
          editing.gen = searchGen
        end
        render()
      end
    end,
    onDragEnd = function()
      local nv = values[uid]
      if nv ~= nil then
        setValue(entry, nv)
      end
    end,
  })
  if not e then
    return ui.row({ gap = 10, align = "center" }, {
      slider,
      ui.label({ text = valueText(entry), width = 52, textAlign = "end", fontWeight = "semibold", color = selected and "primary" or "on_surface" }),
    })
  end
  return ui.row({ gap = 6, align = "center" }, {
    slider,
    ui.row({ gap = 0, align = "center" }, {
      stepButton(entry, -1, known),
      ui.input({
        key = "edit-" .. e.gen,
        value = e.text,
        focus = true,
        width = numberFieldWidth(n),
        controlSize = "sm",
        onChange = function(t)
          if editing then
            editing.text = t
          end
        end,
      }),
      stepButton(entry, 1, known),
    }),
  })
end

local function rightSide(entry, selected)
  local n, uid = entry.node, entry.uid
  local muted = "on_surface_variant"
  if editing and editing.uid == uid and n.kind ~= "number" then
    return ui.input({
      key = "edit-" .. editing.gen,
      value = editing.text,
      placeholder = n.placeholder or "",
      password = n.password == true,
      focus = true,
      -- Text gets most of the row (commands are long).
      width = 400,
      controlSize = "sm",
      onChange = function(t)
        if editing then
          editing.text = t
        end
      end,
    })
  end
  if n.kind == "category" then
    return ui.glyph({ name = "chevron-right", size = 18, color = muted })
  elseif n.kind == "toggle" then
    local v = values[uid]
    return ui.toggle({
      key = "tg-" .. uid,
      checked = v == true,
      enabled = v ~= nil,
      onChange = function(s)
        setValue(entry, s == "true")
      end,
    })
  elseif n.kind == "number" then
    return numberControl(entry, selected)
  elseif n.kind == "choice" then
    return ui.row({ gap = 6, align = "center" }, {
      ui.glyph({ name = "chevron-left", size = 14, color = muted }),
      ui.label({ text = valueText(entry), maxWidth = 220, maxLines = 1, color = selected and "primary" or "on_surface" }),
      ui.glyph({ name = "chevron-right", size = 14, color = muted }),
    })
  elseif n.kind == "text" then
    return ui.row({ gap = 8, align = "center" }, {
      ui.label({ text = valueText(entry), maxWidth = 220, maxLines = 1, color = muted }),
      ui.glyph({ name = n.password and "key" or "pencil", size = 16, color = muted }),
    })
  elseif n.kind == "action" then
    if confirmUid == uid then
      return ui.label({ text = "Enter again to confirm", color = "error", fontWeight = "semibold" })
    end
    return ui.glyph({ name = "corner-down-left", size = 16, color = selected and "primary" or "#00000000" })
  end
  return ui.spacer({ width = 1 })
end

local function rowFor(i, entry, selected)
  local n = entry.node
  local unavailable = isUnavailable(entry.uid, n)
  local missing = missingTools(n)
  local subtitle = n.subtitle
  if missing then
    subtitle = "Requires " .. table.concat(missing, ", ") .. " (not installed)"
  elseif unavailable then
    subtitle = "Not available on this system"
  end
  if entry.path and entry.path ~= "" then
    subtitle = entry.path .. (subtitle and ("  ·  " .. subtitle) or "")
  end
  local textWidth = (editing and editing.uid == entry.uid and n.kind ~= "number") and 110 or 330
  local titleColor = (n.destructive and "error") or (n.kind == "info" and "on_surface_variant") or "on_surface"
  local textCol = {
    ui.label({ text = n.title or "?", fontSize = 14, fontWeight = selected and "semibold" or "medium", color = titleColor, maxLines = 1, maxWidth = textWidth }),
  }
  if subtitle and subtitle ~= "" then
    table.insert(textCol, ui.label({ text = subtitle, fontSize = 11, color = "on_surface_variant", maxLines = 1, maxWidth = textWidth }))
  end
  return ui.row({
    key = "row-" .. entry.uid,
    opacity = (unavailable or n.dimmed) and 0.45 or 1,
    gap = 12,
    align = "center",
    paddingH = 12,
    height = ROW_H - 4,
    radius = 10,
    fill = selected and "primary/0.14" or "#00000000",
    border = selected and "primary/0.45" or "#00000000",
    borderWidth = 1,
    onClick = function()
      -- A click anywhere outside the field ends editing and saves it (like Up/Down).
      -- On the edited row itself that is all it does.
      if editing then
        local same = editing.uid == entry.uid
        commitEdit(true)
        if same then
          top().sel = i
          render()
          return
        end
      end
      top().sel = i
      activate(entry)
    end,
  }, {
    ui.column({ width = 34, height = 34, radius = 9, align = "center", justify = "center", fill = selected and "primary/0.18" or "surface_container_high" }, {
      ui.glyph({ name = n.glyph or "point", size = 18, color = selected and "primary" or "on_surface_variant" }),
    }),
    ui.column({ gap = 1, flexGrow = 1, justify = "center" }, textCol),
    rightSide(entry, selected),
  })
end

local function breadcrumb()
  local parts = {}
  for i, f in ipairs(stack) do
    if i > 1 then
      table.insert(parts, f.node.title)
    end
  end
  if #parts == 0 then
    return "Command Palette"
  end
  return table.concat(parts, "  ›  ")
end

local function hint(key, text)
  return ui.row({ gap = 5, align = "center" }, {
    ui.row({ paddingH = 6, paddingV = 1, radius = 5, fill = "surface_container_high", border = "outline_variant", borderWidth = 1 }, {
      ui.label({ text = key, fontSize = 10, fontWeight = "semibold", color = "on_surface_variant" }),
    }),
    ui.label({ text = text, fontSize = 11, color = "on_surface_variant" }),
  })
end

function render()
  if pendingOpen ~= nil then
    return
  end
  renderQueued = false
  if not isOpen or not root then
    return
  end
  local t0 = noctalia.nowMs()
  computeItems()
  clampSel()
  local f = top()
  for _, e in ipairs(items) do
    if e.node.get then
      fetchValue(e, false)
    end
    if e.node.kind == "choice" and not optionCache[e.uid] then
      loadOptions(e, nil)
    end
  end

  local headerChildren = {}
  if #stack > 1 then
    table.insert(headerChildren, ui.button({
      glyph = "arrow-left",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Back (←)",
      onClick = function()
        pop()
        render()
      end,
    }))
  else
    table.insert(headerChildren, ui.glyph({ name = "command", size = 18, color = "primary" }))
  end
  table.insert(headerChildren, ui.label({ text = breadcrumb(), fontSize = 13, fontWeight = "semibold", color = "on_surface", maxLines = 1, maxWidth = 520, flexGrow = 1 }))
  table.insert(headerChildren, ui.button({
    glyph = "x",
    variant = "ghost",
    controlSize = "sm",
    tooltip = "Close",
    onClick = closePalette,
  }))

  local placeholder = #stack > 1 and ("Search in " .. f.node.title .. " …") or "Search settings and commands …"

  -- Only a window of rows around the selection is built (CPU budget).
  local first = math.max(1, math.min(f.sel - math.floor(WINDOW / 2), #items - WINDOW + 1))
  local last = math.min(#items, first + WINDOW - 1)
  local rows = {}
  for i = first, last do
    table.insert(rows, rowFor(i, items[i], i == f.sel))
  end
  if #rows == 0 then
    table.insert(rows, ui.column({ height = ROW_H * 2, align = "center", justify = "center", gap = 6 }, {
      ui.glyph({ name = "search-off", size = 26, color = "on_surface_variant" }),
      ui.label({ text = "Nothing found", color = "on_surface_variant" }),
    }))
  end
  local visibleRows = math.max(2, math.min(#items, MAX_ROWS))
  local sel = items[f.sel]

  local footer = {
    hint("↑↓", "select"),
    hint("⏎", sel and ((sel.node.kind == "category" or sel.node.kind == "choice") and "open" or (sel.node.kind == "action") and "run" or (sel.node.kind == "toggle") and "toggle" or "edit") or "open"),
    hint("←→", (editing and editing.entry.node.kind == "number") and "adjust" or "back / open"),
    hint("Esc", "close"),
    ui.spacer({ flexGrow = 1 }),
  }
  if hiddenCount > 0 then
    table.insert(footer, ui.label({ text = "+" .. hiddenCount .. " more", fontSize = 11, color = "on_surface_variant" }))
  else
    table.insert(footer, ui.label({ text = tostring(#items) .. " item(s)", fontSize = 11, color = "on_surface_variant" }))
  end

  panel.render(ui.column({ gap = 10 }, {
    ui.row({ gap = 8, align = "center", height = 32 }, headerChildren),
    ui.input({
      key = "search-" .. searchGen,
      value = f.query or "",
      placeholder = placeholder,
      focus = editing == nil,
      controlSize = "lg",
      onChange = function(text)
        local fr = top()
        if fr.query ~= text then
          fr.query = text
          itemsDirty = true
          fr.sel = 1
          confirmUid = nil
          requestRender()
        end
      end,
    }),
    -- A scroll sizes itself to its content in a content-height panel; the fixed-height
    -- column around it is what caps the list at MAX_ROWS.
    ui.column({ height = visibleRows * ROW_H + LIST_SLACK }, {
      ui.scroll({ flexGrow = 1, gap = 4, revealKey = sel and ("row-" .. sel.uid) or nil }, rows),
    }),
    ui.separator({}),
    ui.row({ gap = 14, align = "center" }, footer),
  }))
  local dt = noctalia.nowMs() - t0
  if dt > 6 then
    -- Wall clock: includes time the worker thread was descheduled, so this overstates
    -- the CPU time Noctalia's 12 ms budget actually meters.
    noctalia.log(string.format("render took %d ms (%d items)", dt, #items))
  end
end

-- ── keys ────────────────────────────────────────────────────────────────────

local REPEATABLE = { Up = true, Down = true, Left = true, Right = true, ["ctrl+n"] = true, ["ctrl+p"] = true, ["ctrl+j"] = true, ["ctrl+k"] = true, Tab = true, ["shift+ISO_Left_Tab"] = true, Page_Up = true, Page_Down = true }

-- Left/Right inside a number field: step the value live and show it in the field.
local function stepEdit(dir)
  stepNumber(editing.entry, dir)
end

local function handleKey(chord)
  if chord == "Return" or chord == "KP_Enter" then
    if editing then
      commitEdit()
    else
      activate(selectedEntry())
    end
    return
  end
  if editing then
    if chord == "Up" or chord == "Down" or chord == "Tab" or chord == "shift+ISO_Left_Tab" then
      commitEdit(true)
      move((chord == "Up" or chord == "shift+ISO_Left_Tab") and -1 or 1)
    elseif (chord == "Left" or chord == "Right") and editing.entry.node.kind == "number" then
      stepEdit(chord == "Left" and -1 or 1)
    end
    return -- other captured keys are swallowed while a field is edited
  end
  if chord == "Up" or chord == "ctrl+p" or chord == "ctrl+k" or chord == "shift+ISO_Left_Tab" then
    move(-1)
  elseif chord == "Down" or chord == "ctrl+n" or chord == "ctrl+j" or chord == "Tab" then
    move(1)
  elseif chord == "Page_Up" then
    move(-MAX_ROWS)
  elseif chord == "Page_Down" then
    move(MAX_ROWS)
  elseif chord == "Left" then
    -- Left always goes back one level.
    if pop() then
      render()
    end
  elseif chord == "Right" then
    -- Right opens categories and choice lists; it never changes a value.
    local e = selectedEntry()
    if e and (e.node.kind == "category" or e.node.kind == "choice") then
      activate(e)
    end
  elseif chord == "alt+Left" or chord == "alt+Up" then
    if not pop() then
      closePalette()
      return
    end
    render()
  elseif chord == "ctrl+r" then
    itemsDirty = true
    ensureLoaded(top().node, true)
    for _, e in ipairs(items) do
      fetchValue(e, true)
    end
    render()
  end
end

function onKey(chord, pressed)
  if pendingOpen ~= nil then
    return
  end
  if not pressed then
    if held and held.chord == chord then
      held = nil
    end
    return
  end
  handleKey(chord)
  if REPEATABLE[chord] then
    local now = noctalia.nowMs()
    held = { chord = chord, since = now, last = now }
    panel.setNeedsFrameTick(true)
  end
end

-- Host key repeat is filtered for captured chords; repeat them ourselves.
function onFrameTick(_dt)
  if not isOpen then
    panel.setNeedsFrameTick(false)
    return
  end
  if held then
    local now = noctalia.nowMs()
    if now - held.since >= REPEAT_DELAY and now - held.last >= REPEAT_RATE then
      held.last = now
      handleKey(held.chord)
    end
  end
  if pendingOpen ~= nil then
    local ctx = pendingOpen
    pendingOpen = nil
    finishOpen(ctx)
    return -- renderQueued is still set: search and draw on the next frames
  end
  if renderQueued then
    if itemsDirty then
      -- Searching and drawing each get their own frame (and CPU budget).
      computeItems()
    else
      render()
    end
  end
  if not held and not renderQueued then
    panel.setNeedsFrameTick(false)
  end
end

-- ── lifecycle ───────────────────────────────────────────────────────────────

local function openPath(path)
  -- "network/wifi-networks": descend by ids from the root.
  local node = root
  for part in string.gmatch(path, "[^/]+") do
    local found = nil
    for _, c in ipairs(childrenOf(node)) do
      if c.id == part and c.kind == "category" then
        found = c
        break
      end
    end
    if not found then
      return
    end
    pushNode(found)
    node = found
  end
end

-- Building the tree (file load, migration, auto-add) gets a frame of its own;
-- searching and drawing follow in the next frames (12 ms budget per callback).
finishOpen = function(context)
  toolCache = {}
  buildRoot()
  values = {}
  setAt = {}
  optionCache = {}
  resetToRoot()
  preload(root)
  if context and context ~= "" then
    openPath(context)
  end
  searchGen += 1
  lastRefresh = noctalia.nowMs()
end

function onOpen(context)
  isOpen = true
  closing = false
  held = nil
  pendingOpen = context or ""
  panel.setWantsSecondTicks(true)
  requestRender()
end

function onClose()
  isOpen = false
  held = nil
  renderQueued = false
  panel.setNeedsFrameTick(false)
  closing = false
  -- Closing (Escape, outside click, Super+P) while editing discards the edit: number
  -- steps were applied live, so the value from before editing is restored.
  local e = editing
  editing = nil
  if e and e.entry.node.kind == "number" and type(e.orig) == "number" and values[e.uid] ~= e.orig then
    values[e.uid] = e.orig
    pcall(e.entry.node.set, e.orig, makeCtx(e.entry))
  end
  flushSettings()
  -- Every close (Escape, Super+P, outside click, running an action) starts over.
  resetToRoot()
end

-- Automation / testing: noctalia msg plugin <id>:panel all key <chord>
-- (any chord from capture_keys, e.g. Down, Return, Left).
function onIpc(event, payload)
  if event == "key" and isOpen and pendingOpen == nil and payload then
    handleKey(U.trim(payload))
  end
end

-- Second ticks while open: re-read visible values now and then.
function update()
  if not isOpen or editing then
    return
  end
  local now = noctalia.nowMs()
  if now - lastRefresh >= REFRESH_MS then
    lastRefresh = now
    for _, e in ipairs(items) do
      if e.node.get and not (setAt[e.uid] and now - setAt[e.uid] < 2000) then
        fetchValue(e, true)
      end
    end
  end
end

noctalia.state.watch("single", function(s)
  if not root or type(s) ~= "table" then
    return
  end
  for _, e in ipairs(items) do
    if e.node.builtinKey == "display/single-monitor" then
      values[e.uid] = s.enabled == true
    end
  end
  requestRender()
end)
