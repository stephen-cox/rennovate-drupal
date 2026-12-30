#!/usr/bin/env bash
##
# Commits the results of drupal-update.sh to the update branch and pushes them.
#
# Run this in a separate job from drupal-update.sh, so that the push token is
# never available to code from the packages being updated.
#
# Settings (environment variables):
#   PUSH_BRANCH       Branch to push to. Detected in GitLab merge request and
#                     GitHub pull request pipelines.
#   PUSH_TOKEN        Token that can push to the repository. It can't be the
#                     default CI token, as that won't start a new pipeline.
#   PUSH_USERNAME     Username for the token. Default: oauth2, for GitLab. Use
#                     x-access-token for GitHub.
#   GIT_AUTHOR_NAME   Default: Drupal update.
#   GIT_AUTHOR_EMAIL  Required. Must be listed in Renovate's gitIgnoredAuthors,
#                     or Renovate will stop updating the branch.
#   REMOTE            Remote name or URL to push to. Default: origin.
#   OUTPUT_DIR        Default: drupal-update-output.
set -euo pipefail

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Passes the token to Git without it appearing in a URL, argument or log.
use_token() {
  askpass="$tmp_dir/askpass"
  cat >"$askpass" <<'EOF'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "${PUSH_USERNAME:-oauth2}" ;;
  *) printf '%s\n' "$PUSH_TOKEN" ;;
esac
EOF
  chmod 700 "$askpass"
  export GIT_ASKPASS="$askpass" GIT_TERMINAL_PROMPT=0 PUSH_TOKEN PUSH_USERNAME
}

main() {
  local output branch remote tested tree
  output=$(realpath -m "${OUTPUT_DIR:-drupal-update-output}")
  branch=${PUSH_BRANCH:-${CI_MERGE_REQUEST_SOURCE_BRANCH_NAME:-${GITHUB_HEAD_REF:-}}}
  remote=${REMOTE:-origin}
  [ -n "$branch" ] || die "Set PUSH_BRANCH to the branch to push to."

  if [ ! -f "$output/update.patch" ]; then
    log "There is nothing to push."
    return
  fi
  [ -f "$output/tested-commit" ] || die "The tests didn't pass, so nothing will be pushed."
  [ -n "${GIT_AUTHOR_EMAIL:-}" ] || die "Set GIT_AUTHOR_EMAIL."
  export GIT_AUTHOR_EMAIL GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-Drupal update}"
  export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL" GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"

  # Paths in the patch are relative to the top of the repository.
  cd "$(git rev-parse --show-toplevel)"
  tmp_dir=$(mktemp -d)
  trap 'rm -f -- "$tmp_dir"/*; rmdir -- "$tmp_dir"' EXIT
  [ -z "${PUSH_TOKEN:-}" ] || use_token

  tested=$(cat "$output/tested-commit")
  git fetch --quiet "$remote" "refs/heads/$branch"
  if [ "$(git rev-parse FETCH_HEAD)" != "$tested" ]; then
    log "$branch has changed since it was tested. Its newer pipeline will handle it."
    return
  fi

  # Build the commit without touching the checked out files.
  export GIT_INDEX_FILE="$tmp_dir/index"
  git read-tree "$tested"
  git apply --cached --binary "$output/update.patch"
  tree=$(git write-tree)
  [ "$tree" = "$(cat "$output/tested-tree")" ] ||
    die "The patched files don't match the ones that were tested."

  local commit
  commit=$(git commit-tree "$tree" -p "$tested" -F - <<EOF
Add changes from Drupal updates

Config exported after running database updates, and any scaffold files changed
by Composer.

Drupal-Update-Tested: $tree
EOF
  )
  # Not a forced push, so it fails if someone else has pushed in the meantime.
  git push --quiet "$remote" "$commit:refs/heads/$branch"
  log "Pushed $(git rev-parse --short "$commit") to $branch"
}

main "$@"
