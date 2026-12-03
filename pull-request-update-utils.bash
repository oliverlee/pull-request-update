#!/bin/bash

set -euo pipefail

function gh_api
{
    gh api \
       -H "Accept: application/vnd.github+json" \
       -H "X-GitHub-Api-Version: 2022-11-28" \
       "$@"
}

function pull_requests_with_base
{
    base="$1"

    gh pr list \
       --base "$base" \
       --json number,autoMergeRequest,commits \
       --jq ".[] | select(.autoMergeRequest != null and (.commits | length) == 1) | .number"
}

function rebase_onto
{
    base="$1"
    name=$(git show -s --format='%cn')
    email=$(git show -s --format='%ce')

    git \
      -c user.name="$name" \
      -c user.email="$email" \
      -c advice.mergeConflict=false \
      rebase --onto "$base" HEAD~1
}

# Recreates HEAD with the REST API and points the PR branch at it. GitHub
# signs commits that a GitHub App creates through the API only when the
# request omits both `author` and `committer`, so the commit passes "Commits
# must have verified signatures". A commit made with `git rebase` in CI is
# unsigned. The app becomes the author, so a trailer credits the original one.
function push_signed
{
    pr="$1"
    branch=$(gh pr view "$pr" --json headRefName --jq ".headRefName")

    # The API only builds commits from objects GitHub has. Upload the rebased
    # tree through a ref outside refs/heads/, which triggers no workflows.
    scratch="refs/pull-request-update/${pr}"
    git push --quiet --force origin "HEAD:${scratch}"

    # A commit that an earlier update made already carries the trailer.
    message=$(git show -s --format='%B')
    author=$(git show -s --format='%an <%ae>')
    if [[ "$author" != *"[bot]"* ]]; then
        message=$(git interpret-trailers --if-exists addIfDifferent \
           --trailer "Co-authored-by: $author" <<< "$message")
    fi

    sha=$(gh_api --jq ".sha" \
       "/repos/${GITHUB_REPOSITORY}/git/commits" \
       -f message="$message" \
       -f tree="$(git rev-parse 'HEAD^{tree}')" \
       -f "parents[]=$(git rev-parse HEAD~1)")

    gh_api --silent -X PATCH \
       "/repos/${GITHUB_REPOSITORY}/git/refs/heads/${branch}" \
       -f sha="$sha" \
       -F force=true

    git push --quiet origin --delete "$scratch"
}

function try_update_with
{
    pr="$1"
    base="$2"

    gh pr checkout "$pr" >/dev/null 2>&1

    if rebase_onto "$base"; then
        push_signed "$pr"
        gh pr edit --base "${base#*/}" >/dev/null
        echo "...✅"
    else
        echo "...failed to rebase ❌"
        git rebase --abort
    fi
}
