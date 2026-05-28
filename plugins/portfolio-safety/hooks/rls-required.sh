#!/usr/bin/env bash
# rls-required — PreToolUse hook
# Blocks (exit 2) a migration Write/Edit that introduces `CREATE TABLE` in a
# user schema without enabling Row Level Security on that table in the same
# resulting file. Directly targets the failure that caused the 32-table drift.
#
# Triggers only on files whose path matches a migrations dir + .sql.
# Escape hatches:
#   - inline `-- rls-exempt: <table>`  (skip that table)
#   - inline `-- rls-exempt-file`       (skip the whole file)
#   - allowlist file `.claude/rls-allowlist.txt` (one bare table name per line)
#
# Schemas that never require RLS here: auth, storage, extensions, cron, vault,
# realtime, graphql, net, pgsodium, supabase_*, pg_*, information_schema.
set -uo pipefail

INPUT="$(cat)"
tool="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty')"
case "$tool" in Write|Edit|MultiEdit) ;; *) exit 0 ;; esac

path="$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // empty')"
# Only inspect SQL migrations.
printf '%s' "$path" | grep -qiE 'migrations?/.+\.sql$' || exit 0

# ---- assemble the resulting content to scan -------------------------------
existing=""
[ -n "$path" ] && [ -f "$path" ] && existing="$(cat "$path" 2>/dev/null || true)"
case "$tool" in
  Write)     incoming="$(printf '%s' "$INPUT" | jq -r '.tool_input.content // empty')"; result="$incoming" ;;
  Edit)      incoming="$(printf '%s' "$INPUT" | jq -r '.tool_input.new_string // empty')"; result="$existing
$incoming" ;;
  MultiEdit) incoming="$(printf '%s' "$INPUT" | jq -r '[.tool_input.edits[]?.new_string] | join("\n")')"; result="$existing
$incoming" ;;
esac

# Whole-file exemption
printf '%s' "$result" | grep -qiE '^\s*--\s*rls-exempt-file' && exit 0

# Load allowlist (bare table names)
allow=""
[ -f ".claude/rls-allowlist.txt" ] && allow="$(grep -vE '^\s*(#|$)' .claude/rls-allowlist.txt 2>/dev/null || true)"

lc="$(printf '%s' "$result" | tr '[:upper:]' '[:lower:]')"

skip_schema_re='^(auth|storage|extensions|cron|vault|realtime|graphql|graphql_public|net|pgsodium|information_schema|supabase_.*|pg_.*)$'

# Extract created tables: capture optional schema + table, skip TEMP tables.
# Normalises whitespace first so multi-line statements match.
mapfile -t creates < <(
  printf '%s' "$result" \
  | tr '\n' ' ' \
  | grep -oiE 'create[[:space:]]+(temp(orary)?[[:space:]]+)?table[[:space:]]+(if[[:space:]]+not[[:space:]]+exists[[:space:]]+)?("?[a-z0-9_]+"?\.)?"?[a-z0-9_]+"?' \
)

violations=()
for stmt in "${creates[@]}"; do
  low="$(printf '%s' "$stmt" | tr '[:upper:]' '[:lower:]')"
  # skip temp tables
  printf '%s' "$low" | grep -qE 'create[[:space:]]+temp' && continue
  # pull the last token (schema.table or table), strip quotes
  ref="$(printf '%s' "$low" | grep -oE '("?[a-z0-9_]+"?\.)?"?[a-z0-9_]+"?$' | tr -d '"')"
  schema=""; table="$ref"
  if printf '%s' "$ref" | grep -q '\.'; then
    schema="${ref%%.*}"; table="${ref##*.}"
  fi
  # skip system/managed schemas
  [ -n "$schema" ] && printf '%s' "$schema" | grep -qE "$skip_schema_re" && continue
  # per-table exemption comment
  printf '%s' "$lc" | grep -qE -- "--\s*rls-exempt:\s*$table(\b|$)" && continue
  # allowlist
  if [ -n "$allow" ] && printf '%s' "$allow" | grep -qixF "$table"; then continue; fi
  # does the resulting file enable RLS for this table?
  if printf '%s' "$lc" | grep -qE "alter[[:space:]]+table[[:space:]]+([a-z0-9_\"]+\.)?\"?${table}\"?[[:space:]].*enable[[:space:]]+row[[:space:]]+level[[:space:]]+security"; then continue; fi
  if printf '%s' "$lc" | grep -qE "create[[:space:]]+policy[[:space:]].*[[:space:]]on[[:space:]]+([a-z0-9_\"]+\.)?\"?${table}\"?(\b|[[:space:]])"; then continue; fi
  violations+=("${schema:+$schema.}$table")
done

[ "${#violations[@]}" -eq 0 ] && exit 0

{
  echo "BLOCKED by rls-required hook: migration creates table(s) without Row Level Security."
  echo "Tables missing RLS: ${violations[*]}"
  echo
  echo "Add to this migration, for each table:"
  echo "  ALTER TABLE <table> ENABLE ROW LEVEL SECURITY;"
  echo "  CREATE POLICY ... ON <table> FOR ... USING (...);"
  echo
  echo "If a table is intentionally public/unrestricted, opt out explicitly with"
  echo "an inline comment  -- rls-exempt: <table>  or add it to .claude/rls-allowlist.txt."
} >&2
exit 2
