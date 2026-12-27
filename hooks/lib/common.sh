#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Hooks & Guardrails Pack for AI Coding Agents - shared library
# by Noniná Studios - https://noninastudios.com  - v1.0.0
#
# Sourced by every hook in this folder. Not a hook itself.
# Works with bash 3.2+ (macOS default), Linux and WSL.
# Needs jq (preferred) or python3 to read the JSON that the agent sends on stdin.
#
# It handles three agents and their hook contracts:
#   claude  Claude Code    PreToolUse/PostToolUse/Stop/SessionStart/Notification
#   codex   OpenAI Codex   PreToolUse/PostToolUse/Stop/SessionStart (apply_patch)
#   cursor  Cursor         beforeShellExecution/beforeReadFile/afterFileEdit/stop/...
# The platform is detected from the payload; force it with GUARD_PLATFORM.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2034  # informational
GR_VERSION="1.0.0"
GR_HOOK="${GR_HOOK:-hook}"

gr__has() { command -v "$1" >/dev/null 2>&1; }

gr__lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

gr__trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# ---------------------------------------------------------------- JSON backend
gr__pick_backend() {
  if [ -n "${GUARD_JSON_BACKEND:-}" ]; then
    GR_BACKEND="$GUARD_JSON_BACKEND"
  elif gr__has jq; then
    GR_BACKEND=jq
  elif gr__has python3; then
    GR_BACKEND=python
  else
    GR_BACKEND=none
  fi
}

# gr_get '.tool_input.command' prints the value as text (objects/arrays/bools as
# compact JSON, missing or null as nothing). Only dotted paths are supported.
gr_get() {
  case "$GR_BACKEND" in
    jq)
      printf '%s' "$GR_INPUT" | jq -r "$1"' | if . == null then empty elif type == "string" then . else tojson end' 2>/dev/null
      ;;
    python)
      printf '%s' "$GR_INPUT" | python3 -c '
import json, sys
d = json.loads(sys.stdin.read() or "{}")
for k in [x for x in sys.argv[1].split(".") if x]:
    d = d.get(k) if isinstance(d, dict) else None
if d is None:
    sys.exit(0)
sys.stdout.write(d if isinstance(d, str) else json.dumps(d))
' "$1" 2>/dev/null
      ;;
  esac
}

gr__valid_json() {
  case "$GR_BACKEND" in
    jq) printf '%s' "$GR_INPUT" | jq -e 'type == "object"' >/dev/null 2>&1 ;;
    python) printf '%s' "$GR_INPUT" | python3 -c 'import json,sys; sys.exit(0 if isinstance(json.loads(sys.stdin.read()), dict) else 1)' >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# gr_has_nul '.tool_input.content' -> success if that string contains a NUL byte
gr_has_nul() {
  case "$GR_BACKEND" in
    jq) printf '%s' "$GR_INPUT" | jq -e "($1 // \"\") | tostring | test(\"\\u0000\")" >/dev/null 2>&1 ;;
    python) printf '%s' "$GR_INPUT" | python3 -c '
import json, sys
d = json.loads(sys.stdin.read() or "{}")
for k in [x for x in sys.argv[1].split(".") if x]:
    d = d.get(k) if isinstance(d, dict) else None
sys.exit(0 if isinstance(d, str) and "\x00" in d else 1)
' "$1" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

# gr_jstr "text" -> prints a JSON string literal
gr_jstr() {
  case "$GR_BACKEND" in
    jq) jq -n --arg s "$1" '$s' ;;
    python) python3 -c 'import json,sys; sys.stdout.write(json.dumps(sys.argv[1]))' "$1"; echo ;;
    *) printf '"%s"\n' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n\t' '  ')" ;;
  esac
}

# ---------------------------------------------------------------- config
gr__load_conf() {
  local f line key val
  f="${GUARD_CONFIG:-$GR_GUARD_DIR/guardrails.conf}"
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="$(gr__trim "$line")"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key="$(gr__trim "${line%%=*}")"
    val="$(gr__trim "${line#*=}")"
    case "$key" in GUARD_*) ;; *) continue ;; esac
    case "$key" in *[!A-Z0-9_]*) continue ;; esac
    case "$val" in '#'*) val="" ;; esac
    # quoted value: keep what is inside the quotes; unquoted: drop " # comment"
    case "$val" in
      \"*) val="${val#\"}"; val="${val%%\"*}" ;;
      \'*) val="${val#\'}"; val="${val%%\'*}" ;;
      *) val="${val%%[[:space:]]#*}"; val="$(gr__trim "$val")" ;;
    esac
    # environment variables win over the file
    if eval "[ -z \"\${$key+x}\" ]"; then
      eval "$key=\$val"
      # shellcheck disable=SC2163  # exporting the variable whose name is in $key
      export "$key"
    fi
  done < "$f"
}

