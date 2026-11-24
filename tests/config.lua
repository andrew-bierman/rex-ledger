-- A minimal Rex config that loads rex-ledger. Used by `rex config check` and
-- `rex do tests/config.lua --action NAME`; never touches ~/.config/rex.
local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]*$")
dofile(here .. "/../init.lua").setup({ bind = "ctrl+alt+h" })
