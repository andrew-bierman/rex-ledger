-- Checks for the Atuin import (lua/rex_ledger/atuin.lua) against canned sqlite3
-- output, in Rex's own Lua:
--
--   rex do tests/import.lua dir=EMPTY_SCRATCH_DIR
--
-- tests/import-e2e.sh runs it on the disposable server.
local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]*$")
local dir = assert(rex.args.dir, "dir=... is required")
package.path = here .. "/../lua/?.lua;" .. here .. "/../lua/?/init.lua;" .. package.path
local store = require("rex_ledger.store")
local config = require("rex_ledger.config")
local atuin = require("rex_ledger.atuin")

-- A table, as in tests/unit.lua: a plain local counted in a closure was seen to
-- lose increments in a `rex do` script (docs/DESIGN.md, findings while building).
local state = { failures = 0 }
local function check(name, cond, detail)
  if not cond then state.failures = state.failures + 1 end
  print((cond and "ok    " or "FAIL  ") .. name .. (not cond and detail ~= nil and (": " .. tostring(detail)) or ""))
end
local function write(path, data, mode)
  local f = assert(io.open(path, mode or "w"))
  assert(f:write(data))
  assert(f:close())
end
local function read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end
local function fresh(name, opts)
  opts = opts or {}
  opts.dir = dir .. "/" .. name
  opts.redact_patterns = opts.redact_patterns or {}
  opts.ignore_cmds = opts.ignore_cmds or {}
  opts.ignore_dirs = opts.ignore_dirs or {}
  return config.merge(opts)
end
-- records returns every command record in the ledger by id, and how many there are.
local function records(cfg)
  local out, n = {}, 0
  for _, day in ipairs(store.list_days(cfg, "commands")) do
    for line in (read(store.path(cfg, "commands", day)) or ""):gmatch("[^\n]+") do
      local rec = assert(rex.json.decode(line))
      rec._day, rec._bytes = day, #line
      out[rec.id] = rec
      n = n + 1
    end
  end
  return out, n
end