# ---------------------------------------------------------------- paths
# Normalise a path: backslashes to slashes, collapse //, resolve . and ..
gr_normpath() {
  local p="$1" out="" seg lead=""
  p="$(printf '%s' "$p" | tr '\\' '/')"
  case "$p" in /*) lead="/" ;; esac
  local IFS='/'
  set -f
  # shellcheck disable=SC2086
  set -- $p
  set +f
  for seg in "$@"; do
    case "$seg" in
      ''|'.') ;;
      '..') case "$out" in */*) out="${out%/*}" ;; *) out="" ;; esac ;;
      *) if [ -z "$out" ]; then out="$seg"; else out="$out/$seg"; fi ;;
    esac
  done
  if [ -n "$lead" ]; then printf '/%s' "$out"; else printf '%s' "${out:-.}"; fi
}

# Absolute, normalised version of a path (relative paths are taken from GR_CWD)
gr_abspath() {
  local p="$1"
  # shellcheck disable=SC2088  # matching a literal ~ sent by the agent
  case "$p" in
    '~') p="$HOME" ;;
    '~/'*) p="$HOME/${p#\~/}" ;;
    '$HOME') p="$HOME" ;;
    '$HOME/'*) p="$HOME/${p#\$HOME/}" ;;
    '$PWD') p="$GR_CWD" ;;
    '$PWD/'*) p="$GR_CWD/${p#\$PWD/}" ;;
  esac
  case "$p" in
    /*) ;;
    [A-Za-z]:[\\/]*) ;;  # Windows drive path
    *) p="$GR_CWD/$p" ;;
  esac
  gr_normpath "$p"
}

# Path relative to the project root, or the absolute path if outside it
gr_relpath() {
  local a="$1"
  if [ "$a" = "$GR_ROOT" ]; then printf '.'; return; fi
  case "$a" in
    "$GR_ROOT"/*) printf '%s' "${a#"$GR_ROOT"/}" ;;
    *) printf '%s' "$a" ;;
  esac
}

gr_inside_root() {
  case "$1" in "$GR_ROOT"|"$GR_ROOT"/*) return 0 ;; esac
  return 1
}

# gitignore-flavoured matching of a project-relative path against one pattern:
#   name.ext / *.lock      -> matches the file name anywhere
#   dir/**                 -> anything under dir/ (at any depth unless it starts with /)
#   path/with/*.glob       -> glob on the relative path (also at any depth)
gr_path_matches() {
  local rel="$1" pat="$2" base anchored=0 prefix
  base="${rel##*/}"
  case "$pat" in /*) anchored=1; pat="${pat#/}" ;; esac
  case "$pat" in
    */\*\*)
      prefix="${pat%/\*\*}"
      case "$rel" in "$prefix"|"$prefix"/*) return 0 ;; esac
      if [ "$anchored" = 0 ]; then
        case "$rel" in */"$prefix"|*/"$prefix"/*) return 0 ;; esac
      fi
      return 1
      ;;
    */*)
      # shellcheck disable=SC2254
      case "$rel" in $pat) return 0 ;; esac
      if [ "$anchored" = 0 ]; then
        # shellcheck disable=SC2254
        case "$rel" in */$pat) return 0 ;; esac
      fi
      return 1
      ;;
    *)
      # shellcheck disable=SC2254
      case "$base" in $pat) return 0 ;; esac
      return 1
      ;;
  esac
}

# gr_path_matches_any rel "pat1 pat2 ..." (space or comma separated)
gr_path_matches_any() {
  local rel="$1" list pat
  list="$(printf '%s' "$2" | tr ',' ' ')"
  set -f
  for pat in $list; do
    if gr_path_matches "$rel" "$pat"; then set +f; return 0; fi
  done
  set +f
  return 1
}

gr_word_in_list() {
  local w="$1" item
  set -f
  for item in $(printf '%s' "$2" | tr ',' ' '); do
    if [ "$w" = "$item" ]; then set +f; return 0; fi
  done
  set +f
  return 1
}

