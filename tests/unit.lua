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

-- BEGIN store subsystem (store.lua): regression checks.
do
  -- A day file over 1 MB: "^.*()\n" raised "pattern/input too complex" (Rex 1.0.1).
  local cfg = fresh("store-big")
  local path = store.path(cfg, "commands", today)
  local parts = {}
  for i = 1, 5000 do parts[i] = row("big" .. i, "echo " .. string.rep("x", 250), clock - i) end
  write(path, table.concat(parts))
  local ok, p = pcall(store.poller, cfg)
  check("store: a poller starts on a day file over 1 MB", ok, p)
  local fok, res = pcall(store.forget, cfg, function(r) return r.id == "big7" end)
  check("store: forget rewrites a day file over 1 MB", fok and res.commands == 1 and store.count_lines(path) == 4999, res)
  write(path, row("bignew", "echo new", later), "a")
  local pok, got = pcall(function() return ids(p:poll()) end)
  check("store: the poller reads on after that rewrite", pok and got == "bignew", got)

  -- One line of 1 MB (garbage after a crash) raised the same error in every search.
  cfg = fresh("store-longline")
  path = store.path(cfg, "commands", today)
  write(path, row("l1", "echo before") .. string.rep("\0", 1100000) .. "\n" .. row("l2", "echo after", later))
  local sok, recs, skipped = pcall(store.search, cfg, { unique = false })
  check("store: search skips one unreadable line of 1 MB", sok and ids(recs) == "l2,l1" and skipped == 1, recs)
  fok, res = pcall(store.forget, cfg, function(r) return r.id == "l1" end)
  check("store: forget keeps that line and the rows around it",
    fok and res.commands == 1 and read(path) == string.rep("\0", 1100000) .. "\n" .. row("l2", "echo after", later), res)
end

