-- Unit checks for the store, poller, redactor and config, run in Rex's own Lua:
--
--   rex do tests/unit.lua dir=EMPTY_SCRATCH_DIR
--
-- tests/e2e_rex.sh runs it on the disposable server.
local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]*$")
local dir = assert(rex.args.dir, "dir=... is required")
package.path = here .. "/../lua/?.lua;" .. here .. "/../lua/?/init.lua;" .. package.path
local store = require("rex_ledger.store")
local redact = require("rex_ledger.redact")
local capture = require("rex_ledger.capture")
local config = require("rex_ledger.config")

local state = { failures = 0 }
local function check(name, cond, detail)
  if not cond then state.failures = state.failures + 1 end
  print((cond and "ok    " or "FAIL  ") .. name .. (not cond and detail ~= nil and (": " .. tostring(detail)) or ""))
end

local function write(path, text, mode)
  local f = assert(io.open(path, mode or "w"))
  assert(f:write(text))
  assert(f:close())
end
local function read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end
local clock = os.time() * 1000
local function row(id, cmd, ts)
  return rex.json.encode({ v = 1, kind = "command", id = id, ts = ts or clock, dur_ms = 0, exit = 0, cmd = cmd, cwd = "/", block = "b" }) .. "\n"
end
local function fresh(name)
  local cfg = config.merge({ dir = dir .. "/" .. name, view_dir = dir .. "/" .. name .. "/view" })
  assert(store.private_tree(cfg))
  return cfg
