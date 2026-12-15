-- Assertions that run inside the real Rex Lua runtime. Driven by smoke.sh:
--
--   rex do -s SESSION -b BLOCK tests/verify.lua dir=DATA_DIR phase=NAME
--
-- Phases:
--   blank    distinct command IDs and full output lines in raw snippet rows
--   hook     the shell hook wrote the right records (needs commands sent first)
--   actions  the ledger_* actions work against those records and the snippets
--            the recorder wrote. rex.ui.pick is replaced by a stub that
--            answers from a script, so no prompt reaches a connected app.
--            Re-run is typed WITHOUT Enter here; smoke.sh then checks that the
--            pane did not run it (phase norun).
--   norun    after `actions`: the typed command has not been executed
--   busy     while the pane runs a program: ledger_rerun refuses to type
--   confirm  re-run with an explicit "yes" from the stubbed confirmation
--   rerun    after `confirm`: the pane executed it exactly once more
--   bench    search speed over a large generated ledger
local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]*$")
local args = rex.args
local dir = assert(args.dir, "dir=... is required")
local phase = assert(args.phase, "phase=... is required")

package.path = here .. "/../lua/?.lua;" .. here .. "/../lua/?/init.lua;" .. package.path
local ledger = require("rex_ledger")
local store = require("rex_ledger.store")
local actions = require("rex_ledger.actions")

local cfg = ledger.setup({ dir = dir, view_dir = dir .. "/view" })

