#!/usr/bin/env bash
# Only the pinned build workflow on main may supply a release library.
set -euo pipefail
run=$1
[[ $run =~ ^[1-9][0-9]*$ ]] || { echo "Invalid run ID" >&2; exit 1; }
repo=nogipx/v8-build
sha=$(gh api "repos/$repo/actions/runs/$run" --jq '
  select(.head_repository.full_name == "nogipx/v8-build" and
         .path == ".github/workflows/build.yml" and
         .head_branch == "main" and .status == "completed" and
         (.event == "push" or .event == "workflow_dispatch")) | .head_sha')
[[ $sha =~ ^[0-9a-f]{40}$ ]] || { echo "Untrusted or incomplete run" >&2; exit 1; }
git cat-file -e "$sha^{commit}" 2>/dev/null ||
  git fetch --no-tags --depth=1 "https://github.com/$repo.git" "$sha"
git diff --exit-code "$sha" HEAD -- build.sh bridge.gn native LICENSE
# The first split build predates this restore step. Later runs must also
# match the workflow and restore policy to prevent importing arbitrary files.
if [[ $sha != 7ef4b1e2591233687f78404024ae1a178c2aaaa8 ]]; then
  git diff --exit-code "$sha" HEAD -- .github/workflows/build.yml check-source.sh
fi
echo "Verified build inputs at $sha from run $run"
