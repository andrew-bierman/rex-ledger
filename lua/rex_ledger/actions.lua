-- The actions rex-ledger defines. See README.md for the user-facing list.
--
-- Docs: https://www.superlogical.com/rex/docs/customize/actions (rex.action)
--       https://www.superlogical.com/rex/docs/customize/custom-ui (rex.ui)
--       https://www.superlogical.com/rex/docs/reference/lua
--
-- Rules these actions follow: names are lowercase letters, digits and
-- underscores; each action declares an args schema; only documented ctx
-- fields (session_id, block_id) are read; nothing here runs longer than the
-- 30 s action limit (file reads and API calls only; prompt time does not count).
local store = require("rex_ledger.store")

local M = {}

local TERMINAL = "com.superlogical.terminal"

-- Filter args shared by the search and list actions.
local FILTER_ARGS = {
  query = "string?", -- substring of the command or its directory
  days = "integer?", -- how far back to look
  limit = "integer?", -- most entries to return
  failed = "boolean?", -- only commands that exited non-zero
  actor = "string?", -- "human" or "agent"
  here = "boolean?", -- only commands recorded in this session
  unique = "boolean?", -- collapse identical command+directory pairs (default true)
}

local function filter_from(ctx, args)
  local unique = args.unique
  if unique == nil then unique = true end
  return {
    query = args.query,
    days = args.days,
    limit = args.limit,
    failed = args.failed,
    actor = args.actor,
    session = args.here and ctx.session_id or nil,
    unique = unique,
  }
end

local function ago(ts_ms)
  local s = os.time() - math.floor(ts_ms / 1000)
  if s < 60 then return s .. "s ago" end
  if s < 3600 then return math.floor(s / 60) .. "m ago" end
  if s < 86400 then return math.floor(s / 3600) .. "h ago" end
  return math.floor(s / 86400) .. "d ago"
end

local function duration(ms)
  if ms < 1000 then return ms .. "ms" end
  return string.format("%.1fs", ms / 1000)
end

local function shorten(s, n)
  if #s <= n then return s end
  return s:sub(1, n - 1) .. "…"
end

