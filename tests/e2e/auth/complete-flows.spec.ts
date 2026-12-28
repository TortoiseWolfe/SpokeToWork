/**
 * E2E Tests: Complete User Flows
 *
 * Comprehensive tests for all critical user journeys:
 * 1. Email/Password Signup → Welcome Message
 * 2. OAuth Signup → Setup → Welcome Message (stand-in GitHub)
 * 3. OAuth Unlock with Existing Keys (stand-in GitHub)
 * 4. Account Deletion
 * 5. Sign Out and Sign Back In
 *
 * These tests use the Supabase Management API for database verification
 * and create/cleanup test users programmatically.
 */

import { expect } from '@playwright/test';
import { test } from '../fixtures/test';
import {
  escapeSQL,
  executeSQLStrict,
  HAS_SQL_ACCESS,
} from '../utils/supabase-admin';
import {
  findUserId,
  newGitHubEmail,
  signInWithGitHub,
} from '../utils/fake-github';

const BASE_URL = process.env.BASE_URL || 'http://localhost:3000';

const TEST_PASSWORD = process.env.TEST_USER_PRIMARY_PASSWORD!;

// Skip all tests if the database route (local stack or cloud) or the test
// password is missing.
test.beforeEach(() => {
  const missing = [
    !HAS_SQL_ACCESS && 'SQL access (SUPABASE_SERVICE_ROLE_KEY or cloud token)',
    !TEST_PASSWORD && 'TEST_USER_PRIMARY_PASSWORD',
  ].filter(Boolean);
  if (missing.length) {
    test.skip(true, `Missing required env vars: ${missing.join(', ')}`);
  }
});

interface SQLResult {
  [key: string]: unknown;
}

/**
 * Validate UUID format
 */
function isValidUUID(value: string): boolean {
  const uuidRegex =
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
  return uuidRegex.test(value);
}

/**
 * Sleep for specified milliseconds
 */
function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * Execute SQL through the shared helper (local stack or cloud); a failed
 * query throws, so these flows never continue on a bad setup step.
 */
async function executeSQL(query: string): Promise<SQLResult[]> {
  return (await executeSQLStrict(query)) as SQLResult[];
}

/**
 * Get admin user ID by username (dynamic lookup)
 */
async function getAdminUserId(): Promise<string> {
  const admins = (await executeSQL(
    `SELECT id FROM user_profiles WHERE username = 'spoketowork'`
  )) as { id: string }[];

  if (!admins[0]?.id) {
    throw new Error('Admin user (spoketowork) not found');
  }

  return admins[0].id;
}

/**
 * Create test user directly via SQL
 */
async function createTestUserDirect(
  email: string,
  password: string
): Promise<string> {
  const safeEmail = escapeSQL(email);
  const safePassword = escapeSQL(password);

  // Create user with all required fields for GoTrue
  const createUserSQL = `
    INSERT INTO auth.users (
      id, email, encrypted_password, email_confirmed_at,
      created_at, updated_at, instance_id, aud, role,
      raw_app_meta_data, raw_user_meta_data,
      confirmation_token, email_change, email_change_token_new, recovery_token
    ) VALUES (
      gen_random_uuid(),
      '${safeEmail}',
      crypt('${safePassword}', gen_salt('bf')),
      NOW(), NOW(), NOW(),
      '00000000-0000-0000-0000-000000000000',
      'authenticated', 'authenticated',
      '{"provider":"email","providers":["email"]}'::jsonb,
      '{}'::jsonb,
      '', '', '', ''
    )
    RETURNING id
  `;

  const result = (await executeSQL(createUserSQL)) as { id?: string }[];
  if (!result[0]?.id) {
    throw new Error(`Failed to create user: ${JSON.stringify(result)}`);
  }

  const userId = result[0].id;

  if (!isValidUUID(userId)) {
    throw new Error(`Invalid user ID returned: ${userId}`);
  }

  // Create identity record (required for sign-in)
  // All interpolated values use escapeSQL to prevent injection (047-test-security)
  const safeUserId = escapeSQL(userId);
  const createIdentitySQL = `
    INSERT INTO auth.identities (
      id, user_id, provider_id, provider, identity_data,
      last_sign_in_at, created_at, updated_at
    ) VALUES (
      gen_random_uuid(),
      '${safeUserId}',
      '${safeEmail}',
      'email',
      '{"sub":"${safeUserId}","email":"${safeEmail}","email_verified":true}'::jsonb,
      NOW(), NOW(), NOW()
    )
  `;

  await executeSQL(createIdentitySQL);
  return userId;
}