-- A stand-in for sqlite3: PRAGMA answers with the columns, SELECT with a page of
-- `rows` (each gets its position as rowid). Everything else really runs.
local OLD = { "id", "timestamp", "duration", "exit", "command", "cwd", "session", "hostname" }
local NEW = { "id", "timestamp", "duration", "exit", "command", "cwd", "session", "hostname", "deleted_at", "author", "intent", "shell", "author_kind" }
local real_exec = rex.exec
local db = dir .. "/history.db"
write(db, "stand-in")
local fake = { columns = NEW, rows = {}, selects = 0 }
rex.exec = function(argv, ...)
  if argv[1] ~= "sqlite3" then return real_exec(argv, ...) end
  fake.argv = argv
  if fake.result then return fake.result, fake.err end
  if fake.missing then return nil, "executable file not found in $PATH" end
  local sql, out = argv[#argv], {}
  if sql:find("^PRAGMA") then
    for _, name in ipairs(fake.columns) do out[#out + 1] = { name = name } end
  else
    fake.sql, fake.selects = sql, fake.selects + 1
    local after, limit = tonumber(sql:match("rowid > (%-?%d+)")), tonumber(sql:match("LIMIT (%d+)"))
    for i, r in ipairs(fake.rows) do
      if i > after and #out < limit then
        r.rid = i
        out[#out + 1] = r
      end
    end
  end
  return { ok = true, code = 0, stderr = "", stdout = #out > 0 and rex.json.encode(out) .. "\n" or "" }
end

-- Noon ten days ago: a day either side stays within every default window.
local t = os.date("*t")
local noon = os.time({ year = t.year, month = t.month, day = t.day - 10, hour = 12 }) * 1000
local function row(id, cmd, over)
  local r = { id = id, ts_ms = noon, dur_ms = 1500, exit = 0, command = cmd, cut = 0, cwd = "/srv/app", hostname = "box:alice", deleted = 0 }
  for k, v in pairs(over or {}) do r[k] = v end
  return r
end
local function run(cfg, rows, opts)
  fake.rows, fake.selects = rows, 0
  opts = opts or {}
  opts.db = db
  return atuin.run(cfg, opts)
end
-- fails(f, text): f raises and the message mentions text.
local function fails(want, f, ...)
  local ok, err = pcall(f, ...)
  return not ok and tostring(err):find(want, 1, true) ~= nil, ok and "did not raise" or err
end

-- Mapping.
do
  local cfg = fresh("map")
  fake.columns = NEW
  local res = run(cfg, {
    row("a", "make test", { exit = 2, shell = "zsh", author_kind = 1 }),
    row("b", "ls", { author_kind = 2 }),
    row("c", "pwd", { hostname = "lonely" }),
  })
  local recs, n = records(cfg)
  local a, b, c = recs["atuin.a"], recs["atuin.b"], recs["atuin.c"]
  check("map: three rows give three records", n == 3 and res.imported == 3 and res.read == 3 and res.days == 1, rex.json.encode(res))
  check("map: the fields of a record", a and a.v == 1 and a.kind == "command" and a.ts == noon and a.dur_ms == 1500 and a.exit == 2
    and a.cmd == "make test" and a.trunc == false and a.cwd == "/srv/app" and a.shell == "zsh", a and rex.json.encode(a))
  check("map: host:user is split", a and a.host == "box" and a.user == "alice")
  check("map: a host name without a user", c and c.host == "lonely" and c.user == nil)
  check("map: author_kind 2 is an agent, anything else a human", a and a.actor == "human" and b.actor == "agent" and c.actor == "human")
  check("map: the source is marked", a and a.actor_src == "import:atuin")
  check("map: no session and no block", a and a.session == nil and a.block == nil)
  local found = store.search(cfg, { days = 30 })
  check("map: search finds the rows", #found == 3, #found)
  local argv = table.concat(fake.argv, " ")
  check("map: sqlite3 is opened read-only", argv:find(" -readonly ", 1, true) ~= nil, argv)
  check("map: ...and does not read ~/.sqliterc", argv:find(" -init /dev/null ", 1, true) ~= nil, argv)
end

-- Schemas.
do
  fake.columns = OLD
  local cfg = fresh("old-schema")
  local res = run(cfg, { row("a", "ls") })
  check("schema: an old database is read", res.imported == 1)
  check("schema: ...without asking for columns it lacks", not fake.sql:find("deleted_at", 1, true) and not fake.sql:find("author_kind", 1, true)
    and not fake.sql:find("shell", 1, true), fake.sql)
  fake.columns = NEW
  run(fresh("new-schema"), {})
  check("schema: a new one is asked for them", fake.sql:find("deleted_at IS NOT NULL", 1, true) and fake.sql:find("author_kind", 1, true)
    and fake.sql:find(", shell", 1, true), fake.sql)
  check("schema: nanoseconds are divided in SQL", fake.sql:find("timestamp/1000000", 1, true) and fake.sql:find("duration/1000000", 1, true))
  fake.columns = {}
  check("schema: no history table is an error", fails("no history table", run, cfg, {}))
  fake.columns = { "id", "timestamp" }
  check("schema: a missing column is an error", fails("no column duration", run, cfg, {}))
  fake.columns = NEW
end

-- Redaction and length.
do
  local cfg = fresh("redact", { redact_patterns = "ZZ%d+" })
  local token = "ghp_" .. string.rep("a1", 18)
  run(cfg, {
    row("a", "export GITHUB_TOKEN=" .. token),
    row("b", "echo ZZ12345"),
    row("c", "echo " .. string.rep("x", 1975) .. " --password hunter2hunter2 " .. string.rep("y", 200)),
  })
  local recs = records(cfg)
  local all = read(store.path(cfg, "commands", recs["atuin.a"]._day))
  check("redact: a token never reaches the file", not all:find(token, 1, true) and recs["atuin.a"].cmd:find("[REDACTED]", 1, true), recs["atuin.a"].cmd)
  check("redact: redact_patterns apply", recs["atuin.b"].cmd == "echo [REDACTED]", recs["atuin.b"].cmd)
  check("redact: a cut leaves no half of a secret", not all:find("hunter", 1, true) and recs["atuin.c"].trunc == true)

  cfg = fresh("plain", { redact = false })
  run(cfg, { row("a", "export GITHUB_TOKEN=" .. token) })
  check("redact: redact=false stores the command as typed", records(cfg)["atuin.a"].cmd:find(token, 1, true) ~= nil)
  check("redact: a malformed pattern stops the import", fails("not a valid Lua pattern", run, fresh("bad", { redact_patterns = "ZZ%d+[" }), {}))

  -- The environment is replaced the way tests/unit.lua does it: a stand-in for
  -- the global os table, which the modules look up at each call.
  local getenv, real_os = os.getenv, os
  local fake_os = setmetatable({ getenv = function(name)
    if name == "REX_LEDGER_REDACT_EXTRA" then return "ZZ[0-9]+" end
    return getenv(name)
  end }, { __index = os })
  local plain, ported = fresh("extra"), fresh("extra-ported", { redact_patterns = "ZZ%d+" })
  _G["os"] = fake_os
  local stubbed = os.getenv("REX_LEDGER_REDACT_EXTRA") == "ZZ[0-9]+"
  local refused, why = fails("REX_LEDGER_REDACT_EXTRA", run, plain, { row("a", "echo ZZ1") })
  local allowed, aerr = pcall(run, ported, { row("a", "echo ZZ1") })
  _G["os"] = real_os
  check("redact: the test's environment is in place", stubbed)
  check("redact: patterns only the hook can use stop the import", refused, why)
  check("redact: ...and nothing is written", #store.list_days(plain, "commands") == 0)
  check("redact: ...unless Lua patterns are given", allowed and (records(ported)["atuin.a"] or {}).cmd == "echo [REDACTED]", aerr)
end
do
  local cfg = fresh("length")
  local three = "\226\130\172" -- the euro sign
  run(cfg, {
    row("utf8", "echo " .. string.rep(three, 700)),
    row("escapes", string.rep('"\\', 1000)),
    row("cut", "echo short", { cut = 1 }),
    row("whole", string.rep("x", 2000)),
    row("control", "printf a\27b\nc\td"),
    row("cwd", "ls", { cwd = "/" .. string.rep("d", 3000) }),
  })
  local recs = records(cfg)
  local utf8cmd = recs["atuin.utf8"].cmd
  -- 5 bytes of "echo " and 665 characters of 3 bytes are exactly 2000.
  check("length: the limit is 2000 bytes", #utf8cmd == 2000 and recs["atuin.utf8"].trunc == true, #utf8cmd)
  check("length: a character is never cut in two", utf8cmd == "echo " .. string.rep(three, 665))
  check("length: 2000 bytes are not truncated", #recs["atuin.whole"].cmd == 2000 and recs["atuin.whole"].trunc == false)
  check("length: what SQL cut is marked", recs["atuin.cut"].trunc == true and recs["atuin.cut"].cmd == "echo short")
  check("length: control characters become spaces", recs["atuin.control"].cmd == "printf a b\nc\td", rex.json.encode(recs["atuin.control"].cmd))
  local longest = 0
  for _, r in pairs(recs) do longest = math.max(longest, r._bytes) end
  check("length: no line is over 4000 bytes, escapes included", longest <= 4000 and recs["atuin.escapes"].trunc == true, longest)
  check("length: a long directory is cut", #recs["atuin.cwd"].cwd == 512)
  -- One character off the boundary: the cut has to step back.
  local rec = atuin.record(cfg, row("off", "echo  " .. string.rep(three, 700)))
  check("length: the cut steps back to a whole character", rec.cmd == "echo  " .. string.rep(three, 664), #rec.cmd)
end

-- What is skipped.
do
  local cfg = fresh("skip", { ignore_cmds = "pass", ignore_dirs = "/private" })
  local future = (os.time() + 3 * 86400) * 1000
  local res = run(cfg, {
    row("ok", "ls"),
    row("deleted", "rm x", { deleted = 1 }),
    row("running", "sleep 1000", { dur_ms = -1, exit = -1 }),
    row("no-exit", "ls old", { dur_ms = 2000, exit = -1 }), -- atuin import from zsh
    row("empty", "  "),
    row("future", "ls", { ts_ms = future }),
    row("cmd", "FOO=1 pass show x"),
    row("dir", "ls", { cwd = "/private/x" }),
    row("ancient", "ls", { ts_ms = noon - 400 * 86400000 }),
  })
  local s = res.skipped
  local _, n = records(cfg)
  check("skip: only the plain row is imported", n == 1 and res.imported == 1 and res.read == 9, rex.json.encode(res))
  check("skip: deleted rows", s.deleted == 1, s.deleted)
  check("skip: rows without a duration or without an exit status", s.unfinished == 2, s.unfinished)
  check("skip: rows without a command or from the future", s.invalid == 2, s.invalid)
  check("skip: ignore_cmds and ignore_dirs", s.ignored == 2, s.ignored)
  check("skip: rows retention would delete", s.too_old == 1, s.too_old)
  check("skip: retention_days=0 keeps them", run(fresh("keep", { retention_days = 0 }), { row("ancient", "ls", { ts_ms = noon - 400 * 86400000 }) }).imported == 1)
  res = run(fresh("since"), { row("in", "ls"), row("out", "ls", { ts_ms = noon - 5 * 86400000 }) }, { since_days = 12 })
  check("skip: since_days", res.imported == 1 and res.skipped.too_old == 1, rex.json.encode(res))
end

-- Filing, running again, dry runs, paging.
do
  local cfg = fresh("days")
  local midnight = os.time({ year = t.year, month = t.month, day = t.day - 9, hour = 0 }) * 1000
  local before, after = store.day_of(midnight / 1000 - 1), store.day_of(midnight / 1000)
  local rows = { row("over", "make all", { ts_ms = midnight - 60000, dur_ms = 120000 }), row("under", "ls", { ts_ms = midnight - 60000, dur_ms = 1000 }) }

  local dry = run(cfg, rows, { dry = true })
  check("dry: counts what it would import", dry.dry == true and dry.imported == 2 and dry.days == 2, rex.json.encode(dry))
  check("dry: writes nothing", #store.list_days(cfg, "commands") == 0 and not real_exec({ "ls", cfg.dir }).ok)

  local res = run(cfg, rows)
  local recs = records(cfg)
  check("days: a command is filed under the day it ended", recs["atuin.over"]._day == after and recs["atuin.under"]._day == before)
  check("days: the summary counts them", res.days == 2 and res.dry == false)

  local path = store.path(cfg, "commands", after)
  local was = read(path)
  res = run(cfg, rows)
  check("again: a second run imports nothing", res.imported == 0 and res.skipped.already_imported == 2 and read(path) == was, rex.json.encode(res))
  rows[3] = row("new", "echo new", { ts_ms = midnight + 60000 })
  res = run(cfg, rows)
  check("again: only a new row is added", res.imported == 1 and read(path):sub(1, #was) == was, rex.json.encode(res))
  -- As if the time zone had changed since: the row is filed under another day.
  assert(os.rename(path, store.path(cfg, "commands", store.day_of(midnight / 1000 + 3 * 86400))))
  check("again: rows filed under another day are still known", run(cfg, rows).imported == 0)

  local many = {}
  for i = 1, 7 do many[i] = row("p" .. i, "echo " .. i) end
  res = run(fresh("pages"), many, { batch = 3 })
  check("pages: every row once", res.read == 7 and res.imported == 7, rex.json.encode(res))
  check("pages: batch is the page size", fake.selects == 4 and fake.sql:find("LIMIT 3", 1, true) ~= nil, fake.selects)
  res = run(fresh("twice"), { row("same", "ls"), row("same", "ls") })
  check("pages: one id is written once", res.imported == 1 and res.skipped.already_imported == 1)
end

-- Backfill: what the hook has recorded is not imported a second time.
do
  local function seeded(name)
    local cfg = fresh(name)
    assert(store.private_tree(cfg))
    write(store.path(cfg, "commands", store.day_of(noon / 1000)), "{torn\n" .. rex.json.encode({
      v = 1, kind = "command", id = "box.1." .. noon, ts = noon, dur_ms = 1500, exit = 0, cmd = "from the hook", cwd = "/" }) .. "\n")
    return cfg
  end
  local rows = {
    row("before", "ls", { ts_ms = noon - 3600000 }),
    row("same", "from the hook", { dur_ms = 1490 }), -- stamped a little earlier
    row("later", "ls", { ts_ms = noon + 3600000 }),
  }
  local cfg = seeded("backfill")
  local res = run(cfg, rows)
  check("backfill: stops at the first command of the hook", res.imported == 1 and res.skipped.recorded == 2, rex.json.encode(res))
  check("backfill: imported rows do not move that point", run(cfg, rows).skipped.recorded == 2)
  check("backfill: the hook's lines stay", read(store.path(cfg, "commands", store.day_of(noon / 1000))):find("from the hook", 1, true) ~= nil)
  res = run(seeded("backfill-all"), rows, { all = true })
  check("backfill: all=true takes every row", res.imported == 3 and res.skipped.recorded == 0, rex.json.encode(res))
end

-- Errors.
do
  local cfg = fresh("errors")
  fake.result = { ok = false, code = 1, stdout = "", stderr = "Error: database disk image is malformed\n" }
  check("error: sqlite3's own message is shown", fails("malformed", run, cfg, {}))
  fake.result = { ok = false, code = 1, stdout = "", stderr = "sqlite3: Error: unknown option: -json" }
  check("error: an old sqlite3 is named as such", fails("3.33 or newer", run, cfg, {}))
  fake.result = { ok = false, timed_out = true, code = -1, stdout = "", stderr = "" }
  check("error: a timeout", fails("took more than", run, cfg, {}))
  fake.result = { ok = true, code = 0, stdout = "not json", stderr = "" }
  check("error: output that is not JSON", fails("did not return JSON", run, cfg, {}))
  fake.result, fake.missing = nil, true
  check("error: no sqlite3", fails("needs on PATH", run, cfg, {}))
  fake.missing = nil
  check("error: a database that is not there", fails("cannot open the Atuin database", atuin.run, cfg, { db = dir .. "/none.db" }))
  check("error: nothing was written", #store.list_days(cfg, "commands") == 0)
end

-- Options.
do
  local opts, rest = atuin.options({ db = "/x", since_days = 7, all = true, dry = false, batch = 50, ignore_cmds = "pass" })
  check("options: the importer's own", opts.db == "/x" and opts.since_days == 7 and opts.all == true and opts.dry == false and opts.batch == 50)
  check("options: the rest goes to config.merge", rest.ignore_cmds == "pass" and rest.db == nil and next(rest, next(rest)) == nil)
  check("options: an unknown one is refused there", not pcall(config.merge, select(2, atuin.options({ sinse_days = 7 }))))
  for label, bad in pairs({ ["since_days=0"] = { since_days = 0 }, ["since_days=1.5"] = { since_days = 1.5 }, ["since_days=x"] = { since_days = "x" },
    ["batch=5000"] = { batch = 5000 }, ["dry=yes"] = { dry = "yes" }, ["db="] = { db = "" }, ["db=5"] = { db = 5 } }) do
    check("options: refuses " .. label, not pcall(atuin.options, bad))
  end
end

rex.exec = real_exec
print(state.failures == 0 and "ALL PASSED" or (state.failures .. " FAILED"))
if state.failures > 0 then rex.stop(1) end
