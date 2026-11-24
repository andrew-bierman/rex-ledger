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
    snippet_bytes = tonumber(env("REX_LEDGER_SNIPPET_BYTES")) or 4000,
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
    -- Retention, applied by the ledger_prune action and when the recorder
    -- starts. Day files older than this are deleted. 0 keeps everything.
    -- Env: REX_LEDGER_RETENTION_DAYS, REX_LEDGER_SNIPPET_RETENTION_DAYS.
    retention_days = tonumber(env("REX_LEDGER_RETENTION_DAYS")) or 365,
    snippet_retention_days = tonumber(env("REX_LEDGER_SNIPPET_RETENTION_DAYS")) or 30,
    -- Most snippets the recorder writes per day.
    -- Env: REX_LEDGER_MAX_SNIPPETS_PER_DAY.
    max_snippets_per_day = tonumber(env("REX_LEDGER_MAX_SNIPPETS_PER_DAY")) or 5000,
    -- Optional key for the search action (same option name as rex-fzf-url), e.g. "ctrl+alt+h". nil binds nothing.
    key = nil,
  }
end

-- merge returns defaults() with the keys of `opts` laid over them.
function M.merge(opts)
  local cfg = M.defaults()
  for k, v in pairs(opts or {}) do
    if cfg[k] == nil and not OPTIONAL[k] then error("rex-ledger: unknown option " .. tostring(k), 0) end
    cfg[k] = v
  end
  return cfg
end

return M
