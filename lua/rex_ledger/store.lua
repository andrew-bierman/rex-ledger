-- Reading and writing the ledger files. The format is documented in
-- docs/DESIGN.md:
--   <dir>/commands/YYYY-MM-DD.jsonl   one "command" record per line (the hook)
--   <dir>/snippets/YYYY-MM-DD.jsonl   one "snippet" record per line (recorder)
--
-- Plain io is used for files: the Rex Lua API documents the full standard
-- library except io.popen and os.execute (docs: reference/lua, intro).
local M = {}

local DAY = 86400

local function day_of(ts) return os.date("%Y-%m-%d", ts) end

function M.path(cfg, kind, day) return string.format("%s/%s/%s.jsonl", cfg.dir, kind, day) end

-- Day strings to look at for a window of `days`, newest first. One extra day
-- on each side absorbs a timezone difference between the shell and the
-- process running this code.
local function day_names(days, now)
  local out = {}
  for i = -1, days + 1 do out[#out + 1] = day_of(now - i * DAY) end
  return out
end

local function decode(line)
  if line == "" then return nil end
  -- docs: reference/lua rex.json.decode
  local v = rex.json.decode(line)
  if type(v) ~= "table" then return nil end
  return v
end

-- read_file returns the decoded records of one file in file order. Lines that
-- do not parse (a torn write, a hand edit) are skipped.
local function read_file(path, day)
  local f = io.open(path, "r")
  if not f then return {} end
  -- Read the whole file and split it ourselves. In this Rex build (preview.22)
  -- f:lines() cuts a line longer than 4096 bytes into pieces, and snippet
  -- records are longer than that.
  local data = f:read("*a") or ""
  f:close()
  local out = {}
  for line in data:gmatch("[^\n]+") do
    local rec = decode(line)
    if rec then
      rec._day = day
      out[#out + 1] = rec
    end
  end
  return out
end

local function contains(hay, needle) return hay:lower():find(needle, 1, true) ~= nil end

-- search returns command records, newest first.
-- filter: query (substring of command or cwd), days, limit, failed, actor,
-- session, unique (keep only the newest of identical command+cwd).
function M.search(cfg, filter)
  filter = filter or {}
  local days = filter.days or cfg.days
  local limit = math.min(filter.limit or cfg.limit, 2000)
  local now = os.time()
  local since = (now - days * DAY) * 1000
  local query = filter.query and filter.query ~= "" and filter.query:lower() or nil
  local seen, out = {}, {}
  for _, day in ipairs(day_names(days, now)) do
    local recs = read_file(M.path(cfg, "commands", day), day)
    table.sort(recs, function(a, b) return (a.ts or 0) > (b.ts or 0) end)
    for _, r in ipairs(recs) do
      local keep = r.kind == "command" and type(r.cmd) == "string" and (r.ts or 0) >= since
      if keep and filter.failed and (r.exit or 0) == 0 then keep = false end
      if keep and filter.actor and r.actor ~= filter.actor then keep = false end
      if keep and filter.session and r.session ~= filter.session then keep = false end
      if keep and query and not (contains(r.cmd, query) or contains(r.cwd or "", query)) then keep = false end
      if keep and filter.unique then
        local key = r.cmd .. "\0" .. (r.cwd or "")
        if seen[key] then keep = false else seen[key] = true end
      end
      if keep then
        out[#out + 1] = r
        if #out >= limit then return out end
      end
    end
  end
  return out
end

-- find returns the command record with this id, or nil.
function M.find(cfg, id, days)
  for _, day in ipairs(day_names(days or cfg.days, os.time())) do
    for _, r in ipairs(read_file(M.path(cfg, "commands", day), day)) do
      if r.kind == "command" and r.id == id then return r end
    end
  end
  return nil
end

-- snippet returns the newest snippet record written for a command record.
function M.snippet(cfg, rec)
  local found
  for _, s in ipairs(read_file(M.path(cfg, "snippets", rec._day), rec._day)) do
    if s.kind == "snippet" and s.cmd_id == rec.id then found = s end
  end
  return found
end

function M.mkdir(path)
  -- docs: reference/lua rex.exec
  local r, err = rex.exec({ "mkdir", "-p", path })
  if r == nil then return nil, err end
  if not r.ok then return nil, r.stderr end
  return true
end

-- append writes one record as one line, in one write call.
function M.append(cfg, kind, day, record)
  local f, err = io.open(M.path(cfg, kind, day), "a")
  if not f then return nil, err end
  -- docs: reference/lua rex.json.encode
  local line, eerr = rex.json.encode(record)
  if not line then
    f:close()
    return nil, eerr
  end
  f:write(line .. "\n")
  f:close()
  return true
end

-- Poller: returns command records that appeared in the day files since the
-- last poll. A file that exists when the poller is created is read from its
-- current end; a file that appears later is read from the start.
local Poller = {}
Poller.__index = Poller

local function size_of(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local n = f:seek("end")
  f:close()
  return n
end

function M.poller(cfg)
  local self = setmetatable({ cfg = cfg, offsets = {} }, Poller)
  for _, day in ipairs(day_names(1, os.time())) do
    local path = M.path(cfg, "commands", day)
    local n = size_of(path)
    if n then self.offsets[path] = n end
  end
  return self
end

function Poller:poll()
  local out = {}
  for _, day in ipairs(day_names(1, os.time())) do
    local path = M.path(self.cfg, "commands", day)
    local f = io.open(path, "r")
    if f then
      local offset = self.offsets[path] or 0
      local size = f:seek("end")
      if size < offset then offset = 0 end
      f:seek("set", offset)
      local data = f:read("*a") or ""
      f:close()
      -- Only whole lines; a partial last line is picked up next time.
      local last = data:match("^.*()\n")
      if last then
        self.offsets[path] = offset + last
        for line in data:sub(1, last):gmatch("[^\n]+") do
          local rec = decode(line)
          if rec and rec.kind == "command" then
            rec._day = day
            out[#out + 1] = rec
          end
        end
      end
    end
  end
  return out
end

M.day_of = day_of
return M
