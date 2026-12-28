--!nonstrict
-- Runtime nodes for custom (non built-in) entries of the commands file.
-- The file format and the tree around these entries are handled by tree.luau.
--
-- Entry fields:
--   "title", "type": "action|toggle|number|text|choice", "id", "subtitle", "glyph", "keywords",
--   "run": "shell" | ["argv", ...], "ipc": "noctalia msg args", "confirm", "close",
--   "config": "dotted.path", "get": "shell", "set": "shell with {value}" | ["argv", "{value}"],
--   "on" / "off" (toggle), "get_exit" (toggle), "min", "max", "step", "unit" (number),
--   "options": [...] / "options_cmd" (choice), "password", "placeholder" (text)

local U = require("./util.luau")
local C = require("./catalog.luau")

local M = {}

local DEFAULT_GLYPH = {
  action = "terminal-2",
  toggle = "toggle-right",
  number = "adjustments-horizontal",
  text = "forms",
  choice = "list",
  category = "folder",
}

local function subst(cmd, value)
  if type(cmd) == "table" then
    local argv = {}
    for _, a in ipairs(cmd) do
      local s = string.gsub(tostring(a), "{value}", function()
        return tostring(value)
      end)
      table.insert(argv, s)
    end
    return argv
  end
  return (string.gsub(tostring(cmd), "{value}", function()
    return U.shq(value)
  end))
end

local function runCmd(cmd, value, label)
  if cmd == nil then
    return
  end
  U.run(subst(cmd, value), function(out, code, r)
    if code ~= 0 then
      noctalia.notifyError(label or "Command failed", U.trim((r.stderr ~= "" and r.stderr) or out))
    end
  end, 60000)
end

local function ipcWords(s)
  local argv = {}
  for w in string.gmatch(s, "%S+") do
    table.insert(argv, w)
  end
  return argv
end

local function getter(spec, kind)
  if spec.config then
    return function(cb)
      local v = noctalia.getSetting(spec.config)
      if kind == "toggle" then
        cb(U.truthy(v))
      elseif kind == "number" then
        cb(tonumber(v))
      else
        cb(v ~= nil and tostring(v) or "")
      end
    end
  end
  if spec.get then
    return function(cb)
      U.run(subst(spec.get, ""), function(out, code)
        local s = U.trim(out)
        if kind == "toggle" then
          if spec.get_exit then
            cb(code == 0)
          else
            cb(U.truthy(s))
          end
        elseif kind == "number" then
          cb(tonumber(string.match(s, "-?[%d%.]+") or ""))
        else
          cb(s)
        end
      end)
    end
  end
  return nil
end

local function setter(spec, kind)
  if spec.config then
    local typ = kind == "toggle" and "bool" or kind == "number" and "number" or "string"
    return C.configSet(spec.config, typ)
  end
  return function(v)
    if kind == "toggle" and (spec.on or spec.off) then
      runCmd(v and spec.on or spec.off, "", spec.title)
    elseif spec.set then
      local value = v
      if kind == "toggle" then
        value = v and (spec.on_value or "on") or (spec.off_value or "off")
      end
      runCmd(spec.set, value, spec.title)
    end
  end
end

local function options(spec)
  if spec.options then
    local out = {}
    for _, o in ipairs(spec.options) do
      if type(o) == "table" then
        table.insert(out, { value = o.value, label = o.label or tostring(o.value) })
      else
        table.insert(out, { value = o, label = tostring(o) })
      end
    end
    return out
  end
  if spec.options_cmd then
    return function(cb)
      U.run(subst(spec.options_cmd, ""), function(out)
        local res = {}
        for _, l in ipairs(U.lines(out)) do
          l = U.trim(l)
          if l ~= "" then
            table.insert(res, { value = l, label = l })
          end
        end
        cb(res)
      end)
    end
  end
  return {}
end

-- "requires": ["docker"] or "docker, jq" -> { "docker", "jq" } (nil when empty).
function M.requiresList(v)
  local out = {}
  if type(v) == "table" then
    for _, t in ipairs(v) do
      if type(t) == "string" and U.trim(t) ~= "" then
        table.insert(out, U.trim(t))
      end
    end
  elseif type(v) == "string" then
    for t in string.gmatch(v, "[^,%s]+") do
      table.insert(out, t)
    end
  end
  return #out > 0 and out or nil
end

local function toNode(spec)
  if type(spec) ~= "table" or type(spec.title) ~= "string" then
    return nil
  end
  local kind = spec.type or (spec.children and "category") or "action"
  local node = {
    id = spec.id or U.slug(spec.title),
    title = spec.title,
    subtitle = spec.subtitle,
    glyph = spec.glyph or DEFAULT_GLYPH[kind] or "point",
    keywords = spec.keywords,
    kind = kind,
    confirm = spec.confirm == true,
    close = spec.close,
    destructive = spec.destructive == true,
    custom = true,
    min = spec.min,
    max = spec.max,
    step = spec.step,
    unit = spec.unit,
    password = spec.password == true,
    placeholder = spec.placeholder,
    requires = M.requiresList(spec.requires),
  }
  if kind == "category" then
    node.children = {}
    for _, c in ipairs(spec.children or {}) do
      local n = toNode(c)
      if n then
        table.insert(node.children, n)
      end
    end
  elseif kind == "action" then
    node.run = function()
      if spec.ipc then
        local argv = ipcWords(spec.ipc)
        table.insert(argv, 1, "msg")
        table.insert(argv, 1, U.NOCTALIA)
        if node.close == false then
          U.run(argv)
        else
          U.runDelayed(argv, 280)
        end
      elseif spec.run then
        runCmd(spec.run, "", spec.title)
      end
    end
  elseif kind == "toggle" or kind == "number" or kind == "text" or kind == "choice" then
    node.get = getter(spec, kind)
    node.set = setter(spec, kind)
    if kind == "number" then
      node.min = spec.min or 0
      node.max = spec.max or 100
      node.step = spec.step or 1
      node.unit = spec.unit or ""
    elseif kind == "choice" then
      node.options = options(spec)
    end
  else
    return nil
  end
  return node
end

M.toNode = toNode

return M
