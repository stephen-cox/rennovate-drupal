#!/usr/bin/env bash
##
# End to end tests for the update scripts, using a real Drupal site.
#
# Needs PHP, Composer, Git and an empty MySQL or MariaDB database. The database
# is wiped. Set DB_HOST, DB_PORT, DB_NAME, DB_USER and DB_PASSWORD to override
# the defaults in fixture/site/web/sites/default/settings.php.
#
# The site and its Git repositories are created in a temporary directory, which is
# left in place afterwards.
#
# Runs every group of tests by default. Pass the names of groups to only run
# those. To run groups at the same time, give each a different DB_NAME and
# TEST_PORT. The groups are: config dump failure edits drift subdirectory
#
# The site has a module with two versions. Version 1.1.0 has an update hook that
# renames a setting from "limit" to "max_items", and changes a scaffold file.
set -euo pipefail

tests_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
scripts_dir=$(dirname "$tests_dir")/scripts
work=$(mktemp -d)
trap '[ -z "${server:-}" ] || kill "$server"; echo "Test files: $work"' EXIT

export COMPOSER_ALLOW_SUPERUSER=1
export GIT_AUTHOR_NAME=Tester GIT_AUTHOR_EMAIL=tester@example.com
export GIT_COMMITTER_NAME=Tester GIT_COMMITTER_EMAIL=tester@example.com
# CI variables from the pipeline running these tests must not be picked up.
unset CI_MERGE_REQUEST_TARGET_BRANCH_NAME CI_MERGE_REQUEST_SOURCE_BRANCH_NAME
unset CI_MERGE_REQUEST_SOURCE_BRANCH_SHA CI_PROJECT_URL
unset GITHUB_BASE_REF GITHUB_HEAD_REF DB_DUMP
export TARGET_BRANCH=main PUSH_BRANCH=renovate/example
port=${TEST_PORT:-8888}
export DTT_BASE_URL="http://127.0.0.1:$port"

site=$work/site
out=$site/drupal-update-output
config=config/sync/example_module.settings.yml
new_config_active='test "$(vendor/bin/drush config:get example_module.settings max_items --format=string)" = 10'
export TEST_COMMAND=$new_config_active
passed=0
failed=0
remotes=0

quiet() { "$@" >"$work/log" 2>&1 || { cat "$work/log"; return 1; }; }

check() {
  local description=$1
  shift
  if "$@" >/dev/null 2>&1; then
    echo "  ok - $description"
    passed=$((passed + 1))
  else
    echo "  NOT OK - $description"
    failed=$((failed + 1))
  fi
}

not() { ! "$@"; }

# Runs the update script, storing its exit code in $status.
update() {
  status=0
  "$scripts_dir/drupal-update.sh" >"$work/log" 2>&1 || status=$?
  if [ "$status" -ne "${expected_status:-0}" ]; then
    cat "$work/log"
  fi
}

push() {
  env --unset=GIT_AUTHOR_NAME --unset=GIT_AUTHOR_EMAIL \
    PUSH_URL="$(git remote get-url origin)" "$scripts_dir/push-update.sh" >"$work/log" 2>&1 || { cat "$work/log"; return 1; }
}

changed_files() { git apply --numstat "$out/update.patch" | cut -f3; }
patch_has() { changed_files | grep -qx "$1"; }
file_count() { changed_files | wc -l; }
log_has() { grep -q "$1" "$work/log"; }

# Starts a new update branch containing the commit Renovate would make, and a new
# remote to push it to.
renovate() {
  git checkout --quiet --force -B renovate/example "${1:-main}"
  cp "$work/updated.lock" composer.lock
  git commit --quiet --all --message 'Update example/example_module to 1.1.0'
  remotes=$((remotes + 1))
  git init --quiet --bare "$work/origin-$remotes.git"
  git remote set-url origin "$work/origin-$remotes.git"
  git push --quiet origin main renovate/example
  git fetch --quiet --prune
}

