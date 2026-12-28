--!nonstrict
-- The command tree lives in the commands JSON file (format version 2):
--
-- {
--   "version": 2,
--   "items": [
--     { "builtin": "network", "children": [ { "builtin": "network/wifi" }, ... ] },
--     { "id": "reboot-windows", "title": "Reboot to Windows", "type": "action", "run": "..." },
--     ...
--   ],
--   "removed": [ "media/media-stop" ]   -- built-ins the user deleted; not re-added
-- }
--
-- Built-in entries reference the default tree from catalog.luau by key (id path) and
-- only store what the user overrides (title, subtitle, glyph, keywords, enabled,
-- position). Built-ins missing from the file are auto-added at their default place,
-- so new plugin versions bring their new commands along.
--
-- Older files (custom items with "parent": "<category path>") are migrated on load.

local U = require("./util.luau")
local Custom = require("./custom.luau")

local M = {}

M.VERSION = 2
M.OVERRIDABLE = { "title", "subtitle", "glyph", "keywords" }

local LEGACY_BUILTINS = { ["single-monitor"] = "display/single-monitor" }

-- ── defaults ────────────────────────────────────────────────────────────────

-- byKey: key -> default node; order: depth-first { key, parent, prev } for auto-adding.
function M.indexDefaults(root)
  local byKey, order = {}, {}
  local function walk(node, parentKey)
    local prev = nil
    for _, c in ipairs(node.children or {}) do
      local key = parentKey and (parentKey .. "/" .. c.id) or c.id
      byKey[key] = c
      table.insert(order, { key = key, parent = parentKey, prev = prev })
      prev = key
      walk(c, key)
    end
  end
  walk(root, nil)
  return byKey, order
end

-- ── spec helpers (shared with manage.luau) ──────────────────────────────────

function M.specId(spec)
  return spec.id or spec.builtin
end

function M.kindOf(spec, defaults)
  if spec.builtin then
    local d = defaults[spec.builtin]
    return d and d.kind or "info"
  end
  return spec.type or (spec.children and "category") or "action"
end

function M.isCategory(spec, defaults)
  return M.kindOf(spec, defaults) == "category"
end

-- Effective value of an overridable field (override, else the built-in default).
function M.field(spec, key, defaults)
  if spec[key] ~= nil then
    return spec[key]
  end
  if spec.builtin and defaults[spec.builtin] then
    return defaults[spec.builtin][key]
  end
  return nil
end

function M.walk(list, fn, parent)
  for i, item in ipairs(list or {}) do
    if type(item) == "table" then
      if fn(item, list, i, parent) == false then
        return false
      end
      if M.walk(item.children, fn, item) == false then
        return false
      end
    end
  end
  return true
end

-- Returns item, list, index, parent for an id (custom id or built-in key).
function M.find(items, id)
  local found = nil
  M.walk(items, function(item, list, i, parent)
    if M.specId(item) == id then
      found = { item, list, i, parent }
      return false
    end
  end)
  if found then
    return found[1], found[2], found[3], found[4]
  end
  return nil
end

function M.findBuiltin(items, key)
  local found = nil
  M.walk(items, function(item)
    if item.builtin == key then
      found = item
      return false
    end
  end)
  return found
end

-- Ancestors of an item, outermost first.
function M.ancestors(items, id)
  local chain = nil
  local function search(list, acc)
    for _, item in ipairs(list or {}) do
      if type(item) == "table" then
        if M.specId(item) == id then
          chain = table.clone(acc)
          return true
        end
        table.insert(acc, item)
        if search(item.children, acc) then
          return true
        end
        table.remove(acc)
      end
    end
    return false
  end
  search(items, {})
  return chain
end

function M.newId(items, title)
  local base = U.slug(title or "command")
  if base == "" then
    base = "command"
  end
  local id, n = base, 1
  while M.find(items, id) do
    n += 1
    id = base .. "-" .. n
  end
  return id
end

