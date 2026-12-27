#!/usr/bin/env bash
# shellcheck disable=SC2319,SC2164,SC2010,SC2016  # test style: [ cond ]; ok "label" $?
# -----------------------------------------------------------------------------
# agent-guardrails-lite - installer tests
# by Noniná Studios - https://noninastudios.com - v1.0.0
#
# Runs scripts/install.sh in throwaway repositories and checks: fresh install,
# merge into existing configs, idempotent re-run, dry-run, backups, uninstall
# restore, and that the installed hook commands really run the way each agent
# calls them.
# Usage: bash tests/test-install.sh [-v]     Needs: jq, git.
# -----------------------------------------------------------------------------
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
PACK="$(cd "$HERE/.." && pwd)"
INSTALL="$PACK/scripts/install.sh"
VERBOSE=0; [ "${1:-}" = -v ] && VERBOSE=1
command -v jq >/dev/null 2>&1 || { echo "jq is required for the installer tests" >&2; exit 1; }
for v in $(env | sed -n 's/^\(GUARD_[A-Z0-9_]*\)=.*/\1/p'); do unset "$v"; done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/guardrails-lite-install-test.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() {  # ok <label> <exit-code>
  if [ "$2" = 0 ]; then PASS=$((PASS+1)); [ "$VERBOSE" = 1 ] && echo "  ok   $1"
  else FAIL=$((FAIL+1)); echo "  FAIL $1"; fi
  return 0
}
newrepo() { rm -rf "$1"; mkdir -p "$1"; git -C "$1" init -q; git -C "$1" config user.email t@example.com; git -C "$1" config user.name t; }
snap() { (cd "$1" && find . -path ./.git -prune -o -type f -print | sort | while read -r f; do printf '%s %s\n' "$(cksum < "$f")" "$f"; done); }
inst() { bash "$INSTALL" "$@" > "$TMP/out.txt" 2>&1; }
alljson() { local f r=0; for f in "$@"; do [ -f "$f" ] || continue; jq -e 'type=="object"' "$f" >/dev/null 2>&1 || { echo "    bad JSON: $f"; r=1; }; done; return $r; }

echo "### installer"

