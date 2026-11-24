-- Assertions that run inside the real Rex Lua runtime. Driven by smoke.sh:
--
--   rex do -s SESSION -b BLOCK tests/verify.lua dir=DATA_DIR phase=hook|actions
--
-- Phases:
--   hook     the shell hook wrote the right records (needs commands sent first)
--   rerun    the pane executed what ledger_rerun typed
--   actions  the ledger_* actions work against those records and the snippets
--            the recorder wrote. rex.ui.pick is replaced by a stub that
--            answers from a script, so no prompt reaches a connected app.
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

if phase == "hook" then
  local r = one("echo hi \"q\" \\\\ back")
  check("quotes and backslashes survive", r ~= nil)
  r = one("false")
  check("false -> exit 1", r and r.exit == 1, r and r.exit)
  r = one("echo $?")
  check("$? is intact inside the command", r and r.exit == 0)
  r = one("sleep 1; cd /var/tmp")
  check("duration >= 1000 ms", r and r.dur_ms >= 1000 and r.dur_ms < 3000, r and r.dur_ms)
  check("cwd after cd", r and r.cwd == "/var/tmp", r and r.cwd)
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

  local rr, rerr = rex.invoke("ledger_rerun", { id = one("echo rerun-target").id, block = args.block })
  check("ledger_rerun writes into the pane", rr and rr.entered and rr.bytes_written and rr.bytes_written > 0, rerr)

  -- ledger_search with rex.ui.pick stubbed: no prompt reaches a client.
  local picks = {}
  local real_pick = rex.ui.pick
  local answers = { rec.id, "output" }
  rex.ui.pick = function(opts)
    picks[#picks + 1] = opts
    return table.remove(answers, 1)
  end
  local sres, serr = rex.invoke("ledger_search", { query = "marker-output-line" })
  rex.ui.pick = real_pick
  check("search showed a pick with the match", picks[1] and #picks[1].items == 1 and picks[1].items[1].id == rec.id, serr)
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
elseif phase == "rerun" then
  -- Run after the pane had time to execute what ledger_rerun typed.
  check("rerun ran the command again in the pane", #by_cmd("echo rerun-target") == 2, #by_cmd("echo rerun-target"))
else
  error("unknown phase " .. phase, 0)
end

print(state.failures == 0 and "ALL PASSED" or (state.failures .. " FAILED"))
if state.failures > 0 then rex.stop(1) end
