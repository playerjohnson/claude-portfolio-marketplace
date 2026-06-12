#!/usr/bin/env python3
"""merge-gate: classify a PR as auto / human / pending per the BASE branch's
.github/merge-policy.yml, then actuate via gh (native auto-merge, labels,
one updatable marker comment).

Runs inside the consumer repo's Actions run. Called by the reusable workflow
in playerjohnson/claude-portfolio-marketplace.

Inputs (files written by the gather step):
  pr.json       gh pr view --json number,isDraft,labels,additions,deletions,changedFiles,headRefName,state
  files.json    flattened array of {filename} from pulls/N/files
  reviews.json  flattened array from pulls/N/reviews (may be empty)
  policy.yml    merge policy fetched from the PR BASE ref (never the head —
                a PR must not be able to reclassify itself). Missing/empty
                file => tier=human.

Env: REPO, PR, GITHUB_OUTPUT, GITHUB_STEP_SUMMARY.

Security invariants (do not weaken):
  1. Any changed file under .github/ is HUMAN, regardless of policy content.
  2. Policy is read from the base ref only (enforced by the gather step).
  3. New pushes re-run the gate (synchronize); a flip to human DISABLES
     any previously enabled auto-merge.
"""

import json, os, re, subprocess, sys

try:
    import yaml  # PyYAML ships on ubuntu-latest runners
except ImportError:
    print("::error::PyYAML unavailable on runner"); sys.exit(1)

REPO = os.environ["REPO"]
PR = os.environ["PR"]
MARKER = "<!-- merge-gate -->"
HARD_HUMAN_PREFIX = ".github/"          # invariant 1 — not configurable

# ---------- helpers ---------------------------------------------------------

def gh(*args, ok_fail=False):
    """Run a gh command; return (rc, stdout). ok_fail=True tolerates errors."""
    p = subprocess.run(["gh", *args], capture_output=True, text=True)
    if p.returncode != 0 and not ok_fail:
        print(f"::error::gh {' '.join(args[:3])}... failed: {p.stderr.strip()}")
        sys.exit(1)
    return p.returncode, p.stdout, p.stderr

def load(path, default):
    try:
        with open(path) as f:
            txt = f.read().strip()
            return json.loads(txt) if txt else default
    except FileNotFoundError:
        return default

def glob_to_re(pat: str) -> re.Pattern:
    """Minimal gitignore-style glob: ** spans /, * and ? do not."""
    out, i = [], 0
    while i < len(pat):
        if pat.startswith("**/", i):
            out.append(r"(?:.*/)?"); i += 3
        elif pat.startswith("**", i):
            out.append(r".*"); i += 2
        elif pat[i] == "*":
            out.append(r"[^/]*"); i += 1
        elif pat[i] == "?":
            out.append(r"[^/]"); i += 1
        else:
            out.append(re.escape(pat[i])); i += 1
    return re.compile("^" + "".join(out) + "$")

def matches_any(path, patterns):
    return any(glob_to_re(p).match(path) for p in patterns)

# ---------- gather ----------------------------------------------------------

pr = load("pr.json", {})
files = [f["filename"] for f in load("files.json", [])]
reviews = load("reviews.json", [])

policy = {}
try:
    with open("policy.yml") as f:
        policy = yaml.safe_load(f) or {}
except FileNotFoundError:
    pass

cfg_size = policy.get("size_limit", {}) or {}
cfg_auto = policy.get("auto", {}) or {}
cfg_human = policy.get("human", {}) or {}
cfg_review = policy.get("review", {}) or {}
cfg_merge = policy.get("merge", {}) or {}
cfg_notify = policy.get("notify", {}) or {}

gate_label = cfg_notify.get("human_label", "needs-anthony")
merge_method = {"squash": "--squash", "merge": "--merge",
                "rebase": "--rebase"}.get(cfg_merge.get("method", "squash"), "--squash")
delete_branch = cfg_merge.get("delete_branch", True)

pr_labels = {l["name"].lower() for l in pr.get("labels", [])}
pr_labels.discard(gate_label.lower())   # the gate's own label never classifies

# ---------- classify --------------------------------------------------------

tier, reason = None, None

if not policy:
    tier, reason = "human", "no merge-policy.yml on base branch"

if tier is None:
    gh_files = [f for f in files if f.startswith(HARD_HUMAN_PREFIX)]
    if gh_files:
        tier, reason = "human", f"touches {gh_files[0]} (.github/ is always human)"