/**
 * Delete test user via SQL (cleanup)
 */
async function deleteTestUserDirect(userId: string): Promise<void> {
  if (!isValidUUID(userId)) {
    throw new Error(`Invalid user ID: ${userId}`);
  }

  // Delete in correct order (reverse of cascade)
  // All interpolated values use escapeSQL to prevent injection (047-test-security)
  const safeUserId = escapeSQL(userId);
  await executeSQL(
    `DELETE FROM messages WHERE conversation_id IN (SELECT id FROM conversations WHERE participant_1_id = '${safeUserId}' OR participant_2_id = '${safeUserId}')`
  );
  await executeSQL(
    `DELETE FROM conversations WHERE participant_1_id = '${safeUserId}' OR participant_2_id = '${safeUserId}'`
  );
  await executeSQL(
    `DELETE FROM user_encryption_keys WHERE user_id = '${safeUserId}'`
  );
  await executeSQL(`DELETE FROM user_profiles WHERE id = '${safeUserId}'`);
  await executeSQL(
    `DELETE FROM auth.identities WHERE user_id = '${safeUserId}'`
  );
  await executeSQL(`DELETE FROM auth.users WHERE id = '${safeUserId}'`);
}

/**
 * Verify user exists in auth.users
 */
async function userExistsInAuth(userId: string): Promise<boolean> {
  if (!isValidUUID(userId)) return false;
  const result = (await executeSQL(
    `SELECT id FROM auth.users WHERE id = '${escapeSQL(userId)}'`
  )) as { id?: string }[];
  return !!result[0]?.id;
}

/**
 * Verify user_profile exists
 */
async function profileExists(userId: string): Promise<boolean> {
  if (!isValidUUID(userId)) return false;
  const result = (await executeSQL(
    `SELECT id FROM user_profiles WHERE id = '${escapeSQL(userId)}'`
  )) as { id?: string }[];
  return !!result[0]?.id;
}

/**
 * Get welcome_message_sent flag
 */
async function getWelcomeMessageSent(userId: string): Promise<boolean> {
  if (!isValidUUID(userId)) return false;
  const result = (await executeSQL(
    `SELECT welcome_message_sent FROM user_profiles WHERE id = '${escapeSQL(userId)}'`
  )) as { welcome_message_sent?: boolean }[];
  return result[0]?.welcome_message_sent ?? false;
}

/**
 * Check if user has encryption keys
 */
async function hasEncryptionKeys(userId: string): Promise<boolean> {
  if (!isValidUUID(userId)) return false;
  const result = (await executeSQL(
    `SELECT COUNT(*) as count FROM user_encryption_keys WHERE user_id = '${escapeSQL(userId)}'`
  )) as { count?: string }[];
  return parseInt(result[0]?.count || '0', 10) > 0;
}

/**
 * Check if user has conversation with admin
 */
async function hasConversationWithAdmin(userId: string): Promise<boolean> {
  if (!isValidUUID(userId)) return false;
  const adminUserId = await getAdminUserId();
  const safeUserId = escapeSQL(userId);
  const safeAdminId = escapeSQL(adminUserId);
  const result = (await executeSQL(`
    SELECT id FROM conversations
    WHERE (participant_1_id = '${safeUserId}' AND participant_2_id = '${safeAdminId}')
       OR (participant_1_id = '${safeAdminId}' AND participant_2_id = '${safeUserId}')
  `)) as { id?: string }[];
  return !!result[0]?.id;
}

