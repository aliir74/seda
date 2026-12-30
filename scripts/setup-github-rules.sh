#!/usr/bin/env bash
set -euo pipefail

# Applies a GitHub repository ruleset on `main` requiring Seda CI checks
# (Type Coverage >= 99%, Unit + UI Test Coverage and quality) before any merge,
# and blocking force pushes and branch deletion.
#
# Usage:
#   ./scripts/setup-github-rules.sh <owner/repo>
# Example:
#   ./scripts/setup-github-rules.sh aliir74/seda

REPO="${1:-}"
if [[ -z "${REPO}" ]]; then
  echo "Usage: $0 <owner/repo>" >&2
  exit 1
fi

gh api --method POST "repos/${REPO}/rulesets" \
  --header "Accept: application/vnd.github+json" \
  --input - <<'EOF'
{
  "name": "Protect main — Seda Coverage & Type Gates",
  "target": "branch",
  "enforcement": "active",
  "conditions": {
    "ref_name": {
      "include": ["refs/heads/main"],
      "exclude": []
    }
  },
  "rules": [
    { "type": "deletion" },
    { "type": "non_fast_forward" },
    {
      "type": "pull_request",
      "parameters": {
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_approving_review_count": 0,
        "required_review_thread_resolution": true
      }
    },
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": true,
        "required_status_checks": [
          { "context": "Type Coverage (>= 99%)" },
          { "context": "Unit + UI Test Coverage" },
          { "context": "quality" }
        ]
      }
    }
  ]
}
EOF

echo "GitHub ruleset applied to ${REPO} (main)."
