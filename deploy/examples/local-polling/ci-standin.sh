#!/bin/sh
# A CI stand-in for a sandbox repository: it watches a branch head with the
# GitHub API and posts a commit status on each new head, as Jenkins would.
# The status is failure when a tracked file contains the word FAIL, else
# success. Runs on this machine; needs gh (logged in) and git.
#
#   ./ci-standin.sh <owner/repo> [branch] [interval seconds]
#
# CI_CONTEXT sets the status context (default
# continuous-integration/jenkins/branch). Stop it with Ctrl-C.
set -eu

repo="${1:?usage: $0 <owner/repo> [branch] [interval seconds]}"
branch="${2:-staging}"
interval="${3:-15}"
context="${CI_CONTEXT:-continuous-integration/jenkins/branch}"

work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT INT TERM
git -C "$work" init -q
git -C "$work" remote add origin "https://github.com/$repo.git"
# gh supplies the credentials, so no token lands in the repository config.
git -C "$work" config credential.helper '!gh auth git-credential'

post() {
  gh api -X POST "repos/$repo/statuses/$1" \
    -f state="$2" -f context="$context" -f description="$3" > /dev/null
}

already_posted() {
  gh api "repos/$repo/commits/$1/statuses" \
    --jq "[.[] | select(.context == \"$context\" and .state != \"pending\")] | length" 2> /dev/null |
    grep -qv '^0$'
}

last=""
while :; do
  # Before bors's first push the branch is missing: gh prints the 404 body on
  # stdout, so keep the output only when the call succeeds.
  sha="$(gh api "repos/$repo/branches/$branch" --jq .commit.sha 2> /dev/null)" || sha=""

  if [ -n "$sha" ] && [ "$sha" != "$last" ]; then
    last="$sha"

    if already_posted "$sha"; then
      echo "$(date '+%H:%M:%S') $branch $sha already has a $context result"
    elif ! git -C "$work" fetch -q --depth 1 origin "$sha"; then
      echo "$(date '+%H:%M:%S') $branch $sha fetch failed; trying again" >&2
      last=""
    else
      post "$sha" pending "stand-in build running"

      if git -C "$work" grep -q -w FAIL "$sha" -- .; then
        post "$sha" failure "a file contains FAIL"
        echo "$(date '+%H:%M:%S') $branch $sha failure"
      else
        post "$sha" success "no file contains FAIL"
        echo "$(date '+%H:%M:%S') $branch $sha success"
      fi
    fi
  fi

  sleep "$interval"
done