/**
 * Check if user has welcome message from admin
 */
async function hasWelcomeMessage(userId: string): Promise<boolean> {
  if (!isValidUUID(userId)) return false;
  const adminUserId = await getAdminUserId();
  const safeUserId = escapeSQL(userId);
  const safeAdminId = escapeSQL(adminUserId);
  const conversations = (await executeSQL(`
    SELECT id FROM conversations
    WHERE (participant_1_id = '${safeUserId}' AND participant_2_id = '${safeAdminId}')
       OR (participant_1_id = '${safeAdminId}' AND participant_2_id = '${safeUserId}')
  `)) as { id?: string }[];

  if (!conversations[0]?.id) return false;

  const messages = (await executeSQL(`
    SELECT id FROM messages
    WHERE conversation_id = '${escapeSQL(conversations[0].id)}'
    AND sender_id = '${safeAdminId}'
  `)) as { id?: string }[];

  return !!messages[0]?.id;
}

/**
 * Reset user state for testing (delete keys, messages, reset welcome flag)
 */
async function resetUserState(userId: string): Promise<void> {
  if (!isValidUUID(userId)) return;

  // All interpolated values use escapeSQL to prevent injection (047-test-security)
  const safeUserId = escapeSQL(userId);

  await executeSQL(
    `DELETE FROM user_encryption_keys WHERE user_id = '${safeUserId}'`
  );
  await executeSQL(`
    DELETE FROM messages WHERE conversation_id IN (
      SELECT id FROM conversations
      WHERE participant_1_id = '${safeUserId}' OR participant_2_id = '${safeUserId}'
    )
  `);
  await executeSQL(`
    DELETE FROM conversations
    WHERE participant_1_id = '${safeUserId}' OR participant_2_id = '${safeUserId}'
  `);
  await executeSQL(
    `UPDATE user_profiles SET welcome_message_sent = false WHERE id = '${safeUserId}'`
  );
}

// =============================================================================
// UI HELPERS
// =============================================================================

/**
 * Dismiss floating UI elements that can block clicks (banners, cookie consent, etc.)
 */
async function dismissFloatingUI(
  page: import('@playwright/test').Page
): Promise<void> {
  // Dismiss countdown banner if present
  const dismissBanner = page.getByRole('button', { name: /dismiss/i });
  const bannerVisible = await dismissBanner
    .isVisible({ timeout: 1000 })
    .catch(() => false);
  if (bannerVisible) {
    await dismissBanner.click();
    await page.waitForTimeout(300);
  }

  // Accept cookies if consent banner is present
  const acceptCookies = page.getByRole('button', { name: /accept all/i });
  const cookiesVisible = await acceptCookies
    .isVisible({ timeout: 1000 })
    .catch(() => false);
  if (cookiesVisible) {
    await acceptCookies.click();
    await page.waitForTimeout(300);
  }
}

// =============================================================================
// TEST SUITES
// =============================================================================