do
  -- Valid JSON with a field of the wrong type must not raise in every reader.
  local cfg = fresh("store-types")
  local path = store.path(cfg, "commands", today)
  local function odd(id, field, json)
    local line = row(id, "echo odd " .. id):gsub('"' .. field .. '":[^,}]+', '"' .. field .. '":' .. json)
    assert(line:find('"' .. field .. '":' .. json, 1, true), field)
    return line
  end
  write(path, row("good", "echo good") .. odd("t1", "ts", '"abc"') .. odd("t2", "ts", "true") .. odd("t3", "dur_ms", '"x"')
    .. odd("t4", "cwd", "5") .. odd("t5", "cwd", "[]") .. odd("t6", "exit", "[]") .. odd("t7", "id", "5"))
  local ok, recs = pcall(store.search, cfg, { days = 40000, unique = true })
  check("store: search survives fields of the wrong type", ok and #recs == 8, recs)
  local bad = {}
  for _, r in ipairs(ok and recs or {}) do
    if (r.ts ~= nil and type(r.ts) ~= "number") or (r.dur_ms ~= nil and type(r.dur_ms) ~= "number")
      or (r.cwd ~= nil and type(r.cwd) ~= "string") or (r.exit ~= nil and type(r.exit) ~= "number")
      or (r.id ~= nil and type(r.id) ~= "string") then bad[#bad + 1] = tostring(r.cmd) end
  end
  check("store: such a field is read as absent", ok and #bad == 0, table.concat(bad, ","))
  local qok, qrecs = pcall(store.search, cfg, { days = 40000, query = "ODD" })
  check("store: a query survives them too", qok and #qrecs == 7, qrecs)
  local pok, perr = pcall(function() return store.poller(cfg):poll() end)
  check("store: the poller survives them", pok, perr)
  local before = read(path)
  local fok, res = pcall(store.forget, cfg, function(r) return r.cmd == "echo odd t7" or r.cmd == "echo odd t1" end)
  check("store: forget survives them and drops only rows with an id",
    fok and res.commands == 1 and read(path) == before:gsub('[^\n]*"id":"t1"[^\n]*\n', ""), res)
end

do
  -- A day file that is there but cannot be opened is not an empty one.
  local cfg = fresh("store-unreadable")
  local path = store.path(cfg, "commands", today)
  write(path, row("u1", "echo hidden"))
  rex.exec({ "chmod", "000", path })
  if read(path) ~= nil then
    check("store: unreadable day file (not checked: this user can read any file)", true)
  else
    local _, skipped = store.search(cfg, {})
    local ok, err = pcall(store.forget, cfg, function() return true end, { dry = true })
    check("store: search counts an unreadable day file as skipped", skipped == 1, skipped)
    check("store: forget says it cannot read a day file", not ok and tostring(err):find("cannot read", 1, true) ~= nil, err)
  end
  rex.exec({ "chmod", "600", path })
  local _, none = store.search(cfg, {})
  check("store: missing day files are not counted as skipped", none == 0, none)

  -- A whole last record without its newline shows in search, so forget drops it.
  cfg = fresh("store-tail")
  path = store.path(cfg, "commands", today)
  write(path, row("t1", "echo one") .. row("t2", "echo two", later):sub(1, -2))
  check("store: search shows a last record without a newline", ids((store.search(cfg, {}))) == "t2,t1")
  local dry = store.forget(cfg, function(r) return r.id == "t2" end, { dry = true })
  local res = store.forget(cfg, function(r) return r.id == "t2" end)
  check("store: forget drops a last record without a newline",
    dry.commands == 1 and res.commands == 1 and read(path) == row("t1", "echo one"), read(path))
  write(path, row("t3", "echo three", later):sub(1, -2), "a")
  store.forget(cfg, function(r) return r.id == "t1" end)
  check("store: and keeps one it was not asked to drop", read(path) == row("t3", "echo three", later):sub(1, -2), read(path))

  -- What a killed rewrite left behind (DAY.jsonl.tmp) holds command lines.
  cfg = fresh("store-tmp")
  path = store.path(cfg, "commands", today)
  local old = store.path(cfg, "commands", "2001-02-03")
  local snip = store.path(cfg, "snippets", today)
  write(path, row("a", "echo a"))
  write(old, row("b", "echo b"))
  write(path .. ".tmp", row("s", "echo stale"))
  write(old .. ".tmp", row("s", "echo stale"))
  write(snip .. ".tmp", "stale\n")
  cfg.retention_days = 30
  local pruned = store.prune(cfg)
  check("prune: removes the leftover of a killed rewrite with its day",
    pruned.commands == 1 and read(old .. ".tmp") == nil and read(path .. ".tmp") ~= nil and read(path) ~= nil, pruned.commands)
  check("store: a leftover is not listed as a day", table.concat(store.list_days(cfg, "commands"), ",") == today)
  local all = store.forget(cfg, nil, { all = true, dry = true })
  check("forget: a dry run of all leaves the leftovers", all.commands == 1 and read(path .. ".tmp") ~= nil)
  store.forget(cfg, nil, { all = true })
  check("forget: all removes the leftovers of killed rewrites",
    read(path) == nil and read(path .. ".tmp") == nil and read(snip .. ".tmp") == nil)
end

do
  -- Coverage: the prune boundary, and bytes that are kept as they are.
  local cfg = fresh("store-prune-edge")
  local now = os.time()
  local kept, gone = store.day_of(now - 2 * 86400), store.day_of(now - 3 * 86400)
  for _, day in ipairs({ today, kept, gone }) do
    write(store.path(cfg, "commands", day), row(day, "echo " .. day))
    write(store.path(cfg, "snippets", day), '{"v":1,"kind":"snippet","cmd_id":"' .. day .. '"}\n')
  end
  cfg.retention_days, cfg.snippet_retention_days = 2, 0
  local pruned = store.prune(cfg)
  check("prune: deletes only day files older than the retention",
    pruned.commands == 1 and read(store.path(cfg, "commands", gone)) == nil and read(store.path(cfg, "commands", kept)) ~= nil, pruned.commands)
  check("prune: snippet retention 0 keeps them as long as their commands",
    pruned.snippets == 1 and read(store.path(cfg, "snippets", gone)) == nil and read(store.path(cfg, "snippets", kept)) ~= nil, pruned.snippets)
  write(store.path(cfg, "commands", gone), row("g", "echo g"))
  write(store.path(cfg, "snippets", gone), "{}\n")
  cfg.retention_days = 0
  pruned = store.prune(cfg)
  check("prune: retention 0 keeps everything", pruned.commands == 0 and pruned.snippets == 0 and read(store.path(cfg, "snippets", gone)) ~= nil)

  cfg = fresh("store-bytes")
  local path = store.path(cfg, "commands", today)
  local crlf = row("c2", "echo crlf"):sub(1, -2) .. "\r\n"
  local raw = '{"v":1,"kind":"command","id":"c3","ts":' .. clock .. ',"cmd":"echo \255\254 \\\\ \\t \240\159\152\128","cwd":"/"}\n'
  write(path, row("c1", "echo first") .. "\n\n" .. crlf .. "not json\n" .. raw .. row("c4", "echo last"))
  local recs, skipped = store.search(cfg, { unique = false })
  check("store: CRLF, blank lines and invalid UTF-8 are read", #recs == 4 and skipped == 1, #recs .. "/" .. skipped)
  store.forget(cfg, function(r) return r.id == "c1" end)
  check("forget: keeps the other lines byte for byte", read(path) == crlf .. "not json\n" .. raw .. row("c4", "echo last"), read(path))
  local r = rex.exec({ "sh", "-c", 'stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"', "sh", path })
  check("forget: the rewritten file is mode 600", r and r.stdout:match("%d+") == "600", r and r.stdout)
  check("forget: no temporary file is left", read(path .. ".tmp") == nil)
  store.forget(cfg, function(r2) return r2.id ~= "c3" end)
  check("forget: a file whose rows all go keeps its unreadable lines", read(path) == "not json\n" .. raw, read(path))
end

do
  -- view_dir is an option: only files the output action wrote may be deleted there.
  local cfg = fresh("store-view")
  local path = store.path(cfg, "commands", today)
  local hook_id = "myhost.4242.1795499300562"
  assert(store.mkdir(cfg.view_dir, true))
  local mine, old = store.view_path(cfg, "a"), cfg.view_dir .. "/" .. hook_id .. ".txt"
  local notes, todo = cfg.view_dir .. "/notes.md", cfg.view_dir .. "/todo.txt"
  for _, f in ipairs({ mine, old, notes, todo, store.view_path(cfg, "fresh") }) do write(f, "text") end
  rex.exec({ "touch", "-t", os.date("%Y%m%d%H%M", os.time() - 3 * 86400), mine, old, notes, todo })
  local pruned = store.prune(cfg)
  check("prune: deletes old view files, and only those", pruned.view == 2 and read(mine) == nil and read(old) == nil
    and read(notes) ~= nil and read(todo) ~= nil and read(store.view_path(cfg, "fresh")) ~= nil, pruned.view)
  write(path, row("a", "echo a") .. row(hook_id, "echo b"))
  write(mine, "text")
  write(old, "text")
  store.forget(cfg, function(r) return r.id == "a" or r.id == hook_id end)
  check("forget: removes the view files of its rows, also one with the old name", read(mine) == nil and read(old) == nil)
  write(path, row("a", "echo a"))
  write(mine, "text")
  write(old, "text")
  store.forget(cfg, nil, { all = true })
  check("forget: all removes the view files and leaves other files in view_dir",
    read(mine) == nil and read(old) == nil and read(store.view_path(cfg, "fresh")) == nil and read(notes) ~= nil and read(todo) ~= nil)
end
do
  -- A snippet file whose last write was cut short must not swallow the next one.
  local cfg = fresh("store-torn")
  local path = store.path(cfg, "snippets", today)
  local rec = { id = "s1", _day = today }
  write(path, '{"v":1,"kind":"snip')
  assert(store.append(cfg, "snippets", today, { kind = "snippet", cmd_id = "s1", text = "one" }))
  assert(store.append(cfg, "snippets", today, { kind = "snippet", cmd_id = "s1", text = "two" }))
  local snip = store.snippet(cfg, rec)
  check("store: append after a cut-short line starts a new one", snip and snip.text == "two" and store.count_lines(path) == 3, read(path))
  write(path, "")
  assert(store.append(cfg, "snippets", today, { kind = "snippet", cmd_id = "s1", text = "three" }))
  check("store: append to an empty file adds no blank line", read(path):sub(1, 1) == "{", read(path))
end
-- END store subsystem.

-- Redaction: the hook's shapes, plus those only output has.
for _, t in ipairs({
  "curl https://api.example.com/v1?token=LEAK", "tool --env=DB_PASSWORD=LEAK", "error: password=LEAK",
  'curl --data="password=LEAK" h', "FOO:\nAPI_KEY=LEAK", "tool --api-key=LEAK x", "X-Api-Key: LEAK",
  "TOKEN=$'LEAK'", "redis://:LEAK@host", "PASSWORD=ab'LEAK'", 'PASSWORD="a\\"LEAK"', "PASSWORD=one\\ LEAK",
  "curl -u 'user:one LEAK' h", "curl --user u:LEAK h", "curl -u u:LEAK h", "mysql -p'one LEAK' db",
  "mysql -pLEAK -P3306 db", "https://u:p@LEAK@host/r", "tool --password 'one LEAK' x", "sshpass -p LEAK ssh h",
  "$ curl \\\n>   -u alice:LEAK https://h", "$ mysql -u root \\\n> -pLEAK", "AUTHORIZATION: Basic LEAKLEAK",
  '{"password": "LEAK", "a": 1}', "ghp_LEAKLEAKLEAKLEAK", "xoxb-LEAKLEAKLEAK",
  "docker login -u me -p LEAK reg.example.com", "podman login reg -u me -p LEAK",
  "npm_LEAKLEAKLEAKLEAKLEAK", "sk_live_LEAKLEAKLEAKLEAK", "hf_LEAKLEAKLEAKLEAKLEAK", "AIzaLEAKLEAKLEAKLEAKLEAK", "rk_test_x sk_test_LEAKLEAKLEAKLEAK",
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
  ["docker run -p 8080:80 nginx"] = "docker run -p 8080:80 nginx",
  ["docker login -u me -p x reg"] = "docker login -u me -p [REDACTED] reg",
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

-- BEGIN redaction and capture subsystem (redact.lua, capture.lua): regression checks.
do
  for _, t in ipairs({
    'curl -H "Authorization: LEAKLEAKLEAK12" h', "authorization:\tLEAK-0123456789",
    'curl -d "{\\"password\\": \\"one LEAK\\"}" h', 'curl -d "{\\"api_key\\":\\"LEAK\\"}" h',
    "tool --client_secret LEAK", "tool --db_password 'one LEAK'", "tool --api_key LEAK", "tool --token2 LEAK",
    "curl -u :LEAK h", "curl -sSu user:LEAK h", "curl -uubuntu:LEAK h", "curl --proxy-user u:LEAK h",
    "[default]\naws_secret_access_key = LEAK/abc", 'password = "one LEAK"', "api_token\t=\tLEAK",
    "mysql -p'a;LEAK' db", "echo a; curl h -u u:LEAK | cat; curl --user v:LEAK h",
    "gpg --batch --passphrase LEAK -c f", "gpg --passphrase=LEAK -c f", "export GPG_PASSPHRASE=LEAK",
    "ssh_passphrase: LEAK", "tool --key-passphrase 'one LEAK' x",
  }) do
    local out = redact.redact(t)
    check("redact: " .. t, not out:find("LEAK", 1, true), out)
  end
  for t, want in pairs({
    ['curl -d "{\\"password\\": \\"x y\\"}" h'] = 'curl -d "{\\"password\\": \\"[REDACTED]\\"}" h',
    ["Authorization: required"] = "Authorization: required",
    ['curl -H "Authorization: $API_TOKEN" h'] = 'curl -H "Authorization: $API_TOKEN" h',
    ["Authorization: Negotiate abcdefgh12"] = "Authorization: Negotiate [REDACTED]",
    ["sshpass -p fake-pass ssh -p 2222 h"] = "sshpass -p [REDACTED] ssh -p 2222 h",
    ["ls --color_mode auto"] = "ls --color_mode auto",
    ['if [ "$TOKEN" == "x" ]; then'] = 'if [ "$TOKEN" == "x" ]; then',
    ["token == null"] = "token == null",
    ["curl -sSu user http://h"] = "curl -sSu user http://h",
  }) do
    check("redact keeps the rest: " .. t, redact.redact(t) == want, redact.redact(t))
  end
  for c, kb in pairs({ ["ask-"] = 16, ["aeyj"] = 16, ["bakia"] = 16, ["-----END PRIVATE KEY-----"] = 64, ["curl\n"] = 16, ["mysql;"] = 16 }) do
    local t0 = os.clock()
    redact.redact(string.rep(c, kb * 1000 / #c))
    check("redact: " .. kb .. " KB of '" .. (c:gsub("\n", "\\n")) .. "' under 0.5 s", os.clock() - t0 < 0.5, os.clock() - t0)
  end
  for pat, good in pairs({ ["%1x"] = false, ["(a)%2"] = false, ["(a%1)"] = false, ["%fa"] = false, ["(a)%1"] = true, ["%f[%w]a"] = true, ["a%%1"] = true }) do
    check("check_pattern: " .. pat, (redact.check_pattern(pat) == nil) == good, redact.check_pattern(pat))
  end
  check("redact_patterns: a position capture is not kept as text", redact.redact("id 5", { "()%d" }) == "id [REDACTED]", redact.redact("id 5", { "()%d" }))
  check("redact_patterns: ^ matches at the start only", redact.redact("xxxyz", { "^x" }) == "[REDACTED]xxyz", redact.redact("xxxyz", { "^x" }))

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
  local r = tail("$ cat x\nPASSWORD=" .. string.rep("L", 600) .. "\n" .. string.rep("line\n", 720) .. "$", 4000, "cat x", redact.redact)
  check("capture: the first line stays when redaction made the text fit", r.anchored and r.text:sub(1, 7) == "$ cat x", r.text:sub(1, 40))
  r = tail("junk\n$ cat y\n" .. string.rep("0123456789\n", 362) .. "123456789\n", 4000, "cat y")
  check("capture: a cut right after a newline keeps the whole first line", r.anchored and r.text:sub(1, 7) == "$ cat y", r.text:sub(1, 40))
  r = tail(string.rep("0123456789\n", 1000), 4000, "cat z")
  check("capture: a cut inside a line drops the partial line", r.text:sub(1, 11) == "0123456789\n" and #r.text <= 4000, r.text:sub(1, 20))
  r = tail("a" .. string.rep("\226\130\172", 4000), 4000, "cat u")
  check("capture: a cut inside a UTF-8 character drops its tail bytes", r.text:sub(1, 3) == "\226\130\172" and #r.text == 3999, #r.text)
end
do
  -- last_line_with used "^.*()\n", which raises "pattern/input too complex" once
  -- the text before the anchored command passes about 1 MB (snippet_bytes is
  -- configurable up to 1e9).
  local real = rex.call
  local screen = string.rep("line of output\n", 100000) .. "$ cat big\nout\n$"
  rex.call = function(method, _p)
    if method:find("format$") then return { content = screen, total = #screen } end
    return { data = "", eof = true }
  end
  local ok, r = pcall(capture.tail, "s", "b", #screen, "cat big")
  rex.call = real
  check("capture: anchoring after more than 1 MB of output does not raise", ok and r and r.anchored and r.text:sub(1, 9) == "$ cat big", ok and r and r.text and r.text:sub(1, 20) or r)
end
-- END redaction and capture subsystem.

-- Config: values from `rex do recorder.lua k=v` are strings.
do
  local cfg = config.merge({ ignore_dirs = "/a:/b", redact_patterns = "Z%d+" })
  check("config: list options split like their env vars", #cfg.ignore_dirs == 2 and cfg.redact_patterns[1] == "Z%d+")
  check("config: wrong types are refused", not pcall(config.merge, { snippet_bytes = "many" }))
  local home = os.getenv("HOME")
  cfg = config.merge({ dir = "~/ledger", view_dir = "~" })
  check("config: ~ in dir and view_dir is the home directory", cfg.dir == home .. "/ledger" and cfg.view_dir == home, cfg.dir)
  check("config: ~ elsewhere in dir is kept", config.merge({ dir = "/a/~/b" }).dir == "/a/~/b" and config.merge({ dir = "~x/b" }).dir == "~x/b")
  check("config: snippet_bytes=0 is refused", not pcall(config.merge, { snippet_bytes = 0 }))
end

-- BEGIN actions and config subsystem (actions.lua, config.lua, init.lua): regression checks.
do
  -- Config: setup{} and `rex do recorder.lua k=v` follow the rules of the env vars.
  check("config: a negative retention or snippet cap is refused", not pcall(config.merge, { retention_days = -1 })
    and not pcall(config.merge, { snippet_retention_days = -1 }) and not pcall(config.merge, { max_snippets_per_day = -1 }))
  check("config: retention 0 (keep everything) is allowed", pcall(config.merge, { retention_days = 0, snippet_retention_days = 0 }))
  check("config: fractional numbers are refused", not pcall(config.merge, { limit = 1.5 }) and not pcall(config.merge, { days = 2.5 })
    and not pcall(config.merge, { snippet_bytes = 10.5 }) and not pcall(config.merge, { days = 0 / 0 }))
  check("config: key must be a key name", not pcall(config.merge, { key = 5 }) and not pcall(config.merge, { key = "" })
    and not pcall(config.merge, { key = {} }) and config.merge({ key = "ctrl+alt+h" }).key == "ctrl+alt+h" and pcall(config.merge, { key = false }))
  check("config: an empty pager is refused", not pcall(config.merge, { pager = "" }) and not pcall(config.merge, { pager = {} })
    and not pcall(config.merge, { pager = { 1 } }) and #config.merge({ pager = "less -R" }).pager == 2)
  check("config: an empty dir or view_dir is refused", not pcall(config.merge, { dir = "" }) and not pcall(config.merge, { view_dir = "" }))
  check("config: unknown options are refused", not pcall(config.merge, { nope = 1 }) and not pcall(config.merge, { "x" }))
  local one, two = config.merge({}), config.merge({})
  one.pager[1] = "more"
  check("config: defaults are not shared between calls", two.pager[1] == "less" and config.defaults().pager[1] == "less" and one.ignore_dirs ~= two.ignore_dirs)

  -- Actions, run in this script's own Lua on a store of its own.
  local actions = require("rex_ledger.actions")
  local cfg = fresh("actions")
  actions.define(cfg)
  local path = store.path(cfg, "commands", today)
  write(path, row("pct", "echo 100% done") .. row("dash", "ls a-b", clock - 1000) .. row("dot", "cat file.txt", clock - 2000)
    .. row("zed", "cat FILEZtxt", clock - 3000) .. row("br", "echo [x]", clock - 4000)
    .. rex.json.encode({ v = 1, kind = "command", id = "odd", ts = clock - 5000, cmd = 5, cwd = 7 }) .. "\n")
  local function list(args)
    local res, err = rex.invoke("ledger_list", args)
    return res and ids(res.entries) or ("error: " .. tostring(err))
  end
  check("actions: list is newest first and skips a row whose cmd is not text", list({}) == "pct,dash,dot,zed,br", list({}))
  check("actions: limit keeps the newest", list({ limit = 2 }) == "pct,dash", list({ limit = 2 }))
  check("actions: query characters are literal, not a Lua pattern", list({ query = "%" }) == "pct" and list({ query = "a-b" }) == "dash"
    and list({ query = "file.txt" }) == "dot" and list({ query = "[" }) == "br" and list({ query = "%d" }) == "" and list({ query = "FILE" }) == "dot,zed")
  check("actions: a fractional limit is refused", list({ limit = 1.5 }):find("limit must be a whole number", 1, true), list({ limit = 1.5 }))
  check("actions: a fractional days is refused", list({ days = 1.5 }):find("days must be a whole number", 1, true), list({ days = 1.5 }))
  local res, err = rex.invoke("ledger_forget", { before_days = 1.5, confirm = true })
  check("actions: forget refuses a fractional before_days", res == nil and tostring(err):find("whole number", 1, true), err)
  res, err = rex.invoke("ledger_forget", { query = "no-such-text", confirm = true })
  check("actions: forget by query gets past a row whose cmd is not text", res and res.message == "nothing matches", err)
  res, err = rex.invoke("ledger_forget", { query = "%", confirm = true })
  check("actions: forget takes % literally and counts what it deleted", res and res.forgotten.commands == 1 and list({}) == "dash,dot,zed,br", err or list({}))
  res, err = rex.invoke("ledger_forget", { query = "file", confirm = true })
  check("actions: forget by query ignores case", res and res.forgotten.commands == 2 and list({}) == "dash,br", err or list({}))
  local ok, items = pcall(actions.items, { { id = "odd", cmd = "ls", cwd = 7, ts = clock } })
  check("actions: a row whose cwd is not text still gets a picker item", ok and items[1].subtitle:sub(1, 1) == "7", items)

  -- rex.ui.pick refuses a list with a missing or repeated id: one such row broke every search.
  items = actions.items({ { id = "a", cmd = "new", ts = clock }, { cmd = "no id", ts = clock }, { id = "a", cmd = "old", ts = clock }, { id = "b", cmd = "b", ts = clock } })
  check("actions: rows without an id or with a repeated one are left out of the picker",
    #items == 2 and items[1].title == "new" and items[2].id == "b", #items)
  check("actions: rex.ui.pick takes that list", pcall(rex.ui.pick, { title = "t", items = items }))

  -- Re-run, with the pane replaced by a table of calls.
  local real_call, wrote = rex.call, {}
  rex.call = function(method, p)
    if method:find("process$") then return { foreground = { name = "bash", cwd = "/" } } end
    if method:find("modes$") then return { modes = { { name = "bracketed_paste", set = true } } } end
    wrote[#wrote + 1] = p.args and p.args.data or p.event.payload.text
    return { bytes_written = #wrote[#wrote] }
  end
  local ctx = { session_id = "s", block_id = "b" }
  local entered = actions.rerun(ctx, { id = "x", cmd = "echo one", cwd = "/" }, { enter = true, confirm = true })
  local typed = actions.rerun(ctx, { id = "x", cmd = "echo one", cwd = "/" }, {})
  local masked = actions.rerun(ctx, { id = "x", cmd = "export TOKEN=[REDACTED]", cwd = "/" }, { enter = true, confirm = true })
  rex.call = real_call
  check("actions: Enter clears the line (Ctrl-E Ctrl-U), types the command and presses Enter in one write",
    entered and entered.entered == true and wrote[1] == "\5\21echo one\r", wrote[1] and wrote[1]:gsub("%c", "?"))
  check("actions: typing without Enter sends the command alone", typed and typed.entered == false and wrote[2] == "echo one", wrote[2])

  check("actions: a redacted command is typed but never entered",
    masked and masked.entered == false and tostring(masked.enter_refused):find("redacted", 1, true) and wrote[3] == "export TOKEN=[REDACTED]", wrote[3])

  -- A store with nothing in it.
  actions.define(fresh("actions-empty"))
  res, err = rex.invoke("ledger_list", { days = 365 })
  check("actions: an empty store lists nothing", res and res.count == 0 and res.skipped == 0, err)
  res, err = rex.invoke("ledger_forget", { all = true, confirm = true })
  check("actions: forget all on an empty store deletes nothing", res and res.message == "nothing matches", err)
  res, err = rex.invoke("ledger_prune", {})
  check("actions: prune on an empty store", res and res.pruned.commands == 0 and res.pruned.snippets == 0, err)

  -- setup{} a second time: the later options win, so its key must be bound too.
  local real_bind, keys = rex.bind, {}
  rex.bind = function(key) keys[#keys + 1] = key end
  actions.define(config.merge({ dir = cfg.dir, view_dir = cfg.view_dir, key = "ctrl+alt+j" }))
  actions.define(config.merge({ dir = cfg.dir, view_dir = cfg.view_dir, key = "ctrl+alt+j" }))
  rex.bind = real_bind
  check("actions: a later setup{} binds its key, once", #keys == 1 and keys[1] == "ctrl+alt+j", table.concat(keys, ","))
  check("actions: a later setup{} replaces the options", list({}) == "dash,br", list({}))
end
-- END actions and config subsystem.

-- BEGIN second audit: regression checks.
do
  -- A user name with an @ in a URL (user@server, as some databases want it).
  local url = "postgres://user@srv:LEAK@srv.example.com/db"
  check("redact: a URL user name with an @", redact.redact(url) == "postgres://user@srv:[REDACTED]@srv.example.com/db", redact.redact(url))
  local plain = "git+ssh://git@github.com:org/repo.git https://h:8080/@scope/pkg"
  check("redact keeps the rest: URLs without a password", redact.redact(plain) == plain, redact.redact(plain))

  local recorder = require("rex_ledger.recorder")
  local icfg = { ignore_cmds = { "pass" } }
  for _, cmd in ipairs({ "FOO=1 pass show x", "A='x y' B=\"p q\" pass show x", "X=$(date +%s) Y+=a\\ b /usr/bin/pass x" }) do
    check("recorder: ignored behind assignments: " .. cmd, recorder.ignored(icfg, { cmd = cmd }))
  end
  for _, cmd in ipairs({ "FOO=pass ls", "FOO='pass x' ls", "pass=1", "echo A=1 pass" }) do
    check("recorder: not ignored: " .. cmd, not recorder.ignored(icfg, { cmd = cmd }))
  end

  -- Snippets of pruned commands can no longer be found, shown or forgotten by id.
  local cfg = fresh("audit-prune")
  local old = store.day_of(os.time() - 40 * 86400)
  write(store.path(cfg, "commands", old), row("o", "echo old"))
  write(store.path(cfg, "snippets", old), '{"v":1,"kind":"snippet","cmd_id":"o"}\n')
  write(store.path(cfg, "snippets", today), '{"v":1,"kind":"snippet","cmd_id":"n"}\n')
  cfg.retention_days, cfg.snippet_retention_days = 30, 0
  local pruned = store.prune(cfg)
  check("prune: snippets do not outlive their commands",
    pruned.snippets == 1 and read(store.path(cfg, "snippets", old)) == nil and read(store.path(cfg, "snippets", today)) ~= nil, pruned.snippets)

  -- A killed rewrite leaves a copy of the rows; forgetting them must remove it.
  cfg = fresh("audit-tmp")
  local path = store.path(cfg, "commands", today)
  write(path, row("a", "echo a") .. row("b", "echo b"))
  write(path .. ".tmp", row("a", "echo a"))
  write(store.path(cfg, "snippets", today) .. ".tmp", "stale\n")
  local match = function(r) return r.id == "a" end
  store.forget(cfg, match, { dry = true })
  check("forget: a dry run leaves a leftover alone", read(path .. ".tmp") ~= nil)
  store.forget(cfg, match)
  check("forget: by id removes the leftovers of killed rewrites",
    read(path .. ".tmp") == nil and read(store.path(cfg, "snippets", today) .. ".tmp") == nil and read(path) == row("b", "echo b"))

  -- all=true must not answer "nothing matches" while something is still stored.
  local actions = require("rex_ledger.actions")
  cfg = fresh("audit-all")
  actions.define(cfg)
  path = store.path(cfg, "commands", today)
  write(path, row("t", "echo torn"):sub(1, -5))
  local res, err = rex.invoke("ledger_forget", { all = true, confirm = true })
  check("forget all: removes a file that holds only a cut-short record", res and res.forgotten and read(path) == nil, err or (res and res.message))
  write(path .. ".tmp", row("s", "echo stale"))
  res, err = rex.invoke("ledger_forget", { all = true, confirm = true })
  check("forget all: removes a leftover when no day file is left", res and res.forgotten and read(path .. ".tmp") == nil, err or (res and res.message))

  -- A hand-edited row with an id and no command text.
  write(path, rex.json.encode({ v = 1, kind = "command", id = "nocmd", ts = clock }) .. "\n")
  local real_call = rex.call
  rex.call = function(method)
    if method:find("process$") then return { foreground = { name = "bash", cwd = "/" } } end
    return { modes = {} }
  end
  res, err = rex.invoke("ledger_rerun", { id = "nocmd", block = "b" })
  rex.call = real_call
  check("actions: rerun of a row without a command says so", res == nil and tostring(err):find("no ledger entry", 1, true) ~= nil, err)

  -- Across midnight two day files hold new rows; the older day comes first, or
  -- the recorder marks the newest command as the late one.
  cfg = fresh("audit-order")
  local p = store.poller(cfg)
  write(store.path(cfg, "commands", store.day_of(os.time() - 86400)), row("yesterday", "echo 1", later))
  write(store.path(cfg, "commands", today), row("today", "echo 2", later + 1))
  local got = ids(p:poll())
  check("poller: rows of two days come oldest first", got == "yesterday,today", got)
end
-- END second audit.

-- Third audit.
do
  -- mkdir must not claim a private directory when chmod 700 failed: the ledger
  -- holds command lines.
  local exec = rex.exec
  rex.exec = function(argv, ...)
    if argv[1] == "chmod" then return { ok = false, stderr = "simulated denied" } end
    return exec(argv, ...)
  end
  local ok, err = store.mkdir(dir .. "/audit3-private", true)
  rex.exec = exec
  check("store: mkdir(private) fails when chmod fails", ok == nil and tostring(err):find("simulated denied", 1, true) ~= nil, err)

  -- A list option with a non-string entry used to be accepted and then raised
  -- (or failed every snippet) later, in the recorder.
  for _, name in ipairs({ "ignore_dirs", "ignore_cmds", "redact_patterns" }) do
    local fine, why = pcall(config.merge, { [name] = { 5 } })
    check("config: " .. name .. " refuses a non-string entry", not fine and tostring(why):find(name, 1, true) ~= nil, why)
  end
  check("config: string lists are still accepted", pcall(config.merge, { ignore_dirs = { "/a" }, ignore_cmds = "x y" }))
end
-- END third audit.

-- Fourth audit.
do
  -- "docker login" directly followed by -p: the hook redacted the command line,
  -- but the snippet kept the password.
  for _, t in ipairs({
    "docker login -p LEAK -u me reg", "docker login -pLEAK reg", 'sudo docker login -p "one LEAK" -u me',
    "echo a|podman login -p LEAK", "docker login -u me -p LEAK && nerdctl login -p LEAK", "$ docker \\\n> login -p LEAK",
    "$ sshpass \\\n> -p LEAK ssh h", "sshpass -P 'x -e' -p LEAK ssh h",
  }) do
    local out = redact.redact(t)
    check("redact: " .. t:gsub("\n", "\\n"), not out:find("LEAK", 1, true), out)
  end
  -- With -e, -f or -d sshpass has no -p of its own: this one is ssh's port.
  for _, t in ipairs({ "sshpass -e ssh -p 2222 h", "sshpass -f file ssh -p 2222 h", "sshpass -v -d3 ssh -p 2222 h" }) do
    check("redact keeps the rest: " .. t, redact.redact(t) == t, redact.redact(t))
  end

  -- The pane text is redacted before the command line is looked for, so the
  -- line has to go through the same redaction: redact_patterns, or a shape only
  -- redact.lua masks, is not in the recorded command.
  local real = rex.call
  local function tail(cmd, extra)
    local screen = "junk\n$ " .. cmd .. "\nout\n$"
    rex.call = function() return { content = screen, total = #screen } end
    local r = capture.tail("s", "b", 4000, cmd, function(text) return redact.redact(text, extra) end)
    rex.call = real
    return r
  end
  local r = tail("deploy ZZ123 now", { "ZZ%d+" })
  check("capture: a command that redact_patterns changes is still the anchor", r.anchored and r.text == "$ deploy [REDACTED] now\nout\n$", r.text)
  r = tail("find /var/lib/mysql -print")
  check("capture: so is one that only redact.lua changes", r.anchored and r.text:sub(1, 6) == "$ find", r.text)

  -- A day file goes by when a command ended, ts by when it started: one that ran
  -- past midnight came before commands started after it.
  local actions = require("rex_ledger.actions")
  local cfg = fresh("audit4-order")
  local hour = 3600 * 1000
  local yesterday, before = store.day_of(os.time() - 86400), store.day_of(os.time() - 2 * 86400)
  write(store.path(cfg, "commands", today), row("now", "ls") .. row("long", "vim", clock - 60 * hour))
  write(store.path(cfg, "commands", yesterday), row("mid", "vim", clock - 26 * hour) .. row("mid2", "make", clock - 27 * hour))
  write(store.path(cfg, "commands", before), row("old", "pwd", clock - 55 * hour))
  local got = ids((store.search(cfg, { unique = false })))
  check("store: search is newest first across day files", got == "now,mid,mid2,old,long", got)
  got = ids((store.search(cfg, { unique = false, limit = 2 })))
  check("store: limit keeps the newest across day files", got == "now,mid", got)
  got = ids((store.search(cfg, { unique = true })))
  check("store: unique keeps the newest of identical commands", got == "now,mid,mid2,old", got)
  got = ids((store.search(cfg, { unique = false, limit = 5, days = 90 })))
  check("store: a long window has the same order", got == "now,mid,mid2,old,long", got)

  -- A snippet row without a text raised "attempt to concatenate" in the output action.
  cfg = fresh("audit4-output")
  local path = store.path(cfg, "snippets", today)
  local rec = { id = "s1", _day = today, cmd = "ls" }
  write(path, '{"v":1,"kind":"snippet","cmd_id":"s1","anchored":true}\n{"v":1,"kind":"snippet","cmd_id":"s1","text":5}\n')
  local ok, res, err = pcall(actions.output, cfg, { session_id = "s" }, rec, { view = true })
  check("actions: a snippet row without a text is no recorded output", ok and res == nil and tostring(err):find("no output recorded", 1, true), ok and err or res)
  write(path, '{"v":1,"kind":"snippet","cmd_id":"s1","anchored":true,"text":"good"}\n{"v":1,"kind":"snippet","cmd_id":"s1"}\n')
  local snip = store.snippet(cfg, rec)
  check("store: such a row does not hide the snippet before it", snip and snip.text == "good", snip and snip.text)

  -- A view file that could not be written was opened in the pager all the same.
  local full = io.open("/dev/full", "r")
  if full then
    full:close()
    write(path, '{"v":1,"kind":"snippet","cmd_id":"s1","anchored":true,"text":"good"}\n')
    assert(store.mkdir(cfg.view_dir, true))
    assert(rex.exec({ "ln", "-sf", "/dev/full", store.view_path(cfg, "s1") }).ok)
    local new_window, opened = rex.session.new_window, false
    rex.session.new_window = function() opened = true; return { window_id = "w" } end
    ok, res, err = pcall(actions.output, cfg, { session_id = "s" }, rec, { view = true })
    rex.session.new_window = new_window
    check("actions: a full disk is reported, not shown as empty output", ok and res == nil and err ~= nil and not opened, tostring(res) .. " " .. tostring(err))
  end
end
-- END fourth audit.

-- BEGIN fifth audit (runtime): regression checks.
do
  local recorder = require("rex_ledger.recorder")

  -- A "%" in $HOME is not a gsub escape: ignored() raised for every snippet.
  local getenv = os.getenv
  local fake_os = setmetatable({ getenv = function(name) if name == "HOME" then return "/home/50%off" end return getenv(name) end }, { __index = os })
  local real_os = os
  _G["os"] = fake_os
  local ok, hit = pcall(recorder.ignored, { ignore_dirs = { "~/secret" } }, { cmd = "ls", cwd = "/home/50%off/secret/x" })
  local ok2, miss = pcall(recorder.ignored, { ignore_dirs = { "~/secret" } }, { cmd = "ls", cwd = "/home/50%off/other" })
  _G["os"] = real_os
  check("recorder: a % in $HOME does not break ignore_dirs", ok and hit == true and ok2 and miss == false, tostring(hit) .. " " .. tostring(miss))

  -- The queue of a block whose pane closed before its own prompt event was
  -- never emptied. Only MAX_BLOCKS queues are kept, the newest ones.
  local cfg = fresh("audit5-pending")
  local on, handler = rex.on, nil
  local call, log = rex.call, rex.log
  rex.on = function(_, fn) handler = fn end
  rex.log = function() end
  local formats = 0
  rex.call = function(method)
    if method:find("format", 1, true) then
      formats = formats + 1
      return { content = "$ echo hi\nhi\n$" }
    end
    return nil, "unexpected " .. method
  end
  local started, serr = pcall(recorder.run, cfg)
  check("recorder: run registers a handler", started and handler ~= nil, serr)
  if handler then
    local total = recorder.MAX_BLOCKS + 25
    local rows = {}
    for i = 1, total do
      rows[#rows + 1] = rex.json.encode({ v = 1, kind = "command", id = "h." .. i, ts = clock + i, dur_ms = 0, exit = 0, cmd = "echo hi", cwd = "/", block = "closed" .. i })
    end
    write(store.path(cfg, "commands", today), table.concat(rows, "\n") .. "\n", "a")
    handler({ block_id = "live", session_id = "s" }) -- polls every row; none is for "live"
    check("recorder: no snippet for a block that has not sent its event", formats == 0, formats)
    handler({ block_id = "closed1", session_id = "s" })
    check("recorder: the oldest queue was dropped, not kept for ever", formats == 0, formats)
    handler({ block_id = "closed" .. total, session_id = "s" })
    check("recorder: the newest queue is kept", formats == 1, formats)
    handler({ block_id = "closed" .. (total - recorder.MAX_BLOCKS + 1), session_id = "s" })
    check("recorder: the last of MAX_BLOCKS queues is kept", formats == 2, formats)
    handler({ block_id = "closed" .. (total - recorder.MAX_BLOCKS), session_id = "s" })
    check("recorder: the one just past the limit is dropped", formats == 2, formats)
  end
  rex.on, rex.call, rex.log = on, call, log
end
  -- rewrite_without left its tmp file open when a step after io.open failed.
  do
    local fcfg = fresh("audit5-leak")
    local path = store.path(fcfg, "commands", today)
    write(path, row("keep", "echo keep") .. row("gone", "echo gone"))
    local opened, open, exec = {}, io.open, rex.exec
    rawset(io, "open", function(p, m)
      local f, e = open(p, m)
      if f and p:sub(-4) == ".tmp" then opened[#opened + 1] = f end
      return f, e
    end)
    rex.exec = function(argv)
      if argv[1] == "chmod" then return { ok = false, stderr = "denied" } end
      return exec(argv)
    end
    local fok, ferr = pcall(store.forget, fcfg, function(r) return r.id == "gone" end)
    rawset(io, "open", open)
    rex.exec = exec
    check("forget: a failed rewrite raises", not fok and tostring(ferr):find("denied", 1, true), ferr)
    check("forget: a failed rewrite closes its tmp file", #opened == 1 and io.type(opened[1]) == "closed file")
    check("forget: a failed rewrite leaves the original and no tmp", read(path) == row("keep", "echo keep") .. row("gone", "echo gone") and read(path .. ".tmp") == nil)
  end
-- Sixth audit: runtime audit of rewrite_without.
  -- read_from returns "" plus a nil/err second value. Passed straight to
  -- out:write it raised "bad argument #2" (file deleted mid-rewrite) after
  -- leaving the tmp file and its handle open, and wrote an error message into
  -- the ledger when the file turned unreadable.
  do
    local fcfg = fresh("audit6-vanish")
    local path = store.path(fcfg, "commands", today)
    write(path, row("keep", "echo keep") .. row("gone", "echo gone"))
    local opened, open = {}, io.open
    rawset(io, "open", function(p, m)
      local f, e = open(p, m)
      if f and p:sub(-4) == ".tmp" then opened[#opened + 1] = f end
      return f, e
    end)
    -- The day file is removed (prune, ledger_forget all) while forget scans it.
    local fok, ferr = pcall(store.forget, fcfg, function(r)
      os.remove(path)
      return r.id == "gone"
    end)
    rawset(io, "open", open)
    check("forget: a day file deleted mid-rewrite does not raise", fok, ferr)
    check("forget: ...and leaves no tmp file", read(path .. ".tmp") == nil)
    check("forget: ...and closes its tmp handle", #opened == 0 or io.type(opened[1]) == "closed file")
    local after = read(path)
    check("forget: ...and writes nothing but ledger rows", after == nil or after == row("keep", "echo keep"), after)
  end
-- END fifth audit.

-- BEGIN issue 46: fast lookup and cwd/block/host/exit/include_snippet filters.
do
  local function full_row(id, cmd, ts, fields)
    local rec = { v = 1, kind = "command", id = id, ts = ts or clock, dur_ms = 0, exit = 0,
      cmd = cmd, cwd = "/", block = "b", host = "h" }
    for k, v in pairs(fields or {}) do rec[k] = v end
    return rex.json.encode(rec) .. "\n"
  end
  local function count_decodes(fn)
    local real = rex.json.decode
    local n = 0
    rex.json.decode = function(line)
      n = n + 1
      return real(line)
    end
    local ok, a, b = pcall(fn)
    rex.json.decode = real
    assert(ok, tostring(a))
    return n, a, b
  end

  -- find: a hook id's start_ms hints the day, but a midnight spillover lives
  -- in the next day file; custom ids and \u escapes still match exactly.
  local cfg = fresh("lookup")
  local yday = store.day_of(os.time() - 86400)
  local t = os.date("*t", os.time())
  local yesterday_noon = os.time({ year = t.year, month = t.month, day = t.day - 1, hour = 12 })
  local spill_id = "host.4242." .. (yesterday_noon * 1000)
  write(store.path(cfg, "commands", yday),
    full_row("custom-id", "echo custom", clock - 1000)
    .. '{"v":1,"kind":"command","id":"host.\\u0031\\u0032\\u0033","ts":' .. (clock - 2000) .. ',"cmd":"echo escaped","cwd":"/"}\n')
  write(store.path(cfg, "commands", today),
    full_row(spill_id, "echo spill", clock) .. full_row("plain", "echo plain", clock - 500))
  local rec = store.find(cfg, spill_id)
  check("store: find follows a midnight spillover to the next day file", rec and rec.id == spill_id and rec.cmd == "echo spill", rec and rec.id)
  rec = store.find(cfg, "host.123")
  check("store: find matches an id spelled with \\u escapes", rec and rec.cmd == "echo escaped", rec and rec.cmd)
  rec = store.find(cfg, "custom-id")
  check("store: find matches a non-timestamp id", rec and rec.cmd == "echo custom", rec and rec.cmd)

  -- A duplicate id in a newer day file still wins over the hinted older day.
  local dcfg = fresh("lookup-duplicate")
  local dup_ms = os.time({ year = 2025, month = 1, day = 15, hour = 12 }) * 1000
  local dup_id = "host.9." .. dup_ms
  write(store.path(dcfg, "commands", "2025-01-15"), full_row(dup_id, "echo old", clock - 1000))
  write(store.path(dcfg, "commands", "2025-01-16"), full_row(dup_id, "echo newer", clock))
  rec = store.find(dcfg, dup_id)
  check("store: find still returns the newest day's duplicate id", rec and rec.cmd == "echo newer", rec and rec.cmd)

  local pcfg = fresh("lookup-prefilter")
  local plines = {}
  for i = 1, 20 do plines[i] = full_row("other" .. i, "echo " .. i, clock - i) end
  plines[#plines + 1] = full_row("needle-id", "echo needle", clock)
  write(store.path(pcfg, "commands", today), table.concat(plines))
  local n
  n, rec = count_decodes(function() return store.find(pcfg, "needle-id") end)
  check("store: find decodes only the line whose raw JSON can match", rec and rec.id == "needle-id" and n == 1, n)

  -- snippet: same exact pre-filter even when realistic text holds escaped
  -- newlines/quotes/backslashes, newest text row wins, day hint works when
  -- _day is absent, and a \u-escaped cmd_id still matches.
  local scfg = fresh("lookup-snippet")
  local slines = {}
  for i = 1, 20 do
    slines[i] = rex.json.encode({ v = 1, kind = "snippet", cmd_id = "other" .. i, ts = clock,
      text = "$ printf 'out " .. i .. "\n\"quoted\" \\ path\n'" }) .. "\n"
  end
  slines[#slines + 1] = rex.json.encode({ v = 1, kind = "snippet", cmd_id = "cmd-needle", ts = clock, text = "old\nline" }) .. "\n"
  slines[#slines + 1] = rex.json.encode({ v = 1, kind = "snippet", cmd_id = "cmd-needle", ts = clock + 1, text = "new\nline" }) .. "\n"
  write(store.path(scfg, "snippets", today), table.concat(slines))
  local snip
  n, snip = count_decodes(function() return store.snippet(scfg, { id = "cmd-needle", _day = today }) end)
  check("store: snippet decodes only matching lines and keeps the newest", snip and snip.text == "new\nline" and n == 2, n)
  snip = store.snippet(scfg, { id = "cmd-needle", ts = os.time() * 1000 })
  check("store: snippet uses the timestamp to find the day when _day is missing", snip and snip.text == "new\nline", snip and snip.text)

  local mcfg = fresh("lookup-snippet-days")
  local hint_ms = os.time({ year = 2025, month = 1, day = 15, hour = 12 }) * 1000
  write(store.path(mcfg, "snippets", "2025-01-15"),
    rex.json.encode({ v = 1, kind = "snippet", cmd_id = "long-cmd", ts = hint_ms, text = "day0" }) .. "\n")
  write(store.path(mcfg, "snippets", "2025-01-16"),
    rex.json.encode({ v = 1, kind = "snippet", cmd_id = "long-cmd", ts = hint_ms + 86400000, text = "day1" }) .. "\n")
  write(store.path(mcfg, "snippets", "2025-01-18"),
    rex.json.encode({ v = 1, kind = "snippet", cmd_id = "long-cmd", ts = hint_ms + 3 * 86400000, text = "day3" }) .. "\n")
  snip = store.snippet(mcfg, { id = "long-cmd", ts = hint_ms })
  check("store: snippet falls back to every day and keeps the newest across days", snip and snip.text == "day3", snip and snip.text)

  local ecfg = fresh("lookup-snippet-escape")
  write(store.path(ecfg, "snippets", today),
    '{"v":1,"kind":"snippet","cmd_id":"cmd\\u002de","ts":' .. clock .. ',"text":"escaped"}\n')
  snip = store.snippet(ecfg, { id = "cmd-e", _day = today })
  check("store: snippet matches a cmd_id spelled with \\u escapes", snip and snip.text == "escaped", snip and snip.text)

  local acfg = fresh("filters")
  local path = store.path(acfg, "commands", today)
  write(path,
    full_row("f1", "echo one", clock, { cwd = "/work", block = "b1", host = "alpha", exit = 0 })
    .. full_row("f2", "echo two", clock - 1000, { cwd = "/work/sub", block = "b2", host = "beta", exit = 1 })
    .. full_row("f3", "echo three", clock - 2000, { cwd = "/home", block = "b1", host = "alpha", exit = 2 })
    .. full_row("f4", "echo four", clock - 3000, { cwd = "/work", block = "b3", host = "beta", exit = 1 })
    .. "\n"
    .. rex.json.encode({ v = 1, kind = "command", id = "f5", ts = clock - 4000, dur_ms = 0,
      cmd = "echo no exit", cwd = "/elsewhere", block = "b4", host = "gamma" }) .. "\n")
  local function got(filter) return ids((store.search(acfg, filter))) end
  check("store: cwd filter is exact", got({ cwd = "/work" }) == "f1,f4", got({ cwd = "/work" }))
  check("store: block filter is exact", got({ block = "b2" }) == "f2", got({ block = "b2" }))
  check("store: host filter is exact", got({ host = "alpha" }) == "f1,f3", got({ host = "alpha" }))
  check("store: exit filter matches one code", got({ exit = 1 }) == "f2,f4", got({ exit = 1 }))
  check("store: exit filter does not match a missing exit field", got({ exit = 0 }) == "f1", got({ exit = 0 }))
  check("store: new filters combine with AND", got({ cwd = "/work", exit = 1 }) == "f4", got({ cwd = "/work", exit = 1 }))
  check("store: empty string filters are ignored", got({ cwd = "", block = "", host = "" }) == "f1,f2,f3,f4,f5", got({ cwd = "" }))

  local spath = store.path(acfg, "snippets", today)
  write(spath,
    rex.json.encode({ v = 1, kind = "snippet", cmd_id = "f1", ts = clock, text = "old one" }) .. "\n"
    .. rex.json.encode({ v = 1, kind = "snippet", cmd_id = "f1", ts = clock + 1, text = "new one" }) .. "\n"
    .. rex.json.encode({ v = 1, kind = "snippet", cmd_id = "f2", ts = clock + 2, text = "two out" }) .. "\n"
    .. rex.json.encode({ v = 1, kind = "snippet", cmd_id = "f4", ts = clock + 3 }) .. "\n")

  local actions = require("rex_ledger.actions")
  actions.define(acfg)
  local function invoke(args)
    local ok, res, err = pcall(rex.invoke, "ledger_list", args)
    if not ok then return nil, tostring(res) end
    return res, err
  end
  local function listed(args)
    local res, err = invoke(args)
    if not res then return "error: " .. tostring(err) end
    return ids(res.entries)
  end
  check("actions: ledger_list cwd filter", listed({ cwd = "/work" }) == "f1,f4", listed({ cwd = "/work" }))
  check("actions: ledger_list block filter", listed({ block = "b2" }) == "f2", listed({ block = "b2" }))
  check("actions: ledger_list host filter", listed({ host = "alpha" }) == "f1,f3", listed({ host = "alpha" }))
  check("actions: ledger_list exit filter", listed({ exit = 1 }) == "f2,f4", listed({ exit = 1 }))
  local res, err = invoke({ exit = 1.5 })
  check("actions: a fractional exit is refused", res == nil and tostring(err):find("exit must be a whole number", 1, true), err)
  res = invoke({})
  check("actions: include_snippet defaults off", res and res.entries[1] and res.entries[1].snippet == nil, res and res.entries[1] and res.entries[1].snippet)

  local opens, real_open = 0, io.open
  rawset(io, "open", function(p, m)
    if p == spath then opens = opens + 1 end
    return real_open(p, m)
  end)
  local ok, batched = pcall(rex.invoke, "ledger_list", { include_snippet = true })
  rawset(io, "open", real_open)
  check("actions: include_snippet reads each snippet day file once", ok and batched and opens == 1, ok and opens or batched)
  local byid = {}
  for _, e in ipairs(batched and batched.entries or {}) do byid[e.id] = e end
  check("actions: include_snippet joins the newest snippet record",
    byid.f1 and byid.f1.snippet and byid.f1.snippet.text == "new one" and byid.f1.snippet.cmd_id == "f1" and byid.f1.snippet._day == nil,
    byid.f1 and byid.f1.snippet and byid.f1.snippet.text)
  check("actions: include_snippet skips missing and text-less snippets",
    byid.f2 and byid.f2.snippet and byid.f2.snippet.text == "two out"
      and byid.f3 and byid.f3.snippet == nil and byid.f4 and byid.f4.snippet == nil,
    (byid.f2 and byid.f2.snippet and byid.f2.snippet.text) or "missing f2 snippet")

  local real_pick, picked = rex.ui.pick, nil
  rex.ui.pick = function(opts)
    picked = opts
    return nil, "cancelled"
  end
  ok, err = pcall(rex.invoke, "ledger_search", { cwd = "/work", exit = 1 })
  rex.ui.pick = real_pick
  check("actions: ledger_search passes the new filters to the picker",
    ok and picked and #picked.items == 1 and picked.items[1].id == "f4", tostring(err))
end
-- END issue 46.

print(state.failures == 0 and "ALL PASSED" or (state.failures .. " FAILED"))
if state.failures > 0 then rex.stop(1) end
