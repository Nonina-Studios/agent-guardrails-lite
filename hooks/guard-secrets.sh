#!/usr/bin/env bash
# shellcheck disable=SC2034  # GR_DETAIL / GR_EVENT are read by lib/common.sh
# -----------------------------------------------------------------------------
# guard-secrets.sh - Hooks & Guardrails Pack (Noniná Studios) v1.0.0
#
# Keeps credentials out of the agent's context and out of your files:
#   - blocks reading or writing secret files (.env, .env.local, *.pem, *.key,
#     id_rsa, .npmrc, .netrc, credentials.json, ~/.aws, ~/.ssh, *.tfvars ...)
#     through the file tools AND through shell commands (cat, grep, head, sed,
#     cp, base64, source, python -c "open('.env')" ...), including quoted,
#     globbed (.en?, .env*) and upper-case (.ENV) spellings
#   - blocks recursive grep that would sweep .env files into the output
#   - blocks writing live-looking keys (AWS, Stripe, GitHub, OpenAI, Anthropic,
#     Slack, Google, private keys, DB URLs with passwords) into any file
#   - allows templates: .env.example, .env.sample, .env.template, *.pub ...
#
# Events:  Claude Code PreToolUse (Bash|Read|Edit|Write|MultiEdit|NotebookEdit|Grep)
#          Codex PreToolUse (Bash, apply_patch)
#          Cursor beforeShellExecution, beforeReadFile
# Config:
#   GUARD_SECRET_FILES          extra file-name globs to treat as secret
#   GUARD_SECRET_ALLOW          file-name globs that are never secret (replaces default)
#   GUARD_SECRETS_SCAN_CONTENT  1 = block writing key-like values (default 1)
#   GUARD_SECRETS_BLOCK_ENV_DUMP 1 = block bare env / printenv / export -p (default 0)
# -----------------------------------------------------------------------------
. "$(dirname "$0")/lib/common.sh"
gr_init guard-secrets

SECRET_ALLOW="${GUARD_SECRET_ALLOW:-.env.example .env.sample .env.template .env.dist .env.defaults.example .env.schema *.example *.sample *.pub known_hosts *.md}"
SECRET_FILES=".env .env.* *.env .envrc *.pem *.key *.p12 *.pfx *.jks *.keystore *.kdbx *.ppk id_rsa id_rsa.* id_dsa id_dsa.* id_ecdsa id_ecdsa.* id_ed25519 id_ed25519.* .netrc _netrc .pgpass .npmrc .pypirc .git-credentials .htpasswd credentials credentials.json credentials.yml credentials.yaml credentials.toml credentials.ini credentials.csv secrets.json secrets.yml secrets.yaml secrets.toml secrets.env master.key *.tfvars *.tfstate *.tfstate.backup service-account*.json *-service-account.json *serviceaccount*.json ${GUARD_SECRET_FILES:-}"
SECRET_DIRS=".ssh .aws .gnupg .kube .docker .azure .config/gcloud .config/gh"

# is_secret_path <path> -> 0 if the path names a secret file
is_secret_path() {
  local p base lower d
  p="$(printf '%s' "$1" | tr '\\' '/')"
  p="${p%/}"
  [ -n "$p" ] || return 1
  base="${p##*/}"
  lower="$(gr__lower "$base")"
  gr_path_matches_any "$lower" "$SECRET_ALLOW" && return 1
  gr_path_matches_any "$lower" "$SECRET_FILES" && return 0
  # shellcheck disable=SC2088  # matching a literal ~ sent by the agent
  case "$p" in
    '~/'*) p="/${p#\~/}" ;;
    '$HOME/'*) p="/${p#\$HOME/}" ;;
  esac
  for d in $SECRET_DIRS; do
    case "/$p" in */"$d"/*) return 0 ;; esac
  done
  case "$lower" in config.json) case "/$p" in */.docker/config.json) return 0 ;; esac ;; esac
  return 1
}

file_msg() {
  printf '%s is a secret file. Do not read, print, copy or edit it. Ask the user for the variable NAMES you need (or read .env.example), and reference them as environment variables in code.' "$1"
}

check_content() {
  # $1 = text being written, $2 = where
  [ "${GUARD_SECRETS_SCAN_CONTENT:-1}" = 1 ] || return 0
  if gr_has_secret_value "$1"; then
    gr_deny "Blocked: the content for $2 contains what looks like a live credential (API key, token, private key or a database URL with a password). Never write secrets into files. Read it from an environment variable (process.env.X / os.environ['X']) and put a placeholder in .env.example."
  fi
}

