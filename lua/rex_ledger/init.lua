-- rex-ledger: an activity ledger for Rex. See README.md and docs/DESIGN.md.
local config = require("rex_ledger.config")

local M = {}

M.version = "0.4.0"

-- setup merges options over the defaults (see config.lua) and defines the
-- ledger_* actions. Call it from init.lua, while the config file loads.
function M.setup(opts, _ctx)
  local cfg = config.merge(opts)
  -- The recorder is a separate process and never sees setup{}. Say so for any
  -- option it needs, so nobody assumes a protection that is not applied there.
  local defaults = config.defaults()
  for _, name in ipairs(config.RECORDER_OPTIONS) do
    local v = opts and opts[name]
    local set = v ~= nil and (type(v) == "table" and #v > 0 or type(v) ~= "table" and tostring(v) ~= tostring(defaults[name]))
    if set then
      -- docs: reference/lua rex.log (guarded: absent when run outside Rex)
      pcall(rex.log, "warn", "rex-ledger: setup{" .. name .. "} does not reach the recorder; set its REX_LEDGER_* env var (see README)")
    end
  end
  require("rex_ledger.actions").define(cfg)
  require("rex_ledger.doctor").define(cfg)
  return cfg
end

return M
