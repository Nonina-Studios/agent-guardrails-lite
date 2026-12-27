#!/usr/bin/env bash
# shellcheck disable=SC2034  # GR_DETAIL / GR_EVENT are read by lib/common.sh
# -----------------------------------------------------------------------------
# guard-destructive.sh - Hooks & Guardrails Pack (Noniná Studios) v1.0.0
#
# Stops shell commands that destroy work or data before they run:
#   hard block  rm -rf on /, ~, $HOME, the project root or its parents, system
#               folders; find / -delete; mkfs; dd to a disk; fork bombs;
#               decode-and-execute (base64 -d | sh)
#   soft        git push --force, reset --hard, clean -f, checkout/restore .,
#               branch -D, stash drop/clear; DROP/TRUNCATE/DELETE without WHERE;
#               ORM resets (prisma migrate reset, db:drop...); curl | sh;
#               terraform destroy, kubectl delete, npm publish...;
#               rm -rf outside the project or on an unresolved $VARIABLE
#   "soft" asks the user (GUARD_SOFT_ACTION=ask) or blocks (=block).
#
# Events:  Claude Code PreToolUse (matcher Bash) | Codex PreToolUse (Bash)
#          Cursor beforeShellExecution
# Config (env or .guardrails/guardrails.conf):
#   GUARD_SOFT_ACTION      ask | block                       (default ask)
#   GUARD_RM_MODE          broad | allowlist                 (default broad)
#                          allowlist = recursive rm inside the project only for
#                          names in GUARD_RM_ALLOW
#   GUARD_RM_ALLOW         names rm -r may delete in allowlist mode
#   GUARD_RM_ALLOW_OUTSIDE absolute folders outside the project where rm -r is fine
#   GUARD_EXTRA_BLOCK_RE   extra ERE, matched on the flattened command -> block
#   GUARD_EXTRA_ASK_RE     extra ERE, matched on the flattened command -> soft
# -----------------------------------------------------------------------------
. "$(dirname "$0")/lib/common.sh"
gr_init guard-destructive

CMD="$(gr_get .tool_input.command)"
[ -n "$CMD" ] || CMD="$(gr_get .command)"          # Cursor beforeShellExecution
[ -n "$CMD" ] || gr_allow
case "$GR_TOOL" in ''|Bash|Shell|shell|exec_command|local_shell) ;; *) gr_allow ;; esac
GR_DETAIL="$CMD"

RM_ALLOW="${GUARD_RM_ALLOW:-node_modules dist build out .next .nuxt .svelte-kit .turbo .cache .parcel-cache coverage target __pycache__ .pytest_cache .mypy_cache .ruff_cache .venv venv tmp .tmp}"
RM_ALLOW_OUTSIDE="${GUARD_RM_ALLOW_OUTSIDE:-/tmp /private/tmp /var/tmp /var/folders ${TMPDIR:-/tmp}}"
SYSTEM_DIRS="/bin /boot /dev /etc /home /lib /lib32 /lib64 /opt /proc /root /run /sbin /srv /sys /usr /var /Users /System /Library /Applications /private /Volumes /nix /snap"

FLAT="$(gr_flat_command "$CMD")"
LOWER="$(gr__lower "$FLAT")"

hard() { gr_deny "Blocked: $1"; }
soft() { gr_ask "$1"; }

# ---------------------------------------------------------------- raw patterns
# fork bomb
if printf '%s' "$CMD" | grep -Eq ':[[:space:]]*\(\)[[:space:]]*\{[[:space:]]*:[[:space:]]*\|[[:space:]]*:[[:space:]]*&'; then
  hard "this is a fork bomb. Don't run it."
fi
# decode and execute hidden commands
if printf '%s' "$LOWER" | grep -Eq '(base64|base32|xxd|openssl[[:space:]]+(enc|base64))[^|]*(-d|--decode|-r)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|da|k)?sh([[:space:]]|$)'; then
  hard "decoding text and piping it into a shell hides what will run. Run the decoded command directly so it can be reviewed."
