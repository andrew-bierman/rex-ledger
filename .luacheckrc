-- Rex embeds Lua 5.1 and provides the `rex` global.
std = "luajit"
read_globals = { "rex" }
max_line_length = false
-- tests/verify.lua replaces rex.ui.pick and rex.call with stubs.
files["tests/"] = { globals = { "rex" } }
