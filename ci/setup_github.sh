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

# Approval separation follows governance.toml: with one maintainer GitHub
# cannot accept a self-approval, so the ruleset leaves approvals and Code Owner
# review off; when a second maintainer is added it turns them on. A governance
# file that cannot be read fails loudly instead of silently downgrading to
# sole-maintainer mode.
if ! maintainer_count="$(python3 - <<'PY'
import tomllib
print(len(tomllib.load(open("governance.toml", "rb")).get("maintainers", [])))
PY
)"; then
  echo "setup_github: cannot read maintainers from governance.toml" >&2
  exit 1
fi
case "$maintainer_count" in
  ''|*[!0-9]*)
    echo "setup_github: invalid maintainer count from governance.toml: $maintainer_count" >&2
    exit 1
    ;;
esac
if [ "$maintainer_count" -gt 1 ]; then
  required_approvals=1
  require_code_owner_review=true
else
  required_approvals=0
  require_code_owner_review=false
fi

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
readback_file="$(mktemp)"
trap 'rm -f "$payload_file" "$err_file" "$readback_file"' EXIT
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
        "required_approving_review_count": $required_approvals,
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": $require_code_owner_review,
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

fallback_used=0
if ! apply_ruleset "$payload_file" 2>"$err_file"; then
  # Only a merge-queue-unsupported response permits the proposal-v5 fallback:
  # require the full aggregate gate on every pull request. The error must
  # name merge queue as unavailable/unsupported; any other API error (auth,
  # validation echoing the field name, ...) fails loudly instead of
  # silently stripping the rule.
  if ! grep -Eqi 'merge[ _-]?queue' "$err_file" \
      || ! grep -Eqi 'not[- ]?(enabled|available|supported)|unsupported|unavailable' "$err_file"; then
    cat "$err_file" >&2
    exit 1
  fi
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
  fallback_used=1
  echo "merge queue rule unavailable; full aggregate gate remains required on every PR" >&2
fi
if [ -n "$ruleset_id" ]; then
  # Read back through a file, not a pipe: `python3 - <<EOF` takes its program
  # from the heredoc, so a stdin pipe would be overridden by the heredoc
  # redirection and the verifier would read EOF instead of the ruleset.
  gh api "repos/$repo/rulesets/$ruleset_id" > "$readback_file" || {
    echo "could not read back ruleset '$ruleset_name' ($ruleset_id)" >&2
    exit 1
  }
  if ! python3 - "$readback_file" "$aggregate_check" "$fallback_used" \
      "$branch" "$required_approvals" "$require_code_owner_review" <<'RULESET_READBACK'
import json, sys
path, check = sys.argv[1], sys.argv[2]
fallback = sys.argv[3] == "1"
branch, approvals = sys.argv[4], int(sys.argv[5])
code_owner = sys.argv[6] == "true"
data = json.load(open(path, encoding="utf-8"))
if data.get("enforcement") != "active":
    raise SystemExit(f"ruleset read-back enforcement is {data.get('enforcement')!r}, expected 'active'")
include = data.get("conditions", {}).get("ref_name", {}).get("include", [])
if f"refs/heads/{branch}" not in include:
    raise SystemExit(f"ruleset read-back missing branch condition for {branch!r}: {include!r}")
rules = data.get("rules", [])
by_type = {r.get("type"): r for r in rules if isinstance(r, dict)}
for required in ("deletion", "non_fast_forward", "pull_request", "required_status_checks"):
    if required not in by_type:
        raise SystemExit(f"ruleset read-back missing {required} rule")
pr = by_type["pull_request"].get("parameters", {})
if pr.get("required_approving_review_count") != approvals:
    raise SystemExit("ruleset read-back approving-review count mismatch")
if bool(pr.get("require_code_owner_review")) != code_owner:
    raise SystemExit("ruleset read-back code-owner review flag mismatch")
checks = set()
for item in by_type["required_status_checks"].get("parameters", {}).get("required_status_checks", []):
    if isinstance(item, dict) and isinstance(item.get("context"), str):
        checks.add(item["context"])
if check not in checks:
    raise SystemExit(f"ruleset read-back missing required check {check!r}")
if not fallback and "merge_queue" not in by_type:
    raise SystemExit("ruleset read-back missing merge_queue rule")
RULESET_READBACK
  then
    exit 1
  fi
  echo "configured ruleset '$ruleset_name' ($ruleset_id) for $repo@$branch"
fi
echo "required aggregate check: $aggregate_check"
