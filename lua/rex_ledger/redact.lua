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

-- Everything below scans forward once per rule. Patterns that start with a
-- repeated class ("[%w_]+=") are quadratic on one long token, and terminal
-- output is full of those (base64, separator lines). Rex embeds Lua 5.1
-- without %f frontier patterns or goto.

-- splice(text, spans) replaces each { first, last } span (in order) by MARK.
local function splice(text, spans)
  if #spans == 0 then return text end
  local out, init = {}, 1
  for _, sp in ipairs(spans) do
    if sp[1] >= init then
      out[#out + 1] = text:sub(init, sp[1] - 1)
      out[#out + 1] = MARK
      init = sp[2] + 1
    end
  end
  out[#out + 1] = text:sub(init)
  return table.concat(out)
end

-- Index of the quote closing the one at i; an unclosed quote ends with its line.
local function quote_end(text, i)
  local q = text:sub(i, i)
  local at = i + 1
  while true do
    local e = text:find(q == '"' and '["\\]' or "'", at)
    if not e then return (text:find("\n", i, true) or (#text + 1)) - 1 end
    if text:sub(e, e) == q then return e end
    at = e + 2 -- backslash escape
  end
end

-- word_end(text, i) -> index of the last byte of the shell word at i, or nil
-- when there is no value there ($VAR is a reference, not a secret). The same
-- rules as __rl_word in hooks/ledger.sh.
local function word_end(text, i)
  local c = text:sub(i, i)
  local e
  if c == '"' or c == "'" then
    e = quote_end(text, i)
  elseif c == "$" and text:sub(i + 1, i + 1) == "'" then
    e = quote_end(text, i + 1)
  elseif c == "\\" and i < #text then
    e = i + 1
  elseif c == "" or c:find("[%s;|&<>$]") then
    return nil
  else
    e = i
  end
  while true do
    local _, n = text:find("^[^%s\"'\\;|&<>]+", e + 1)
    if not n and text:sub(e + 1, e + 1) == "\\" and e + 1 < #text then n = e + 2 end
    if not n then _, n = text:find('^"[^"%s]+"', e + 1) end
    if not n then _, n = text:find("^'[^'%s]+'", e + 1) end
    if not n then return e end
    e = n
  end
end

-- Token prefixes: PREFIX followed by at least 12 token characters.
local PREFIXES = { "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-", "sk_live_", "sk_test_", "rk_live_", "npm_", "hf_", "aiza", "akia", "eyj",
  "xoxa-", "xoxb-", "xoxp-", "xoxr-", "xoxs-" }

local function redact_prefixes(text)
  for _, p in ipairs(PREFIXES) do
    local low, spans, init = text:lower(), {}, 1
    while true do
      local s, e = low:find(p, init, true)
      if not s then break end
      -- "task-..." is a word, not an "sk-" key. Checked before the token is
      -- measured: "ask-ask-ask-..." would rescan its whole tail at every "sk-".
      local inside_word = s > 1 and text:find("^%w", s - 1)
      local _, last
      if not inside_word then _, last = text:find("^[%w_%.%-]+", e + 1) end
      if last and last - e >= 12 then
        spans[#spans + 1] = { e + 1, last }
        init = last + 1
      else
        init = e + 1
      end
    end
    text = splice(text, spans)
  end
  return text
end

-- NAME=value, NAME: value and "NAME": "value" where NAME mentions a secret word.
local SECRET_WORDS = { "secret", "token", "password", "passwd", "passphrase", "api_key", "apikey", "api-key", "private_key",
  "privatekey", "private-key", "access_key", "accesskey", "access-key", "credential", "_key" }

local function redact_assignments(text)
  for _, w in ipairs(SECRET_WORDS) do
    local low, spans, init = text:lower(), {}, 1
    while true do
      local _, e = low:find(w, init, true)
      if not e then break end
      local _, name_end = text:find("^[%w_%.%-]*", e + 1)
      name_end = math.max(name_end or e, e)
      local _, sep_end = text:find("^[=:]%s*", name_end + 1)
      -- name = value, as in ~/.aws/credentials, .ini and .toml files. The blank
      -- after = keeps "token == x" out.
      if not sep_end then _, sep_end = text:find("^[ \t]+=[ \t]+", name_end + 1) end
      local quoted_name = not sep_end
      -- \"name\": \"value\" is the same JSON typed inside a double-quoted
      -- shell string (curl -d "{\"password\": ...}").
      if quoted_name then _, sep_end = text:find("^\\?[\"']%s*[=:]%s*", name_end + 1) end
      -- [ "$TOKEN" == x ] compares; the second = is no value.
      if quoted_name and sep_end and text:sub(sep_end + 1, sep_end + 1) == "=" then sep_end = nil end
      local last = sep_end and word_end(text, sep_end + 1)
      if last then
        local first = sep_end + 1
        -- "name": "value" stays valid JSON. Elsewhere the quotes go too, as in
        -- the hook, or the pane text would not match the recorded command.
        local q = text:sub(first, first)
        if quoted_name and (q == '"' or q == "'") then
          first, last = first + 1, quote_end(text, first)
          if text:sub(last, last) == q then last = last - 1 end
        elseif quoted_name and q == "\\" and text:find("^[\"']", first + 1) then
          -- An escaped quote: the value runs to the next one, spaces included.
          local close = text:find("\\" .. text:sub(first + 1, first + 1), first + 2, true)
          if close then first, last = first + 2, close - 1 end
        end
        if last >= first then spans[#spans + 1] = { first, last } end
        init = math.max(last, name_end) + 1
      else
        init = name_end + 1
      end
    end
    text = splice(text, spans)
  end
  return text
end

-- --password x, -token x, --api-key x: a flag whose name mentions a secret
-- word, then its value.
local FLAG_WORDS = { "password", "passwd", "passphrase", "secret", "token", "apikey", "api-key", "api_key" }

local function redact_flags(text)
  local spans, init = {}, 1
  while true do
    -- Digits and underscores belong to the name: --client_secret, --token2.
    local s, e = text:find("%-[%w_%-]*", init)
    if not s then break end
    init = e + 1
    local flag, hit = text:sub(s, e):lower(), false
    for _, w in ipairs(FLAG_WORDS) do
      if flag:find(w, 1, true) then hit = true end
    end
    local _, gap = text:find("^%s+", e + 1)
    if hit and gap and text:sub(gap + 1, gap + 1) ~= "-" then
      local last = word_end(text, gap + 1)
      if last then
        spans[#spans + 1] = { gap + 1, last }
        init = last + 1
      end
    end
  end
  return splice(text, spans)
end

-- End of the command segment starting at i: up to | ; & or a newline that is
-- not a backslash continuation.
local function segment_end(text, i)
  while true do
    local e = text:find("[|;&\n]", i)
    if not e then return #text end
    if text:sub(e, e) ~= "\n" or text:sub(e - 1, e - 1) ~= "\\" then return e - 1 end
    i = e + 1
  end
end

-- each_flag(text, tool, flag, value_span): for every `tool` command, calls
-- value_span(index after the flag) -> first, last for each match of `flag`.
-- With `once`, only the first value in a command is redacted. When `unless`
-- is given and returns true for the text between the tool and the flag, the
-- command is left alone.
local function redact_tool(text, tool, flag, value_span, once, unless)
  local low, spans, init = text:lower(), {}, 1
  while true do
    local _, e = low:find(tool, init, true)
    if not e then break end
    local stop = segment_end(text, e + 1)
    -- The flag is looked for in the segment alone: a search of all the text
    -- that follows, once per line that names the tool, is quadratic.
    local seg = text:sub(e + 1, stop)
    local at = 1
    while true do
      local s, f = seg:find(flag, at)
      if not s or (unless and unless(seg:sub(1, s))) then break end
      local first, last = value_span(e + f + 1)
      if first and last and last >= first then
        spans[#spans + 1] = { first, last }
        f = last - e
        if once then
          at = f + 1
          break
        end
      end
      at = f + 1
    end
    init = math.max(stop, e + at - 1) + 1
  end
  return splice(text, spans)
end

local function redact_tool_flags(text)
  local function word(i) return i, word_end(text, i) end
  -- -p only: -P is the port. "mysql" also finds mysqldump and mysqladmin.
  text = redact_tool(text, "mysql", "%s%-p", word)
  text = redact_tool(text, "mariadb", "%s%-p", word)
  -- sshpass takes one password; a later -p belongs to the command it runs
  -- (sshpass -p PASSWORD ssh -p 2222 host). With -e, -f or -d the password
  -- comes from elsewhere, so every -p does. A quote before the flag can hold
  -- anything (-P 'x -e'): then the value is redacted, to be safe.
  text = redact_tool(text, "sshpass", "%s%-p%s*", word, true, function(before)
    return before:find("%s%-[efd]") ~= nil and not before:find("[\"']")
  end)
  -- docker login -u NAME -p PASSWORD; "login" must come first, so docker run -p
  -- 80:80 stays as typed. "[^|;&]-" may match nothing: login -p PASSWORD.
  for _, engine in ipairs({ "docker", "podman", "buildah", "nerdctl" }) do
    text = redact_tool(text, engine, "%s+login[^|;&]-%s%-p%s*", word, true)
  end
  local function user_password(i)
    local _, at = text:find("^[%s=]*", i)
    at = math.max(at or i - 1, i - 1) + 1
    local q = text:sub(at, at)
    if q == '"' or q == "'" then
      local close = quote_end(text, at)
      local colon = text:find(":", at, true)
      if not colon or colon > close then return nil end
      if text:sub(close, close) == q then close = close - 1 end
      return colon + 1, close
    end
    local _, colon = text:find("^[^:%s\"']*:", at) -- -u :TOKEN has no user name
    if not colon then return nil end
    return colon + 1, word_end(text, colon + 1)
  end
  text = redact_tool(text, "curl", "%s%-%a*[uU]", user_password) -- also -sSu
  text = redact_tool(text, "curl", "%s%-%-user", user_password)
  text = redact_tool(text, "curl", "%s%-%-proxy%-user", user_password)
  return text
end

-- Private key blocks, also when the snippet holds only one end of the block.
local KEY = "[%u ]*PRIVATE KEY[%u ]*%-%-%-%-%-"
local function redact_private_keys(text)
  local begin_pat, end_pat = "%-%-%-%-%-BEGIN " .. KEY, "%-%-%-%-%-END " .. KEY
  local spans, init = {}, 1
  local bs, be, no_begin
  while true do
    -- Searched again only once passed: many END lines without a BEGIN would
    -- otherwise each scan the rest of the text for one.
    if not no_begin and (not bs or bs < init) then
      bs, be = text:find(begin_pat, init)
      no_begin = not bs
    end
    local es, ee = text:find(end_pat, init)
    if not bs and not es then break end
    if es and (not bs or es < bs) then
      spans[#spans + 1] = { init, ee } -- its BEGIN was cut off
      init = ee + 1
    else
      local _, close = text:find(end_pat, be + 1)
      spans[#spans + 1] = { bs, close or #text }
      init = (close or #text) + 1
    end
  end
  return splice(text, spans)
end

-- check_pattern(pat) -> nil when string.find can use pat, else the reason. Lua
-- only notices a malformed pattern once matching reaches the bad part, so a
-- trial match proves nothing.
function M.check_pattern(pat)
  local i, open = 1, 0
  local stack, closed, captures = {}, {}, 0 -- for %1..%9: only a closed capture can be referred to
  while i <= #pat do
    local c = pat:sub(i, i)
    if c == "%" then
      if i == #pat then return "ends with %" end
      local n = pat:sub(i + 1, i + 1)
      if n == "f" and pat:sub(i + 2, i + 2) ~= "[" then return "%f needs a [set]" end
      if n:find("^%d$") and not closed[tonumber(n)] then return "%" .. n .. " refers to no finished capture" end
      i = i + (n == "b" and 4 or 2)
      if i > #pat + 1 then return "%b needs two characters" end
    elseif c == "[" then
      local j = i + 1
      if pat:sub(j, j) == "^" then j = j + 1 end
      if pat:sub(j, j) == "]" then j = j + 1 end -- a leading ] is literal
      while j <= #pat and pat:sub(j, j) ~= "]" do
        j = j + (pat:sub(j, j) == "%" and 2 or 1)
      end
      if j > #pat then return "missing ]" end
      i = j + 1
    else
      if c == "(" then
        open = open + 1
        captures = captures + 1
        stack[#stack + 1] = captures
      end
      if c == ")" then open = open - 1 end
      if open < 0 then return "unexpected )" end
      if c == ")" then closed[table.remove(stack)] = true end
      i = i + 1
    end
  end
  if open > 0 then return "missing )" end
  return nil
end

-- redact(text, extra_patterns) -> text with secrets replaced by [REDACTED].
function M.redact(text, extra)
  if type(text) ~= "string" or text == "" then return text end
  text = redact_private_keys(text)
  text = redact_prefixes(text)
  -- Authorization headers and bearer tokens (any case), 8 characters or more.
  local function long(pre, v)
    if #v >= 8 then return pre .. MARK end
    return nil
  end
  text = text:gsub("([Bb][Ee][Aa][Rr][Ee][Rr]%s+)([%w%._~%+/=%-]+)", long)
  text = text:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]:?%s*%a+%s+)([^%s\"']+)", long)
  -- A header without a scheme word: "Authorization: <token>". A lone word of
  -- letters is a scheme whose value is already gone, or prose; $VAR is a reference.
  text = text:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]:[ \t]*)([^%s\"']+)", function(pre, v)
    if #v >= 8 and not v:find("^%$") and not v:find("^%a+%p*$") then return pre .. MARK end
    return nil
  end)
  -- user:password@host in URLs, up to the last @ before the path
  text = text:gsub("(://[^/:%s]*:)[^/%s]+@", "%1" .. MARK .. "@")
  text = redact_tool_flags(text)
  text = redact_flags(text)
  text = redact_assignments(text)
  for _, pat in ipairs(extra or {}) do
    local out, init = {}, 1
    while true do
      local ok, s, e, keep = pcall(string.find, text, pat, init)
      if not ok or not s or e < s then break end
      -- A position capture "()" is a number, not text to keep.
      out[#out + 1] = text:sub(init, s - 1) .. (type(keep) == "string" and keep or "") .. MARK
      init = e + 1
      -- With an init, ^ anchors there: stop, or it would match again and again.
      if pat:sub(1, 1) == "^" then break end
    end
    out[#out + 1] = text:sub(init)
    text = table.concat(out)
  end
  return text
end

return M