# 0. shipped files
r=0; for f in "$PACK"/config/*.json; do jq -e . "$f" >/dev/null 2>&1 || { echo "    bad JSON: $f"; r=1; }; done
ok "config JSON files parse" $r
bash -n "$INSTALL"; ok "install.sh syntax" $?
r=0; for f in "$PACK"/hooks/*.sh "$PACK"/hooks/lib/common.sh; do bash -n "$f" || r=1; done; ok "hook scripts syntax" $r
bash "$INSTALL" --help | grep -q -- "--uninstall"; ok "--help prints usage" $?

# 1. dry run on a fresh repo changes nothing
R="$TMP/fresh"; newrepo "$R"
before="$(snap "$R")"
inst --target "$R" --dry-run; ok "dry-run exits 0" $?
[ "$(snap "$R")" = "$before" ] && [ ! -e "$R/.guardrails" ]; ok "dry-run on a fresh repo creates nothing" $?
grep -q "would create" "$TMP/out.txt"; ok "dry-run lists what it would create" $?

# 2. fresh install, all tools (the default)
inst --target "$R"; ok "fresh install exits 0" $?
for f in .guardrails/install-manifest.json .guardrails/.gitignore \
         .claude/settings.json .codex/hooks.json .cursor/hooks.json; do
  [ -f "$R/$f" ]; ok "fresh install created $f" $?
done
n="$(find "$R/.guardrails/hooks" -maxdepth 1 -name '*.sh' | wc -l | tr -d ' ')"; [ "$n" = 3 ]; ok "3 hooks copied (got $n)" $?
r=0; for f in "$R"/.guardrails/hooks/*.sh; do [ -x "$f" ] || r=1; done; ok "hooks are executable" $r
[ -f "$R/.guardrails/hooks/lib/common.sh" ]; ok "shared lib copied" $?
[ ! -e "$R/.guardrails/RULES.md" ]; ok "no RULES.md (that belongs to the full pack)" $?
alljson "$R/.claude/settings.json" "$R/.codex/hooks.json" "$R/.cursor/hooks.json" "$R/.guardrails/install-manifest.json"; ok "installed JSON parses" $?
[ "$(jq -r .product "$R/.guardrails/install-manifest.json")" = agent-guardrails-lite ]; ok "manifest names agent-guardrails-lite" $?
r=0
for cmd in $(jq -r '.. | objects | .command? // empty' "$R/.claude/settings.json" "$R/.codex/hooks.json" "$R/.cursor/hooks.json" | grep -o '\.guardrails/hooks/[a-z-]*\.sh' | sort -u); do
  [ -x "$R/$cmd" ] || { echo "    missing $cmd"; r=1; }
done
ok "every configured hook path exists" $r
c="$(jq '[.hooks.PreToolUse[] | .hooks[]] | length' "$R/.claude/settings.json")"; [ "$c" = 5 ]; ok "Claude Code: 5 hook entries (got $c)" $?

# 3. idempotent re-run
s1="$(snap "$R")"
inst --target "$R"; ok "re-run exits 0" $?
s2="$(snap "$R")"
[ "$s1" = "$s2" ]; ok "re-run changes no file" $?
! grep -q "updated" "$TMP/out.txt"; ok "re-run reports nothing updated" $?
c="$(jq '[.hooks[][] | .hooks[]?] | length' "$R/.claude/settings.json")"
inst --target "$R"
[ "$(jq '[.hooks[][] | .hooks[]?] | length' "$R/.claude/settings.json")" = "$c" ]; ok "no duplicate hook entries after 3 runs" $?

# 4. installed hooks run the way each agent calls them
PAY='{"session_id":"s","cwd":"'"$R"'","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm -rf ~"}}'
cmd="$(jq -r '.hooks.PreToolUse[] | select(.matcher=="Bash") | .hooks[0].command' "$R/.claude/settings.json")"
(cd "$R"; printf '%s' "$PAY" | CLAUDE_PROJECT_DIR="$R" sh -c "$cmd" >/dev/null 2>&1); [ $? = 2 ]
ok "Claude command string (\$CLAUDE_PROJECT_DIR) runs and blocks rm -rf ~" $?
mkdir -p "$R/sub/dir"
cmd="$(jq -r '.hooks.PreToolUse[] | select(.matcher=="^Bash$") | .hooks[0].command' "$R/.codex/hooks.json")"
(cd "$R/sub/dir"; printf '%s' "$PAY" | sed 's/"session_id"/"turn_id":"t","session_id"/' | sh -c "$cmd" >/dev/null 2>&1); [ $? = 2 ]
ok "Codex command string (git rev-parse) runs from a subfolder and blocks" $?
cmd="$(jq -r '.hooks.beforeShellExecution[0].command' "$R/.cursor/hooks.json")"
out="$(cd "$R"; printf '{"conversation_id":"c","hook_event_name":"beforeShellExecution","workspace_roots":["%s"],"command":"rm -rf ~","cwd":"%s"}' "$R" "$R" | sh -c "$cmd" 2>/dev/null)"
case "$out" in *'"permission":"deny"'*) r=0 ;; *) r=1 ;; esac
ok "Cursor relative command runs from the project root and denies" $r
out="$(cd "$R"; printf '{"conversation_id":"c","hook_event_name":"beforeShellExecution","workspace_roots":["%s"],"command":"npm test","cwd":"%s"}' "$R" "$R" | sh -c "$cmd" 2>/dev/null)"
case "$out" in *'"permission":"allow"'*) r=0 ;; *) r=1 ;; esac
ok "Cursor allow prints permission allow" $r
cmd="$(jq -r '.hooks.beforeReadFile[0].command' "$R/.cursor/hooks.json")"
out="$(cd "$R"; printf '{"conversation_id":"c","hook_event_name":"beforeReadFile","workspace_roots":["%s"],"file_path":"%s/.env","content":"API_KEY=dummy"}' "$R" "$R" | sh -c "$cmd" 2>/dev/null)"
case "$out" in *'"permission":"deny"'*) r=0 ;; *) r=1 ;; esac
ok "Cursor beforeReadFile denies .env" $r
printf 'API_KEY=dummy\n' > "$R/.env"
cmd="$(jq -r '.hooks.PreToolUse[] | select(.matcher=="Read|Grep") | .hooks[0].command' "$R/.claude/settings.json")"
(cd "$R"; printf '{"session_id":"s","cwd":"%s","hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"%s/.env"}}' "$R" "$R" | CLAUDE_PROJECT_DIR="$R" sh -c "$cmd" >/dev/null 2>&1); [ $? = 2 ]
ok "Claude Read hook blocks .env" $?
# installed copy reads .guardrails/guardrails.conf
printf 'GUARD_MODE=warn\n' > "$R/.guardrails/guardrails.conf"
(cd "$R"; printf '%s' "$PAY" | "$R/.guardrails/hooks/guard-destructive.sh" >/dev/null 2>&1); r=$?
rm -f "$R/.guardrails/guardrails.conf"
[ "$r" = 0 ]; ok "installed hooks read .guardrails/guardrails.conf (warn mode)" $?
[ -s "$R/.guardrails/logs/audit.jsonl" ]; ok "installed hooks write .guardrails/logs/audit.jsonl" $?
bash "$PACK/tests/run-tests.sh" --hooks-dir "$R/.guardrails/hooks" --backend jq > "$TMP/hooks.log" 2>&1
ok "hook suite passes against the installed copy" $?

# 5. uninstall of a fresh install removes everything it created
s_before_uninstall="$(snap "$R")"
inst --uninstall --target "$R" --dry-run
[ "$(snap "$R")" = "$s_before_uninstall" ]; ok "uninstall --dry-run changes nothing" $?
inst --uninstall --target "$R"; ok "uninstall exits 0" $?
[ ! -e "$R/.claude/settings.json" ] && [ ! -e "$R/.codex/hooks.json" ] && [ ! -e "$R/.cursor/hooks.json" ]; ok "uninstall deletes config files it created" $?
[ ! -e "$R/.guardrails/hooks" ] && [ ! -e "$R/.guardrails/install-manifest.json" ]; ok "uninstall removes hooks and manifest" $?
[ -d "$R/.guardrails/backups" ]; ok "uninstall keeps backups" $?
inst --uninstall --purge --target "$R"
[ ! -e "$R/.guardrails" ]; ok "--purge deletes .guardrails/" $?

# 6. merge into existing configs with other keys, then uninstall restores them
M="$TMP/merge"; newrepo "$M"; mkdir -p "$M/.claude" "$M/.codex" "$M/.cursor"
cat > "$M/.claude/settings.json" <<'JSON'
{
  "model": "opus",
  "env": { "FOO": "bar" },
  "permissions": {
    "allow": ["Bash(make *)", "Bash(npm test *)"],
    "deny": ["Read(**/.env)"],
    "defaultMode": "acceptEdits"
  },
  "hooks": {
    "PreToolUse": [
      { "matcher": "Bash", "hooks": [ { "type": "command", "command": "./scripts/my-own-hook.sh" } ] }
    ],
    "UserPromptSubmit": [
      { "hooks": [ { "type": "command", "command": "echo hi" } ] }
    ]
  },
  "statusLine": { "type": "command", "command": "echo status" }
}
JSON
cat > "$M/.codex/hooks.json" <<'JSON'
{ "hooks": { "Stop": [ { "hooks": [ { "type": "command", "command": "python3 my_stop.py" } ] } ] } }
JSON
cat > "$M/.cursor/hooks.json" <<'JSON'
{ "version": 1, "hooks": { "afterFileEdit": [ { "command": "./hooks/format.sh" } ], "beforeSubmitPrompt": [ { "command": "./hooks/audit.sh" } ] } }
JSON
cp "$M/.claude/settings.json" "$TMP/claude.orig"; cp "$M/.codex/hooks.json" "$TMP/codex.orig"; cp "$M/.cursor/hooks.json" "$TMP/cursor.orig"
before="$(snap "$M")"
inst --target "$M" --dry-run
[ "$(snap "$M")" = "$before" ]; ok "dry-run on existing configs changes nothing" $?
grep -q "would update" "$TMP/out.txt"; ok "dry-run shows a diff of the merge" $?
inst --target "$M"; ok "merge install exits 0" $?
alljson "$M/.claude/settings.json" "$M/.codex/hooks.json" "$M/.cursor/hooks.json"; ok "merged JSON parses" $?
S="$M/.claude/settings.json"
[ "$(jq -r .model "$S")" = opus ] && [ "$(jq -r .env.FOO "$S")" = bar ] && [ "$(jq -r .statusLine.command "$S")" = "echo status" ] && [ "$(jq -r .permissions.defaultMode "$S")" = acceptEdits ]
ok "merge keeps other Claude settings keys" $?
[ "$(jq -c .permissions.allow "$S")" = '["Bash(make *)","Bash(npm test *)"]' ] && [ "$(jq -c .permissions.deny "$S")" = '["Read(**/.env)"]' ]
ok "merge leaves permission rules untouched" $?
jq -e '.hooks.PreToolUse[] | select(.matcher=="Bash") | .hooks[] | select(.command=="./scripts/my-own-hook.sh")' "$S" >/dev/null
ok "merge keeps the user's own Claude hook" $?
jq -e '.hooks.UserPromptSubmit' "$S" >/dev/null; ok "merge keeps unrelated hook events" $?
jq -e '.hooks.Stop[0].hooks[0].command == "python3 my_stop.py"' "$M/.codex/hooks.json" >/dev/null; ok "merge keeps the user's own Codex hook" $?
jq -e '[.hooks.afterFileEdit[].command] | index("./hooks/format.sh")' "$M/.cursor/hooks.json" >/dev/null; ok "merge keeps the user's own Cursor hook" $?
ls "$M/.guardrails/backups/" | grep -q "claude_settings.json"; ok "changed settings.json was backed up" $?
[ "$(jq -S . "$M/.guardrails/backups/claude_settings.json."*.bak | head -c 100000)" = "$(jq -S . "$TMP/claude.orig")" ]
ok "backup holds the original settings.json" $?