# ---------------------------------------------------------------- shell
SAFE_CMDS="ls stat test [ [[ file touch echo printf wc dirname basename realpath readlink"

check_shell() {
  local cmd="$1" seg name tok toks lastarg w m exclude rec root f
  # 1) global token scan of the whole command
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    seg="${seg#@xargs }"
    set -f
    # shellcheck disable=SC2086
    set -- $seg
    set +f
    name="$1"; shift
    lastarg=""
    for w in "$@"; do lastarg="$w"; done

    # git: only some subcommands can leak
    if [ "$name" = git ]; then
      case "${1:-}" in
        check-ignore|ls-files|status|rm|commit|push|pull|fetch|switch|checkout|branch|stash|merge|rebase) continue ;;
        add)
          for w in "$@"; do
            if is_secret_path "$w"; then
              gr_deny "Blocked: git add $w would commit a secret file. Add it to .gitignore instead (echo '$w' >> .gitignore)."
            fi
          done
          continue
          ;;
      esac
    fi

    # environment dumps (optional)
    if [ "${GUARD_SECRETS_BLOCK_ENV_DUMP:-0}" = 1 ]; then
      case "$name" in
        env|printenv|set) [ "$#" = 0 ] && gr_deny "Blocked: $name prints every environment variable, including secrets. Check a single variable instead: [ -n \"\$VAR_NAME\" ] && echo set." ;;
        export|declare) case "${1:-}" in -p|-px|-x) gr_deny "Blocked: $name $1 prints every environment variable, including secrets." ;; esac ;;
      esac
    fi

    # recursive grep sweeps .env files into the output
    case "$name" in
      grep|egrep|fgrep|rg|ag|ack|rgrep)
        rec=0; exclude=0
        [ "$name" = rgrep ] && rec=1
        for w in "$@"; do
          case "$w" in
            -r|-R|--recursive|--dereference-recursive|-d|recurse) [ "$name" != rg ] && rec=1 ;;
            -[a-zA-Z]*) case "$name" in rg) ;; *) case "$w" in *r*|*R*) rec=1 ;; esac ;; esac ;;
          esac
          case "$name:$w" in
            rg:-uu|rg:-uuu|rg:--no-ignore|rg:--no-ignore-vcs|ag:-u|ag:--unrestricted|ag:--skip-vcs-ignores) rec=1 ;;
          esac
          case "$w" in --exclude=*env*|--exclude=*secret*|--glob=!*env*|-g!*env*|--exclude-from=*) exclude=1 ;; esac
        done
        if [ "$rec" = 1 ] && [ "$exclude" = 0 ]; then
          # search roots = arguments after the pattern that are folders (default: .)
          local roots="" npos=0 skipnext=0
          for w in "$@"; do
            if [ "$skipnext" = 1 ]; then skipnext=0; continue; fi
            case "$w" in
              -e|-f|--regexp|--file|-g|--glob|-t|--type|-m|--max-count|-A|-B|-C) skipnext=1; continue ;;
              -*) continue ;;
            esac
            npos=$((npos + 1))
            [ "$npos" = 1 ] && continue
            roots="$roots $w"
          done
          [ -n "$roots" ] || roots="."
          for root in $roots; do
            root="$(gr_abspath "$root")"
            [ -d "$root" ] || continue
            for f in "$root"/.env "$root"/.env.* "$root"/*.pem "$root"/*.key; do
              [ -e "$f" ] || continue
              if is_secret_path "$f"; then
                gr_deny "Blocked: recursive $name would also search secret files such as $(gr_relpath "$f"). Add --exclude='.env*' (grep) or use rg / git grep, which skip ignored files."
              fi
            done
          done
        fi
        ;;
    esac

    gr_word_in_list "$name" "$SAFE_CMDS" && continue

    # cp/mv TEMPLATE .env (creating a secret file from a template) is fine
    if [ "$name" = cp ] || [ "$name" = mv ]; then
      local others_secret=0
      for w in "$@"; do
        [ "$w" = "$lastarg" ] && continue
        case "$w" in -*) continue ;; esac
        is_secret_path "$w" && others_secret=1
      done
      if [ "$others_secret" = 0 ] && [ "$name" = cp ]; then continue; fi
    fi

    toks="$(printf '%s\n' "$name $*" | tr ' =,:<>@' '\n\n\n\n\n\n\n')"
    while IFS= read -r tok; do
      [ -n "$tok" ] || continue
      case "$tok" in -*) continue ;; esac
      tok="${tok#./}"
      if is_secret_path "$tok"; then
        gr_deny "Blocked: this command touches $tok. $(file_msg "$tok")"
      fi
      # globs: expand them where the command runs and check the matches
      case "$tok" in
        *'*'*|*'?'*|*'['*)
          for m in $(cd "$GR_CWD" 2>/dev/null && compgen -G "$tok" 2>/dev/null; cd "$GR_CWD" 2>/dev/null && compgen -G "$(gr__lower "$tok")" 2>/dev/null); do
            if is_secret_path "$m"; then
              gr_deny "Blocked: the pattern $tok matches the secret file $m. $(file_msg "$m")"
            fi
          done
          case "$(gr__lower "$tok")" in .env*|*/.env*|.en'?'*|.e'*'*|.e'?'*)
            gr_deny "Blocked: the pattern $tok can match .env files. $(file_msg ".env")" ;;
          esac
          ;;
      esac
    done <<TOKS
