import { defineConfig, devices } from '@playwright/test';
import { TEST_VIEWPORTS } from './src/config/test-viewports';
import type { TestViewport } from './src/types/mobile-first';

/**
 * Read environment variables from file.
 * https://github.com/motdotla/dotenv
 */
require('dotenv').config();
require('dotenv').config({ path: '.env.supabase.local', override: true });

/**
 * Convert TestViewport to Playwright device config
 */
function createDeviceConfig(viewport: TestViewport) {
  return {
    viewport: {
      width: viewport.width,
      height: viewport.height,
    },
    deviceScaleFactor: viewport.deviceScaleFactor,
    hasTouch: viewport.hasTouch,
    isMobile: viewport.isMobile,
    ...(viewport.userAgent && { userAgent: viewport.userAgent }),
  };
}

/**
 * See https://playwright.dev/docs/test-configuration.
 */
export default defineConfig({
  testDir: './tests/e2e',
  /* Global setup - cleans orphaned e2e-* users before tests */
  globalSetup: './tests/e2e/global-setup.ts',
  /* Run tests in files in parallel */
  fullyParallel: true,
  /* Fail the build on CI if you accidentally left test.only in the source code. */
  forbidOnly: !!process.env.CI,
  /* Retry on CI only */
  retries: process.env.CI ? 2 : 0,
  /* Opt out of parallel tests on CI. */
  workers: process.env.CI ? 1 : undefined,
  /* Reporter to use. See https://playwright.dev/docs/test-reporters */
  reporter: [
    ['html', { open: 'never' }],
    ['list'],
    process.env.CI ? ['github'] : ['line'],
    ['json', { outputFile: 'test-results/results.json' }],
    ['junit', { outputFile: 'test-results/junit.xml' }],
  ],
  /* Visual regression snapshot settings */
  snapshotDir: './tests/e2e/__snapshots__',
  expect: {
    toHaveScreenshot: {
      maxDiffPixelRatio: 0.01, // Allow 1% pixel difference
      threshold: 0.2, // Color threshold per pixel
    },
  },
  /* Shared settings for all the projects below. See https://playwright.dev/docs/api/class-testoptions. */
  use: {
    /* Base URL to use in actions like `await page.goto('/')`. */
    baseURL: process.env.BASE_URL || 'http://localhost:3000',
    /* Note: storageState is set per-project (setup uses base, others use authenticated) */
    /* Collect trace when retrying the failed test. See https://playwright.dev/docs/trace-viewer */
    trace: 'on-first-retry',
    /* Take screenshot on every failure */
    screenshot: 'on',
    /* Retain video on failure */
    video: 'retain-on-failure',
    /* Maximum time each action can take */
    actionTimeout: 10000,
    /* Global timeout for each test */
    navigationTimeout: 30000,
    /* Emulate mobile device capabilities */
    isMobile: false,
    /* The app's offline worker stays off except in the installation spec. In
     * WebKit a page it controls cannot have its requests intercepted, so a
     * test's faked request (a failing account deletion) really ran. */
    serviceWorkers: 'block',
    /* Context options */
    contextOptions: {
      ignoreHTTPSErrors: true,
    },
  },

  /* Configure projects for major browsers */
  projects: [
    // Auth setup - runs once, saves authenticated state
    {
      name: 'setup',
      testMatch: /auth\.setup\.ts/,
      use: {
        // Use base storage state (cookie consent only)
        storageState: './tests/e2e/fixtures/storage-state.json',
      },
    },

    // Unauthenticated tests (signup, login flows, rate-limiting, public profiles) - no auth dependency
    {
      name: 'chromium-noauth',
      testMatch:
        /auth\/(sign-up|user-registration|rate-limiting)\.spec\.ts|company\/company-profile-public\.spec\.ts|worker\/(worker-profile-public|workers-filter)\.spec\.ts/,
      use: {
        ...devices['Desktop Chrome'],
        storageState: './tests/e2e/fixtures/storage-state.json',
      },
    },

    // Browser projects depend on setup, use authenticated state
    {
      name: 'chromium',
      testIgnore:
        /auth\/(sign-up|user-registration|rate-limiting)\.spec\.ts|company\/company-profile-public\.spec\.ts|worker\/(worker-profile-public|workers-filter)\.spec\.ts/,
      use: {
        ...devices['Desktop Chrome'],
        storageState: './tests/e2e/fixtures/storage-state-auth.json',
      },
      dependencies: ['setup'],
    },

    {
      name: 'firefox',
      testIgnore:
        /auth\/(sign-up|user-registration|rate-limiting)\.spec\.ts|company\/company-profile-public\.spec\.ts|worker\/(worker-profile-public|workers-filter)\.spec\.ts|map\.spec\.ts|mobile-check\.spec\.ts|routes\/(route-visual-verification|start-end-markers|active-route-visual|route-geometry|route-home-connection)\.spec\.ts/,
      // map.spec.ts and the five routes/ specs listed above: MapLibre GL requires WebGL — CI runners have no GPU, firefox has no software fallback
      //   (they read window.maplibreMap; they still run on chromium and webkit)
      // map.spec.ts: MapLibre GL requires WebGL — CI runners have no GPU, firefox has no software fallback
      //   (chromium/webkit have software WebGL; firefox doesn't — verified with firefoxUserPrefs force-enable)
      // mobile-check.spec.ts: Playwright firefox rejects isMobile context option (driver limitation)
      // 1 retry (vs chromium's 2) — firefox is 2-3x slower
      retries: process.env.CI ? 1 : 0,
      use: {
        ...devices['Desktop Firefox'],
        storageState: './tests/e2e/fixtures/storage-state-auth.json',
        // Firefox needs longer action timeout for navigation tracking
        actionTimeout: 15000,
      },
      dependencies: ['setup'],
    },

    {
      name: 'webkit',
      testIgnore:
        /auth\/(sign-up|user-registration|rate-limiting)\.spec\.ts|company\/company-profile-public\.spec\.ts|worker\/(worker-profile-public|workers-filter)\.spec\.ts/,
      // 1 retry (vs chromium's 2) — webkit is 2-3x slower, shard 2/4 hits 75min timeout
      retries: process.env.CI ? 1 : 0,
      use: {
        ...devices['Desktop Safari'],
        storageState: './tests/e2e/fixtures/storage-state-auth.json',
        // WebKit is slower with client-side hydration and session validation
        actionTimeout: 15000,
        navigationTimeout: 45000,
      },
      dependencies: ['setup'],
    },

    /* Mobile-first test viewports (PRP-017) */
    ...TEST_VIEWPORTS.filter((v) => v.category === 'mobile').map(
      (viewport) => ({
        name: `Mobile - ${viewport.name}`,
        use: {
          ...createDeviceConfig(viewport),
          storageState: './tests/e2e/fixtures/storage-state-auth.json',
        },
        dependencies: ['setup'],
      })
    ),

    /* Tablet viewports */
    ...TEST_VIEWPORTS.filter((v) => v.category === 'tablet').map(
      (viewport) => ({
        name: `Tablet - ${viewport.name}`,
        use: {
          ...createDeviceConfig(viewport),
          storageState: './tests/e2e/fixtures/storage-state-auth.json',
        },
        dependencies: ['setup'],
      })
    ),

    /* Test against branded browsers. */
    // {
    //   name: 'Microsoft Edge',
    //   use: { ...devices['Desktop Edge'], channel: 'msedge' },
    // },
    // {
    //   name: 'Google Chrome',
    //   use: { ...devices['Desktop Chrome'], channel: 'chrome' },
    // },
  ],

  /* Run your local dev server before starting the tests */
  webServer: process.env.SKIP_WEBSERVER
    ? undefined
    : process.env.CI
      ? {
          command: 'npx serve out -l 3000',
          url: 'http://localhost:3000',
          reuseExistingServer: false,
          timeout: 60 * 1000,
          stdout: 'pipe',
          stderr: 'pipe',
        }
      : {
          command: 'pnpm run dev',
          url: 'http://localhost:3000',
          reuseExistingServer: true,
          timeout: 120 * 1000,
          stdout: 'pipe',
          stderr: 'pipe',
        },

  /* Output folders */
  outputDir: 'test-results/',
});