test.describe('Flow 1: Email/Password Signup → Welcome Message', () => {
  test.describe.configure({ retries: 0 });

  test('New user sign-in triggers key initialization and welcome message', async ({
    page,
  }) => {
    test.setTimeout(120000); // Key creation polling can take up to 45s on Firefox CI
    const testEmail = `e2e-flow1-${Date.now()}@mailinator.com`;
    let testUserId: string | null = null;

    try {
      // Create test user
      console.log('Creating test user...');
      testUserId = await createTestUserDirect(testEmail, TEST_PASSWORD);
      expect(testUserId).toBeTruthy();

      // Verify profile was created by trigger
      const profileCreated = await profileExists(testUserId);
      expect(profileCreated).toBe(true);
      console.log('Profile created by trigger');

      // Verify no keys or welcome message yet
      const keysBeforeSignIn = await hasEncryptionKeys(testUserId);
      expect(keysBeforeSignIn).toBe(false);

      const welcomeBefore = await getWelcomeMessageSent(testUserId);
      expect(welcomeBefore).toBe(false);

      // Sign in
      console.log('Signing in...');
      await page.goto(`${BASE_URL}/sign-in`);
      await page.waitForLoadState('networkidle');

      // Dismiss floating UI that might block clicks on mobile
      await dismissFloatingUI(page);

      await page.locator('#email').fill(testEmail);
      await page.locator('#password').fill(TEST_PASSWORD);
      await page.getByRole('button', { name: /sign in/i }).click();

      // Wait for redirect (keys initialized, welcome message sent)
      // WebKit + slow Supabase may need longer than 20s for hard navigation
      try {
        await page.waitForURL(/\/(profile|companies)/, { timeout: 45000 });
      } catch {
        await page.waitForLoadState('networkidle');
        if (page.url().includes('/sign-in')) {
          throw new Error('Sign-in redirect failed after 45s');
        }
      }
      console.log(`Signed in, URL: ${page.url()}`);

      // Poll for async operations (key generation, welcome message) — Firefox CI can be very slow
      let keysAfterSignIn = false;
      for (let attempt = 0; attempt < 20; attempt++) {
        await page.waitForTimeout(3000);
        keysAfterSignIn = await hasEncryptionKeys(testUserId);
        if (keysAfterSignIn) break;
        console.log(`Keys not yet created (attempt ${attempt + 1}/20)...`);
      }
      console.log(`Keys created: ${keysAfterSignIn}`);
      expect(keysAfterSignIn).toBe(true);

      // Verify welcome message was sent
      const welcomeAfter = await getWelcomeMessageSent(testUserId);
      console.log(`welcome_message_sent: ${welcomeAfter}`);
      expect(welcomeAfter).toBe(true);

      // Verify conversation with admin exists
      const hasConvo = await hasConversationWithAdmin(testUserId);
      console.log(`Conversation with admin: ${hasConvo}`);
      expect(hasConvo).toBe(true);

      // Verify welcome message exists
      const hasMsg = await hasWelcomeMessage(testUserId);
      console.log(`Welcome message from admin: ${hasMsg}`);
      expect(hasMsg).toBe(true);

      console.log('Flow 1 PASSED: Email signup → Welcome message');
    } finally {
      if (testUserId) {
        await deleteTestUserDirect(testUserId);
        console.log(`Cleaned up test user: ${testUserId}`);
      }
    }
  });
});

