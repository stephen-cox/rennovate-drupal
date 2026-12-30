<?php

namespace Drupal\Tests\example_tests\ExistingSite;

use weitzman\DrupalTestTraits\ExistingSiteBase;

/**
 * Tests the site after the example module has been updated.
 */
class ExampleModuleTest extends ExistingSiteBase {

  /**
   * Tests that the site is using the config changed by the update hook.
   */
  public function testUpdatedConfigIsActive(): void {
    $config = \Drupal::config('example_module.settings');
    $this->assertSame(10, $config->get('max_items'));
    $this->assertNull($config->get('limit'));
  }

  /**
   * Tests that the site works in a browser.
   */
  public function testUserCanLogIn(): void {
    $this->drupalLogin($this->createUser());
    $this->assertSession()->statusCodeEquals(200);
  }

}