fi
if [ -n "${GUARD_EXTRA_BLOCK_RE:-}" ] && printf '%s' "$FLAT" | grep -Eq -- "$GUARD_EXTRA_BLOCK_RE"; then
  hard "this command matches a pattern this project blocks (GUARD_EXTRA_BLOCK_RE). Ask the user how to proceed."
fi
# disk-level destruction
if printf '%s' "$LOWER" | grep -Eq '(^|[[:space:]])(mkfs(\.[a-z0-9]+)?|mke2fs|wipefs|fdisk|sfdisk|parted)[[:space:]]'; then
  hard "formatting or repartitioning disks is never part of a coding task."
fi
if printf '%s' "$LOWER" | grep -Eq '(^|[[:space:]])dd[[:space:]].*of=/dev/(sd|hd|nvme|disk|rdisk|mmcblk|xvd|vd)'; then
  hard "writing raw data to a disk device destroys it."
fi
if printf '%s' "$LOWER" | grep -Eq '>[[:space:]]*/dev/(sd|hd|nvme|disk|rdisk|mmcblk|xvd|vd)[a-z0-9]*'; then
  hard "redirecting output onto a disk device destroys it."
fi
if printf '%s' "$LOWER" | grep -Eq 'diskutil[[:space:]]+(erase|zero|secureerase|reformat)|shred[[:space:]].*/dev/'; then
  hard "erasing disks is never part of a coding task."
fi
if printf '%s' "$LOWER" | grep -Eq '(chmod|chown|chgrp)[[:space:]]+(-[a-z]*r[a-z]*|--recursive)[[:space:]]+([^[:space:]]+[[:space:]]+)?(/|~|\$home)/?([[:space:]]|$)'; then
  hard "recursive permission or owner changes on / or your home folder break the system."
fi
# pipe a download into a shell
if printf '%s' "$LOWER" | grep -Eq '(curl|wget|fetch|iwr|invoke-webrequest)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(env[[:space:]]+)?(ba|z|da|k|fi)?sh([[:space:]]|$)|(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(python3?|node|perl|ruby)([[:space:]]|$)'; then
  soft "this pipes a downloaded script straight into an interpreter. Download it to a file first, show it to the user, and run it only if they agree."
fi
if [ -n "${GUARD_EXTRA_ASK_RE:-}" ] && printf '%s' "$FLAT" | grep -Eq -- "$GUARD_EXTRA_ASK_RE"; then
  soft "this command matches a pattern this project wants confirmed (GUARD_EXTRA_ASK_RE)."
fi

# ---------------------------------------------------------------- databases
DB_CLIENTS='(^|[[:space:]/])(psql|pg_ctl|mysql|mariadb|sqlite3|sqlcmd|mongosh|mongo|duckdb|clickhouse-client|clickhouse|cockroach|cqlsh|redis-cli|turso|wrangler[[:space:]]+d1|supabase|prisma|knex|sequelize|typeorm|drizzle-kit|rails|rake|bin/rails|manage\.py|artisan|flask|alembic|dbmate|goose|migrate)([[:space:]]|$)'
if printf '%s' "$LOWER" | grep -Eq "$DB_CLIENTS"; then
  if printf '%s' "$LOWER" | grep -Eq 'drop[[:space:]]+(table|database|schema|view|index|collection|keyspace|user|role)([[:space:]]|$)|truncate[[:space:]]+(table[[:space:]]+)?[a-z_"]|dropdatabase\(|\.drop\(\)|(^|[[:space:]])(flushall|flushdb)([[:space:]]|$)'; then
    soft "this drops or truncates database objects. Show the user the exact statement and the database it targets, and let them run it or confirm."
  fi
  if printf '%s' "$LOWER" | grep -Eq 'delete[[:space:]]+from[[:space:]]+[a-z0-9_."]+' && ! printf '%s' "$LOWER" | grep -Eq 'delete[[:space:]]+from[[:space:]]+[^;]*[[:space:]]where[[:space:]]'; then
    soft "DELETE without a WHERE clause removes every row. Add a WHERE clause or confirm with the user."
  fi
