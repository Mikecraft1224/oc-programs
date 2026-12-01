-- OpenOS service, lives at /etc/rc.d/priority.lua
--   rc priority start | stop | restart | status | enable | disable
-- Reads /etc/prio.json (edit it with `prio`): highest priority first.
-- Every tick, finds the circuits whose ME subnet has something besides the
-- circuit in it, and turns on the redstone output of the highest-priority one.

local component = require("component")
local event = require("event")
local sides = require("sides")
local prio = require("priolist")

local CIRCUIT = "gregtech:gt.integrated_circuit"
local INTERVAL = 1         -- seconds between scans

local timer, active, lastError
local list, listStamp = {}, nil
local proxies = {} -- redstone ref -> proxy, cleared when the list or names change

local function publish()
  prio.writeState({ running = timer ~= nil, active = active and prio.key(active), error = lastError })
end

local function reload()
  local stamp = prio.stamp()
  if stamp == listStamp then return end
  local ok, newList = pcall(prio.read)
  if not ok then error("list not reloaded: " .. tostring(newList), 0) end -- keep the old list
  list, listStamp, proxies = newList, stamp, {}
end

local function output(entry, value)
  local rs = proxies[entry.redstone]
  if not rs then
    rs = component.proxy(assert(prio.resolve(entry.redstone)))
    proxies[entry.redstone] = rs
  end
  rs.setOutput(assert(sides[entry.side], "bad side " .. entry.side), value)
end

-- circuit in this subnet, and whether anything besides circuits (items or fluids) is in it
local function scan(me)
  local circuit, busy = nil, false
  local items = me.getItemsInNetwork()
  for i = 1, items.n or #items do
    local item = items[i]
    if item.name == CIRCUIT then
      circuit = circuit or item.damage
    else
      busy = true
    end
    if circuit and busy then break end
  end
  if circuit and not busy and me.getFluidsInNetwork then
    local fluids = me.getFluidsInNetwork()
    busy = (fluids.n or #fluids) > 0
  end
  return circuit, busy
end

local function tick()
  reload()

  local busy = {}
  for address in component.list("interface") do -- me_interface + fluid_interface (dual)
    local me = component.proxy(address)
    if me.getItemsInNetwork then
      local circuit, isBusy = scan(me)
      if circuit then busy[circuit] = busy[circuit] or isBusy end
    end
  end

  local chosen
  for _, entry in ipairs(list) do
    if busy[entry.circuit] then chosen = entry break end
  end

  if prio.key(chosen) ~= prio.key(active) then -- only touch redstone on a change
    if active then
      local old = active
      active = nil -- forget it even if switching off fails (e.g. I/O removed)
      output(old, 0)
    end
    if chosen then
      output(chosen, 15)
      active = chosen
    end
    publish()
  end
end

function start()
  if timer then return end
  lastError = nil
  local ok, err = pcall(reload)
  if not ok then lastError = err end
  for _, entry in ipairs(list) do pcall(output, entry, 0) end
  timer = event.timer(INTERVAL, function()
    local ok, err = pcall(tick)
    local newError = not ok and tostring(err) or nil
    if not ok then proxies = {} end -- a component may have changed
    if newError ~= lastError then
      lastError = newError
      publish()
    end
  end, math.huge)
  publish()
end

function stop()
  if timer then
    event.cancel(timer)
    timer = nil
  end
  if active then pcall(output, active, 0) end
  active = nil
  prio.clearState()
end

function status()
  print(timer and "running" or "stopped")
  print(#list .. " entries in " .. prio.path)
  if active then
    print("on: circuit " .. prio.fmtNum(active.circuit) .. " -> " .. prio.label(active.redstone) .. " " .. active.side)
  else
    print("all off")
  end
  if lastError then print("error: " .. lastError) end
end