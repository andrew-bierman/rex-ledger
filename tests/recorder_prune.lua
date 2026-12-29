-- Checks that the recorder applies retention every day it runs, not only when
-- it starts. Run in Rex's own Lua:
--
--   rex do tests/recorder_prune.lua dir=EMPTY_SCRATCH_DIR
--
-- tests/store-e2e.sh runs it on the disposable server. The files are real; the
-- clock, the terminal calls and rex.on are stubs, so a month passes at once.
local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]*$")
local dir = assert(rex.args.dir, "dir=... is required")
package.path = here .. "/../lua/?.lua;" .. here .. "/../lua/?/init.lua;" .. package.path
local store = require("rex_ledger.store")
local config = require("rex_ledger.config")
local recorder = require("rex_ledger.recorder")

local failures = 0
local function check(name, cond, detail)
  if not cond then failures = failures + 1 end
  print((cond and "ok    " or "FAIL  ") .. name .. (not cond and detail ~= nil and (": " .. tostring(detail)) or ""))
end

local function write(path, text, mode)
  local f = assert(io.open(path, mode or "w"))
  assert(f:write(text))
  assert(f:close())
end
local function read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

-- The clock. Every case starts at noon today, so that neither midnight nor a
-- clock change during the test moves a file across the retention limit.
local real_os = os
local today = real_os.date("*t")
local function noon(days) -- noon, `days` days from today
  return real_os.time({ year = today.year, month = today.month, day = today.day + days, hour = 12 })
end
local fake_now = noon(0)
_G["os"] = setmetatable({
  time = function(t)
    if t then return real_os.time(t) end
    return fake_now
  end,
}, { __index = real_os })
local function day(n) return store.day_of(noon(n)) end