end
local function ids(recs)
  local out = {}
  for _, r in ipairs(recs) do out[#out + 1] = r.id end
  return table.concat(out, ",")
end
local today = store.day_of(os.time())
local later = clock + 1 -- just after the rows a poller starts with

-- Poller: ledger_forget rewrites the file under a running recorder.
do
  local cfg = fresh("poller")
  local path = store.path(cfg, "commands", today)
  write(path, row("old1", "echo a long command that will be forgotten") .. row("old2", "echo old"))
  local p = store.poller(cfg)
  check("poller: starts at the end", ids(p:poll()) == "")
  write(path, row("new1", "echo new", later), "a")
  check("poller: a new row", ids(p:poll()) == "new1")
  store.forget(cfg, function(r) return r.id == "old1" end)
  check("poller: a shrunk file replays nothing", ids(p:poll()) == "")
  store.forget(cfg, function(r) return r.id == "old2" end)
  write(path, row("new2", "echo " .. string.rep("x", 300), later + 1), "a")
  check("poller: a row that outgrows the deleted one is not lost", ids(p:poll()) == "new2")
  write(path, row("new3", "echo partial", later + 2):sub(1, 20), "a")
  check("poller: waits for a whole line", ids(p:poll()) == "")
  write(path, row("new3", "echo partial", later + 2):sub(21), "a")
  check("poller: then returns it once", ids(p:poll()) == "new3" and ids(p:poll()) == "")
end

-- Forget.
do
  local cfg = fresh("forget")
  local path = store.path(cfg, "commands", today)
  write(path, row("a", "echo a") .. row("b", "echo b") .. '{"torn":')
  assert(store.mkdir(cfg.view_dir, true))
  write(store.view_path(cfg, "a"), "secret output")
  local dry, matched = store.forget(cfg, function(r) return r.cmd == "echo a" end, { dry = true })
  check("forget: dry run counts and names the match", dry.commands == 1 and matched.a and not matched.b)
  store.forget(cfg, function(r) return matched[r.id] end)
  check("forget: keeps other rows and a partial last line", read(path) == row("b", "echo b") .. '{"torn":', read(path))
  check("forget: removes the viewed output", read(store.view_path(cfg, "a")) == nil)

  -- A row appended by a shell while the file is being rewritten.
  write(path, row("a", "echo a") .. row("b", "echo b"))
  local exec = rex.exec
  rex.exec = function(argv, ...)
    if argv[1] == "chmod" then write(path, row("c", "echo during"), "a") end
    return exec(argv, ...)
  end
  store.forget(cfg, function(r) return r.id == "a" end)
  check("forget: keeps a row appended meanwhile", read(path) == row("b", "echo b") .. row("c", "echo during"), read(path))

  -- A failed step must leave the original alone.
  local before = read(path)
  rex.exec = function(argv, ...)
    if argv[1] == "chmod" then return { ok = false, stderr = "simulated" } end
    return exec(argv, ...)
  end
  local ok = pcall(store.forget, cfg, function(r) return r.id == "b" end)
  rex.exec = exec
  check("forget: a failed rewrite raises and changes nothing", not ok and read(path) == before and read(path .. ".tmp") == nil)
end

-- Retention far beyond four-digit years must not match today's file.
do
  local cfg = fresh("prune")
  write(store.path(cfg, "commands", today), row("a", "echo a"))
  cfg.retention_days = 400000
  store.prune(cfg)
  check("prune: a huge retention keeps today", read(store.path(cfg, "commands", today)) ~= nil)
end

-- Redaction: the hook's shapes, plus those only output has.
for _, t in ipairs({
  "curl https://api.example.com/v1?token=LEAK", "tool --env=DB_PASSWORD=LEAK", "error: password=LEAK",
  'curl --data="password=LEAK" h', "FOO:\nAPI_KEY=LEAK", "tool --api-key=LEAK x", "X-Api-Key: LEAK",
  "TOKEN=$'LEAK'", "redis://:LEAK@host", "PASSWORD=ab'LEAK'", 'PASSWORD="a\\"LEAK"', "PASSWORD=one\\ LEAK",
  "curl -u 'user:one LEAK' h", "curl --user u:LEAK h", "curl -u u:LEAK h", "mysql -p'one LEAK' db",
  "mysql -pLEAK -P3306 db", "https://u:p@LEAK@host/r", "tool --password 'one LEAK' x", "sshpass -p LEAK ssh h",
  "$ curl \\\n>   -u alice:LEAK https://h", "$ mysql -u root \\\n> -pLEAK", "AUTHORIZATION: Basic LEAKLEAK",
  '{"password": "LEAK", "a": 1}', "ghp_LEAKLEAKLEAKLEAK", "xoxb-LEAKLEAKLEAK",
  "LEAK\n-----END RSA PRIVATE KEY-----\n$", "-----BEGIN PRIVATE KEY-----\nLEAK",
  "-----BEGIN PGP PRIVATE KEY BLOCK-----\nLEAK\n-----END PGP PRIVATE KEY BLOCK-----",
}) do
  local out = redact.redact(t)
  check("redact: " .. t:gsub("\n", "\\n"), not out:find("LEAK", 1, true), out)
end
for t, want in pairs({
  ["git checkout task-implementation-notes"] = "git checkout task-implementation-notes",
  ["echo TOKEN=$VAR"] = "echo TOKEN=$VAR",
  ['curl -d "token=x" http://keep "y"'] = 'curl -d "token=[REDACTED]" http://keep "y"',
  ['{"password": "x", "a": 1}'] = '{"password": "[REDACTED]", "a": 1}',
  ["mkdir -pv a"] = "mkdir -pv a",
}) do
  check("redact keeps the rest: " .. t, redact.redact(t) == want, redact.redact(t))
end
for _, c in ipairs({ "a", "-", "token", "x=", "://", "curl -u " }) do
  local t0 = os.clock()
  redact.redact(string.rep(c, 16000 / #c))
  check("redact: 16 KB of '" .. c .. "' under 1 s", os.clock() - t0 < 1, os.clock() - t0)
end
for pat, good in pairs({ ["ZZ%d+"] = true, ["(a)[]x]"] = true, ["%b()x"] = true, ["a%"] = false, ["Z%d+["] = false, ["(a"] = false, ["a)"] = false }) do
  check("check_pattern: " .. pat, (redact.check_pattern(pat) == nil) == good, redact.check_pattern(pat))
end

-- Capture, with the pane replaced by a string.
do
  local real = rex.call
  local function tail(screen, max, cmd, fn)
    rex.call = function(method, p)
      if method:find("format$") then return { content = screen:sub(1, max), total = #screen, id = "x" } end
      return { data = screen:sub(p.args.offset + 1), eof = true }
    end
    local r = capture.tail("s", "b", max, cmd, fn)
    rex.call = real
    return r
  end
  local r = tail("$ make\ncompiling\nERROR-LINE\nmake: done\n$", 4000, "make")
  check("capture: output that mentions the command is not the anchor", r.anchored and r.text:find("ERROR-LINE", 1, true), r.text)
  r = tail("$ cat x\n" .. string.rep("z", 9000) .. "\n$", 4000, "cat x")
  check("capture: one very long line is kept", #r.text > 3900 and #r.text <= 4000, #r.text)
  r = tail(string.rep("z", 5000) .. " PASSWORD=" .. string.rep("L", 6000) .. "\n$", 4000, "cat x", redact.redact)
  check("capture: a secret the cut splits is still redacted", not r.text:find("LLL", 1, true), r.text:sub(1, 80))
end

-- Config: values from `rex do recorder.lua k=v` are strings.
do
  local cfg = config.merge({ ignore_dirs = "/a:/b", redact_patterns = "Z%d+" })
  check("config: list options split like their env vars", #cfg.ignore_dirs == 2 and cfg.redact_patterns[1] == "Z%d+")
  check("config: wrong types are refused", not pcall(config.merge, { snippet_bytes = "many" }))
  check("config: snippet_bytes=0 is refused", not pcall(config.merge, { snippet_bytes = 0 }))
end

print(state.failures == 0 and "ALL PASSED" or (state.failures .. " FAILED"))
if state.failures > 0 then rex.stop(1) end
