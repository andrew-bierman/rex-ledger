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
  cwd = "string?", -- exact directory after the command ran
  block = "string?", -- exact Rex block id
  host = "string?", -- exact host name
  exit = "integer?", -- exact exit code
  here = "boolean?", -- only commands recorded in this session
  unique = "boolean?", -- collapse identical command+directory pairs (default true)
}

-- ledger_list also joins the recorded output snippet for each entry.
local LIST_ARGS = {}
for k, v in pairs(FILTER_ARGS) do LIST_ARGS[k] = v end
LIST_ARGS.include_snippet = "boolean?"

-- block_ids returns the set of block ids in a session, or nil and an error.
-- session.list_blocks and focus_block answer 409 "stream is not attached" for
-- any session but the action's own, so attach first. That
-- lasts only as long as the action's own connection.
local function block_ids(session_id)
  local ok, err = rex.call("session.attach", { session_id = session_id })
  if ok == nil then return nil, err end
  local res, lerr = rex.call("session.list_blocks", { session_id = session_id })
  if res == nil then return nil, lerr end
  local ids = {}
  for _, b in ipairs(res.blocks or {}) do
    if b.block_id then ids[b.block_id] = true end
  end
  return ids
end

-- filter_from turns action args into a store filter. Raises on values that
-- would otherwise match nothing, or everything, without saying so.
local function filter_from(ctx, args)
  local unique = args.unique
  if unique == nil then unique = true end
  if args.limit and args.limit < 1 then error("limit must be 1 or more", 0) end
  if args.days and args.days < 1 then error("days must be 1 or more", 0) end
  -- Rex takes 1.5 for an "integer" argument (seen with 1.0.1), and limit=1.5
  -- then returned two entries.
  if args.limit and args.limit ~= math.floor(args.limit) then error("limit must be a whole number", 0) end
  if args.days and args.days ~= math.floor(args.days) then error("days must be a whole number", 0) end
  if args.actor and args.actor ~= "human" and args.actor ~= "agent" then
    error('actor must be "human" or "agent"', 0)
  end
  if args.exit ~= nil and args.exit ~= math.floor(args.exit) then error("exit must be a whole number", 0) end
  local session, blocks
  if args.here then
    session = ctx.session_id
    if not session then error("here=true needs a session: run this from a pane or pass -s SESSION", 0) end
    -- Rex gives panes REX_BLOCK but not REX_SESSION, so most records name only
    -- their block. Match those against the session's current blocks.
    local err
    blocks, err = block_ids(session)
    if not blocks then error("cannot list the session's panes: " .. tostring(err), 0) end
  end
  return {
    query = args.query,
    days = args.days,
    limit = args.limit,
    failed = args.failed,
    actor = args.actor,
    cwd = args.cwd,
    block = args.block,
    host = args.host,
    exit = args.exit,
    session = session,
    blocks = blocks,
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
  -- Do not cut inside a UTF-8 character.
  while n > 1 and s:find("^[\128-\191]", n) do n = n - 1 end
  return s:sub(1, n - 1) .. "…"
end

local function home_relative(path)
  -- A hand-edited record can hold anything; one bad row must not stop a search.
  if type(path) ~= "string" then return tostring(path) end
  local home = os.getenv("HOME")
  if home and (path == home or path:sub(1, #home + 1) == home .. "/") then return "~" .. path:sub(#home + 1) end
  return path
end

local function item(r)
  local first_line = r.cmd:match("^[^\n]*")
  local status = (r.exit or 0) == 0 and "ok" or ("exit " .. r.exit)
  return {
    id = r.id,
    title = shorten(first_line, 160),
    subtitle = home_relative(r.cwd or "") .. "  ·  " .. (r.host or "?") .. "  ·  " .. (r.actor or "?"),
    detail = status .. "  ·  " .. duration(r.dur_ms or 0) .. "  ·  " .. ago(r.ts or 0),
    icon = r.actor == "agent" and "gear" or "terminal",
  }
end

-- items builds the rex.ui.pick list: one item per record, id = record id.
-- Icons: "gear" for agent commands, "terminal" for the rest.
-- rex.ui.pick refuses the whole list when one item has no id or repeats one, so
-- such a row (a hand edit, a day file merged with its copy) is left out. The
-- first of two rows with one id is the newest.
function M.items(records)
  local items, seen = {}, {}
  for _, r in ipairs(records) do
    if r.id and not seen[r.id] then
      seen[r.id] = true
      items[#items + 1] = item(r)
    end
  end
  return items
end

local SHELLS = { bash = true, zsh = true, fish = true, sh = true, dash = true, ksh = true, nu = true }

-- at_prompt reports whether the pane's foreground process is its shell, using
-- com.superlogical.terminal.process (`rex api describe`): foreground is the
-- process in front, child is the one Rex started (usually the shell). Returns
-- true, pane_cwd; or false and a reason. Fails closed: when the pane cannot be
-- inspected, nothing is typed.
function M.at_prompt(ctx, block_id)
  -- docs: reference/lua rex.call; method from `rex api list`
  local res, err = rex.call(TERMINAL .. ".process", { session_id = ctx.session_id, block_id = block_id })
  if res == nil then return false, "cannot inspect the pane: " .. tostring(err) end
  local fg = res.foreground
  if not fg then return false, "the pane has no foreground process" end
  -- Only the process name counts. fg.pid == child.pid proves nothing: a pane
  -- started with shell="none" (a pager, vim, a REPL) has that too.
  local name = ((fg.name or ""):gsub("^%-", ""):match("([^/]+)$") or "") -- login shells show as "-bash" or "/bin/zsh"
  local is_shell = SHELLS[name]
  if not is_shell then
    return false, "the pane is running " .. tostring(fg.name) .. ", not waiting at a shell prompt"
  end
  return true, fg.cwd
end

-- line_editor_ready reports whether the shell is reading a command line right
-- now. at_prompt cannot tell: a script, or the `read` builtin, waiting for an
-- answer also has a shell in front. Bash (5.1+), zsh and fish turn bracketed
-- paste on while they edit a line and off while anything runs.
function M.line_editor_ready(ctx, block_id)
  local res = rex.call(TERMINAL .. ".modes", { session_id = ctx.session_id, block_id = block_id })
  for _, mode in ipairs(res and res.modes or {}) do
    if mode.name == "bracketed_paste" then return mode.set == true end
  end
  return false
end

-- The confirmation dialog shows at most this many bytes of a command. Enter is
-- never pressed for a longer one, so what was shown is always all of it.
local SHOW_MAX = 500

-- enter_refusal(rec) -> reason, or nil when Enter may be pressed for rec.cmd.
-- Any control character (newline, CR, tab, ESC, ...) could act as a keypress
-- or hide text in the dialog, so none is allowed.
function M.enter_refusal(rec)
  if rec.trunc then return "the command was cut when recorded" end
  -- TOKEN=[REDACTED] would run with that text as the token.
  if rec.cmd:find("[REDACTED]", 1, true) then return "a secret in the command was redacted when it was recorded" end
  if rec.cmd:find("[%c]") then return "the command contains a control character (newline, CR, tab, ESC...)" end
  if #rec.cmd > SHOW_MAX then return "the command is longer than " .. SHOW_MAX .. " bytes, more than the confirmation shows" end
  return nil
end

-- confirm_run asks, with the full command and directory on screen, whether to
-- press Enter. Returns true only for an explicit yes. Prompts work only inside
-- an action's run function (docs: customize/custom-ui).
function M.confirm_run(rec, pane_cwd)
  local differs = pane_cwd and rec.cwd and pane_cwd ~= rec.cwd
  local choice, why = rex.ui.pick({
    title = "Run this command now?",
    items = {
      {
        id = "run",
        title = rec.cmd, -- whole command: enter_refusal guarantees it fits
        subtitle = "recorded in " .. home_relative(rec.cwd or "?") .. " (after it ran); will run in "
          .. home_relative(pane_cwd or "the pane's current directory") .. (differs and "  <-- different" or ""),
        detail = "Clears the prompt line, then presses Enter for you",
        icon = "terminal",
      },
      { id = "cancel", title = "Cancel", subtitle = "Do nothing", icon = "link" },
    },
  })
  if choice == nil then
    if why == "cancelled" then return false end
    return false, "could not ask: " .. tostring(why)
  end
  return choice == "run"
end

-- rerun types the recorded command into a pane. By default it only types it:
-- the text waits on the prompt line for you to read and press Enter. With
-- opts.enter it also presses Enter, but only after an explicit yes: either
-- opts.confirm == true (a caller that already asked) or an on-screen confirm.
-- It never presses Enter for commands the confirmation cannot show in full,
-- ones with control characters, ones cut or redacted when recorded, or when the pane is
-- not waiting at a shell prompt (even with opts.force, which only allows
-- typing). It refuses to type at all unless a shell is in front.
function M.rerun(ctx, rec, opts)
  opts = opts or {}
  local block_id = opts.block or ctx.block_id
  if not block_id then return nil, "no target pane: run this from a pane or pass block=<block id>" end
  local at, pane_cwd = M.at_prompt(ctx, block_id)
  if not at and not opts.force then
    return nil, pane_cwd .. " (pass force=true to type anyway)"
  end
  if not at then pane_cwd = nil end
  local ready = at and M.line_editor_ready(ctx, block_id)

  -- A newline typed into a terminal is Enter, so a multi-line command has to
  -- be pasted, and only a bracketed paste stays on the prompt line.
  local paste = rec.cmd:find("[\n\t]") ~= nil
  if rec.cmd:gsub("[\n\t]", ""):find("%c") then
    return nil, "the command contains a control character that would act as a key press"
  end
  if paste and not ready then
    return nil, "the command has several lines or tabs, and the pane is not ready for a paste: typing it would run it"
  end

  local refusal = opts.enter == true and (M.enter_refusal(rec) or (not ready and "the pane is not waiting at a shell prompt")) or nil
  local enter = opts.enter == true and refusal == nil
  if enter and opts.confirm ~= true then
    local yes, cerr = M.confirm_run(rec, pane_cwd)
    if cerr then return nil, cerr end
    if not yes then
      return { id = rec.id, block_id = block_id, entered = false, cancelled = true }
    end
    -- The question can stay open for minutes. Check the pane again.
    local still, now_cwd = M.at_prompt(ctx, block_id)
    if not still or not M.line_editor_ready(ctx, block_id) then
      return nil, "the pane stopped waiting at a shell prompt while you were asked; nothing was typed"
    end
    if now_cwd ~= pane_cwd then
      return nil, "the pane changed directory while you were asked; nothing was typed"
    end
  end
  -- Explicit session_id and block_id on every block call; see capture.lua.
  -- docs: reference/lua rex.call; methods com.superlogical.terminal.write and
  -- block.event (`rex api describe`).
  local res, err
  if paste then
    res, err = rex.call("block.event", {
      session_id = ctx.session_id,
      block_id = block_id,
      event = { type = "paste", payload = { text = rec.cmd } },
    })
  else
    -- Before Enter, Ctrl-E Ctrl-U clears the line, or text already on it would
    -- run too.
    res, err = rex.call(TERMINAL .. ".write", {
      session_id = ctx.session_id,
      block_id = block_id,
      args = { data = enter and ("\5\21" .. rec.cmd .. "\r") or rec.cmd },
    })
  end
  if res == nil then return nil, err end
  return {
    id = rec.id,
    block_id = block_id,
    entered = enter,
    enter_refused = refusal,
    bytes_written = res.bytes_written or #rec.cmd,
    recorded_cwd = rec.cwd,
    pane_cwd = pane_cwd,
  }
end

-- find_session returns the session that holds a block now. A record rarely
-- names one (see filter_from), and blocks can move between sessions.
local function find_session(ctx, block_id)
  if ctx.session_id then
    local ids = block_ids(ctx.session_id)
    if ids and ids[block_id] then return ctx.session_id end
  end
  local res, err = rex.call("session.list", {})
  if res == nil then return nil, err end
  for _, s in ipairs(res.sessions or {}) do
    if s.session_id ~= ctx.session_id then
      local ids = block_ids(s.session_id)
      if ids and ids[block_id] then return s.session_id end
    end
  end
  return nil, "the pane this command ran in is closed"
end

-- jump focuses the pane the command ran in. In another session that sets the
-- pane you see when you switch to it; Rex has no server call that switches an
-- app's session, so the result says other_session = true.
function M.jump(ctx, rec)
  if not rec.block then return nil, "this command was not recorded inside a Rex pane" end
  local session_id, serr = find_session(ctx, rec.block)
  if not session_id then return nil, serr end
  local res, err = rex.call("session.focus_block", { session_id = session_id, block_id = rec.block })
  local other = session_id ~= ctx.session_id
  if res == nil then return nil, err end
  return { id = rec.id, session_id = session_id, block_id = rec.block, other_session = other or nil }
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
    late = snip.late,
    redacted = snip.redacted,
    text = snip.text,
  }
  -- A snippet is the pane tail at the next prompt. Say so when it may not be
  -- this command's own output.
  if snip.late then
    result.warning = "other commands finished before this snippet was taken: it may hold their output"
  elseif not snip.anchored then
    result.warning = "the command line was not found in the captured text: this is just the last output of the pane"
  end
  if opts and opts.view then
    local ok, merr = store.mkdir(cfg.view_dir, true)
    if not ok then return nil, merr end
    store.clean_view(cfg)
    local file = store.view_path(cfg, rec.id)
    local f, ferr = io.open(file, "w")
    if not f then return nil, ferr end
    local wrote, werr = f:write("$ " .. rec.cmd .. "\n" .. (result.warning and ("# " .. result.warning .. "\n") or "") .. snip.text .. "\n")
    local closed, cerr = f:close() -- a full disk can show up only here
    if not (wrote and closed) then
      os.remove(file)
      return nil, "cannot write " .. file .. ": " .. tostring(werr or cerr)
    end
    rex.exec({ "chmod", "600", file })
    local command = {}
    for _, part in ipairs(cfg.pager) do command[#command + 1] = part end
    command[#command + 1] = file
    -- docs: reference/lua rex.session.<method> (new_window), rex.layout.block
    -- (terminal option `command`, `shell = "none"` runs it directly)
    local w, nerr = rex.session.new_window({
      session_id = ctx.session_id,
      layout = rex.layout.block({
        flavor = "com.superlogical.terminal.shell",
        options = { command = command, shell = "none" },
      }),
    })
    if w == nil then return nil, nerr end
    result.window_id = w.window_id
    result.file = file
  end
  return result
end

local CHOICES = {
  { id = "paste", title = "Put on this pane's prompt", subtitle = "Types the command without running it", icon = "terminal" },
  { id = "run", title = "Run in this pane...", subtitle = "Asks again, showing the full command, before pressing Enter", icon = "terminal" },
  { id = "jump", title = "Jump to the original pane", subtitle = "Focuses the pane it ran in", icon = "link" },
  { id = "output", title = "Show recorded output", subtitle = "Opens the snippet in a pager window", icon = "document" },
}

local active_cfg
local defined = false
local bound = {}

-- bind_key binds cfg.key to the search action, once per key.
local function bind_key(cfg)
  if not cfg.key or bound[cfg.key] then return end
  bound[cfg.key] = true
  -- docs: customize/keyboard-shortcuts "Binding a Key"
  rex.bind(cfg.key, "ledger_search")
end

-- define registers the actions. Must be called while the config file loads:
-- rex.action is an error later (docs: reference/lua, "Where Each Function Works").
function M.define(cfg)
  active_cfg = cfg
  if defined then
    -- A second setup{} replaces the options, so its key has to be bound too.
    bind_key(cfg)
    return
  end
  defined = true
  local function must(rec_id)
    local rec = store.find(active_cfg, rec_id)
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
      local records, skipped = store.search(active_cfg, filter_from(ctx, args))
      if skipped > 0 then
        rex.log("warn", "rex-ledger: skipped " .. skipped .. " unreadable ledger lines") -- docs: reference/lua rex.log
      end
      local items = M.items(records)
      if #items == 0 then return { message = "no matching ledger entries", skipped = skipped } end
      -- docs: customize/custom-ui "Asking for a Choice". Prompts work only
      -- inside an action's run function, which is where this is.
      local id, why = rex.ui.pick({
        title = skipped > 0 and ("Ledger (" .. skipped .. " unreadable lines skipped)") or "Ledger",
        placeholder = "Filter commands",
        items = items,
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
        if r.id == id then
          rec = r
          break -- the row the picker showed; see M.items
        end
      end
      local res, err
      if choice == "paste" then
        res, err = M.rerun(ctx, rec, {})
      elseif choice == "run" then
        res, err = M.rerun(ctx, rec, { enter = true }) -- asks for confirmation itself
      elseif choice == "jump" then
        res, err = M.jump(ctx, rec)
      else
        res, err = M.output(active_cfg, ctx, rec, { view = true })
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
    description = "Print matching ledger entries as JSON. No prompt; meant for scripts and tests. include_snippet=true joins each entry's newest snippet.",
    args = LIST_ARGS,
    run = function(ctx, args)
      local out = {}
      local records, skipped = store.search(active_cfg, filter_from(ctx, args))
      local snippets = args.include_snippet and store.snippets(active_cfg, records) or nil
      for _, r in ipairs(records) do
        r._day = nil
        if snippets and snippets[r.id] then
          local snip = snippets[r.id]
          snip._day = nil
          r.snippet = snip
        end
        out[#out + 1] = r
      end
      if skipped > 0 then
        rex.log("warn", "rex-ledger: skipped " .. skipped .. " unreadable ledger lines") -- docs: reference/lua rex.log
      end
      return { count = #out, entries = out, skipped = skipped }
    end,
  })

  -- docs: customize/actions "Defining an Action"
  rex.action({
    name = "ledger_rerun",
    title = "Ledger: Re-run Command by Id",
    category = "Ledger",
    description = "Type a recorded command onto a pane's prompt without running it. enter=true also presses Enter, after an on-screen confirmation (or confirm=true from a caller that already asked).",
    args = { id = "string", enter = "boolean?", confirm = "boolean?", block = "string?", force = "boolean?" },
    run = function(ctx, args)
      local res, err = M.rerun(ctx, must(args.id), {
        enter = args.enter,
        confirm = args.confirm,
        block = args.block,
        force = args.force,
      })
      if res == nil then fail(err) end
      return res
    end,
  })

  -- docs: customize/actions "Defining an Action"
  rex.action({
    name = "ledger_forget",
    title = "Ledger: Forget Commands",
    category = "Ledger",
    description = "Delete recorded commands (and their snippets) by id, query, age or all. Shows what would go and asks first; confirm=true skips the question.",
    args = { id = "string?", query = "string?", before_days = "integer?", all = "boolean?", confirm = "boolean?" },
    run = function(_, args)
      -- Empty and zero values are truthy in Lua; treat them as mistakes, not as
      -- "match everything".
      local query = args.query
      if query == "" then query = nil end
      local id = args.id
      if id == "" then fail("id is empty") end
      if args.before_days ~= nil and args.before_days < 1 then fail("before_days must be 1 or more") end
      if args.before_days ~= nil and args.before_days ~= math.floor(args.before_days) then fail("before_days must be a whole number") end
      if args.all and (id or query or args.before_days) then
        fail("all=true cannot be combined with id=, query= or before_days=")
      end
      if not (id or query or args.before_days or args.all) then
        fail("say what to forget: id=, query=, before_days= or all=true")
      end
      local cutoff = args.before_days and (os.time() - args.before_days * 86400) * 1000
      local q = query and query:lower()
      -- A hand-edited record can hold a number where text belongs.
      local function text(v) return type(v) == "string" and v:lower() or "" end
      local function match(r)
        if id and r.id ~= id then return false end
        if cutoff and (r.ts or 0) >= cutoff then return false end
        if q and not (text(r.cmd):find(q, 1, true) or text(r.cwd):find(q, 1, true)) then return false end
        return true
      end
      local dry, ids = store.forget(active_cfg, match, { all = args.all, dry = true })
      if dry.commands == 0 and dry.snippets == 0 and (dry.leftovers or 0) == 0 then return { message = "nothing matches", forgotten = dry } end
      if args.confirm ~= true then
        local choice, why = rex.ui.pick({
          title = string.format("Delete %d commands and %d snippets?", dry.commands, dry.snippets),
          items = {
            { id = "yes", title = "Delete them", subtitle = "Rewrites the ledger files; cannot be undone", icon = "terminal" },
            { id = "no", title = "Cancel", icon = "link" },
          },
        })
        if choice == nil and why ~= "cancelled" then
          return { message = "not deleted: could not ask (" .. tostring(why) .. "); pass confirm=true", would_forget = dry }
        end
        if choice ~= "yes" then return { message = "cancelled", would_forget = dry } end
      end
      -- Delete exactly what was counted, not what matches by now.
      local function counted(rec) return ids[rec.id] == true end
      return { forgotten = (store.forget(active_cfg, counted, { all = args.all })) }
    end,
  })

  -- docs: customize/actions "Defining an Action"
  rex.action({
    name = "ledger_prune",
    title = "Ledger: Prune Old Data",
    category = "Ledger",
    description = "Delete day files older than retention_days (commands) and snippet_retention_days (snippets), and old output view files.",
    args = {},
    run = function()
      return { pruned = store.prune(active_cfg) }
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
      local res, err = M.output(active_cfg, ctx, must(args.id), { view = args.view })
      if res == nil then fail(err) end
      return res
    end,
  })

  bind_key(active_cfg)
end

return M
