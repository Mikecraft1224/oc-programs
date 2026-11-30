local component = require("component")
local event = require("event")
local names = require("names")
local name, prefix = ...

if not name then -- list all names and whether they're connected
  for n, addr in pairs(names.all()) do
    local t = component.type(addr)
    print(string.format("%-16s %s  %s", n, addr:sub(1, 8), t or "MISSING"))
  end
  return
end

local addr
if prefix then
  addr = component.get(prefix) -- accepts a short prefix like "3f2a"
else
  print("Now place the adapter (or connect the block)... 60s")
  local _, a, ctype = event.pull(60, "component_added")
  if not a then print("timed out") return end
  io.write("Found " .. ctype .. " " .. a:sub(1, 8) .. ". Use it? [Y/n] ")
  local ans = io.read()
  if ans and ans:lower():sub(1, 1) == "n" then return end
  addr = a
end
names.set(name, addr)
print(name .. " -> " .. addr)