-- ── file I/O ────────────────────────────────────────────────────────────────

function M.read(file)
  local path = noctalia.expandPath(file)
  if not noctalia.fileExists(path) then
    return { version = M.VERSION, items = {}, removed = {} }, nil, false
  end
  local raw, err = noctalia.readFile(path)
  if not raw then
    return nil, err
  end
  local data, derr = noctalia.json.decode(raw)
  if type(data) ~= "table" then
    return nil, "invalid JSON: " .. tostring(derr)
  end
  if data.items == nil then
    data = { items = data } -- bare array (very old format)
  end
  data.items = data.items or {}
  data.removed = data.removed or {}
  return data, nil, true
end

-- Read-only access for getters and lists: decoded once per file version. Callers
-- must not modify the result (use M.read for changes). Invalidated by M.write and by
-- external edits (mtime / size).
local cache = nil

function M.peek(file)
  local path = noctalia.expandPath(file)
  local info = noctalia.fileInfo(path)
  if cache and cache.path == path and info and cache.mtime == info.mtime and cache.size == info.size then
    return cache.data, nil
  end
  local data, err = M.read(file)
  if data and info then
    cache = { path = path, mtime = info.mtime, size = info.size, data = data }
  end
  return data, err
end

function M.write(file, data)
  cache = nil
  local path = noctalia.expandPath(file)
  local dir = string.match(path, "^(.*)/[^/]*$")
  if dir then
    noctalia.mkdirAll(dir)
  end
  data.version = M.VERSION
  local text = noctalia.json.encode(data, true)
  if not text then
    noctalia.notifyError("Custom commands", "Could not encode JSON")
    return false
  end
  local ok, err = noctalia.writeFile(path, text .. "\n")
  if not ok then
    noctalia.notifyError("Custom commands", tostring(err))
    return ok
  end
  -- What was just written is the current state: keep it instead of re-parsing.
  local info = noctalia.fileInfo(path)
  if info then
    cache = { path = path, mtime = info.mtime, size = info.size, data = data }
  end
  return ok
end

-- ── load: seed, migrate, auto-add ───────────────────────────────────────────

-- Insert built-ins missing from the file. Returns true when something was added.
-- Uses one index of the file's built-in entries (a tree walk per built-in would blow
-- the 12 ms callback budget with ~130 built-ins).
function M.sync(data, order)
  local removed = {}
  for _, k in ipairs(data.removed or {}) do
    removed[k] = true
  end
  local present = {}
  M.walk(data.items, function(item)
    if item.builtin then
      present[item.builtin] = item
    end
  end)
  local changed = false
  for _, o in ipairs(order) do
    if not removed[o.key] and not present[o.key] then
      local list = nil
      if o.parent == nil then
        list = data.items
      else
        local p = present[o.parent]
        if p then
          p.children = p.children or {}
          list = p.children
        end
      end
      -- No list: the parent was removed by the user, so its children stay out too.
      if list then
        local pos = 1
        if o.prev then
          pos = #list + 1
          for i, item in ipairs(list) do
            if item.builtin == o.prev then
              pos = i + 1
              break
            end
          end
        end
        local entry = { builtin = o.key }
        table.insert(list, pos, entry)
        present[o.key] = entry
        changed = true
      end
    end
  end
  return changed
end

local function migrate(data)
  local changed = false
  -- Legacy builtin names and fields.
  M.walk(data.items, function(item)
    if item.builtin and LEGACY_BUILTINS[item.builtin] then
      item.builtin = LEGACY_BUILTINS[item.builtin]
      -- The old entry carried copies of the defaults; let the built-in provide them.
      for _, k in ipairs({ "type", "id", "title", "subtitle", "glyph", "keywords" }) do
        item[k] = nil
      end
      changed = true
    end
  end)
  -- Every custom entry gets a unique, stable id.
  local seen = {}
  M.walk(data.items, function(item)
    if not item.builtin then
      local id = item.id
      if not id or id == "" or seen[id] then
        local base = U.slug(item.title or "command")
        if base == "" then
          base = "command"
        end
        local n = 1
        id = base
        while seen[id] do
          n += 1
          id = base .. "-" .. n
        end
        item.id = id
        changed = true
      end
      seen[id] = true
    end
  end)
  return changed
