#!/usr/bin/env bash
# block-secrets — PreToolUse hook
# Blocks (exit 2) any Write/Edit/MultiEdit whose content contains a secret,
# and any Bash `git commit` whose staged diff contains a secret.
#
# Wire in .claude/settings.json:
#   "hooks": {
#     "PreToolUse": [
#       { "matcher": "Write|Edit|MultiEdit|Bash",
#         "hooks": [ { "type": "command",
#                      "command": "bash .claude/hooks/block-secrets.sh" } ] } ]
#   }
#
# Contract (verified against code.claude.com/docs/en/hooks):
#   - stdin: JSON {tool_name, tool_input:{...}}
#   - exit 2 = BLOCK, stderr is fed back to Claude. (exit 1 does NOT block.)
#   - exit 0 = allow.
set -euo pipefail

INPUT="$(cat)"
tool="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty')"

# ---- secret patterns (extended regex) ----------------------------------------
# Structured-prefix tokens. Kept in sync with the vault scrub rules.
read -r -d '' PATTERNS <<'EOF' || true
ghp_[A-Za-z0-9]{36}
github_pat_[A-Za-z0-9_]{50,}
gho_[A-Za-z0-9]{36}
vcp_[A-Za-z0-9]{40,}
sbp_[a-f0-9]{40}
sb_secret_[A-Za-z0-9_-]{20,}
sk-ant-api[0-9]{2}-[A-Za-z0-9_-]{80,}
sk_(test|live)_[A-Za-z0-9]{20,}
rk_(test|live)_[A-Za-z0-9]{20,}
whsec_[A-Za-z0-9]{20,}
AIza[A-Za-z0-9_-]{35}
sntrys_[A-Za-z0-9+/=._-]{60,}
re_[A-Za-z0-9_-]{24,}
xox[baprs]-[A-Za-z0-9-]{10,}
eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}
-----BEGIN ([A-Z]+ )?PRIVATE KEY-----
rediss?://[^:@/]+:[^@/]{8,}@
postgres(ql)?://[^:@/]+:[^@/]{8,}@
EOF

# Generic high-entropy assignments: NAME = "<32+ base64ish chars>" where NAME
# looks credential-ish. Catches custom tokens (adm_, dpc_, dev JWT strings,
# audit pwds) without enumerating each. Tuned to avoid IDs (which are shorter /
# hex-only UUIDs are allowed through by the length+charset mix requirement).
ENTROPY_RE='(secret|token|password|passwd|api[_-]?key|auth|private[_-]?key|access[_-]?key|client[_-]?secret)["'"'"' ]*[:=][ ]*["'"'"']?[A-Za-z0-9_/+=-]{32,}'

scan() {  # $1 = text; echoes first offending pattern, returns 1 if found
  local text="$1" p
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    if printf '%s' "$text" | grep -qiE -- "$p"; then echo "$p"; return 1; fi
  done <<< "$PATTERNS"
  if printf '%s' "$text" | grep -qiE -- "$ENTROPY_RE"; then
    echo "high-entropy credential assignment"; return 1
  fi
  return 0
}

block() {  # $1 = where, $2 = which pattern
  cat >&2 <<MSG
BLOCKED by block-secrets hook: a secret was detected in $1.
Matched pattern: $2

Do not commit live credentials. Replace the value with a reference to where it
actually lives (1Password / Vercel env / Railway env / GHA secret), e.g.:
  API_KEY -> 1Password "Service API key" / Vercel env API_KEY
If this is a false positive (a public DSN, publishable key, or non-secret ID),
say so and I can confirm before you re-run.
MSG
  exit 2
}

case "$tool" in
  Write)
    content="$(printf '%s' "$INPUT" | jq -r '.tool_input.content // empty')"
    path="$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // "file"')"
    if hit="$(scan "$content")"; then :; else block "the content of $path" "$hit"; fi
    ;;
  Edit)
    new="$(printf '%s' "$INPUT" | jq -r '.tool_input.new_string // empty')"
    path="$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // "file"')"
    if hit="$(scan "$new")"; then :; else block "the edit to $path" "$hit"; fi
    ;;
  MultiEdit)
    edits="$(printf '%s' "$INPUT" | jq -r '[.tool_input.edits[]?.new_string] | join("\n")')"
    path="$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // "file"')"
    if hit="$(scan "$edits")"; then :; else block "the edits to $path" "$hit"; fi
    ;;
  Bash)
    cmd="$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty')"
    # Only inspect commits. Other bash passes straight through.
    if printf '%s' "$cmd" | grep -qE '\bgit\b.*\bcommit\b'; then
      # Scan what is actually staged.
      if staged="$(git diff --cached --no-color 2>/dev/null)"; then
        # strip diff metadata lines so we only scan added content (+...)
        added="$(printf '%s' "$staged" | grep -E '^\+' | grep -vE '^\+\+\+' || true)"
        if hit="$(scan "$added")"; then :; else block "the staged diff (git commit)" "$hit"; fi
      fi
    fi
    ;;
  *) : ;;  # unmatched tool: allow
esac
exit 0
