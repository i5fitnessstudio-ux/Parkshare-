# ParkShare — Setup (backend, database, Flutter, Razorpay Test → Live)

This guide matches the code in `ParkShare_Complete_Backend.zip` and
`ParkShare_Complete_Frontend.zip`. Commands are shown for Windows PowerShell
(what the project already uses) with the Linux/macOS form where it differs.

---

## 1. Prerequisites

| Tool | Version used by the project |
|---|---|
| Dart SDK (backend) | `^3.13.0` (from `backend/pubspec.yaml`) |
| Flutter (frontend) | a release bundling Dart `^3.13.1` (from `pubspec.yaml`) |
| PostgreSQL | 13+ (migrations use `gen_random_uuid()`; tested on 16) |
| Razorpay account | Payments + Route enabled (your account already has both) |
| Public HTTPS URL | required for Razorpay webhooks (VPS + domain, or a tunnel for testing) |

---

## 2. Database

```powershell
psql -U postgres -c "CREATE USER parkshare WITH PASSWORD 'choose-a-password';"
psql -U postgres -c "CREATE DATABASE parkshare OWNER parkshare;"
```

You do **not** run the migrations by hand: `dart run bin/server.dart` applies
every file in `backend/sql/migrations/` in order at startup and records each
one in `schema_migrations`. Existing databases only get the new
`015_route_onboarding_state_and_transfers.sql` (additive; no data is deleted).

**Back up an existing database first:**

```powershell
pg_dump -U parkshare -d parkshare -F c -f parkshare_before_015.dump
```

---

## 3. Backend

```powershell
cd backend
Copy-Item .env.example .env        # Linux/macOS: cp .env.example .env
# edit .env (see section 5)
dart pub get
dart analyze
dart test
dart run bin/server.dart
```

Health check: `http://localhost:8080/health`.

With `APP_ENV=production` the server refuses to start if `JWT_SECRET`,
`OWNER_PAYOUT_ENCRYPTION_KEY`, `PUBLIC_BASE_URL`, `CORS_ALLOWED_ORIGINS` or
(when Razorpay is configured) `RAZORPAY_WEBHOOK_SECRET` is missing or weak.

Optional DB-backed integration tests (use a throwaway database):

```powershell
$env:PARKSHARE_TEST_DB_HOST='127.0.0.1'; $env:PARKSHARE_TEST_DB_PORT='5432'
$env:PARKSHARE_TEST_DB_NAME='parkshare_itest'; $env:PARKSHARE_TEST_DB_USER='parkshare'
$env:PARKSHARE_TEST_DB_PASSWORD='...'
dart test test/integration
```

---

## 4. Flutter app

```powershell
cd frontend
flutter pub get
flutter analyze
flutter test
# Android emulator against a local backend:
flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8080
# Physical phone on the same Wi-Fi:
flutter run --dart-define=API_BASE_URL=http://YOUR_PC_IP:8080
# Release build against production:
flutter build apk --release --dart-define=API_BASE_URL=https://api.your-domain.com
```

No Razorpay secret is ever in the app. The public key id reaches the app only
inside the create-order response.

Release signing: copy `android/key.properties.example` to
`android/key.properties` and point it at your upload keystore. Your original
`key.properties` / `local.properties` were deliberately **not** put in the ZIP
(they contain keystore passwords / machine paths) — copy them back from your
own machine.

---

## 5. `.env` values you must fill

Full annotated list: `backend/.env.example`. The Razorpay-relevant ones:

| Variable | Test phase | Live phase |
|---|---|---|
| `RAZORPAY_KEY_ID` | `rzp_test_...` | `rzp_live_...` |
| `RAZORPAY_KEY_SECRET` | test secret | live secret |
| `RAZORPAY_WEBHOOK_SECRET` | secret of the **Test-mode** webhook | secret of the **Live-mode** webhook |
| `RAZORPAY_MODE` | `test` | `live` |
| `RAZORPAY_ROUTE_ENABLED` | `true` | `true` |
| `PARKSHARE_COMMISSION_PERCENT` | e.g. `10` | your real rate |
| `OWNER_PAYOUT_ENCRYPTION_KEY` | 32+ random chars | **the same value** — never rotate casually |
| `PUBLIC_BASE_URL` | your HTTPS URL | your HTTPS URL |

