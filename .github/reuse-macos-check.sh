#!/usr/bin/env bash
set -euo pipefail

# Success is positive proof; the caller schedules macOS on any other result.
base=$(git rev-parse HEAD^1)
[[ "$base" == "$BEFORE" && "$(git rev-parse HEAD)" == "$GITHUB_SHA" ]] || exit 1
tree=$(git rev-parse 'HEAD^{tree}')
api="repos/$GITHUB_REPOSITORY"

pr=$(gh api "$api/commits/$GITHUB_SHA/pulls" --paginate --slurp |
  jq -ce --arg sha "$GITHUB_SHA" '
    [ .[][] | select(.base.ref == "main" and .merged_at != null and .merge_commit_sha == $sha) ]
    | select(length == 1) | .[0]')
number=$(jq -er .number <<< "$pr")
head=$(jq -er .head.sha <<< "$pr")
head_repo=$(jq -er .head.repo.id <<< "$pr")
merged_at=$(jq -er .merged_at <<< "$pr")
head_tree=$(gh api "$api/git/commits/$head" | jq -er .tree.sha)
[[ "$head_tree" == "$tree" ]] || exit 1

run_id=$(gh api "$api/actions/workflows/ci.yml/runs?event=pull_request&head_sha=$head&per_page=100" |
  jq -er --arg head "$head" --argjson repo "$head_repo" '
    [.workflow_runs[] | select(.event == "pull_request" and .head_sha == $head and .head_repository.id == $repo)]
    | max_by(.id) | select(.conclusion == "success") | .id')

# Actions reports the PR head SHA even when checkout tested a synthetic
# merge. Require the Mac job's record of the actual base and tested tree.
gh api "$api/actions/runs/$run_id/jobs?filter=latest&per_page=100" |
  jq -e --arg marker "Tested PR $number $base $tree" --arg merged "$merged_at" '
    [.jobs[] | select(.conclusion == "success" and .completed_at != null and .completed_at <= $merged)]
    | any(.[]; .name == "Lexvane checks")
      and any(.[]; .name == "Lexvane macOS checks"
        and any(.steps[]; .name == $marker and .conclusion == "success"))' > /dev/null

echo "PR #$number passed Lexvane checks on the same base and tree (run $run_id)."