-- What the recorder asks of Rex.
local real = { on = rex.on, log = rex.log, call = rex.call, exec = rex.exec, count_lines = store.count_lines }
local handler, logs, listings, break_ls = nil, {}, 0, false
rex.on = function(_, fn) handler = fn end
rex.log = function(level, text) logs[#logs + 1] = level .. " " .. text end
rex.call = function(method)
  if method:find("format", 1, true) then return { content = "$ echo hi\nhi\n$" } end
  return nil, "unexpected " .. method
end
rex.exec = function(argv, ...)
  if argv[1] == "ls" then -- only prune lists directories here
    listings = listings + 1
    if break_ls then error("ls is broken", 0) end
  end
  return real.exec(argv, ...)
end

local function logged(text)
  local n = 0
  for _, l in ipairs(logs) do
    if l:find(text, 1, true) then n = n + 1 end
  end
  return n
end

local function fresh(name, retention, snippet_retention)
  fake_now, handler, logs, listings, break_ls = noon(0), nil, {}, 0, false
  local cfg = config.merge({
    dir = dir .. "/" .. name, view_dir = dir .. "/" .. name .. "/view", snippets = true,
    retention_days = retention, snippet_retention_days = snippet_retention,
  })
  assert(store.private_tree(cfg))
  return cfg
end
local function command(id, block)
  return rex.json.encode({ v = 1, kind = "command", id = id, ts = fake_now * 1000, dur_ms = 0, exit = 0, cmd = "echo hi", cwd = "/", block = block }) .. "\n"
end
-- seed writes a command and a snippet day file for the n-th day from today.
local function seed(cfg, n)
  write(store.path(cfg, "commands", day(n)), command("seed" .. n, "seeded"))
  write(store.path(cfg, "snippets", day(n)), '{"v":1,"kind":"snippet","cmd_id":"seed' .. n .. '","text":"x"}\n')
end
local function has(cfg, kind, n) return read(store.path(cfg, kind, day(n))) ~= nil end
local function snippeted(cfg, n, id)
  local data = read(store.path(cfg, "snippets", day(n)))
  return data ~= nil and data:find('"' .. id .. '"', 1, true) ~= nil
end
local function start(cfg)
  local fine, err = pcall(recorder.run, cfg)
  if not fine or not handler then error("the recorder did not start: " .. tostring(err), 0) end
end
local function prompt(block) handler({ block_id = block, session_id = "s" }) end

local function cases()
  -- At start, then on the days after it.
  do
    local cfg = fresh("daily", 5, 5)
    for _, n in ipairs({ -6, -5, -4, 0 }) do seed(cfg, n) end
    start(cfg)
    check("start: day files past the retention are deleted", not has(cfg, "commands", -6) and not has(cfg, "snippets", -6))
    check("start: day files within it are kept", has(cfg, "commands", -5) and has(cfg, "snippets", -5) and has(cfg, "commands", 0))

    local before = listings
    prompt("b")
    check("same day: a prompt after the start does not prune again", listings == before, listings - before)

    fake_now = noon(1)
    prompt("b")
    check("next day: the first prompt deletes what is past the retention now", not has(cfg, "commands", -5) and not has(cfg, "snippets", -5))
    check("next day: the rest is kept", has(cfg, "commands", -4) and has(cfg, "snippets", -4) and has(cfg, "commands", 0))
    check("next day: the counts are logged", logged("info rex-ledger: pruned 1 command and 1 snippet day files") == 2, table.concat(logs, " | "))

    before = listings
    seed(cfg, -9)
    prompt("b")
    prompt("other")
    check("next day: later prompts do not prune again", listings == before and has(cfg, "commands", -9), listings - before)

    fake_now = noon(30)
    prompt("b")
    check("weeks later: everything old is gone", not has(cfg, "commands", -9) and not has(cfg, "commands", -4) and not has(cfg, "commands", 0)
      and not has(cfg, "snippets", 0))
  end

  -- The two settings are separate, but snippets never outlive their commands.
  do
    local cfg = fresh("snippets-first", 30, 3)
    seed(cfg, -3)
    start(cfg)
    check("snippet retention: kept at start", has(cfg, "snippets", -3))
    fake_now = noon(1)
    prompt("b")
    check("snippet retention: applied while running, commands kept", not has(cfg, "snippets", -3) and has(cfg, "commands", -3))

    for name, keep in pairs({ ["snippets-longer"] = 30, ["snippets-forever"] = 0 }) do
      cfg = fresh(name, 5, keep)
      seed(cfg, -5)
      start(cfg)
      check(name .. ": kept at start", has(cfg, "commands", -5) and has(cfg, "snippets", -5))
      fake_now = noon(1)
      prompt("b")
      check(name .. ": snippets go with their commands while running", not has(cfg, "commands", -5) and not has(cfg, "snippets", -5))
    end
  end

  -- 0 keeps everything, however long the recorder runs.
  do
    local cfg = fresh("keep-all", 0, 0)
    seed(cfg, -400)
    start(cfg)
    fake_now = noon(400)
    prompt("b")
    check("retention 0: nothing is deleted", has(cfg, "commands", -400) and has(cfg, "snippets", -400))
  end

  -- A prune that raises costs neither the recorder nor the snippet.
  do
    local cfg = fresh("broken", 5, 5)
    seed(cfg, -5)
    break_ls = true
    start(cfg)
    check("broken prune: the recorder starts all the same", logged("warn rex-ledger: cannot prune old day files: ls is broken") == 1, table.concat(logs, " | "))
    fake_now = noon(1)
    write(store.path(cfg, "commands", day(1)), command("c1", "b"))
    local fine, err = pcall(prompt, "b")
    check("broken prune: the handler does not raise", fine, err)
    check("broken prune: it is logged", logged("cannot prune old day files") == 2, table.concat(logs, " | "))
    check("broken prune: the snippet of that prompt is written", snippeted(cfg, 1, "c1"))
    prompt("b")
    check("broken prune: not tried again on the same day", logged("cannot prune old day files") == 2)
    break_ls = false
    fake_now = noon(2)
    prompt("b")
    check("broken prune: tried again the next day", not has(cfg, "commands", -5) and not has(cfg, "snippets", -5))
  end

  -- The per-day snippet counts go with their days. The table is local to the
  -- recorder; what shows is that a dropped day is counted from its file again.
  do
    local cfg = fresh("counts", 0, 0)
    local path, counted = store.path(cfg, "snippets", day(0)), 0
    store.count_lines = function(p)
      if p == path then counted = counted + 1 end
      return real.count_lines(p)
    end
    start(cfg)
    write(store.path(cfg, "commands", day(0)), command("k1", "b1") .. command("k2", "b2") .. command("k3", "b3"))
    prompt("b1")
    check("counts: the file is counted once", snippeted(cfg, 0, "k1") and counted == 1, counted)
    fake_now = noon(2)
    prompt("b2")
    check("counts: a day the poller still reads keeps its count", snippeted(cfg, 0, "k2") and counted == 1, counted)
    fake_now = noon(10)
    prompt("b3")
    check("counts: an older day is dropped, and counted again when needed", snippeted(cfg, 0, "k3") and counted == 2, counted)
  end
end

local fine, err = pcall(cases)
_G["os"] = real_os
rex.on, rex.log, rex.call, rex.exec, store.count_lines = real.on, real.log, real.call, real.exec, real.count_lines
check("every case ran", fine, err)

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
if failures > 0 then rex.stop(1) end
