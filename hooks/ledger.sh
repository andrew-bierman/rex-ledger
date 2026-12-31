# rex-ledger shell hook. Source it from an interactive shell's rc file, last:
#
#   bash:  source ~/.config/rex/plugins/rex-ledger/hooks/ledger.sh      (~/.bashrc)
#   zsh:   source ~/.config/rex/plugins/rex-ledger/hooks/ledger.sh      (~/.zshrc)
#
# It appends one JSON line per command to
#   $REX_LEDGER_DIR/commands/YYYY-MM-DD.jsonl
# (default dir: ${XDG_DATA_HOME:-~/.local/share}/rex-ledger). The format is
# described in docs/DESIGN.md. Nothing here needs Rex or the Lua recorder.
#
# Status: bash 5 (tests/hook.sh) and zsh 5.9 on macOS (tests/hook.sh) are
# TESTED. Needs bash >= 5.0 (EPOCHREALTIME) or zsh; any other shell prints one
# line to stderr and records nothing.
#
# Sourced with __RL_LIB_ONLY=1 by bin/rex-ledger-run, which calls __rl_record
# directly instead of installing the prompt traps below.
#
# SECRETS: command lines are redacted before they are written (best effort, see
# README "Secrets and privacy"). Lines you hid from history (leading space with
# HISTCONTROL=ignorespace, ignoredups) are NOT recorded.
#
# Environment knobs (all optional):
#   REX_LEDGER_DIR          data directory
#   REX_LEDGER_ACTOR        force the actor: "human" or "agent"
#   REX_LEDGER_AGENT_VARS   space-separated env var names that mark an agent
#                           shell (default: "AI_AGENT CLAUDECODE")
#   REX_LEDGER_MAX_CMD      longest command text stored, in bytes (default 2000;
#                           a whole record is always kept under 4000 bytes)
#   REX_LEDGER_REDACT       set to 0 to store command lines unredacted
#   REX_LEDGER_REDACT_EXTRA extra ERE patterns, one per line; an optional first
#                           group is kept, the rest of the match is replaced
#   REX_LEDGER_IGNORE_CMDS  space-separated command names never recorded
#   REX_LEDGER_IGNORE_DIRS  colon-separated directories (and below) never recorded
#   REX_LEDGER_HIDDEN       set to 1 to also record lines kept out of history
#   REX_LEDGER_OSC7         set to 0 to stop printing OSC 7 (see below)

[ -n "${__RL_LOADED-}" ] && return 0
# __RL_LIB_ONLY=1: sourced by bin/rex-ledger-run, which runs one command
# itself and calls __rl_record. No interactive shell, no traps: the library
# functions below are all it needs.
if [ -z "${__RL_LIB_ONLY-}" ]; then
  case $- in *i*) ;; *) return 0 ;; esac # interactive shells only
fi
if [ -z "${BASH_VERSION-}${ZSH_VERSION-}" ]; then
  echo "rex-ledger: unsupported shell (needs bash 5+ or zsh); hook not loaded" >&2
  return 0
fi
# REX_LEDGER_FAKE_BASH_MAJOR only exists so tests can simulate an old bash.
if [ -n "${BASH_VERSION-}" ] && [ "${REX_LEDGER_FAKE_BASH_MAJOR:-${BASH_VERSINFO[0]}}" -lt 5 ]; then
  echo "rex-ledger: bash ${BASH_VERSION} is too old (needs 5.0 for EPOCHREALTIME); hook not loaded" >&2
  return 0
fi
__RL_LOADED=1

