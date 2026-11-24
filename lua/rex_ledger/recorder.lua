-- The live recorder: stores an output snippet for each command the shell hook
-- recorded. Run it with `rex do recorder.lua --all` (see README). It is an
-- enricher: the hook alone already gives you a ledger without output.
--
-- Docs: https://www.superlogical.com/rex/docs/automate/lua-events (rex.on)
--       https://www.superlogical.com/rex/docs/reference/events (terminal events)
local store = require("rex_ledger.store")
local capture = require("rex_ledger.capture")

local M = {}

-- run registers the handler. Top-level script code was seen to run twice in
-- one `rex do` process (docs do not say why), so `done` makes a second
-- registration harmless: a command is snippeted at most once.
function M.run(cfg)
  local ok, err = store.mkdir(cfg.dir .. "/snippets")
  if not ok then error("rex-ledger: cannot create " .. cfg.dir .. "/snippets: " .. tostring(err), 0) end
  local poller = store.poller(cfg)
  local pending = {} -- block id -> newest command record not yet snippeted
  local done = {} -- command id -> true

  -- terminal.pwd_changed fires at every prompt when the shell reports its
  -- directory (the hook does, with OSC 7), so it doubles as "a command just
  -- finished". The hook writes the record before it prints OSC 7, so the
  -- record is in the file by the time this runs.
  -- docs: automate/lua-events rex.on; reference/events "Terminal Events"
  rex.on("terminal.pwd_changed", function(ctx)
    if not ctx.block_id then return end
    for _, rec in ipairs(poller:poll()) do
      if rec.block then pending[rec.block] = rec end
    end
    local rec = pending[ctx.block_id]
    if not rec or done[rec.id] then return end
    pending[ctx.block_id] = nil
    done[rec.id] = true
    local snip, serr = capture.tail(ctx.session_id, ctx.block_id, cfg.snippet_bytes, rec.cmd)
    if not snip then
      rex.log("warn", "rex-ledger: no snippet for " .. rec.id .. ": " .. tostring(serr)) -- docs: reference/lua rex.log
      return
    end
    local wrote, werr = store.append(cfg, "snippets", rec._day, {
      v = 1,
      kind = "snippet",
      cmd_id = rec.id,
      ts = os.time() * 1000,
      session = ctx.session_id,
      block = ctx.block_id,
      mode = "tail",
      anchored = snip.anchored,
      truncated = snip.truncated,
      total = snip.total,
      bytes = #snip.text,
      text = snip.text,
    })
    if not wrote then
      rex.log("warn", "rex-ledger: cannot write snippet: " .. tostring(werr)) -- docs: reference/lua rex.log
    end
  end)
end

return M
