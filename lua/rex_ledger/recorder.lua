-- The live recorder: stores an output snippet for each command the shell hook
-- recorded. Run it with `rex do recorder.lua --all` (see README). It is an
-- enricher: the hook alone already gives you a ledger without output.
--
-- Snippets are redacted (redact.lua), can be switched off (`snippets = false`
-- or REX_LEDGER_SNIPPETS=0), skip ignored commands and directories, are capped
-- per day, and old ones are pruned when the recorder starts and once a day
-- while it runs.
--
-- Docs: https://www.superlogical.com/rex/docs/automate/lua-events (rex.on)
--       https://www.superlogical.com/rex/docs/reference/events (terminal events)
local store = require("rex_ledger.store")
local capture = require("rex_ledger.capture")
local redact = require("rex_ledger.redact")

local M = {}

local MAX_DONE = 5000 -- remembered command ids (a ring: oldest forgotten first)
local MAX_QUEUE = 50 -- unsnippeted commands remembered per block
local MAX_BLOCKS = 200 -- blocks with a queue at once; a closed pane never drains its own
M.MAX_BLOCKS = MAX_BLOCKS
local COUNT_DAYS = 3 -- days a snippet count is kept: the poller reads back two days, one spare for DST

-- Data directories this process already records, so a second run() is a no-op.
local running = {}

-- command_word(line): the name of the command the line starts with, behind any
-- NAME=value assignments ("FOO=1 pass show" runs pass), without its directory.
-- The same rules as __rl_assign in hooks/ledger.sh.
local function command_word(line)
  local i = line:find("%S")
  while i do
    local _, e = line:find("^[%a_][%w_]*%+?=", i)
    if not e then break end
    local j = e + 1
    while j <= #line and not line:find("^%s", j) do
      local c, last = line:sub(j, j), nil
      if c == "'" then
        last = line:find("'", j + 1, true)
      elseif c == '"' then
        local k = j + 1
        while k <= #line and line:sub(k, k) ~= '"' do k = k + (line:sub(k, k) == "\\" and 2 or 1) end
        last = k
      elseif c == "\\" then
        last = j + 1
      elseif line:find("^%$%(", j) then
        last = line:find(")", j + 2, true)
      end
      j = (last or j) + 1
    end
    local after = line:find("%S", j)
    if not after then break end -- assignments only
    i = after
  end
  local word = i and line:match("^%S+", i)
  return word and word:match("([^/]*)$")
end

