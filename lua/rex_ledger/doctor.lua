-- ledger_doctor: one action that says why commands or their output are missing.
--
-- The hook, the recorder and the actions are three separate processes, and
-- each one fails without the others noticing. This looks at what they left on
-- disk, at the pane's shell and at its rc file, and names the line that fixes
-- each problem for this install. It never changes anything.
--
-- docs/TROUBLESHOOTING.md explains every check.
--
-- Docs: https://www.superlogical.com/rex/docs/customize/actions (rex.action)
--       https://www.superlogical.com/rex/docs/customize/custom-ui (rex.ui.pick)
local config = require("rex_ledger.config")
local store = require("rex_ledger.store")

local M = {}

local TERMINAL = "com.superlogical.terminal"
local DAY = 86400
local GRACE_MS = 3000 -- how long the recorder gets to write a snippet
local LOOK = 5 -- how many of the newest commands the recorder check judges

-- This file is <plugin>/lua/rex_ledger/doctor.lua.
local PLUGIN = ((debug and debug.getinfo(1, "S").source or ""):match("^@?(.*)/lua/rex_ledger/[^/]*$"))
  or os.getenv("REX_LEDGER_HOME")

-- run executes argv. A program that is missing raises, so the check that
-- needed it says so instead of guessing.
local function run(argv)
  -- docs: reference/lua rex.exec
  local r, err = rex.exec(argv, { timeout = 5 })
  if r == nil then error("cannot run " .. argv[1] .. ": " .. tostring(err), 0) end
  return r
end

-- quoted returns path as one double-quoted shell word.
local function quoted(path)
  return '"' .. path:gsub('[\\"$`]', function(c) return "\\" .. c end) .. '"'
end

local function ago(ms)
  local s = math.max(0, os.time() - math.floor(ms / 1000))
  if s < 60 then return s .. "s ago" end
  if s < 3600 then return math.floor(s / 60) .. "m ago" end
  if s < DAY then return math.floor(s / 3600) .. "h ago" end
  return math.floor(s / DAY) .. "d ago"
end

local function plural(n, word) return n .. " " .. word .. (n == 1 and "" or "s") end

