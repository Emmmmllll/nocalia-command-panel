--!nonstrict
-- One instance per output while single-monitor mode is on. Every output except the
-- focused one is covered in black; the layer is click-through, so clicking a dark
-- monitor still focuses it (and it lights up again).
--
-- layer.outputName() is nil inside noctalia.state.watch callbacks, so the watch only
-- schedules a frame tick; the target is computed there (and the name cached).

local FADE_MS = 140

local myOutput = nil
local opacity = 0
local target = 0

local function outputName()
  local name = layer.outputName()
  if name then
    myOutput = name
  end
  return myOutput
end

local function computeTarget()
  local s = noctalia.state.get("single")
  local out = outputName()
  if type(s) == "table" and s.enabled and s.active and out and out ~= s.active then
    local p = noctalia.state.get("opacity-preview")
    if type(p) == "table" and type(p.value) == "number" and (p.untilMs or 0) > noctalia.nowMs() then
      return p.value -- unsaved change from the palette
    end
    return noctalia.getConfig("blackout_opacity") or 1.0
  end
  return 0
end

local function draw()
  layer.render(ui.column({ flexGrow = 1, fill = "#000000", opacity = opacity }, {}))
end

function onFrameTick(dt)
  target = computeTarget()
  local delta = (tonumber(dt) or 16) / FADE_MS
  if opacity < target then
    opacity = math.min(target, opacity + delta)
  else
    opacity = math.max(target, opacity - delta)
  end
  draw()
  if opacity == target then
    layer.setNeedsFrameTick(false)
  end
end

local function schedule()
  layer.setNeedsFrameTick(true)
end

function onConfigChanged()
  schedule()
end

noctalia.state.watch("single", schedule)
noctalia.state.watch("opacity-preview", schedule)

-- Appear instantly on first show (no fade from a transparent full-screen surface).
target = computeTarget()
opacity = target
draw()
schedule()
