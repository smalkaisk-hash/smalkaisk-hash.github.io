# NEXT STEPS — Google Sign-In

The Google sign-in feature (branch `feature/google-sign-in`) is **code-complete and
passing the full gate**, but it cannot actually sign anyone in until an operator
finishes the dashboard setup below. These steps touch secrets and dashboards the
read-only MCP cannot set, so they are **manual**.

Supabase project ref: `dhxsamkaqszffajcwuzn`

## 1. Google Cloud — create an OAuth client
- Console → APIs & Services → **OAuth consent screen**: configure it (External),
  set the **privacy-policy URL** to the published policy page.
- APIs & Services → **Credentials** → Create credentials → **OAuth client ID** →
  *Web application*.
- **Authorized redirect URI:**
  `https://dhxsamkaqszffajcwuzn.supabase.co/auth/v1/callback`
- Copy the generated **Client ID** and **Client secret**.

## 2. Supabase — enable the Google provider
- Dashboard → **Authentication → Sign In / Providers → Google**.
- Toggle **Enable**, paste the Client ID + Client secret from step 1, save.

## 3. Supabase — Site URL + Redirect URLs allow-list
- Dashboard → **Authentication → URL Configuration**.
- **Site URL** and the **Redirect URLs** allow-list must include the deployed app
  origin (currently only `http://localhost:5173`).
- This is the open **`auth_redirect_urls`** launch decision in
  `compliance/launch-decisions.json` — it stays OPEN (and `npm run check:decisions`
  keeps failing on purpose) until the deployed origin is chosen and added here.

## 4. After a real Google sign-in — tick the verified claim
- Once a genuine Google sign-in has worked end-to-end against the live project,
  set `verified` (to today's date) for the `google_signin_live` entry in
  `compliance/verified.json`. Until then `npm run check:claims` fails on purpose,
  because `legal/PRIVACY.md` asserts "Sign in with Google (optional)" and nothing
  has confirmed it is actually live.

---

**When all four are done, delete this file** (`NEXT-STEPS.md`). The end-of-task
reminder in `.claude/settings.local.json` is keyed on this file existing, so
removing it silences the reminder.
