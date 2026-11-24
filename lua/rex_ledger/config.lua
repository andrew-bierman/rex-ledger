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
    -- Optional key for the search action (same option name as rex-fzf-url), e.g. "ctrl+alt+h". nil binds nothing.
    key = nil,
  }
end

-- merge returns defaults() with the keys of `opts` laid over them.
function M.merge(opts)
  local cfg = M.defaults()
  for k, v in pairs(opts or {}) do
    if cfg[k] == nil and k ~= "key" then error("rex-ledger: unknown option " .. tostring(k), 0) end
    cfg[k] = v
  end
  return cfg
end

return M
