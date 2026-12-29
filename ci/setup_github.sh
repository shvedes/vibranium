#!/bin/bash
# Configure the trusted GitHub repository ruleset, merge queue and the
# test-history orphan branch for the aggregate gate (proposal-v5 §5, §6,
# Phase 0 gate). Idempotent; requires an authenticated `gh` with repository
# administration permission.
set -euo pipefail
repo="${1:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"
branch="${2:-master}"
aggregate_check="Aggregate verdict (required check)"
ruleset_name="master protection"

# Ensure test-history exists as a true orphan branch with the three history
# files the trusted master/nightly update job expects.
if ! gh api "repos/$repo/branches/test-history" >/dev/null 2>&1; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  blob_empty="$(gh api --method POST "repos/$repo/git/blobs" \
    -f content="" -f encoding=utf-8 --jq .sha)"
  blob_recovery="$(gh api --method POST "repos/$repo/git/blobs" \
    -f content='{"schema": 1, "keys": {}}' -f encoding=utf-8 --jq .sha)"
  cat > "$tmp/tree.json" <<JSON
{"tree": [
  {"path": "raw.jsonl", "mode": "100644", "type": "blob", "sha": "$blob_empty"},
  {"path": "aggregates.jsonl", "mode": "100644", "type": "blob", "sha": "$blob_empty"},
  {"path": "recovery.json", "mode": "100644", "type": "blob", "sha": "$blob_recovery"}
]}
JSON
  tree="$(gh api --method POST "repos/$repo/git/trees" \
    --input "$tmp/tree.json" --jq .sha)"
  commit="$(gh api --method POST "repos/$repo/git/commits" \
    -f message="test-history: initialize orphan branch" \
    -f tree="$tree" --jq .sha)"
  gh api --method POST "repos/$repo/git/refs" \
    -f ref="refs/heads/test-history" -f sha="$commit" >/dev/null
  rm -rf "$tmp"
  trap - EXIT
  echo "created orphan branch test-history"
fi

# Ruleset for master: require PRs, the aggregate gate, merge queue, and block
# deletion/force-push. Approval separation follows governance.toml: in
# sole-maintainer mode required_approving_review_count stays 0 and Code Owner
# review is disabled; the aggregate gate and merge queue remain mandatory.
payload_file="$(mktemp)"
err_file="$(mktemp)"
trap 'rm -f "$payload_file" "$err_file"' EXIT
cat > "$payload_file" <<JSON
{
  "name": "$ruleset_name",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": [],
  "conditions": {
    "ref_name": {
      "include": ["refs/heads/$branch"],
      "exclude": []
    }
  },
  "rules": [
    {"type": "deletion"},
    {"type": "non_fast_forward"},
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": true,
        "do_not_enforce_on_create": false,
        "required_status_checks": [
          {"context": "$aggregate_check"}
        ]
      }
    },
    {
      "type": "pull_request",
      "parameters": {
        "required_approving_review_count": 0,
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_review_thread_resolution": false,
        "allowed_merge_methods": ["merge", "squash", "rebase"]
      }
    },
    {
      "type": "merge_queue",
      "parameters": {
        "check_response_timeout_minutes": 120,
        "grouping_strategy": "ALLGREEN",
        "max_entries_to_build": 1,
        "max_entries_to_merge": 1,
        "merge_method": "SQUASH",
        "min_entries_to_merge": 1,
        "min_entries_to_merge_wait_minutes": 0
      }
    }
  ]
}
JSON

ruleset_id="$(gh api "repos/$repo/rulesets" \
  --jq ".[] | select(.name == \"$ruleset_name\") | .id" | head -n 1)"

apply_ruleset() {
  if [ -n "$ruleset_id" ]; then
    gh api --method PUT "repos/$repo/rulesets/$ruleset_id" --input "$1" >/dev/null
  else
    local created
    created="$(gh api --method POST "repos/$repo/rulesets" --input "$1" --jq .id)"
    ruleset_id="$created"
  fi
}

if ! apply_ruleset "$payload_file" 2>"$err_file"; then
  # Merge queues may be unavailable on the repository plan. In that case
  # proposal-v5 falls back to requiring the full aggregate gate on every pull
  # request (the workflow runs the full frozen plan on PRs, never affected-only).
  python3 - "$payload_file" <<'RULESET_PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
data["rules"] = [r for r in data["rules"] if r.get("type") != "merge_queue"]
open(path, "w", encoding="utf-8").write(json.dumps(data))
RULESET_PY
  if ! apply_ruleset "$payload_file" 2>"$err_file"; then
    cat "$err_file" >&2
    exit 1
  fi
  echo "merge queue rule unavailable; full aggregate gate remains required on every PR" >&2
fi
if [ -n "$ruleset_id" ]; then
  echo "configured ruleset '$ruleset_name' ($ruleset_id) for $repo@$branch"
fi
echo "required aggregate check: $aggregate_check"
