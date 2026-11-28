# ParkShare — Test Report

Date: 25 Nov 2026. Environment: Linux sandbox with PostgreSQL 16.15,
Python 3, **no Dart SDK, no Flutter SDK, and no outbound internet**
(package downloads and Razorpay API calls are blocked from this machine).

Rule followed: a test is marked PASSED only if it was actually executed here.

---

## 1. Summary

| Area | Status |
|---|---|
| PostgreSQL migrations 001–015 on a clean DB | **PASSED (executed)** |
| Migrations re-run (idempotency) | **PASSED (executed)** |
| Upgrade 001–014 → 015 on a populated database | **PASSED (executed)** |
| Every SQL statement in the backend services prepared against the migrated schema | **PASSED (executed)** — 162 prepared, 0 failed, 7 contain Dart interpolation (reviewed manually) |
| Database scenario tests (owner save, retry, duplicate prevention, lease, eligibility, transfers, webhook idempotency) | **PASSED (executed)** — 32/32 |
| Structural check of all 191 Dart files (strings, interpolation, brackets) | **PASSED (executed)** — this is NOT a compiler |
| `dart pub get` / `dart analyze` / `dart test` | **NOT RUN** — Dart SDK unavailable |
| `flutter pub get` / `flutter analyze` / `flutter test` | **NOT RUN** — Flutter SDK unavailable |
| Razorpay Test-mode API calls (Linked Account, stakeholder, product, settlement, order, transfer, webhook delivery) | **NOT RUN** — no network access to Razorpay and no test keys here |
| Live-mode payment | **NOT RUN** — requires your live keys, a public HTTPS URL and a real payment |

You must run sections 4 and 5 below on your machine before going live.

---

## 2. What was executed

### 2.1 Migrations (exactly as `Db.migrate()` applies them)

A Python runner reproduces `lib/database/db.dart`: filename order,
the same line-based `;` splitter, one transaction per file, a
`schema_migrations` row per file. Each split chunk is also checked so a
statement the Dart splitter would cut in half is reported.

```
Migration applied: 001_auth.sql ... 015_route_onboarding_state_and_transfers.sql (24 statements)
second run: 15 x "already applied"
upgrade (original 001-014, then new tree): 015 applied
populated upgrade: legacy TRANSFERRED row + legacy owner row survive; new CHECKs bind new writes
015 statements re-executed directly: all IF NOT EXISTS / DROP IF EXISTS -> no error
```

### 2.2 SQL prepare check

Every `Sql.named(...)` statement (and the `_upsertSql` constant) in
`backend/lib/services/*.dart` was extracted and `PREPARE`d on the migrated
schema — catching wrong column names, casts and syntax without a Dart
toolchain. Result: `169 statements, 162 prepared OK, 7 skipped (Dart
interpolation), 0 failed`. The 7 skipped ones (fixed-column helper updates and
pre-existing dynamic queries) were reviewed by hand.

### 2.3 Database scenario tests — 32/32 passed

The SQL is taken verbatim from the Dart services and executed with literal
parameters:

* form re-submit keeps one row and keeps the stored PAN when omitted;
  a form save never overwrites a provider-derived status;
* one onboarding record per (owner, mode); test and live are separate;
* lease: second concurrent claim refused, wrong-token release ignored,
  expired lease reclaimable;
* stored Linked Account / stakeholder ids are never replaced; one Linked
  Account can never map to two owners; DB refuses `settlement_enabled`
  without a VERIFIED, fully provisioned record;
* eligibility: activated product alone is not eligible; VERIFIED → eligible;
  a test-mode account is never eligible for live; suspended → not eligible;
* an older webhook cannot overwrite a newer product status;
* checkout + webhook replay records one earning; `fee + owner = gross`
  enforced; second transfer claim refused; stale claim reclaimed with attempt
  counter; PROCESSED settles the earning and can't be claimed again; manual
  payout refused on a Route-paid earning;
* webhook: first delivery claimed, failed event retryable, processed event
  is a duplicate, attempts counted; settled earnings not re-queued.

### 2.4 Structural Dart check

A tokenizer for Dart strings (raw, triple-quoted, nested `${}`), comments and
brackets ran over all backend and Flutter `.dart` files: 0 errors. It was
verified to catch seeded errors (unterminated string, mismatched bracket,
missing brace). It does **not** type-check.

---

## 3. Tests written or updated (not executed here)

Backend (`dart test`):
* `test/route_onboarding_test.dart` (new): status mapping (no fake VERIFIED),
  Razorpay error classification, payload field names (no bank data in
  `/v2/accounts`, entity vs personal PAN), fingerprint stability, owner view
  whitelist (no provider ids), commission split, transfer status mapping and
  ordering, lost-transfer recovery by note, collection parsing, manual vs
  Route guard, webhook entity extraction and payload sanitising.
* `test/owner_payment_account_test.dart`: fixture completed (the old one
  lacked fields the current form requires, so several assertions could not
  pass); 7 new validation tests.
* `test/integration/payment_flow_integration_test.dart`: owner setup bodies
  completed (same reason).

Flutter (`flutter test`):
* `test/widget/owner_payment_setup_test.dart`: rewritten with keyed fields
  (the old positional indexes no longer matched the form); valid submit, KYC
  fields sent, mismatch blocked, business PAN rejected as personal PAN,
  provider ACTION_REQUIRED shown (never "verified").
* `test/widget/owner_payments_settlement_test.dart`: + ACTION_REQUIRED with
  requirements, FAILED with retry, VERIFIED/Enabled only from the backend.
* `test/unit/owner_payment_test.dart`: + onboarding parsing, eligibility,
  owner name/transfer counts, transfer labels, KYC validators.

---

## 4. Run these on your machine (required)

```powershell
cd backend;  dart pub get; dart analyze; dart test
cd frontend; flutter pub get; flutter analyze; flutter test
```

If `dart analyze` / `flutter analyze` reports anything in the files listed
in `CHANGED_FILES.md`, send me the output — those files were written without
a compiler available.

## 5. Razorpay Test-mode checklist (required, not run here)

See `SETUP.md` §6 — rows 1–8 (create Linked Account, stakeholder, product,
settlement; real status in the app; order + Checkout + verify; webhook;
transfer; failed payment; duplicate webhook). Then `SETUP.md` §7 for Live.