test_config() {
  echo '# Site installed from config, with Drupal Test Traits'
  renovate
  TEST_COMMAND='' update
  check 'runs the Drupal Test Traits tests' log_has 'OK (2 tests'
  check 'succeeds' [ "$status" -eq 0 ]
  check 'includes the config changed by the update hook' patch_has "$config"
  check 'includes the changed scaffold file' patch_has web/example-scaffold.txt
  check 'includes nothing else' [ "$(file_count)" -eq 2 ]
  check 'does not commit anything' [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/renovate/example)" ]
  check 'stays on the branch' [ "$(git symbolic-ref --short HEAD)" = renovate/example ]

  echo '# Pushing the result'
  push
  git fetch --quiet
  git checkout --quiet --force origin/renovate/example
  check 'commits the new config' grep -q 'max_items: 10' "$config"
  check 'removes the old config' not grep -q 'limit' "$config"
  check 'uses the bot as the author' [ "$(git log -1 --format='%ae %ce')" = 'drupal-update@bot.invalid drupal-update@bot.invalid' ]
  update
  check 'skips the commit it made' log_has 'already been tested'
  check 'produces nothing to push' [ ! -e "$out/update.patch" ]
  FORCE_UPDATE=1 update
  check 'finds no more changes when forced to run' [ ! -e "$out/update.patch" ]
  check 'still runs the tests' [ -f "$out/tested-commit" ]
}

test_dump() {
  echo '# Site created from a database dump'
  renovate
  DB_DUMP=dump.sql.gz update
  check 'succeeds' [ "$status" -eq 0 ]
  check 'includes the config changed by the update hook' patch_has "$config"
  check 'includes nothing else' [ "$(file_count)" -eq 2 ]

  echo '# Site created with a custom command'
  renovate
  SETUP_COMMAND='vendor/bin/drush sql:drop -y && zcat dump.sql.gz | $(vendor/bin/drush sql:connect)' update
  check 'succeeds' [ "$status" -eq 0 ]
  check 'includes the config changed by the update hook' patch_has "$config"
}

test_failure() {
  echo '# Failing tests'
  renovate
  expected_status=1 TEST_COMMAND='exit 1' update
  check 'fails' [ "$status" -ne 0 ]
  check 'keeps the patch for debugging' [ -f "$out/update.patch" ]
  check 'does not mark the commit as tested' [ ! -e "$out/tested-commit" ]
  check 'refuses to push' not push

  echo '# Failing before the update is applied'
  renovate
  expected_status=1 SETUP_COMMAND='exit 1' update
  check 'fails' [ "$status" -ne 0 ]
  check 'goes back to the branch' [ "$(git symbolic-ref --short HEAD)" = renovate/example ]
  check 'produces nothing to push' [ ! -e "$out/update.patch" ]

  echo '# Branch changed while the tests were running'
  renovate
  update
  git commit --quiet --allow-empty --message 'Someone else pushed'
  git push --quiet origin HEAD:renovate/example
  push
  check 'pushes nothing' [ "$(git ls-remote origin renovate/example | cut -f1)" = "$(git rev-parse HEAD)" ]
}

test_edits() {
  echo '# Config edited by hand on the branch'
  renovate
  sed -i "s/^name: .*/name: 'Edited by hand'/" config/sync/system.site.yml
  git commit --quiet --all --message 'Edit config'
  update
  check 'succeeds' [ "$status" -eq 0 ]
  check 'includes the config changed by the update hook' patch_has "$config"
  check 'does not revert the edit' not patch_has config/sync/system.site.yml
  check 'runs the tests with the edit' [ "$(vendor/bin/drush config:get system.site name --format=string)" = 'Edited by hand' ]

  echo '# Same config changed by the update and by hand'
  renovate
  update
  push
  git fetch --quiet
  git reset --quiet --hard origin/renovate/example
  sed -i 's/^greeting: .*/greeting: Welcome/' "$config"
  git commit --quiet --all --message 'Edit config next to the updated setting'
  update
  check 'succeeds' [ "$status" -eq 0 ]
  check 'warns about the file' log_has "WARNING: $config was changed"
  check 'keeps the version on the branch' [ ! -e "$out/update.patch" ]
  check 'runs the tests with it' [ "$(vendor/bin/drush config:get example_module.settings greeting --format=string)" = Welcome ]
}

