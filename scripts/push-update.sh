#!/usr/bin/env bash
##
# Commits the results of drupal-update.sh to the update branch and pushes them.
#
# Run this in a separate job from drupal-update.sh, so that the push token is
# never available to code from the packages being updated. It only needs the
# files in OUTPUT_DIR, so the job doesn't have to check out the site.
#
# Settings (environment variables):
#   PUSH_TOKEN        Token that can push to the repository. It can't be the
#                     default CI token, as that won't start a new pipeline.
#   PUSH_USERNAME     Username for the token. Default: oauth2, for GitLab. Use
#                     x-access-token for GitHub.
#   PUSH_BRANCH       Branch to push to. Detected in GitLab merge request and
#                     GitHub pull request pipelines.
#   PUSH_URL          Repository to push to. Detected in GitLab and GitHub.
#   GIT_AUTHOR_NAME   Default: Drupal update.
#   GIT_AUTHOR_EMAIL  Default: drupal-update@bot.invalid. If you change this, add
#                     it to gitIgnoredAuthors in the site's Renovate config, or
#                     Renovate will stop updating the branch.
#   OUTPUT_DIR        Default: drupal-update-output.
set -euo pipefail

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

clean_up() {
  # Git makes its files read-only, which rm would ask about in a terminal.
  chmod -R u+w "$tmp_dir"
  rm -r -- "$tmp_dir"
}

# Passes the token to Git without it appearing in a URL, argument or log.
use_token() {
  cat >"$tmp_dir/askpass" <<'EOF'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "${PUSH_USERNAME:-oauth2}" ;;
  *) printf '%s\n' "$PUSH_TOKEN" ;;
esac
EOF
  chmod 700 "$tmp_dir/askpass"
  export GIT_ASKPASS="$tmp_dir/askpass" GIT_TERMINAL_PROMPT=0 PUSH_TOKEN
}

main() {
  local output branch url tested tree commit
  output=$(realpath -m "${OUTPUT_DIR:-drupal-update-output}")
  branch=${PUSH_BRANCH:-${CI_MERGE_REQUEST_SOURCE_BRANCH_NAME:-${GITHUB_HEAD_REF:-}}}
  [ -n "$branch" ] || die "Set PUSH_BRANCH to the branch to push to."

  url=${PUSH_URL:-}
  if [ -z "$url" ] && [ -n "${CI_PROJECT_URL:-}" ]; then
    url=$CI_PROJECT_URL.git
  elif [ -z "$url" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    url=$GITHUB_SERVER_URL/$GITHUB_REPOSITORY.git
  fi
  [ -n "$url" ] || die "Set PUSH_URL to the repository to push to."

  if [ ! -f "$output/update.patch" ]; then
    log "There is nothing to push."
    return
  fi
  [ -f "$output/tested-commit" ] || die "The tests didn't pass, so nothing will be pushed."
  tested=$(cat "$output/tested-commit")

  export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-Drupal update}"
  export GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-drupal-update@bot.invalid}"
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

  case "$url" in
    http*) [ -n "${PUSH_TOKEN:-}" ] || die "Set PUSH_TOKEN to a token that can push to $url." ;;
  esac
  tmp_dir=$(mktemp -d)
  trap clean_up EXIT
  [ -z "${PUSH_TOKEN:-}" ] || use_token

  # Use a new repository. The one checked out by the CI job can be set up to use
  # the job's own token, and pushing with that doesn't start a pipeline.
  git init --quiet "$tmp_dir/repo"
  cd "$tmp_dir/repo"
  git config credential.helper ''
  git fetch --quiet --depth=1 "$url" "refs/heads/$branch"
  if [ "$(git rev-parse FETCH_HEAD)" != "$tested" ]; then
    log "$branch has changed since it was tested. Its newer pipeline will handle it."
    return
  fi

  git read-tree "$tested"
  git apply --cached "$output/update.patch"
  tree=$(git write-tree)
  [ "$tree" = "$(cat "$output/tested-tree")" ] ||
    die "The patched files don't match the ones that were tested."

  commit=$(git commit-tree "$tree" -p "$tested" -F - <<EOF
Add changes from Drupal updates

Config exported after running database updates, and any scaffold files changed
by Composer.

Drupal-Update-Tested: $tree
EOF
  )
  # Not a forced push, so it fails if someone else has pushed in the meantime.
  git push --quiet "$url" "$commit:refs/heads/$branch"
  log "Pushed $(git rev-parse --short "$commit") to $branch"
}

main "$@"