fi
if printf '%s' "$LOWER" | grep -Eq '(^|[[:space:]])dropdb([[:space:]]|$)|prisma[[:space:]]+migrate[[:space:]]+reset|prisma[[:space:]]+db[[:space:]]+push[^|;&]*(--force-reset|--accept-data-loss)|(rails|rake)[[:space:]]+db:(drop|reset|purge|schema:load)|manage\.py[[:space:]]+(flush|reset_db)|supabase[[:space:]]+db[[:space:]]+reset|artisan[[:space:]]+(migrate:fresh|migrate:reset|db:wipe)|sequelize[[:space:]]+db:drop|knex[[:space:]]+migrate:rollback[^|;&]*--all|drizzle-kit[[:space:]]+drop'; then
  soft "this resets or drops a database. If it is a local dev database the user may still have data they care about: ask first."
fi

# ---------------------------------------------------------------- infra / publishing
if printf '%s' "$LOWER" | grep -Eq '(^|[[:space:]])(terraform|tofu)[[:space:]]+(destroy|apply[^|;&]*-auto-approve)|(^|[[:space:]])kubectl[[:space:]]+(delete|drain|replace[[:space:]]+--force)|(^|[[:space:]])helm[[:space:]]+(uninstall|delete)|docker[[:space:]]+(system|volume|image|container)[[:space:]]+prune|docker[[:space:]]+volume[[:space:]]+rm|aws[[:space:]]+s3[[:space:]]+(rm[^|;&]*--recursive|rb)|gcloud[[:space:]].*[[:space:]]delete([[:space:]]|$)|gh[[:space:]]+(repo|release)[[:space:]]+delete|(^|[[:space:]])(npm|pnpm|yarn|bun)[[:space:]]+(publish|unpublish)|yarn[[:space:]]+npm[[:space:]]+publish|cargo[[:space:]]+publish|twine[[:space:]]+upload|gem[[:space:]]+push'; then
  soft "this changes shared infrastructure or publishes a package. These are hard to undo: ask the user."
fi

