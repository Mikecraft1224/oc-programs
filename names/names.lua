local component = require("component")
local ser = require("serialization")
local CFG = "/etc/names.cfg"
local M = {}

function M.all()
  local f = io.open(CFG); if not f then return {} end
  local t = ser.unserialize(f:read("*a")) or {}; f:close(); return t
end

function M.set(name, addr)
  local t = M.all(); t[name] = addr
  local f = io.open(CFG, "w"); f:write(ser.serialize(t)); f:close()
end

function M.get(name)
  local addr = M.all()[name] or error("no component named '" .. name .. "'", 2)
  local proxy = component.proxy(addr)
  if not proxy then error("'" .. name .. "' (" .. addr:sub(1, 8) .. ") is not connected", 2) end
  return proxy
end

return M