-- priolist: shared code for the priority service and editor
-- List format (/etc/prio.json), highest priority first:
--   [["interface", "redstone", "side", [["item", damage, size], ...]], ...]
-- Interface and redstone are a name, a full address or the start of one. The
-- last field is the slice's non-consumables: what was in its subnet when the
-- entry was added (see M.capture). Anything beyond them is work waiting.

local component = require("component")
local fs = require("filesystem")
local ser = require("serialization")

local M = {
  path = "/etc/prio.json",
  statePath = "/tmp/priority.state", -- /tmp is RAM, cleared on reboot
}
local LEGACY = { "/home/prio.json" } -- old locations, moved to M.path once
local NAMES = "/etc/names.cfg"

-- one-time migration from an old location
function M.migrate()
  if fs.exists(M.path) then return end
  for _, old in ipairs(LEGACY) do
    if fs.exists(old) then
      fs.makeDirectory(fs.path(M.path))
      if fs.rename(old, M.path) then return old end
    end
  end
end

---------------------------------------------------------------- json

local esc = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

local function decode(s)
  local pos = 1
  local function err(m) error(M.path .. ": " .. m .. " at char " .. pos, 0) end
  local function ws() pos = s:find("[^ \t\r\n]", pos) or #s + 1 end
  local value

  local function str()
    local out = {}
    pos = pos + 1
    while true do
      local c = s:sub(pos, pos)
      if c == "" then err("unterminated string") end
      if c == '"' then pos = pos + 1 break end
      if c == "\\" then
        local n = s:sub(pos + 1, pos + 1)
        if esc[n] then out[#out + 1] = esc[n]; pos = pos + 2
        elseif n == "u" then
          local code = tonumber(s:sub(pos + 2, pos + 5), 16) or err("bad \\u escape")
          out[#out + 1] = unicode and unicode.char(code) or "?"
          pos = pos + 6
        else err("bad escape") end
      else
        out[#out + 1] = c; pos = pos + 1
      end
    end
    return table.concat(out)
  end

  local function list(close, item)
    pos = pos + 1
    ws()
    if s:sub(pos, pos) == close then pos = pos + 1 return end
    while true do
      item()
      ws()
      local d = s:sub(pos, pos)
      pos = pos + 1
      if d == close then return end
      if d ~= "," then err("expected ',' or '" .. close .. "'") end
      ws()
      if s:sub(pos, pos) == close then pos = pos + 1 return end -- trailing comma ok
    end
  end

  function value()
    ws()
    local c = s:sub(pos, pos)
    if c == "[" then
      local arr = {}
      list("]", function() arr[#arr + 1] = value() end)
      return arr
    elseif c == "{" then
      local obj = {}
      list("}", function()
        ws()
        if s:sub(pos, pos) ~= '"' then err("expected key") end
        local k = str()
        ws()
        if s:sub(pos, pos) ~= ":" then err("expected ':'") end
        pos = pos + 1
        obj[k] = value()
      end)
      return obj
    elseif c == '"' then return str()
    elseif s:sub(pos, pos + 3) == "true" then pos = pos + 4 return true
    elseif s:sub(pos, pos + 4) == "false" then pos = pos + 5 return false
    elseif s:sub(pos, pos + 3) == "null" then pos = pos + 4 return nil
    else
      local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
      if not num or num == "" then err("unexpected '" .. c .. "'") end
      pos = pos + #num
      return tonumber(num)
    end
  end

  local v = value()
  ws()
  if pos <= #s then err("trailing data") end
  return v
end

local function jsonStr(s)
  return '"' .. tostring(s):gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" end
    return string.format("\\u%04x", c:byte())
  end) .. '"'
end

function M.fmtNum(n)
  if type(n) == "number" and n == math.floor(n) then return string.format("%d", n) end
  return tostring(n)
end

---------------------------------------------------------------- list file

-- returns { {interface=, redstone=, side=, nc={{name=,damage=,size=},...}}, ... }
-- empty list if the file doesn't exist
function M.read(path)
  if not path then M.migrate() end
  path = path or M.path
  local f = io.open(path)
  if not f then return {}, false end
  local data = f:read("*a")
  f:close()
  local list = {}
  if data:match("^%s*$") then return list, true end
  local v = decode(data)
  if type(v) ~= "table" then error(path .. ": expected a list", 0) end
  for i, e in ipairs(v) do
    if type(e) == "table" and type(e[1]) == "number" then
      error(path .. ": entry " .. i .. " is from an older prio that listed circuits."
        .. " Delete " .. path .. " and build the list again.", 0)
    end
    if type(e) ~= "table" or type(e[1]) ~= "string" or type(e[2]) ~= "string" or type(e[3]) ~= "string" then
      error(path .. ": entry " .. i .. " is not [\"interface\", \"redstone\", \"side\"]", 0)
    end
    local raw = e[4]
    if raw == nil then raw = {} end
    if type(raw) ~= "table" then error(path .. ": entry " .. i .. ": non-consumables must be a list", 0) end
    local nc = {}
    for j, n in ipairs(raw) do
      if type(n) ~= "table" or type(n[1]) ~= "string" or type(n[2]) ~= "number" then
        error(path .. ": entry " .. i .. " non-consumable " .. j .. " is not [\"item\", damage, size]", 0)
      end
      nc[#nc + 1] = { name = n[1], damage = n[2], size = tonumber(n[3]) or 1 }
    end
    list[#list + 1] = { interface = e[1], redstone = e[2], side = e[3], nc = nc }
  end
  return list, true
end

function M.write(list, path)
  path = path or M.path
  local lines = {}
  for i, e in ipairs(list) do
    local nc = {}
    for j, n in ipairs(e.nc or {}) do
      nc[j] = "[" .. jsonStr(n.name) .. ", " .. M.fmtNum(n.damage) .. ", " .. M.fmtNum(n.size) .. "]"
    end
    lines[i] = "  [" .. jsonStr(e.interface) .. ", " .. jsonStr(e.redstone) .. ", "
      .. jsonStr(e.side) .. ", [" .. table.concat(nc, ", ") .. "]]"
  end
  fs.makeDirectory(fs.path(path))
  local f, err = io.open(path, "w")
  if not f then return nil, err end
  f:write(#lines == 0 and "[]\n" or ("[\n" .. table.concat(lines, ",\n") .. "\n]\n"))
  f:close()
  return true
end

-- changes whenever the list or the names file changes
function M.stamp()
  return tostring(fs.lastModified(M.path)) .. ":" .. tostring(fs.lastModified(NAMES))
end

function M.key(e)
  return e and (e.interface .. "|" .. e.redstone .. "|" .. e.side) or ""
end

---------------------------------------------------------------- names

local namesCache, namesStamp, nameOfCache = {}, nil, {}

-- name -> address, cached until /etc/names.cfg changes
function M.names()
  local stamp = fs.lastModified(NAMES)
  if stamp ~= namesStamp then
    namesStamp = stamp
    namesCache, nameOfCache = {}, {}
    local f = io.open(NAMES)
    if f then
      namesCache = ser.unserialize(f:read("*a")) or {}
      f:close()
    end
    for n, a in pairs(namesCache) do nameOfCache[a] = n end
  end
  return namesCache, nameOfCache
end

-- give addr the name; other names of addr are removed (rename).
-- If the name belonged to another component, it moves. Returns removed names.
function M.setName(name, addr)
  local byName = M.names()
  local new, removed = {}, {}
  for n, a in pairs(byName) do
    if n ~= name then
      if a == addr then removed[#removed + 1] = n else new[n] = a end
    end
  end
  new[name] = addr
  fs.makeDirectory(fs.path(NAMES))
  local f, err = io.open(NAMES, "w")
  if not f then error("cannot write " .. NAMES .. ": " .. tostring(err), 0) end
  f:write(ser.serialize(new))
  f:close()
  namesStamp = nil -- reload on next use
  return removed
end

-- name, full address or address prefix -> full address
-- ctype narrows the lookup to one component type ("redstone", "interface")
function M.resolve(ref, ctype)
  local byName = M.names()
  if byName[ref] then return byName[ref] end
  local ok, addr = pcall(component.get, ref, ctype)
  if ok and addr then return addr end
  return nil, "no " .. (ctype and (ctype .. " ") or "") .. "component '" .. tostring(ref) .. "'"
end

function M.connected(ref, ctype)
  local addr = M.resolve(ref, ctype)
  if not addr then return false end
  local ok, t = pcall(component.type, addr)
  return ok and t ~= nil
end

-- what to store for an address: its name if it has one
function M.ref(addr)
  local _, nameOf = M.names()
  return nameOf[addr] or addr
end

-- human readable label for a stored reference
-- Set M.showAddr false to leave the address out of a named component's label;
-- an unnamed one still shows its address, having nothing else to show.
M.showAddr = true

function M.label(ref, ctype)
  local byName, nameOf = M.names()
  local addr = byName[ref] or M.resolve(ref, ctype)
  local name = byName[ref] and ref or (addr and nameOf[addr])
  local text
  if name then
    text = M.showAddr and (name .. " (" .. (byName[ref] or addr):sub(1, 8) .. ")") or name
  else
    text = ref:sub(1, 8)
  end
  if not M.connected(ref, ctype) then text = text .. " MISSING" end
  return text
end

-- all connected redstone components, named ones first
function M.redstoneList()
  local _, nameOf = M.names()
  local r = {}
  for addr in component.list("redstone") do r[#r + 1] = addr end
  table.sort(r, function(a, b)
    return (nameOf[a] or ("~" .. a)) < (nameOf[b] or ("~" .. b))
  end)
  return r
end

---------------------------------------------------------------- slices

-- An ME interface cannot tell us the block's own name: the component has no
-- method for it. Display names are known only to the interface terminal,
-- which addresses interfaces by coordinates and not by component address, so
-- a slice is shown by the name given to it here with label, or N in prio.

-- proxies are cached: the service asks for the same ones every second
local proxyCache = {}

-- drop the cache, e.g. after the list or the names file changed
function M.forget()
  proxyCache = {}
end

function M.proxy(ref, ctype)
  local hit = proxyCache[ctype .. "|" .. ref]
  if hit then return hit end
  local addr, err = M.resolve(ref, ctype)
  if not addr then return nil, err end
  local ok, p = pcall(component.proxy, addr)
  if not ok or not p then return nil, "cannot reach " .. ctype .. " '" .. tostring(ref) .. "'" end
  proxyCache[ctype .. "|" .. ref] = p
  return p
end

-- the subnet behind a stored interface reference, or nil, message
function M.subnet(ref)
  local me, err = M.proxy(ref, "interface")
  if not me then return nil, err end
  if not me.getItemsInNetwork then return nil, "'" .. tostring(ref) .. "' cannot list its subnet" end
  return me
end

-- all connected ME interfaces that can list their subnet, named ones first
function M.interfaceList()
  local _, nameOf = M.names()
  local function sortKey(addr)
    return nameOf[addr] or ("~" .. addr)
  end
  local r = {}
  for addr in component.list("interface") do
    local ok, me = pcall(component.proxy, addr)
    if ok and me and me.getItemsInNetwork then r[#r + 1] = addr end
  end
  table.sort(r, function(a, b) return sortKey(a) < sortKey(b) end)
  return r
end

---------------------------------------------------------------- non-consumables

-- everything in the slice's subnet right now, as its non-consumables.
-- Capture while the slice is idle, or waiting work gets stored as permanent.
function M.capture(ref)
  local me, err = M.subnet(ref)
  if not me then return nil, err end
  local items = me.getItemsInNetwork()
  local nc = {}
  for i = 1, items.n or #items do
    local item = items[i]
    local size = tonumber(item.size) or 1
    if item.name and size > 0 then
      nc[#nc + 1] = { name = item.name, damage = tonumber(item.damage) or 0, size = size }
    end
  end
  table.sort(nc, function(a, b)
    if a.name ~= b.name then return a.name < b.name end
    return a.damage < b.damage
  end)
  return nc
end

-- Non-consumables are items, not components, so they are not in names.cfg.
-- The editor keeps their display names in /etc/prio.cfg, keyed by itemKey, and
-- loads them in here. They are a label only: nothing matches on them.
M.ncNames = {}

function M.itemKey(n)
  return n.name .. "#" .. M.fmtNum(n.damage)
end

-- the item as the game names it, e.g. gt.integrated_circuit#1
function M.itemId(n)
  return (n.name:match("[^:]+$") or n.name) .. "#" .. M.fmtNum(n.damage)
end

-- its display name if it has one, else its id. withCount appends " xN", which
-- the list leaves off to save width; shown, the meta cannot read as a count.
function M.itemText(n, withCount)
  return (M.ncNames[M.itemKey(n)] or M.itemId(n))
    .. (withCount and (" x" .. M.fmtNum(n.size)) or "")
end

-- one line for the list: the first non-consumable, and how many more
function M.ncText(nc)
  if #nc == 0 then return "none" end
  return M.itemText(nc[1]) .. (#nc > 1 and (" +" .. (#nc - 1)) or "")
end

-- what the slice holds beyond its non-consumables counts as work waiting
function M.busy(entry)
  local me, err = M.subnet(entry.interface)
  if not me then error(err, 0) end
  local allow = {}
  for _, n in ipairs(entry.nc) do allow[n.name .. "/" .. n.damage] = n.size end
  local items = me.getItemsInNetwork()
  for i = 1, items.n or #items do
    local item = items[i]
    local key = (item.name or "") .. "/" .. (tonumber(item.damage) or 0)
    if (tonumber(item.size) or 1) > (allow[key] or 0) then return true end
  end
  if me.getFluidsInNetwork then
    local fluids = me.getFluidsInNetwork()
    if (fluids.n or #fluids) > 0 then return true end
  end
  return false
end

---------------------------------------------------------------- service state

function M.writeState(state)
  local f = io.open(M.statePath, "w")
  if f then f:write(ser.serialize(state)); f:close() end
end

function M.readState()
  local f = io.open(M.statePath)
  if not f then return nil end
  local s = ser.unserialize(f:read("*a"))
  f:close()
  return s
end

function M.clearState()
  if fs.exists(M.statePath) then fs.remove(M.statePath) end
end

return M
