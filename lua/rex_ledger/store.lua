-- Reading and writing the ledger files. The format is documented in
-- docs/DESIGN.md:
--   <dir>/commands/YYYY-MM-DD.jsonl   one "command" record per line (the hook)
--   <dir>/snippets/YYYY-MM-DD.jsonl   one "snippet" record per line (recorder)
--
-- Plain io is used for files: the Rex Lua API documents the full standard
-- library except io.popen and os.execute (docs: reference/lua, intro).
local M = {}

local DAY = 86400
local MAX_DAYS = 36500 -- keeps every date in four-digit years

local function day_of(ts) return os.date("%Y-%m-%d", ts) end

-- day_start_ms: local midnight at the start of a YYYY-MM-DD day, in epoch ms.
local function day_start_ms(day)
  local y, m, d = day:match("^(%d+)%-(%d+)%-(%d+)$")
  return os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 0 }) * 1000
end

function M.path(cfg, kind, day) return string.format("%s/%s/%s.jsonl", cfg.dir, kind, day) end

-- Day strings to look at for a window of `days`, newest first. One extra day
-- on each side absorbs a timezone difference between the shell and the
-- process running this code.
local function day_names(days, now)
  local out = {}
  -- Step from noon: 24 hours before 00:30 can be two dates ago when the clocks
  -- changed in between.
  local t = os.date("*t", now)
  for i = -1, days + 1 do
    out[#out + 1] = day_of(os.time({ year = t.year, month = t.month, day = t.day - i, hour = 12 }))
  end
  return out
end

-- window_days: the days to read for a search, newest first. A long window goes
-- by the files that exist instead of probing every date.
local function window_days(cfg, days, now)
  if days <= 60 then return day_names(days, now) end
  local oldest = day_of(now - (math.min(days, MAX_DAYS) + 1) * DAY)
  local out = {}
  for _, day in ipairs(M.list_days(cfg, "commands")) do
    if day >= oldest then out[#out + 1] = day end
  end
  table.sort(out, function(a, b) return a > b end)
  return out
end

-- lines iterates over the non-empty lines of data. It looks for the newlines
-- with a plain find: in this Rex build (1.0.1) a pattern gives up with
-- "pattern/input too complex" after about a million steps, so
-- gmatch("[^\n]+") raises on one line of 1 MB (a run of garbage after a crash,
-- a very large snippet) and takes every search of that file with it.
local function lines(data)
  local pos = 1
  return function()
    while pos <= #data do
      local nl = data:find("\n", pos, true) or (#data + 1)
      local line = data:sub(pos, nl - 1)
      pos = nl + 1
      if line ~= "" then return line end
    end
    return nil
  end
end

-- last_newline returns the index of the last "\n" in data at or before `from`
-- (default: the end), or nil. It walks back from there instead of matching
-- "^.*()\n", which hits the same pattern limit once a day file nears 1 MB.
local function last_newline(data, from)
  for i = from or #data, 1, -1 do
    if data:byte(i) == 10 then return i end
  end
  return nil
end

-- missing: an io.open error that only says the file is not there. Any other
-- (permission denied, say) means there is a file that cannot be read.
local function missing(err) return tostring(err):lower():find("no such file", 1, true) ~= nil end

-- The types of the fields that readers compare, add up or call string methods
-- on. A line can be valid JSON and still hold something else there (a hand
-- edit, another writer). Such a field is read as absent, so one odd row cannot
-- raise in every search, in the recorder's poller or half-way through a forget.
local FIELD_TYPES = {
  ts = "number", dur_ms = "number", exit = "number",
  id = "string", cmd = "string", cwd = "string", host = "string", actor = "string",
}

local function decode(line)
  if line == "" then return nil end
  -- docs: reference/lua rex.json.decode
  local ok, v = pcall(rex.json.decode, line)
  if not ok or type(v) ~= "table" then return nil end
  for field, want in pairs(FIELD_TYPES) do
    if v[field] ~= nil and type(v[field]) ~= want then v[field] = nil end
  end
  return v
end

-- read_file returns the decoded records of one file in file order, and how
-- many lines it had to skip. Lines that do not parse (a torn write, a hand
-- edit) are skipped, but counted so callers can say so. A file that is there
-- but cannot be opened counts as one skipped line; a missing one is normal.
local function read_file(path, day)
  local f, err = io.open(path, "r")
  if not f then return {}, missing(err) and 0 or 1 end
  -- Read the whole file and split it ourselves. In this Rex build (preview.22)
  -- f:lines() cuts a line longer than 4096 bytes into pieces, and snippet
  -- records are longer than that.
  local data = f:read("*a") or ""
  f:close()
  local out, skipped = {}, 0
  for line in lines(data) do
    local rec = decode(line)
    if rec then
      rec._day = day
      out[#out + 1] = rec
    else
      skipped = skipped + 1
    end
  end
  return out, skipped
end

local function contains(hay, needle) return hay:lower():find(needle, 1, true) ~= nil end

-- search returns command records, newest first, and the number of unreadable
-- lines it skipped in the day files it read.
-- filter: query (substring of command or cwd), days, limit, failed, actor,
-- cwd, block, host, exit, session (plus blocks, a set of block ids that also
-- count as that session), unique (keep only the newest of identical command+cwd).
function M.search(cfg, filter)
  filter = filter or {}
  local days = filter.days or cfg.days
  local limit = math.min(filter.limit or cfg.limit, 2000)
  local now = os.time()
  local since = (now - days * DAY) * 1000
  local query = filter.query and filter.query ~= "" and filter.query:lower() or nil
  local seen, out, skipped = {}, {}, 0
  local held = {} -- matching rows not returned yet

  -- flush moves the held rows that started at or after `floor` to out, newest
  -- first, and returns true once the limit is reached.
  local function flush(floor)
    table.sort(held, function(a, b) return (a.ts or 0) > (b.ts or 0) end)
    local rest = {}
    for _, r in ipairs(held) do
      if (r.ts or 0) < floor then
        rest[#rest + 1] = r
      else
        local key = filter.unique and (r.cmd .. "\0" .. (r.cwd or ""))
        if not key or not seen[key] then
          if key then seen[key] = true end
          out[#out + 1] = r
          if #out >= limit then return true end
        end
      end
    end
    held = rest
    return false
  end

  for _, day in ipairs(window_days(cfg, days, now)) do
    local recs, bad = read_file(M.path(cfg, "commands", day), day)
    skipped = skipped + bad
    for _, r in ipairs(recs) do
      local keep = r.kind == "command" and type(r.cmd) == "string" and (r.ts or 0) >= since
      if keep and filter.failed and (r.exit or 0) == 0 then keep = false end
      if keep and filter.actor and r.actor ~= filter.actor then keep = false end
      if keep and filter.cwd and filter.cwd ~= "" and r.cwd ~= filter.cwd then keep = false end
      if keep and filter.block and filter.block ~= "" and r.block ~= filter.block then keep = false end
      if keep and filter.host and filter.host ~= "" and r.host ~= filter.host then keep = false end
      if keep and filter.exit ~= nil and r.exit ~= filter.exit then keep = false end
      if keep and filter.session and r.session ~= filter.session
        and not (filter.blocks and r.block and filter.blocks[r.block]) then keep = false end
      if keep and query and not (contains(r.cmd, query) or contains(r.cwd or "", query)) then keep = false end
      if keep then held[#held + 1] = r end
    end
    -- A file holds the commands that ended on its day. One that ran past
    -- midnight can have started before commands in an older file, so it waits
    -- for them; what started on this day is newer than all of those.
    if #held > 0 and flush(day_start_ms(day)) then return out, skipped end
  end
  flush(-math.huge)
  return out, skipped
end

-- raw_field returns the raw JSON string between the quotes of field `key`
-- (without decoding escapes), true when the key was found, or nil and false
-- when the line does not have the key in the plain form this store writes.
-- Escaped quotes and backslashes inside other fields (snippet text is full of
-- them) do not look like keys once their quotes are escaped.
local function raw_field(line, key)
  local marker = '"' .. key .. '"'
  local at = 1
  while true do
    local pos = line:find(marker, at, true)
    if not pos then return nil, false end
    local i = pos + #marker
    while line:sub(i, i):match("%s") do i = i + 1 end
    if line:sub(i, i) == ":" then
      i = i + 1
      while line:sub(i, i):match("%s") do i = i + 1 end
      if line:sub(i, i) ~= '"' then return nil, true end
      local j = i + 1
      while j <= #line do
        local c = line:sub(j, j)
        if c == "\\" then
          j = j + 2
        elseif c == '"' then
          return line:sub(i + 1, j - 1), true
        else
          j = j + 1
        end
      end
      return nil, true
    end
    at = pos + #marker
  end
end

-- field_matches checks whether the raw value of `key` could equal `needle`.
-- If the raw value itself has escapes, only that string token is decoded so
-- \uXXXX and \" spellings still match exactly. A line without the key in a
-- plain shape falls back to decoding the whole line.
local function field_matches(line, key, needle)
  local raw, found = raw_field(line, key)
  if not found then return true end
  if raw == nil then return false end
  if raw == needle then return true end
  if raw:find("\\", 1, true) then
    local ok, value = pcall(rex.json.decode, '"' .. raw .. '"')
    return ok and value == needle
  end
  return false
end

-- scan_file decodes only lines whose raw `key` string could equal needle and
-- hands each record to fn. fn returns a result to stop the scan, or nil to
-- keep going.
local function scan_file(path, day, key, needle, fn)
  local f = io.open(path, "r")
  if not f then return nil end
  local data = f:read("*a") or ""
  f:close()
  for line in lines(data) do
    if not needle or field_matches(line, key, needle) then
      local rec = decode(line)
      if rec then
        rec._day = day
        local got = fn(rec)
        if got then return got end
      end
    end
  end
  return nil
end

-- shift_day moves a YYYY-MM-DD day by delta days. Noon avoids DST edges.
local function shift_day(day, delta)
  local y, m, d = day:match("^(%d+)%-(%d+)%-(%d+)$")
  if not y then return nil end
  return day_of(os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d) + delta, hour = 12 }))
end

-- id_day_hint reads the start_ms in a hook id (host.shellpid.start_ms). The
-- day file holds the command's completion day, which can be the next day after
-- a midnight spillover, so this is only an ordering hint; find and snippet
-- still fall back to every day for custom ids and long-running commands.
local function id_day_hint(id)
  if type(id) ~= "string" then return nil end
  local ms = id:match("%.(%d+)$")
  if not ms or #ms < 12 or #ms > 17 then return nil end
  local n = tonumber(ms)
  if not n then return nil end
  local ok, day = pcall(day_of, math.floor(n / 1000))
  return ok and day or nil
end

-- find returns the command record with this id, however old, or nil. The hook
-- id's timestamp hints which day file to try first, but a match in a newer day
-- file still wins when an id was duplicated across days.
function M.find(cfg, id)
  local needle = type(id) == "string" and id or nil
  local days = M.list_days(cfg, "commands")
  table.sort(days, function(a, b) return a > b end)
  local function scan_day(day)
    return scan_file(M.path(cfg, "commands", day), day, "id", needle, function(r)
      if r.kind == "command" and r.id == id and type(r.cmd) == "string" then return r end
    end)
  end
  local hint = id_day_hint(id)
  if hint then
    local rec = scan_day(hint)
    if rec then
      for _, day in ipairs(days) do
        if day > hint then
          local newer = scan_day(day)
          if newer then return newer end
        end
      end
      return rec
    end
  end
  for _, day in ipairs(days) do
    if day ~= hint then
      local rec = scan_day(day)
      if rec then return rec end
    end
  end
  return nil
end

-- snippet returns the newest snippet record written for a command record. A row
-- without a text (a hand edit) is none: the output action could not show it.
-- With a command day only that day is read; without one the timestamp hint and
-- every snippet day file are read oldest first so the newest write wins.
function M.snippet(cfg, rec)
  local days, seen = {}, {}
  local function add(day)
    if day and not seen[day] then
      seen[day] = true
      days[#days + 1] = day
    end
  end
  if rec._day then
    add(rec._day)
  else
    local hint
    if type(rec.ts) == "number" then
      local ok, day = pcall(day_of, math.floor(rec.ts / 1000))
      if ok then hint = day end
    end
    hint = hint or id_day_hint(rec.id)
    if hint then
      add(hint)
      add(shift_day(hint, 1))
      add(shift_day(hint, -1))
    end
    for _, day in ipairs(M.list_days(cfg, "snippets")) do add(day) end
    table.sort(days)
  end
  local needle = type(rec.id) == "string" and rec.id or nil
  local found
  for _, day in ipairs(days) do
    scan_file(M.path(cfg, "snippets", day), day, "cmd_id", needle, function(s)
      if s.kind == "snippet" and s.cmd_id == rec.id and type(s.text) == "string" then found = s end
    end)
  end
  return found
end

-- snippets returns the newest snippet record for each record in records, by
-- id, reading each snippet day file at most once. Used by ledger_list to add
-- snippets to a whole page of commands without rescanning the file per row.
function M.snippets(cfg, records)
  local by_day = {}
  local missing = {}
  for _, rec in ipairs(records) do
    if rec.id and rec._day then
      by_day[rec._day] = by_day[rec._day] or {}
      by_day[rec._day][rec.id] = true
    elseif rec.id then
      missing[#missing + 1] = rec
    end
  end
  local found = {}
  for day, ids in pairs(by_day) do
    local path = M.path(cfg, "snippets", day)
    local f = io.open(path, "r")
    if f then
      local data = f:read("*a") or ""
      f:close()
      for line in lines(data) do
        local s = decode(line)
        if s and s.kind == "snippet" and type(s.text) == "string" and ids[s.cmd_id] then
          s._day = day
          found[s.cmd_id] = s
        end
      end
    end
  end
  for _, rec in ipairs(missing) do
    local s = M.snippet(cfg, rec)
    if s then found[rec.id] = s end
  end
  return found
end

-- mkdir creates path (and parents). With private = true the directory is
-- mode 700, because the ledger holds command lines.
function M.mkdir(path, private)
  -- docs: reference/lua rex.exec
  local argv = { "mkdir", "-p" }
  if private then
    argv[#argv + 1] = "-m"
    argv[#argv + 1] = "700"
  end
  argv[#argv + 1] = path
  local r, err = rex.exec(argv)
  if r == nil then return nil, err end
  if not r.ok then return nil, r.stderr end
  if private then
    -- mkdir -m only sets the last component and ignores an existing one.
    r, err = rex.exec({ "chmod", "700", path })
    if r == nil then return nil, err end
    -- A directory that stays world-readable is not a private one.
    if not r.ok then return nil, r.stderr end
  end
  return true
end

-- private_tree makes the data directory and its kind directories private.
function M.private_tree(cfg)
  for _, d in ipairs({ cfg.dir, cfg.dir .. "/commands", cfg.dir .. "/snippets" }) do
    local ok, err = M.mkdir(d, true)
    if not ok then return nil, err end
  end
  return true
end

-- list_days returns the day names (YYYY-MM-DD) that have a file of this kind.
-- There is no directory listing in the Lua standard library, so `ls` runs.
-- With suffix ".tmp" it lists the days that have a leftover of a rewrite
-- instead (rewrite_without writes DAY.jsonl.tmp; a killed one leaves it there).
function M.list_days(cfg, kind, suffix)
  local r = rex.exec({ "ls", "-1", cfg.dir .. "/" .. kind })
  local days = {}
  if r == nil or not r.ok then return days end
  for name in r.stdout:gmatch("[^\n]+") do
    local day, rest = name:match("^(%d%d%d%d%-%d%d%-%d%d)%.jsonl(.*)$")
    if day and rest == (suffix or "") then days[#days + 1] = day end
  end
  return days
end

-- count_lines returns how many lines a file has (0 when it does not exist). A
-- last line without its newline counts: it holds data too.
function M.count_lines(path)
  local f = io.open(path, "r")
  if not f then return 0 end
  local data = f:read("*a") or ""
  f:close()
  local n = 0
  for _ in data:gmatch("\n") do n = n + 1 end
  if data ~= "" and data:sub(-1) ~= "\n" then n = n + 1 end
  return n
end

-- prune deletes day files older than the retention settings and old files in
-- the view directory. Returns a table of counts. A snippet cannot be found,
-- shown or forgotten by id once its command is gone, and it holds the command
-- line, so snippets are never kept longer than commands.
function M.prune(cfg)
  local now = os.time()
  local res = { commands = 0, snippets = 0, view = 0 }
  local keep_commands = tonumber(cfg.retention_days) or 0
  local keep_snippets = tonumber(cfg.snippet_retention_days) or 0
  if keep_commands > 0 and (keep_snippets <= 0 or keep_snippets > keep_commands) then keep_snippets = keep_commands end
  for kind, days in pairs({ commands = keep_commands, snippets = keep_snippets }) do
    days = math.min(days, MAX_DAYS)
    if days > 0 then
      local cutoff = day_of(now - days * DAY)
      for _, day in ipairs(M.list_days(cfg, kind)) do
        if day < cutoff and os.remove(M.path(cfg, kind, day)) then res[kind] = res[kind] + 1 end
      end
      -- What a killed rewrite left behind holds rows of that day: it goes too.
      for _, day in ipairs(M.list_days(cfg, kind, ".tmp")) do
        if day < cutoff then os.remove(M.path(cfg, kind, day) .. ".tmp") end
      end
    end
  end
  res.view = M.clean_view(cfg)
  return res
end

-- view_path is the file the output action shows for a command. The prefix
-- marks it as written here: view_dir is an option and may be a directory with
-- other files in it, so clean_view and forget delete by name, never the lot.
function M.view_path(cfg, id)
  return cfg.view_dir .. "/rex-ledger-" .. id:gsub("[^%w%.%-_]", "_") .. ".txt"
end

-- Before the prefix, view files were named ID.txt. Those are still cleaned up
-- when the name has the shape of a hook id (host.pid.start_ms).
local OLD_VIEW = "*.[0-9]*." .. string.rep("[0-9]", 13) .. ".txt"
local VIEW_FILES = { "(", "-name", "rex-ledger-*.txt", "-o", "-name", OLD_VIEW, ")" }

local function old_view_path(cfg, id)
  if not id:find("%.%d+%." .. string.rep("%d", 13) .. "$") then return nil end
  return cfg.view_dir .. "/" .. id:gsub("[^%w%.%-_]", "_") .. ".txt"
end

-- find_view runs find over the view files in view_dir with the given tests.
local function find_view(cfg, tests)
  local argv = { "find", cfg.view_dir, "-maxdepth", "1", "-type", "f" }
  for _, a in ipairs(VIEW_FILES) do argv[#argv + 1] = a end
  for _, a in ipairs(tests) do argv[#argv + 1] = a end
  -- docs: reference/lua rex.exec
  return rex.exec(argv)
end

-- clean_view deletes view files older than a day from the output view
-- directory and returns how many it removed.
function M.clean_view(cfg)
  local n = 0
  local r = find_view(cfg, { "-mtime", "+0", "-print", "-delete" })
  if r and r.ok then
    for _ in r.stdout:gmatch("[^\n]+") do n = n + 1 end
  end
  return n
end

-- read_from returns the bytes of a file from a 0-based offset ("" when it is gone).
-- When the file is there but cannot be opened, the error is the second result.
local function read_from(path, offset)
  local f, err = io.open(path, "r")
  if not f then return "", not missing(err) and err or nil end
  f:seek("set", offset)
  local data = f:read("*a") or ""
  f:close()
  return data
end

-- rewrite_without drops the lines of a day file for which drop(rec) is true
-- and returns how many it dropped. Lines that do not parse are always kept.
-- The file is rewritten next to the original and renamed over it; with dry
-- nothing is written. Raises, leaving the original alone, when any step fails.
local function rewrite_without(path, drop, dry)
  local data, rerr = read_from(path, 0)
  -- Not "nothing matches": the rows are still in there.
  if rerr then error("rex-ledger: cannot read " .. path .. ": " .. tostring(rerr), 0) end
  local complete = last_newline(data) or 0 -- a partial last line is copied below
  local keep, dropped = {}, 0
  for line in lines(data:sub(1, complete)) do
    local rec = decode(line)
    if rec and drop(rec) then
      dropped = dropped + 1
    else
      keep[#keep + 1] = line .. "\n"
    end
  end
  -- A last line without its newline is a write in progress, unless it already
  -- parses: then it is a whole record (a hand edit dropped the newline) that
  -- search shows, so forget must be able to drop it too.
  local tail = decode(data:sub(complete + 1))
  if tail and drop(tail) then
    dropped = dropped + 1
    complete = #data
  end
  if dropped == 0 or dry then return dropped end
  local tmp = path .. ".tmp"
  local out
  local function step(ok, err)
    if ok then return ok end
    -- A handle left open until the garbage collector runs stays open for as long
    -- as the long-lived recorder or Rex process does not collect it.
    if out and io.type(out) == "file" then out:close() end -- not after its own failed close
    os.remove(tmp)
    error("rex-ledger: cannot rewrite " .. path .. ", left as it was: " .. tostring(err), 0)
  end
  out = step(io.open(tmp, "w"))
  local mode, merr = rex.exec({ "chmod", "600", tmp })
  step(mode and mode.ok, merr or (mode and mode.stderr))
  step(out:write(table.concat(keep)))
  -- Rows that shells appended since the read. One written between this read and
  -- the rename is still lost; closing that gap needs a lock the hook takes too.
  -- Only the text: read_from's second value (nil, or an error) is no data.
  -- Passed on, nil raised out of write with the tmp file and its handle left,
  -- and an error message would have been written into the ledger.
  local appended, aerr = read_from(path, complete)
  step(aerr == nil, aerr)
  step(out:write(appended))
  step(out:close())
  step(os.rename(tmp, path))
  return dropped
end

-- forget removes ledger entries, their snippets and any file the output action
-- wrote for them. `match(rec)` picks command records; opts.all removes every
-- day file. With opts.dry only counts. Returns the counts and the set of
-- command ids matched (empty with opts.all). Every real run also removes what
-- killed rewrites left behind (DAY.jsonl.tmp): it holds copies of rows. With
-- opts.all, res.leftovers is how many such files there are.
function M.forget(cfg, match, opts)
  opts = opts or {}
  local res = { commands = 0, snippets = 0, files = 0 }
  local ids = {}
  local function drop_command(rec)
    if rec.kind == "command" and rec.id and match(rec) then
      ids[rec.id] = true
      return true
    end
    return false
  end
  local function drop_snippet(rec)
    return rec.kind == "snippet" and rec.cmd_id ~= nil and ids[rec.cmd_id] == true
  end
  for _, kind in ipairs({ "commands", "snippets" }) do -- in this order: ids come from commands
    local drop = kind == "commands" and drop_command or drop_snippet
    for _, day in ipairs(M.list_days(cfg, kind)) do
      local path = M.path(cfg, kind, day)
      local dropped
      if opts.all then
        dropped = M.count_lines(path)
        if not opts.dry then
          local ok, err = os.remove(path)
          if not ok then error("rex-ledger: cannot delete " .. path .. ": " .. tostring(err), 0) end
        end
      else
        dropped = rewrite_without(path, drop, opts.dry)
      end
      if dropped > 0 then
        res[kind] = res[kind] + dropped
        res.files = res.files + 1
      end
    end
    local stale = M.list_days(cfg, kind, ".tmp")
    if opts.all then res.leftovers = (res.leftovers or 0) + #stale end
    if not opts.dry then
      for _, day in ipairs(stale) do os.remove(M.path(cfg, kind, day) .. ".tmp") end
    end
  end
  if not opts.dry then
    if opts.all then
      find_view(cfg, { "-delete" })
    else
      for id in pairs(ids) do
        os.remove(M.view_path(cfg, id))
        local old = old_view_path(cfg, id)
        if old then os.remove(old) end
      end
    end
  end
  return res, ids
end

-- torn: the file's last line has no newline (a write cut short by a full disk
-- or a crash, or a hand edit). A record appended to it would be lost with it.
local function torn(path)
  local f = io.open(path, "r")
  if not f then return false end
  local last = f:seek("end", -1) and f:read(1) -- seek fails on an empty file
  f:close()
  return last ~= nil and last ~= false and last ~= "\n"
end

-- append writes one record as one line, in one write call.
function M.append(cfg, kind, day, record)
  -- docs: reference/lua rex.json.encode
  local line, eerr = rex.json.encode(record)
  if not line then return nil, eerr end
  local path = M.path(cfg, kind, day)
  if torn(path) then line = "\n" .. line end
  local f, err = io.open(path, "a")
  if not f then return nil, err end
  local wrote, werr = f:write(line .. "\n")
  local closed, cerr = f:close()
  if not wrote then return nil, werr end
  if not closed then return nil, cerr end
  return true
end

-- Poller: returns command records that appeared in the day files since the
-- last poll. A file that exists when the poller is created is read from its
-- current end; a file that appears later is read from the start.
--
-- ledger_forget rewrites day files, which moves everything after the deleted
-- rows. The file size cannot show that (new rows may already make up for the
-- old ones), so the poller remembers the last line it read and checks that it
-- is still in front of the offset. When it is not, the file is read again and
-- only commands that ended after the newest one seen are returned.
local Poller = {}
Poller.__index = Poller

local function end_ms(rec) return (rec.ts or 0) + (rec.dur_ms or 0) end

-- Last whole line of data, with its newline ("" when there is none).
local function last_line(data)
  local stop = last_newline(data)
  if not stop then return "" end
  local start = last_newline(data, stop - 1) or 0
  return data:sub(start + 1, stop)
end

function M.poller(cfg)
  -- newest starts from the rows already there, not from os.time: its whole
  -- seconds cannot tell a command just before the start from one just after.
  local self = setmetatable({ cfg = cfg, seen = {}, newest = 0 }, Poller)
  for _, day in ipairs(day_names(1, os.time())) do
    local path = M.path(cfg, "commands", day)
    local data = read_from(path, 0)
    if data ~= "" then
      self.seen[path] = { offset = last_newline(data) or 0, line = last_line(data) }
      for line in lines(data) do
        local rec = decode(line)
        if rec and rec.kind == "command" then self.newest = math.max(self.newest, end_ms(rec)) end
      end
    end
  end
  return self
end

function Poller:poll()
  local out = {}
  local newest = self.newest
  local days = day_names(1, os.time())
  for i = #days, 1, -1 do -- oldest first: the recorder takes the last as newest
    local day = days[i]
    local path = M.path(self.cfg, "commands", day)
    local seen = self.seen[path] or { offset = 0, line = "" }
    local data = read_from(path, seen.offset - #seen.line)
    local rewritten = data:sub(1, #seen.line) ~= seen.line
    if rewritten then
      data = read_from(path, 0)
      seen = { offset = 0, line = "" }
    else
      data = data:sub(#seen.line + 1)
    end
    -- Only whole lines; a partial last line is picked up next time.
    local last = last_newline(data)
    if last then
      self.seen[path] = { offset = seen.offset + last, line = last_line(data) }
      for line in lines(data:sub(1, last)) do
        local rec = decode(line)
        if rec and rec.kind == "command" and rec.id and not (rewritten and end_ms(rec) <= self.newest) then
          rec._day = day
          out[#out + 1] = rec
          newest = math.max(newest, end_ms(rec))
        end
      end
    elseif rewritten then
      self.seen[path] = nil
    end
  end
  self.newest = newest
  return out
end

M.day_of = day_of
return M
