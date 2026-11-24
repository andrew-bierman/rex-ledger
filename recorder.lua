-- Run:  rex do ~/Code/rex-ledger/recorder.lua --all
-- Stores an output snippet for each command the shell hook recorded.
local here = (debug and debug.getinfo(1, "S").source or ""):match("^@?(.*)/[^/]*$")
here = here or os.getenv("REX_LEDGER_HOME") or ((os.getenv("HOME") or ".") .. "/Code/rex-ledger")
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path
require("rex_ledger.recorder").run(require("rex_ledger.config").merge(rex.args))
