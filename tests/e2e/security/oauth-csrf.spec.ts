// Security Hardening: OAuth CSRF Attack E2E Test
// Feature 017 - Task T014
// Purpose: Test OAuth CSRF protection prevents session hijacking
//
// The `state` check is not in this app's own code. The sign-in service signs the
// `state` it sends to GitHub and refuses a callback whose state is missing or
// altered. That is checked below against a stand-in GitHub.

import { expect, type Page } from '@playwright/test';
import { test } from '../fixtures/test';
import {
  actAsGitHubUser,
  captureAuthorizeUrl,
  newGitHubEmail,
  redirectTarget,
  removeGitHubUser,
  signInWithGitHub,
} from '../utils/fake-github';

const API_URL = process.env.NEXT_PUBLIC_SUPABASE_URL;

async function expectSignedOut(page: Page): Promise<void> {
  await page.goto('/profile');
  await expect(page).toHaveURL(/sign-in/, { timeout: 15000 });
}

test.describe('OAuth CSRF Protection - REQ-SEC-002', () => {
  test.use({ storageState: { cookies: [], origins: [] } });

  test('should reject OAuth callback with modified state parameter', async ({
    page,
    context,
  }) => {
    const modified = 'attacker-controlled-state-token-12345';
    const target = await redirectTarget(
      context,
      `${API_URL}/auth/v1/callback?code=test-code&state=${modified}`
    );
    expect(new URL(target).searchParams.get('error_description')).toBe(
      'OAuth callback with invalid state'
    );

    await page.goto(`/auth/callback?code=test-code&state=${modified}`);
    await expect(page).toHaveURL(/sign-in/, { timeout: 15000 });
    await expectSignedOut(page);
  });

  test('should prevent OAuth callback without state parameter', async ({
    page,
    context,
  }) => {
    const target = await redirectTarget(
      context,
      `${API_URL}/auth/v1/callback?code=test-code`
    );
    expect(new URL(target).searchParams.get('error_description')).toBe(
      'OAuth state parameter missing'
    );

    await page.goto('/auth/callback?code=test-code');
    await expect(page).toHaveURL(/sign-in/, { timeout: 15000 });
    await expectSignedOut(page);
  });

  test('should reject reused state token (replay attack)', async ({
    page,
    context,
  }) => {
    test.skip(
      true,
      'Not run yet: waits on a sign-in design decision (issue 157)'
    );
    // This test simulates an attacker trying to replay a captured OAuth state token

    // Step 1: Legitimate user initiates OAuth flow
    await page.goto('/sign-in');

    let capturedState: string | null = null;

    page.on('request', (request) => {
      const url = new URL(request.url());
      if (url.pathname.includes('/auth/callback')) {
        capturedState = url.searchParams.get('state');
      }
    });

    const githubButton = page.locator('button:has-text("Sign in with GitHub")');
    await githubButton.click();

    // Wait briefly for state to be generated
    await page.waitForTimeout(1000);

    // Step 2: If we captured a state, try to reuse it
    if (capturedState) {
      // First callback (should succeed)
      await page.goto(`/auth/callback?code=code1&state=${capturedState}`);
      await page.waitForTimeout(500);

      // Second callback with same state (should fail - replay attack)
      await page.goto(`/auth/callback?code=code2&state=${capturedState}`);

      // Should see error about state already used
      await expect(
        page.locator('text=/state.*used|invalid.*state/i')
      ).toBeVisible({
        timeout: 3000,
      });
    }
  });

  test('should timeout expired state tokens', async ({ page }) => {
    const authorizeUrl = await captureAuthorizeUrl(page);
    await actAsGitHubUser(page.context(), newGitHubEmail('expiry'));
    const toGitHub = new URL(
      await redirectTarget(page.context(), authorizeUrl)
    );

    const state = toGitHub.searchParams.get('state');
    expect(state).toBeTruthy();

    // The state is a signed token that carries its own end time: five minutes.
    const claims = JSON.parse(
      Buffer.from(state!.split('.')[1], 'base64url').toString()
    ) as { exp: number };
    const secondsLeft = claims.exp - Date.now() / 1000;
    expect(secondsLeft).toBeGreaterThan(0);
    expect(secondsLeft).toBeLessThanOrEqual(330);
  });

  test('should validate state session ownership', async ({ browser }) => {
    test.skip(
      true,
      'Not run yet: waits on a sign-in design decision (issue 157)'
    );
    // Simulate CSRF attack: Attacker initiates OAuth, victim completes it

    // Attacker's browser session
    const attackerContext = await browser.newContext();
    const attackerPage = await attackerContext.newPage();

    // Victim's browser session
    const victimContext = await browser.newContext();
    const victimPage = await victimContext.newPage();

    // Attacker starts OAuth flow
    await attackerPage.goto('/sign-in');

    let attackerState: string | null = null;

    attackerPage.on('request', (request) => {
      const url = new URL(request.url());
      if (url.pathname.includes('/auth/callback')) {
        attackerState = url.searchParams.get('state');
      }
    });

    const attackerGithubBtn = attackerPage.locator(
      'button:has-text("Sign in with GitHub")'
    );
    await attackerGithubBtn.click();
    await attackerPage.waitForTimeout(1000);

    // Attacker tricks victim into completing OAuth with attacker's state
    if (attackerState) {
      await victimPage.goto(
        `/auth/callback?code=victim-code&state=${attackerState}`
      );

      // Should fail due to session mismatch
      await expect(
        victimPage.locator('text=/session.*mismatch|invalid.*state/i')
      ).toBeVisible({
        timeout: 3000,
      });

      // Victim should NOT be signed in as attacker
      await victimPage.goto('/profile');
      await expect(victimPage).toHaveURL(/sign-in/);
    }

    // Cleanup
    await attackerContext.close();
    await victimContext.close();
  });
});