inst --uninstall --target "$M"; ok "uninstall after merge exits 0" $?
[ "$(jq -S . "$M/.claude/settings.json")" = "$(jq -S . "$TMP/claude.orig")" ]; ok "uninstall restores Claude settings.json" $?
[ "$(jq -S . "$M/.codex/hooks.json")" = "$(jq -S . "$TMP/codex.orig")" ]; ok "uninstall restores Codex hooks.json" $?
[ "$(jq -S . "$M/.cursor/hooks.json")" = "$(jq -S . "$TMP/cursor.orig")" ]; ok "uninstall restores Cursor hooks.json" $?

# 7. --tool selects tools
X="$TMP/some"; newrepo "$X"
inst --tool claude,cursor --target "$X"; ok "--tool claude,cursor exits 0" $?
[ -f "$X/.claude/settings.json" ] && [ -f "$X/.cursor/hooks.json" ] && [ ! -e "$X/.codex" ]; ok "--tool claude,cursor leaves Codex alone" $?
inst --tool codex --target "$X"; ok "adding codex later exits 0" $?
[ -f "$X/.codex/hooks.json" ]; ok "codex added" $?
inst --uninstall --target "$X"
[ ! -e "$X/.claude/settings.json" ] && [ ! -e "$X/.cursor/hooks.json" ] && [ ! -e "$X/.codex/hooks.json" ]; ok "uninstall removes configs created for every tool" $?

