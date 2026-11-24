# rex-ledger shell hook. Source it from an interactive shell's rc file, last:
#
#   bash:  source ~/Code/rex-ledger/hooks/ledger.sh      (~/.bashrc)
#   zsh:   source ~/Code/rex-ledger/hooks/ledger.sh      (~/.zshrc)
#
# It appends one JSON line per command to
#   $REX_LEDGER_DIR/commands/YYYY-MM-DD.jsonl
# (default dir: ${XDG_DATA_HOME:-~/.local/share}/rex-ledger). The format is
# described in docs/DESIGN.md. Nothing here needs Rex or the Lua recorder.
#
# Status: bash is TESTED (bash 5.3). zsh is UNTESTED: zsh was not installed
# where this was written, so the zsh branches are written from the zsh manual.
#
# Environment knobs (all optional):
#   REX_LEDGER_DIR          data directory
#   REX_LEDGER_ACTOR        force the actor: "human" or "agent"
#   REX_LEDGER_AGENT_VARS   space-separated env var names that mark an agent
#                           shell (default: "AI_AGENT CLAUDECODE")
#   REX_LEDGER_MAX_CMD      longest command text stored, in bytes (default 2000)
#   REX_LEDGER_OSC7         set to 0 to stop printing OSC 7 (see below)

[ -n "${__RL_LOADED-}" ] && return 0
case $- in *i*) ;; *) return 0 ;; esac # interactive shells only
__RL_LOADED=1

__RL_DIR=${REX_LEDGER_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/rex-ledger}
__RL_MAXCMD=${REX_LEDGER_MAX_CMD:-2000}
__RL_AGENT_VARS=${REX_LEDGER_AGENT_VARS:-"AI_AGENT CLAUDECODE"}
__RL_HOST=${HOSTNAME:-${HOST:-unknown}}
__RL_TTY=$(tty 2>/dev/null) || __RL_TTY=
mkdir -p "$__RL_DIR/commands" 2>/dev/null

if [ -n "${ZSH_VERSION-}" ]; then
  __RL_SHELL=zsh
  zmodload zsh/datetime 2>/dev/null
  __rl_now() { REPLY=$((EPOCHREALTIME * 1000)); REPLY=${REPLY%.*}; } # ms
else
  __RL_SHELL=bash
  __rl_now() { REPLY=${EPOCHREALTIME/[.,]/}; REPLY=$((REPLY / 1000)); } # ms, no fork
fi

# __rl_esc STRING -> REPLY holds STRING escaped for use inside a JSON string.
__rl_esc() {
  local s=$1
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
  local v val
  if [ -n "${REX_LEDGER_ACTOR-}" ]; then
    case $REX_LEDGER_ACTOR in
      human | agent)
        __rl_actor_v=$REX_LEDGER_ACTOR
        __rl_actor_src=env:REX_LEDGER_ACTOR
        ;;
    esac
    return 0
  fi
  for v in $__RL_AGENT_VARS; do
    case $v in *[!A-Za-z0-9_]* | [0-9]*) continue ;; esac
    eval "val=\${$v-}"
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

# __rl_record EXIT: append the finished command to today's file.
__rl_record() {
  local rc=$1 end dur day cmd trunc=false id cwd user
  local j_cmd j_cwd j_host j_user j_tty j_sess j_block j_src j_id
  __rl_now
  end=$REPLY
  dur=$((end - __rl_start))
  cmd=$__rl_cmd
  [ -n "$cmd" ] || return 0
  if [ "${#cmd}" -gt "$__RL_MAXCMD" ]; then
    cmd=${cmd:0:$__RL_MAXCMD}
    trunc=true
  fi
  cwd=${PWD:0:1000}
  user=${USER:-${LOGNAME-}}
  id=$__RL_HOST.$$.$__rl_start
  __rl_actor
  __rl_str "$cmd"; j_cmd=$REPLY
  __rl_str "$cwd"; j_cwd=$REPLY
  __rl_str "$__RL_HOST"; j_host=$REPLY
  __rl_str "$user"; j_user=$REPLY
  __rl_str "$__RL_TTY"; j_tty=$REPLY
  __rl_str "${REX_SESSION-}"; j_sess=$REPLY
  __rl_str "${REX_BLOCK-}"; j_block=$REPLY
  __rl_str "$__rl_actor_src"; j_src=$REPLY
  __rl_str "$id"; j_id=$REPLY
  if [ "$__RL_SHELL" = zsh ]; then
    strftime -s day %Y-%m-%d $((end / 1000))
  else
    printf -v day '%(%Y-%m-%d)T' $((end / 1000))
  fi
  # One printf, one O_APPEND write, one line well under 4 KiB.
  printf '{"v":1,"kind":"command","id":%s,"ts":%d,"dur_ms":%d,"exit":%d,"cmd":%s,"trunc":%s,"cwd":%s,"host":%s,"user":%s,"shell":"%s","pid":%d,"tty":%s,"session":%s,"block":%s,"actor":"%s","actor_src":%s}\n' \
    "$j_id" "$__rl_start" "$dur" "$rc" "$j_cmd" "$trunc" "$j_cwd" "$j_host" "$j_user" \
    "$__RL_SHELL" "$$" "$j_tty" "$j_sess" "$j_block" "$__rl_actor_v" "$j_src" \
    >>"$__RL_DIR/commands/$day.jsonl" 2>/dev/null
}

