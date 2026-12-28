--!nonstrict
-- "Manage commands": the whole command tree of the commands file - built-in and
-- custom entries - as an editable tree. Every list and editor is a dynamic category
-- that re-reads the file when opened, so the file stays the single source of truth.
-- Entries are addressed by their stable id (custom id or built-in key), never by
-- position, so moving or deleting siblings cannot make an editor point elsewhere.
--
-- Navigation inside Manage: list -> entry editor -> "Sub commands" (categories) -> list ...

local U = require("./util.luau")
local Tree = require("./tree.luau")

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

local function nodeId(specId)
  return "item-" .. string.gsub(specId, "[/%s]", ".")
end

-- Node ids from the Manage list down to an entry's editor, for ctx.relocate().
function M.managePath(items, id)
  local ids = {}
  for _, a in ipairs(Tree.ancestors(items, id) or {}) do
    table.insert(ids, nodeId(Tree.specId(a)))
    table.insert(ids, "children")
  end
  table.insert(ids, nodeId(id))
  return ids
end

-- ── file access ─────────────────────────────────────────────────────────────

local function report(err)
  noctalia.notifyError("Commands", tostring(err))
end

-- fn(item, list, index, parent, data); returns fn's result. save writes the file.
local function withItem(env, id, fn, save)
  local data, err
  if save then
    data, err = Tree.read(env.file)
  else
    data, err = Tree.peek(env.file) -- read-only: cached
  end
  if not data then
    report(err)
    return nil
  end
  local item, list, index, parent = Tree.find(data.items, id)
  if not item then
    return nil
  end
  local result = fn(item, list, index, parent, data)
  if save then
    Tree.write(env.file, data)
  end
  return result
end

local function clean(v)
  if v == nil then
    return nil
  end
  v = U.trim(tostring(v))
  return v ~= "" and v or nil
end

local function markRemoved(data, item, defaults)
  data.removed = data.removed or {}
  Tree.walk({ item }, function(it)
    if it.builtin and defaults[it.builtin] then
      table.insert(data.removed, it.builtin)
    end
  end)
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

-- ── field editors ───────────────────────────────────────────────────────────

-- Overridable display field: for built-ins an empty value (or the default) means
-- "use the default", so plugin updates keep reaching untouched fields.
local function fieldDisplay(env, id, key, title, glyph, opts)
  opts = opts or {}
  return {
    id = "f-" .. key,
    title = title,
    glyph = glyph,
    kind = "text",
    subtitle = opts.subtitle,
    placeholder = opts.placeholder,
    get = function(cb)
      cb(withItem(env, id, function(item)
        local v = Tree.field(item, key, env.defaults)
        return v ~= nil and tostring(v) or ""
      end) or "")
    end,
    set = function(v)
      withItem(env, id, function(item)
        v = clean(v)
        local default = item.builtin and env.defaults[item.builtin] and env.defaults[item.builtin][key]
        if item.builtin and (v == nil or v == default) then
          item[key] = nil
        elseif key == "title" and v == nil then
          item[key] = "Untitled"
        else
          item[key] = v
        end
      end, true)
    end,
  }
end

