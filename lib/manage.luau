--!nonstrict
-- "Manage custom commands": add, edit and delete entries of the custom commands
-- JSON file from inside the palette. Every list and editor is a dynamic category
-- that re-reads the file when it is opened, so the file stays the single source of
-- truth. Changes to the command tree itself apply the next time the palette opens.
--
-- Items are addressed by their index path in the file ({ 2 } = items[2],
-- { 2, 1 } = items[2].children[1]).

local U = require("./util.luau")

local M = {}

local TYPES = {
  { value = "action", label = "Action (run a command)" },
  { value = "toggle", label = "Toggle (on / off)" },
  { value = "number", label = "Number (slider)" },
  { value = "text", label = "Text (editable value)" },
  { value = "choice", label = "Choice (one of several options)" },
  { value = "category", label = "Category (contains other commands)" },
}

local TYPE_GLYPH = {
  action = "terminal-2",
  toggle = "toggle-right",
  number = "adjustments-horizontal",
  text = "forms",
  choice = "list",
  category = "folder",
}

-- Bumped on every structural change (add / delete / type change) so list rows get
-- fresh ids and the panel never shows cached values of a different item.
local generation = 0

-- ── file access ─────────────────────────────────────────────────────────────

local function readData(file)
  local path = noctalia.expandPath(file)
  if not noctalia.fileExists(path) then
    return { items = {} }, nil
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
    -- A bare array is accepted by the loader too; normalise it.
    data = { items = data }
  end
  return data, nil
end

local function writeData(file, data)
  local path = noctalia.expandPath(file)
  local dir = string.match(path, "^(.*)/[^/]*$")
  if dir then
    noctalia.mkdirAll(dir)
  end
  local text = noctalia.json.encode(data, true)
  if not text then
    noctalia.notifyError("Custom commands", "Could not encode JSON")
    return false
  end
  local ok, err = noctalia.writeFile(path, text .. "\n")
  if not ok then
    noctalia.notifyError("Custom commands", tostring(err))
  end
  return ok
end

-- Returns (list, index) for an item path, or the list itself for a list path.
local function resolveList(data, listPath)
  local list = data.items
  for _, idx in ipairs(listPath) do
    local item = list[idx]
    if type(item) ~= "table" then
      return nil
    end
    item.children = item.children or {}
    list = item.children
  end
  return list
end

local function withItem(file, listPath, index, fn, save)
  local data, err = readData(file)
  if not data then
    noctalia.notifyError("Custom commands", tostring(err))
    return nil
  end
  local list = resolveList(data, listPath)
  local item = list and list[index]
  if type(item) ~= "table" then
    return nil
  end
  local result = fn(item, list, data)
  if save then
    writeData(file, data)
  end
  return result
end

local function append(path, i)
  local p = table.clone(path)
  table.insert(p, i)
  return p
end

-- ── field editors ───────────────────────────────────────────────────────────

local function clean(v)
  if v == nil then
    return nil
  end
  v = U.trim(tostring(v))
  return v ~= "" and v or nil
end

-- Commands may be stored as argv arrays; they are edited as one string (JSON for
-- arrays, so nothing is lost) and saved back as a shell string unless the text is a
-- JSON array.
local function commandToText(v)
  if type(v) == "table" then
    return noctalia.json.encode(v) or ""
  end
  return v ~= nil and tostring(v) or ""
end

local function textToCommand(s)
  s = clean(s)
  if s and string.sub(s, 1, 1) == "[" then
    local arr = noctalia.json.decode(s)
    if type(arr) == "table" then
      return arr
    end
  end
  return s
end

local function fieldText(env, listPath, index, key, title, glyph, opts)
  opts = opts or {}
  return {
    id = "f-" .. key,
    title = title,
    glyph = glyph,
    kind = "text",
    subtitle = opts.subtitle,
    placeholder = opts.placeholder,
    get = function(cb)
      cb(withItem(env.file, listPath, index, function(item)
        local v = item[key]
        if opts.command then
          return commandToText(v)
        elseif type(v) == "table" then
          local parts = {}
          for _, o in ipairs(v) do
            table.insert(parts, type(o) == "table" and tostring(o.value) or tostring(o))
          end
          return table.concat(parts, ", ")
        end
        return v ~= nil and tostring(v) or ""
      end) or "")
    end,
    set = function(v, ctx)
      withItem(env.file, listPath, index, function(item)
        if opts.command then
          item[key] = textToCommand(v)
        elseif opts.number then
          item[key] = tonumber(clean(v) or "")
        elseif opts.list then
          local out = {}
          for part in string.gmatch(v or "", "[^,]+") do
            local p = clean(part)
            if p then
              table.insert(out, p)
            end
          end
          item[key] = #out > 0 and out or nil
        else
          item[key] = clean(v)
        end
        if opts.required and item[key] == nil then
          item[key] = "Untitled"
        end
      end, true)
      if opts.onChange then
        opts.onChange(ctx)
      end
    end,
  }
