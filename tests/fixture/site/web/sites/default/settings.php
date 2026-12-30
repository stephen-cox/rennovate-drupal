<?php

/**
 * @file
 * Settings for the test site. The database details come from the environment.
 */

$databases['default']['default'] = [
  'driver' => 'mysql',
  'host' => getenv('DB_HOST') ?: '127.0.0.1',
  'port' => getenv('DB_PORT') ?: '3306',
  'database' => getenv('DB_NAME') ?: 'drupal_update',
  'username' => getenv('DB_USER') ?: 'drupal',
  'password' => getenv('DB_PASSWORD') ?: 'drupal',
  'prefix' => '',
];
$settings['hash_salt'] = 'test-site-only';
$settings['config_sync_directory'] = '../config/sync';