local function home_relative(path)
  local home = os.getenv("HOME")
  if home and path:sub(1, #home) == home then return "~" .. path:sub(#home + 1) end
  return path
end

-- items builds the rex.ui.pick list: one item per record, id = record id.
-- Icons: "gear" for agent commands, "terminal" for the rest.
function M.items(records)
  local items = {}
  for _, r in ipairs(records) do
    local first_line = r.cmd:match("^[^\n]*")
    local status = (r.exit or 0) == 0 and "ok" or ("exit " .. r.exit)
    items[#items + 1] = {
      id = r.id,
      title = shorten(first_line, 160),
      subtitle = home_relative(r.cwd or "") .. "  ·  " .. (r.host or "?") .. "  ·  " .. (r.actor or "?"),
      detail = status .. "  ·  " .. duration(r.dur_ms or 0) .. "  ·  " .. ago(r.ts or 0),
      icon = r.actor == "agent" and "gear" or "terminal",
    }
  end
  return items
end

-- rerun types the recorded command into a pane, and presses Enter unless the
-- command spans several lines or was cut when recorded (see "trunc").
function M.rerun(ctx, rec, opts)
  opts = opts or {}
  local block_id = opts.block or ctx.block_id
  if not block_id then return nil, "no target pane: run this from a pane or pass block=<block id>" end
  local enter = opts.enter ~= false and not rec.cmd:find("\n") and not rec.trunc
  -- Explicit session_id and block_id on every block call; see capture.lua.
  -- docs: reference/lua rex.call; method com.superlogical.terminal.write
  -- (`rex api describe`). A run needs "\r"; "\n" is not Enter for a terminal.
  local res, err = rex.call(TERMINAL .. ".write", {
    session_id = ctx.session_id,
    block_id = block_id,
    args = { data = rec.cmd .. (enter and "\r" or "") },
  })
  if res == nil then return nil, err end
  return { id = rec.id, block_id = block_id, entered = enter, bytes_written = res.bytes_written }
end

-- jump focuses the pane the command ran in.
function M.jump(ctx, rec)
  if not rec.block then return nil, "this command was not recorded inside a Rex pane" end
  local res, err
  if rec.session == nil or rec.session == ctx.session_id then
    -- docs: reference/lua rex.session.<method> (focus_block)
    res, err = rex.session.focus_block({ block_id = rec.block })
  else
    -- UNTESTED: another session's block. `session.focus_block` with an
    -- explicit session_id answered 409 "stream is not attached" for a script
    -- that was not attached to that session; an action may behave the same.
    -- docs: reference/lua rex.call
    res, err = rex.call("session.focus_block", { session_id = rec.session, block_id = rec.block })
  end
  if res == nil then return nil, err end
  return { id = rec.id, session_id = rec.session, block_id = rec.block }
end

-- output returns the recorded snippet. With opts.view it also opens it in a
-- pager window of the action's session.
function M.output(cfg, ctx, rec, opts)
  local snip = store.snippet(cfg, rec)
  if not snip then
    return nil, "no output recorded for this command (is the recorder running? see README)"
  end
  local result = {
    id = rec.id,
    cmd = rec.cmd,
    exit = rec.exit,
    mode = snip.mode,
    anchored = snip.anchored,
    truncated = snip.truncated,
    text = snip.text,
  }
  if opts and opts.view then
    local ok, merr = store.mkdir(cfg.view_dir)
    if not ok then return nil, merr end
    local file = cfg.view_dir .. "/" .. rec.id:gsub("[^%w%.%-_]", "_") .. ".txt"
    local f, ferr = io.open(file, "w")
    if not f then return nil, ferr end
    f:write("$ " .. rec.cmd .. "\n" .. snip.text .. "\n")
    f:close()
    local command = {}
    for _, part in ipairs(cfg.pager) do command[#command + 1] = part end
    command[#command + 1] = file
    -- docs: reference/lua rex.session.<method> (new_window), rex.layout.block
    -- (terminal option `command`, `shell = "none"` runs it directly)
    local w, werr = rex.session.new_window({
      session_id = ctx.session_id,
      layout = rex.layout.block({
        flavor = "com.superlogical.terminal.shell",
        options = { command = command, shell = "none" },
      }),
    })
    if w == nil then return nil, werr end
    result.window_id = w.window_id
    result.file = file
  end
  return result
end

local CHOICES = {
  { id = "rerun", title = "Re-run in this pane", subtitle = "Types the command and presses Enter", icon = "terminal" },
  { id = "jump", title = "Jump to the original pane", subtitle = "Focuses the block it ran in", icon = "link" },
  { id = "output", title = "Show recorded output", subtitle = "Opens the snippet in a pager window", icon = "document" },
}

-- define registers the actions. Must be called while the config file loads:
-- rex.action is an error later (docs: reference/lua, "Where Each Function Works").
function M.define(cfg)
  local function must(rec_id, days)
    local rec = store.find(cfg, rec_id, days)
    if not rec then error("no ledger entry with id " .. rec_id, 0) end
    return rec
  end
  local function fail(err) error(tostring(err), 0) end

  -- docs: customize/actions "Defining an Action"
  rex.action({
    name = "ledger_search",
    title = "Ledger: Search Commands",
    category = "Ledger",
    description = "Search recorded commands, then re-run one, jump to its pane or show its output.",
    keywords = "history commands shell recorded ledger",
    args = FILTER_ARGS,
    run = function(ctx, args)
      local records = store.search(cfg, filter_from(ctx, args))
      if #records == 0 then return { message = "no matching ledger entries" } end
      -- docs: customize/custom-ui "Asking for a Choice". Prompts work only
      -- inside an action's run function, which is where this is.
      local id, why = rex.ui.pick({
        title = "Ledger",
        placeholder = "Filter commands",
        items = M.items(records),
      })
      if id == nil then
        if why == "cancelled" then return end
        error("could not ask: " .. tostring(why), 0)
      end
      -- docs: customize/custom-ui "Asking for a Choice"
      local choice, cwhy = rex.ui.pick({ title = "Do what with this command?", items = CHOICES })
      if choice == nil then
        if cwhy == "cancelled" then return end
        error("could not ask: " .. tostring(cwhy), 0)
      end
      local rec
      for _, r in ipairs(records) do
        if r.id == id then rec = r end
      end
      local res, err
      if choice == "rerun" then
        res, err = M.rerun(ctx, rec, {})
      elseif choice == "jump" then
        res, err = M.jump(ctx, rec)
      else
        res, err = M.output(cfg, ctx, rec, { view = true })
        if res then res.text = nil end -- the pager shows it
      end
      if res == nil then fail(err) end
      return res
    end,
  })

  -- docs: customize/actions "Defining an Action" (args: types, trailing ? = optional)
  rex.action({
    name = "ledger_list",
    title = "Ledger: List Commands (JSON)",
    category = "Ledger",
    description = "Print matching ledger entries as JSON. No prompt; meant for scripts and tests.",
    args = FILTER_ARGS,
    run = function(ctx, args)
      local out = {}
      for _, r in ipairs(store.search(cfg, filter_from(ctx, args))) do
        r._day = nil
        out[#out + 1] = r
      end
      return { count = #out, entries = out }
    end,
  })

  -- docs: customize/actions "Defining an Action"
  rex.action({
    name = "ledger_rerun",
    title = "Ledger: Re-run Command by Id",
    category = "Ledger",
    description = "Type a recorded command into a pane and press Enter.",
    args = { id = "string", enter = "boolean?", block = "string?" },
    run = function(ctx, args)
      local res, err = M.rerun(ctx, must(args.id), { enter = args.enter, block = args.block })
      if res == nil then fail(err) end
      return res
    end,
  })

  -- docs: customize/actions "Defining an Action"
  rex.action({
    name = "ledger_jump",
    title = "Ledger: Jump to Command's Pane",
    category = "Ledger",
    description = "Focus the pane a recorded command ran in.",
    args = { id = "string" },
    run = function(ctx, args)
      local res, err = M.jump(ctx, must(args.id))
      if res == nil then fail(err) end
      return res
    end,
  })

  -- docs: customize/actions "Defining an Action"
  rex.action({
    name = "ledger_output",
    title = "Ledger: Get Command Output",
    category = "Ledger",
    description = "Return the output snippet recorded for a command; view=true also opens it in a pager window.",
    args = { id = "string", view = "boolean?" },
    run = function(ctx, args)
      local res, err = M.output(cfg, ctx, must(args.id), { view = args.view })
      if res == nil then fail(err) end
      return res
    end,
  })

  if cfg.key then
    -- docs: customize/keyboard-shortcuts "Binding a Key"
    rex.bind(cfg.key, "ledger_search")
  end
end

return M
