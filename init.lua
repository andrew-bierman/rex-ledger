-- Entrypoint for rex-ledger. From ~/.config/rex/init.lua:
--
--   dofile(os.getenv("HOME") .. "/Code/rex-ledger/init.lua").setup{}
--
-- This file finds its own directory, puts lua/ on package.path and returns the
-- module (README shows the plain `require` form too).
local here = (debug and debug.getinfo(1, "S").source or ""):match("^@?(.*)/[^/]*$")
here = here or os.getenv("REX_LEDGER_HOME") or ((os.getenv("HOME") or ".") .. "/Code/rex-ledger")
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path
return require("rex_ledger")