-- load_file reads one day file: its decoded rows, how many lines it has, how
-- many of them do not parse (and the number of the first one), and whether it
-- ends in half a line. It reads the files itself, not through store.search,
-- which only counts bad lines.
local function load_file(path)
  local out = { rows = {}, bad = 0, lines = 0 }
  local f, err = io.open(path, "r")
  if not f then
    if not tostring(err):lower():find("no such file", 1, true) then out.err = tostring(err) end
    return out
  end
  -- The whole file, split with plain finds: f:lines() cuts long lines and
  -- patterns give up on very long ones (see store.lua).
  local data = f:read("*a") or ""
  f:close()
  local pos, number = 1, 0
  while pos <= #data do
    local nl = data:find("\n", pos, true)
    local line = data:sub(pos, (nl or #data + 1) - 1)
    number = number + 1
    if line ~= "" then
      -- docs: reference/lua rex.json.decode
      local ok, rec = pcall(rex.json.decode, line)
      if ok and type(rec) == "table" then
        rec.text = nil -- a snippet's text can be large and is not needed here
        out.rows[#out.rows + 1] = rec
      elseif nl then
        out.bad = out.bad + 1
        out.first_bad = out.first_bad or number
      else
        out.torn = true
      end
    end
    pos = (nl or #data) + 1
  end
  -- Empty lines and a last line without its newline count, as they do for the
  -- recorder's daily limit (store.count_lines).
  out.lines = number
  return out
end

local function is_command(rec)
  return rec.kind == "command" and type(rec.cmd) == "string" and type(rec.ts) == "number"
end

local function end_ms(rec) return rec.ts + (type(rec.dur_ms) == "number" and rec.dur_ms or 0) end

local function base_name(name) return (tostring(name or ""):gsub("^%-", ""):match("([^/]+)$")) end

local SHELLS = { bash = true, zsh = true, fish = true, sh = true, dash = true, ksh = true, nu = true }

-- pane_shell returns { name, path } for the shell of the pane, or nil and why
-- not. When the action runs from a command line in the pane, `rex` itself is in
-- front, so the process Rex started there counts too.
local function pane_shell(ctx)
  if not ctx.block_id then return nil, "not run from a pane" end
  -- docs: reference/lua rex.call; the same call as actions.at_prompt
  local res, err = rex.call(TERMINAL .. ".process", { session_id = ctx.session_id, block_id = ctx.block_id })
  if res == nil then return nil, "cannot inspect the pane: " .. tostring(err) end
  for _, proc in ipairs({ res.foreground or false, res.child or false }) do
    local name = type(proc) == "table" and base_name(proc.name)
    if name and SHELLS[name] then
      local path = proc.path or proc.invoked_path
      -- Anything but a full path would be looked up in Rex's PATH, not the pane's.
      if type(path) ~= "string" or path:sub(1, 1) ~= "/" then path = nil end
      -- Linux adds this when the binary was upgraded under a running shell.
      path = path and path:gsub(" %(deleted%)$", "")
      return { name = name, path = path }
    end
  end
  return nil, "the pane is running " .. tostring((res.foreground or {}).name) .. ", not a shell"
end

-- read_rc looks for the hook in the rc file of the given shell.
local function read_rc(shell)
  local home = os.getenv("HOME") or "."
  local rc = { file = home .. "/.bashrc", shown = "~/.bashrc" }
  if shell == "zsh" then
    local dir = os.getenv("ZDOTDIR")
    if dir and dir ~= "" and dir ~= home then
      rc.file, rc.shown = dir .. "/.zshrc", dir .. "/.zshrc"
    else
      rc.file, rc.shown = home .. "/.zshrc", "~/.zshrc"
    end
  end
  local f = io.open(rc.file, "r")
  if not f then return rc end
  local data = f:read("*a") or ""
  f:close()
  for line in data:gmatch("[^\n]+") do
    if line:find("%S") and not line:find("^%s*#") then
      if line:find("ledger.sh", 1, true) then
        rc.sourced, rc.after = true, nil
      elseif rc.sourced and not line:find("^%s*fi%s*$") then
        rc.after = true -- something runs after the hook
      end
      if line:find("REX_LEDGER_DIR=", 1, true) then rc.sets_dir = true end
    end
  end
  return rc
end

-- new_state holds what several checks need, each read once.
local function new_state(cfg, ctx)
  local st = { cfg = cfg, ctx = ctx, now = os.time() }
  -- Tables only: see the note above st.recent.
  local files, memo = {}, {}

  -- The plugin directory as an absolute path, for lines to paste elsewhere.
  local plugin = PLUGIN or "PATH-TO/rex-ledger"
  local ok, r = pcall(run, { "sh", "-c", 'cd -- "$1" >/dev/null && pwd', "sh", plugin })
  st.plugin = ok and r.ok and r.stdout:match("^(/[^\n]*)") or plugin
  st.source_line = "source " .. quoted(st.plugin .. "/hooks/ledger.sh")
  st.recorder_line = "rex do " .. quoted(st.plugin .. "/recorder.lua") .. " --all"

  function st.file(dir, kind, day)
    local path = store.path({ dir = dir }, kind, day)
    if not files[path] then files[path] = load_file(path) end
    return files[path], path
  end

  -- Today's and yesterday's files as { file, path, day } rows, newest first. A
  -- day more on each side absorbs a timezone difference with the shell. Steps
  -- from noon, because a day can have 23 hours.
  --
  -- A list, not a callback that assigns the caller's locals: after an action
  -- raised, a local and the closure that assigns it were seen to drift apart
  -- in Rex's Lua (docs/DESIGN.md, "New findings"), and load_file catches an
  -- error for every line that does not parse. Closures here share only tables.
  function st.recent(kind)
    local out, t = {}, os.date("*t", st.now)
    for i = -1, 2 do
      local day = store.day_of(os.time({ year = t.year, month = t.month, day = t.day - i, hour = 12 }))
      local file, path = st.file(cfg.dir, kind, day)
      out[#out + 1] = { file = file, path = path, day = day }
    end
    return out
  end

  -- The newest command recorded in dir, however old.
  function st.newest(dir)
    local days = store.list_days({ dir = dir }, "commands")
    table.sort(days, function(a, b) return a > b end)
    for _, day in ipairs(days) do
      local best
      for _, rec in ipairs((st.file(dir, "commands", day)).rows) do
        if is_command(rec) and (not best or rec.ts > best.ts) then best = rec end
      end
      if best then return best end
    end
    return nil
  end

  function st.shell()
    if not memo.shell then
      local fine, found, why = pcall(pane_shell, ctx)
      memo.shell = { fine = fine, found = fine and found or nil, why = fine and why or found }
    end
    return memo.shell
  end

  function st.rc()
    if not memo.rc then memo.rc = read_rc(st.shell().found and st.shell().found.name) end
    return memo.rc
  end

  return st
end

-- modes returns { path = "700" } for the paths that exist, following symlinks.
local function modes(paths)
  local out = {}
  for _, form in ipairs({ { "-c", "%a %n" }, { "-f", "%Lp %N" } }) do -- GNU, then BSD and macOS
    local argv = { "stat", "-L", form[1], form[2] }
    for _, p in ipairs(paths) do argv[#argv + 1] = p end
    -- One missing path makes stat fail, but it still prints the others.
    for line in (run(argv).stdout or ""):gmatch("[^\n]+") do
      local mode, path = line:match("^(%d+) (.+)$")
      if mode then out[path] = ("000" .. mode):sub(-3) end
    end
    if next(out) then return out end
  end
  return out
end

local function check_data_dir(st)
  local dir = st.cfg.dir
  if not run({ "test", "-d", dir }).ok then
    local rc = st.rc()
    return "fail", dir .. " does not exist: nothing has been recorded there",
      rc.sourced and "Open a new pane: the hook in " .. rc.shown .. " creates it"
        or "Add this as the last line of " .. rc.shown .. " and open a new pane: " .. st.source_line
  end
  local dirs, paths = { [dir] = true }, { dir }
  for _, kind in ipairs({ "commands", "snippets" }) do
    dirs[dir .. "/" .. kind] = true
    paths[#paths + 1] = dir .. "/" .. kind
    for _, day in ipairs(store.list_days(st.cfg, kind)) do paths[#paths + 1] = store.path(st.cfg, kind, day) end
  end
  local found = modes(paths)
  if not found[dir] then return "warn", "cannot read the mode of " .. dir end

  local locked, open = {}, {}
  for _, path in ipairs(paths) do
    local mode = found[path]
    if mode then
      local owner = tonumber(mode:sub(1, 1))
      if owner < (dirs[path] and 7 or 6) then
        locked[#locked + 1] = path
      elseif mode:sub(2) ~= "00" then
        open[#open + 1] = path
      end
    end
  end
  -- chmod names each directory, and the day files of a directory with one glob.
  local function chmod(list)
    local d, f, seen = {}, {}, {}
    for _, path in ipairs(list) do
      if dirs[path] then
        d[#d + 1] = quoted(path)
      else
        local glob = quoted(path:match("^(.*)/[^/]*$")) .. "/*.jsonl"
        if not seen[glob] then f[#f + 1] = glob end
        seen[glob] = true
      end
    end
    local out = {}
    if #d > 0 then out[#out + 1] = "chmod 700 " .. table.concat(d, " ") end
    if #f > 0 then out[#out + 1] = "chmod 600 " .. table.concat(f, " ") end
    return table.concat(out, "; ")
  end
  local function first(list)
    return "mode " .. found[list[1]] .. " on " .. list[1] .. (#list > 1 and " and " .. #list - 1 .. " more" or "")
  end
  if #locked > 0 then
    return "fail", first(locked) .. ": the ledger cannot be read or written there", chmod(locked)
  end
  -- Behind a private data directory nobody else reaches a looser file. The
  -- recorder leaves the mode of the files it creates to the umask.
  if found[dir]:sub(2) ~= "00" then
    return "warn", first(open) .. ": other users may read your commands", chmod(open)
  end
  return "ok", dir .. " exists and is private (mode " .. found[dir] .. ")"
end

local function check_dir_match(st)
  local function trim(p) return #p > 1 and (p:gsub("/+$", "")) or p end
  -- What a process that never saw setup{} uses, as far as Rex's environment says.
  local mine, theirs = trim(st.cfg.dir), trim(config.merge().dir)
  if mine == theirs or run({ "test", mine, "-ef", theirs }).ok then
    if st.rc().sets_dir and not os.getenv("REX_LEDGER_DIR") and not st.newest(mine) then
      return "warn", st.rc().shown .. " sets REX_LEDGER_DIR, but Rex runs without it: the actions read " .. mine,
        "Give setup{ dir = ... } the same directory, or start Rex with REX_LEDGER_DIR set"
    end
    return "ok", "the actions, the hook and the recorder all default to " .. mine
  end
  local fix = "Put export REX_LEDGER_DIR=" .. quoted(mine) .. " above the ledger.sh line in " .. st.rc().shown
    .. ", open a new pane and start the recorder from it; or remove dir from setup{} to use " .. theirs
  local here, there = st.newest(mine), st.newest(theirs)
  if there and (not here or there.ts > here.ts) then
    return "fail", "the actions read " .. mine .. ", but the newest command was recorded in " .. theirs, fix
  end
  if here and here.ts >= (st.now - DAY) * 1000 then
    return "ok", "setup{} sets " .. mine .. ", and commands are being recorded there"
  end
  return "warn", "only setup{} sets " .. mine .. ": the hook and the recorder use " .. theirs
    .. " unless their own environment sets REX_LEDGER_DIR", fix
end

local function check_hook(st)
  local since = (st.now - DAY) * 1000
  local block = st.ctx.block_id
  local mine
  for _, r in ipairs(st.recent("commands")) do
    for _, rec in ipairs(r.file.rows) do
      if block and is_command(rec) and rec.block == block and rec.ts >= since and (not mine or rec.ts > mine.ts) then
        mine = rec
      end
    end
  end
  if mine then return "ok", "this pane's shell records its commands (the last one ran " .. ago(mine.ts) .. ")" end
  local newest = st.newest(st.cfg.dir)
  if newest and not block then
    return "ok", "the last command was recorded " .. ago(newest.ts) .. "; run this from a pane to check its shell"
  end

  local rc = st.rc()
  local summary = newest
    and "this pane has recorded nothing in the last day (the last command from any pane ran " .. ago(newest.ts) .. ")"
    or "no command has been recorded yet"
  if not rc.sourced then
    return newest and "warn" or "fail", summary .. ", and " .. rc.shown .. " does not source the hook",
      "Add this as the last line of " .. rc.shown .. " and open a new pane: " .. st.source_line
  end
  if rc.after then
    return "warn", summary .. "; " .. rc.shown .. " has more lines after the hook, which must come last",
      "Make this the last line of " .. rc.shown .. " and open a new pane: " .. st.source_line
  end
  return "warn", summary .. ", although " .. rc.shown .. " mentions the hook",
    "Run a command in this pane and check again. If this stays, open a new pane, look for a line starting with \"rex-ledger:\" in it, and check that "
      .. rc.shown .. " ends with: " .. st.source_line
end

local function check_shell(st)
  local shell = st.shell()
  if not shell.fine then error(shell.why, 0) end
  local found = shell.found
  if not found then return "ok", "not checked: " .. tostring(shell.why) end
  if found.name == "zsh" then return "ok", "this pane runs zsh, which the hook supports" end
  if found.name ~= "bash" then
    return "warn", "this pane runs " .. found.name .. ", and hooks/ledger.sh needs Bash 5.1+ or zsh",
      "Use Bash 5.1+ or zsh in the panes you want recorded"
  end
  if not found.path then return "ok", "this pane runs Bash; its version is not checked, because Rex gave no path for it" end
  local out = run({ found.path, "--version" }).stdout or ""
  local major, minor = out:match("(%d+)%.(%d+)")
  major, minor = tonumber(major), tonumber(minor)
  if not major then return "warn", "cannot tell the version of " .. found.path end
  local version = found.path .. " is Bash " .. major .. "." .. minor
  if major < 5 then
    return "fail", version .. ": the hook refuses to load below 5.0",
      "Install a newer Bash (macOS: brew install bash), make it the shell of your panes and open a new one"
  end
  if major == 5 and minor == 0 then
    return "warn", version .. ": the hook loads, but can record the wrong line after one kept out of history",
      "Use Bash 5.1 or later in your panes"
  end
  return "ok", version
end

local function check_recorder(st)
  local cfg = st.cfg
  if not cfg.snippets then return "ok", "output snippets are switched off (snippets = false), so no recorder is needed" end
  local commands, have = {}, {}
  for _, r in ipairs(st.recent("commands")) do
    for _, rec in ipairs(r.file.rows) do
      if is_command(rec) and type(rec.block) == "string" and type(rec.id) == "string" then
        commands[#commands + 1] = { id = rec.id, ended = end_ms(rec), day = r.day }
      end
    end
  end
  for _, r in ipairs(st.recent("snippets")) do
    for _, rec in ipairs(r.file.rows) do
      if rec.kind == "snippet" and type(rec.cmd_id) == "string" then have[rec.cmd_id] = true end
    end
  end
  table.sort(commands, function(a, b) return a.ended > b.ended end)
  -- How many of the newest commands in a row have no output. One that ended
  -- just now may still get it.
  local missing, first = 0, nil
  for _, rec in ipairs(commands) do
    if have[rec.id] then
      if missing == 0 then return "ok", "the newest command from a pane has its output" end
      break
    elseif st.now * 1000 - rec.ended >= GRACE_MS then
      missing, first = missing + 1, first or rec
      if missing == LOOK then break end
    end
  end
  if not first then return "ok", "not checked: no recent command from a pane to judge by" end

  -- Counted from the file read above, the way the recorder counts its limit.
  if (st.file(cfg.dir, "snippets", first.day)).lines >= cfg.max_snippets_per_day then
    return "warn", first.day .. " has reached max_snippets_per_day (" .. cfg.max_snippets_per_day .. "), so the recorder stores no more output",
      "Restart the recorder with a higher limit: REX_LEDGER_MAX_SNIPPETS_PER_DAY=" .. math.max(1000, cfg.max_snippets_per_day * 2)
        .. " " .. st.recorder_line
  end
  return "warn", (missing == 1 and "the newest command has no output" or "the newest " .. missing .. " commands have no output")
    .. ": the recorder is probably not running (commands on an ignore list, or from before it started, have none either)",
    "Start it and leave it running, then run a command and check again: " .. st.recorder_line
end

local function check_integrity(st)
  local problems, fixes = {}, {}
  local status = "warn"
  for _, kind in ipairs({ "commands", "snippets" }) do
    for _, r in ipairs(st.recent(kind)) do
      local file, path = r.file, r.path
      local name = kind .. "/" .. r.day .. ".jsonl"
      if file.err then
        status = "fail"
        problems[#problems + 1] = "cannot read " .. name
        fixes[#fixes + 1] = "chmod 600 " .. quoted(path)
      end
      if file.bad > 0 then
        problems[#problems + 1] = plural(file.bad, "unreadable line") .. " in " .. name .. " (first: line " .. file.first_bad .. ")"
        fixes[#fixes + 1] = "delete the unreadable lines from " .. quoted(path) .. " (searches skip them; other entries are fine)"
      end
      if file.torn then
        problems[#problems + 1] = name .. " ends in half a line"
        fixes[#fixes + 1] = "nothing to do for the half line: the next write starts a new one"
      end
    end
    for _, day in ipairs(store.list_days(st.cfg, kind, ".tmp")) do
      problems[#problems + 1] = kind .. "/" .. day .. ".jsonl.tmp is left over from an interrupted ledger_forget"
      fixes[#fixes + 1] = "rm " .. quoted(store.path(st.cfg, kind, day) .. ".tmp")
    end
  end
  if #problems == 0 then return "ok", "every line in the recent day files is readable" end
  return status, table.concat(problems, "; "), table.concat(fixes, "; ")
end

local function check_retention(st)
  local parts = {}
  for _, kind in ipairs({ "commands", "snippets" }) do
    local days = store.list_days(st.cfg, kind)
    table.sort(days)
    parts[#parts + 1] = plural(#days, kind:sub(1, -2) .. " day file") .. (days[1] and " (oldest " .. days[1] .. ")" or "")
  end
  local function keep(n) return n > 0 and "kept " .. plural(n, "day") or "kept forever" end
  local summary = parts[1] .. " " .. keep(st.cfg.retention_days) .. ", " .. parts[2] .. " " .. keep(st.cfg.snippet_retention_days)
  if st.version == "0.0.0" then summary = summary .. "; this copy reports 0.0.0: it was installed from a branch, not a release" end
  return "ok", summary
end

-- id, and a function that returns status ("ok", "warn", "fail"), summary, fix.
local CHECKS = {
  { "data_dir", check_data_dir },
  { "dir_match", check_dir_match },
  { "hook", check_hook },
  { "shell", check_shell },
  { "recorder", check_recorder },
  { "integrity", check_integrity },
  { "retention", check_retention },
}

-- check runs every check and returns { ok, problems, version, dir, checks }.
-- ok means that no check warns or fails. A check that raises becomes a failed
-- row, so it cannot hide what the others found.
function M.check(cfg, ctx)
  local st = new_state(cfg, ctx or {})
  local loaded, ledger = pcall(require, "rex_ledger")
  st.version = loaded and type(ledger) == "table" and ledger.version or nil
  local out = { problems = 0, version = st.version, dir = cfg.dir, checks = {} }
  for _, c in ipairs(CHECKS) do
    local fine, status, summary, fix = pcall(c[2], st)
    if not fine then status, summary, fix = "fail", "this check could not finish: " .. tostring(status), nil end
    if status ~= "ok" then out.problems = out.problems + 1 end
    out.checks[#out.checks + 1] = { id = c[1], status = status, summary = summary, fix = fix }
  end
  out.ok = out.problems == 0
  return out
end

local ICONS = { ok = "document", warn = "gear", fail = "gear" }

-- items builds the rex.ui.pick list, problems first.
function M.items(result)
  local out = {}
  for _, status in ipairs({ "fail", "warn", "ok" }) do
    for _, c in ipairs(result.checks) do
      if c.status == status then
        out[#out + 1] = {
          id = c.id,
          title = status:upper() .. "  " .. c.summary,
          subtitle = c.fix,
          detail = c.id,
          icon = ICONS[status],
        }
      end
    end
  end
  return out
end

-- show puts the result on screen. The answer means nothing, and with no app to
-- ask the caller still gets the result, with the reason in it.
local function show(result)
  -- docs: customize/custom-ui "Asking for a Choice"
  local id, why = rex.ui.pick({
    title = result.ok and "Ledger: all checks passed" or "Ledger: " .. plural(result.problems, "problem"),
    items = M.items(result),
  })
  if id == nil and why ~= "cancelled" then result.not_shown = tostring(why) end
end

local active_cfg
local defined = false

-- define registers the action. Like actions.define it must run while the config
-- file loads, and a second setup{} only replaces the options.
function M.define(cfg)
  active_cfg = cfg
  if defined then return end
  defined = true
  -- docs: customize/actions "Defining an Action"
  rex.action({
    name = "ledger_doctor",
    title = "Ledger: Check Setup",
    category = "Ledger",
    description = "Check the data directory, shell hook, recorder and day files, and show how to fix what is wrong. quiet=true only returns the JSON.",
    keywords = "ledger diagnose troubleshoot missing output commands",
    args = { quiet = "boolean?" },
    run = function(ctx, args)
      local result = M.check(active_cfg, ctx)
      if not args.quiet then show(result) end
      return result
    end,
  })
end

return M
