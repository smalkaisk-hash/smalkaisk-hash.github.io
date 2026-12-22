import { defineConfig, devices } from '@playwright/test';

// Config for the FUNCTIONAL sign-up consent-gate test (tests/e2e/signup-gating.spec.ts),
// kept separate from the screenshot config (playwright.config.ts) and the dev-bypass flow
// config (playwright.flow.config.ts) so each run has one concern and one webServer.
//
// Unlike the flow config, this does NOT set VITE_DEV_AUTH_BYPASS — the whole point is that
// LoginScreen renders so the sign-up form and its two tick-boxes are reachable. Dummy
// Supabase env makes supabaseEnabled true (LoginScreen, not ConfigError) while nothing is
// ever submitted to a real backend (the tests only inspect the gate, never press submit).
const PORT = 4319;

export default defineConfig({
  testDir: './tests/e2e',
  testMatch: /signup-gating\.spec\.ts$/,   // only the consent-gate behaviour
  reporter: 'list',
  use: {
    baseURL: `http://localhost:${PORT}`,
    viewport: { width: 420, height: 900 },
    ...devices['Desktop Chrome'],
  },
  webServer: {
    command: `npx vite --port ${PORT} --strictPort`,
    url: `http://localhost:${PORT}`,
    reuseExistingServer: !process.env.CI,
    timeout: 120_000,
    env: {
      VITE_SUPABASE_URL: 'https://example.supabase.co',
      VITE_SUPABASE_ANON_KEY: 'sb_publishable_e2e_dummy',
      VITE_SENTRY_DSN: '',
      // Force the dev-auth bypass OFF so LoginScreen renders even when a developer's
      // .env.local has VITE_DEV_AUTH_BYPASS=1. Vite does not overwrite an env var that
      // already exists in the process, so setting it here wins over .env.local — without
      // this, the whole point of the suite (reaching the sign-up form) is skipped.
      VITE_DEV_AUTH_BYPASS: '',
    },
  },
});
