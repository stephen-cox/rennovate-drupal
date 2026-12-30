#!/usr/bin/env bash
##
# Runs Drupal's database updates for a dependency update branch, works out which
# files the update changed (exported config and scaffold files) and runs the
# site's tests against the result.
#
# Run it from the root of a Composer-based Drupal project with the update branch
# checked out, and enough Git history to find where it left the target branch.
#
# Nothing is committed or pushed. The changes are left in the working tree, and
# the results are written to OUTPUT_DIR:
#   update.patch  Changes to add to the branch. Missing if there are none.
#   tested-commit The commit that was tested. Only written if the tests passed.
#   tested-tree   Git tree of that commit plus update.patch. As above.
#
# Settings (environment variables):
#   TARGET_BRANCH   Branch the update will be merged into. Detected in GitLab
#                   merge request and GitHub pull request pipelines.
#   DB_DUMP         Database dump (.sql or .sql.gz) to start from. If it isn't
#                   set the site is installed from its exported config.
#   BUILD_COMMAND   Installs the code. Default: composer install.
#   SETUP_COMMAND   Creates the site's database. Default: import DB_DUMP, or
#                   install from config.
#   TEST_COMMAND    Runs the tests. Default: phpunit.
#   CONFIG_PATHS    Directories config is exported to, relative to the project
#                   root and separated by spaces. Default: the config sync
#                   directory. Set this if you use Config Split.
#   OUTPUT_DIR      Default: drupal-update-output.
#   FORCE_UPDATE    Set to 1 to run even if the commit is already tested.
set -euo pipefail

log() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Runs a command given as a string, so it can contain arguments or pipes.
run() { bash -euo pipefail -c "$1"; }

drush() { "$bin_dir/drush" "$@"; }

# Prints untracked files that aren't ignored.
untracked() {
  git ls-files --others --exclude-standard -- . ":(exclude)$OUTPUT_DIR" | sort
}

build() {
  run "${BUILD_COMMAND:-composer install --no-interaction --no-progress}"
}

setup_site() {
  if [ -n "${SETUP_COMMAND:-}" ]; then
    run "$SETUP_COMMAND"
  elif [ -n "${DB_DUMP:-}" ]; then
    [ -f "$DB_DUMP" ] || die "DB_DUMP not found: $DB_DUMP"
    drush sql:drop --yes
    # The client is run directly because sql:cli is slow with large dumps.
    case "$DB_DUMP" in
      *.gz) gzip -dc "$DB_DUMP" ;;
      *) cat "$DB_DUMP" ;;
    esac | run "$(drush sql:connect)"
  else
    drush site:install --existing-config --yes
  fi
}

# Switches to a branch or commit, discarding changes made to tracked files.
switch_to() {
  # Drupal makes sites/* read-only, which stops Git from replacing files there.
  if [ -n "${web_root:-}" ]; then
    chmod u+w "$web_root"/sites/*/ "$web_root"/sites/*/*.* 2>/dev/null || true
  fi
  git checkout --quiet --force "$1"
}

