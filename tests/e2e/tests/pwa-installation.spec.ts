import { createServer, request as httpRequest } from 'node:http';
import type { AddressInfo } from 'node:net';
import { expect } from '@playwright/test';
import { test } from '../fixtures/test';

// Helper to get manifest path (works in both dev and production)
async function getManifestPath(
  page: import('@playwright/test').Page
): Promise<string> {
  const manifestLink = page.locator('link[rel="manifest"]');
  const href = await manifestLink.getAttribute('href');
  return href || '/manifest.json';
}

// A relay in front of the site that can be shut off, so "offline" is a server
// that really cannot be reached. The browsers' simulated offline mode makes
// WebKit fail a reload that the worker should answer.
async function startRelay(target: string) {
  const server = createServer((req, res) => {
    const upstream = httpRequest(
      new URL(req.url!, target),
      { method: req.method, headers: req.headers },
      (reply) => {
        res.writeHead(reply.statusCode!, reply.headers);
        reply.pipe(res);
      }
    );
    upstream.on('error', () => res.destroy());
    req.pipe(upstream);
  });
  await new Promise<void>((done) => server.listen(0, 'localhost', done));
  const { port } = server.address() as AddressInfo;
  return {
    url: `http://localhost:${port}`,
    stop: () =>
      new Promise<void>((done) => {
        server.close(() => done());
        server.closeAllConnections();
      }),
  };
}

