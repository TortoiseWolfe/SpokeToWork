import { expect } from '@playwright/test';
import { test } from './fixtures/test';

test.describe('Mobile Dropdown Menu Screenshots', () => {
  // Hamburger menu uses md:hidden — only visible below 768px
  test.use({ viewport: { width: 390, height: 844 } });

  test('should capture dropdown menu on mobile', async ({ page }) => {
    // Navigate to the home page
    await page.goto('/');

    // Wait for page to load
    await page.waitForLoadState('networkidle');

    // Find the mobile hamburger menu
    const menuButton = page.getByRole('button', { name: 'Navigation menu' });

    // Take screenshot before opening
    await page.screenshot({
      path: 'screenshots/mobile-dropdown-closed.png',
      fullPage: false,
    });

    // Open the dropdown
    await menuButton.click();

    // Wait for dropdown to be visible
    await page.waitForTimeout(500); // Animation time

    // Take screenshot with dropdown open
    await page.screenshot({
      path: 'screenshots/mobile-dropdown-open.png',
      fullPage: false,
    });

    // Verify dropdown is visible
    const dropdownMenu = page
      .locator('.dropdown', { has: menuButton })
      .locator('.dropdown-content.menu');
    await expect(dropdownMenu).toBeVisible();
  });
});
