-- Output snippets: the tail of a terminal block's scrollback.
--
-- The terminal API has no "output of command N". `format` returns the whole
-- scrollback (first chunk plus a blob id and total size) and `blob_read` reads
-- the rest by byte offset, so the tail is a blob_read near the end. A snippet
-- is therefore "the last N bytes of the pane when the prompt came back",
-- trimmed to start at the command's own prompt line when that line can be
-- found. Command-scoped capture is UNPROVEN; see docs/DESIGN.md.
local M = {}

local TERMINAL = "com.superlogical.terminal"
local BLOB_MAX = 983040 -- largest max_bytes blob_read accepts (960 KiB)

-- Bytes read before the wanted tail, so the redactor sees the start of a
-- secret that the cut would split.
local LOOKBACK = 4096

-- Start of the last line where `needle` was typed, or nil. The command ends
-- its prompt line, or a right-hand prompt follows after a gap; output that
-- only mentions it ("make: done") does not count.
local function last_line_with(text, needle)
  local from, found = 1, nil
  while true do
    local s, e = text:find(needle, from, true)
    if not s then break end
    if text:find("^%s*\n", e + 1) or text:find("^%s*$", e + 1) or text:find("^  ", e + 1) then found = s end
    from = s + 1
  end
  if not found then return nil end
  -- Walk back to the previous newline: "^.*()\n" raises "pattern/input too
  -- complex" in this Rex build once the text before the command passes ~1 MB.
  for i = found - 1, 1, -1 do
    if text:byte(i) == 10 then return i + 1 end
  end
  return 1
end

-- tail returns { text, total, truncated, anchored } or nil and an error.
-- session_id and block_id are always passed explicitly: a block call that
-- relies on defaults targets the script's own block, not the event's.
-- `transform`, when given, is applied to the captured text before the command
-- line is looked for (the recorder passes the redactor, so a redacted command
-- record still matches the redacted pane text). When the recorded line is not
-- found, the transformed one is tried: redact_patterns and the shapes only the
-- redactor for panes masks are still readable in the record.
function M.tail(session_id, block_id, max_bytes, cmd, transform)
  -- docs: reference/lua rex.call; method list from `rex api list`
  -- (com.superlogical.terminal.format, reference/lua rex.block.call table)
  local first, err = rex.call(TERMINAL .. ".format", {
    session_id = session_id,
    block_id = block_id,
    args = { format = "text", trim = true, unwrap = true, max_bytes = max_bytes },
  })
  if first == nil then return nil, err end
  local text = first.content or ""
  local total = first.total or #text
  local truncated = false
  local partial = false -- the text read starts inside a line
  if first.id and total > #text then
    -- Only the head fit in the first chunk. Read the tail by byte offset.
    -- `rex api describe com.superlogical.terminal.blob_read`: offset counts raw
    -- bytes, but max_bytes counts the JSON-encoded reply (a newline costs two),
    -- so ask for the largest reply and keep reading until eof.
    local offset = math.max(0, total - max_bytes - LOOKBACK)
    partial = offset > 0
    local parts = {}
    for _ = 1, 4 do
      local blob, berr = rex.call(TERMINAL .. ".blob_read", {
        session_id = session_id,
        block_id = block_id,
        args = { id = first.id, offset = offset, max_bytes = BLOB_MAX },
      })
      if blob == nil then return nil, berr end
      local data = blob.data or ""
      parts[#parts + 1] = data
      offset = offset + #data
      if blob.eof or #data == 0 then break end
    end
    text = table.concat(parts)
    truncated = true
  end
  if transform then text = transform(text) end
  if truncated then
    -- Nothing is cut when redaction shrank the text to fit, and a cut right
    -- after a newline leaves a whole first line: neither is a partial line.
    local cut = #text - max_bytes
    if cut > 0 then partial = text:sub(cut, cut) ~= "\n" end
    text = text:sub(-max_bytes)
    -- The cut can land inside a UTF-8 character or a line. Drop the partial
    -- line, unless it is most of what there is (one very long line).
    if partial then
      text = text:gsub("^[\128-\191]+", "")
      local whole = text:gsub("^[^\n]*\n", "", 1)
      if #whole * 2 >= #text then text = whole end
    end
  end
  local anchored = false
  local first_line = cmd and cmd:match("^[^\n]*")
  if first_line and #first_line >= 3 then
    local start = last_line_with(text, first_line)
    if not start and transform then
      local masked = transform(first_line)
      if masked ~= first_line then start = last_line_with(text, masked) end
    end
    if start then
      text = text:sub(start)
      anchored = true
    end
  end
  text = text:gsub("%s+$", "")
  return { text = text, total = total, truncated = truncated, anchored = anchored }
end

return M