# Rex does not add shell integration to a plain shell, so terminal.pwd_changed
# only fires if the shell reports its directory. OSC 7 at every prompt is also
# what tells the recorder "a command just finished". Only inside a Rex pane.
__rl_osc7() {
  [ "${REX_LEDGER_OSC7-1}" = 0 ] && return 0
  [ -n "${REX_BLOCK-}" ] || return 0
  local p=$PWD
  p=${p//%/%25}
  p=${p// /%20}
  p=${p//#/%23}
  p=${p//\?/%3F}
  printf '\033]7;file://%s%s\033\\' "$__RL_HOST" "$p"
}

__rl_have=
__rl_cmd=
__rl_start=0
# Plain bash: stay quiet until the first prompt, so commands that the rest of
# the rc file runs after this hook are not recorded.
__rl_in_prompt=1

if [ "$__RL_SHELL" = zsh ]; then
  # UNTESTED. zsh hands the command line to preexec as $1.
  __rl_preexec_zsh() {
    __rl_have=1
    __rl_now
    __rl_start=$REPLY
    __rl_cmd=$1
  }
  __rl_precmd_zsh() {
    local rc=$?
    if [ -n "$__rl_have" ]; then
      __rl_have=
      __rl_record "$rc"
    fi
    __rl_osc7
    return "$rc"
  }
  preexec_functions=(__rl_preexec_zsh $preexec_functions)
  precmd_functions=(__rl_precmd_zsh $precmd_functions) # first, so $? is intact
elif [ -n "${bash_preexec_imported-}${__bp_imported-}" ]; then
  # bash-preexec (also used by Atuin and ble.sh) is already loaded: use its
  # arrays and let it deal with traps. It passes the command line as $1.
  __rl_preexec_bp() {
    __rl_have=1
    __rl_now
    __rl_start=$REPLY
    __rl_cmd=$1
  }
  __rl_precmd_bp() {
    local rc=$?
    if [ -n "$__rl_have" ]; then
      __rl_have=
      __rl_record "$rc"
    fi
    __rl_osc7
    return "$rc"
  }
  preexec_functions+=(__rl_preexec_bp)
  precmd_functions=(__rl_precmd_bp "${precmd_functions[@]}")
else
  # Plain bash: DEBUG trap = preexec, PROMPT_COMMAND = precmd.
  __rl_last_histcmd=
  __rl_preexec_bash() {
    # Skip our own prompt functions and anything else PROMPT_COMMAND runs.
    [ -n "$__rl_in_prompt" ] && return 0
    # Only the first simple command of a line.
    [ -n "$__rl_have" ] && return 0
    case $BASH_COMMAND in __rl_precmd_bash*) return 0 ;; esac
    __rl_have=1
    __rl_now
    __rl_start=$REPLY
    local h
    if [ "$HISTCMD" != "$__rl_last_histcmd" ]; then
      __rl_last_histcmd=$HISTCMD
      h=$(HISTTIMEFORMAT= builtin history 1)
      h=${h#"${h%%[![:space:]]*}"} # trim leading blanks
      h=${h#*[[:space:]]}          # drop the history number
      h=${h#"${h%%[![:space:]]*}"}
    else
      h=$BASH_COMMAND # line was not added to history (ignorespace etc.)
    fi
    __rl_cmd=$h
  }
  __rl_precmd_bash() {
    local rc=$?
    __rl_in_prompt=1
    if [ -n "$__rl_have" ]; then
      __rl_have=
      __rl_record "$rc"
    fi
    __rl_osc7
    return "$rc"
  }
  __rl_prompt_end() {
    local rc=$?
    __rl_in_prompt=
    return "$rc"
  }
  trap '__rl_preexec_bash' DEBUG
  if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
    PROMPT_COMMAND=(__rl_precmd_bash "${PROMPT_COMMAND[@]}" __rl_prompt_end)
  else
    PROMPT_COMMAND="__rl_precmd_bash;${PROMPT_COMMAND:+$PROMPT_COMMAND;}__rl_prompt_end"
  fi
fi
