#!/usr/bin/env bash
# verify-working-tree — SessionStart hook
# Injects a deterministic snapshot of repo state into the session so Claude
# starts from facts, not from a possibly-stale vault note. Replaces the
# advisory "check git status / pick the next migration number" prose.
#
# Wire in .claude/settings.json:
#   "hooks": {
#     "SessionStart": [
#       { "hooks": [ { "type": "command",
#                      "command": "bash .claude/hooks/verify-working-tree.sh" } ] } ]
#   }
#
# Contract (verified against code.claude.com/docs/en/hooks):
#   - SessionStart stdout is added to the session as context Claude can see.
#   - Exit 0. Never block a session start; on error, emit a note and exit 0.
#
# Config (override via env in settings.json command if your layout differs):
#   MIGRATIONS_DIR  default: supabase/migrations
#   MIGRATION_GLOB  default: *.sql
#   MIGRATION_STYLE default: auto  (auto|seq|timestamp)
#     seq       -> zero-padded counter, e.g. 019  (matches 001..018 layout)
#     timestamp -> YYYYMMDDHHMMSS
set -uo pipefail

MIGRATIONS_DIR="${MIGRATIONS_DIR:-supabase/migrations}"
MIGRATION_GLOB="${MIGRATION_GLOB:-*.sql}"
MIGRATION_STYLE="${MIGRATION_STYLE:-auto}"

emit() { printf '%s\n' "$1"; }

# Never let this hook break a session.
trap 'emit "## Working-tree check\n(hook error — proceeding without snapshot)"; exit 0' ERR

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  emit "## Working-tree check"
  emit "Not inside a git repository (cwd: $(pwd)). Skipping git/migration snapshot."
  exit 0
fi

branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
ahead_behind="$(git rev-list --left-right --count '@{upstream}...HEAD' 2>/dev/null || echo '')"
behind=""; ahead=""
if [ -n "$ahead_behind" ]; then
  behind="$(printf '%s' "$ahead_behind" | awk '{print $1}')"
  ahead="$(printf '%s'  "$ahead_behind" | awk '{print $2}')"
fi
dirty_count="$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
last_commit="$(git log -1 --pretty='%h %s (%cr)' 2>/dev/null || echo 'none')"

emit "## Working-tree check ($(date -u '+%Y-%m-%d %H:%M UTC'))"
emit ""
emit "- Branch: \`$branch\`"
if [ -n "$ahead$behind" ]; then
  emit "- vs upstream: ahead $ahead, behind $behind"
fi
emit "- Last commit: $last_commit"

if [ "$dirty_count" = "0" ]; then
  emit "- Working tree: clean"
else
  emit "- Working tree: **$dirty_count uncommitted change(s)** —"
  git status --porcelain 2>/dev/null | sed 's/^/    /'
  emit ""
  emit "  > Uncommitted work exists. Review before starting; don't assume a clean slate."
fi

# Warn if there are stale clones risk: behind upstream
if [ -n "$behind" ] && [ "$behind" != "0" ]; then
  emit ""
  emit "  > **Behind upstream by $behind commit(s).** Pull/reset before pushing to avoid"
  emit "  > re-introducing rewritten history. Run: \`git fetch && git reset --hard @{upstream}\`"
fi

# ---- next migration number ---------------------------------------------------
emit ""
emit "### Next migration"
if [ ! -d "$MIGRATIONS_DIR" ]; then
  emit "- No \`$MIGRATIONS_DIR/\` in this repo — skipping."
  exit 0
fi

# newest existing migration by filename sort
latest="$(ls -1 "$MIGRATIONS_DIR"/$MIGRATION_GLOB 2>/dev/null | sort | tail -1)"
if [ -z "$latest" ]; then
  emit "- \`$MIGRATIONS_DIR/\` is empty."
  case "$MIGRATION_STYLE" in
    timestamp) emit "- Suggested next: \`$(date -u '+%Y%m%d%H%M%S')_<name>.sql\`" ;;
    *)         emit "- Suggested next: \`0001_<name>.sql\`" ;;
  esac
  exit 0
fi

latest_base="$(basename "$latest")"
emit "- Highest committed: \`$latest_base\`"

# detect style if auto
style="$MIGRATION_STYLE"
if [ "$style" = "auto" ]; then
  if printf '%s' "$latest_base" | grep -qE '^[0-9]{14}_'; then style="timestamp"
  elif printf '%s' "$latest_base" | grep -qE '^[0-9]+_';  then style="seq"
  else style="seq"; fi
fi

case "$style" in
  timestamp)
    emit "- Suggested next: \`$(date -u '+%Y%m%d%H%M%S')_<name>.sql\`"
    ;;
  seq)
    num="$(printf '%s' "$latest_base" | grep -oE '^[0-9]+')"
    width="${#num}"
    next=$(( 10#$num + 1 ))
    printf -v padded "%0${width}d" "$next"
    emit "- Suggested next: \`${padded}_<name>.sql\`"
    emit "- (computed from the filesystem — do not trust a number cached in notes)"
    ;;
esac
exit 0