if tier is None:
    hits = [f for f in files if matches_any(f, cfg_human.get("paths", []) or [])]
    if hits:
        tier, reason = "human", f"protected path: {hits[0]}"
    else:
        lbl = pr_labels & {l.lower() for l in (cfg_human.get("labels") or [])}
        if lbl:
            tier, reason = "human", f"label '{next(iter(lbl))}'"

forced = pr_labels & {l.lower() for l in (cfg_auto.get("labels") or [])}
if tier is None and forced:
    tier, reason = "auto", f"forced by label '{next(iter(forced))}'"

if tier is None:
    changed = (pr.get("additions") or 0) + (pr.get("deletions") or 0)
    max_lines = cfg_size.get("max_changed_lines", 400)
    max_files = cfg_size.get("max_changed_files", 20)
    if changed > max_lines:
        tier, reason = "human", f"{changed} changed lines > {max_lines}"
    elif len(files) > max_files:
        tier, reason = "human", f"{len(files)} files > {max_files}"

if tier is None:
    misses = [f for f in files if not matches_any(f, cfg_auto.get("paths", []) or [])]
    if misses:
        tier, reason = "human", f"path outside auto allowlist: {misses[0]}"
    else:
        tier, reason = "auto", "all paths in auto allowlist, within size limits"

# Required reviewer (e.g. adversarial reviewer bot), only gates the auto tier.
required_from = [u.lower() for u in (cfg_review.get("required_review_from") or [])]
if tier == "auto" and required_from:
    latest = {}
    for r in reviews:                                  # API returns oldest→newest
        login = (r.get("user") or {}).get("login", "").lower()
        if login and r.get("state") in ("APPROVED", "CHANGES_REQUESTED"):
            latest[login] = r["state"]
    states = [latest.get(u) for u in required_from]
    if "CHANGES_REQUESTED" in states:
        tier, reason = "human", "required reviewer requested changes"
    elif "APPROVED" not in states:
        tier, reason = "pending", f"waiting for review from: {', '.join(required_from)}"

# ---------- actuate ---------------------------------------------------------

def upsert_comment(body):
    _, out, _ = gh("api", f"repos/{REPO}/issues/{PR}/comments", "--paginate",
                   "--jq", f'[.[] | select(.body | contains("{MARKER}")) | .id] | first')
    cid = out.strip()
    if cid and cid != "null":
        gh("api", "-X", "PATCH", f"repos/{REPO}/issues/comments/{cid}", "-f", f"body={body}")
    else:
        gh("api", f"repos/{REPO}/issues/{PR}/comments", "-f", f"body={body}")

sha = os.environ.get("HEAD_SHA", "")[:7]
body = f"{MARKER}\n**merge-gate:** `{tier}` — {reason} (`{sha}`)"

if tier == "auto":
    gh("pr", "edit", PR, "-R", REPO, "--remove-label", gate_label, ok_fail=True)
    args = ["pr", "merge", PR, "-R", REPO, "--auto", merge_method]
    if delete_branch:
        args.append("--delete-branch")
    rc, _, err = gh(*args, ok_fail=True)
    if rc != 0 and "clean status" in err:
        # Branch protection already satisfied — merge directly.
        gh("pr", "merge", PR, "-R", REPO, merge_method,
           *(["--delete-branch"] if delete_branch else []))
        body += " — merged directly (checks already green)"
    elif rc != 0:
        body = f"{MARKER}\n**merge-gate:** `auto` but enable failed — {err.strip()[:200]}"
        tier = "error"
elif tier == "human":
    gh("pr", "merge", PR, "-R", REPO, "--disable-auto", ok_fail=True)
    gh("label", "create", gate_label, "-R", REPO, "--color", "D93F0B",
       "--description", "merge-gate: requires human review", "--force", ok_fail=True)
    gh("pr", "edit", PR, "-R", REPO, "--add-label", gate_label)
# pending: no labels, no auto-merge; the review event re-triggers the gate.

upsert_comment(body)

with open(os.environ["GITHUB_OUTPUT"], "a") as f:
    f.write(f"tier={tier}\nreason={reason}\n")
with open(os.environ.get("GITHUB_STEP_SUMMARY", "/dev/null"), "a") as f:
    f.write(f"### merge-gate: `{tier}`\n{reason}\n")
print(f"merge-gate: {tier} — {reason}")
