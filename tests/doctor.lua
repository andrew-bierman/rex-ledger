-- Checks for ledger_doctor (lua/rex_ledger/doctor.lua), run in Rex's own Lua:
--
--   rex do tests/doctor.lua dir=EMPTY_SCRATCH_DIR
--
-- tests/e2e_rex.sh runs it on the disposable server. Every case gets its own
-- HOME; the pane's process, `bash --version` and the picker are stubbed.
local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]*$")
local dir = assert(rex.args.dir, "dir=... is required")
package.path = here .. "/../lua/?.lua;" .. here .. "/../lua/?/init.lua;" .. package.path
local store = require("rex_ledger.store")
local config = require("rex_ledger.config")
local doctor = require("rex_ledger.doctor")

-- Tables, not local numbers: see the note in tests/verify.lua.
local state = { failures = 0, picks = {} }
local function check(name, cond, detail)
  if not cond then state.failures = state.failures + 1 end
  print((cond and "ok    " or "FAIL  ") .. name .. (not cond and detail ~= nil and (": " .. tostring(detail)) or ""))
end

local function write(path, text, mode)
  local f = assert(io.open(path, mode or "w"))
  assert(f:write(text))
  assert(f:close())
end

local exec, call, pick, action, getenv = rex.exec, rex.call, rex.ui.pick, rex.action, os.getenv
local env = {}
rawset(os, "getenv", function(name) return env[name] end)

local pane = {}
rex.call = function(method, params)
  assert(method == "com.superlogical.terminal.process", method)
  if pane.raise then error("simulated call failure", 0) end
  state.asked = params.block_id
  if pane.err then return nil, pane.err end
  return { foreground = pane.foreground, child = pane.child }
end
rex.exec = function(argv, ...)
  if argv[2] == "--version" then
    state.version_of = argv[1]
    return { ok = true, stdout = "GNU bash, version " .. pane.version .. "(1)-release (x86_64-pc-linux-gnu)\n", stderr = "" }
  end
  return exec(argv, ...)
end

local NOW = os.time() * 1000
local MINUTE = 60 * 1000
local CTX = { session_id = "session:s", block_id = "block:mine" }
local today = store.day_of(os.time())

local function command(id, age_ms, block)
  return rex.json.encode({
    v = 1, kind = "command", id = id, ts = NOW - age_ms, dur_ms = 0, exit = 0,
    cmd = "echo " .. id, cwd = "/", block = block or CTX.block_id,
  }) .. "\n"
end
local function snippet(id)
  return rex.json.encode({ v = 1, kind = "snippet", cmd_id = id, ts = NOW, text = "output of " .. id }) .. "\n"
end

-- fresh NAME: a new HOME with a private, empty ledger, a sourced hook and a
-- pane that runs Bash 5.2. Returns its config.
local function fresh(name, opts)
  local home = dir .. "/" .. name
  assert(store.mkdir(home))
  for k in pairs(env) do env[k] = nil end
  env.HOME = home
  for k in pairs(pane) do pane[k] = nil end
  pane.foreground, pane.version = { name = "bash", path = "/fake/bash" }, "5.2.21"
  local cfg = config.merge(opts)
  assert(store.private_tree(cfg))
  write(home .. "/.bashrc", "alias ll='ls -l'\nsource /plugin/hooks/ledger.sh\n")
  return cfg
end
-- healthy NAME: fresh, with two commands that both have their output.
local function healthy(name, opts)
  local cfg = fresh(name, opts)
  write(store.path(cfg, "commands", today), command("one", 2 * MINUTE) .. command("two", MINUTE))
  write(store.path(cfg, "snippets", today), snippet("one") .. snippet("two"))
  return cfg
end

local function row(result, id)
  for _, c in ipairs(result.checks) do
    if c.id == id then return c end
  end
  error("no check called " .. id, 0)