-- A table, not a local number: after a rex.invoke of an action that raised, a
-- plain upvalue counter was observed to lose later increments (see
-- docs/DESIGN.md, "New findings"). Table fields are unaffected.
local state = { failures = 0 }
local function check(name, cond, detail)
  if cond then
    print("ok    " .. name)
  else
    state.failures = state.failures + 1
    print("FAIL  " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

-- Newest-first records for `cmd`.
local function by_cmd(cmd)
  local out = {}
  for _, r in ipairs(store.search(cfg, { limit = 2000 })) do
    if r.cmd == cmd then out[#out + 1] = r end
  end
  return out
end

local function one(cmd)
  local recs = by_cmd(cmd)
  check("record exists: " .. cmd, #recs >= 1, "found " .. #recs)
  return recs[1]
end

if phase == "blank" then
  local function rows(kind)
    -- Read the whole file to avoid Rex splitting a long line in f:lines().
    local f = assert(io.open(assert(args.snapshot) .. "." .. kind, "r"))
    local raw = assert(f:read("*a"))
    f:close()
    local out = {}
    for line in raw:gmatch("[^\n]+") do
      out[#out + 1] = assert(rex.json.decode(line))
    end
    return out
  end
  local commands, snippets = rows("commands"), rows("snippets")
  check("only the two real commands and their snippets were written", #commands == 2 and #snippets == 2)
  check("the real commands have distinct IDs", commands[1] and commands[2] and commands[1].id ~= commands[2].id)
  for i, marker in ipairs({ "A", "B" }) do
    local cmd = commands[i]
    check("recorded marker command " .. marker, cmd and cmd.cmd == "printf 'ledger-blank-%s\\n' " .. marker)
    local matches, has_output = 0, false
    for _, snip in ipairs(snippets) do
      if cmd and snip.cmd_id == cmd.id then
        matches = matches + 1
        has_output = ("\n" .. snip.text .. "\n"):find("\nledger-blank-" .. marker .. "\n", 1, true)
      end
    end
    check("one snippet for " .. marker .. " with its full output line", matches == 1 and has_output)
  end
elseif phase == "hook" then
  local r = one("echo hi \"q\" \\\\ back")
  check("quotes and backslashes survive", r ~= nil)
  r = one("false")
  check("false -> exit 1", r and r.exit == 1, r and r.exit)
  r = one("echo $?")
  check("$? is intact inside the command", r and r.exit == 0)
  r = one("sleep 1; cd next")
  check("duration >= 1000 ms", r and r.dur_ms >= 1000 and r.dur_ms < 3000, r and r.dur_ms)
  check("cwd after cd", r and r.cwd == args.cwd, r and r.cwd)
  check("session/block stamped", r and r.session == args.session and r.block == args.block)
  check("host/user/shell present", r and r.host and r.user and r.shell == "bash")
  check("human by default", r and r.actor == "human" and r.actor_src == "default")
  r = one("true # as agent")
  check("agent via CLAUDECODE", r and r.actor == "agent" and r.actor_src == "env:CLAUDECODE", r and r.actor_src)
  r = one("true # forced human")
  check("REX_LEDGER_ACTOR beats agent vars", r and r.actor == "human" and r.actor_src == "env:REX_LEDGER_ACTOR")
  local n = 0
  for _, rec in ipairs(store.search(cfg, { limit = 2000 })) do
    if rec.cmd == "" then n = n + 1 end
  end
  check("no empty-command records (rc-file noise)", n == 0, n)
  check("filter failed=true", #store.search(cfg, { failed = true }) >= 1)
  check("filter actor=agent", #store.search(cfg, { actor = "agent" }) >= 1)
  check("filter query is case-insensitive", #store.search(cfg, { query = "SLEEP 1" }) >= 1)
  check("filter here (session)", #store.search(cfg, { session = args.session }) >= 1)
  check("filter other session is empty", #store.search(cfg, { session = "session:none" }) == 0)
  check("unique collapses repeats", #store.search(cfg, { query = "repeat-me", unique = true }) == 1)
  check("non-unique keeps repeats", #store.search(cfg, { query = "repeat-me" }) == 3)
elseif phase == "actions" then
  local marker = "ledger-snippet-check"
  local first = rex.invoke("ledger_list", { query = marker })
  local entry = first and first.count == 1 and first.entries[1]
  check("ledger_list returns the first command from the installed action proof",
    entry and entry.cmd == "printf '%s\\n' " .. marker and entry.id == args.first_id)
  local snippet = entry and rex.invoke("ledger_output", { id = entry.id })
  check("ledger_output links the first command ID to a complete marker line",
    snippet and snippet.id == entry.id and ("\n" .. snippet.text .. "\n"):find("\n" .. marker .. "\n", 1, true))

  local rec = one("echo marker-output-line; seq 1 5")
  local list = rex.invoke("ledger_list", { query = "marker-output-line" })
  check("ledger_list returns the entry", list and list.count == 1 and list.entries[1].id == rec.id)

  local out, err = rex.invoke("ledger_output", { id = rec.id })
  check("ledger_output returns a snippet", out and out.text and out.text:find("marker-output-line", 1, true), err)
  check("snippet is anchored at the command", out and out.anchored == true)
  check("snippet has the output", out and out.text:find("\n5", 1, true))

  local big = one("seq 1 3000")
  local bigout = rex.invoke("ledger_output", { id = big.id })
  check("big output snippet is a tail <= snippet_bytes", bigout and bigout.truncated and #bigout.text <= cfg.snippet_bytes)
  check("big output snippet reaches the end of the output", bigout and bigout.text:find("\n3000\n", 1, true))

  local _, nerr = rex.invoke("ledger_output", { id = "no-such-id" })
  check("unknown id is an error", nerr ~= nil)

  local jump, jerr = rex.invoke("ledger_jump", { id = rec.id })
  check("ledger_jump focuses the block", jump and jump.block_id == args.block, jerr)

  -- Re-run: types without Enter by default; Enter needs a confirmation.
  local target = one("echo rerun-target")
  local rr, rerr = rex.invoke("ledger_rerun", { id = target.id, block = args.block })
  check("ledger_rerun types into the pane", rr and rr.bytes_written and rr.bytes_written > 0, rerr)
  check("ledger_rerun does not press Enter by default", rr and rr.entered == false)
  local _, eerr = rex.invoke("ledger_rerun", { id = target.id, block = args.block, enter = true, force = true })
  check("enter=true with no client to ask is an error, not a silent Enter", eerr ~= nil, eerr)
  do
    local real = rex.ui.pick
    local asked = {}
    rex.ui.pick = function(opts)
      asked[#asked + 1] = opts
      return "cancel"
    end
    local c, cerr = rex.invoke("ledger_rerun", { id = target.id, block = args.block, enter = true, force = true })
    rex.ui.pick = real
    check("enter=true asks first, showing the full command", asked[1] and asked[1].items[1].title:find("echo rerun-target", 1, true), cerr)
    check("answering cancel sends nothing", c and c.cancelled == true and c.entered == false)
  end

  -- Redaction, forget and prune.
  local secret = one("echo GITHUB_TOKEN=[REDACTED]")
  local sout = secret and rex.invoke("ledger_output", { id = secret.id })
  check("secret in the command is redacted by the hook", secret ~= nil)
  check("secret in the snippet is redacted", sout and sout.text and not sout.text:find("ghp_abcdef", 1, true)
    and sout.text:find("[REDACTED]", 1, true), sout and sout.text)
  local after = one("echo after-restart")
  local aout = after and rex.invoke("ledger_output", { id = after.id })
  check("recorder restart: later commands still get snippets", aout and aout.text and aout.text:find("after-restart", 1, true))
  local fm = one("echo forget-me")
  local dry = rex.invoke("ledger_forget", { id = fm.id, confirm = false })
  do
    local real = rex.ui.pick
    rex.ui.pick = function() return "no" end
    dry = rex.invoke("ledger_forget", { id = fm.id })
    rex.ui.pick = real
  end
  check("forget: declining deletes nothing", dry and dry.message == "cancelled" and dry.would_forget.commands == 1 and #by_cmd("echo forget-me") == 1)
  local gone = rex.invoke("ledger_forget", { id = fm.id, confirm = true })
  check("forget: confirm deletes the command and its snippet", gone and gone.forgotten.commands == 1 and #by_cmd("echo forget-me") == 0, gone and gone.message)
  check("forget: other entries survive", #by_cmd("echo rerun-target") >= 1)
  local _, ferr = rex.invoke("ledger_forget", {})
  check("forget: needs a criterion", ferr ~= nil)
  -- forget refuses empty / zero / conflicting filters (nothing is deleted).
  local before_n = #store.search(cfg, { days = 3650, limit = 100000 })
  for label, fargs in pairs({
    ["empty query"] = { query = "", confirm = true },
    ["before_days=0"] = { before_days = 0, confirm = true },
    ["negative before_days"] = { before_days = -5, confirm = true },
    ["all with query"] = { all = true, query = "x", confirm = true },
    ["all with id"] = { all = true, id = "x", confirm = true },
    ["empty id"] = { id = "", confirm = true },
  }) do
    local fres, ferr2 = rex.invoke("ledger_forget", fargs)
    check("forget refuses " .. label, fres == nil and ferr2 ~= nil, ferr2)
  end
  check("forget refusals deleted nothing", #store.search(cfg, { days = 3650, limit = 100000 }) == before_n)

  -- Enter is withheld for anything the dialog cannot show or that could act as a key.
  for label, cmd in pairs({ cr = "echo a\rb", tab = "echo a\tb", esc = "echo \27[A", nl = "echo a\nb",
    long = "echo " .. string.rep("x", 600) }) do
    check("enter refused: " .. label, actions.enter_refusal({ cmd = cmd }) ~= nil)
  end
  check("enter refused: trunc", actions.enter_refusal({ cmd = "echo", trunc = true }) ~= nil)
  check("enter allowed: plain command", actions.enter_refusal({ cmd = "echo rerun-target" }) == nil)

  -- at_prompt trusts the process name only, not fg.pid == child.pid.
  do
    local real_call = rex.call
    local function with(res)
      rex.call = function() return res end
      local ok, why = actions.at_prompt({ session_id = "s" }, "b")
      rex.call = real_call
      return ok, why
    end
    check("at_prompt: vim started directly (fg == child) is not a prompt",
      with({ foreground = { pid = 5, name = "vim" }, child = { pid = 5 } }) == false)
    check("at_prompt: bash is a prompt", with({ foreground = { pid = 5, name = "bash", cwd = "/" }, child = { pid = 5 } }) == true)
    check("at_prompt: login shell -bash is a prompt", with({ foreground = { pid = 5, name = "-bash", cwd = "/" } }) == true)
  end

  -- The snippet redactor covers what the hook covers.
  do
    local redact = require("rex_ledger.redact")
    for _, t in ipairs({ "mysql -u r -pZZSECRET db", "MYSQL -PZZSECRET db", "sshpass -p ZZSECRET ssh h",
      "curl -s -u u:ZZSECRET http://h", "tool --password ZZSECRET x", "tool --api-key ZZSECRET x",
      "GHP_abcdefghijklmnopqrstuvwxyz0123",
      "$ echo mysql -pZZSECRET db\nmysql -pZZSECRET db\n$ curl -u u:ZZSECRET h\ncurl -u u:ZZSECRET h" }) do
      local out = redact.redact(t)
      check("redact.lua: " .. t, not out:find("ZZSECRET", 1, true) and not out:find("abcdefghijkl", 1, true), out)
    end
  end

  local pr = rex.invoke("ledger_prune", {})
  check("prune runs (nothing is old enough)", pr and pr.pruned and pr.pruned.commands == 0)
  local lst = rex.invoke("ledger_list", { limit = 5 })
  check("ledger_list reports skipped lines", lst and lst.skipped == 0)

  -- ledger_search with rex.ui.pick stubbed: no prompt reaches a client.
  local picks = {}
  local real_pick = rex.ui.pick
  local answers = { args.first_id, "output" }
  rex.ui.pick = function(opts)
    picks[#picks + 1] = opts
    return table.remove(answers, 1)
  end
  local sres, serr = rex.invoke("ledger_search", { query = marker })
  rex.ui.pick = real_pick
  check("search showed a pick with the match", picks[1] and #picks[1].items == 1 and picks[1].items[1].id == args.first_id, serr)
  check("pick item has title/subtitle/detail/icon", picks[1] and picks[1].items[1].title and picks[1].items[1].subtitle
    and picks[1].items[1].detail and picks[1].items[1].icon)
  check("pick items are within the 2000 limit", picks[1] and #picks[1].items <= 2000)
  check("search -> output opened a pager window", sres and sres.window_id and sres.file, serr)

  local none = rex.invoke("ledger_search", { query = "zzz-no-such-command" })
  check("empty search does not prompt", none and none.message ~= nil)

  -- items() on its own: shapes
  local items = actions.items({ { id = "x", cmd = "ls\nsecond", cwd = os.getenv("HOME") .. "/a", host = "h", actor = "agent", exit = 2, dur_ms = 2500, ts = os.time() * 1000 } })
  check("items: first line only, agent icon, exit detail", items[1].title == "ls" and items[1].icon == "gear"
    and items[1].detail:find("exit 2", 1, true) and items[1].subtitle:find("~/a", 1, true))
elseif phase == "norun" then
  check("typed command was not run without confirmation", #by_cmd("echo rerun-target") == 1, #by_cmd("echo rerun-target"))
elseif phase == "busy" then
  local target = one("echo rerun-target")
  local res, err = rex.invoke("ledger_rerun", { id = target.id, block = args.block })
  check("rerun refuses a pane that is running a program", res == nil and err and err:find("not waiting at a shell prompt", 1, true), err)
elseif phase == "confirm" then
  local target = one("echo rerun-target")
  local real = rex.ui.pick
  rex.ui.pick = function() return "run" end
  local res, err = rex.invoke("ledger_rerun", { id = target.id, block = args.block, enter = true })
  rex.ui.pick = real
  check("confirmed re-run presses Enter", res and res.entered == true, err)
elseif phase == "rerun" then
  -- Run after the pane had time to execute what ledger_rerun typed.
  check("rerun ran the command exactly once more in the pane", #by_cmd("echo rerun-target") == 2, #by_cmd("echo rerun-target"))
elseif phase == "bench" then
  -- 40,000 command records and 4,000 snippets, then time a search over them.
  local n, t0 = 40000, os.clock()
  local day = os.date("%Y-%m-%d")
  rex.exec({ "mkdir", "-p", dir .. "/commands", dir .. "/snippets" })
  local f = assert(io.open(dir .. "/commands/" .. day .. ".jsonl", "a"))
  local base = os.time() * 1000
  for i = 1, n do
    f:write(string.format('{"v":1,"kind":"command","id":"bench.%d","ts":%d,"dur_ms":5,"exit":%d,"cmd":"echo bench-%d needle%d","trunc":false,"cwd":"/tmp/x","host":"h","actor":"human","session":"s","block":"b"}\n',
      i, base - i, i % 7 == 0 and 1 or 0, i, i % 1000))
  end
  f:close()
  local gen = os.clock() - t0
  t0 = os.clock()
  local hits = store.search(cfg, { query = "needle999", limit = 500 })
  local search = os.clock() - t0
  print(string.format("      bench: %d records generated in %.2fs; search over them %.2fs (%d hits)", n, gen, search, #hits))
  check("search over 40k records returns results", #hits == 40, #hits)
  check("search over 40k records takes under 5 s", search < 5, search)
else
  error("unknown phase " .. phase, 0)
end

print(state.failures == 0 and "ALL PASSED" or (state.failures .. " FAILED"))
if state.failures > 0 then rex.stop(1) end