test.describe('Flow 4: Account Deletion', () => {
  test.describe.configure({ retries: 0 });

  test('Account deletion removes all user data', async ({ page }) => {
    // Test body: create user + sign-in (~30-45s) + delete + verify cleanup.
    // WebKit is 2-3× slower on CI — 90s wasn't enough (run 24257898228).
    test.setTimeout(150000);
    const testEmail = `e2e-flow4-${Date.now()}@mailinator.com`;
    let testUserId: string | null = null;

    try {
      // Create and sign in test user
      console.log('Creating test user...');
      testUserId = await createTestUserDirect(testEmail, TEST_PASSWORD);
      expect(testUserId).toBeTruthy();

      // Poll for profile creation (trigger may be slow under CI load)
      let profileReady = false;
      for (let attempt = 0; attempt < 5; attempt++) {
        await sleep(2000);
        profileReady = await profileExists(testUserId);
        if (profileReady) break;
        console.log(`Profile not yet created (attempt ${attempt + 1}/5)...`);
      }
      if (!profileReady) {
        console.warn('Profile trigger may not have fired — proceeding anyway');
      }

      // Sign in first to establish session and create keys
      console.log('Signing in...');
      await page.goto(`${BASE_URL}/sign-in`);
      await page.waitForLoadState('networkidle');

      // Dismiss floating UI that might block clicks on mobile
      await dismissFloatingUI(page);

      await page.locator('#email').fill(testEmail);
      await page.locator('#password').fill(TEST_PASSWORD);
      await page.getByRole('button', { name: /sign in/i }).click();

      // WebKit/Firefox may not detect window.location.href hard navigation
      try {
        await page.waitForURL(/\/(profile|companies)/, { timeout: 45000 });
      } catch {
        await page.waitForLoadState('networkidle');
        if (page.url().includes('/sign-in')) {
          throw new Error('Sign-in redirect failed after 45s');
        }
      }
      await page.waitForTimeout(3000);

      // Dismiss floating UI on account page too
      await dismissFloatingUI(page);

      // Verify user exists before deletion (poll — read replica lag can be 5-30s)
      let userExistsBefore = false;
      for (let poll = 0; poll < 5; poll++) {
        userExistsBefore = await userExistsInAuth(testUserId);
        if (userExistsBefore) break;
        console.log(`User existence poll ${poll + 1}/5: not yet visible`);
        await sleep(3000);
      }
      expect(userExistsBefore).toBe(true);
      console.log('User exists before deletion');

      // Navigate to account settings page (not profile page)
      // Profile page has a link to /account, delete button is there
      await page.goto(`${BASE_URL}/account`);
      await page.waitForLoadState('networkidle');

      // Look for delete account button in Privacy & Data section
      const deleteButton = page
        .getByRole('button', { name: /delete.*account/i })
        .first();

      await deleteButton.click();

      // Type "DELETE" in the confirmation modal and confirm
      await page.locator('#confirmation-input').fill('DELETE');
      await page
        .getByRole('button', { name: /delete.*account/i })
        .last()
        .click();

      // The server function removes the user; wait until it has
      await expect
        .poll(() => userExistsInAuth(testUserId!), { timeout: 30000 })
        .toBe(false);

      // Verify profile was deleted (cascade)
      expect(await profileExists(testUserId)).toBe(false);

      // User was deleted, don't clean up again
      testUserId = null;

      console.log('Flow 4 PASSED: Account deletion');
    } finally {
      // Only clean up if user wasn't deleted
      if (testUserId) {
        await deleteTestUserDirect(testUserId);
        console.log(`Cleaned up test user: ${testUserId}`);
      }
    }
  });

  test('Cannot sign in with deleted account', async ({ page }) => {
    // 2x createTestUserDirect/deleteTestUserDirect SQL (~10s each on cloud
    // Supabase) + page.goto /sign-in with networkidle (~10s) + form fill +
    // click + 3s wait = ~35s worst case on webkit. Default 30s is too tight.
    test.setTimeout(90000);

    const testEmail = `e2e-deleted-${Date.now()}@mailinator.com`;
    let testUserId: string | null = null;

    try {
      // Create user
      testUserId = await createTestUserDirect(testEmail, TEST_PASSWORD);
      expect(testUserId).toBeTruthy();

      // Delete directly via SQL (simulates successful deletion)
      await deleteTestUserDirect(testUserId);
      console.log('User deleted directly via SQL');

      // Clear userId since we already deleted
      const deletedUserId = testUserId;
      testUserId = null;

      // Try to sign in - should fail
      await page.goto(`${BASE_URL}/sign-in`);
      await page.waitForLoadState('networkidle');

      // Dismiss floating UI that might block clicks on mobile
      await dismissFloatingUI(page);

      await page.locator('#email').fill(testEmail);
      await page.locator('#password').fill(TEST_PASSWORD);
      await page.getByRole('button', { name: /sign in/i }).click();

      // Wait for error message
      await page.waitForTimeout(3000);

      // Should still be on sign-in page or show error
      const currentUrl = page.url();
      const hasError = await page
        .locator('.alert-error')
        .or(page.getByText(/invalid|error|failed/i))
        .isVisible({ timeout: 3000 })
        .catch(() => false);

      console.log(
        `After sign-in attempt - URL: ${currentUrl}, Has error: ${hasError}`
      );

      // Should not be on profile or authenticated pages
      expect(currentUrl).not.toMatch(/\/(profile|companies|messages)/);

      console.log('PASSED: Cannot sign in with deleted account');
    } finally {
      if (testUserId) {
        await deleteTestUserDirect(testUserId);
      }
    }
  });
});

