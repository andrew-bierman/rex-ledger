-- rex-ledger: an activity ledger for Rex. See README.md and docs/DESIGN.md.
local config = require("rex_ledger.config")

local M = {}

-- setup merges options over the defaults (see config.lua) and defines the
-- ledger_* actions. Call it from init.lua, while the config file loads.
function M.setup(opts)
  local cfg = config.merge(opts)
  require("rex_ledger.actions").define(cfg)
  return cfg
end

return M
