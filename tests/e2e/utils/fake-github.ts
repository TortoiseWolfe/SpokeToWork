/**
 * Driving "Continue with GitHub" against the stand-in GitHub that runs in the
 * throwaway E2E stack (docker/e2e-fake-github.mjs).
 */
import { expect, type BrowserContext, type Page } from '@playwright/test';
import { escapeSQL, executeSQLStrict } from './supabase-admin';
import { deleteTestUser } from './test-user-factory';

export const FAKE_GITHUB_URL = 'http://localhost:54399';

export function newGitHubEmail(label: string): string {
  return `e2e-oauth-${label}-${Date.now()}@mailinator.com`;
}

/** Say who this browser is signed in to (the stand-in) GitHub as. */
export async function actAsGitHubUser(
  context: BrowserContext,
  email: string
): Promise<void> {
  await context.addCookies([
    {
      name: 'fake_github_email',
      value: encodeURIComponent(email),
      url: FAKE_GITHUB_URL,
    },
  ]);
}

/** The whole round trip, from the sign-in page to the signed-in profile. */
export async function signInWithGitHub(
  page: Page,
  email: string
): Promise<void> {
  await actAsGitHubUser(page.context(), email);
  await page.goto('/sign-in');
  await page.getByRole('button', { name: 'Continue with GitHub' }).click();
  await page.waitForURL(/\/profile/, { timeout: 45000 });
}

/**
 * Click "Continue with GitHub" and return the address the button sends the
 * browser to, without going there.
 */
export async function captureAuthorizeUrl(page: Page): Promise<string> {
  let authorizeUrl = '';
  await page.route('**/auth/v1/authorize**', async (route) => {
    authorizeUrl = route.request().url();
    await route.abort();
  });
  await page.goto('/sign-in');
  await page.getByRole('button', { name: 'Continue with GitHub' }).click();
  await expect.poll(() => authorizeUrl, { timeout: 15000 }).not.toBe('');
  await page.unroute('**/auth/v1/authorize**');
  return authorizeUrl;
}

/** One hop of a redirect chain: where does this address send the browser? */
export async function redirectTarget(
  context: BrowserContext,
  url: string
): Promise<string> {
  const response = await context.request.get(url, { maxRedirects: 0 });
  const location = response.headers()['location'];
  if (!location) {
    throw new Error(`Expected a redirect, got HTTP ${response.status()}`);
  }
  return new URL(location, url).toString();
}

export async function findUserId(email: string): Promise<string | null> {
  const rows = (await executeSQLStrict(
    `SELECT id FROM auth.users WHERE email = '${escapeSQL(email)}'`
  )) as { id: string }[];
  return rows[0]?.id ?? null;
}

export async function removeGitHubUser(email: string): Promise<void> {
  const id = await findUserId(email);
  if (id) await deleteTestUser(id);
}
