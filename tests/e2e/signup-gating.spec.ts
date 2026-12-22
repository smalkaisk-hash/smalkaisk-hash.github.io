import { test, expect, type Page } from '@playwright/test';

// Functional guard for the sign-up consent gate — the BEHAVIOUR that tests/qa/fuzz.test.mjs
// can only assert as source text. Create-account must be blocked until BOTH ticks are set,
// the two boxes are separate (merging them voids the Art. 9 health-data consent under
// MHMDA § 19.373.010), and NEITHER starts pre-ticked (a pre-ticked box is not a clear
// affirmative act under GDPR Art. 4(11)). Runs WITHOUT the dev-auth bypass so LoginScreen
// actually renders; the dummy Supabase env means nothing is ever submitted to a backend.
//
// Validate on first local run:
//   npx playwright install chromium
//   npm run test:e2e:auth

const PASSWORD = 'correct horse battery staple';   // >= the published MIN_PASSWORD floor

const openSignup = async (page: Page) => {
  await page.goto('/');
  await expect(page.getByRole('button', { name: 'Sign in', exact: true })).toBeVisible();
  await page.getByRole('button', { name: 'Create one' }).click();
  await expect(page.getByRole('button', { name: 'Create account' })).toBeVisible();
  // Fill valid credentials so the ONLY thing gating the button is the two tick-boxes.
  await page.locator('#login-email').fill('new-user@example.com');
  await page.locator('#login-password').fill(PASSWORD);
  await page.locator('#login-confirm').fill(PASSWORD);
};

test('both consent boxes exist, are separate, and start unticked', async ({ page }) => {
  await openSignup(page);
  const terms = page.locator('#signup-terms');
  const consent = page.locator('#signup-consent');
  await expect(terms).toBeVisible();
  await expect(consent).toBeVisible();
  // Two distinct controls — merging them would void the health-data half.
  await expect(terms).not.toHaveAttribute('id', 'signup-consent');
  // Neither pre-ticked.
  await expect(terms).not.toBeChecked();
  await expect(consent).not.toBeChecked();
});

test('Create account stays disabled until BOTH ticks are set', async ({ page }) => {
  await openSignup(page);
  const create = page.getByRole('button', { name: 'Create account' });
  const terms = page.locator('#signup-terms');
  const consent = page.locator('#signup-consent');

  // Valid creds, no ticks → disabled.
  await expect(create).toBeDisabled();

  // Terms only → still disabled (the health-data consent is missing).
  await terms.check();
  await expect(create).toBeDisabled();

  // Consent only → still disabled (Terms acceptance is missing).
  await terms.uncheck();
  await consent.check();
  await expect(create).toBeDisabled();

  // Both → enabled. This is the only state that forms a lawful signup.
  await terms.check();
  await expect(create).toBeEnabled();
});

test('un-ticking a box after both were set re-disables Create account', async ({ page }) => {
  await openSignup(page);
  const create = page.getByRole('button', { name: 'Create account' });
  await page.locator('#signup-terms').check();
  await page.locator('#signup-consent').check();
  await expect(create).toBeEnabled();
  await page.locator('#signup-consent').uncheck();
  await expect(create).toBeDisabled();
});
