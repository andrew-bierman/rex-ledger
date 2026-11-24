-- Best-effort secret redaction for output snippets (the shell hook has its own
-- bash version for command lines; keep the two lists in step: every hook shape
-- is ported here, including the case-insensitive match of the hook's
-- nocasematch). A snippet holds the typed command line, so it must redact at
-- least what the hook redacts.
--
-- This is NOT a guarantee. It catches the shapes below and whatever the user
-- adds in `redact_patterns`; a secret in any other shape is stored as is.
-- A maintained scanner (gitleaks, trufflehog) was considered as the pattern
-- source: both are Go binaries with their own rule files, so using them would
-- add a runtime dependency per snippet; their rule lists are a good place to
-- copy further prefixes from.
local M = {}

local MARK = "[REDACTED]"

-- Token prefixes: PREFIX followed by at least 12 token characters.
local PREFIXES = { "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-", "AKIA", "eyJ" }

-- ci(literal) -> Lua pattern matching the literal in any letter case.
local function ci(lit)
  return (lit:gsub("%a", function(c) return "[" .. c:lower() .. c:upper() .. "]" end):gsub("[%-_%.]", "%%%0"))
end

local SECRET_WORDS = { "secret", "token", "password", "passwd", "api_key", "apikey", "api-key",
  "private_key", "privatekey", "access_key", "accesskey", "credential", "_key" }

local function has_secret_word(name)
  local l = name:lower()
  for _, w in ipairs(SECRET_WORDS) do
    if l:find(w, 1, true) then return true end
  end
  return false
end

-- NAME=value and NAME: value where NAME mentions a secret word. The value runs
-- to whitespace or a closing quote.
local function redact_assignments(text)
  -- Quoted values first: they may hold spaces.
  for _, q in ipairs({ '"', "'" }) do
    text = text:gsub("([%w_%.%-]+)([=:]%s*)" .. q .. "([^" .. q .. "]*)" .. q, function(name, sep, value)
      if has_secret_word(name) and value ~= MARK then return name .. sep .. q .. MARK .. q end
      return nil
    end)
  end
  return (text:gsub("([%w_%.%-]+)([=:]%s*)(\"?)([^%s\"';|&<>]+)(\"?)", function(name, sep, q1, value, q2)
    if has_secret_word(name) and not value:find("^%$") and value ~= MARK and value ~= "[REDACTED]" then
      return name .. sep .. q1 .. MARK .. q2
    end
    return nil
  end))
end

-- JSON-ish  "password": "hunter2"
local function redact_json(text)
  return (text:gsub("(\"[%w_%-]+\"%s*:%s*\")([^\"]*)(\")", function(pre, value, post)
    local name = pre:match("\"([%w_%-]+)\"")
    if name and has_secret_word(name) and value ~= MARK then return pre .. MARK .. post end
    return nil
  end))
end