# 8. bad input is refused without changes
B="$TMP/bad"; newrepo "$B"; mkdir -p "$B/.claude"; printf '{ broken' > "$B/.claude/settings.json"
inst --tool claude --target "$B"; r=$?
[ "$r" != 0 ] && [ "$(cat "$B/.claude/settings.json")" = "{ broken" ]; ok "invalid existing settings.json: refuses, leaves it untouched" $?
inst --tool vim --target "$B"; r=$?; [ "$r" != 0 ]; ok "unknown --tool is rejected" $?
inst --profile strict --target "$B"; r=$?; [ "$r" != 0 ]; ok "unknown option is rejected" $?
(cd "$PACK" && bash "$INSTALL" >/dev/null 2>&1); r=$?; [ "$r" != 0 ]; ok "refuses to install into the repo folder itself" $?

# 9. a full-pack install is left alone
F="$TMP/full"; newrepo "$F"; mkdir -p "$F/.guardrails/hooks"; printf '#!/bin/sh\n' > "$F/.guardrails/hooks/guard-protected-paths.sh"
before="$(snap "$F")"
inst --target "$F"; r=$?
[ "$r" != 0 ] && [ "$(snap "$F")" = "$before" ]; ok "refuses to install over the full Hooks & Guardrails Pack" $?
inst --uninstall --target "$F"; r=$?
[ "$r" != 0 ] && [ "$(snap "$F")" = "$before" ]; ok "refuses to uninstall a full-pack install" $?

printf '\n%d passed, %d failed (installer)\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
