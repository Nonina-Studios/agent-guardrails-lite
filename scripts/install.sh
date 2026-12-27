#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# install.sh - agent-guardrails-lite (Noniná Studios) v1.0.0
# Trimmed from the installer of the Hooks & Guardrails Pack.
#
# Installs the hooks into a repository and wires them into Claude Code, Codex
# and/or Cursor by MERGING into existing config files (your own hooks, permission
# rules and other keys are kept). Safe to re-run: it replaces only its own
# entries. Every file it changes is backed up to .guardrails/backups/ first.
#
# Usage (from your repository root):
#   bash /path/to/agent-guardrails-lite/scripts/install.sh [options]
#
# Options:
#   --tool LIST      claude, codex, cursor or all (comma-separated)  [all]
#   --target DIR     repository to install into                      [current dir]
#   --dry-run        show what would change, change nothing
#   --uninstall      remove the hooks and the config entries it added
#   --purge          with --uninstall: also delete .guardrails/ (config, logs, backups)
#   -h, --help       this help
#
# Needs: bash 3.2+, jq.
# -----------------------------------------------------------------------------
set -euo pipefail

PACK_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS="all"
TARGET="$PWD"
DRY=0
UNINSTALL=0
PURGE=0

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tool|--tools) TOOLS="${2:?--tool needs a value}"; shift 2 ;;
    --tool=*) TOOLS="${1#*=}"; shift ;;
    --target) TARGET="${2:?--target needs a value}"; shift 2 ;;
    --target=*) TARGET="${1#*=}"; shift ;;
    --dry-run|-n) DRY=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --purge) PURGE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "jq is required (macOS: brew install jq, Debian/Ubuntu: sudo apt install jq)."
[ -d "$TARGET" ] || die "target folder not found: $TARGET"
TARGET="$(cd "$TARGET" && pwd)"
[ "$TOOLS" = all ] && TOOLS="claude,codex,cursor"
DO_CLAUDE=0; DO_CODEX=0; DO_CURSOR=0
for t in $(printf '%s' "$TOOLS" | tr ',' ' '); do
  case "$t" in
    claude|claude-code) DO_CLAUDE=1 ;;
    codex) DO_CODEX=1 ;;
    cursor) DO_CURSOR=1 ;;
    *) die "unknown tool: $t (use claude, codex, cursor or all)" ;;
  esac
done
if [ "$TARGET" = "$PACK_DIR" ]; then die "run this from your project, not from inside the pack folder (or pass --target)."; fi

G="$TARGET/.guardrails"

# The paid Hooks & Guardrails Pack uses the same .guardrails/ folder. Don't mix the two.
if [ -f "$G/hooks/guard-protected-paths.sh" ] || [ -f "$G/hooks/session-rules.sh" ]; then
  die "the full Hooks & Guardrails Pack seems to be installed in $TARGET. Uninstall it first (its scripts/install.sh --uninstall), then run this installer."
fi
MANIFEST="$G/install-manifest.json"
STAMP="$(date +%Y%m%d-%H%M%S)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/guardrails-install.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
CHANGES=0

if [ -f "$MANIFEST" ]; then
  jq -e . "$MANIFEST" >/dev/null 2>&1 || die "$MANIFEST is not valid JSON; fix or delete it."
  cp "$MANIFEST" "$WORK/manifest.json"
else
  printf '{"version":"1.0.0","product":"agent-guardrails-lite","files":{}}\n' > "$WORK/manifest.json"
fi

# ------------------------------------------------------------------ helpers
backup() {
  # backup <file>
  local f="$1" rel name
  [ -f "$f" ] || return 0
  rel="${f#"$TARGET"/}"
  name="$(printf '%s' "$rel" | sed 's#^\.##; s#/\.#/#g' | tr '/' '_')"   # .claude/settings.json -> claude_settings.json
  mkdir -p "$G/backups"
  cp -p "$f" "$G/backups/$name.$STAMP.bak"
}