-- Commands whose last "-pPASS" / "-u user:PASS" on the same command segment
-- (up to | ; &) carries a secret. Mirrors the hook's mysql and curl EREs.
local function redact_tool_flags(text)
  -- No %f frontier patterns and no goto: Rex embeds Lua 5.1.
  local function segment(cmds, space_before, flag_pat, on_hit)
    local init = 1
    while true do
      local s, e = text:find(cmds, init)
      if not s then break end
      local seg_end = text:find("[|;&\n]", e + 1) or (#text + 1)
      if not space_before or s == 1 or text:sub(s - 1, s - 1):find("%s") then
        local seg = text:sub(e + 1, seg_end - 1)
        local last
        local from = 1
        while true do
          local a, b = seg:find(flag_pat, from)
          if not a then break end
          last = { a, b }
          from = a + 1
        end
        if last then
          local out = on_hit(seg, last[1], last[2])
          if out then
            text = text:sub(1, e) .. out .. text:sub(seg_end)
            seg_end = e + 1 + #out
          end
        end
        init = seg_end
      else
        init = e + 1
      end
    end
  end
  for _, tool in ipairs({ "mysqldump", "mysqladmin", "mysql", "mariadb" }) do
    segment(ci(tool), true, "%s%-[pP][^%s]", function(seg, a)
      local val_start = a + 3
      local val_end = (seg:find("%s", val_start) or (#seg + 1)) - 1
      if seg:sub(val_start, val_end) == MARK then return nil end
      return seg:sub(1, val_start - 1) .. MARK .. seg:sub(val_end + 1)
    end)
  end
  segment(ci("curl"), false, "%s%-[uU]%s*[^:%s]+:[^%s]", function(seg, a, b)
    local val_start = b
    local val_end = (seg:find("%s", val_start) or (#seg + 1)) - 1
    if seg:sub(val_start, val_end) == MARK then return nil end
    return seg:sub(1, val_start - 1) .. MARK .. seg:sub(val_end + 1)
  end)
  text = text:gsub("(" .. ci("sshpass") .. "%s+%-[pP]%s*)([^%s]+)", function(pre, v)
    if v == MARK then return nil end
    return pre .. MARK
  end)
  return text
end

-- --password x, -token x, --api-key x: a flag whose name mentions a secret
-- word, then its value (quoted or bare). Mirrors the hook's flag ERE.
local FLAG_WORDS = { "password", "passwd", "secret", "token", "apikey", "api-key" }
local function redact_flags(text)
  local out, init = {}, 1
  while true do
    local s, e = text:find("%-%-?[%a%-]+%s+", init)
    if not s then break end
    local flag = text:sub(s, e):lower()
    local hit = false
    for _, w in ipairs(FLAG_WORDS) do
      if flag:find(w, 1, true) then hit = true end
    end
    local c = text:sub(e + 1, e + 1)
    local v_end
    if hit and (c == '"' or c == "'") then
      v_end = text:find(c, e + 2, true)
    elseif hit and c ~= "" and not c:find("[%s;|&<>$%-]") then
      v_end = (text:find("[%s\"';|&]", e + 1) or (#text + 1)) - 1
    end
    if hit and v_end and text:sub(e + 1, v_end) ~= MARK then
      out[#out + 1] = text:sub(init, e) .. MARK
      init = v_end + 1
    else
      out[#out + 1] = text:sub(init, e)
      init = e + 1
    end
  end
  out[#out + 1] = text:sub(init)
  return table.concat(out)
end

-- redact(text, extra_patterns) -> text with secrets replaced by [REDACTED].
function M.redact(text, extra)
  if type(text) ~= "string" or text == "" then return text end
  -- Private key blocks (multi-line).
  text = text:gsub("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-", MARK)
  for _, p in ipairs(PREFIXES) do
    text = text:gsub(ci(p) .. "[%w_%.%-]+", function(m)
      if #m - #p >= 12 then return m:sub(1, #p) .. MARK end
      return nil
    end)
  end
  text = text:gsub("[xX][oO][xX][abprsABPRS]%-[%w_%.%-]+", function(m)
    if #m - 5 >= 12 then return m:sub(1, 5) .. MARK end
    return nil
  end)
  -- Authorization headers and bearer tokens (any case).
  text = text:gsub("([Bb][Ee][Aa][Rr][Ee][Rr]%s+)[%w%._~%+/=%-]+", function(pre, ...) return pre .. MARK end)
  text = text:gsub("([Aa]uthorization:?%s*%a+%s+)[^%s\"']+", function(pre) return pre .. MARK end)
  -- user:password@host in URLs
  text = text:gsub("(://[^/:@%s]+:)[^/@%s]+@", "%1" .. MARK .. "@")
  text = redact_tool_flags(text)
  text = redact_flags(text)
  text = redact_assignments(text)
  text = redact_json(text)
  for _, pat in ipairs(extra or {}) do
    local out, init = {}, 1
    while true do
      local ok, s, e, keep = pcall(string.find, text, pat, init)
      if not ok or not s or e < s then break end
      out[#out + 1] = text:sub(init, s - 1) .. (keep or "") .. MARK
      init = e + 1
    end
    out[#out + 1] = text:sub(init)
    text = table.concat(out)
  end
  return text
end

return M
