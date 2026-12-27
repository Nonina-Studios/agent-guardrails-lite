#!/usr/bin/env bash
# shellcheck disable=SC2034  # GR_DETAIL / GR_EVENT are read by lib/common.sh
# -----------------------------------------------------------------------------
# guard-git.sh - Hooks & Guardrails Pack (Noniná Studios) v1.0.0
#
# Keeps git history reviewable:
#   - no commits while on a protected branch (main, master by default)
#   - no pushes to a protected branch (explicit refspec, HEAD:main, --all,
#     or a plain "git push" while on it)
#   - no skipping git hooks: --no-verify, commit -n, HUSKY=0,
#     core.hooksPath tricks
#   - optional: no "gh pr merge" (leave merging to a human)
#
# Events:  Claude Code PreToolUse (Bash) | Codex PreToolUse (Bash)
#          Cursor beforeShellExecution
# Config:
#   GUARD_PROTECTED_BRANCHES   space-separated (default "main master")
#   GUARD_GIT_ALLOW_NO_VERIFY  1 = allow --no-verify (default 0)
#   GUARD_GIT_BLOCK_PR_MERGE   1 = block gh pr merge (default 0)
# -----------------------------------------------------------------------------
. "$(dirname "$0")/lib/common.sh"
gr_init guard-git

CMD="$(gr_get .tool_input.command)"
[ -n "$CMD" ] || CMD="$(gr_get .command)"
[ -n "$CMD" ] || gr_allow
case "$GR_TOOL" in ''|Bash|Shell|exec_command) ;; *) gr_allow ;; esac
GR_DETAIL="$CMD"
BRANCHES="${GUARD_PROTECTED_BRANCHES:-main master}"
FLAT="$(gr_flat_command "$CMD")"

if [ "${GUARD_GIT_ALLOW_NO_VERIFY:-0}" != 1 ]; then
  if printf '%s' "$FLAT" | grep -Eq '(^|[[:space:];&|])(HUSKY=0|HUSKY_SKIP_HOOKS=1|SKIP_SIMPLE_GIT_HOOKS=1|LEFTHOOK=0|PRE_COMMIT_ALLOW_NO_CONFIG=1|SKIP=[^[:space:]]+)[[:space:]]'; then
    gr_deny "Blocked: this disables the project's git hooks. Fix whatever the hook reports instead (run the linter/tests it runs), then commit normally."
  fi
  if printf '%s' "$FLAT" | grep -Eq 'core\.hooks[pP]ath'; then
    gr_deny "Blocked: changing core.hooksPath bypasses the project's git hooks. Leave git hook configuration to the user."
  fi
fi

current_branch() {
  # $1 = directory
  git -C "$1" symbolic-ref --short -q HEAD 2>/dev/null
}

is_protected() { gr_word_in_list "$1" "$BRANCHES"; }

check_git() {
  local dir="$GR_CWD" sub w branch target nonflag=0
  # global options
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -C) dir="$(gr_abspath "${2:-.}")"; shift; [ "$#" -gt 0 ] && shift ;;
      -c|--git-dir|--work-tree|--namespace) shift; [ "$#" -gt 0 ] && shift ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  sub="${1:-}"; [ "$#" -gt 0 ] && shift
  case "$sub" in
    commit)
      if [ "${GUARD_GIT_ALLOW_NO_VERIFY:-0}" != 1 ]; then
        for w in "$@"; do
          case "$w" in
            --no-verify) gr_deny "Blocked: git commit --no-verify skips the project's checks. Fix what the pre-commit hook reports, then commit without --no-verify." ;;
            -[a-zA-Z]*) case "$w" in -m*|-F*|-C*|-c*|-S*|-u*) ;; *n*) gr_deny "Blocked: git commit $w includes -n (--no-verify), which skips the project's checks. Fix what the hook reports and commit without it." ;; esac ;;
          esac
        done
      fi
      branch="$(current_branch "$dir")"
      if [ -n "$branch" ] && is_protected "$branch"; then
        gr_deny "Blocked: you are on '$branch', a protected branch. Create a working branch first: git switch -c <type>/<short-description> (for example git switch -c fix/login-redirect), then commit there."
      fi
      ;;
    push)
      branch="$(current_branch "$dir")"
      for w in "$@"; do
        case "$w" in
          --no-verify) [ "${GUARD_GIT_ALLOW_NO_VERIFY:-0}" != 1 ] && gr_deny "Blocked: git push --no-verify skips the project's pre-push checks. Fix what they report first." ;;
          --all|--mirror) gr_deny "Blocked: git push $w pushes every branch, including protected ones ($BRANCHES). Push your working branch only: git push -u origin HEAD." ;;
          -*) ;;
          *)
            nonflag=$((nonflag + 1))
            [ "$nonflag" = 1 ] && continue   # the remote name
            target="${w#+}"
            target="${target##*:}"
            target="${target#refs/heads/}"
            [ "$target" = HEAD ] && target="$branch"
            if is_protected "$target"; then
              gr_deny "Blocked: pushing to '$target' (protected). Push your branch and open a pull request: git push -u origin HEAD, then gh pr create."
            fi
            ;;
        esac
      done
      if [ "$nonflag" -le 1 ] && [ -n "$branch" ] && is_protected "$branch"; then
        gr_deny "Blocked: you are on '$branch' (protected), so this push would update it. Move your commits to a branch (git switch -c <name>) and push that branch instead."
      fi
      ;;
  esac
}

while IFS= read -r seg; do
  [ -n "$seg" ] || continue
  seg="${seg#@xargs }"
  set -f
  # shellcheck disable=SC2086
  set -- $seg
  set +f
  name="$1"; shift
  case "$name" in
    git) check_git "$@" ;;
    gh)
      if [ "${GUARD_GIT_BLOCK_PR_MERGE:-0}" = 1 ] && [ "${1:-}" = pr ] && [ "${2:-}" = merge ]; then
        gr_deny "Blocked: merging pull requests is left to a human in this project. Report that the PR is ready instead."
      fi
      ;;
  esac
done <<SEGS
$(gr_split_commands "$CMD")
SEGS

gr_allow
