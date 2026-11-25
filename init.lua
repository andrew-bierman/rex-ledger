-- Entrypoint for rex-ledger. From ~/.config/rex/init.lua:
--
--   dofile(os.getenv("HOME") .. "/.config/rex/plugins/rex-ledger/init.lua").setup{}
--
-- This file finds its own directory, puts lua/ on package.path and returns the
-- module (README shows the plain `require` form too).
local here = (debug and debug.getinfo(1, "S").source or ""):match("^@?(.*)/[^/]*$")
here = here or os.getenv("REX_LEDGER_HOME")
if not here then
  error("rex-ledger: cannot find its own directory; set REX_LEDGER_HOME to the clone path")
end
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path
return require("rex_ledger")
