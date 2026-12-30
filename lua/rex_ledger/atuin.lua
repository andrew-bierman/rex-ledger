-- Backfill from Atuin (https://atuin.sh): reads its SQLite history through the
-- sqlite3 command, read-only, and appends each finished command to the ledger
-- as a version 1 "command" record. Run through import.lua; see docs/IMPORT.md.
--
-- Safe to run again: a record's id is "atuin." plus Atuin's own id, and ids the
-- ledger already has are skipped. Every line goes through store.append (one
-- write in append mode), so a shell recording at the same time is not disturbed.
local store = require("rex_ledger.store")
local redact = require("rex_ledger.redact")
local recorder = require("rex_ledger.recorder")

local M = {}

local DAY_MS = 86400 * 1000
local PREFIX = "atuin."
local MAX_CMD = 2000 -- the hook's default REX_LEDGER_MAX_CMD
local MAX_LINE = 4000 -- docs/DESIGN.md: longest record line, in bytes
local READ_CMD = 8000 -- characters of a command read before redaction
local SLACK_MS = 1000 -- Atuin and the hook stamp the end of one command a little apart
local TIMEOUT = 60 -- seconds for one sqlite3 run

local REQUIRED = { "id", "timestamp", "duration", "exit", "command", "cwd", "hostname" }

local function fail(msg) error("rex-ledger import: " .. msg, 0) end

local function env(name)
  local v = os.getenv(name)
  if v ~= nil and v ~= "" then return v end
  return nil
end

local function exists(path)
  local f = io.open(path, "r")
  if not f then return false end
  f:close()
  return true
end

-- options splits the script's arguments into the importer's own (checked here)
-- and the rest, which config.merge checks.
local OPTIONS = { db = "string", since_days = "number", all = "boolean", dry = "boolean", batch = "number" }

function M.options(args)
  local opts, rest = {}, {}
  for k, v in pairs(args or {}) do
    local want = OPTIONS[k]
    if not want then
      rest[k] = v
    else
      if type(v) ~= want then fail(string.format("option %s must be a %s, not a %s", k, want, type(v))) end
      if want == "number" and (v ~= math.floor(v) or v < 1) then fail("option " .. k .. " must be a whole number of 1 or more") end
      opts[k] = v
    end
  end
  if opts.db == "" then fail("option db must not be empty") end
  if (opts.batch or 1) > 1000 then fail("option batch must be 1000 or less") end
  return opts, rest
end

-- locate returns the path of Atuin's history database. A path that was asked
-- for by name is never replaced by a default one.
function M.locate(db)
  local home = os.getenv("HOME") or "."
  local asked = db or env("ATUIN_DB_PATH")
  if asked then
    if asked:sub(1, 2) == "~/" then asked = home .. asked:sub(2) end
    if not exists(asked) then fail("cannot open the Atuin database " .. asked) end
    return asked
  end
  local tried = {}
  if env("XDG_DATA_HOME") then tried[1] = env("XDG_DATA_HOME") .. "/atuin/history.db" end
  tried[#tried + 1] = home .. "/.local/share/atuin/history.db"
  tried[#tried + 1] = home .. "/.atuin/history.db"
  for _, path in ipairs(tried) do
    if exists(path) then return path end
  end
  fail("no Atuin database found (looked for " .. table.concat(tried, ", ") .. "); pass db=PATH")
end

-- query runs one statement and returns its rows. No shell reads the arguments,
-- and the SQL holds no text from outside this file, only whole numbers.
local function query(db, sql)
  -- A leading "-" would be read as an option, "file:" as a URI.
  local path = db:sub(1, 1) == "/" and db or ("./" .. db)
  -- -init /dev/null keeps ~/.sqliterc (.timer, .headers...) out of the output.
  -- docs: reference/lua rex.exec
  local r, err = rex.exec({ "sqlite3", "-init", "/dev/null", "-batch", "-readonly", "-json",
    "-cmd", ".timeout 5000", path, sql }, { timeout = TIMEOUT })
  if r == nil then fail("cannot run sqlite3, which the import needs on PATH: " .. tostring(err)) end
  if r.timed_out then fail("sqlite3 took more than " .. TIMEOUT .. " seconds on " .. db) end
  if not r.ok then
    local why = ((r.stderr or ""):gsub("%s+$", ""))
    if why:lower():find("unknown option", 1, true) then
      fail("this sqlite3 is too old: 3.33 or newer is needed for -json (" .. why .. ")")
    end
    fail("sqlite3 cannot read " .. db .. ": " .. (why ~= "" and why or "exit status " .. tostring(r.code)))
  end
  if not r.stdout:find("%S") then return {} end -- no rows print nothing at all
  -- pcall as in store.lua: the text comes from another program.
  local ok, rows, derr = pcall(rex.json.decode, r.stdout)
  if not ok then rows, derr = nil, rows end
  if type(rows) ~= "table" then fail("sqlite3 did not return JSON for " .. db .. ": " .. tostring(derr)) end
  return rows
end

-- columns returns the set of columns of the history table. Older Atuin
-- versions lack deleted_at, shell and author_kind.
local function columns(db)
  local have, any = {}, false
  for _, col in ipairs(query(db, "PRAGMA table_info(history)")) do
    if type(col.name) == "string" then have[col.name], any = true, true end
  end
  if not any then fail(db .. " has no history table; is it Atuin's history.db?") end
  for _, name in ipairs(REQUIRED) do
    if not have[name] then fail(db .. ": the history table has no column " .. name .. "; this Atuin version is not supported") end
  end
  return have
end

-- page_sql(have, limit) returns a function of the last rowid read. Atuin stores
-- nanoseconds, which do not fit a Lua number, so SQL divides them. A command
-- without a known duration has -1, which the division alone would turn to 0.
local function page_sql(have, limit)
  local head = "SELECT rowid AS rid, id, timestamp/1000000 AS ts_ms,"
    .. " CASE WHEN duration < 0 THEN -1 ELSE duration/1000000 END AS dur_ms, exit,"
    .. string.format(" substr(command,1,%d) AS command, length(command) > %d AS cut,", READ_CMD, READ_CMD)
    .. " cwd, hostname, "
    .. (have.deleted_at and "deleted_at IS NOT NULL" or "0") .. " AS deleted"
    .. (have.shell and ", shell" or "")
    .. (have.author_kind and ", author_kind" or "")
    .. " FROM history"
  return function(after)
    return string.format("%s WHERE rowid > %.0f ORDER BY rowid LIMIT %.0f", head, after, limit)
  end
end

-- cut returns at most n bytes of s, never ending inside a UTF-8 character, and
-- whether it cut anything.
local function cut(s, n)
  if #s <= n then return s, false end
  while n > 0 do
    local b = s:byte(n + 1)
    if b < 0x80 or b > 0xBF then break end
    n = n - 1
  end
  return s:sub(1, n), true
end

-- text(v, n): a string field of at most n bytes, or nil (absent) when empty.
local function text(v, n)
  if type(v) ~= "string" or v == "" then return nil end
  return (cut(v, n))
end

-- record maps a row to a command record whose line fits MAX_LINE. There is no
-- session and no block, so the recorder and the jump action leave it alone.
function M.record(cfg, row)
  local cmd = row.command
  -- Redact first, so a cut can never leave half a secret behind.
  if cfg.redact then cmd = redact.redact(cmd, cfg.redact_patterns) end
  -- Like the hook: control characters other than newline, return and tab go.
  cmd = cmd:gsub("%c", function(c)
    if c == "\n" or c == "\r" or c == "\t" then return c end
    return " "
  end)
  local hostname = type(row.hostname) == "string" and row.hostname or ""
  local host, user = hostname:match("^([^:]*):(.*)$")
  local agent = row.author_kind == 2 or row.author_kind == "agent"
  local rec = {
    v = 1,
    kind = "command",
    id = PREFIX .. row.id,
    ts = row.ts_ms,
    dur_ms = row.dur_ms,
    exit = row.exit,
    cwd = text(row.cwd, 512),
    host = text(host or hostname, 128),
    user = text(user, 128),
    shell = text(row.shell, 32),
    actor = agent and "agent" or "human",
    actor_src = "import:atuin",
  }
  local cap = MAX_CMD
  while cap > 0 do
    local part, was_cut = cut(cmd, cap)
    rec.cmd = part
    rec.trunc = was_cut or row.cut == 1
    -- docs: reference/lua rex.json.encode
    local line, err = rex.json.encode(rec)
    if not line then return nil, err end
    if #line <= MAX_LINE then return rec end
    cap = math.floor(cap * 3 / 4)
  end
  return nil, "the record does not fit in " .. MAX_LINE .. " bytes"
end

-- scan reads the ledger as it is: the set of ids imported before, and when the
-- first command that something else (the hook) recorded ended, or nil. All day
-- files are read, because a row can sit under another day than it would get now
-- (the time zone changed).
local function scan(cfg)
  local ids, first_end = {}, nil
  for _, day in ipairs(store.list_days(cfg, "commands")) do
    local path = store.path(cfg, "commands", day)
    local f, err = io.open(path, "r")
    -- Going on would import rows a second time.
    if not f then fail("cannot read " .. path .. ": " .. tostring(err)) end
    local data = f:read("*a") or ""
    f:close()
    -- Split with a plain find: see lines() in store.lua.
    local pos = 1
    while pos <= #data do
      local nl = data:find("\n", pos, true) or (#data + 1)
      local ok, rec = pcall(rex.json.decode, data:sub(pos, nl - 1))
      pos = nl + 1
      if ok and type(rec) == "table" and rec.kind == "command" then
        if type(rec.id) == "string" and rec.id:sub(1, #PREFIX) == PREFIX then
          ids[rec.id] = true
        elseif type(rec.ts) == "number" then
          local e = rec.ts + (type(rec.dur_ms) == "number" and rec.dur_ms or 0)
          if not first_end or e < first_end then first_end = e end
        end
      end
    end
  end
  return ids, first_end
end

-- private_file makes sure a day file exists and is mode 600 when it is new.
-- Append mode: a shell may create the same file at this moment.
local function private_file(path)
  if exists(path) then return end
  local f, err = io.open(path, "a")
  if not f then fail("cannot create " .. path .. ": " .. tostring(err)) end
  f:close()
  local r, cerr = rex.exec({ "chmod", "600", path })
  if r == nil or not r.ok then fail("cannot make " .. path .. " private: " .. tostring(cerr or (r and r.stderr))) end
end

local function valid(row, now_ms)
  return type(row.id) == "string" and row.id ~= "" and type(row.command) == "string" and row.command:find("%S") ~= nil
    and type(row.ts_ms) == "number" and row.ts_ms > 0 and type(row.dur_ms) == "number" and type(row.exit) == "number"
    -- A clock that was far ahead would file the row under a day no search reads.
    and row.ts_ms + row.dur_ms <= now_ms + DAY_MS
end

local function check_redaction(cfg)
  if not cfg.redact then return end
  for _, pat in ipairs(cfg.redact_patterns) do
    local bad = redact.check_pattern(pat)
    if bad then fail("redact_patterns entry '" .. pat .. "' is not a valid Lua pattern: " .. bad) end
  end
  -- Those are ERE for the shell hook. Leaving them out without a word would
  -- store what the user asked to have removed from command lines.
  if env("REX_LEDGER_REDACT_EXTRA") and #cfg.redact_patterns == 0 then
    fail("REX_LEDGER_REDACT_EXTRA is set, but only the shell hook can use its patterns;"
      .. " give the same shapes as Lua patterns in REX_LEDGER_REDACT_PATTERNS (see docs/IMPORT.md)")
  end
end

-- run(cfg, opts) imports and returns the summary import.lua prints.
-- opts: db (path), since_days, all (also what the hook may have recorded),
-- dry (only count), batch (rows per sqlite3 run). Raises on any failure; what
-- was written until then stays, and the next run goes on from there.
function M.run(cfg, opts)
  opts = opts or {}
  check_redaction(cfg)
  local db = M.locate(opts.db)
  local sql = page_sql(columns(db), opts.batch or 200)
  local known, first_end = scan(cfg)
  if opts.all then first_end = nil end

  local now = os.time()
  local since = opts.since_days and now * 1000 - opts.since_days * DAY_MS or nil
  -- The recorder's start and ledger_prune delete older day files (store.prune).
  local oldest_day
  if (cfg.retention_days or 0) > 0 then oldest_day = store.day_of(now - math.min(cfg.retention_days, 36500) * 86400) end

  local skipped = { deleted = 0, unfinished = 0, invalid = 0, too_old = 0, ignored = 0, recorded = 0, already_imported = 0 }
  local res = { db = db, dry = opts.dry == true, read = 0, imported = 0, days = 0, skipped = skipped }
  local touched = {}

  -- reason returns why a row is not imported, or nil and the day it belongs to:
  -- like the hook, the local day the command ended on.
  local function reason(row)
    if row.deleted == 1 then return "deleted" end
    -- Atuin writes -1 for what it does not know: both for a command that never
    -- reported its end, and the exit status alone for one `atuin import` read
    -- from a zsh history with durations. Stored, that would be a failed command.
    if type(row.dur_ms) == "number" and row.dur_ms < 0 then return "unfinished" end
    if type(row.exit) == "number" and row.exit < 0 then return "unfinished" end
    if not valid(row, now * 1000) then return "invalid" end
    if known[PREFIX .. row.id] then return "already_imported" end
    local end_ms = row.ts_ms + row.dur_ms
    local day = store.day_of(math.floor(end_ms / 1000))
    if (since and end_ms < since) or (oldest_day and day < oldest_day) then return "too_old" end
    if first_end and end_ms >= first_end - SLACK_MS then return "recorded" end
    if recorder.ignored(cfg, { cmd = row.command, cwd = type(row.cwd) == "string" and row.cwd or "" }) then return "ignored" end
    return nil, day
  end

  if not opts.dry then
    local ok, err = store.private_tree(cfg)
    if not ok then fail("cannot create " .. cfg.dir .. ": " .. tostring(err)) end
  end

  local after = -1
  while true do
    local rows = query(db, sql(after))
    if #rows == 0 then break end
    for _, row in ipairs(rows) do
      res.read = res.read + 1
      local why, day = reason(row)
      local rec
      if not why then
        rec = M.record(cfg, row)
        if not rec then why = "invalid" end
      end
      if why then
        skipped[why] = skipped[why] + 1
      else
        if not touched[day] then
          touched[day] = true
          res.days = res.days + 1
          if not opts.dry then private_file(store.path(cfg, "commands", day)) end
        end
        if not opts.dry then
          local ok, err = store.append(cfg, "commands", day, rec)
          if not ok then fail("cannot write " .. store.path(cfg, "commands", day) .. ": " .. tostring(err)) end
        end
        known[rec.id] = true
        res.imported = res.imported + 1
      end
    end
    local last = rows[#rows].rid
    if type(last) ~= "number" or last <= after then fail("sqlite3 returned rows out of order from " .. db) end
    after = last
  end
  return res
end

return M