# ---------------------------------------------------------------- per command
classify_target() {
  # $1 raw target -> prints: ok | hard:<why> | soft:<why> | outside
  local t="$1" abs anc d
  # shellcheck disable=SC2088  # matching a literal ~ sent by the agent
  case "$t" in
    '$HOME'|'$HOME/'*|'~'|'~/'*|'$PWD'|'$PWD/'*) ;;
    '$'*) printf 'soft:%s is an unresolved shell variable; if it is empty this deletes from /' "${t%%/*}"; return ;;
  esac
  # a bare glob means "everything in this folder"
  case "$t" in
    '*'|'.*'|'./*'|'./.*') t="." ;;
    */'*'|*/'.*') t="${t%/*}"; [ -n "$t" ] || t="/" ;;
  esac
  abs="$(gr_abspath "$t")"
  [ -n "$abs" ] || abs="/"
  if [ "$abs" = "/" ]; then printf 'hard:it deletes the whole filesystem (/)'; return; fi
  if [ "$abs" = "$(gr_normpath "$HOME")" ]; then printf 'hard:it deletes your home folder'; return; fi
  # the project root or one of its parents
  anc="$GR_ROOT"
  while [ -n "$anc" ] && [ "$anc" != "/" ]; do
    if [ "$abs" = "$anc" ]; then printf 'hard:it deletes the project folder (%s) or a folder above it' "$abs"; return; fi
    anc="$(dirname "$anc")"
  done
  for d in $SYSTEM_DIRS; do
    if [ "$abs" = "$d" ]; then printf 'hard:it deletes the system folder %s' "$abs"; return; fi
  done
  if gr_inside_root "$abs"; then
    if [ "$abs" = "$GR_CWD" ] && [ "$GR_CWD" != "$GR_ROOT" ]; then
      printf 'soft:it deletes everything in %s' "$(gr_relpath "$abs")"; return
    fi
    printf 'ok'; return
  fi
  for d in $RM_ALLOW_OUTSIDE; do
    d="$(gr_normpath "$d")"
    case "$abs" in "$d"/*) printf 'ok'; return ;; esac
  done
  printf 'outside'
}

check_rm() {
  local recursive=0 endopts=0 w targets="" t verdict abs base n=0
  for w in "$@"; do
    if [ "$endopts" = 0 ]; then
      case "$w" in
        --) endopts=1; continue ;;
        --no-preserve-root) hard "rm --no-preserve-root is never needed in a project." ;;
        --recursive) recursive=1; continue ;;
        --*) continue ;;
        -*) case "$w" in *[rR]*) recursive=1 ;; esac; continue ;;
      esac
    fi
    targets="$targets $w"
  done
  set -f
  for t in $targets; do
    n=$((n + 1))
    verdict="$(classify_target "$t")"
    case "$verdict" in
      hard:*) set +f; hard "rm $t: ${verdict#hard:}. Delete specific paths inside the project instead (for example rm -rf ./dist)." ;;
      soft:*) set +f; soft "rm $t: ${verdict#soft:}. Use an explicit path inside the project." ;;
      outside) set +f; soft "rm $t is outside the project ($GR_ROOT). Ask the user before deleting files elsewhere on the machine." ;;
      ok)
        if [ "$recursive" = 1 ] && [ "${GUARD_RM_MODE:-broad}" = allowlist ]; then
          abs="$(gr_abspath "$t")"
          base="${abs##*/}"
          if gr_inside_root "$abs" && ! gr_word_in_list "$base" "$RM_ALLOW"; then
            set +f
            soft "recursive rm of $t is outside the allowlist (GUARD_RM_ALLOW: $RM_ALLOW). Delete specific files, or ask the user."
          fi
        fi
        ;;
    esac
  done
  set +f
  if [ "$n" = 0 ] && [ "$recursive" = 1 ] && [ "$FROM_XARGS" = 1 ]; then
    soft "xargs rm -r deletes paths that are not visible in the command. List the paths first and delete them explicitly."
  fi
}

check_find() {
  local roots="" w seen_expr=0 deletes=0 filtered=0 t verdict
  for w in "$@"; do
    if [ "$seen_expr" = 0 ]; then
      case "$w" in
        -H|-L|-P|-E|-X|-s|-x|-d) continue ;;
        -*|'!') seen_expr=1 ;;
        *) roots="$roots $w"; continue ;;
      esac
    fi
    case "$w" in
      -delete) deletes=1 ;;
      -exec|-execdir|-ok|-okdir) deletes=2 ;;
      rm|unlink|shred) [ "$deletes" = 2 ] && deletes=1 ;;
      -name|-iname|-path|-ipath|-regex|-iregex|-type|-mtime|-mmin|-newer|-size|-empty|-user|-perm|-wholename) filtered=1 ;;
    esac
  done
  [ "$deletes" = 1 ] || return 0
  [ -n "$roots" ] || roots="."
  set -f
  for t in $roots; do
    # a filtered find (-name/-path/-type...) inside the project only deletes matches
    if [ "$filtered" = 1 ] && gr_inside_root "$(gr_abspath "$t")"; then continue; fi
    verdict="$(classify_target "$t")"
    case "$verdict" in
      hard:*) set +f; hard "find $t ... -delete: ${verdict#hard:}. Narrow the search to a folder inside the project." ;;
      soft:*) set +f; soft "find $t ... -delete: ${verdict#soft:}." ;;
      outside) set +f; soft "find ... -delete on $t is outside the project. Ask the user first." ;;
      ok)
        if [ "$filtered" = 0 ]; then
          set +f; soft "find $t -delete without -name/-path/-type filters deletes everything under $t. Add a filter."
        fi
        ;;
    esac
  done
  set +f
}