# ---------------------------------------------------------------- secrets
# One ERE that matches common live credentials (values, not file names).
GR_SECRET_VALUE_RE='AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|sk_live_[0-9A-Za-z]{16,}|rk_live_[0-9A-Za-z]{16,}|gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{22,}|xox[abprs]-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{20,}|sk-proj-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9]{40,}|AIza[0-9A-Za-z_-]{35}|glpat-[A-Za-z0-9_-]{20,}|npm_[A-Za-z0-9]{36}|(postgres|postgresql|mysql|mongodb|mongodb\+srv|redis|amqp)://[^:/[:space:]]+:[^@/[:space:]]+@'

# Mask secrets in a string before it is written to a log
gr_mask() {
  printf '%s' "$1" | sed -E "s#$GR_SECRET_VALUE_RE#[MASKED]#g" 2>/dev/null || printf '%s' "$1"
}

# Does this text contain something that looks like a live credential?
# AWS documentation example keys (...EXAMPLE) are ignored.
gr_has_secret_value() {
  printf '%s' "$1" | sed -E 's/AKIA[0-9A-Z]{9}EXAMPLE//g' | grep -Eq -- "$GR_SECRET_VALUE_RE"
}

# ---------------------------------------------------------------- shell commands
# Print each simple command of a shell string on its own line, with quotes and
# backslashes removed and common wrappers (sudo, env, bash -c, xargs...) peeled
# off. Command names lose their directory (/bin/rm -> rm).
# Lines whose command came from xargs are prefixed with "@xargs ".
gr_split_commands() {
  local s="$1" seg first via w
  # ${VAR} -> $VAR, then drop quotes and backslashes
  s="$(printf '%s' "$s" | sed -E 's/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/$\1/g' | tr -d "\"'\\\\")"
  # split on ; | & ( ) { } backtick and newlines
  printf '%s\n' "$s" | tr ';|&(){}\140' '\n\n\n\n\n\n\n\n' | while IFS= read -r seg; do
    seg="$(gr__trim "$seg")"
    [ -n "$seg" ] || continue
    set -f
    # shellcheck disable=SC2086
    set -- $seg
    set +f
    via=""
    while [ "$#" -gt 0 ]; do
      w="$1"
      case "$w" in
        sudo|doas|env|command|builtin|exec|nohup|time|nice|ionice|stdbuf|noglob|eval|then|do|else|elif|if|while|until|'!')
          shift
          # option words after a wrapper (sudo -u root, env -i ...)
          while [ "$#" -gt 0 ]; do
            case "$1" in
              -u|-g|-C) shift; [ "$#" -gt 0 ] && shift ;;
              -*) shift ;;
              *) break ;;
            esac
          done
          ;;
        xargs)
          via="@xargs "
          shift
          while [ "$#" -gt 0 ]; do
            case "$1" in
              -I|-L|-n|-P|-d|-E|-s) shift; [ "$#" -gt 0 ] && shift ;;
              -*) shift ;;
              *) break ;;
            esac
          done
          ;;
        timeout|gtimeout)
          shift
          while [ "$#" -gt 0 ]; do case "$1" in -*) shift ;; *) break ;; esac; done
          [ "$#" -gt 0 ] && shift   # the duration
          ;;
        sh|bash|zsh|dash|ksh|fish|*/sh|*/bash|*/zsh)
          if [ "$#" -gt 1 ]; then
            case "$2" in -c|-lc|-ec|-xc|-ic|-cl) shift; shift; continue ;; esac
          fi
          break
          ;;
        [A-Za-z_]*=*)
          case "${w%%=*}" in *[!A-Za-z0-9_]*) break ;; esac
          shift
          ;;
        *) break ;;
      esac
    done
    [ "$#" -gt 0 ] || continue
    first="${1##*/}"
    shift
    printf '%s%s' "$via" "$first"
    for w in "$@"; do printf ' %s' "$w"; done
    printf '\n'
  done
}

# Text of the whole command with quotes/backslashes removed (for regex checks)
gr_flat_command() {
  printf '%s' "$1" | sed -E 's/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/$\1/g' | tr -d "\"'\\\\" | tr '\n\t' '  '
}

# ---------------------------------------------------------------- Codex apply_patch
# Files touched by a Codex apply_patch payload (one per line, as written)
gr_patch_files() {
  printf '%s\n' "$1" | sed -n -E 's/^\*\*\* (Add|Update|Delete) File: (.*)$/\2/p; s/^\*\*\* Move to: (.*)$/\1/p'
}
# Files the patch creates (Add File)
gr_patch_added_files() {
  printf '%s\n' "$1" | sed -n -E 's/^\*\*\* Add File: (.*)$/\1/p'
}
# Lines the patch adds (without the leading +)
gr_patch_added_lines() {
  printf '%s\n' "$1" | grep -E '^\+' | grep -vE '^\+\+\+ ' | sed 's/^+//'
}

