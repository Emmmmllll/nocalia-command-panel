--!nonstrict
-- Small helpers shared by every entry.

local M = {}

M.PLUGIN = "emmmmllll/command-palette"
M.PANEL = M.PLUGIN .. ":panel"
M.NOCTALIA = "/usr/bin/noctalia"

function M.trim(s)
  return noctalia.string.trim(s or "")
end

-- Single-quote for /bin/sh.
function M.shq(s)
  return "'" .. string.gsub(tostring(s), "'", "'\\''") .. "'"
end

-- TOML basic string literal (for config-set).
function M.tomlString(s)
  s = string.gsub(tostring(s), "\\", "\\\\")
  s = string.gsub(s, '"', '\\"')
  return '"' .. s .. '"'
end

function M.truthy(s)
  if type(s) == "boolean" then
    return s
  end
  if type(s) == "number" then
    return s ~= 0
  end
  s = string.lower(M.trim(tostring(s or "")))
  return s == "on" or s == "true" or s == "1" or s == "yes" or s == "enabled" or s == "active" or s == "connected"
end

-- Run a command. `cmd` is a shell string or an argv table.
-- cb(stdout, exitCode, result) when given; otherwise fire-and-forget.
function M.run(cmd, cb, timeoutMs)
  if cb then
    return noctalia.runAsync(cmd, function(r)
      cb(r.stdout or "", r.exitCode, r)
    end, timeoutMs or 8000)
  end
  return noctalia.runAsync(cmd)
end

-- noctalia msg <args...>. `args` is a table of words (or a space-separated string
-- when no argument contains spaces).
function M.msg(args, cb, timeoutMs)
  local argv = { M.NOCTALIA, "msg" }
  if type(args) == "string" then
    for w in string.gmatch(args, "%S+") do
      table.insert(argv, w)
    end
  else
    for _, w in ipairs(args) do
      table.insert(argv, tostring(w))
    end
  end
  return M.run(argv, cb, timeoutMs)
end

function M.lines(s)
  local out = {}
  for line in string.gmatch(s or "", "[^\n]+") do
    table.insert(out, line)
  end
  return out
end

-- Split an `nmcli -t` line on unescaped ':' and unescape "\:" / "\\".
function M.nmcliFields(line)
  local fields, cur, i = {}, {}, 1
  while i <= #line do
    local c = string.sub(line, i, i)
    if c == "\\" and i < #line then
      table.insert(cur, string.sub(line, i + 1, i + 1))
      i += 2
    elseif c == ":" then
      table.insert(fields, table.concat(cur))
      cur = {}
      i += 1
    else
      table.insert(cur, c)
      i += 1
    end
  end
  table.insert(fields, table.concat(cur))
  return fields
end

function M.slug(s)
  s = string.lower(tostring(s or ""))
  s = string.gsub(s, "[^%w]+", "-")
  s = string.gsub(s, "^-+", "")
  s = string.gsub(s, "-+$", "")
  return s
end

-- Run something shortly after the panel has closed (screenshots etc.).
function M.runDelayed(cmd, delayMs)
  local secs = string.format("%.2f", (delayMs or 250) / 1000)
  if type(cmd) == "table" then
    local parts = {}
    for _, a in ipairs(cmd) do
      table.insert(parts, M.shq(a))
    end
    cmd = table.concat(parts, " ")
  end
  return noctalia.runAsync({ "/bin/sh", "-c", "sleep " .. secs .. "; " .. cmd })
end

function M.notify(title, body)
  noctalia.notify(title, body)
end

return M
