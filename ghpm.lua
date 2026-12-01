-- ghpm: a lightweight pacman-style package manager for OpenComputers,
-- backed by a GitHub repository.  Run `ghpm -h` for usage.

local shell = require("shell")
local fs = require("filesystem")
local ser = require("serialization")
local component = require("component")

local REPO = "Mikecraft1224/oc-programs"
local BRANCH = "main"
local DB = "/etc/ghpm.db"      -- installed packages (local database)
local SYNC = "/etc/ghpm.sync"  -- cached copy of the remote manifest
local REF = "/etc/ghpm.ref"    -- commit the cached manifest came from

-- OpenOS shell.parse splits "-Syu" into opts.S, opts.y, opts.u
local args, opts = shell.parse(...)
local NOCONFIRM = opts.noconfirm
local NEEDED = opts.needed

---------------------------------------------------------------- helpers

local HELP = {
  main = [[
usage: ghpm <operation> [options] [packages]

  -S  install / sync     ghpm -Sh for options
  -R  remove             ghpm -Rh for options
  -Q  list installed     ghpm -Qh for options

examples:
  ghpm -Syu         refresh list, upgrade all
  ghpm -S prio      install a package
  ghpm -Ss [text]   search packages
  ghpm -Rs prio     remove + unused deps
  ghpm -Q           list installed

--noconfirm skips prompts. More: man ghpm]],

  S = [[
usage: ghpm -S [options] [packages]

  -y         refresh the package list
  -u         upgrade all installed packages
  -s [text]  search the package list
  -i <pkg>   show package info
  --needed   skip packages already up to date

examples:
  ghpm -Syu           refresh + upgrade all
  ghpm -Sy prio       refresh + install
  ghpm -S --needed a  install a if missing]],

  R = [[
usage: ghpm -R [options] <packages>

  -s   also remove dependencies that
       nothing else needs anymore

Refuses to remove a package that another
installed package depends on.

examples:
  ghpm -R prio    remove prio
  ghpm -Rs prio   remove prio + unused deps]],

  Q = [[
usage: ghpm -Q [options] [packages]

  -e   only explicitly installed
  -d   only installed as dependency
  -t   only those not required by others
  -u   only upgradable (after -Sy)
  -i   show details
  -l   list files

examples:
  ghpm -Q        all installed packages
  ghpm -Qdt      orphaned dependencies
  ghpm -Qi prio  details of prio]],
}

local function usage(op) print(HELP[op] or HELP.main) end

local function fail(msg) error(msg, 0) end