end

local function fieldToggle(env, listPath, index, key, title, glyph, opts)
  opts = opts or {}
  return {
    id = "f-" .. key,
    title = title,
    glyph = glyph,
    kind = "toggle",
    subtitle = opts.subtitle,
    get = function(cb)
      cb(withItem(env.file, listPath, index, function(item)
        local v = item[key]
        if opts.invert then
          return v == false
        end
        return v == true
      end) == true)
    end,
    set = function(v)
      withItem(env.file, listPath, index, function(item)
        if opts.invert then
          item[key] = (not v) and nil or false
        else
          item[key] = v and true or nil
        end
      end, true)
    end,
  }
end

local function fieldChoice(env, listPath, index, key, title, glyph, options, opts)
  opts = opts or {}
  return {
    id = "f-" .. key,
    title = title,
    glyph = glyph,
    kind = "choice",
    subtitle = opts.subtitle,
    options = options,
    get = function(cb)
      cb(withItem(env.file, listPath, index, function(item)
        local v = item[key]
        if v == nil then
          return opts.default or ""
        end
        return v
      end))
    end,
    set = function(v, ctx)
      withItem(env.file, listPath, index, function(item)
        if v == "" or v == opts.default and opts.dropDefault then
          item[key] = nil
        else
          item[key] = v
        end
      end, true)
      if opts.onChange then
        opts.onChange(ctx)
      end
    end,
  }
end

local function parentOptions(env)
  return function(cb)
    local out = { { value = "", label = "Top level" } }
    for _, c in ipairs(env.categories()) do
      table.insert(out, { value = c.path, label = c.label })
    end
    cb(out)
  end
end

-- ── moving between categories ───────────────────────────────────────────────

local function encodePath(path)
  return table.concat(path, "/")
end

local function decodePath(s)
  local path = {}
  for part in string.gmatch(s or "", "[^/]+") do
    table.insert(path, tonumber(part))
  end
  return path
end

local function isCategory(item)
  return type(item) == "table" and (item.type == "category" or (item.type == nil and item.children ~= nil))
end

-- Every custom category in the file as { path = {i, j, ...}, label = "Dev › Tools" }.
local function customCategories(list, path, label, out)
  for i, item in ipairs(list or {}) do
    if isCategory(item) then
      local p = append(path, i)
      local l = label and (label .. " › " .. tostring(item.title or "Untitled")) or tostring(item.title or "Untitled")
      table.insert(out, { path = p, label = l })
      customCategories(item.children, p, l, out)
    end
  end
  return out
end

-- True when `prefix` is `path` itself or one of its ancestors.
local function startsWith(path, prefix)
  if #prefix > #path then
    return false
  end
  for i = 1, #prefix do
    if path[i] ~= prefix[i] then
      return false
    end
  end
  return true
end