test_drift() {
  echo '# Config that was already out of date'
  git checkout --quiet --force -B drifted main
  echo 'unused_setting: true' >>config/sync/system.site.yml
  git commit --quiet --all --message 'Config that does not match an export'
  renovate drifted
  TARGET_BRANCH=drifted update
  check 'succeeds' [ "$status" -eq 0 ]
  check 'includes the config changed by the update hook' patch_has "$config"
  check 'leaves out the unrelated config' [ "$(file_count)" -eq 2 ]
}

test_subdirectory() {
  echo '# Merged results pipeline'
  renovate
  git checkout --quiet --detach main
  git commit --quiet --allow-empty --message 'Something else merged first'
  git merge --quiet --no-edit renovate/example
  CI_MERGE_REQUEST_SOURCE_BRANCH_SHA=$(git rev-parse renovate/example) update
  check 'succeeds' [ "$status" -eq 0 ]
  check 'tests the branch rather than the merge' [ "$(cat "$out/tested-commit")" = "$(git rev-parse renovate/example)" ]
  push
  git fetch --quiet
  check 'pushes the result' [ "$(git rev-parse 'origin/renovate/example^{tree}')" = "$(cat "$out/tested-tree")" ]

  echo '# Site in a subdirectory of the repository'
  renovate
  mkdir "$work/parent"
  git archive main | (mkdir "$work/parent/app" && tar -x -C "$work/parent/app")
  cd "$work/parent"
  git init --quiet --initial-branch=main
  git add --all
  git commit --quiet --message 'Create site'
  git init --quiet --bare "$work/parent.git"
  git remote add origin "$work/parent.git"
  git checkout --quiet -b renovate/example
  cp "$work/updated.lock" app/composer.lock
  git commit --quiet --all --message 'Update example/example_module to 1.1.0'
  git push --quiet origin main renovate/example
  cd app
  out=$work/parent/app/drupal-update-output
  update
  check 'succeeds' [ "$status" -eq 0 ]
  check 'includes the changed config' patch_has "app/$config"
  check 'includes the changed scaffold file' patch_has app/web/example-scaffold.txt
  check 'includes nothing else' [ "$(file_count)" -eq 2 ]
  push
  git fetch --quiet
  check 'pushes the result' [ "$(git rev-parse 'origin/renovate/example^{tree}')" = "$(cat "$out/tested-tree")" ]
}

echo '# Creating the site'
mkdir "$site"
cp -R "$tests_dir/fixture/site/." "$tests_dir/fixture/packages" "$site/"
cd "$site"
mv gitignore .gitignore
quiet composer update --with example/example_module:1.0.0 --no-interaction --no-progress
quiet vendor/bin/drush site:install minimal --yes
quiet vendor/bin/drush pm:install example_module --yes
quiet vendor/bin/drush config:export --yes
quiet vendor/bin/drush sql:dump --gzip --result-file="$site/dump.sql"
chmod -R u+w web/sites
git init --quiet --initial-branch=main
git add --all
git commit --quiet --message 'Create site'
git remote add origin "$work/origin.git"
cp composer.lock "$work/old.lock"
# Renovate runs Composer like this, without plugins or scripts.
quiet composer update example/example_module:1.1.0 --with-dependencies --no-install \
  --no-interaction --no-scripts --no-autoloader --no-plugins
mv composer.lock "$work/updated.lock"
cp "$work/old.lock" composer.lock

php -S "127.0.0.1:$port" -t "$site/web" "$site/web/.ht.router.php" >"$work/server.log" 2>&1 &
server=$!

[ $# -gt 0 ] || set -- config dump failure edits drift subdirectory
for group in "$@"; do
  "test_$group"
done

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
