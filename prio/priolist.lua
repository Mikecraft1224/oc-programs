-- priolist: shared code for the priority service and editor
-- List format (/etc/prio.json): [[circuit, "redstone name|address|prefix", "side"], ...]
-- highest priority first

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

-- returns { {circuit=, redstone=, side=}, ... }; empty list if the file doesn't exist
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
    if type(e) ~= "table" or type(e[1]) ~= "number" or type(e[2]) ~= "string" or type(e[3]) ~= "string" then
      error(path .. ": entry " .. i .. " is not [number, \"redstone\", \"side\"]", 0)
    end
    list[#list + 1] = { circuit = e[1], redstone = e[2], side = e[3] }
  end
  return list, true
end

function M.write(list, path)
  path = path or M.path
  local lines = {}
  for i, e in ipairs(list) do
    lines[i] = "  [" .. M.fmtNum(e.circuit) .. ", " .. jsonStr(e.redstone) .. ", " .. jsonStr(e.side) .. "]"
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
  return e and (M.fmtNum(e.circuit) .. "|" .. e.redstone .. "|" .. e.side) or ""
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

-- name, full address or address prefix -> full redstone address
function M.resolve(ref)
  local byName = M.names()
  if byName[ref] then return byName[ref] end
  local ok, addr = pcall(component.get, ref, "redstone")
  if ok and addr then return addr end
  return nil, "no redstone component '" .. tostring(ref) .. "'"
end

function M.connected(ref)
  local addr = M.resolve(ref)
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
function M.label(ref)
  local byName, nameOf = M.names()
  local addr = byName[ref] or M.resolve(ref)
  local text
  if byName[ref] then
    text = ref .. " (" .. byName[ref]:sub(1, 8) .. ")"
  elseif addr and nameOf[addr] then
    text = nameOf[addr] .. " (" .. addr:sub(1, 8) .. ")"
  else
    text = ref:sub(1, 8)
  end
  if not M.connected(ref) then text = text .. " MISSING" end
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