__RL_DIR=${REX_LEDGER_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/rex-ledger}
# A quoted or exported "~/x" arrives unexpanded; it would become ./~/x below.
case $__RL_DIR in '~' | '~/'*) __RL_DIR=$HOME${__RL_DIR#\~} ;; esac
# A relative path would start another ledger in every directory the shell enters.
case $__RL_DIR in /*) ;; *) __RL_DIR=$PWD/$__RL_DIR ;; esac
__RL_MAXCMD=${REX_LEDGER_MAX_CMD:-2000}
# Also refused: a leading zero (read as octal) and more digits than test and
# $(( )) can hold. Either one made every record fail with an error.
case $__RL_MAXCMD in '' | *[!0-9]* | 0?* | ??????????*) __RL_MAXCMD=2000 ;; esac
__RL_AGENT_VARS=${REX_LEDGER_AGENT_VARS:-"AI_AGENT CLAUDECODE"}
__RL_HOST=${HOSTNAME:-${HOST:-unknown}}
__RL_TTY=$(tty 2>/dev/null) || __RL_TTY=
# The ledger holds command lines: keep it private to this user.
# `command` skips the user's aliases and wrappers (alias chmod='chmod -v' printed
# a line per file in every new shell). `|| :`: a failure here, or a store with
# no day file yet, must not end a shell that runs with set -e.
(umask 077; command mkdir -p "$__RL_DIR/commands") 2>/dev/null || :
command chmod 700 "$__RL_DIR" "$__RL_DIR/commands" 2>/dev/null || :
__rl_chmod_existing() {
  [ -n "${ZSH_VERSION-}" ] && setopt localoptions nullglob 2>/dev/null
  local f
  for f in "$__RL_DIR"/commands/*.jsonl; do
    [ -e "$f" ] && command chmod 600 "$f" 2>/dev/null
  done
}
# 2>/dev/null: with failglob, bash reports an empty directory as "no match".
__rl_chmod_existing 2>/dev/null || :

if [ -n "${ZSH_VERSION-}" ]; then
  __RL_SHELL=zsh
  zmodload zsh/datetime 2>/dev/null
  __rl_now() { REPLY=$((EPOCHREALTIME * 1000)); REPLY=${REPLY%.*}; } # ms
else
  __RL_SHELL=bash
  # Drop every non-digit: the decimal point follows the locale and is not
  # always "." or "," (ps_AF has U+066B, of which bash prints one byte).
  __rl_now() { REPLY=${EPOCHREALTIME//[!0-9]/}; REPLY=$((REPLY / 1000)); } # ms, no fork
fi

# __rl_bytes STRING -> REPLY is its length in bytes (not characters).
__rl_bytes() {
  local LC_ALL=C
  [ "$__RL_SHELL" = zsh ] && setopt localoptions nomultibyte 2>/dev/null
  REPLY=${#1}
}

# __rl_cut STRING MAXBYTES -> REPLY holds at most MAXBYTES bytes of STRING,
# never ending inside a UTF-8 character; __rl_cut_hit is 1 when text was cut.
# ${s:0:n} counts characters in a UTF-8 locale, so bash slices under LC_ALL=C
# and zsh slices with nomultibyte.
__rl_cut() {
  __rl_cut_hit=
  if [ "$__RL_SHELL" = zsh ]; then
    local s=$1 n=$2 c next
    setopt localoptions nomultibyte 2>/dev/null
    if [ "${#s}" -gt "$n" ]; then
      next=${s[$((n + 1))]}
      s=${s[1,$n]}
      __rl_cut_hit=1
      if [[ $next == [$'\x80'-$'\xbf'] ]]; then
        while [ -n "$s" ] && c=${s[-1]} && [[ $c == [$'\x80'-$'\xbf'] ]]; do s=${s%?}; done
        [ -n "$s" ] && c=${s[-1]} && [[ $c == [$'\xc0'-$'\xff'] ]] && s=${s%?}
      fi
    fi
    REPLY=$s
    return 0
  fi
  local LC_ALL=C s=$1 n=$2 c
  if [ "${#s}" -gt "$n" ]; then
    s=${s:0:n}
    __rl_cut_hit=1
    while c=${s: -1}; [[ $c == [$'\x80'-$'\xbf'] ]]; do s=${s%?}; done
    c=${s: -1}
    [[ $c == [$'\xc0'-$'\xff'] ]] && s=${s%?}
  fi
  REPLY=$s
}

# __rl_utf8 STRING -> REPLY is STRING with each byte that is not part of a valid
# UTF-8 sequence (a latin-1 file name, binary pasted in, an overlong form or a
# surrogate) replaced by U+FFFD. JSON parsers refuse such bytes, and one bad
# byte made the whole record unreadable, so the command vanished from search.
# Plain ASCII, the usual case, costs one pattern match.
__rl_utf8() {
  local LC_ALL=C s=$1 out= head
  [ "$__RL_SHELL" = zsh ] && setopt localoptions nomultibyte 2>/dev/null
  case $s in
    *[$'\x80'-$'\xff']*) ;;
    *) REPLY=$s; return 0 ;;
  esac
  while :; do
    head=${s%%[$'\x80'-$'\xff']*}
    out+=$head
    s=${s#"$head"}
    [ -n "$s" ] || break
    case $s in
      [$'\xc2'-$'\xdf'][$'\x80'-$'\xbf']*) out+=${s:0:2}; s=${s:2} ;;
      $'\xe0'[$'\xa0'-$'\xbf'][$'\x80'-$'\xbf']*) out+=${s:0:3}; s=${s:3} ;;
      [$'\xe1'-$'\xec'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']*) out+=${s:0:3}; s=${s:3} ;;
      $'\xed'[$'\x80'-$'\x9f'][$'\x80'-$'\xbf']*) out+=${s:0:3}; s=${s:3} ;;
      [$'\xee'-$'\xef'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']*) out+=${s:0:3}; s=${s:3} ;;
      $'\xf0'[$'\x90'-$'\xbf'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']*) out+=${s:0:4}; s=${s:4} ;;
      [$'\xf1'-$'\xf3'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']*) out+=${s:0:4}; s=${s:4} ;;
      $'\xf4'[$'\x80'-$'\x8f'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']*) out+=${s:0:4}; s=${s:4} ;;
      *) out+=$'\xef\xbf\xbd'; s=${s:1} ;;
    esac
  done
  REPLY=$out
}

# __rl_esc STRING -> REPLY holds STRING escaped for use inside a JSON string.
__rl_esc() {
  __rl_utf8 "$1"
  local s=$REPLY
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  s=${s//[[:cntrl:]]/ }
  REPLY=$s
}

# __rl_str STRING -> REPLY holds a JSON string literal, or null when empty.
__rl_str() {
  if [ -z "$1" ]; then
    REPLY=null
  else
    __rl_esc "$1"
    REPLY=\"$REPLY\"
  fi
}

# Who ran the command? An explicit marker wins, then agent env vars. Anything
# else is recorded as "human" with actor_src "default": an assumption, because
# a write into the pane by `rex send` or the API looks exactly like typing.
__rl_actor() {
  __rl_actor_v=human
  __rl_actor_src=default
  local v val IFS=$' \t\n'
  if [ -n "${REX_LEDGER_ACTOR-}" ]; then
    case $REX_LEDGER_ACTOR in
      human | agent)
        __rl_actor_v=$REX_LEDGER_ACTOR
        __rl_actor_src=env:REX_LEDGER_ACTOR
        ;;
    esac
    return 0
  fi
  [ "$__RL_SHELL" = zsh ] && setopt localoptions shwordsplit 2>/dev/null
  for v in $__RL_AGENT_VARS; do
    case $v in *[!A-Za-z0-9_]* | [0-9]*) continue ;; esac
    if [ "$__RL_SHELL" = zsh ]; then val=${(P)v-}; else val=${!v-}; fi
    if [ -n "$val" ]; then
      __rl_actor_v=agent
      __rl_actor_src=env:$v
      return 0
    fi
  done
}

# Mark this shell's commands as human or agent from now on:  rex_ledger_actor agent
rex_ledger_actor() {
  case ${1-} in
    human | agent) export REX_LEDGER_ACTOR=$1 ;;
    *) echo "usage: rex_ledger_actor human|agent" >&2; return 2 ;;
  esac
}

# Redaction. Best effort, not a guarantee: it catches the common shapes below
# and anything in REX_LEDGER_REDACT_EXTRA. Each ERE has its first group kept
# (the "NAME=" or "Bearer " part); everything else it matches is replaced.
# In the patterns below % stands for a single quote (replaced after the list).
#
# A value is one shell word: a quoted string or bare text, then anything glued
# to it. An unterminated quote runs to the end, because long lines are cut
# before redaction. Bare text starting with $ is a variable, not a secret. A
# quoted part glued on may not hold spaces: in "token=x" url "y" the quote
# after x closes the word. redact.lua (word_end) follows the same rules.
__rl_quoted='"(\\.|[^"\\])*("|$)|[$]?%[^%]*(%|$)|\\.'
__rl_more='(\\.|"[^"[:space:]]+"|%[^%[:space:]]+%|[^[:space:]"%\\;|&<>])*'
__rl_word="($__rl_quoted"'|[^[:space:]"%\\;|&<>$])'"$__rl_more"
__rl_word1="($__rl_quoted"'|[^[:space:]"%\\;|&<>$'$'\001''])'"$__rl_more"
__rl_name='(secret|token|passw(or)?d|passphrase|api[-_]?key|private[-_]?key|access[-_]?key|credential|_key)[A-Za-z0-9_.-]*'
# "Authorization: VALUE" without a scheme word. Not a value starting with $,
# and not letters with only punctuation after them: that is a scheme whose
# value is already gone ("Bearer"), or prose. __rl_redact also wants 8 bytes,
# as redact.lua does. __rl_p is the punctuation, without quotes.
__rl_p='!#$&()*+,./:;<=>?@^_`{|}~\\'
__rl_auth='(Authorization:[[:blank:]]*)([^A-Za-z[:space:]"%$]|[A-Za-z]+([^]A-Za-z'"$__rl_p"'[:space:]"%-]|[]'"$__rl_p"'-]+[^]'"$__rl_p"'[:space:]"%-]))[^[:space:]"%]*'
# Quotes are put in here, not with the list: __rl_redact finds this pattern by
# comparing strings, and zsh writes the list's quotes as \' (same for mysql).
__rl_sq="'"
__rl_auth=${__rl_auth//\%/$__rl_sq}
# user:password@ in a URL; the user may hold an @ (user@server). __rl_redact
# puts the last @ back, as redact.lua does: with different text the recorder
# cannot find the command line in the pane.
__rl_url='(://[^/:[:space:]]*:)[^/[:space:]]+@'
__RL_REDACT_RES=(
  '((^|[^A-Za-z0-9])(ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|glpat-|sk-|sk_live_|sk_test_|rk_live_|npm_|hf_|AIza|xox[abprs]-|AKIA|eyJ))[A-Za-z0-9_.-]{12,}'
  '(Bearer[[:space:]]+)[A-Za-z0-9._~+/=-]{8,}'
  '(Authorization:?[[:space:]]*[A-Za-z]+[[:space:]]+)[^[:space:]"%]{8,}'
  "$__rl_auth"
  "$__rl_url"
  '('"$__rl_name"'[=:][[:space:]]*)'"$__rl_word"
  '('"$__rl_name"'[[:blank:]]+=[[:blank:]]+)'"$__rl_word"
  '('"$__rl_name"'\\?["%][[:space:]]*[=:][[:space:]]*\\["%])([^\\]|\\[^"%])+'
  '('"$__rl_name"'\\?["%][[:space:]]*[=:][[:space:]]*")(\\.|[^"\\])+'
  '('"$__rl_name"'\\?["%][[:space:]]*[=:][[:space:]]*%)[^%]+'
  '(--?[A-Za-z0-9_-]*(password|passwd|passphrase|secret|token|api[-_]?key)[A-Za-z0-9_-]*[[:space:]]+)('"$__rl_quoted"'|[^[:space:]"%\\;|&<>$-])'"$__rl_more"
)
__RL_REDACT_RES=("${__RL_REDACT_RES[@]//\%/$__rl_sq}")
__RL_REDACT_AUTH=$__rl_auth
__RL_REDACT_URL=$__rl_url
# Flags of a named tool. A command can hold the flag more than once, and the
# greedy "[^|;&]*" finds the last one first, so __rl_redact matches each of
# these again until nothing is left: a redacted value is the byte \001 while
# they run, and no value may start with it (__rl_word1).
# From __RL_REDACT_MYSQL on they are matched with case: in any case, the port
# in "mysql -pPASS -P3306" would be taken for the password, and the prompt in
# "sshpass -P assphrase -p PASS". A path before mysql counts where a command
# starts, not everywhere: "find /var/lib/mysql -print" has no password. Before
# sshpass -p only its own -v and -P may come: a later -p belongs to ssh.
__RL_REDACT_MYSQL='(((^|[[:space:]])|(^|[|;&(])[[:space:]]*(sudo[[:space:]]+)?[^[:space:]|;&()]*/)(mysql|mysqldump|mysqladmin|mariadb)[^|;&]*[[:space:]]-p)'"$__rl_word1"
__RL_REDACT_MYSQL=${__RL_REDACT_MYSQL//\%/$__rl_sq}
__RL_REDACT_TOOLS=(
  '(curl[^|;&]*[[:space:]](-[A-Za-z]*u|--(proxy-)?user)[[:space:]=]*"[^:"]*:)[^"'$'\001'']+[^"]*'
  '(curl[^|;&]*[[:space:]](-[A-Za-z]*u|--(proxy-)?user)[[:space:]=]*%[^:%]*:)[^%'$'\001'']+[^%]*'
  '(curl[^|;&]*[[:space:]](-[A-Za-z]*u|--(proxy-)?user)[[:space:]=]*[^:[:space:]"%]*:)'"$__rl_word1"
  "$__RL_REDACT_MYSQL"
  '(sshpass([[:space:]]+-(v|P[[:space:]]*("[^"]*"|%[^%]*%|[^[:space:]"%]+)))*[[:space:]]+-p[[:space:]]*)'"$__rl_word1"
  # docker login -u NAME -p PASSWORD (not docker run -p 80:80: "login" must come first)
  '((docker|podman|buildah|nerdctl)[[:space:]]+login[^|;&]*[[:space:]]-p[[:space:]]*)'"$__rl_word1"
)
__RL_REDACT_TOOLS=("${__RL_REDACT_TOOLS[@]//\%/$__rl_sq}")
unset __rl_quoted __rl_more __rl_word __rl_word1 __rl_name __rl_auth __rl_p __rl_url __rl_sq

# Private key blocks, also when the command line holds only one end of the
# block (a cut can drop it). The same rule as redact.lua: an END without a
# BEGIN replaces from the start through that END, and a BEGIN without an END
# replaces through the end of the text.
__RL_KEY_BEGIN='-----BEGIN [A-Z ]*PRIVATE KEY[ A-Z]*-----'
__RL_KEY_END='-----END [A-Z ]*PRIVATE KEY[ A-Z]*-----'
__rl_redact_keys() {
  local s=$1 out= b= e= bpre= epre= rest= has_b= has_e=
  while :; do
    b= e= bpre= epre= has_b= has_e=
    if [[ $s =~ $__RL_KEY_BEGIN ]]; then
      if [ "$__RL_SHELL" = zsh ]; then b=$MATCH; else b=${BASH_REMATCH[0]}; fi
      bpre=${s%%"$b"*}
      has_b=1
    fi
    if [[ $s =~ $__RL_KEY_END ]]; then
      if [ "$__RL_SHELL" = zsh ]; then e=$MATCH; else e=${BASH_REMATCH[0]}; fi
      epre=${s%%"$e"*}
      has_e=1
    fi
    if [ -z "$has_b$has_e" ]; then break; fi
    if [ -n "$has_e" ] && { [ -z "$has_b" ] || [ "${#epre}" -lt "${#bpre}" ]; }; then
      out+='[REDACTED]'
      s=${s#*"$e"}
      continue
    fi
    out+=$bpre'[REDACTED]'
    rest=${s#*"$b"}
    if [[ $rest =~ $__RL_KEY_END ]]; then
      if [ "$__RL_SHELL" = zsh ]; then e=$MATCH; else e=${BASH_REMATCH[0]}; fi
      s=${rest#*"$e"}
    else
      s=
    fi
  done
  REPLY=$out$s
}

# __rl_redact STRING -> REPLY with secrets replaced by [REDACTED].
__rl_redact() {
  local s=$1 out m keep re nc=
  local -a rematch=()
  if [ "${REX_LEDGER_REDACT-1}" = 0 ]; then REPLY=$s; return 0; fi
  if [ "$__RL_SHELL" = zsh ]; then
    setopt localoptions nocasematch norematchpcre 2>/dev/null
  else
    # Put back at the end. Never make BASH_REMATCH local instead: before Bash
    # 5.3, =~ sets the global one, and every match would look empty here.
    rematch=("${BASH_REMATCH[@]}")
    shopt -q nocasematch && nc=1
    shopt -s nocasematch
  fi
  __rl_redact_keys "$s"; s=$REPLY
  local -a res=("${__RL_REDACT_RES[@]}")
  if [ -n "${REX_LEDGER_REDACT_EXTRA-}" ]; then
    local line
    while IFS= read -r line; do [ -n "$line" ] && res+=("$line"); done <<<"$REX_LEDGER_REDACT_EXTRA"
  fi
  for re in "${res[@]}"; do
    out=
    while [[ $s =~ $re ]]; do
      if [ "$__RL_SHELL" = zsh ]; then
        m=$MATCH
        keep=${match[1]-}
      else
        m=${BASH_REMATCH[0]}
        keep=${BASH_REMATCH[1]-}
      fi
      [ -n "$m" ] || break
      if [ "$re" = "$__RL_REDACT_AUTH" ] && [ $((${#m} - ${#keep})) -lt 8 ]; then
        out+=${s%%"$m"*}$m
      elif [ "$re" = "$__RL_REDACT_URL" ]; then
        out+=${s%%"$m"*}$keep"[REDACTED]@"
      else
        out+=${s%%"$m"*}$keep"[REDACTED]"
      fi
      s=${s#*"$m"}
      # A pattern with ^ matches at the start only, not again at every rest.
      case $re in '^'*) break ;; esac
    done
    s=$out$s
  done
  for re in "${__RL_REDACT_TOOLS[@]}"; do
    if [ "$re" = "$__RL_REDACT_MYSQL" ]; then
      if [ "$__RL_SHELL" = zsh ]; then unsetopt nocasematch; else shopt -u nocasematch; fi
    fi
    while [[ $s =~ $re ]]; do
      if [ "$__RL_SHELL" = zsh ]; then
        m=$MATCH
        keep=${match[1]-}
      else
        m=${BASH_REMATCH[0]}
        keep=${BASH_REMATCH[1]-}
      fi
      [ -n "$m" ] || break
      s=${s%%"$m"*}$keep$'\001'${s#*"$m"}
    done
  done
  s=${s//$'\001'/[REDACTED]}
  if [ "$__RL_SHELL" != zsh ]; then
    if [ -n "$nc" ]; then shopt -s nocasematch; fi
    # Read-only before Bash 5.1.
    [ "${BASH_VERSINFO[0]}${BASH_VERSINFO[1]}" = 50 ] || BASH_REMATCH=("${rematch[@]}")
  fi
  REPLY=$s
}

# One leading NAME=value word and the blanks after it: "FOO=1 pass show" runs pass.
__rl_q="'"
__rl_assign='^[A-Za-z_][A-Za-z0-9_]*[+]?=([$]?'"${__rl_q}[^${__rl_q}]*${__rl_q}"'|"(\\.|[^"\\])*"|\\.|[$][(][^)]*[)]|[^[:space:]"\\'"$__rl_q"'])*[[:space:]]+'
unset __rl_q

# __rl_command_word LINE -> REPLY is the name of the command the line starts
# with, without its assignments and directory.
__rl_command_word() {
  local w=$1
  local -a rematch=()
  if [ "$__RL_SHELL" = zsh ]; then
    setopt localoptions norematchpcre 2>/dev/null
    local MATCH MBEGIN MEND
    local -a match mbegin mend
  else
    rematch=("${BASH_REMATCH[@]}") # see __rl_redact
  fi
  w=${w#"${w%%[![:space:]]*}"}
  # Matching is far too slow on a huge value (seconds at 100 KB), and this runs
  # before the prompt returns: a name is only looked for in the first 4096.
  w=${w:0:4096}
  while [[ $w =~ $__rl_assign ]]; do
    if [ "$__RL_SHELL" = zsh ]; then w=${w#"$MATCH"}; else w=${w#"${BASH_REMATCH[0]}"}; fi
  done
  if [ "$__RL_SHELL" != zsh ]; then
    [ "${BASH_VERSINFO[0]}${BASH_VERSINFO[1]}" = 50 ] || BASH_REMATCH=("${rematch[@]}")
  fi
  w=${w%%[[:space:]]*}
  REPLY=${w##*/}
}

# __rl_ignored CMD: succeeds when this command, the directory it started in or
# the one it ended in is on an opt-out list (REX_LEDGER_IGNORE_CMDS /
# REX_LEDGER_IGNORE_DIRS). The start counts: "deploy --key x; cd .." ran there.
__rl_ignored() {
  local w d dir REPLY IFS=$' \t\n'
  [ "$__RL_SHELL" = zsh ] && setopt localoptions shwordsplit 2>/dev/null
  # Bash also globs the unquoted lists below: /data/[ab] became /data/a when
  # that existed, and was no longer ignored. (`local -` restores the option.)
  [ "$__RL_SHELL" = zsh ] || { local -; set -f; }
  if [ -n "${REX_LEDGER_IGNORE_CMDS-}" ]; then
    __rl_command_word "$1"
    w=$REPLY
    for d in $REX_LEDGER_IGNORE_CMDS; do [ "$w" = "$d" ] && return 0; done
  fi
  if [ -n "${REX_LEDGER_IGNORE_DIRS-}" ]; then
    IFS=:
    # The start first: its answer is still cached from the command before.
    for dir in "${__rl_start_pwd:-$PWD}" "$PWD"; do
      for d in $REX_LEDGER_IGNORE_DIRS; do
        d=${d/#\~/$HOME}
        d=${d%/}
        [ -n "$d" ] || continue
        case $dir in "$d" | "$d"/*) return 0 ;; esac
      done
      __rl_ignored_phys "$dir" && return 0
    done
  fi
  return 1
}

# __rl_ignored_phys DIR: succeeds when DIR, with symlinks
# resolved, is in or below a REX_LEDGER_IGNORE_DIRS entry, also resolved. $PWD
# keeps the path as typed, so a listed directory reached through a symlink (or
# listed as one) did not match above. Resolving forks in bash (zsh has :A), so
# the answer is kept until the directory or the list changes.
__rl_ign_key=
__rl_ign_hit=
__rl_ignored_phys() {
  local dir=$1 d p q IFS=:
  [ "$__RL_SHELL" = zsh ] && setopt localoptions shwordsplit 2>/dev/null
  if [ "${dir}:${REX_LEDGER_IGNORE_DIRS}" != "$__rl_ign_key" ]; then
    __rl_ign_key=${dir}:${REX_LEDGER_IGNORE_DIRS}
    __rl_ign_hit=
    if [ "$__RL_SHELL" = zsh ]; then
      p=${dir:A}
    elif [ "$dir" = "$PWD" ]; then
      p=$(builtin pwd -P 2>/dev/null) || p=$dir
    else
      p=$(builtin cd -- "$dir" 2>/dev/null && builtin pwd -P) || p=$dir
    fi
    for d in $REX_LEDGER_IGNORE_DIRS; do
      d=${d/#\~/$HOME}
      case $d in /*) ;; *) continue ;; esac
      if [ "$__RL_SHELL" = zsh ]; then
        q=${d:A}
      else
        q=$(builtin cd -- "$d" 2>/dev/null && builtin pwd -P) || continue
      fi
      q=${q%/}
      [ -n "$q" ] || continue
      case $p in "$q" | "$q"/*) __rl_ign_hit=1; break ;; esac
    done
  fi
  [ -n "$__rl_ign_hit" ]
}

# The day file this shell knows to end in a newline (see __rl_record).
__rl_tail_ok=

# __rl_record EXIT: append the finished command to today's file.
__rl_record() {
  local rc=$1 end dur day cmd trunc=false id cwd user line file cap t
  local j_cmd j_cwd j_host j_user j_tty j_sess j_block j_src j_id j_shell host tty sess block
  __rl_now
  end=$REPLY
  dur=$((end - __rl_start))
  cmd=$__rl_cmd
  [ -n "$cmd" ] || return 0
  __rl_ignored "$cmd" && return 0
  # Redact first, so a cut can never leave half a secret behind. The first cut
  # only bounds the cost of redacting a huge line.
  __rl_cut "$cmd" 16384; cmd=$REPLY
  [ -n "$__rl_cut_hit" ] && trunc=true
  __rl_redact "$cmd"; cmd=$REPLY
  __rl_cut "$PWD" 512; cwd=$REPLY
  __rl_cut "$__RL_HOST" 128; host=$REPLY
  user=${USER:-${LOGNAME-}}; __rl_cut "$user" 128; user=$REPLY
  __rl_cut "$__RL_TTY" 128; tty=$REPLY
  __rl_cut "${REX_SESSION-}" 128; sess=$REPLY
  __rl_cut "${REX_BLOCK-}" 128; block=$REPLY
  id=$host.$$.$__rl_start
  __rl_actor
  __rl_str "$cwd"; j_cwd=$REPLY
  __rl_str "$host"; j_host=$REPLY
  __rl_str "$user"; j_user=$REPLY
  __rl_str "$tty"; j_tty=$REPLY
  __rl_str "$sess"; j_sess=$REPLY
  __rl_str "$block"; j_block=$REPLY
  __rl_str "$__rl_actor_src"; j_src=$REPLY
  __rl_str "$id"; j_id=$REPLY
  # The wrapper may name the shell the command ran under (--shell); the
  # hook itself always records its own shell.
  local shell_label=${__RL_SHELL_LABEL:-$__RL_SHELL}
  __rl_cut "$shell_label" 128; shell_label=$REPLY
  __rl_str "$shell_label"; j_shell=$REPLY
  if [ "$__RL_SHELL" = zsh ]; then
    strftime -s day %Y-%m-%d $((end / 1000))
  else
    printf -v day '%(%Y-%m-%d)T' $((end / 1000))
  fi
  # Build the whole line first and shrink the command until the line is under
  # 4000 bytes (JSON escaping can double it).
  cap=$__RL_MAXCMD
  while :; do
    __rl_cut "$cmd" "$cap"
    t=$trunc
    [ -n "$__rl_cut_hit" ] && t=true
    __rl_str "$REPLY"; j_cmd=$REPLY
    printf -v line '{"v":1,"kind":"command","id":%s,"ts":%d,"dur_ms":%d,"exit":%d,"cmd":%s,"trunc":%s,"cwd":%s,"host":%s,"user":%s,"shell":%s,"pid":%d,"tty":%s,"session":%s,"block":%s,"actor":"%s","actor_src":%s}' \
      "$j_id" "$__rl_start" "$dur" "$rc" "$j_cmd" "$t" "$j_cwd" "$j_host" "$j_user" \
      "$j_shell" "$$" "$j_tty" "$j_sess" "$j_block" "$__rl_actor_v" "$j_src"
    __rl_bytes "$line"
    [ "$REPLY" -le 4000 ] && break
    cap=$((cap * 3 / 4))
    [ "$cap" -gt 0 ] || return 0
  done
  file=$__RL_DIR/commands/$day.jsonl
  # Recreate a directory deleted under a running shell. In zsh, noclobber also
  # refuses >> to a missing file.
  [ -d "$__RL_DIR/commands" ] || (umask 077; command mkdir -p "$__RL_DIR/commands") 2>/dev/null
  [ "$__RL_SHELL" = zsh ] && setopt localoptions clobber 2>/dev/null
  # Each redirection sits in a group: a failure to open the file is reported
  # before a 2>/dev/null on the same command would apply.
  [ -e "$file" ] || (umask 077; { : >>"$file"; } 2>/dev/null)
  # A write cut short (full disk, power loss) or a hand edit leaves a last line
  # without its newline, and appending to that loses this record too. Looking
  # forks, so only do it before the first write to a file and after a failed
  # one. tr: a crash can leave NUL bytes, which $( ) would drop.
  if [ "$file" != "$__rl_tail_ok" ] && [ -s "$file" ] &&
    [ -n "$(command tail -c 1 "$file" 2>/dev/null | command tr '\0' x)" ]; then
    line=$'\n'$line
  fi
  __rl_tail_ok=$file
  if [[ ${OSTYPE-} = darwin* ]]; then
    # Bash on macOS can split a 4 KB printf into multiple writes.
    { printf '%s\n' "$line" | /usr/bin/perl -e 'local $/; my $line = <STDIN>; my $n = syswrite(STDOUT, $line); exit(!defined($n) || $n != length($line));' >>"$file"; } 2>/dev/null || __rl_tail_ok=
  else
    { printf '%s\n' "$line" >>"$file"; } 2>/dev/null || __rl_tail_ok=
  fi
}

# Report the initial directory and each real command completion to Rex.
# terminal.pwd_changed also wakes the snippet recorder, even in the same cwd.
__rl_osc7() {
  [ "${REX_LEDGER_OSC7-1}" = 0 ] && return 0
  [ -n "${REX_BLOCK-}" ] || return 0
  local LC_ALL=C p=$PWD out= c hex
  [ "$__RL_SHELL" = zsh ] && setopt localoptions nomultibyte 2>/dev/null
  # Percent-encode every other byte: a directory name can hold escape
  # sequences, which must not reach the terminal.
  case $p in
    *[!A-Za-z0-9/._~-]*)
      while [ -n "$p" ]; do
        c=${p%"${p#?}"}
        p=${p#?}
        case $c in
          [A-Za-z0-9/._~-]) out+=$c ;;
          *) printf -v hex '%d' "'$c"; printf -v hex '%%%02X' $((hex & 255)); out+=$hex ;;
        esac
      done
      p=$out
      ;;
  esac
  printf '\033]7;file://%s%s\033\\' "$__RL_HOST" "$p"
}

__rl_have=
__rl_cmd=
__rl_start=0
__rl_start_pwd=
__rl_first_prompt=1
__rl_prompt_pwd=$PWD
__rl_use_bash_preexec=
# Plain bash: stay quiet until the first prompt, so commands that the rest of
# the rc file runs after this hook are not recorded.
__rl_in_prompt=1

# The prompt functions hand on $?, but under set -e a non-zero return ends the
# shell: "false && true" at the prompt, harmless by itself, closed the pane.
__rl_precmd() {
  local rc=$? REPLY # the user's own value must survive
  local ret=$rc
  case $- in *e*) ret=0 ;; esac
  __rl_in_prompt=1
  # See __rl_preexec_bp. The fork is only paid by shells that set HISTIGNORE.
  if [ -n "$__rl_use_bash_preexec" ] && [ -n "${HISTIGNORE-}" ]; then
    __rl_hist_last
    __rl_bp_last=$REPLY
  fi
  if [ -n "$__rl_have" ]; then
    __rl_have=
    # Append eligible records before notifying Rex.
    # 2>/dev/null: when the user's LC_ALL names a locale this machine lacks,
    # bash warns each time a function's `local LC_ALL=C` is undone.
    # `|| :`: a full disk must not end a shell that runs with set -e.
    __rl_record "$rc" 2>/dev/null || :
  elif [ -z "$__rl_first_prompt" ]; then
    # bash-preexec can skip Ledger's callback when history is empty.
    # A changed directory still needs reporting, even without a command row.
    if [ -z "$__rl_use_bash_preexec" ] || [ "$PWD" = "$__rl_prompt_pwd" ]; then
      return "$ret"
    fi
  fi
  __rl_first_prompt=
  __rl_prompt_pwd=$PWD
  __rl_osc7 2>/dev/null || :
  return "$ret"
}

# Library mode installs no traps: the caller runs the command and records
# it with __rl_record itself.
if [ -z "${__RL_LIB_ONLY-}" ]; then
if [ "$__RL_SHELL" = zsh ]; then
  # zsh hands the command line to preexec as $1.
  typeset -ga preexec_functions precmd_functions # unset ones break nounset
  __rl_preexec_zsh() {
    local REPLY
    __rl_have=1
    __rl_now
    __rl_start=$REPLY
    __rl_start_pwd=$PWD
    __rl_cmd=$1
    # Lines hidden from history (HIST_IGNORE_SPACE) are not recorded.
    if [[ -o histignorespace && $1 == [[:space:]]* && ${REX_LEDGER_HIDDEN-0} != 1 ]]; then
      __rl_cmd=
    fi
  }
  preexec_functions=(__rl_preexec_zsh $preexec_functions)
  precmd_functions=(__rl_precmd $precmd_functions) # first, so $? is intact
elif [ -n "${bash_preexec_imported-}${__bp_imported-}" ]; then
  __rl_use_bash_preexec=1
  # bash-preexec (also used by Atuin and ble.sh) is already loaded: use its
  # arrays and let it deal with traps. It passes the command line as $1.
  __rl_preexec_bp() {
    local REPLY
    __rl_have=1
    __rl_now
    __rl_start=$REPLY
    __rl_start_pwd=$PWD
    __rl_cmd=$1
    # bash-preexec strips "ignorespace" from HISTCONTROL (its
    # __bp_adjust_histcontrol), so a line typed with a leading space IS in
    # history and HISTCMD cannot tell it apart (OBSERVED). A leading space is
    # the "do not record this" idiom, so honour it here instead.
    case $1 in
      [[:space:]]*) [ "${REX_LEDGER_HIDDEN-0}" = 1 ] || __rl_cmd= ;;
    esac
    # $1 is `history 1` even when this line was not added to history
    # (HISTIGNORE, set +o history): then it is an OLDER line, which was
    # recorded a second time with this command's exit code. Never record it.
    # With HISTIGNORE set, "not added" shows as the newest entry keeping its
    # number since the prompt; that also drops an ignoredups repeat.
    if [[ ! -o history ]]; then
      __rl_cmd=
    elif [ -n "${HISTIGNORE-}" ]; then
      __rl_hist_last
      [ "$REPLY" = "$__rl_bp_last" ] && __rl_cmd=
    fi
    return 0 # with extdebug, a failing preexec function cancels the command
  }
  __rl_bp_last=
  # __rl_hist_last -> REPLY is the number of the newest history entry ("" when
  # there is none).
  __rl_hist_last() {
    REPLY=$(HISTTIMEFORMAT='' builtin history 1)
    REPLY=${REPLY#"${REPLY%%[![:space:]]*}"}
    REPLY=${REPLY%%[!0-9]*}
  }
  preexec_functions+=(__rl_preexec_bp)
  precmd_functions=(__rl_precmd "${precmd_functions[@]}")
else
  # Plain bash: DEBUG trap = preexec, PROMPT_COMMAND = precmd.
  __rl_last_histcmd=
  __rl_preexec_bash() {
    local REPLY
    # A bind -x widget (fzf's Ctrl-R) is running, not a command line.
    [ -n "${READLINE_LINE+x}${READLINE_POINT+x}" ] && return 0
    # With `set -o functrace` the trap also fires inside functions: a
    # completion function is not a command line either, and neither are the
    # hook's own functions (before the fix nothing at all was recorded).
    [ -n "${COMP_LINE+x}${COMP_POINT+x}" ] && return 0
    case ${FUNCNAME[2]-} in __rl_*) return 0 ;; esac
    # Skip our own prompt functions and anything else PROMPT_COMMAND runs.
    [ -n "$__rl_in_prompt" ] && return 0
    # Only the first simple command of a line.
    [ -n "$__rl_have" ] && return 0
    case $BASH_COMMAND in __rl_precmd) return 0 ;; esac
    # Something was added to PROMPT_COMMAND after this hook, so its commands
    # look like typed ones. Record nothing rather than the wrong line.
    if [[ ${PROMPT_COMMAND[*]} != *__rl_prompt_end ]]; then
      [ -n "${__rl_warned-}" ] ||
        echo "rex-ledger: PROMPT_COMMAND changed after hooks/ledger.sh was sourced; not recording. Source it last." >&2
      __rl_warned=1
      return 0
    fi
    __rl_have=1
    __rl_now
    __rl_start=$REPLY
    __rl_start_pwd=$PWD
    # HISTCMD is the history number of the line being run. At the prompt it is
    # N (what the next line will get, saved by __rl_prompt_end). A line that
    # was added to history keeps N while it runs; a line that was not added
    # (ignorespace, ignoredups) runs with N-1, the previous line's number. In
    # that case `history 1` is an OLDER line: never record it. (OBSERVED, bash
    # 5.3, tests/hook.sh.)
    local h
    if [ "$HISTCMD" = "$__rl_last_histcmd" ]; then
      h=$(HISTTIMEFORMAT= builtin history 1)
      h=${h#"${h%%[![:space:]]*}"} # trim leading blanks
      h=${h#*[[:space:]]}          # drop the history number
      h=${h#"${h%%[![:space:]]*}"}
    elif [ "${REX_LEDGER_HIDDEN-0}" = 1 ]; then
      h=$BASH_COMMAND # opt-in: the line was kept out of history
    else
      h= # kept out of history (or unknown): record nothing
    fi
    __rl_cmd=$h
  }
  __rl_prompt_end() {
    local rc=$?
    __rl_in_prompt=
    # Where HISTCMD stands at the prompt, after PROMPT_COMMAND (history -a/-n)
    # has run. Compared with HISTCMD when the next command starts.
    __rl_last_histcmd=$HISTCMD
    case $- in *e*) return 0 ;; esac # see __rl_precmd
    return "$rc"
  }
  # The last line puts back $_, which the user's command may read.
  __rl_debug() {
    __rl_preexec_bash
    : "$1"
  }
  trap '__rl_debug "$_"' DEBUG
  if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
    PROMPT_COMMAND=(__rl_precmd "${PROMPT_COMMAND[@]}" __rl_prompt_end)
  else
    # Newlines, not ";": the user's value may already end in one.
    PROMPT_COMMAND=$'__rl_precmd\n'${PROMPT_COMMAND-}$'\n__rl_prompt_end'
  fi
fi
fi
