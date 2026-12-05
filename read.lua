-- Reads a chunk of Hyprland Lua config by running it against recording stubs,
-- and reports what it set. Lua reading Lua, so there is no second grammar to
-- keep in sync with Hyprland's.
--
--   lua read.lua <path>        run a file  (Omarchy's shipped looknfeel.lua)
--   lua read.lua -e <source>   run a string (an Omaland managed block)
--
-- Output is one tab-separated record per line:
--
--   k  <key:path>  <type>  <value>                     an hl.config setting
--   a  <leaf>  <enabled>  <speed>  <bezier>  <style>   an hl.animation leaf
--   w  <match>  <opacity>                              a window rule opacity
--   t  <match>  <tag>                                  a window rule tag change
--   s  <multiplier>                                    the block's animation speed
--
-- <match> is the class pattern, or tag:<name>.
--
-- Nothing is applied: every stub only records. Exits non-zero with the Lua
-- error on stderr if the chunk does not load or run.
--
-- Omarchy's toggle files require its shared modules (default.hypr.glass), so
-- those resolve against OMARCHY_PATH the way Hyprland's own loader does.
--
-- Any hl or o function without a stub here is a silent no-op returning nil,
-- so a helper Omarchy adds (hl.get_config in 4.6's looknfeel.lua,
-- o.software_rendering_defaults in its Glassy presets) can't stop a read.
-- nil is also the answer a guarded call wants: hl.get_config(x) ~= nil skips
-- an option the reader doesn't need, and a nil predicate takes the path a
-- session with a GPU takes.
-- The flip side: `if o.some_helper then` sees every helper as present. Omaland's
-- own blocks branch that way only where both paths record the same thing.

local omarchy = os.getenv("OMARCHY_PATH")
if omarchy == nil or omarchy == "" then omarchy = "/usr/share/omarchy" end
package.path = omarchy .. "/?.lua;" .. package.path

local out = {}

local function clean(s)
  return (tostring(s):gsub("\t", " "):gsub("\n", " "))
end

local function emit(...)
  local parts = {}
  for i, v in ipairs({ ... }) do parts[i] = clean(v) end
  out[#out + 1] = table.concat(parts, "\t")
end

local function walk(t, prefix)
  for k, v in pairs(t) do
    local path = prefix == "" and tostring(k) or (prefix .. ":" .. tostring(k))
    if type(v) == "table" then
      walk(v, path)
    else
      emit("k", path, type(v), v)
    end
  end
end

local function ignore() end
local unstubbed = { __index = function() return ignore end }

local function selector(match)
  if type(match) == "string" then return match end
  if type(match) ~= "table" then return "" end
  if match.tag then return "tag:" .. tostring(match.tag) end
  return match.class or ""
end

hl = {
  config = function(t) walk(t, "") end,
  animation = function(t)
    emit("a", t.leaf or "", t.enabled ~= false, t.speed or "", t.bezier or "", t.style or "")
  end,
  curve = function() end,
  window_rule = function(t)
    if type(t) ~= "table" then return end
    if t.opacity then emit("w", selector(t.match), t.opacity) end
    if t.tag then emit("t", selector(t.match), t.tag) end
  end,
  bind = function() end,
  unbind = function() end,
  monitor = function() end,
  layer_rule = function() end,
  workspace_rule = function() end,
  on = function() end,
}
setmetatable(hl, unstubbed)

o = {
  window = function(match, rules)
    if type(rules) ~= "table" then return end
    if rules.opacity then emit("w", selector(match), rules.opacity) end
    if rules.tag then emit("t", selector(match), rules.tag) end
  end,
  bind = function() end,
}
setmetatable(o, unstubbed)

local source, name
if arg[1] == "-e" then
  source, name = arg[2] or "", "omaland-block"
else
  local file, err = io.open(arg[1], "r")
  if not file then
    io.stderr:write(tostring(err))
    os.exit(1)
  end
  source, name = file:read("a"), arg[1]
  file:close()
end

local chunk, loadErr = load(source, name, "t")
if not chunk then
  io.stderr:write(tostring(loadErr))
  os.exit(1)
end

local ok, runErr = pcall(chunk)
if not ok then
  io.stderr:write(tostring(runErr))
  os.exit(1)
end

-- The animation multiplier an Omaland block keeps in a global, so Hyprland
-- can scale Omarchy's own animations by it on every load (LuaConfig.js).
if type(omaland_animation_speed) == "number" then
  emit("s", omaland_animation_speed)
end

print(table.concat(out, "\n"))
