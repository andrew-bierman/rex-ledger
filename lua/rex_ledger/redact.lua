-- Best-effort secret redaction for output snippets (the shell hook has its own
-- bash version for command lines; keep the two lists in step).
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
local SLACK = "xox[abprs]%-"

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

-- redact(text, extra_patterns) -> text with secrets replaced by [REDACTED].
function M.redact(text, extra)
  if type(text) ~= "string" or text == "" then return text end
  -- Private key blocks (multi-line).
  text = text:gsub("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-", MARK)
  for _, p in ipairs(PREFIXES) do
    text = text:gsub(p:gsub("%p", "%%%0") .. "[%w_%.%-]+", function(m)
      if #m - #p >= 12 then return p .. MARK end
      return nil
    end)
  end
  text = text:gsub(SLACK .. "[%w%-]+", function(m)
    if #m >= 16 then return "xox-" .. MARK end
    return nil
  end)
  -- Authorization headers and bearer tokens (any case).
  text = text:gsub("([Bb][Ee][Aa][Rr][Ee][Rr]%s+)[%w%._~%+/=%-]+", function(pre, ...) return pre .. MARK end)
  text = text:gsub("([Aa]uthorization:?%s*%a+%s+)[^%s\"']+", function(pre) return pre .. MARK end)
  -- user:password@host in URLs
  text = text:gsub("(://[^/:@%s]+:)[^/@%s]+@", "%1" .. MARK .. "@")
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
