#!/usr/bin/env bash
# Release intent is a reviewed same-repository release PR merged to main.
# Branch protection/review is managed by repository administrators.
set -euo pipefail
source_file="${1:?version source required}"
: "${GH_REPO:?}" "${GITHUB_SHA:?}"
if [[ "$source_file" == rivet.rktd ]]; then
  version="$(sed -nE 's/^[[:space:]]*\(version \. "([0-9]+\.[0-9]+\.[0-9]+)"\).*/\1/p' "$source_file")"
else
  version="$(tr -d '[:space:]' < "$source_file")"
fi
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "::error::Invalid stable version"; exit 1; }
# The API returns associated PRs, including squash merges. Require the
# exact merge commit, same repo, main base and matching release branch.
pr="$(gh api --paginate "repos/$GH_REPO/commits/$GITHUB_SHA/pulls?per_page=100" --jq '.[] | select(.merged_at != null) | [.number,.merge_commit_sha,.base.ref,.head.ref,.head.repo.full_name] | @tsv' | awk -F '\t' -v sha="$GITHUB_SHA" -v repo="$GH_REPO" -v branch="release/v$version" '$2==sha && $3=="main" && $4==branch && $5==repo {print $1}')"
[[ "$pr" =~ ^[0-9]+$ ]] || { echo "::error::No unique merged release PR for exact commit/version"; exit 1; }
# Confirm version source was part of the reviewed change, not a normal push.
gh api --paginate "repos/$GH_REPO/pulls/$pr/files?per_page=100" --jq '.[].filename' | grep -Fx "$source_file" >/dev/null
# Ensure the version itself changed, not just another manifest setting.
parent="$(git rev-parse "$GITHUB_SHA^1")"
previous="$(git show "$parent:$source_file")"
if [[ "$source_file" == rivet.rktd ]]; then
  previous="$(printf '%s\n' "$previous" | sed -nE 's/^[[:space:]]*\(version \. "([0-9]+\.[0-9]+\.[0-9]+)"\).*/\1/p')"
else
  previous="$(printf '%s' "$previous" | tr -d '[:space:]')"
fi
[[ -n "$previous" && "$previous" != "$version" ]] || { echo "::error::Version did not change"; exit 1; }
echo "Authorized release PR #$pr for v$version at $GITHUB_SHA"