# put_file <new content file> <dest>  (JSON files are compared semantically)
put_file() {
  local src="$1" dest="$2" rel
  rel="${dest#"$TARGET"/}"
  if [ -f "$dest" ]; then
    if cmp -s "$src" "$dest"; then say "  = $rel (unchanged)"; return 0; fi
    case "$dest" in
      *.json) if [ "$(jq -S . "$src")" = "$(jq -S . "$dest" 2>/dev/null)" ]; then say "  = $rel (unchanged)"; return 0; fi ;;
    esac
    if [ "$DRY" = 1 ]; then
      say "  ~ $rel (would update)"
      diff -u "$dest" "$src" | sed 's/^/      /' | head -n 80 || true
    else
      backup "$dest"
      cp "$src" "$dest"
      say "  ~ $rel (updated; backup in .guardrails/backups/)"
    fi
  else
    if [ "$DRY" = 1 ]; then
      say "  + $rel (would create)"
    else
      mkdir -p "$(dirname "$dest")"
      cp "$src" "$dest"
      say "  + $rel (created)"
    fi
  fi
  CHANGES=$((CHANGES + 1))
}

remove_file() {
  local dest="$1" rel="${1#"$TARGET"/}"
  [ -f "$dest" ] || return 0
  if [ "$DRY" = 1 ]; then say "  - $rel (would delete)"; else backup "$dest"; rm -f "$dest"; say "  - $rel (deleted; backup in .guardrails/backups/)"; fi
  CHANGES=$((CHANGES + 1))
}