end

-- Top-level custom items with "parent" (older format, or the example file) are moved
-- into the category with that built-in key or custom id.
local function placeParents(data)
  local changed = false
  local keep, move = {}, {}
  for _, item in ipairs(data.items) do
    if type(item) == "table" and type(item.parent) == "string" and item.parent ~= "" then
      table.insert(move, item)
    else
      table.insert(keep, item)
    end
  end
  if #move == 0 then
    return false
  end
  data.items = keep
  for _, item in ipairs(move) do
    local target = M.findBuiltin(data.items, item.parent) or M.find(data.items, item.parent)
    item.parent = nil
    if target then
      target.children = target.children or {}
      table.insert(target.children, item)
    else
      table.insert(data.items, item)
    end
    changed = true
  end
  return changed
end

-- Reads the file (seeding it from `examplePath` when missing), migrates it, auto-adds
-- built-ins and writes it back when anything changed. Returns data or (nil, err).
function M.load(file, order, examplePath)
  local existed = noctalia.fileExists(noctalia.expandPath(file))
  local data, err
  if existed then
    -- Unchanged file: the cached decode (same table as last time) is reused. Any
    -- change made below is written right away, which refreshes the cache.
    data, err = M.peek(file)
  else
    data, err = M.read(file)
  end
  if not data then
    return nil, err
  end
  local changed = not existed
  if not existed and examplePath then
    local raw = noctalia.readFile(examplePath)
    local example = raw and noctalia.json.decode(raw)
    if type(example) == "table" then
      data.items = example.items or {}
    end
  end
  if migrate(data) then
    changed = true
  end
  if M.sync(data, order) then
    changed = true
  end
  if placeParents(data) then
    changed = true
  end
  if data.version ~= M.VERSION then
    changed = true
  end
  if changed then
    M.write(file, data)
  end
  return data, nil
end

-- ── runtime tree ────────────────────────────────────────────────────────────

local function hasContent(node)
  return node.load ~= nil or node.actions ~= nil or (node.children and #node.children > 0)
end

local convert

local function convertList(list, defaults)
  local out = {}
  for _, spec in ipairs(list or {}) do
    if type(spec) == "table" then
      local node = convert(spec, defaults)
      if node then
        table.insert(out, node)
      end
    end
  end
  return out
end

convert = function(spec, defaults)
  if spec.enabled == false then
    return nil
  end
  local node
  if spec.builtin then
    local d = defaults[spec.builtin]
    if not d then
      return nil -- built-in no longer exists in this plugin version
    end
    node = table.clone(d)
    node._actions = nil
    node._search = nil
    node.builtinKey = spec.builtin
    for _, k in ipairs(M.OVERRIDABLE) do
      if spec[k] ~= nil then
        node[k] = spec[k]
      end
    end
    node.children = d.kind == "category" and convertList(spec.children, defaults) or nil
  else
    local kind = spec.type or (spec.children and "category") or "action"
    if kind == "category" then
      node = {
        id = spec.id,
        title = spec.title or "Untitled",
        subtitle = spec.subtitle,
        glyph = spec.glyph or "folder",
        keywords = spec.keywords,
        kind = "category",
        requires = Custom.requiresList(spec.requires),
        children = convertList(spec.children, defaults),
      }
    else
      node = Custom.toNode(spec)
      if not node then
        return nil
      end
      node.id = spec.id or node.id
    end
  end
  -- Categories without anything to show (empty, or everything disabled) are hidden.
  if node.kind == "category" and not hasContent(node) then
    return nil
  end
  return node
end

function M.buildRuntime(data, defaults)
  return convertList(data.items, defaults)
end

return M