# ---------------------------------------------------------------- logging
gr_log() {
  # gr_log <decision> <detail> [reason]
  [ "${GUARD_AUDIT:-1}" = 0 ] && return 0
  local dir file ts line detail reason
  dir="${GUARD_LOG_DIR:-$GR_GUARD_DIR/logs}"
  mkdir -p "$dir" 2>/dev/null || return 0
  file="$dir/audit.jsonl"
  # rotate at GUARD_LOG_MAX_KB (default 5 MB)
  if [ -f "$file" ] && [ "$(wc -c < "$file" | tr -d ' ')" -gt $(( ${GUARD_LOG_MAX_KB:-5120} * 1024 )) ]; then
    mv -f "$file" "$file.1" 2>/dev/null
  fi
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  detail="$(gr_mask "$2" | tr '\n' ' ' | cut -c1-600)"
  reason="$(gr_mask "${3:-}" | tr '\n' ' ' | cut -c1-300)"
  line="{\"ts\":\"$ts\",\"hook\":\"$GR_HOOK\",\"decision\":\"$1\",\"platform\":\"$GR_PLATFORM\",\"event\":$(gr_jstr "$GR_EVENT"),\"tool\":$(gr_jstr "$GR_TOOL"),\"session\":$(gr_jstr "$GR_SESSION"),\"cwd\":$(gr_jstr "$GR_CWD"),\"detail\":$(gr_jstr "$detail"),\"reason\":$(gr_jstr "$reason")}"
  printf '%s\n' "$(printf '%s' "$line" | tr -d '\n')" >> "$file" 2>/dev/null || true
}

# ---------------------------------------------------------------- decisions
gr__cursor_permission_event() {
  [ "$GR_PLATFORM" = cursor ] || return 1
  case "$GR_EVENT" in beforeShellExecution|beforeMCPExecution|beforeReadFile|preToolUse|subagentStart) return 0 ;; esac
  return 1
}

# Let the action continue (no opinion). Cursor permission hooks need JSON.
gr_allow() {
  if gr__cursor_permission_event; then printf '{"permission":"allow"}\n'; fi
  exit 0
}

# Block the action. $1 = message for the agent (what happened + what to do).
gr_deny() {
  local msg="[guardrails:$GR_HOOK] $1"
  if [ "${GUARD_MODE:-enforce}" = warn ]; then
    gr_log warn "${GR_DETAIL:-}" "$msg"
    gr_allow
  fi
  gr_log deny "${GR_DETAIL:-}" "$msg"
  if gr__cursor_permission_event; then
    printf '{"permission":"deny","user_message":%s,"agent_message":%s}\n' "$(gr_jstr "$msg")" "$(gr_jstr "$msg")"
    exit 0
  fi
  printf '%s\n' "$msg" >&2
  exit 2
}

# Ask the user to confirm (GUARD_SOFT_ACTION=ask) or block (=block).
# Codex has no "ask" decision for hooks, so it blocks there.
gr_ask() {
  local msg="[guardrails:$GR_HOOK] $1"
  if [ "${GUARD_SOFT_ACTION:-ask}" = block ]; then gr_deny "$1"; fi
  if [ "${GUARD_MODE:-enforce}" = warn ]; then
    gr_log warn "${GR_DETAIL:-}" "$msg"
    gr_allow
  fi
  case "$GR_PLATFORM" in
    claude)
      gr_log ask "${GR_DETAIL:-}" "$msg"
      printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":%s}}\n' "$(gr_jstr "$msg")"
      exit 0
      ;;
    cursor)
      if [ "$GR_EVENT" = beforeShellExecution ]; then
        gr_log ask "${GR_DETAIL:-}" "$msg"
        printf '{"permission":"ask","user_message":%s,"agent_message":%s}\n' "$(gr_jstr "$msg")" "$(gr_jstr "$msg")"
        exit 0
      fi
      gr_deny "$1"
      ;;
    *)
      gr_deny "$1 (Codex hooks cannot ask for confirmation, so this is blocked. If it is really needed, ask the user to run it.)"
      ;;
  esac
}