-- "Move to": the item's list path is its location ("" = top level).
local function fieldMove(env, listPath, index)
  local selfPath = append(listPath, index)
  return {
    id = "f-move",
    title = "Move to",
    glyph = "folder-symlink",
    kind = "choice",
    subtitle = "Top level or another custom category",
    hideOptionValues = true,
    options = function(cb)
      local data = readData(env.file)
      local out = { { value = "", label = "Top level" } }
      if data then
        for _, c in ipairs(customCategories(data.items, {}, nil, {})) do
          -- Not into itself or one of its own sub-categories.
          if not startsWith(c.path, selfPath) then
            table.insert(out, { value = encodePath(c.path), label = c.label })
          end
        end
      end
      cb(out)
    end,
    get = function(cb)
      cb(encodePath(listPath))
    end,
    set = function(v, ctx)
      local dest = decodePath(v)
      if encodePath(dest) == encodePath(listPath) then
        return
      end
      if startsWith(dest, selfPath) then
        noctalia.notifyError("Custom commands", "A category cannot be moved into itself")
        return
      end
      local data, err = readData(env.file)
      if not data then
        noctalia.notifyError("Custom commands", tostring(err))
        return
      end
      local src = resolveList(data, listPath)
      local item = src and src[index]
      -- Resolve the destination before removing: table references stay valid while
      -- indices after `index` in the source list shift.
      local destList = resolveList(data, dest)
      if type(item) ~= "table" or not destList then
        return
      end
      -- Label before removing: removal can shift the destination's index path.
      local where = "top level"
      for _, c in ipairs(customCategories(data.items, {}, nil, {})) do
        if encodePath(c.path) == encodePath(dest) then
          where = c.label
        end
      end
      table.remove(src, index)
      if #dest > 0 then
        item.parent = nil -- only top-level entries are placed into built-in categories
      end
      table.insert(destList, item)
      writeData(env.file, data)
      generation += 1
      noctalia.notify("Custom commands", tostring(item.title or "Command") .. " moved to " .. where)
      -- The editor's index path is stale now; leave it.
      ctx.back()
    end,
  }
end

-- ── lists and editors ───────────────────────────────────────────────────────

local buildList -- forward

local function buildEditor(env, listPath, index, item)
  local typ = item.type or (item.children and "category") or "action"
  local function rebuild(ctx)
    generation += 1
    if ctx then
      ctx.reload()
    end
  end
  local fields = {
    fieldText(env, listPath, index, "title", "Title", "heading", { required = true }),
    fieldChoice(env, listPath, index, "type", "Type", "category", TYPES, { default = "action", onChange = rebuild }),
    fieldMove(env, listPath, index),
  }
  if #listPath == 0 then
    table.insert(fields, fieldChoice(env, listPath, index, "parent", "Show in", "folder", parentOptions(env), {
      default = "",
      subtitle = "Category the command appears in",
    }))
  end
  table.insert(fields, fieldText(env, listPath, index, "subtitle", "Subtitle", "text-caption", { placeholder = "Second line under the title" }))
  table.insert(fields, fieldText(env, listPath, index, "glyph", "Icon", "icons", { placeholder = "Tabler icon name, e.g. terminal-2" }))
  table.insert(fields, fieldText(env, listPath, index, "keywords", "Search keywords", "search", { placeholder = "Extra words that find this command" }))

  local cmdHint = "Shell command, or a JSON array for argv"
  if typ == "action" then
    table.insert(fields, fieldText(env, listPath, index, "run", "Command", "terminal-2", { command = true, placeholder = cmdHint }))
    table.insert(fields, fieldText(env, listPath, index, "ipc", "Noctalia IPC", "plug", { placeholder = "Arguments for noctalia msg, e.g. wifi-toggle", subtitle = "Used instead of Command when set" }))
    table.insert(fields, fieldToggle(env, listPath, index, "confirm", "Ask for confirmation", "alert-triangle"))
    table.insert(fields, fieldToggle(env, listPath, index, "close", "Keep palette open", "pin", { invert = true }))
  elseif typ == "category" then
    table.insert(fields, {
      id = "children",
      title = "Commands in this category",
      glyph = "folders",
      kind = "category",
      load = function(cb)
        cb(buildList(env, append(listPath, index)))
      end,
    })
  else
    table.insert(fields, fieldText(env, listPath, index, "config", "Noctalia config path", "settings", {
      placeholder = "e.g. bar.default.position",
      subtitle = "Reads and writes this config value (instead of Get/Set)",
    }))
    table.insert(fields, fieldText(env, listPath, index, "get", "Get command", "download", { command = true, placeholder = "Prints the current value" }))
    if typ == "toggle" then
      local builtinOpts = { { value = "", label = "None (use the commands below)" } }
      for _, b in ipairs(env.builtins or {}) do
        table.insert(builtinOpts, b)
      end
      table.insert(fields, 3, fieldChoice(env, listPath, index, "builtin", "Built-in feature", "puzzle", builtinOpts, {
        default = "",
        subtitle = "Wire this toggle to a feature of the palette plugin",
      }))
      table.insert(fields, fieldText(env, listPath, index, "on", "On command", "toggle-right", { command = true, placeholder = cmdHint }))
      table.insert(fields, fieldText(env, listPath, index, "off", "Off command", "toggle-left", { command = true, placeholder = cmdHint }))
      table.insert(fields, fieldToggle(env, listPath, index, "get_exit", "State from exit code", "code", { subtitle = "On when the get command exits with 0" }))
    else
      table.insert(fields, fieldText(env, listPath, index, "set", "Set command", "upload", { command = true, placeholder = "Use {value} for the new value" }))
    end
    if typ == "number" then
      table.insert(fields, fieldText(env, listPath, index, "min", "Minimum", "arrow-bar-to-left", { number = true }))
      table.insert(fields, fieldText(env, listPath, index, "max", "Maximum", "arrow-bar-to-right", { number = true }))
      table.insert(fields, fieldText(env, listPath, index, "step", "Step", "stairs", { number = true }))
      table.insert(fields, fieldText(env, listPath, index, "unit", "Unit", "ruler", { placeholder = "e.g. % or  px" }))
    elseif typ == "text" then
      table.insert(fields, fieldText(env, listPath, index, "placeholder", "Placeholder", "forms"))
      table.insert(fields, fieldToggle(env, listPath, index, "password", "Hide input (password)", "key"))
    elseif typ == "choice" then
      table.insert(fields, fieldText(env, listPath, index, "options", "Options", "list", { list = true, placeholder = "Comma separated, e.g. low, medium, high" }))
      table.insert(fields, fieldText(env, listPath, index, "options_cmd", "Options command", "list-search", { command = true, placeholder = "Prints one option per line" }))
    end
  end

  table.insert(fields, {
    id = "delete",
    title = "Delete command",
    glyph = "trash",
    kind = "action",
    destructive = true,
    confirm = true,
    close = false,
    run = function(ctx)
      local data = readData(env.file)
      local list = data and resolveList(data, listPath)
      if list and list[index] then
        table.remove(list, index)
        writeData(env.file, data)
        generation += 1
      end
      ctx.back()
    end,
  })
  return fields
