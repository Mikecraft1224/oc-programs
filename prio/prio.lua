-- prio: priority list editor + live status screen for the priority service
--   prio                  open the editor
--   prio autostart on     start the service on boot and open this screen
--   prio autostart off    undo that
--   prio help

local component = require("component")
local event = require("event")
local keyboard = require("keyboard")
local term = require("term")
local sides = require("sides")
local fs = require("filesystem")
local prio = require("priolist")

local args = { ... }
local SHRC = "/home/.shrc"
local AUTOSTART_LINE = "prio" -- the OpenOS shell has no comments
local OLD_LINES = { ["prio # autostart: priority screen"] = true } -- removed on autostart on/off

---------------------------------------------------------------- commands

local function setShrc(on)
  local lines = {}
  local f = io.open(SHRC)
  if f then
    for l in f:lines() do
      if l ~= AUTOSTART_LINE and not OLD_LINES[l] then lines[#lines + 1] = l end
    end
    f:close()
  end
  if on then lines[#lines + 1] = AUTOSTART_LINE end
  f = io.open(SHRC, "w")
  f:write(table.concat(lines, "\n") .. (#lines > 0 and "\n" or ""))
  f:close()
end

if args[1] == "help" or args[1] == "-h" or args[1] == "--help" then
  print([[
prio                 open the priority editor / status screen
prio autostart on    start the service on boot and show this screen
prio autostart off   undo autostart
Service: rc priority start|stop|restart|status]])
  return
elseif args[1] == "autostart" then
  if args[2] == "on" then
    os.execute("rc priority enable")
    os.execute("rc priority start")
    setShrc(true)
    print("Service enabled and started; the screen opens when the computer boots.")
  elseif args[2] == "off" then
    os.execute("rc priority disable")
    setShrc(false)
    print("Autostart removed. The service keeps running until stopped or reboot.")
  else
    print("usage: prio autostart on|off")
  end
  return
elseif args[1] then
  io.stderr:write("unknown command: " .. args[1] .. " (try prio help)\n")
  return
end

---------------------------------------------------------------- editor

local gpu = component.gpu
local keys = keyboard.keys
-- text width in screen columns: walk UTF-8 characters ourselves (byte length
-- would count ↑ as 3) and ask OC for wide characters if it can tell us
local function chars(s) return s:gmatch("[%z\1-\127\194-\244][\128-\191]*") end
local function charWidth(ch)
  if unicode and unicode.charWidth then
    local ok, w = pcall(unicode.charWidth, ch)
    if ok and type(w) == "number" then return w end
  end
  return 1
end
local function width(s)
  local w = 0
  for ch in chars(s) do w = w + charWidth(ch) end
  return w
end
local SIDES = { "down", "up", "north", "south", "west", "east" }
local REF_FIELDS = { "interface", "redstone" } -- the component references in an entry

local function sliceLabel(ref) return prio.label(ref, "interface") end
local function redstoneLabel(ref) return prio.label(ref, "redstone") end

local entries, dirty, status = {}, false, ""
local W, H
local fg0, bg0 = gpu.getForeground(), gpu.getBackground()
local sel, scroll = 1, 0

---------------------------------------------------------------- zoom

-- Lower resolution = bigger text. Pick a resolution with the same shape as
-- the screen so text fills it. Levels: minimum rows shown (1 = biggest text).
local ZOOM_ROWS = { 16, 24, 32, 48 }
local MIN_W, MIN_H = 50, 16 -- the layout needs at least this much
local CFG = "/etc/prio.cfg"
local origW, origH = gpu.getResolution()
local zoom = 1

local function loadCfg()
  local f = io.open(CFG)
  if not f then return {} end
  local ok, t = pcall(require("serialization").unserialize, f:read("*a"))
  f:close()
  return ok and type(t) == "table" and t or {}
end

local function saveCfg(t)
  local f = io.open(CFG, "w")
  if f then f:write(require("serialization").serialize(t)); f:close() end
end

local function zoomResolution(minRows)
  local maxW, maxH = gpu.maxResolution()
  local aw, ah = 1, 1
  local screen = gpu.getScreen and gpu.getScreen()
  if screen then
    local ok, w, h = pcall(component.invoke, screen, "getAspectRatio")
    if ok and w and h then aw, ah = w, h end
  end
  -- characters are twice as tall as wide; ~0.25 block per screen is border
  local ratio = 2 * (aw - 0.25) / (ah - 0.25)
  local rows = minRows
  local cols = math.floor(rows * ratio + 0.5)
  if cols < MIN_W then cols = MIN_W; rows = math.floor(cols / ratio + 0.5) end
  if cols > maxW then cols = maxW; rows = math.floor(cols / ratio + 0.5) end
  if rows > maxH then rows = maxH; cols = math.min(maxW, math.floor(rows * ratio + 0.5)) end
  return math.max(cols, math.min(MIN_W, maxW)), math.max(rows, math.min(MIN_H, maxH))
end

local function applyZoom()
  local w, h = zoomResolution(ZOOM_ROWS[zoom])
  local cw, ch = gpu.getResolution()
  if w ~= cw or h ~= ch then pcall(gpu.setResolution, w, h) end
  W, H = gpu.getResolution()
  gpu.fill(1, 1, W, H, " ")
end

-- next zoom level that actually changes the resolution
local function nextZoom()
  local current = { gpu.getResolution() }
  for step = 1, #ZOOM_ROWS do
    local z = (zoom - 1 + step) % #ZOOM_ROWS + 1
    local w, h = zoomResolution(ZOOM_ROWS[z])
    if w ~= current[1] or h ~= current[2] or z == 1 then
      zoom = z
      break
    end
  end
  applyZoom()
  local cfg = loadCfg(); cfg.zoom = zoom; saveCfg(cfg)
  status = "Zoom " .. zoom .. " (" .. W .. "x" .. H .. ")"
end

-- addresses are noise once a component is named, but they are all an unnamed
-- one has, so hiding them only affects the named
local function toggleAddr()
  prio.showAddr = not prio.showAddr
  local cfg = loadCfg(); cfg.showAddr = prio.showAddr; saveCfg(cfg)
  status = prio.showAddr and "Showing addresses" or "Hiding addresses of named components"
end

local function fit(text, w)
  local out, used = {}, 0
  for ch in chars(text) do
    local cw = charWidth(ch)
    if used + cw > w then break end
    out[#out + 1] = ch
    used = used + cw
  end
  return table.concat(out) .. string.rep(" ", w - used)
end

-- every row is written padded to full width, so no full clears (less flicker)
local function line(y, text, inverted)
  if inverted then gpu.setForeground(bg0); gpu.setBackground(fg0) end
  gpu.set(1, y, fit(text, W))
  if inverted then gpu.setForeground(fg0); gpu.setBackground(bg0) end
end

local function readKey(timeout)
  while true do
    local ev, _, ch, code = event.pull(timeout)
    if ev == nil then return nil end -- timeout: caller refreshes
    if ev == "key_down" then return ch, code end
    if ev == "interrupted" then return nil, nil, true end
    if ev == "screen_resized" then return nil end
  end
end

local function charOf(ch)
  if ch and ch >= 32 and ch < 127 then return string.char(ch) end
end

local function serviceText(state)
  if not state then return "service: stopped" end
  if state.error then return "service: ERROR" end
  return "service: running"
end

local function drawList()
  W, H = gpu.getResolution()
  local rows = H - 5
  if sel > #entries then sel = #entries end
  if sel < 1 then sel = 1 end
  if sel <= scroll then scroll = sel - 1 end
  if sel > scroll + rows then scroll = sel - rows end
  if scroll < 0 then scroll = 0 end

  local state = prio.readState()
  local title = " Priorities" .. (dirty and " [modified]" or "")
  local svc = serviceText(state) .. " "
  -- "●nn ", the gaps and the side are fixed; slice, NC and I/O share the rest
  local rest = math.max(24, W - 13)
  local sliceW = math.max(8, math.floor(rest * 0.35))
  local ncW = math.max(6, math.floor(rest * 0.30))
  line(1, fit(title, W - width(svc)) .. svc, true)
  line(2, "  # " .. fit("Slice", sliceW) .. " " .. fit("NC", ncW) .. " Side   Redstone I/O")
  for r = 1, rows do
    local i = scroll + r
    local e = entries[i]
    if e then
      local on = state and state.active == prio.key(e) and not dirty
      line(2 + r, string.format("%s%2d %s %s %-6s %s", on and "●" or " ", i,
        fit(sliceLabel(e.interface), sliceW), fit(prio.ncText(e.nc), ncW),
        e.side, redstoneLabel(e.redstone)), i == sel)
    elseif r == 2 and #entries == 0 then
      line(2 + r, "  (empty - press A to add an entry)")
    else
      line(2 + r, "")
    end
  end
  if scroll > 0 then gpu.set(W, 3, "▲") end
  if scroll + rows < #entries then gpu.set(W, 2 + rows, "▼") end

  local msg = status
  if msg == "" and state and state.error then msg = "service: " .. state.error end
  if msg == "" and dirty then msg = "unsaved - press S to apply" end
  line(H - 2, " " .. msg)
  line(H - 1, " ↑↓ sel  Shift+↑↓ move  Enter edit  A add  D del", true)
  line(H, " C rescan  T test  S save  H addr  Z zoom  Q quit", true)
end

local function ask(question)
  line(H - 2, " " .. question .. " (y/n)", true)
  while true do
    local ch, _, int = readKey()
    if int then return false end
    local c = charOf(ch)
    if c and c:lower() == "y" then return true end
    if c and c:lower() == "n" then return false end
  end
end

-- Names are ASCII only (see the filter below), so a byte index is a cursor.
-- pos is the position the next character goes in, 1..#text+1.
local function promptText(question, text)
  text = text or ""
  local pos = #text + 1
  while true do
    line(H - 2, " " .. question .. text:sub(1, pos - 1) .. "_" .. text:sub(pos), true)
    local ch, code, int = readKey()
    if int then return nil end
    local c = charOf(ch)
    if code == keys.enter or code == keys.numpadenter then return text
    elseif code == keys.x and keyboard.isControlDown() then return nil
    elseif code == keys.left then pos = math.max(1, pos - 1)
    elseif code == keys.right then pos = math.min(#text + 1, pos + 1)
    elseif code == keys.home then pos = 1
    elseif code == keys["end"] then pos = #text + 1
    elseif code == keys.back then
      if pos > 1 then
        text = text:sub(1, pos - 2) .. text:sub(pos)
        pos = pos - 1
      end
    elseif code == keys.delete then
      text = text:sub(1, pos - 1) .. text:sub(pos + 1)
    elseif c and c:match("[%w%-_%.]") and #text < 24 then
      text = text:sub(1, pos - 1) .. c .. text:sub(pos)
      pos = pos + 1
    end
  end
end

local save -- defined below

-- name a redstone I/O from inside prio; returns the new name or nil, message
local function nameIO(addr)
  local _, nameOf = prio.names()
  local current = nameOf[addr]
  local name = promptText("Name for " .. addr:sub(1, 8) .. ": ", current or "")
  if not name or name == "" or name == current then return nil, "Naming cancelled" end

  local byName = prio.names()
  if byName[name] and byName[name] ~= addr then
    if not ask("'" .. name .. "' is used by " .. byName[name]:sub(1, 8) .. ". Move it here?") then
      return nil, "Naming cancelled"
    end
  end

  -- entries that point at this component switch to the new name; entries that
  -- used the name for another component keep pointing at that one
  local movedFrom = byName[name] ~= addr and byName[name] or nil
  local affected, keepOld = {}, {}
  for _, e in ipairs(entries) do
    for _, f in ipairs(REF_FIELDS) do
      if movedFrom and e[f] == name then keepOld[#keepOld + 1] = { e, f }
      elseif e[f] ~= name and prio.resolve(e[f]) == addr then affected[#affected + 1] = { e, f } end
    end
  end
  local removed = prio.setName(name, addr)
  for _, slot in ipairs(affected) do slot[1][slot[2]] = name end
  for _, slot in ipairs(keepOld) do
    slot[1][slot[2]] = prio.ref(movedFrom)
    affected[#affected + 1] = slot
  end

  local msg = "Named " .. addr:sub(1, 8) .. " '" .. name .. "'"
  if #removed > 0 then msg = msg .. " (was " .. table.concat(removed, ", ") .. ")" end
  if #affected > 0 then
    -- keep the saved list in sync, or the service can't find a removed name
    if not dirty or ask("List has unsaved changes. Save them now?") then
      save()
    else
      dirty = true
      msg = msg .. " - press S to save"
    end
  end
  return name, msg
end

---------------------------------------------------------------- pickers

-- a left/right chooser over connected components, with typing as a fallback.
-- Slot false means "keep the stored reference", for one that isn't connected.
local function picker(ref, list, ctype, label, empty)
  local p = { list = list, idx = 1, typed = "", ctype = ctype, label = label, empty = empty }
  if ref then
    local addr = prio.resolve(ref, ctype)
    local found = false
    for i, a in ipairs(list) do if a == addr then p.idx = i; found = true end end
    if not found then
      p.keep = ref
      table.insert(p.list, 1, false) -- slot 1 = keep the old reference
      p.idx = 1
    end
  end
  return p
end

local function pickerText(p)
  if p.typed ~= "" then return p.typed .. "_" end
  if #p.list == 0 then return p.empty end
  if p.list[p.idx] == false then return "◀ " .. p.label(p.keep) .. " ▶" end
  return "◀ " .. p.label(prio.ref(p.list[p.idx])) .. " ▶"
end

-- the address the picker points at, if it resolves
local function pickerAddr(p)
  if p.typed ~= "" then return prio.resolve(p.typed, p.ctype) end
  if p.list[p.idx] == false then return prio.resolve(p.keep, p.ctype) end
  return p.list[p.idx] or nil
end

-- what to store for the current choice, or nil and a message
local function pickerRef(p)
  if p.typed ~= "" then
    local addr = prio.resolve(p.typed, p.ctype)
    if not addr then return nil, "Nothing matches '" .. p.typed .. "'" end
    return prio.names()[p.typed] and p.typed or prio.ref(addr)
  elseif p.list[p.idx] == false then
    return p.keep
  elseif p.list[p.idx] then
    return prio.ref(p.list[p.idx])
  end
  return nil, "Nothing selected"
end

local function pickerKey(p, code, c)
  if (code == keys.left or code == keys.right) and #p.list > 0 then
    p.typed = ""
    p.idx = (p.idx - 1 + (code == keys.left and -1 or 1)) % #p.list + 1
  elseif code == keys.back then
    p.typed = p.typed:sub(1, -2)
  elseif c and c:match("[%w%-_%.]") then
    p.typed = p.typed .. c
  end
end

---------------------------------------------------------------- edit form

-- Non-consumables are items, so naming one names it everywhere it appears,
-- not just in this entry. It is saved at once: a display name is a setting,
-- not part of the list, so cancelling the edit does not undo it.
local function nameNc(item)
  local key = prio.itemKey(item)
  local name = promptText("Name for " .. prio.itemId(item) .. ": ", prio.ncNames[key] or "")
  if name == nil then return "Naming cancelled" end
  prio.ncNames[key] = name ~= "" and name or nil
  local cfg = loadCfg(); cfg.ncNames = prio.ncNames; saveCfg(cfg)
  if name == "" then return "Cleared the name of " .. prio.itemId(item) end
  return "Named " .. prio.itemId(item) .. " '" .. name .. "'"
end

-- the NC field: one item at a time, with its id alongside a display name
local function ncFieldText(nc, idx)
  if not nc then return "(not read yet)" end
  if #nc == 0 then return "none - the subnet is empty" end
  local item = nc[idx]
  local text = prio.itemText(item, true)
  if prio.ncNames[prio.itemKey(item)] then text = text .. " (" .. prio.itemId(item) .. ")" end
  if #nc > 1 then text = "◀ " .. text .. " ▶  " .. idx .. "/" .. #nc end
  return text
end

local function ncDetail(nc)
  if not nc then return "(not read yet)" end
  if #nc == 0 then return "none - the subnet is empty" end
  local parts = {}
  for _, n in ipairs(nc) do parts[#parts + 1] = prio.itemText(n, true) end
  return table.concat(parts, ", ")
end

local function editForm(entry, title)
  local slice = picker(entry and entry.interface, prio.interfaceList(), "interface",
    sliceLabel, "(no ME interface connected)")
  local rs = picker(entry and entry.redstone, prio.redstoneList(), "redstone",
    redstoneLabel, "(no redstone I/O connected)")
  local pickers = { slice, rs }

  local sideList = { table.unpack(SIDES) }
  local sideIdx = 2 -- up
  if entry then
    local found = false
    for i, s in ipairs(sideList) do if s == entry.side then sideIdx = i; found = true end end
    if not found then sideList[#sideList + 1] = entry.side; sideIdx = #sideList end
  end

  -- An entry keeps the non-consumables it was saved with; picking a different
  -- slice reads that slice's subnet instead. Coming back to the slice the
  -- entry was saved with restores them, rather than reading the subnet again.
  -- Slices are compared by address, not by stored reference, so naming one
  -- (which changes the reference) is not mistaken for picking another.
  local savedNc = entry and entry.nc or nil
  local savedAddr = entry and prio.resolve(entry.interface, "interface") or nil
  local nc, ncAddr = savedNc, savedAddr
  local ncIdx = 1

  local field, msg = 1, ""
  W, H = gpu.getResolution()
  while true do
    local addr = pickerAddr(slice)
    if addr and addr ~= ncAddr then
      ncIdx = 1
      if addr == savedAddr then
        nc, ncAddr = savedNc, savedAddr
        msg = "Kept the stored non-consumables (C on the list rereads them)"
      else
        local got, err = prio.capture(addr)
        if got then
          nc, ncAddr = got, addr
          msg = "Read " .. #got .. " non-consumable" .. (#got == 1 and "" or "s") .. " from the slice"
        else
          nc, ncAddr, msg = nil, nil, tostring(err)
        end
      end
    end

    line(1, " " .. title, true)
    line(2, "")
    line(3, " Slice   : " .. pickerText(slice), field == 1)
    line(4, " Redstone: " .. pickerText(rs), field == 2)
    line(5, " Side    : ◀ " .. sideList[sideIdx] .. " ▶", field == 3)
    if nc and ncIdx > #nc then ncIdx = 1 end
    line(6, " NC      : " .. ncFieldText(nc, ncIdx), field == 4)
    line(7, "")
    line(8, field == 3 and " ←→ pick the output side"
      or field == 4 and ((nc and #nc > 1 and " ←→ pick an item. " or " ")
        .. "Ctrl+N: name it, empty clears the name")
      or " ←→ pick, or type name/prefix. Ctrl+N: name it")
    for y = 9, H - 3 do line(y, "") end
    line(H - 2, " " .. msg)
    line(H - 1, "")
    line(H, " Tab/↑↓ field  ←→ choose  Enter OK  Ctrl+X cancel", true)

    local ch, code, int = readKey()
    if int then return nil end
    local c = charOf(ch)
    msg = ""
    if code == keys.x and keyboard.isControlDown() then
      return nil
    elseif code == keys.n and keyboard.isControlDown() and field == 4 then
      if nc and #nc > 0 then
        msg = nameNc(nc[ncIdx])
      else
        msg = "This slice has no non-consumable to name"
      end
    elseif code == keys.n and keyboard.isControlDown() then
      local p = pickers[field]
      local addr = p and pickerAddr(p)
      if not p then
        msg = "Pick a slice or redstone I/O first"
      elseif not addr then
        msg = "Nothing picked to name"
      else
        local name, m = nameIO(addr)
        msg = m or ""
        if name then
          p.typed = ""
          if p.list[p.idx] == false then p.keep = name end
          for i, a in ipairs(p.list) do if a == addr then p.idx = i end end
        end
      end
    elseif code == keys.tab or code == keys.down then
      field = field % 4 + 1
    elseif code == keys.up then
      field = (field - 2) % 4 + 1
    elseif code == keys.enter or code == keys.numpadenter then
      local sliceRef, sliceErr = pickerRef(slice)
      local rsRef, rsErr = pickerRef(rs)
      if not sliceRef then
        msg = "Slice: " .. sliceErr; field = 1
      elseif not rsRef then
        msg = "Redstone: " .. rsErr; field = 2
      else
        return { interface = sliceRef, redstone = rsRef, side = sideList[sideIdx], nc = nc or {} }
      end
    elseif field == 3 then
      if code == keys.left or code == keys.right then
        sideIdx = (sideIdx - 1 + (code == keys.left and -1 or 1)) % #sideList + 1
      end
    elseif field == 4 then
      if (code == keys.left or code == keys.right) and nc and #nc > 1 then
        ncIdx = (ncIdx - 1 + (code == keys.left and -1 or 1)) % #nc + 1
      end
    else
      pickerKey(pickers[field], code, c)
    end
  end
end

---------------------------------------------------------------- actions

local function load()
  prio.forget() -- pick up blocks renamed since the editor opened
  local ok, list, exists = pcall(prio.read)
  if not ok then
    status = tostring(list)
    entries = {}
    return false
  end
  entries = list
  dirty = false
  status = exists and "" or ("New file: " .. prio.path)
  return true
end

function save()
  local ok, err = prio.write(entries)
  if ok then
    dirty = false
    status = "Saved " .. #entries .. " entries, service updated"
  else
    status = "Save failed: " .. tostring(err)
  end
end

local function move(delta)
  local j = sel + delta
  if not entries[sel] or j < 1 or j > #entries then return end
  entries[sel], entries[j] = entries[j], entries[sel]
  sel = j
  dirty = true
end

local function test()
  local e = entries[sel]
  if not e then return end
  local side = sides[e.side]
  local addr = prio.resolve(e.redstone, "redstone")
  if not side then status = "Unknown side: " .. e.side return end
  if not addr or not prio.connected(e.redstone, "redstone") then status = "Redstone I/O is not connected" return end
  status = "Testing: pulsing " .. e.side .. " for 1s..."
  drawList()
  local rs = component.proxy(addr)
  rs.setOutput(side, 15)
  os.sleep(1)
  rs.setOutput(side, 0)
  status = "Tested " .. sliceLabel(e.interface) .. " -> " .. e.side
end

-- read the slice's non-consumables again, after its contents changed for good
local function rescan(e)
  local nc, err = prio.capture(e.interface)
  if not nc then
    status = tostring(err)
    return
  end
  e.nc = nc
  dirty = true
  status = "Read " .. #nc .. " non-consumable" .. (#nc == 1 and "" or "s")
    .. (#nc > 0 and (": " .. ncDetail(nc)) or " - the subnet is empty")
end

local function main()
  local cfg = loadCfg()
  prio.showAddr = cfg.showAddr ~= false
  prio.ncNames = type(cfg.ncNames) == "table" and cfg.ncNames or {}
  zoom = tonumber(cfg.zoom) or 1
  if not ZOOM_ROWS[zoom] then zoom = 1 end
  applyZoom()
  if not load() then
    -- don't let a broken file be overwritten by accident
    status = status .. "  (fix the file or press R)"
  end
  while true do
    drawList()
    local ch, code, int = readKey(1) -- refresh once a second for live status
    if ch or code or int then
      local c = charOf(ch)
      c = c and c:lower()
      status = ""
      if int then c = "q" end

      if code == keys.up then
        if keyboard.isShiftDown() then move(-1) else sel = sel - 1 end
      elseif code == keys.down then
        if keyboard.isShiftDown() then move(1) else sel = sel + 1 end
      elseif c == "+" then move(-1)
      elseif c == "-" then move(1)
      elseif code == keys.home then sel = 1
      elseif code == keys["end"] then sel = #entries
      elseif code == keys.pageUp then sel = sel - (H - 5)
      elseif code == keys.pageDown then sel = sel + (H - 5)
      elseif code == keys.enter or code == keys.numpadenter or c == "e" then
        if entries[sel] then
          local e = editForm(entries[sel], "Edit entry #" .. sel)
          if e then entries[sel] = e; dirty = true end
        end
      elseif c == "a" or code == keys.insert then
        local e = editForm(nil, "Add entry")
        if e then
          local at = (#entries == 0) and 1 or sel + 1
          table.insert(entries, at, e)
          sel = at
          dirty = true
        end
      elseif (c == "d" or code == keys.delete) and entries[sel] then
        drawList()
        if ask("Delete entry #" .. sel .. " (" .. sliceLabel(entries[sel].interface) .. ")?") then
          table.remove(entries, sel)
          dirty = true
        end
      elseif c == "c" and entries[sel] then
        rescan(entries[sel])
      elseif c == "t" then
        test()
      elseif c == "s" then
        save()
      elseif c == "r" then
        if not dirty or (drawList() or ask("Discard unsaved changes?")) then load() end
      elseif c == "h" then
        toggleAddr()
      elseif c == "z" then
        nextZoom()
      elseif c == "q" then
        if not dirty then return end
        drawList()
        if ask("Save changes before quitting?") then save() end
        return
      end
    end
  end
end

local ok, err = pcall(main)
pcall(gpu.setResolution, origW, origH)
gpu.setForeground(fg0)
gpu.setBackground(bg0)
term.clear()
if not ok then io.stderr:write(tostring(err) .. "\n") end