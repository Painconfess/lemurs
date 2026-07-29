#!/usr/bin/env bash

set -u

WORKFLOW_FILE=tests.yml
WORKFLOW_NAME=Tests
DISCOVERY_ATTEMPTS=60
push_branch=0

usage() {
  cat <<'EOF'
Usage: bash tests/remote.sh [--push]

Run the full test suite in GitHub Actions for the current committed branch.

Options:
  --push  Publish the current branch with a normal, non-force push first.
  -h, --help
          Show this help.

Without --push, the current HEAD must already be published to the same-named
branch on origin. The working tree must be clean in both modes.
EOF
}

die() {
  printf 'remote tests: %s\n' "$*" >&2
  exit 1
}

remote_branch_sha() {
  remote_output=$(git ls-remote --exit-code --heads origin "refs/heads/$branch" 2>/dev/null)
  remote_status=$?
  case "$remote_status" in
    0) printf '%s\n' "$remote_output" | awk 'NR == 1 { print $1 }' ;;
    2) printf '\n' ;;
    *) return "$remote_status" ;;
  esac
}

case "$#" in
  0) ;;
  1)
    case "$1" in
      --push) push_branch=1 ;;
      -h|--help)
        usage
        exit 0
        ;;
      *) die "unsupported argument: $1" ;;
    esac
    ;;
  *) die "expected no arguments or --push" ;;
esac

command -v git >/dev/null 2>&1 || die "git is required"

repo_root=$(git rev-parse --show-toplevel 2>/dev/null) ||
  die "run this command from a Git repository"
cd "$repo_root" || die "cannot enter repository root: $repo_root"

branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null) ||
  die "HEAD is detached; check out a named branch first"

worktree_status=$(git status --porcelain --untracked-files=all 2>/dev/null) ||
  die "could not inspect the working tree"
[ -z "$worktree_status" ] ||
  die "the working tree is dirty; commit or remove all changes before remote testing"

command -v gh >/dev/null 2>&1 || die "GitHub CLI (gh) is required"
gh auth status --hostname github.com >/dev/null 2>&1 ||
  die "GitHub CLI authentication is invalid; run: gh auth login -h github.com"

origin_url=$(git remote get-url origin 2>/dev/null) ||
  die "an origin remote is required"

origin_host=""
origin_path=""
case "$origin_url" in
  https://github.com/*)
    origin_host=github.com
    origin_path=${origin_url#https://github.com/}
    ;;
  git@*:*)
    origin_host=${origin_url#git@}
    origin_host=${origin_host%%:*}
    origin_path=${origin_url#*:}
    ;;
  ssh://git@*/*)
    origin_host=${origin_url#ssh://git@}
    origin_host=${origin_host%%/*}
    origin_host=${origin_host%%:*}
    origin_path=${origin_url#ssh://git@*/}
    ;;
  *)
    die "origin is not a supported GitHub remote: $origin_url"
    ;;
esac

if [ "$origin_host" != github.com ]; then
  resolved_host=""
  if command -v ssh >/dev/null 2>&1; then
    resolved_host=$(ssh -G "$origin_host" 2>/dev/null |
      awk 'tolower($1) == "hostname" { print tolower($2); exit }')
  fi
  [ "$resolved_host" = github.com ] ||
    die "origin is not a GitHub remote: $origin_url"
fi

origin_path=${origin_path#/}
origin_path=${origin_path%.git}
case "$origin_path" in
  */*) ;;
  *) die "origin is not a GitHub repository: $origin_url" ;;
esac
repo_owner=${origin_path%%/*}
repo_name=${origin_path#*/}
case "$repo_owner:$repo_name" in
  :*|*:|*/*) die "origin is not a GitHub repository: $origin_url" ;;
esac
repository="$repo_owner/$repo_name"

head_sha=$(git rev-parse HEAD 2>/dev/null) ||
  die "could not resolve the current commit"

remote_sha=$(remote_branch_sha) ||
  die "could not inspect origin/$branch"
push_ref="HEAD:refs/heads/$branch"
printf -v push_ref_command '%q' "$push_ref"

if [ "$remote_sha" != "$head_sha" ]; then
  if [ "$push_branch" -ne 1 ]; then
    die "current HEAD is not published to origin/$branch; run: git push origin $push_ref_command"
  fi

  printf 'Publishing %s to origin/%s...\n' "$head_sha" "$branch"
  git push origin "$push_ref" ||
    die "could not publish the current branch"

  remote_sha=$(remote_branch_sha) ||
    die "could not inspect origin/$branch after pushing"
  [ "$remote_sha" = "$head_sha" ] ||
    die "origin/$branch does not point to $head_sha after pushing"
fi

request_token=""
if command -v uuidgen >/dev/null 2>&1; then
  request_token=$(uuidgen 2>/dev/null) || request_token=""
fi
if [ -z "$request_token" ] && [ -r /dev/urandom ]; then
  request_token=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') ||
    request_token=""
fi
[ -n "$request_token" ] ||
  request_token="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
request_id="lemurs-$request_token"
run_title="$WORKFLOW_NAME [$request_id]"

printf 'Dispatching %s for %s at %s...\n' "$WORKFLOW_NAME" "$branch" "$head_sha"
gh workflow run "$WORKFLOW_FILE" \
  --repo "$repository" \
  --ref "$branch" \
  --raw-field "request_id=$request_id" ||
  die "could not dispatch the GitHub Actions workflow"

run_id=""
run_url=""
attempt=0
while [ "$attempt" -lt "$DISCOVERY_ATTEMPTS" ]; do
  run_rows=$(gh run list \
    --repo "$repository" \
    --workflow "$WORKFLOW_FILE" \
    --branch "$branch" \
    --commit "$head_sha" \
    --event workflow_dispatch \
    --limit 100 \
    --json databaseId,displayTitle,event,headBranch,headSha,url,workflowName \
    --jq '.[] | [.databaseId, .displayTitle, .event, .headBranch, .headSha, .url, .workflowName] | @tsv' 2>/dev/null) ||
    run_rows=""

  while IFS="$(printf '\t')" read -r candidate_id candidate_title candidate_event \
    candidate_branch candidate_sha candidate_url candidate_workflow; do
    if [ "$candidate_workflow" = "$WORKFLOW_NAME" ] &&
      [ "$candidate_branch" = "$branch" ] &&
      [ "$candidate_sha" = "$head_sha" ] &&
      [ "$candidate_event" = workflow_dispatch ] &&
      [ "$candidate_title" = "$run_title" ]; then
      run_id=$candidate_id
      run_url=$candidate_url
      break
    fi
  done <<EOF
$run_rows
EOF

  [ -z "$run_id" ] || break
  attempt=$((attempt + 1))
  [ "$attempt" -ge "$DISCOVERY_ATTEMPTS" ] || sleep 1
done

[ -n "$run_id" ] ||
  die "timed out after 60 seconds waiting for the dispatched workflow run ($request_id)"

printf 'Run: %s\n' "$run_url"
gh run watch "$run_id" --repo "$repository" --compact --exit-status
watch_status=$?
if [ "$watch_status" -ne 0 ]; then
  printf 'Failed-step logs for %s:\n' "$run_url" >&2
  gh run view "$run_id" --repo "$repository" --log-failed >&2 || true
  exit "$watch_status"
fi

exit 0