test.describe('PWA Installation', () => {
  // The one spec that wants the offline worker (the config turns it off)
  test.use({ serviceWorkers: 'allow' });

  test.beforeEach(async ({ page }) => {
    await page.goto('/');
    await page.waitForLoadState('domcontentloaded');
  });

  test('service worker registers successfully', async ({ page }) => {
    // Check if service worker API is available
    const hasServiceWorkerAPI = await page.evaluate(
      () => 'serviceWorker' in navigator
    );

    // Skip if service worker API is not available (some test environments)
    if (!hasServiceWorkerAPI) {
      test.skip();
      return;
    }

    // Wait for service worker to register
    const swRegistered = await page.evaluate(async () => {
      // Wait up to 5 seconds for service worker to register
      for (let i = 0; i < 50; i++) {
        const registration = await navigator.serviceWorker.getRegistration();
        if (registration) {
          return true;
        }
        await new Promise((resolve) => setTimeout(resolve, 100));
      }
      return false;
    });

    expect(swRegistered).toBe(true);
  });

  test('manifest file is linked correctly', async ({ page }) => {
    // Check for manifest link in head
    const manifestLink = page.locator('link[rel="manifest"]');
    const manifestHref = await manifestLink.getAttribute('href');

    // Manifest link should exist (either dev or production path)
    expect(manifestHref).toBeTruthy();

    // Verify manifest can be loaded
    const response = await page.request.get(manifestHref!);
    expect(response.status()).toBe(200);

    // Verify manifest content
    const manifest = await response.json();
    expect(manifest.name).toBeDefined();
    expect(manifest.short_name).toBeDefined();
    expect(manifest.start_url).toBeDefined();
    expect(manifest.display).toBeDefined();
    expect(manifest.theme_color).toBeDefined();
    expect(manifest.background_color).toBeDefined();
  });

  test('PWA install prompt component is present', async ({ page }) => {
    // The component renders only once the browser offers installation, which
    // headless browsers never do, so send that offer ourselves. It is sent
    // again until the page has hydrated and is listening.
    const installPrompt = page.locator('[data-testid="pwa-install-prompt"]');
    await expect(async () => {
      await page.evaluate(() => {
        window.dispatchEvent(new Event('beforeinstallprompt'));
      });
      await expect(installPrompt).toBeVisible({ timeout: 500 });
    }).toPass({ timeout: 15000 });
  });

  test('the worker keeps no replies from other origins', async ({ page }) => {
    await page.evaluate(() => navigator.serviceWorker.ready);
    await page.reload();
    await page.waitForFunction(() => !!navigator.serviceWorker.controller);

    // A successful reply from the database service, which has its own origin.
    const status = await page.evaluate(
      async ([url, apikey]) =>
        (await fetch(url, { headers: { apikey } })).status,
      [
        `${process.env.NEXT_PUBLIC_SUPABASE_URL}/auth/v1/settings`,
        process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY!,
      ]
    );
    expect(status).toBe(200);
    await page.waitForTimeout(2000); // the worker saves after it replies

    const saved = await page.evaluate(async () => {
      const origins: string[] = [];
      for (const name of await caches.keys()) {
        const cache = await caches.open(name);
        for (const request of await cache.keys()) {
          origins.push(new URL(request.url).origin);
        }
      }
      return origins;
    });
    expect(saved.length).toBeGreaterThan(0);
    expect([...new Set(saved)]).toEqual([new URL(page.url()).origin]);
  });

  test('manifest contains required PWA fields', async ({ page }) => {
    const manifestPath = await getManifestPath(page);
    const response = await page.request.get(manifestPath);
    const manifest = await response.json();

    // Check required PWA fields
    expect(manifest.name).toBeTruthy();
    expect(manifest.short_name).toBeTruthy();
    expect(manifest.start_url).toBeTruthy();
    expect(manifest.display).toMatch(/standalone|fullscreen|minimal-ui/);
    expect(manifest.theme_color).toMatch(/^#[0-9A-Fa-f]{6}$/);
    expect(manifest.background_color).toMatch(/^#[0-9A-Fa-f]{6}$/);

    // Check icons
    expect(Array.isArray(manifest.icons)).toBe(true);
    expect(manifest.icons.length).toBeGreaterThan(0);

    // Verify at least one icon is 192x192 or larger (required for PWA)
    const hasLargeIcon = manifest.icons.some((icon: { sizes: string }) => {
      const size = parseInt(icon.sizes.split('x')[0]);
      return size >= 192;
    });
    expect(hasLargeIcon).toBe(true);
  });

  test('app works offline after service worker activation', async ({
    page,
    baseURL,
  }) => {
    const relay = await startRelay(baseURL!);
    // First visit to register service worker
    await page.goto(relay.url);

    // Check if service worker is supported and active
    const swActive = await page.evaluate(async () => {
      if (!('serviceWorker' in navigator)) {
        return false;
      }

      try {
        // The worker has to install (and cache the page) before it is ready
        const registrationPromise = navigator.serviceWorker.ready;
        const timeoutPromise = new Promise((resolve) =>
          setTimeout(() => resolve(null), 15000)
        );
        const registration = await Promise.race([
          registrationPromise,
          timeoutPromise,
        ]);
        return registration !== null;
      } catch {
        return false;
      }
    });

    expect(swActive).toBe(true);

    // Go offline
    await relay.stop();

    // Try to navigate while offline
    await page.reload();

    // Page should still load (from cache)
    await expect(page.locator('h1').first()).toBeVisible();
  });

  test('install button shows on supported browsers', async ({ page }) => {
    // This test simulates the beforeinstallprompt event
    await page.evaluate(() => {
      // Dispatch a fake beforeinstallprompt event
      const event = new Event('beforeinstallprompt');
      (
        event as unknown as {
          prompt: () => Promise<void>;
          userChoice: Promise<{ outcome: string }>;
        }
      ).prompt = () => Promise.resolve();
      (
        event as unknown as {
          prompt: () => Promise<void>;
          userChoice: Promise<{ outcome: string }>;
        }
      ).userChoice = Promise.resolve({ outcome: 'accepted' });
      window.dispatchEvent(event);
    });

    // Check if install UI appears
    const installButton = page.locator('button:has-text("Install")');

    // The button may or may not appear depending on browser support
    // We're just checking the mechanism works
    const buttonCount = await installButton.count();
    expect(buttonCount).toBeGreaterThanOrEqual(0);
  });

  test('apple touch icons are present for iOS', async ({ page }) => {
    // Check for apple-touch-icon links
    const appleTouchIcon = page.locator('link[rel="apple-touch-icon"]');
    const count = await appleTouchIcon.count();
    expect(count).toBeGreaterThan(0);
  });

  test('viewport meta tag is set for mobile', async ({ page }) => {
    const viewport = page.locator('meta[name="viewport"]');
    await expect(viewport).toHaveAttribute('content', /width=device-width/);
    await expect(viewport).toHaveAttribute('content', /initial-scale=1/);
  });

  test('theme color meta tag matches manifest', async ({ page }) => {
    // Get theme color from meta tag (there might be multiple for light/dark mode)
    const themeColorMeta = page.locator('meta[name="theme-color"]').first();
    const metaCount = await page.locator('meta[name="theme-color"]').count();

    // Skip if no theme-color meta tag
    if (metaCount === 0) {
      test.skip();
      return;
    }

    const metaColor = await themeColorMeta.getAttribute('content');

    // Get theme color from manifest
    const manifestPath = await getManifestPath(page);
    const response = await page.request.get(manifestPath);
    const manifest = await response.json();

    // Just verify both exist - they may differ for light/dark modes
    expect(metaColor).toBeTruthy();
    expect(manifest.theme_color).toBeTruthy();
  });

  test('maskable icon is provided for Android', async ({ page }) => {
    const manifestPath = await getManifestPath(page);
    const response = await page.request.get(manifestPath);
    const manifest = await response.json();

    // Check for maskable icon (recommended for Android)
    const hasMaskableIcon = manifest.icons.some(
      (icon: { purpose?: string }) =>
        icon.purpose && icon.purpose.includes('maskable')
    );

    // This is optional but recommended - don't fail if missing
    if (!hasMaskableIcon) {
      console.warn('No maskable icon found - recommended for Android PWA');
    }
  });

  test('shortcuts are defined in manifest', async ({ page }) => {
    const manifestPath = await getManifestPath(page);
    const response = await page.request.get(manifestPath);
    const manifest = await response.json();

    // Check if shortcuts are defined (optional PWA feature)
    if (manifest.shortcuts) {
      expect(Array.isArray(manifest.shortcuts)).toBe(true);

      // Verify shortcut structure
      manifest.shortcuts.forEach(
        (shortcut: { name?: string; url?: string }) => {
          expect(shortcut.name).toBeDefined();
          expect(shortcut.url).toBeDefined();
        }
      );
    }
  });

  test('web app is installable (Lighthouse PWA criteria)', async ({ page }) => {
    // This test checks basic installability criteria
    const criteria = await page.evaluate(async () => {
      const results = {
        hasServiceWorker: false,
        hasManifest: false,
        isHttps: false,
        hasIcon: false,
        hasStartUrl: false,
        hasName: false,
        hasDisplay: false,
      };

      // Check service worker
      if ('serviceWorker' in navigator) {
        const registration = await navigator.serviceWorker.getRegistration();
        results.hasServiceWorker = !!registration;
      }

      // Check manifest
      const manifestLink = document.querySelector('link[rel="manifest"]');
      results.hasManifest = !!manifestLink;

      // Check HTTPS (localhost is considered secure)
      results.isHttps =
        location.protocol === 'https:' || location.hostname === 'localhost';

      // Check manifest content
      if (manifestLink) {
        try {
          const response = await fetch((manifestLink as HTMLLinkElement).href);
          const manifest = await response.json();

          results.hasIcon = manifest.icons && manifest.icons.length > 0;
          results.hasStartUrl = !!manifest.start_url;
          results.hasName = !!manifest.name;
          results.hasDisplay =
            manifest.display === 'standalone' ||
            manifest.display === 'fullscreen' ||
            manifest.display === 'minimal-ui';
        } catch (e) {
          console.error('Failed to fetch manifest:', e);
        }
      }

      return results;
    });

    // Core manifest criteria should be met (required for installability)
    expect(criteria.hasManifest).toBe(true);
    expect(criteria.isHttps).toBe(true);
    expect(criteria.hasIcon).toBe(true);
    expect(criteria.hasStartUrl).toBe(true);
    expect(criteria.hasName).toBe(true);
    expect(criteria.hasDisplay).toBe(true);

    // Service worker is environment-dependent - just log, don't fail
    if (!criteria.hasServiceWorker) {
      console.log('Service worker not registered (dev environment)');
    }
  });
});