clean_up() {
  # Don't leave people on the old commit if something failed part way through.
  if [ -n "${on_old_code:-}" ]; then
    switch_to "$branch"
  fi
  rm -f -- "$tmp_dir"/*
  rmdir -- "$tmp_dir"
}

# Sets config_paths, relative to the project root.
find_config_paths() {
  if [ -n "${CONFIG_PATHS:-}" ]; then
    read -r -a config_paths <<<"$CONFIG_PATHS"
    return
  fi
  local sync
  sync=$(drush status --field=config-sync)
  [ -n "$sync" ] || die "Drupal has no config sync directory."
  sync=$(cd "$web_root" && realpath -m --relative-to="$project_root" "$sync")
  case "$sync" in
    ..*) die "The config sync directory is outside the project: $sync" ;;
  esac
  config_paths=("$sync")
}

# Runs a Git command using a temporary index, leaving the real one alone.
with_index() { GIT_INDEX_FILE="$tmp_dir/index" git "$@"; }

# Commits the update branch's files with config replaced by what is on disk.
snapshot_config() {
  with_index read-tree "$head"
  with_index add --all -- "${config_paths[@]}"
  commit_tree "$(with_index write-tree)"
}

commit_tree() {
  GIT_AUTHOR_NAME=drupal-update GIT_AUTHOR_EMAIL=drupal-update@localhost \
    GIT_COMMITTER_NAME=drupal-update GIT_COMMITTER_EMAIL=drupal-update@localhost \
    git commit-tree "$1" -p "$head" -m 'Config snapshot'
}

# Applies the config changes made by the update to the config on the branch.
#
# Only the difference between the two exports is used. That leaves out config
# that was already out of date, and keeps edits people have made on the branch.
merge_config() {
  local before=$1 after=$2 result status=0 file
  result=$(git merge-tree --write-tree --name-only --no-messages \
    --merge-base="$before" "$head" "$after") || status=$?
  [ "$status" -le 1 ] || die "Unable to merge the exported config."

  with_index read-tree "$(head -n 1 <<<"$result")"
  if [ "$status" -eq 1 ]; then
    while IFS= read -r file; do
      [ -n "$file" ] || continue
      warn "$file was changed by the update and on this branch. Keeping the branch's version, so check it by hand."
      with_index restore --staged --source="$head" -- ":/$file"
    done < <(tail -n +2 <<<"$result")
  fi

  # Replace the exported config on disk with the merged version.
  git clean -fdq -- "${config_paths[@]}"
  git restore --source="$(with_index write-tree)" --worktree -- "${config_paths[@]}"
}

main() {
  OUTPUT_DIR=${OUTPUT_DIR:-drupal-update-output}
  project_root=$(pwd -P)
  web_root=''
  [ -f composer.json ] || die "Run this from the root of a Composer project."
  bin_dir=$(composer config bin-dir)

  # Merged results pipelines in GitLab check out a temporary merge commit.
  # Changes can only be pushed to the branch itself, so test that instead.
  if [ -n "${CI_MERGE_REQUEST_SOURCE_BRANCH_SHA:-}" ]; then
    git checkout --quiet --detach "$CI_MERGE_REQUEST_SOURCE_BRANCH_SHA"
  fi

  # Results from an earlier run must never be pushed by mistake.
  rm -f -- "$OUTPUT_DIR"/{update.patch,tested-commit,tested-tree}

  head=$(git rev-parse HEAD)
  branch=$(git symbolic-ref --quiet --short HEAD || echo "$head")
  [ -z "$(git status --porcelain --untracked-files=no)" ] ||
    die "There are uncommitted changes. Commit or stash them first."

  # The commit made from a previous run's results doesn't need testing again.
  local marker
  marker=$(git log -1 --format='%(trailers:key=Drupal-Update-Tested,valueonly)' "$head" | tr -d '[:space:]')
  if [ "${FORCE_UPDATE:-}" != 1 ] && [ "$marker" = "$(git rev-parse "$head^{tree}")" ]; then
    log "This commit has already been tested, so there is nothing to do."
    return
  fi

  # Start from the commit the branch was created from, not the latest target
  # branch, so that unrelated config changes aren't picked up.
  local target base
  target=${TARGET_BRANCH:-${CI_MERGE_REQUEST_TARGET_BRANCH_NAME:-${GITHUB_BASE_REF:-}}}
  [ -n "$target" ] || die "Set TARGET_BRANCH to the branch this will be merged into."
  git rev-parse --quiet --verify "origin/$target" >/dev/null && target="origin/$target"
  base=$(git merge-base "$target" "$head") ||
    die "No common history with $target. Fetch more history (GIT_DEPTH or fetch-depth: 0)."

  tmp_dir=$(mktemp -d)
  trap clean_up EXIT

  # The site must be created with the old code. If it's created with the new
  # code Drupal treats the new update hooks as already run and skips them.
  log "Building the site as it was before the update ($(git log -1 --format='%h %s' "$base"))"
  on_old_code=1
  switch_to "$base"
  build
  untracked >"$tmp_dir/untracked-before"
  setup_site
  web_root=$(drush status --field=root)
  find_config_paths
  drush updatedb --yes
  drush config:import --yes
  drush cache:rebuild
  drush config:export --yes
  if [ -n "$(git status --porcelain -- "${config_paths[@]}")" ]; then
    warn "The exported config was already out of date before this update. These files have been left as they are:"
    git status --short -- "${config_paths[@]}" >&2
  fi
  local before
  before=$(snapshot_config)

  log "Applying the update ($(git log -1 --format='%h %s' "$head"))"
  git clean -fdq -- "${config_paths[@]}"
  switch_to "$branch"
  on_old_code=''
  build
  # Renovate runs Composer without plugins, so scaffold files change here.
  git diff --name-only --relative >"$tmp_dir/built"
  untracked | comm -13 "$tmp_dir/untracked-before" - >>"$tmp_dir/built"
  drush updatedb --yes
  drush cache:rebuild
  drush config:export --yes
  merge_config "$before" "$(snapshot_config)"

  if [ -s "$tmp_dir/built" ]; then
    with_index add --all --pathspec-from-file="$tmp_dir/built"
  fi
  local tree
  tree=$(with_index write-tree)

  mkdir -p "$OUTPUT_DIR"
  if [ "$tree" != "$(git rev-parse "$head^{tree}")" ]; then
    log "The update changed these files"
    git diff --stat "$head" "$tree"
    git diff --binary "$head" "$tree" >"$OUTPUT_DIR/update.patch"
  else
    log "The update didn't change any files"
  fi

  # Finish as a deployment would, so the tests use the config being committed.
  log "Importing config and running the tests"
  drush config:import --yes
  drush cache:rebuild
  run "${TEST_COMMAND:-$bin_dir/phpunit}"

  echo "$head" >"$OUTPUT_DIR/tested-commit"
  echo "$tree" >"$OUTPUT_DIR/tested-tree"
  log "Tests passed"
}

main "$@"