---

## 6. Razorpay Dashboard — Test Mode

1. Switch the Dashboard to **Test Mode**.
2. **Account & Settings → API Keys**: generate test keys → `.env`.
3. **Account & Settings → Webhooks → Add New Webhook**
   * URL: `https://<PUBLIC_BASE_URL host>/api/webhooks/razorpay`
   * Secret: a random string → `RAZORPAY_WEBHOOK_SECRET`
   * Active events: `payment.captured`, `payment.failed`, `order.paid`,
     `transfer.processed`, `transfer.failed`, `transfer.reversed` (if listed),
     `product.route.under_review`, `product.route.needs_clarification`,
     `product.route.activated`, and the `account.*` events if listed.
4. **Account & Settings → Payment Capture**: make sure payments are
   **automatically captured** (the backend only confirms a booking for a
   `captured` payment; an `authorized` one stays pending).
5. Restart the backend.

### Test-mode checklist (run on a phone with the debug app)

| # | Action | Expected |
|---|---|---|
| 1 | Register an owner, open **Payments → Set Up Payment Account**, submit the form (use a fresh email that no other Linked Account uses) | Card "Razorpay Verification" shows the 4 steps ticked; status comes back from Razorpay (in Test Mode Route products usually activate quickly → **Verified**) |
| 2 | Submit the same form again unchanged | No new Linked Account / stakeholder in the Dashboard (Route → Accounts) |
| 3 | Dashboard → Route → Accounts | Exactly one new account with the owner's email; not one of your other project's accounts |
| 4 | As a customer, book the owner's parking; owner approves; customer pays with a Razorpay test card / UPI `success@razorpay` | Booking **CONFIRMED**; payment SUCCESS |
| 5 | Dashboard → Route → Transfers | A transfer of `gross − commission` to the owner's Linked Account |
| 6 | Wait for the `transfer.processed` webhook | Owner app → Payments: entry shows **Transfer: TRANSFERRED**, settlement SETTLED |
| 7 | Dashboard → Webhooks → resend an event | Response `{"duplicate": true}`; nothing changes |
| 8 | Pay with a failing test method | Booking payment **FAILED**, no earning, no transfer |

Admin helpers (admin JWT, role `admin`):

```text
GET  /api/admin/route-accounts?status=ACTION_REQUIRED
POST /api/admin/route-accounts/{ownerId}/sync
POST /api/admin/route-accounts/{ownerId}/attach   {"linkedAccountId":"acc_..."}
POST /api/admin/transfers/retry                     {"limit":50}
GET  /api/admin/payments/refunds-required
```

---

## 7. Switching to Live Mode (exact steps)

1. Finish the Test-mode checklist above with every row passing.
2. Razorpay Dashboard → **Live Mode** → API Keys → generate live keys.
3. Live Mode → Webhooks → add the **same URL** with the same events and a new
   secret (Test and Live webhooks are separate).
4. Live Mode → confirm Route is enabled in Live and payment capture is automatic.
5. Edit `.env`:
   ```
   APP_ENV=production
   RAZORPAY_KEY_ID=rzp_live_...
   RAZORPAY_KEY_SECRET=<live secret>
   RAZORPAY_WEBHOOK_SECRET=<live webhook secret>
   RAZORPAY_MODE=live
   RAZORPAY_ROUTE_ENABLED=true
   PARKSHARE_COMMISSION_PERCENT=<your rate>
   ```
   Keep `OWNER_PAYOUT_ENCRYPTION_KEY` unchanged.
6. Restart the backend.
7. **Every owner is onboarded again in Live Mode.** Test-mode Linked Accounts
   do not exist in Live. The backend keeps a separate record per mode, so the
   first time an owner opens Payments in Live the status is *PENDING*; the
   owner taps **Retry verification** (or re-saves the form) and the Live
   Linked Account is created. Live KYC is reviewed by Razorpay (can take 1–3
   working days); payouts start only when Razorpay reports `activated`.
8. Make one small real booking (e.g. ₹10) end-to-end and confirm the transfer
   in the Live Dashboard before announcing.

Test-mode earnings stay audit-only forever: they are never transferred with
live keys and cannot be settled manually.