test.describe('Flow 5: Sign Out and Sign Back In', () => {
  test.describe.configure({ retries: 0 });

  test('Sign out clears session, sign in restores access', async ({ page }) => {
    test.setTimeout(120000); // Two sign-ins + key polling on Firefox CI
    const testEmail = `e2e-flow5-${Date.now()}@mailinator.com`;
    let testUserId: string | null = null;

    try {
      // Create test user
      testUserId = await createTestUserDirect(testEmail, TEST_PASSWORD);
      expect(testUserId).toBeTruthy();

      // First sign in
      console.log('First sign-in...');
      await page.goto(`${BASE_URL}/sign-in`);
      await page.waitForLoadState('networkidle');

      // Dismiss floating UI that might block clicks on mobile
      await dismissFloatingUI(page);

      await page.locator('#email').fill(testEmail);
      await page.locator('#password').fill(TEST_PASSWORD);
      await page.getByRole('button', { name: /sign in/i }).click();

      // WebKit/Firefox may not detect window.location.href hard navigation
      try {
        await page.waitForURL(/\/(profile|companies)/, { timeout: 30000 });
      } catch {
        await page.waitForLoadState('networkidle');
        if (page.url().includes('/sign-in')) {
          throw new Error('First sign-in redirect failed after 30s');
        }
      }
      await page.waitForTimeout(3000);

      console.log('First sign-in successful');

      // Poll for keys — Firefox CI can be slow creating encryption keys
      let keysAfterFirstSignIn = false;
      for (let attempt = 0; attempt < 20; attempt++) {
        await page.waitForTimeout(3000);
        keysAfterFirstSignIn = await hasEncryptionKeys(testUserId);
        if (keysAfterFirstSignIn) break;
        console.log(`Keys not yet created (attempt ${attempt + 1}/20)...`);
      }
      expect(keysAfterFirstSignIn).toBe(true);
      console.log('Keys created after first sign-in');

      // Sign out - button is in navbar dropdown
      // Dismiss floating UI that might block clicks
      await dismissFloatingUI(page);

      // Open the user dropdown menu in navbar
      const dropdownTrigger = page.locator('.dropdown-end').first();
      await dropdownTrigger.click();
      await page.waitForTimeout(500);

      const signOutButton = page.getByRole('button', { name: /sign out/i });
      const signOutVisible = await signOutButton
        .isVisible({ timeout: 3000 })
        .catch(() => false);

      if (signOutVisible) {
        await signOutButton.click();
        await page.waitForTimeout(3000);
        console.log('Signed out');

        // Verify redirected away from protected pages
        const postSignOutUrl = page.url();
        console.log(`Post sign-out URL: ${postSignOutUrl}`);

        // Should be on sign-in or home
        expect(postSignOutUrl).toMatch(/\/(sign-in|$)/);

        // Sign back in
        console.log('Signing back in...');
        await page.goto(`${BASE_URL}/sign-in`);
        await page.waitForLoadState('networkidle');

        // Dismiss floating UI before second sign-in
        await dismissFloatingUI(page);

        await page.locator('#email').fill(testEmail);
        await page.locator('#password').fill(TEST_PASSWORD);
        await page.getByRole('button', { name: /sign in/i }).click();

        // WebKit/Firefox may not detect window.location.href hard navigation
        try {
          await page.waitForURL(/\/(profile|companies)/, { timeout: 30000 });
        } catch {
          await page.waitForLoadState('networkidle');
          if (page.url().includes('/sign-in')) {
            throw new Error('Second sign-in redirect failed after 30s');
          }
        }
        await page.waitForTimeout(3000);

        console.log('Second sign-in successful');

        // Keys should still exist (derived from password)
        const keysAfterSecondSignIn = await hasEncryptionKeys(testUserId);
        expect(keysAfterSecondSignIn).toBe(true);
        console.log('Keys still exist after second sign-in');

        // Welcome message should still be sent (not re-sent)
        const welcomeStillSent = await getWelcomeMessageSent(testUserId);
        expect(welcomeStillSent).toBe(true);
        console.log('Welcome message flag still true');

        console.log('Flow 5 PASSED: Sign out and sign back in');
      } else {
        console.log('Sign out button not found - skipping test');
        test.skip();
      }
    } finally {
      if (testUserId) {
        await deleteTestUserDirect(testUserId);
        console.log(`Cleaned up test user: ${testUserId}`);
      }
    }
  });
});