# jq library shared by all merges
JQLIB='
def ours: ((.command // "") | tostring | test("\\.guardrails/hooks/"));
def strip_grouped:
  if (.hooks | type) == "object" then
    .hooks |= (with_entries(.value |= ((if type == "array" then . else [] end)
        | map(if (.hooks | type) == "array" then .hooks |= map(select(ours | not)) else . end)
        | map(select((.hooks | type) != "array" or (.hooks | length) > 0))))
      | with_entries(select(.value | length > 0)))
  else . end;
def strip_flat:
  if (.hooks | type) == "object" then
    .hooks |= (with_entries(.value |= ((if type == "array" then . else [] end) | map(select(ours | not))))
      | with_entries(select(.value | length > 0)))
  else . end;
def add_hooks($p):
  .hooks = (reduce ($p.hooks | to_entries[]) as $e ((.hooks // {}); .[$e.key] = ((.[$e.key] // []) + $e.value)));
'

# json_or_empty <file> -> prints the file, or {} if missing
json_or_empty() {
  if [ -f "$1" ]; then
    jq -e 'type == "object"' "$1" >/dev/null 2>&1 || die "$1 is not a JSON object. Fix it first (nothing was changed)."
    cat "$1"
  else
    printf '{}'
  fi
}

# ------------------------------------------------------------------ merges
# merge_grouped <key> <dest> <preset>   (Claude settings.json, Codex hooks.json)
merge_grouped() {
  local key="$1" dest="$2" preset="$3" existed=false
  [ -f "$dest" ] && existed=true
  json_or_empty "$dest" > "$WORK/cur.json"
  # record what this install adds (first install wins for created_file / created paths)
  jq --arg k "$key" --argjson existed "$existed" --slurpfile cur "$WORK/cur.json" --slurpfile p "$preset" '
    ($cur[0]) as $c | ($p[0]) as $p
    | .files[$k] = (.files[$k] // {created_file: ($existed | not), created: [], added: {}, scalars: []})
    | .files[$k].created += ([ (if ($c.hooks == null) then "hooks" else empty end),
                               (if ($p.permissions != null and $c.permissions == null) then "permissions" else empty end),
                               ( ["allow","ask","deny"][] as $r
                                 | select(($p.permissions[$r] // null) != null and ($c.permissions[$r] // null) == null)
                                 | "permissions." + $r ) ] - .files[$k].created)
    | .files[$k].added = (reduce ("allow","ask","deny") as $r (.files[$k].added;
          .[$r] = (((.[$r] // []) + ((($p.permissions[$r] // []) - ($c.permissions[$r] // [])))) | unique)))
    | .files[$k].scalars += ([ (if ($p["$schema"] != null and $c["$schema"] == null) then "$schema" else empty end),
                               (if ($p.description != null and $c.description == null) then "description" else empty end),
                               (if ($p.permissions.disableBypassPermissionsMode != null and $c.permissions.disableBypassPermissionsMode == null) then "permissions.disableBypassPermissionsMode" else empty end)
                             ] - .files[$k].scalars)
  ' "$WORK/manifest.json" > "$WORK/manifest.next" && mv "$WORK/manifest.next" "$WORK/manifest.json"

  jq --slurpfile p "$preset" "$JQLIB"'
    ($p[0]) as $p
    | strip_grouped
    | add_hooks($p)
    | (if $p["$schema"] != null and .["$schema"] == null then . = ({"$schema": $p["$schema"]} + .) else . end)
    | (if $p.description != null and .description == null then . = ({description: $p.description} + .) else . end)
    | (if $p.permissions != null then
         .permissions = (reduce ("allow","ask","deny") as $r ((.permissions // {});
             if ($p.permissions[$r] // null) == null then .
             else .[$r] = ((.[$r] // []) + ($p.permissions[$r] - (.[$r] // []))) end))
         | (if $p.permissions.disableBypassPermissionsMode != null and .permissions.disableBypassPermissionsMode == null
            then .permissions.disableBypassPermissionsMode = $p.permissions.disableBypassPermissionsMode else . end)
       else . end)
  ' "$WORK/cur.json" > "$WORK/new.json"
  put_file "$WORK/new.json" "$dest"
}

merge_cursor() {
  local key="$1" dest="$2" preset="$3" existed=false
  [ -f "$dest" ] && existed=true
  json_or_empty "$dest" > "$WORK/cur.json"
  jq --arg k "$key" --argjson existed "$existed" --slurpfile cur "$WORK/cur.json" '
    ($cur[0]) as $c
    | .files[$k] = (.files[$k] // {created_file: ($existed | not), created: [], added: {}, scalars: []})
    | .files[$k].created += ([ (if $c.hooks == null then "hooks" else empty end) ] - .files[$k].created)
    | .files[$k].scalars += ([ (if $c.version == null then "version" else empty end) ] - .files[$k].scalars)
  ' "$WORK/manifest.json" > "$WORK/manifest.next" && mv "$WORK/manifest.next" "$WORK/manifest.json"
  jq --slurpfile p "$preset" "$JQLIB"'
    ($p[0]) as $p | strip_flat | add_hooks($p) | .version = (.version // $p.version)
    | ({version: .version} + .)
  ' "$WORK/cur.json" > "$WORK/new.json"
  put_file "$WORK/new.json" "$dest"
}

# unmerge <key> <dest> grouped|flat
unmerge() {
  local key="$1" dest="$2" kind="$3"
  [ -f "$dest" ] || { say "  = $key (not present)"; return 0; }
  json_or_empty "$dest" > "$WORK/cur.json"
  jq --arg k "$key" --arg kind "$kind" --slurpfile m "$WORK/manifest.json" "$JQLIB"'
    ($m[0].files[$k] // {created_file: false, created: [], added: {}, scalars: []}) as $f
    | (if $kind == "flat" then strip_flat else strip_grouped end)
    | (if (.permissions | type) == "object" then
         .permissions = (reduce ("allow","ask","deny") as $r (.permissions;
             if (.[$r] | type) == "array" then .[$r] = (.[$r] - ($f.added[$r] // [])) else . end))
       else . end)
    | reduce ($f.scalars[]) as $s (.;
        if $s == "permissions.disableBypassPermissionsMode" then (if .permissions then del(.permissions.disableBypassPermissionsMode) else . end)
        else del(.[$s]) end)
    | reduce ($f.created | sort_by(length) | reverse[]) as $c (.;
        ($c | split(".")) as $path
        | if (getpath($path) | (type == "object" or type == "array") and length == 0) then delpaths([$path]) else . end)
  ' "$WORK/cur.json" > "$WORK/new.json"
  if [ "$(jq -r --arg k "$key" '.files[$k].created_file // false' "$WORK/manifest.json")" = true ] && [ "$(jq -c . "$WORK/new.json")" = "{}" ]; then
    remove_file "$dest"
  else
    put_file "$WORK/new.json" "$dest"
  fi
}

# ------------------------------------------------------------------ uninstall
if [ "$UNINSTALL" = 1 ]; then
  say "agent-guardrails-lite: uninstalling from $TARGET$( [ "$DRY" = 1 ] && printf ' (dry run)')"
  # uninstall from every tool the manifest knows about (or the ones asked for)
  unmerge ".claude/settings.json" "$TARGET/.claude/settings.json" grouped
  unmerge ".codex/hooks.json" "$TARGET/.codex/hooks.json" grouped
  unmerge ".cursor/hooks.json" "$TARGET/.cursor/hooks.json" flat
  if [ -d "$G" ]; then
    if [ "$PURGE" = 1 ]; then
      if [ "$DRY" = 1 ]; then say "  - .guardrails/ (would delete everything)"; else rm -rf "$G"; say "  - .guardrails/ (deleted)"; fi
    else
      if [ "$DRY" = 1 ]; then
        say "  - .guardrails/hooks/ and install-manifest.json (would delete)"
      else
        rm -rf "$G/hooks" "$MANIFEST" "$G/state"
        say "  - .guardrails/hooks/ (deleted)"
        say "  Kept: .guardrails/guardrails.conf (if you wrote one), logs/, backups/ (use --purge to delete them)."
      fi
    fi
  fi
  # folders this install created and that are now empty
  if [ "$DRY" = 0 ]; then
    for d in .claude .codex .cursor; do
      if [ -d "$TARGET/$d" ] && [ -z "$(ls -A "$TARGET/$d")" ]; then rmdir "$TARGET/$d"; fi
    done
  fi
  [ "$DRY" = 1 ] && say "Dry run: nothing was changed."
  exit 0
fi

# ------------------------------------------------------------------ install
say "agent-guardrails-lite v1.0.0: installing into $TARGET (tools: $TOOLS)$( [ "$DRY" = 1 ] && printf ' (dry run)')"

# 1. hook scripts
if [ "$DRY" = 1 ]; then
  n=0; for f in "$PACK_DIR"/hooks/*.sh; do [ -f "$f" ] && n=$((n + 1)); done
  say "  + .guardrails/hooks/ ($n hooks + lib) (would copy)"
else
  mkdir -p "$G"
  rm -rf "$G/hooks"
  cp -R "$PACK_DIR/hooks" "$G/hooks"
  chmod +x "$G"/hooks/*.sh
  say "  + .guardrails/hooks/ (copied, executable)"
  if [ ! -f "$G/.gitignore" ]; then printf 'logs/\nstate/\nbackups/\n' > "$G/.gitignore"; fi
fi

# 2. tool configs
if [ "$DO_CLAUDE" = 1 ]; then
  merge_grouped ".claude/settings.json" "$TARGET/.claude/settings.json" "$PACK_DIR/config/claude-code.json"
fi
if [ "$DO_CODEX" = 1 ]; then
  merge_grouped ".codex/hooks.json" "$TARGET/.codex/hooks.json" "$PACK_DIR/config/codex.json"
fi
if [ "$DO_CURSOR" = 1 ]; then
  merge_cursor ".cursor/hooks.json" "$TARGET/.cursor/hooks.json" "$PACK_DIR/config/cursor.json"
fi

if [ "$DRY" = 1 ]; then
  say "Dry run: nothing was changed."
  exit 0
fi
cp "$WORK/manifest.json" "$MANIFEST"

say ""
say "Done. Next steps:"
[ "$DO_CLAUDE" = 1 ] && say "  Claude Code: restart the session (or open /hooks) and check the hooks are listed."
[ "$DO_CODEX" = 1 ] && say "  Codex: the project must be trusted; open /hooks, review and trust the new hooks."
[ "$DO_CURSOR" = 1 ] && say "  Cursor: hooks reload on save; check Customize > Hooks and the Hooks output channel."
command -v jq >/dev/null 2>&1 || say "  Note: hooks need jq or python3 at runtime."
say "  Optional: create .guardrails/guardrails.conf to change settings (see README)."
say "  Undo: bash $PACK_DIR/scripts/install.sh --uninstall --target $TARGET"
