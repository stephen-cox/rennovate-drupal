# Renovate for Drupal

Tools for keeping Drupal sites up to date with [Renovate](https://docs.renovatebot.com/),
on GitHub and GitLab.

Renovate only updates `composer.json` and `composer.lock`. A Drupal update often
needs more than that: database updates have to be run, and any config they change
has to be exported and committed. The scripts here do that for each branch
Renovate creates, then run the site's tests.

**Status:** the scripts and the Renovate preset work and are tested. Job templates
for GitHub and GitLab haven't been added yet.

- [Renovate preset](#renovate-preset)
- [How the scripts work](#how-the-scripts-work)
- [Using the scripts](#using-the-scripts)
- [Composer settings](#composer-settings)
- [Running the tests](#running-the-tests)

## Renovate preset

Add this to the site's `renovate.json`:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["github>stephen-cox/rennovate-drupal"]
}
```

| Update | When | Branch |
| --- | --- | --- |
| Drupal core, minor and patch | As soon as it's released | `renovate/drupal-core` |
| Everything else, minor and patch | Mondays, all together | `renovate/packages` |
| Security fixes | Straight away, one per package | `renovate/packagist-…-vulnerability` |
| Major versions | After approval in the dependency dashboard | One per package |

- Security fixes use [OSV](https://osv.dev/), which includes Drupal's advisories
  for contributed modules. Only packages listed in `composer.json` are checked.
- Core security releases may arrive as ordinary core updates, which is why core
  doesn't have a schedule.
- Only Composer packages are updated. To add other types, set
  [`enabledManagers`](https://docs.renovatebot.com/configuration-options/#enabledmanagers)
  in the site's own config.
- Updating a branch means building the site again, so branches are only rebased
  when they conflict. If the Monday branch conflicts on another day, tick the
  rebase box on it or wait until Monday.
- Renovate has to run every day for this to work, not only on Mondays.

## How the scripts work

`scripts/drupal-update.sh` runs on a branch created by Renovate. It:

1. Builds the site using the code from before the update.
2. Switches to the updated code and runs the database updates.
3. Exports config, and works out which changes came from the update.
4. Imports the resulting config and runs the tests, as a deployment would.

`scripts/push-update.sh` then commits the changes to the branch. It runs as a
separate job, so that the push token is never available to code from the packages
being updated.

The order matters. If the site is created using the updated code, Drupal treats
the new update hooks as already run and skips them. If config is imported before
it has been exported, the changes made by the update hooks are undone. In both
cases the tests can still pass.

The commit is marked as tested, so the pipeline it starts doesn't build the site
again.

### Config changes

Only config changed by the update is committed:

- Config that was already out of date is left alone, with a warning.
- Config edited by hand on the branch is kept. If the update changes the same
  part of a file, the branch's version is used, with a warning.

## Using the scripts

You need:

- Git 2.40 or later, Bash and Composer.
- Drush, installed by the site.
- A MySQL or MariaDB database that the site is already configured to use. **Its
  contents will be replaced.**

Check out the update branch with its full history, then run this from the root of
the Drupal project:

```shell
TARGET_BRANCH=main /path/to/scripts/drupal-update.sh
```

Nothing is committed. The changes are left in the working tree, and saved to
`drupal-update-output/update.patch`. Add `drupal-update-output` to the site's
`.gitignore`.

By default the site is installed from its exported config. To start from a
database dump instead, set `DB_DUMP` to the path of a `.sql` or `.sql.gz` file.

Projects with their own build tasks can use those:

```shell
export BUILD_COMMAND='robo job:build'
export SETUP_COMMAND='robo job:setup-drupal'
export TEST_COMMAND='robo job:existing-site-tests'
```

All the settings are described at the top of each script.

## Composer settings

### PHP version

Set the PHP version the site runs on in `composer.json`. Otherwise Renovate uses
the latest PHP, and can choose packages that don't work on the site's version:

```json
{
    "config": {
        "platform": {"php": "8.3.6"}
    }
}
```

### Security blocking

Composer 2.10 and later won't update to a package that has a known security
advisory. That includes packages Drupal core depends on, so an advisory for one
of those can stop Renovate from updating core at all.

To avoid that, turn off blocking in the site's `composer.json`. `composer audit`
still reports the advisories:

```json
{
    "config": {
        "policy": {
            "advisories": {"block": false}
        }
    }
}
```

## Running the tests

The tests create a small Drupal site and simulate updates to it. They need an
empty MySQL or MariaDB database, **which will be wiped**:

```shell
DB_NAME=drupal_update DB_USER=drupal DB_PASSWORD=drupal tests/run.sh
```
