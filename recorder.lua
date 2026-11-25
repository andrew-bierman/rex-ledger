-- Run:  rex do ~/.config/rex/plugins/rex-ledger/recorder.lua --all
-- Stores an output snippet for each command the shell hook recorded.
local here = (debug and debug.getinfo(1, "S").source or ""):match("^@?(.*)/[^/]*$")
here = here or os.getenv("REX_LEDGER_HOME")
if not here then
  error("rex-ledger: cannot find its own directory; set REX_LEDGER_HOME to the clone path")
end
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path
require("rex_ledger.recorder").run(require("rex_ledger.config").merge(rex.args))
