-- Defaults and option merging for rex-ledger.
--
-- The recorder is a separate `rex do` process, so it cannot see the options
-- passed to setup{}. Everything that matters to both sides (data directory,
-- snippet size) can therefore also be set with an environment variable, the
-- same one the shell hook reads.
local M = {}

local function env(name)
  local v = os.getenv(name)
  if v ~= nil and v ~= "" then return v end
  return nil
end

-- "a b c" -> {"a","b","c"}; sep is a Lua character class.
local function split(v, sep)
  local out = {}
  for part in (v or ""):gmatch("[^" .. sep .. "]+") do out[#out + 1] = part end
  return out
end

local warned = {}

-- env_number returns an integer env var, or default. A value that is not one
-- is reported, because "never" for a retention would otherwise mean 365.
local function env_number(name, default, min)
  local v = env(name)
  if v == nil then return default end
  local n = tonumber(v)
  if n and n == math.floor(n) and n >= min and n < 1e9 then return n end
  if not warned[name] then
    warned[name] = true
    -- docs: reference/lua rex.log (guarded: absent when run outside Rex)
    pcall(function()
      rex.log("warn", string.format("rex-ledger: %s=%s is not a whole number of %d or more; using %d", name, v, min, default))
    end)
  end
  return default
end

-- Options the recorder (a separate process) needs. setup{} cannot reach it, so
-- these are only honoured there through the env vars named above.
M.RECORDER_OPTIONS = { "redact", "redact_patterns", "snippets", "ignore_cmds", "ignore_dirs",
  "retention_days", "snippet_retention_days", "max_snippets_per_day", "snippet_bytes", "dir" }

-- Options whose default is nil, so they cannot be told apart from a typo by
-- looking at defaults().
local OPTIONAL = { key = true }

function M.defaults()
  local home = os.getenv("HOME") or "."
  local data = env("XDG_DATA_HOME") or (home .. "/.local/share")
  return {
    -- Where the hook and the recorder write. Env: REX_LEDGER_DIR.
    dir = env("REX_LEDGER_DIR") or (data .. "/rex-ledger"),
    -- How many days back search looks.
    days = 30,
    -- Most entries one search shows. rex.ui.pick takes at most 2000.
    limit = 500,
    -- Largest output snippet the recorder stores, in bytes.
    -- Env: REX_LEDGER_SNIPPET_BYTES.
    snippet_bytes = env_number("REX_LEDGER_SNIPPET_BYTES", 4000, 1),
    -- Pager used by the "output" action to show a snippet in a new window.
    pager = { "less", "-R" },
    -- Where the output action writes the file the pager shows.
    view_dir = (env("XDG_CACHE_HOME") or (home .. "/.cache")) .. "/rex-ledger/view",
    -- Secrets. Redaction is best effort (see README "Secrets and privacy").
    -- Env: REX_LEDGER_REDACT=0 turns it off.
    redact = env("REX_LEDGER_REDACT") ~= "0",
    -- Extra Lua patterns whose matches are replaced in snippets. A first
    -- capture, when present, is kept.
    -- Env: REX_LEDGER_REDACT_PATTERNS (one Lua pattern per line).
    redact_patterns = split(env("REX_LEDGER_REDACT_PATTERNS"), "\n"),
    -- false stops the recorder from storing output snippets at all.
    -- Env: REX_LEDGER_SNIPPETS=0.
    snippets = env("REX_LEDGER_SNIPPETS") ~= "0",
    -- Commands (first word) and directories (and below) the recorder never
    -- snippets; the hook reads the same env vars and never records them.
    -- Env: REX_LEDGER_IGNORE_CMDS (space separated), REX_LEDGER_IGNORE_DIRS (colon separated).
    ignore_cmds = split(env("REX_LEDGER_IGNORE_CMDS"), "%s"),
    ignore_dirs = split(env("REX_LEDGER_IGNORE_DIRS"), ":"),
    -- Retention, applied by the ledger_prune action, when the recorder starts
    -- and at the first prompt of each new day while it runs. Day files older
    -- than this are deleted. 0 keeps everything.
    -- Env: REX_LEDGER_RETENTION_DAYS, REX_LEDGER_SNIPPET_RETENTION_DAYS.
    retention_days = env_number("REX_LEDGER_RETENTION_DAYS", 365, 0),
    snippet_retention_days = env_number("REX_LEDGER_SNIPPET_RETENTION_DAYS", 30, 0),
    -- Most snippets the recorder writes per day.
    -- Env: REX_LEDGER_MAX_SNIPPETS_PER_DAY.
    max_snippets_per_day = env_number("REX_LEDGER_MAX_SNIPPETS_PER_DAY", 5000, 0),
    -- Optional key for the search action (same option name as rex-fzf-url), e.g. "ctrl+alt+h". nil binds nothing.
    key = nil,
  }
end

-- Separators for list options given as one string (`rex do recorder.lua
-- ignore_dirs=/a:/b`), the same as in their env vars.
local LISTS = { redact_patterns = "\n", ignore_cmds = "%s", ignore_dirs = ":", pager = "%s" }
local MINIMUM = { days = 1, limit = 1, snippet_bytes = 1,
  -- The same floor their env vars have (env_number above).
  retention_days = 0, snippet_retention_days = 0, max_snippets_per_day = 0 }

-- Nothing expands a "~/x" given in setup{} or a quoted env var, and as it is it
-- names a directory called "~" where Rex was started.
local function expand_home(path)
  local home = os.getenv("HOME")
  if home and (path == "~" or path:sub(1, 2) == "~/") then return home .. path:sub(2) end
  return path
end

-- merge returns defaults() with the keys of `opts` laid over them. Raises on
-- unknown options and on values of the wrong type.
function M.merge(opts)
  local cfg = M.defaults()
  for k, v in pairs(opts or {}) do
    if cfg[k] == nil and not OPTIONAL[k] then error("rex-ledger: unknown option " .. tostring(k), 0) end
    if LISTS[k] and type(v) == "string" then v = split(v, LISTS[k]) end
    if cfg[k] ~= nil and type(v) ~= type(cfg[k]) then
      error(string.format("rex-ledger: option %s must be a %s, not a %s", k, type(cfg[k]), type(v)), 0)
    end
    -- Entries that are not text raised later, in the recorder, for every snippet.
    if LISTS[k] and k ~= "pager" then
      for _, part in ipairs(v) do
        if type(part) ~= "string" then error("rex-ledger: option " .. k .. " must be a list of strings", 0) end
      end
    end
    if MINIMUM[k] and v < MINIMUM[k] then error("rex-ledger: option " .. k .. " must be " .. MINIMUM[k] .. " or more", 0) end
    -- Whole numbers only, like the env vars. This also refuses NaN.
    if MINIMUM[k] and v ~= math.floor(v) then error("rex-ledger: option " .. k .. " must be a whole number", 0) end
    -- An empty directory would mean the root of the file system.
    if (k == "dir" or k == "view_dir") and v == "" then error("rex-ledger: option " .. k .. " must not be empty", 0) end
    -- rex.bind takes a number as a key name: key = 5 bound the "5" key.
    if k == "key" and v ~= false and (type(v) ~= "string" or v == "") then
      error("rex-ledger: option key must be a key name such as \"ctrl+alt+h\"", 0)
    end
    -- With no pager the output action would run the snippet file itself.
    if k == "pager" then
      if #v == 0 then error("rex-ledger: option pager must name a command", 0) end
      for _, part in ipairs(v) do
        if type(part) ~= "string" then error("rex-ledger: option pager must be a list of strings", 0) end
      end
    end
    cfg[k] = v
  end
  cfg.dir, cfg.view_dir = expand_home(cfg.dir), expand_home(cfg.view_dir)
  return cfg
end

return M