-- ignored(cfg, rec): the command's name or directory is on an opt-out list.
function M.ignored(cfg, rec)
  local word = command_word(rec.cmd or "")
  if word then
    for _, c in ipairs(cfg.ignore_cmds or {}) do
      if c == word then return true end
    end
  end
  local cwd = rec.cwd or ""
  for _, d in ipairs(cfg.ignore_dirs or {}) do
    -- A function result is used as is; a string replacement would read a "%"
    -- in $HOME as an escape and raise for every snippet.
    d = d:gsub("^~", function() return os.getenv("HOME") or "~" end):gsub("/+$", "")
    if d ~= "" and (cwd == d or cwd:sub(1, #d + 1) == d .. "/") then return true end
  end
  return false
end

-- scrub returns the redaction function for cfg (identity when switched off).
function M.scrub(cfg)
  return function(text)
    if cfg.redact then return redact.redact(text, cfg.redact_patterns) end
    return text
  end
end

-- A bounded "seen" set: remembers the last `max` ids.
local function ring(max)
  local set, order, head = {}, {}, 0
  return {
    has = function(id) return set[id] end,
    add = function(id)
      if set[id] then return end
      set[id] = true
      head = head + 1
      order[head] = id
      local old = order[head - max]
      if old then
        set[old] = nil
        order[head - max] = nil
      end
    end,
  }
end

-- run registers the handler. Top-level script code was seen to run twice in
-- one `rex do` process (docs do not say why), so `done` makes a second
-- registration harmless: a command is snippeted at most once.
-- `done` belongs to one run() call, so it cannot see what an earlier call
-- snippeted: a second run() for the same directory would add a second handler
-- with its own poller and write every snippet twice. `running` stops that.
function M.run(cfg)
  if not cfg.snippets then
    rex.log("info", "rex-ledger: snippets are switched off (snippets=false); recorder not started") -- docs: reference/lua rex.log
    return
  end
  for _, pat in ipairs(cfg.redact_patterns or {}) do
    local bad = redact.check_pattern(pat)
    if bad then error("rex-ledger: redact_patterns entry '" .. pat .. "' is not a valid Lua pattern: " .. bad, 0) end
  end
  if running[cfg.dir] then
    rex.log("info", "rex-ledger: the recorder is already running in this process for " .. cfg.dir .. "; not started again")
    return
  end
  -- The recorder never sees setup{}; show what it is actually running with.
  rex.log("info", string.format(
    "rex-ledger recorder: dir=%s redact=%s redact_patterns=%d ignore_cmds=%d ignore_dirs=%d snippet_bytes=%d max_snippets_per_day=%d (setup{} options do not reach this process; use REX_LEDGER_* env vars)",
    cfg.dir, tostring(cfg.redact), #(cfg.redact_patterns or {}), #(cfg.ignore_cmds or {}), #(cfg.ignore_dirs or {}),
    cfg.snippet_bytes, cfg.max_snippets_per_day))
  local ok, err = store.private_tree(cfg)
  if not ok then error("rex-ledger: cannot create " .. cfg.dir .. ": " .. tostring(err), 0) end
  local counts = {} -- day -> snippets written by this process (seeded from the file)
  local maintained -- the day maintain() last ran for

  -- maintain applies the retention settings and drops the counts of past days.
  -- It runs at start and at the first prompt of each new day: a recorder is
  -- left running for weeks, and pruning only at start kept every snippet on
  -- disk for as long as it ran. The day is remembered before the prune, so one
  -- that fails is tried again the next day and not at every prompt.
  local function maintain(day)
    maintained = day
    -- One key per day would otherwise stay for the life of the process. A late
    -- command of a dropped day only makes over_cap count its file again.
    local oldest = store.day_of(os.time() - COUNT_DAYS * 86400)
    for d in pairs(counts) do
      if d < oldest then counts[d] = nil end
    end
    -- A prune that raises must not take the snippets of this prompt with it.
    local fine, pruned = pcall(store.prune, cfg)
    if not fine then
      rex.log("warn", "rex-ledger: cannot prune old day files: " .. tostring(pruned))
    elseif pruned.commands + pruned.snippets > 0 then
      rex.log("info", string.format("rex-ledger: pruned %d command and %d snippet day files", pruned.commands, pruned.snippets))
    end
  end

  maintain(store.day_of(os.time()))
  running[cfg.dir] = true
  local poller = store.poller(cfg)
  local pending = {} -- block id -> queue (array) of command records not yet snippeted
  local npending, pending_seq = 0, 0 -- queues in `pending`; creation counter
  local done = ring(MAX_DONE) -- command id -> true

  local function over_cap(day)
    if not counts[day] then counts[day] = store.count_lines(store.path(cfg, "snippets", day)) end
    return counts[day] >= (cfg.max_snippets_per_day or math.huge)
  end

  local function snippet(ctx, rec, late)
    if done.has(rec.id) then return end
    done.add(rec.id)
    if M.ignored(cfg, rec) then return end
    if over_cap(rec._day) then
      if counts[rec._day] == (cfg.max_snippets_per_day or 0) then
        rex.log("warn", "rex-ledger: snippet cap reached for " .. rec._day .. "; no more snippets today")
        counts[rec._day] = counts[rec._day] + 1 -- warn once
      end
      return
    end
    local snip, serr = capture.tail(ctx.session_id, ctx.block_id, cfg.snippet_bytes, rec.cmd, M.scrub(cfg))
    if not snip then
      rex.log("warn", "rex-ledger: no snippet for " .. rec.id .. ": " .. tostring(serr)) -- docs: reference/lua rex.log
      return
    end
    local text = snip.text
    local row = {
      v = 1,
      kind = "snippet",
      cmd_id = rec.id,
      ts = os.time() * 1000,
      session = ctx.session_id,
      block = ctx.block_id,
      mode = "tail",
      anchored = snip.anchored,
      truncated = snip.truncated,
      -- late: other commands finished before this snippet was taken, so the
      -- text can hold their output instead of this command's.
      late = late or nil,
      redacted = cfg.redact or nil,
      total = snip.total,
      bytes = #text,
      text = text,
    }
    local wrote, werr = store.append(cfg, "snippets", rec._day, row)
    if not wrote and store.private_tree(cfg) then
      -- The data directory was deleted under the recorder. The hook makes its
      -- own directory again; do the same here instead of failing until a restart.
      wrote, werr = store.append(cfg, "snippets", rec._day, row)
    end
    if not wrote then
      rex.log("warn", "rex-ledger: cannot write snippet: " .. tostring(werr)) -- docs: reference/lua rex.log
    else
      counts[rec._day] = (counts[rec._day] or 0) + 1
    end
  end

  -- The hook reports its directory with OSC 7 at startup and after a command
  -- finishes, even if the directory stayed the same. It writes any command
  -- record before reporting, so the record is ready when this handler runs.
  -- docs: automate/lua-events rex.on; reference/events "Terminal Events"
  rex.on("terminal.pwd_changed", function(ctx)
    if not ctx.block_id then return end
    local day = store.day_of(os.time())
    if day ~= maintained then maintain(day) end
    for _, rec in ipairs(poller:poll()) do
      -- A row without a command text is no ledger entry (search skips it too),
      -- so a snippet for it could never be shown.
      if rec.block and type(rec.cmd) == "string" and not done.has(rec.id) then
        local q = pending[rec.block]
        if not q then
          pending_seq = pending_seq + 1
          q = { seq = pending_seq }
          pending[rec.block] = q
          npending = npending + 1
          -- A queue is emptied by its own block's next prompt event. A pane that
          -- closed first never sends one, so its queue would stay for the life
          -- of the process: forget the oldest queues past the limit.
          while npending > MAX_BLOCKS do
            local oldest
            for b, other in pairs(pending) do
              if not oldest or other.seq < pending[oldest].seq then oldest = b end
            end
            pending[oldest] = nil
            npending = npending - 1
          end
        end
        q[#q + 1] = rec
        if #q > MAX_QUEUE then table.remove(q, 1) end
      end
    end
    local q = pending[ctx.block_id]
    if not q or #q == 0 then return end
    pending[ctx.block_id] = nil
    npending = npending - 1
    -- One prompt, possibly several finished commands (a prompt returned late,
    -- or events were coalesced). Every one gets a snippet; all but the newest
    -- are marked late, because the pane now shows the newest one's output too.
    -- A record that makes snippet() raise (a hand-written row with a `cmd` that
    -- is not a string) must not take the rest of the queue with it.
    for i, rec in ipairs(q) do
      local fine, why = pcall(snippet, ctx, rec, i < #q)
      if not fine then
        rex.log("warn", "rex-ledger: no snippet for " .. tostring(rec.id) .. ": " .. tostring(why))
      end
    end
  end)
end

return M