local function sorted(t)
  local r = {}
  for k in pairs(t) do r[#r + 1] = k end
  table.sort(r)
  return r
end

local function set(list)
  local r = {}
  for _, v in ipairs(list) do r[v] = true end
  return r
end

local function ver(v) return v ~= nil and tostring(v) or "?" end

local function needInternet()
  if not component.isAvailable("internet") then fail("no internet card found") end
end

local function httpGet(url, headers)
  needInternet()
  local internet = require("internet")
  local ok, res = pcall(function()
    local t = {}
    for chunk in internet.request(url, nil, headers) do t[#t + 1] = chunk end
    return table.concat(t)
  end)
  if not ok then return nil, tostring(res) end
  return res
end

-- newest commit on the branch; files at a commit URL are never served stale
local function latestCommit()
  local bust = tostring(os.time()) .. tostring(math.random(1, 999999999))
  local res = httpGet("https://api.github.com/repos/" .. REPO .. "/commits/" .. BRANCH .. "?nocache=" .. bust,
    { ["Accept"] = "application/vnd.github.sha", ["User-Agent"] = "ghpm", ["Cache-Control"] = "no-cache" })
  local sha = res and res:match("^%s*(%x+)%s*$")
  if sha and #sha == 40 then return sha end
end

local ref -- commit (or branch) that downloads come from
local function fetch(path)
  if not ref then
    local f = io.open(REF)
    ref = f and f:read("*l") or BRANCH
    if f then f:close() end
  end
  local res, err = httpGet("https://raw.githubusercontent.com/" .. REPO .. "/" .. ref .. "/" .. path)
  if not res then fail("failed retrieving " .. path .. " (" .. tostring(err) .. ")") end
  return res
end

local function readFile(path)
  local f = io.open(path)
  if not f then return nil end
  local d = f:read("*a"); f:close()
  return d
end

local function writeFile(path, data)
  fs.makeDirectory(fs.path(path))
  local f, err = io.open(path, "w")
  if not f then fail("cannot write " .. path .. ": " .. tostring(err)) end
  f:write(data); f:close()
end

local function confirm(question)
  if NOCONFIRM then return true end
  io.write(":: " .. question .. " [Y/n] ")
  local a = io.read()
  if a == nil then return false end
  a = a:lower()
  return a == "" or a:sub(1, 1) == "y"
end

---------------------------------------------------------------- databases

local function loadDB()
  local raw = readFile(DB)
  local d = raw and ser.unserialize(raw) or {}
  for k, v in pairs(d) do -- migrate older formats
    if v == true then v = { version = "?", auto = false }; d[k] = v end
    v.files = v.files or {}
    v.deps = v.deps or {}
  end
  return d
end

local function saveDB(d) writeFile(DB, ser.serialize(d)) end

local function parseManifest(src)
  local fn, err = load(src, "=manifest")
  if not fn then fail("invalid manifest: " .. tostring(err)) end
  local ok, m = pcall(fn)
  if not ok or type(m) ~= "table" then fail("invalid manifest: " .. tostring(m)) end
  return m
end

local sync
local function refresh()
  print(":: Synchronizing package database...")
  local commit = latestCommit()
  if not commit then
    print("warning: couldn't reach the GitHub API, using " .. BRANCH .. " (may be a few minutes behind)")
  end
  ref = commit or BRANCH
  local src = fetch("manifest.lua")
  sync = parseManifest(src) -- validate before caching
  writeFile(SYNC, src)
  writeFile(REF, ref)
  print(" package list at " .. (commit and ("commit " .. commit:sub(1, 7)) or BRANCH))

  -- a hand-downloaded ghpm registers itself, so -Syu keeps it updated
  local db = loadDB()
  if sync.ghpm and not db.ghpm then
    local files = {}
    for _, dst in pairs(sync.ghpm.files or {}) do files[#files + 1] = dst end
    db.ghpm = { version = "?", auto = false, files = files, deps = sync.ghpm.deps or {} }
    saveDB(db)
    print(" registered ghpm as installed (-Syu will update it)")
  end
end

local function getSync()
  if sync then return sync end
  local src = readFile(SYNC)
  if not src then refresh() return sync end
  sync = parseManifest(src)
  return sync
end

-- packages in install order, dependencies first
local function resolve(names, m)
  local order, done = {}, {}
  local function visit(name, stack, parent)
    if done[name] then return end
    if stack[name] then fail("dependency cycle detected at " .. name) end
    local pkg = m[name]
    if not pkg then
      if parent then fail("unable to satisfy dependency '" .. name .. "' required by " .. parent) end
      fail("target not found: " .. name)
    end
    stack[name] = true
    for _, d in ipairs(pkg.deps or {}) do visit(d, stack, name) end
    stack[name] = nil
    done[name] = true
    order[#order + 1] = name
  end
  for _, n in ipairs(names) do visit(n, {}) end
  return order
end

local function requiredBy(db, name, ignore)
  local r = {}
  for other, info in pairs(db) do
    if other ~= name and not (ignore and ignore[other]) then
      for _, d in ipairs(info.deps) do
        if d == name then r[#r + 1] = other break end
      end
    end
  end
  table.sort(r)
  return r
end

local function isUpgradable(m, name, inst)
  local p = m[name]
  return p ~= nil and (p.version == nil or p.version ~= inst.version)
end

---------------------------------------------------------------- install / remove

local function installPkg(db, m, name, auto)
  local pkg = m[name]
  print("installing " .. name .. " " .. ver(pkg.version) .. "...")
  local files, newSet = {}, {}
  for src, dst in pairs(pkg.files or {}) do
    writeFile(dst, fetch(src))
    files[#files + 1] = dst
    newSet[dst] = true
  end
  local old = db[name]
  if old then -- remove files the new version no longer ships
    for _, f in ipairs(old.files) do
      if not newSet[f] and fs.exists(f) then fs.remove(f) end
    end
  end
  db[name] = {
    version = pkg.version,
    auto = auto and (old == nil or old.auto), -- explicit stays explicit
    files = files,
    deps = pkg.deps or {},
  }
  saveDB(db) -- save after each package so an abort leaves a consistent db
end

local function removePkg(db, name)
  print("removing " .. name .. "...")
  for _, f in ipairs(db[name].files) do
    if fs.exists(f) then fs.remove(f) end
  end
  db[name] = nil
  saveDB(db)
end

local function printGroup(title, lines)
  if #lines == 0 then return end
  print(title .. " (" .. #lines .. "):")
  for _, l in ipairs(lines) do print("  " .. l) end
end

---------------------------------------------------------------- -S

local function syncSearch(m, db)
  local q = table.concat(args, " "):lower()
  for _, name in ipairs(sorted(m)) do
    local p = m[name]
    local desc = p.description or ""
    if q == "" or name:lower():find(q, 1, true) or desc:lower():find(q, 1, true) then
      local tag = ""
      if db[name] then
        tag = isUpgradable(m, name, db[name])
          and " [installed: " .. ver(db[name].version) .. "]" or " [installed]"
      end
      print(name .. " " .. ver(p.version) .. tag)
      if desc ~= "" then print("    " .. desc) end
    end
  end
end

local function syncInfo(m, db)
  if #args == 0 then fail("no targets specified") end
  for _, name in ipairs(args) do
    local p = m[name] or fail("package '" .. name .. "' was not found")
    print("Name         : " .. name)
    print("Version      : " .. ver(p.version))
    print("Description  : " .. (p.description or "None"))
    local deps = p.deps or {}
    print("Depends On   : " .. (#deps > 0 and table.concat(deps, "  ") or "None"))
    print("Installed    : " .. (db[name] and ("yes (" .. ver(db[name].version) .. ")") or "no"))
    print()
  end
end

local function opSync()
  if opts.y then refresh() end
  local m, db = getSync(), loadDB()

  if opts.s then return syncSearch(m, db) end
  if opts.i then return syncInfo(m, db) end
  if not opts.u and #args == 0 then
    if opts.y then return end -- plain -Sy
    fail("no targets specified (use -h for help)")
  end

  local plan, index = {}, {}
  local function add(name, auto, kind, from)
    local e = index[name]
    if e then
      if not auto then e.auto = false end
      return
    end
    e = { name = name, auto = auto, kind = kind, from = from }
    index[name] = e
    plan[#plan + 1] = e
  end

  if opts.u then
    local installed = {}
    for _, name in ipairs(sorted(db)) do
      if m[name] then installed[#installed + 1] = name
      else print("warning: " .. name .. " is not in the repo anymore -- skipping") end
    end
    for _, name in ipairs(resolve(installed, m)) do
      local inst = db[name]
      if not inst then add(name, true, "dep")
      elseif isUpgradable(m, name, inst) then add(name, inst.auto, "upgrade", inst.version) end
    end
  end

  if #args > 0 then
    local req = set(args)
    for _, name in ipairs(resolve(args, m)) do
      local inst = db[name]
      if req[name] then
        if not inst then add(name, false, "install")
        elseif isUpgradable(m, name, inst) then add(name, false, "upgrade", inst.version)
        elseif NEEDED then print("warning: " .. name .. "-" .. ver(inst.version) .. " is up to date -- skipping")
        else
          print("warning: " .. name .. "-" .. ver(inst.version) .. " is up to date -- reinstalling")
          add(name, false, "reinstall", inst.version)
        end
      elseif not inst then
        add(name, true, "dep")
      end
    end
  end

  if #plan == 0 then print(" there is nothing to do") return end

  print("resolving dependencies...")
  local groups = { install = {}, dep = {}, upgrade = {}, reinstall = {} }
  for _, e in ipairs(plan) do
    local v = ver(m[e.name].version)
    local line = e.name .. "  " .. ((e.kind == "upgrade") and (ver(e.from) .. " -> " .. v) or v)
    table.insert(groups[e.kind], line)
  end
  printGroup("Packages to install", groups.install)
  printGroup("Dependencies to install", groups.dep)
  printGroup("Packages to upgrade", groups.upgrade)
  printGroup("Packages to reinstall", groups.reinstall)
  print()
  if not confirm("Proceed with installation?") then print("aborted.") return end

  for _, e in ipairs(plan) do installPkg(db, m, e.name, e.auto) end
  print("done.")
end

---------------------------------------------------------------- -R

local function opRemove()
  if #args == 0 then fail("no targets specified (use -h for help)") end
  local db = loadDB()
  local targets, order, reason = {}, {}, {}

  for _, name in ipairs(args) do
    if not db[name] then fail("target not found: " .. name) end
    if not targets[name] then
      targets[name] = true
      order[#order + 1] = name
    end
  end

  if opts.s then -- recursively add dependencies nobody else needs
    local changed = true
    while changed do
      changed = false
      for _, name in ipairs(sorted(db)) do
        local info = db[name]
        if not targets[name] and info.auto then
          local wantedByTarget = false
          for t in pairs(targets) do
            for _, d in ipairs(db[t].deps) do
              if d == name then wantedByTarget = true end
            end
          end
          if wantedByTarget and #requiredBy(db, name, targets) == 0 then
            targets[name] = true
            order[#order + 1] = name
            reason[name] = "unneeded dependency"
            changed = true
          end
        end
      end
    end
  end

  print("checking dependencies...")
  for name in pairs(targets) do
    local users = requiredBy(db, name, targets)
    if #users > 0 then
      fail("failed to prepare transaction: " .. name .. " is required by " .. table.concat(users, ", "))
    end
  end

  local lines = {}
  for _, name in ipairs(order) do
    lines[#lines + 1] = name .. "  " .. ver(db[name].version)
      .. (reason[name] and ("  (" .. reason[name] .. ")") or "")
  end
  printGroup("Packages to remove", lines)
  print()
  if not confirm("Do you want to remove these packages?") then print("aborted.") return end

  for _, name in ipairs(order) do removePkg(db, name) end
  print("done.")
end

---------------------------------------------------------------- -Q

local function opQuery()
  local db = loadDB()
  local m = opts.u and getSync() or nil
  local names = (#args > 0) and args or sorted(db)

  local shown = 0
  for _, name in ipairs(names) do
    local inst = db[name]
    if not inst then fail("package '" .. name .. "' was not found") end
    local ok = true
    if opts.e and inst.auto then ok = false end
    if opts.d and not inst.auto then ok = false end
    if opts.t and #requiredBy(db, name) > 0 then ok = false end
    if opts.u and not isUpgradable(m, name, inst) then ok = false end

    if ok then
      shown = shown + 1
      if opts.i then
        local deps, req = inst.deps, requiredBy(db, name)
        print("Name           : " .. name)
        print("Version        : " .. ver(inst.version))
        print("Depends On     : " .. (#deps > 0 and table.concat(deps, "  ") or "None"))
        print("Required By    : " .. (#req > 0 and table.concat(req, "  ") or "None"))
        print("Install Reason : " .. (inst.auto and "Installed as a dependency for another package"
                                                   or "Explicitly installed"))
        print("Files          : " .. #inst.files)
        print()
      elseif opts.l then
        for _, f in ipairs(inst.files) do print(name .. " " .. f) end
      elseif opts.u then
        print(name .. " " .. ver(inst.version) .. " -> " .. ver(m[name] and m[name].version))
      else
        print(name .. " " .. ver(inst.version))
      end
    end
  end
  if shown == 0 and #args == 0 and not (opts.e or opts.d or opts.t or opts.u) then
    print("no packages installed")
  end
end

---------------------------------------------------------------- main

local ops = {}
if opts.S then ops[#ops + 1] = opSync end
if opts.R then ops[#ops + 1] = opRemove end
if opts.Q then ops[#ops + 1] = opQuery end

if opts.h or opts.help or #ops == 0 then
  if #ops == 0 and not (opts.h or opts.help) and (#args > 0 or next(opts)) then
    io.stderr:write("error: no operation specified (use -h for help)\n")
  else
    usage((opts.S and "S") or (opts.R and "R") or (opts.Q and "Q") or nil)
  end
  return
end
if #ops > 1 then
  io.stderr:write("error: only one operation may be used at a time\n")
  return
end

local ok, err = pcall(ops[1])
if not ok then io.stderr:write("error: " .. tostring(err) .. "\n") end