end

buildList = function(env, listPath)
  local nodes = {
    {
      id = "add-" .. generation,
      title = "Add command",
      glyph = "plus",
      kind = "text",
      placeholder = "Title of the new command",
      subtitle = "Type a title and press Enter, then open it to configure",
      get = function(cb)
        cb("")
      end,
      set = function(title, ctx)
        title = clean(title)
        if not title then
          return
        end
        local data, err = readData(env.file)
        if not data then
          noctalia.notifyError("Custom commands", tostring(err))
          return
        end
        local list = resolveList(data, listPath)
        if not list then
          return
        end
        table.insert(list, { title = title, type = "action", glyph = "terminal-2" })
        writeData(env.file, data)
        generation += 1
        ctx.reload()
      end,
    },
  }
  local data, err = readData(env.file)
  if not data then
    table.insert(nodes, { id = "error", title = "Cannot read custom commands", subtitle = tostring(err), glyph = "alert-triangle", kind = "info" })
    return nodes
  end
  local list = resolveList(data, listPath) or {}
  for i, item in ipairs(list) do
    if type(item) == "table" then
      local typ = item.type or (item.children and "category") or "action"
      local where = (#listPath == 0 and item.parent and item.parent ~= "") and (" · in " .. item.parent) or ""
      table.insert(nodes, {
        id = "item-" .. generation .. "-" .. i,
        title = tostring(item.title or "Untitled"),
        subtitle = typ .. where,
        glyph = item.glyph or TYPE_GLYPH[typ] or "point",
        kind = "category",
        load = function(cb)
          local fresh = withItem(env.file, listPath, i, function(it)
            return buildEditor(env, listPath, i, it)
          end)
          cb(fresh or { { id = "gone", title = "This command no longer exists", glyph = "alert-triangle", kind = "info" } })
        end,
      })
    end
  end
  if #list == 0 then
    table.insert(nodes, { id = "empty", title = "No custom commands yet", glyph = "info-circle", kind = "info" })
  end
  return nodes
end

-- env = { file = "<path>", categories = function() -> { { path, label } },
--         builtins = { { value, label } } }
function M.category(env)
  return {
    id = "manage-commands",
    title = "Manage custom commands",
    glyph = "list-details",
    kind = "category",
    keywords = "add edit delete remove custom command hinzufügen bearbeiten löschen",
    subtitle = "Changes to the command tree apply when the palette opens next",
    deepSearch = false,
    load = function(cb)
      cb(buildList(env, {}))
    end,
  }
end

return M