end
local function has(text, part) return type(text) == "string" and text:find(part, 1, true) ~= nil end
local function describe(result)
  local out = {}
  for _, c in ipairs(result.checks) do out[#out + 1] = c.id .. "=" .. c.status .. " (" .. c.summary .. ")" end
  return table.concat(out, "; ")
end
-- only RESULT ID STATUS: that check has this status and every other one is ok.
local function only(result, id, status)
  if result.ok or result.problems ~= 1 then return false end
  return row(result, id).status == status
end

-- A healthy install.
do
  local cfg = healthy("healthy")
  local r = doctor.check(cfg, CTX)
  check("healthy: every check is ok", r.ok and r.problems == 0, describe(r))
  check("healthy: names the directory and version", r.dir == cfg.dir and r.version == require("rex_ledger").version)
  local ids = {}
  for _, c in ipairs(r.checks) do ids[#ids + 1] = c.id end
  check("healthy: the checks and their order",
    table.concat(ids, ",") == "data_dir,dir_match,hook,shell,recorder,integrity,retention", table.concat(ids, ","))
  check("healthy: asks about the pane it runs in", state.asked == CTX.block_id and state.version_of == "/fake/bash")
  check("healthy: the result encodes as JSON", (rex.json.encode(r)) ~= nil)
  check("healthy: retention counts the day files", has(row(r, "retention").summary, "1 command day file (oldest " .. today .. ")"),
    row(r, "retention").summary)
end

-- Data directory.
do
  local cfg = fresh("missing-dir")
  assert(exec({ "rm", "-rf", cfg.dir }).ok)
  write(env.HOME .. "/.bashrc", "# source /plugin/hooks/ledger.sh\n")
  local r = doctor.check(cfg, CTX)
  local c = row(r, "data_dir")
  check("missing directory: fails", c.status == "fail" and has(c.summary, "does not exist"), describe(r))
  check("missing directory: the fix is the source line of this install",
    c.fix and c.fix:find('source "/[^"]*/hooks/ledger%.sh"') ~= nil and not has(c.fix, "/../"), c.fix)
  check("missing directory: a commented-out hook line does not count",
    row(r, "hook").status == "fail" and has(row(r, "hook").summary, "does not source the hook"), row(r, "hook").summary)
  check("missing directory: nothing is created", not exec({ "test", "-e", cfg.dir }).ok)

  cfg = healthy("open-dir")
  assert(exec({ "chmod", "755", cfg.dir }).ok)
  r = doctor.check(cfg, CTX)
  c = row(r, "data_dir")
  check("mode 755: warns", only(r, "data_dir", "warn") and has(c.summary, "mode 755"), describe(r))
  check("mode 755: the fix is a chmod", has(c.fix, 'chmod 700 "' .. cfg.dir .. '"'), c.fix)
  assert(exec({ "chmod", "700", cfg.dir }).ok)
  assert(exec({ "chmod", "644", store.path(cfg, "snippets", today) }).ok)
  r = doctor.check(cfg, CTX)
  check("a looser file behind a private directory is fine", r.ok, describe(r))
  assert(exec({ "chmod", "400", store.path(cfg, "commands", today) }).ok)
  r = doctor.check(cfg, CTX)
  c = row(r, "data_dir")
  check("a read-only day file fails", only(r, "data_dir", "fail") and has(c.fix, "chmod 600"), describe(r))
  assert(exec({ "chmod", "600", store.path(cfg, "commands", today) }).ok)
end

-- setup{dir} that the hook and the recorder do not know about.
do
  local cfg = fresh("mismatch", { dir = dir .. "/mismatch-actions" })
  local theirs = config.merge()
  assert(store.private_tree(theirs))
  local r = doctor.check(cfg, CTX)
  check("mismatch: warns while neither directory has commands", row(r, "dir_match").status == "warn", describe(r))
  write(store.path(theirs, "commands", today), command("elsewhere", MINUTE))
  r = doctor.check(cfg, CTX)
  local c = row(r, "dir_match")
  check("mismatch: fails when the hook writes to the other directory", c.status == "fail" and has(c.summary, theirs.dir), c.summary)
  check("mismatch: the fix names the variable and the directory", has(c.fix, 'REX_LEDGER_DIR="' .. cfg.dir .. '"'), c.fix)
  write(store.path(cfg, "commands", today), command("here", 0))
  r = doctor.check(cfg, CTX)
  check("mismatch: fine once the hook writes where the actions read", row(r, "dir_match").status == "ok", describe(r))

  cfg = healthy("linked", { dir = dir .. "/linked-real" })
  assert(store.mkdir(env.HOME .. "/.local/share"))
  assert(exec({ "ln", "-s", cfg.dir, config.merge().dir }).ok)
  r = doctor.check(cfg, CTX)
  check("a symlink to the same directory is no mismatch", r.ok, describe(r))

  cfg = fresh("rc-dir")
  write(env.HOME .. "/.bashrc", "export REX_LEDGER_DIR=/elsewhere\nsource /plugin/hooks/ledger.sh\n")
  c = row(doctor.check(cfg, CTX), "dir_match")
  check("REX_LEDGER_DIR only in the rc file warns", c.status == "warn" and has(c.summary, "sets REX_LEDGER_DIR"), c.summary)
end

-- Hook.
do
  local cfg = healthy("other-pane")
  local other = { session_id = CTX.session_id, block_id = "block:other" }
  local c = row(doctor.check(cfg, other), "hook")
  check("hook: no record from this pane warns", c.status == "warn" and has(c.summary, "this pane has recorded nothing"), c.summary)
  write(env.HOME .. "/.bashrc", "source /plugin/hooks/ledger.sh\neval \"$(starship init bash)\"\n")
  c = row(doctor.check(cfg, other), "hook")
  check("hook: says when it is not sourced last", c.status == "warn" and has(c.summary, "must come last"), c.summary)
  write(env.HOME .. "/.bashrc", "if [ -t 0 ]; then\n  source /plugin/hooks/ledger.sh\nfi\n\n# end\n")
  c = row(doctor.check(cfg, other), "hook")
  check("hook: a closing fi, blank lines and comments may follow it", c.status == "warn" and not has(c.summary, "must come last"), c.summary)
  check("hook: a pane nobody typed in yet is told to run a command first", has(c.fix, "Run a command in this pane"), c.fix)
  assert(os.remove(env.HOME .. "/.bashrc"))
  c = row(doctor.check(cfg, other), "hook")
  check("hook: gives the line to add when the rc file lacks it", c.status == "warn" and has(c.fix, "~/.bashrc") and has(c.fix, "source \""), c.fix)
  c = row(doctor.check(cfg, {}), "hook")
  check("hook: outside a pane the newest record is enough", c.status == "ok" and has(c.summary, "run this from a pane"), c.summary)

  write(store.path(cfg, "commands", today), command("old", 30 * 60 * MINUTE))
  c = row(doctor.check(cfg, CTX), "hook")
  check("hook: a record older than a day does not vouch for the pane", c.status == "warn", c.summary)

  -- One line that does not parse must not hide this pane's own record.
  write(store.path(cfg, "commands", today), command("before", 2 * MINUTE) .. "garbage\n" .. command("after", MINUTE, "block:x"))
  c = row(doctor.check(cfg, CTX), "hook")
  check("hook: finds the pane's record next to an unreadable line", c.status == "ok", c.summary)

  cfg = fresh("zsh")
  pane.foreground = { name = "-zsh", path = "/bin/zsh" }
  local r = doctor.check(cfg, CTX)
  check("hook: a zsh pane is told about ~/.zshrc", has(row(r, "hook").fix, "~/.zshrc"), row(r, "hook").fix)
  check("shell: zsh is ok", row(r, "shell").status == "ok", row(r, "shell").summary)
end

-- Shell.
do
  local cfg = healthy("shell")
  pane.version = "3.2.57"
  local r = doctor.check(cfg, CTX)
  check("shell: Bash 3.2 fails", only(r, "shell", "fail") and has(row(r, "shell").summary, "Bash 3.2"), describe(r))
  pane.version = "5.0.17"
  r = doctor.check(cfg, CTX)
  check("shell: Bash 5.0 warns", only(r, "shell", "warn") and has(row(r, "shell").summary, "Bash 5.0"), describe(r))
  pane.version = "5.1.16"
  check("shell: Bash 5.1 is ok", doctor.check(cfg, CTX).ok)
  -- `rex do ledger_doctor` typed in the pane: rex is in front, the shell behind it.
  pane.version = "3.2.57"
  pane.foreground, pane.child = { name = "rex", path = "/fake/rex" }, { name = "bash", path = "/fake/bash (deleted)" }
  state.version_of = nil
  r = doctor.check(cfg, CTX)
  check("shell: looks behind a program in front", only(r, "shell", "fail") and state.version_of == "/fake/bash", describe(r))
  pane.foreground, pane.child = { name = "fish", path = "/usr/bin/fish" }, nil
  r = doctor.check(cfg, CTX)
  check("shell: fish warns", only(r, "shell", "warn"), describe(r))
  pane.foreground = { name = "bash" }
  state.version_of = nil
  r = doctor.check(cfg, CTX)
  check("shell: without a path it runs no other bash", r.ok and state.version_of == nil, describe(r))
end

-- Recorder.
do
  local cfg = healthy("recorder")
  local commands, snippets = store.path(cfg, "commands", today), store.path(cfg, "snippets", today)
  write(commands, command("three", 30 * 1000), "a")
  local r = doctor.check(cfg, CTX)
  local c = row(r, "recorder")
  check("recorder: warns after one command without output", only(r, "recorder", "warn") and has(c.summary, "the newest command has no output"), describe(r))
  check("recorder: the fix is the line that starts it", c.fix and c.fix:find('rex do "/[^"]*/recorder%.lua" %-%-all$') ~= nil, c.fix)
  assert(os.remove(snippets))
  c = row(doctor.check(cfg, CTX), "recorder")
  check("recorder: counts the commands without output", c.status == "warn" and has(c.summary, "the newest 3 commands"), c.summary)

  write(snippets, snippet("three"))
  r = doctor.check(cfg, CTX)
  check("recorder: ok again once the newest command has output", r.ok, describe(r))
  -- Stamped two seconds ahead of the clock: os.time counts whole seconds, and
  -- this row has to stay inside the recorder's three seconds for the two runs
  -- below, also on a slow machine.
  write(commands, command("just-now", NOW - os.time() * 1000 - 2000), "a")
  r = doctor.check(cfg, CTX)
  check("recorder: a command that ended just now is not judged", r.ok, describe(r))
  write(commands, rex.json.encode({ v = 1, kind = "command", id = "ssh", ts = NOW - 10000, dur_ms = 0, exit = 0, cmd = "echo outside" }) .. "\n", "a")
  r = doctor.check(cfg, CTX)
  check("recorder: a command from outside Rex is not judged", r.ok, describe(r))

  write(commands, command("capped", 20 * 1000), "a")
  cfg.max_snippets_per_day = 1
  c = row(doctor.check(cfg, CTX), "recorder")
  check("recorder: says when the daily limit is reached",
    c.status == "warn" and has(c.summary, "max_snippets_per_day (1)") and has(c.fix, "REX_LEDGER_MAX_SNIPPETS_PER_DAY="), c.summary)
  cfg.snippets = false
  c = row(doctor.check(cfg, CTX), "recorder")
  check("recorder: switched off is not a problem", c.status == "ok" and has(c.summary, "switched off"), c.summary)
end

-- Integrity.
do
  local cfg = healthy("integrity")
  local path = store.path(cfg, "commands", today)
  write(path, "\n{not json}\n" .. command("last", MINUTE / 2) .. '{"v":1,"kind":"comm', "a")
  write(store.path(cfg, "snippets", today), snippet("last"), "a")
  write(store.path(cfg, "commands", "2001-02-03") .. ".tmp", "stale\n")
  local r = doctor.check(cfg, CTX)
  local c = row(r, "integrity")
  check("integrity: warns, and nothing else does", only(r, "integrity", "warn"), describe(r))
  check("integrity: counts and locates the unreadable line", has(c.summary, "1 unreadable line in commands/" .. today .. ".jsonl (first: line 4)"), c.summary)
  check("integrity: names the half line", has(c.summary, "ends in half a line"), c.summary)
  check("integrity: names the leftover and how to remove it",
    has(c.summary, "2001-02-03.jsonl.tmp") and has(c.fix, 'rm "' .. store.path(cfg, "commands", "2001-02-03") .. '.tmp"'), c.fix)

  cfg = healthy("integrity-tail")
  write(store.path(cfg, "commands", today), (command("one", 2 * MINUTE) .. command("two", MINUTE)):sub(1, -2))
  r = doctor.check(cfg, CTX)
  check("integrity: a whole last record without its newline is fine", r.ok, describe(r))
end

-- A check that raises is a failed row; the others still report.
do
  local cfg = healthy("raises")
  pane.raise = true
  local ok, r = pcall(doctor.check, cfg, CTX)
  check("a raising check does not raise out of the action", ok, r)
  check("a raising check is a failed row", ok and only(r, "shell", "fail") and has(row(r, "shell").summary, "simulated call failure"),
    ok and describe(r))
end

-- The action.
do
  local cfg = healthy("action")
  local specs = {}
  rex.action = function(spec) specs[#specs + 1] = spec end
  rex.ui.pick = function(spec)
    state.picks[#state.picks + 1] = spec
    return nil, state.why
  end
  doctor.define(config.merge({ dir = "/replaced" }))
  doctor.define(cfg)
  local spec = specs[1]
  check("action: defined once", #specs == 1 and spec.name == "ledger_doctor" and spec.args.quiet == "boolean?", #specs)

  state.why = "cancelled"
  local r = spec.run(CTX, { quiet = true })
  check("action: quiet=true asks nothing", #state.picks == 0 and r.ok, #state.picks)
  check("action: a second setup{} replaces the options", r.dir == cfg.dir, r.dir)
  r = spec.run(CTX, {})
  local shown = state.picks[1]
  check("action: shows one item per check", #state.picks == 1 and shown.title == "Ledger: all checks passed" and #shown.items == #r.checks)
  check("action: a dismissed list still returns the result", r.ok and r.not_shown == nil, r.not_shown)

  assert(exec({ "chmod", "755", cfg.dir }).ok)
  pane.version = "3.2.57"
  state.why = "no app is attached"
  r = spec.run(CTX, {})
  shown = state.picks[2]
  check("action: counts the problems in the title", shown.title == "Ledger: 2 problems", shown.title)
  check("action: puts failures first, then warnings", shown.items[1].id == "shell" and shown.items[2].id == "data_dir", shown.items[1].id)
  check("action: an item carries its fix", shown.items[2].subtitle == row(r, "data_dir").fix, shown.items[2].subtitle)
  check("action: says why the list was not shown", r.not_shown == "no app is attached" and r.problems == 2, r.not_shown)
  assert(exec({ "chmod", "700", cfg.dir }).ok)
end

rex.exec, rex.call, rex.ui.pick, rex.action = exec, call, pick, action
rawset(os, "getenv", getenv)

print(state.failures == 0 and "ALL PASSED" or (state.failures .. " FAILED"))
if state.failures > 0 then rex.stop(1) end
