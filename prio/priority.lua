-- OpenOS service, lives at /etc/rc.d/priority.lua
--   rc priority start | stop | restart | status | enable | disable
-- Reads /etc/prio.json (edit it with `prio`): highest priority first.
-- Every tick, finds the slices whose ME subnet holds something besides that
-- slice's non-consumables, and turns on the redstone output of the highest
-- priority one.

local event = require("event")
local sides = require("sides")
local prio = require("priolist")

local INTERVAL = 1         -- seconds between scans

local timer, active, lastError
local list, listStamp = {}, nil

local function publish()
  prio.writeState({ running = timer ~= nil, active = active and prio.key(active), error = lastError })
end

local function reload()
  local stamp = prio.stamp()
  if stamp == listStamp then return end
  local ok, newList = pcall(prio.read)
  if not ok then error("list not reloaded: " .. tostring(newList), 0) end -- keep the old list
  list, listStamp = newList, stamp
  prio.forget()
end

local function output(entry, value)
  local rs = assert(prio.proxy(entry.redstone, "redstone"))
  rs.setOutput(assert(sides[entry.side], "bad side " .. entry.side), value)
end

local function tick()
  reload()

  -- highest priority first, so the first slice with work waiting wins and the
  -- rest need not be scanned at all
  local chosen, failed
  for _, entry in ipairs(list) do
    local ok, isBusy = pcall(prio.busy, entry)
    if not ok then
      failed = failed or tostring(isBusy) -- a missing slice must not stop the others
      prio.forget()
    elseif isBusy then
      chosen = entry
      break
    end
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
  return failed
end

function start()
  if timer then return end
  lastError = nil
  local ok, err = pcall(reload)
  if not ok then lastError = err end
  for _, entry in ipairs(list) do pcall(output, entry, 0) end
  timer = event.timer(INTERVAL, function()
    local ok, err = pcall(tick)
    local newError
    if not ok then
      newError = tostring(err)
      prio.forget() -- a component may have changed
    else
      newError = err -- tick reports a slice it could not scan
    end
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
    print("on: " .. prio.label(active.interface, "interface") .. " -> "
      .. prio.label(active.redstone, "redstone") .. " " .. active.side)
  else
    print("all off")
  end
  if lastError then print("error: " .. lastError) end
end
