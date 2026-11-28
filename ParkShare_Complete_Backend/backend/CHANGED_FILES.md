# Changed / added files

## Backend (`ParkShare_Complete_Backend.zip` → `backend/`)

| File | Change |
|---|---|
| `sql/migrations/015_route_onboarding_state_and_transfers.sql` | **New.** Mode-scoped `razorpay_route_accounts` (provider ids, raw Razorpay states, requirements, step timestamps, lease, last error), unique indexes on Linked Account / stakeholder / product, CHECK that payouts can only be enabled for a VERIFIED fully-provisioned record; owner personal-PAN columns; transfer lifecycle columns + status/amount/manual-vs-Route CHECKs (NOT VALID on old rows); webhook entity/outcome columns. Additive only. |
| `lib/services/route_onboarding_service.dart` | **New.** Linked Account → stakeholder → Route product → bank settlement → status sync; idempotent resume, lease, recovery attach, status mapping, owner-safe view, payout eligibility gate. |
| `lib/services/razorpay_service.dart` | Error reason/field/hint classification (raw text never kept); `tnc_accepted` on settlement PATCH; new `updateLinkedAccount`, `fetchStakeholders`, `updateStakeholder`, `fetchTransfer`, `fetchPaymentTransfers`, `fetchOrderPayments`, `collectionItems`. Existing methods kept. |
| `lib/services/razorpay_payment_service.dart` | Real Route transfers (claim → reconcile → create → provider status), integer basis-point commission, duplicate-capture guard, earlier-order reconciliation, `transfer.*` / `product.route.*` / `account.*` webhooks, sanitised event storage, transfer retry for owner/admin. Payment verification flow unchanged. |
| `lib/services/owner_payment_account_service.dart` | Validation for Razorpay limits (business type, entity/personal PAN, name, address lengths, India only, Route terms), stores personal PAN encrypted (+ last 4), runs onboarding after save, retry/sync, masked PAN + onboarding block in the response. |
| `lib/services/admin_settlement_service.dart` | Manual payout refused while a Route transfer exists; pending queue excludes Route transfers; duplicate-capture refund list. |
| `lib/services/payment_service.dart` | `/owner/earnings` adds `ownerName` and completed / failed / in-progress transfer counts and amounts. |
| `lib/services/parking_service.dart` | Owner's own listings now carry the owner name (was `null`). |
| `lib/routes/payment_routes.dart` | `POST /owner/payment-account/onboarding/retry`, `POST /owner/payment-account/sync`; onboarding wired to transfer pending earnings on verification. |
| `lib/routes/admin_routes.dart` | Route account list/sync/attach, transfer retry, refunds-required list (admin JWT). |
| `lib/routes/webhook_routes.dart` | Raw-byte body, strict UTF-8, 1 MiB cap. |
| `lib/config/config.dart` | Commission with decimals (basis points), Route category / subcategory / business model / terms version, new startup checks. JWT logic untouched. |
| `.env.example` | **New.** Every variable with an explanation. |
| `test/route_onboarding_test.dart` | **New.** |
| `test/owner_payment_account_test.dart` | Complete fixture + 7 tests. |
| `test/integration/payment_flow_integration_test.dart` | Complete owner setup body. |

## Frontend (`ParkShare_Complete_Frontend.zip` → `frontend/`)

| File | Change |
|---|---|
| `lib/modules/owner/payments/owner_payment_setup_screen.dart` | Same form; added **Owner / Signatory Name (as on PAN)** and **Owner Personal PAN**; Business PAN rules per business type; Razorpay field limits; current Razorpay status banner; post-save message from the real status (form stays open when corrections are needed); widget keys; dropdown prefill fix. |
| `lib/modules/owner/payments/payments_settlements_screen.dart` | "Razorpay Verification" card (steps, required actions, Retry / Refresh / Correct details), masked PAN, transfer counts, transfer status per earning. |
| `lib/modules/owner/home/owner_dashboard_screen.dart` | Owner name from the session or the server (no blank "Hi, "), KYC status, payout eligibility, completed/failed transfers, required actions. |
| `lib/modules/owner/providers/owner_payments_provider.dart` | `refreshOnboarding` (retry / sync) with in-flight guard. |
| `lib/shared/models/owner_payment_info.dart` | `OwnerRouteOnboarding`, requirements, UNDER_REVIEW / FAILED, masked PAN, owner name and transfer stats, stakeholder fields in the input. |
| `lib/shared/utils/owner_payment_validation.dart` | Personal / entity PAN, name, PIN, state, address length validators. |
| `lib/core/services/payment_service.dart`, `lib/core/constants/api_constants.dart` | Retry / sync endpoints. |
| `lib/modules/auth/providers/auth_provider.dart` | Offline session restore keeps the cached user (name/id) instead of `null`. |
| `deploy/parkshare-prod.env.example` | Route variables; removed the obsolete "Route unavailable" note. |
| `android/key.properties.example` | **New** (your real `key.properties` is not in the ZIP). |
| `test/widget/owner_payment_setup_test.dart` | Rewritten with keyed fields + new cases. |
| `test/widget/owner_payments_settlement_test.dart` | + 3 onboarding-state tests. |
| `test/unit/owner_payment_test.dart` | + onboarding / validator tests. |

## Not included in the ZIPs on purpose

`backend/.env`, `frontend/android/key.properties` (keystore passwords),
`frontend/android/local.properties` (machine paths), `.dart_tool/`, `build/`,
`android/.gradle/` caches.