$toks
TOKS
  done <<SEGS
$(gr_split_commands "$cmd")
SEGS
}

# ---------------------------------------------------------------- dispatch
case "$GR_PLATFORM:$GR_EVENT:$GR_TOOL" in
  cursor:beforeShellExecution:*)
    CMD="$(gr_get .command)"; GR_DETAIL="$CMD"
    check_shell "$CMD"
    ;;
  cursor:beforeReadFile:*)
    FP="$(gr_get .file_path)"; GR_DETAIL="read $FP"
    if is_secret_path "$FP"; then gr_deny "Blocked: $(file_msg "$(gr_relpath "$(gr_abspath "$FP")")")"; fi
    # Cursor sends the file contents too: keep live credentials out of the model
    if [ "${GUARD_SECRETS_SCAN_CONTENT:-1}" = 1 ] && gr_has_secret_value "$(gr_get .content)"; then
      gr_deny "Blocked: $(gr_relpath "$(gr_abspath "$FP")") contains what looks like a live credential, so it was not sent to the model. Move the value to an environment variable / .env file, or ask the user to redact it."
    fi
    ;;
  *:*:Bash|*:*:exec_command|*:*:Shell)
    CMD="$(gr_get .tool_input.command)"; GR_DETAIL="$CMD"
    check_shell "$CMD"
    ;;
  *:*:apply_patch)
    PATCH="$(gr_get .tool_input.command)"; GR_DETAIL="apply_patch $(gr_patch_files "$PATCH" | tr '\n' ' ')"
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if is_secret_path "$f"; then gr_deny "Blocked: the patch edits $f. $(file_msg "$f")"; fi
    done <<EOF
$(gr_patch_files "$PATCH")
EOF
    check_content "$(gr_patch_added_lines "$PATCH")" "this patch"
    ;;
  *:*:Read|*:*:Edit|*:*:Write|*:*:MultiEdit|*:*:NotebookEdit)
    FP="$(gr_get .tool_input.file_path)"
    [ -n "$FP" ] || FP="$(gr_get .tool_input.notebook_path)"
    GR_DETAIL="$GR_TOOL $FP"
    if [ -n "$FP" ] && is_secret_path "$FP"; then
      gr_deny "Blocked: $(file_msg "$(gr_relpath "$(gr_abspath "$FP")")")"
    fi
    case "$GR_TOOL" in
      Write) check_content "$(gr_get .tool_input.content)" "$FP" ;;
      Edit) check_content "$(gr_get .tool_input.new_string)" "$FP" ;;
      MultiEdit) check_content "$(gr_get .tool_input.edits)" "$FP" ;;
      NotebookEdit) check_content "$(gr_get .tool_input.new_source)" "$FP" ;;
    esac
    ;;
  *:*:Grep|*:*:Glob)
    GP="$(gr_get .tool_input.path)"; GG="$(gr_get .tool_input.glob)"
    GR_DETAIL="$GR_TOOL path=$GP glob=$GG"
    if [ -n "$GP" ] && is_secret_path "$GP"; then gr_deny "Blocked: $(file_msg "$GP")"; fi
    if [ "$GR_TOOL" = Grep ] && [ -n "$GG" ]; then
      case "$(gr__lower "$GG")" in
        *.env*|*env.*|*.pem|*.key|*id_rsa*|*credentials*) gr_deny "Blocked: searching inside $GG would read secret files. Search source files instead." ;;
      esac
    fi
    ;;
  *)
    # MCP and other tools: check common path arguments
    for k in .tool_input.path .tool_input.file_path .tool_input.filename; do
      v="$(gr_get "$k")"
      if [ -n "$v" ] && is_secret_path "$v"; then GR_DETAIL="$GR_TOOL $v"; gr_deny "Blocked: $(file_msg "$v")"; fi
    done
    ;;
esac

gr_allow