# Add context for the agent without blocking (PostToolUse / SessionStart).
gr_context() {
  local text="$1" ev
  case "$GR_PLATFORM" in
    cursor)
      printf '{"additional_context":%s}\n' "$(gr_jstr "$text")"
      ;;
    *)
      ev="$GR_EVENT"; [ -n "$ev" ] || ev="PostToolUse"
      printf '{"hookSpecificOutput":{"hookEventName":%s,"additionalContext":%s}}\n' "$(gr_jstr "$ev")" "$(gr_jstr "$text")"
      ;;
  esac
  exit 0
}

# ---------------------------------------------------------------- init
# Call as: gr_init "<hook-name>"   (reads the hook payload from stdin)
gr_init() {
  GR_HOOK="$1"
  GR_HOOKS_DIR="$(cd "$(dirname "${BASH_SOURCE[1]:-$0}")" && pwd)"
  GR_GUARD_DIR="$(cd "$GR_HOOKS_DIR/.." && pwd)"
  gr__pick_backend
  GR_INPUT="$(cat)"
  [ -n "$GR_INPUT" ] || GR_INPUT='{}'

  if [ "$GR_BACKEND" = none ]; then
    GR_PLATFORM="${GUARD_PLATFORM:-claude}"
    case "$GR_HOOK" in
      guard-*)
        if [ "${GUARD_FAIL_OPEN:-0}" = 1 ]; then exit 0; fi
        printf '[guardrails:%s] Blocked: jq or python3 is required to check this action. Install jq (brew install jq / apt install jq) or set GUARD_FAIL_OPEN=1.\n' "$GR_HOOK" >&2
        exit 2
        ;;
      *) exit 0 ;;
    esac
  fi

  # unreadable input: guards fail closed, other hooks do nothing
  if ! gr__valid_json; then
    GR_PLATFORM="${GUARD_PLATFORM:-claude}"
    case "$GR_HOOK" in
      guard-*)
        [ "${GUARD_FAIL_OPEN:-0}" = 1 ] && exit 0
        printf '[guardrails:%s] Blocked: the hook input was not valid JSON, so this action could not be checked.\n' "$GR_HOOK" >&2
        exit 2 ;;
      *) exit 0 ;;
    esac
  fi

  GR_EVENT="$(gr_get .hook_event_name)"
  GR_TOOL="$(gr_get .tool_name)"
  GR_SESSION="$(gr_get .session_id)"
  [ -n "$GR_SESSION" ] || GR_SESSION="$(gr_get .conversation_id)"
  [ -n "$GR_SESSION" ] || GR_SESSION="nosession"

  if [ -n "${GUARD_PLATFORM:-}" ]; then
    GR_PLATFORM="$GUARD_PLATFORM"
  else
    case "$GR_EVENT" in
      [a-z]*) GR_PLATFORM=cursor ;;
      *)
        if [ "$GR_TOOL" = apply_patch ] || [ -n "$(gr_get .turn_id)" ]; then
          GR_PLATFORM=codex
        else
          GR_PLATFORM=claude
        fi
        ;;
    esac
  fi

  GR_CWD="$(gr_get .cwd)"
  if [ -z "$GR_CWD" ]; then
    GR_CWD="$(gr_get .workspace_roots | sed -n -E 's/^\["([^"]*)".*/\1/p')"
  fi
  [ -n "$GR_CWD" ] || GR_CWD="$PWD"
  GR_CWD="$(gr_normpath "$GR_CWD")"

  if [ -n "${GUARD_PROJECT_DIR:-}" ]; then
    GR_ROOT="$GUARD_PROJECT_DIR"
  elif [ "$(basename "$GR_GUARD_DIR")" = ".guardrails" ]; then
    GR_ROOT="$(dirname "$GR_GUARD_DIR")"
  elif [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
    GR_ROOT="$CLAUDE_PROJECT_DIR"
  elif [ -n "${CURSOR_PROJECT_DIR:-}" ]; then
    GR_ROOT="$CURSOR_PROJECT_DIR"
  else
    GR_ROOT="$(git -C "$GR_CWD" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$GR_CWD")"
  fi
  GR_ROOT="$(gr_normpath "$GR_ROOT")"

  gr__load_conf
  # shellcheck disable=SC2034  # used by the hooks that source this file
  GR_STATE_DIR="${GUARD_STATE_DIR:-$GR_GUARD_DIR/state}"

  # Per-hook off switch: GUARD_DISABLE="guard-git,tdd-reminder"
  if gr_word_in_list "$GR_HOOK" "${GUARD_DISABLE:-}"; then gr_allow; fi
}