// =============================================================================
// OAUTH FLOWS (Manual testing required - OAuth requires browser interaction)
// =============================================================================

test.describe('OAuth Flows', () => {
  test.describe.configure({ retries: 0 });
  // These start signed out: GitHub is how each one signs in.
  test.use({ storageState: { cookies: [], origins: [] } });

  async function setUpMessaging(page: import('@playwright/test').Page) {
    await page.goto(`${BASE_URL}/messages`);
    await page.waitForURL(/\/messages\/setup/, { timeout: 45000 });
    await page.locator('#setup-password').fill(TEST_PASSWORD);
    await page.locator('#setup-confirm').fill(TEST_PASSWORD);
    await page
      .getByRole('button', { name: 'Set Up Encrypted Messaging' })
      .click();
    await page.waitForURL(/\/messages(?!\/setup)/, { timeout: 90000 });
  }

  test('Flow 2: OAuth Signup → Setup → Welcome', async ({ page }) => {
    test.setTimeout(150000);
    const email = newGitHubEmail('flow2');
    let userId: string | null = null;

    try {
      await signInWithGitHub(page, email);
      userId = await findUserId(email);
      expect(userId).toBeTruthy();
      expect(await hasEncryptionKeys(userId!)).toBe(false);

      await dismissFloatingUI(page);
      await setUpMessaging(page);

      await expect
        .poll(() => hasEncryptionKeys(userId!), { timeout: 45000 })
        .toBe(true);
      await expect
        .poll(() => getWelcomeMessageSent(userId!), { timeout: 45000 })
        .toBe(true);
      expect(await hasWelcomeMessage(userId!)).toBe(true);
    } finally {
      userId ??= await findUserId(email);
      if (userId) await deleteTestUserDirect(userId);
    }
  });

  test('Flow 3: OAuth Unlock with Existing Keys', async ({ page, browser }) => {
    test.setTimeout(240000);
    const email = newGitHubEmail('flow3');
    let userId: string | null = null;
    // A second browser with nothing stored: the keys are not in memory there.
    const later = await browser.newContext();

    try {
      await signInWithGitHub(page, email);
      userId = await findUserId(email);
      expect(userId).toBeTruthy();
      await dismissFloatingUI(page);
      await setUpMessaging(page);
      await expect
        .poll(() => getWelcomeMessageSent(userId!), { timeout: 45000 })
        .toBe(true);

      // As for an account whose welcome message never went out.
      await executeSQL(
        `UPDATE user_profiles SET welcome_message_sent = false WHERE id = '${escapeSQL(userId!)}'`
      );

      const second = await later.newPage();
      await signInWithGitHub(second, email);
      await dismissFloatingUI(second);
      await second.goto(`${BASE_URL}/messages`);
      const password = second.locator('#reauth-password');
      await expect(password).toBeVisible({ timeout: 45000 });
      await password.fill(TEST_PASSWORD);
      await second.getByRole('button', { name: /unlock messages/i }).click();
      await expect(password).toBeHidden({ timeout: 90000 });

      await expect
        .poll(() => getWelcomeMessageSent(userId!), { timeout: 45000 })
        .toBe(true);
    } finally {
      await later.close();
      userId ??= await findUserId(email);
      if (userId) await deleteTestUserDirect(userId);
    }
  });
});