local function fieldText(env, id, key, title, glyph, opts)
  opts = opts or {}
  return {
    id = "f-" .. key,
    title = title,
    glyph = glyph,
    kind = "text",
    subtitle = opts.subtitle,
    placeholder = opts.placeholder,
    get = function(cb)
      cb(withItem(env, id, function(item)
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
    set = function(v)
      withItem(env, id, function(item)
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
      end, true)
    end,
  }
end

local function fieldToggle(env, id, key, title, glyph, opts)
  opts = opts or {}
  return {
    id = "f-" .. key,
    title = title,
    glyph = glyph,
    kind = "toggle",
    subtitle = opts.subtitle,
    get = function(cb)
      cb(withItem(env, id, function(item)
        local v = item[key]
        if opts.defaultOn then
          return v ~= false
        elseif opts.invert then
          return v == false
        end
        return v == true
      end) == true)
    end,
    set = function(v)
      withItem(env, id, function(item)
        -- Explicit branches: `x and false or nil` is always nil in Lua.
        if opts.defaultOn then
          -- Stored only when off (e.g. "enabled": false).
          if v then
            item[key] = nil
          else
            item[key] = false
          end
        elseif opts.invert then
          -- On means the key is false (e.g. "Keep palette open" -> "close": false).
          if v then
            item[key] = false
          else
            item[key] = nil
          end
        else
          if v then
            item[key] = true
          else
            item[key] = nil
          end
        end
      end, true)
    end,
  }
end

local function fieldChoice(env, id, key, title, glyph, options, opts)
  opts = opts or {}
  return {
    id = "f-" .. key,
    title = title,
    glyph = glyph,
    kind = "choice",
    subtitle = opts.subtitle,
    options = options,
    hideOptionValues = opts.hideOptionValues,
    get = function(cb)
      cb(withItem(env, id, function(item)
        local v = item[key]
        if v == nil then
          return opts.default or ""
        end
        return v
      end))
    end,
    set = function(v, ctx)
      withItem(env, id, function(item)
        item[key] = (v ~= "" and v ~= opts.default) and v or nil
      end, true)
      if opts.onChange then
        opts.onChange(ctx)
      end
    end,
  }
end

-- "Category": where a (non-category) entry lives. Moving re-routes the open
-- navigation path to the entry's new place.
local function categoryLabel(items, spec, defaults)
  local parts = {}
  for _, a in ipairs(Tree.ancestors(items, Tree.specId(spec)) or {}) do
    table.insert(parts, tostring(Tree.field(a, "title", defaults) or "?"))
  end
  table.insert(parts, tostring(Tree.field(spec, "title", defaults) or "?"))
  return table.concat(parts, " › ")
end

local function fieldCategory(env, id)
  return {
    id = "f-category",
    title = "Category",
    glyph = "folder-symlink",
    kind = "choice",
    subtitle = "Where this command appears",
    hideOptionValues = true,
    options = function(cb)
      local data = Tree.peek(env.file)
      local out = { { value = "", label = "Top level" } }
      if data then
        Tree.walk(data.items, function(item)
          if Tree.isCategory(item, env.defaults) then
            table.insert(out, { value = Tree.specId(item), label = categoryLabel(data.items, item, env.defaults) })
          end
        end)
      end
      cb(out)
    end,
    get = function(cb)
      cb(withItem(env, id, function(_item, _list, _index, parent)
        return parent and Tree.specId(parent) or ""
      end) or "")
    end,
    set = function(v, ctx)
      local data, err = Tree.read(env.file)
      if not data then
        report(err)
        return
      end
      local item, list, index, parent = Tree.find(data.items, id)
      if not item then
        return
      end
      if (parent and Tree.specId(parent) or "") == v then
        return
      end
      local dest = data.items
      if v ~= "" then
        local target = Tree.find(data.items, v)
        if not target or not Tree.isCategory(target, env.defaults) then
          return
        end
        target.children = target.children or {}
        dest = target.children
      end
      table.remove(list, index)
      table.insert(dest, item)
      Tree.write(env.file, data)
      -- Silently continue at the entry's new place: Manage › <new path> › <entry>.
      ctx.relocate(M.managePath(data.items, id))
    end,
  }
end

-- ── lists and editors ───────────────────────────────────────────────────────

local buildList -- forward

local function buildEditor(env, id, item)
  local d = item.builtin and env.defaults[item.builtin]
  local kind = Tree.kindOf(item, env.defaults)
  local isCat = kind == "category"
  local fields = {
    fieldDisplay(env, id, "title", "Title", "heading", d and { subtitle = "Default: " .. tostring(d.title) } or nil),
    fieldToggle(env, id, "enabled", "Enabled", "eye", {
      defaultOn = true,
      subtitle = isCat and "Disabled categories are hidden with everything in them" or "Disabled commands are hidden in the palette",
    }),
  }
  if not isCat then
    table.insert(fields, fieldCategory(env, id))
  end
  if not item.builtin then
    table.insert(fields, fieldChoice(env, id, "type", "Type", "category", TYPES, {
      default = "action",
      onChange = function(ctx)
        ctx.reload()
      end,
    }))
  end
  table.insert(fields, fieldDisplay(env, id, "subtitle", "Subtitle", "text-caption", { placeholder = "Second line under the title" }))
  table.insert(fields, fieldDisplay(env, id, "glyph", "Icon", "icons", { placeholder = "Tabler icon name, e.g. terminal-2" }))
  table.insert(fields, fieldDisplay(env, id, "keywords", "Search keywords", "search", { placeholder = "Extra words that find this command" }))
  if not item.builtin then
    table.insert(fields, fieldText(env, id, "requires", "Requires", "package", {
      list = true,
      placeholder = "Commands it needs, e.g. docker, jq",
      subtitle = "Greyed out in the palette when one of them is not installed",
    }))
  end

  if isCat then
    table.insert(fields, {
      id = "children",
      title = "Sub commands",
      glyph = "folders",
      kind = "category",
      load = function(cb)
        cb(buildList(env, id))
      end,
    })
  end

  if item.builtin then
    table.insert(fields, {
      id = "builtin-info",
      title = "Built-in " .. (isCat and "category" or "command"),
      subtitle = item.builtin .. " · behaviour provided by the plugin",
      glyph = "puzzle",
      kind = "info",
    })
    table.insert(fields, {
      id = "detach",
      title = "Replace with custom " .. (isCat and "category" or "command"),
      subtitle = "Keeps title, icon and place; you define what it does",
      glyph = "git-fork",
      kind = "action",
      confirm = true,
      close = false,
      run = function(ctx)
        local data, err = Tree.read(env.file)
        if not data then
          report(err)
          return
        end
        local it = Tree.find(data.items, id)
        if not it then
          return
        end
        local key = it.builtin
        markRemoved(data, { builtin = key }, env.defaults)
        local def = env.defaults[key] or {}
        it.builtin = nil
        it.title = it.title or def.title
        it.glyph = it.glyph or def.glyph
        it.type = isCat and "category" or "action"
        it.id = Tree.newId(data.items, it.title)
        Tree.write(env.file, data)
        ctx.relocate(M.managePath(data.items, it.id))
      end,
    })
  else
    local cmdHint = "Shell command, or a JSON array for argv"
    if kind == "action" then
      table.insert(fields, fieldText(env, id, "run", "Command", "terminal-2", { command = true, placeholder = cmdHint }))
      table.insert(fields, fieldText(env, id, "ipc", "Noctalia IPC", "plug", { placeholder = "Arguments for noctalia msg, e.g. wifi-toggle", subtitle = "Used instead of Command when set" }))
      table.insert(fields, fieldToggle(env, id, "confirm", "Ask for confirmation", "alert-triangle"))
      table.insert(fields, fieldToggle(env, id, "close", "Keep palette open", "pin", { invert = true }))
    elseif not isCat then
      table.insert(fields, fieldText(env, id, "config", "Noctalia config path", "settings", {
        placeholder = "e.g. bar.default.position",
        subtitle = "Reads and writes this config value (instead of Get/Set)",
      }))
      table.insert(fields, fieldText(env, id, "get", "Get command", "download", { command = true, placeholder = "Prints the current value" }))
      if kind == "toggle" then
        table.insert(fields, fieldText(env, id, "on", "On command", "toggle-right", { command = true, placeholder = cmdHint }))
        table.insert(fields, fieldText(env, id, "off", "Off command", "toggle-left", { command = true, placeholder = cmdHint }))
        table.insert(fields, fieldToggle(env, id, "get_exit", "State from exit code", "code", { subtitle = "On when the get command exits with 0" }))
      else
        table.insert(fields, fieldText(env, id, "set", "Set command", "upload", { command = true, placeholder = "Use {value} for the new value" }))
      end
      if kind == "number" then
        table.insert(fields, fieldText(env, id, "min", "Minimum", "arrow-bar-to-left", { number = true }))
        table.insert(fields, fieldText(env, id, "max", "Maximum", "arrow-bar-to-right", { number = true }))
        table.insert(fields, fieldText(env, id, "step", "Step", "stairs", { number = true }))
        table.insert(fields, fieldText(env, id, "unit", "Unit", "ruler", { placeholder = "e.g. % or  px" }))
      elseif kind == "text" then
        table.insert(fields, fieldText(env, id, "placeholder", "Placeholder", "forms"))
        table.insert(fields, fieldToggle(env, id, "password", "Hide input (password)", "key"))
      elseif kind == "choice" then
        table.insert(fields, fieldText(env, id, "options", "Options", "list", { list = true, placeholder = "Comma separated, e.g. low, medium, high" }))
        table.insert(fields, fieldText(env, id, "options_cmd", "Options command", "list-search", { command = true, placeholder = "Prints one option per line" }))
      end
    end
  end

  table.insert(fields, {
    id = "delete",
    title = "Delete " .. (isCat and "category" or "command"),
    subtitle = item.builtin and "Built-ins can be brought back with “Restore built-in commands”" or nil,
    glyph = "trash",
    kind = "action",
    destructive = true,
    confirm = true,
    close = false,
    run = function(ctx)
      local data = Tree.read(env.file)
      local it, list, index = nil, nil, nil
      if data then
        it, list, index = Tree.find(data.items, id)
      end
      if it then
        markRemoved(data, it, env.defaults)
        table.remove(list, index)
        Tree.write(env.file, data)
      end
      ctx.back()
    end,
  })
  return fields
end

local function listEntry(env, spec)
  local id = Tree.specId(spec)
  local kind = Tree.kindOf(spec, env.defaults)
  local flags = { kind }
  if spec.builtin then
    table.insert(flags, "built-in")
  end
  if spec.enabled == false then
    table.insert(flags, "disabled")
  end
  local requires = spec.builtin and env.defaults[spec.builtin] and env.defaults[spec.builtin].requires
    or (not spec.builtin and spec.requires)
  if type(requires) == "table" then
    for _, tool in ipairs(requires) do
      if not noctalia.commandExists(tool) then
        table.insert(flags, tool .. " missing")
      end
    end
  end
  if kind == "category" then
    local n = #(spec.children or {})
    table.insert(flags, tostring(n) .. (n == 1 and " entry" or " entries"))
  end
  return {
    id = nodeId(id),
    title = tostring(Tree.field(spec, "title", env.defaults) or "Untitled"),
    subtitle = table.concat(flags, " · "),
    glyph = Tree.field(spec, "glyph", env.defaults) or TYPE_GLYPH[kind] or "point",
    kind = "category",
    dimmed = spec.enabled == false,
    load = function(cb)
      local fresh = withItem(env, id, function(it)
        return buildEditor(env, id, it)
      end)
      cb(fresh or { { id = "gone", title = "This entry no longer exists", glyph = "alert-triangle", kind = "info" } })
    end,
  }
end

-- parentId nil = top level.
buildList = function(env, parentId)
  local nodes = {
    {
      id = "add",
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
        local data, err = Tree.read(env.file)
        if not data then
          report(err)
          return
        end
        local list = data.items
        if parentId then
          local p = Tree.find(data.items, parentId)
          if not p then
            return
          end
          p.children = p.children or {}
          list = p.children
        end
        table.insert(list, { id = Tree.newId(data.items, title), title = title, type = "action", glyph = "terminal-2" })
        Tree.write(env.file, data)
        ctx.reload()
      end,
    },
  }
  local data, err = Tree.peek(env.file)
  if not data then
    table.insert(nodes, { id = "error", title = "Cannot read commands", subtitle = tostring(err), glyph = "alert-triangle", kind = "info" })
    return nodes
  end
  local list = data.items
  if parentId then
    local p = Tree.find(data.items, parentId)
    list = p and p.children or {}
  end
  for _, spec in ipairs(list) do
    if type(spec) == "table" and (not spec.builtin or env.defaults[spec.builtin]) then
      table.insert(nodes, listEntry(env, spec))
    end
  end
  if not parentId and #(data.removed or {}) > 0 then
    table.insert(nodes, {
      id = "restore",
      title = "Restore built-in commands",
      subtitle = tostring(#data.removed) .. " deleted built-in(s) will be added back at their default place",
      glyph = "restore",
      kind = "action",
      close = false,
      confirm = true,
      run = function(ctx)
        local fresh = Tree.read(env.file)
        if fresh then
          fresh.removed = {}
          Tree.sync(fresh, env.order)
          Tree.write(env.file, fresh)
        end
        ctx.reload()
      end,
    })
  end
  return nodes
end

-- env = { file = "<path>", defaults = byKey, order = auto-add order }
function M.category(env)
  return {
    id = "manage-commands",
    title = "Manage commands",
    glyph = "list-details",
    kind = "category",
    keywords = "add edit delete remove disable custom built-in command hinzufügen bearbeiten löschen",
    subtitle = "Every command, built-in or custom · changes apply when the palette opens next",
    deepSearch = false,
    load = function(cb)
      cb(buildList(env, nil))
    end,
  }
end

return M
