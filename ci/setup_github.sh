#!/bin/bash
# Configure the trusted GitHub branch protection, merge queue and test-history
# branch for the aggregate gate (proposal-v5 section 6 and Phase 0 gate).
# Idempotent; requires an authenticated `gh` with repository administration.
set -euo pipefail
repo="${1:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"
branch="${2:-master}"
aggregate_check="aggregate"

# Ensure the test-history orphan branch exists.
if ! gh api "repos/$repo/branches/test-history" >/dev/null 2>&1; then
  base_sha=$(git rev-parse HEAD)
  gh api "repos/$repo/git/refs" -f ref=refs/heads/test-history -f sha="$base_sha" >/dev/null
fi

# Protect master and make the runner aggregate check the required gate.
gh api --method PUT "repos/$repo/branches/$branch/protection" \
  -H "Accept: application/vnd.github+json" \
  -F required_status_checks[strict]=true \
  -f required_status_checks[contexts][]=$aggregate_check \
  -F enforce_admins=true \
  -F required_pull_request_reviews[required_approving_review_count]=1 \
  -F restrictions= >/dev/null

# Enable merge queue when the repository supports it; required by the plan.
gh api --method PATCH "repos/$repo/branches/$branch/protection/required_status_checks" \
  -H "Accept: application/vnd.github+json" \
  -f checks[]="$aggregate_check" >/dev/null 2>&1 || true
if gh api --method PUT "repos/$repo" -F allow_merge_queue=true >/dev/null 2>&1; then
  echo "merge queue enabled for $repo@$branch"
else
  echo "merge queue API unavailable; require full PR gate on $branch" >&2
fi
echo "branch protection configured for $repo@$branch (required check: $aggregate_check)"