git_subcommand() {
  # prints "<sub> <args...>" skipping git global options
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -C|-c|--git-dir|--work-tree|--namespace|--exec-path) shift; [ "$#" -gt 0 ] && shift ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  printf '%s' "$*"
}

check_git() {
  local line sub w
  line="$(git_subcommand "$@")"
  set -f
  # shellcheck disable=SC2086
  set -- $line
  set +f
  sub="${1:-}"; [ "$#" -gt 0 ] && shift
  case "$sub" in
    push)
      for w in "$@"; do
        case "$w" in
          --force|--force-with-lease|--force-with-lease=*|--force-if-includes|--mirror|--delete|--prune)
            soft "git push $w rewrites or deletes history on the remote. Push normally, or ask the user to force-push." ;;
          -[a-zA-Z]*) case "$w" in *f*|*d*) soft "git push $w forces or deletes on the remote. Push normally, or ask the user." ;; esac ;;
          +*|:*) soft "git push $w force-pushes or deletes a remote branch. Ask the user." ;;
        esac
      done
      ;;
    reset)
      for w in "$@"; do
        case "$w" in --hard|--merge) soft "git reset $w throws away uncommitted work. Use git stash, or git reset --soft, or ask the user." ;; esac
      done
      ;;
    clean)
      for w in "$@"; do
        case "$w" in
          --force) soft "git clean --force deletes untracked files (including .env and local data). Run git clean -n first and show the list." ;;
          -[a-zA-Z]*) case "$w" in *n*) ;; *f*) soft "git clean $w deletes untracked files (including .env and local data). Run git clean -n first and show the list." ;; esac ;;
        esac
      done
      ;;
    checkout|restore)
      for w in "$@"; do
        case "$w" in
          .|./|:/|'*'|-f|--force|--worktree) soft "git $sub $w discards uncommitted changes in many files. Restore specific files, or stash first." ;;
        esac
      done
      ;;
    switch)
      for w in "$@"; do
        case "$w" in -f|--force|--discard-changes) soft "git switch $w discards uncommitted changes. Commit or stash first." ;; esac
      done
      ;;
    branch)
      for w in "$@"; do
        case "$w" in -D|--delete|-d) soft "git branch $w deletes a branch. Ask the user before deleting branches." ;; esac
      done
      ;;
    stash)
      case "${1:-}" in drop|clear) soft "git stash $1 deletes stashed work permanently. Ask the user." ;; esac
      ;;
    filter-branch|filter-repo|replace)
      soft "git $sub rewrites repository history. Ask the user."
      ;;
    reflog)
      case "${1:-}" in expire|delete) soft "git reflog $1 removes the safety net for lost commits. Ask the user." ;; esac
      ;;
    gc)
      for w in "$@"; do case "$w" in --prune=now|--prune=all) soft "git gc $w permanently removes unreachable commits. Ask the user." ;; esac; done
      ;;
    update-ref)
      case "${1:-}" in -d) soft "git update-ref -d deletes a ref. Ask the user." ;; esac
      ;;
  esac
}

SEGMENTS="$(gr_split_commands "$CMD")"
while IFS= read -r seg; do
  [ -n "$seg" ] || continue
  FROM_XARGS=0
  case "$seg" in '@xargs '*) FROM_XARGS=1; seg="${seg#@xargs }" ;; esac
  set -f
  # shellcheck disable=SC2086
  set -- $seg
  set +f
  name="$1"; shift
  case "$name" in
    rm|rmdir|unlink) [ "$name" = rm ] && check_rm "$@" ;;
    find) check_find "$@" ;;
    git) check_git "$@" ;;
    '$'*)
      # a variable used as the command name: check its arguments as if it were rm
      for w in "$@"; do
        case "$w" in -[a-zA-Z]*[rR]*|--recursive) check_rm "$@"; break ;; esac
      done
      ;;
  esac
done <<EOF
$SEGMENTS
EOF

gr_allow
