-- Run:  rex do ~/.config/rex/plugins/rex-ledger/import.lua dry=true
-- Copies finished commands from Atuin's history into the ledger, once each, and
-- prints a JSON summary. Options and limits: docs/IMPORT.md.
local here = (debug and debug.getinfo(1, "S").source or ""):match("^@?(.*)/[^/]*$")
here = here or os.getenv("REX_LEDGER_HOME")
if not here then
  error("rex-ledger: cannot find its own directory; set REX_LEDGER_HOME to the clone path")
end
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path
local atuin = require("rex_ledger.atuin")
local opts, rest = atuin.options(rex.args)
return atuin.run(require("rex_ledger.config").merge(rest), opts)
