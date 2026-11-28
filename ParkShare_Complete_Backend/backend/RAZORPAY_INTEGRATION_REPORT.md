# ParkShare — Razorpay Payments & Route Integration Report

Scope: real customer payments through Razorpay Checkout, and real owner payouts
through Razorpay Route (owner Linked Account onboarding + transfers).
Nothing in this flow is marked successful or verified unless Razorpay said so.

---

## 1. What was already there (kept)

* Server-authoritative order creation (`amount` from `bookings`, integer paise),
  Checkout HMAC verification **plus** a server-side `GET /payments/{id}` check
  (captured, same order, same amount, INR) before a booking is confirmed.
* Webhook HMAC over the raw body, event-level idempotency, atomic
  payment + booking + earning write, test/live mode recorded per payment.
* AES-256-GCM encryption of owner bank details, JWT auth and role gating
  (unchanged), manual (admin) settlement for non-Route payouts.
* The owner Payment Setup form and the Razorpay Route API methods in
  `RazorpayService` — reused, not duplicated.

## 2. Problems found in the existing code

| # | Problem | Effect | Fix |
|---|---|---|---|
| 1 | Saving the owner form never called Razorpay. | No Linked Account was ever created; status stayed PENDING forever. | New `RouteOnboardingService` runs the full onboarding on save and on retry. |
| 2 | Stakeholder PAN not collected. The only PAN field was "Business PAN", shown only for non-individuals. | Razorpay stakeholder KYC (`kyc.pan`, 4th char **P**) impossible for every owner. | Added **Owner / Signatory Name (as on PAN)** and **Owner Personal PAN** to the existing form (the only new fields). |
| 3 | `createTransfer` response parsed as `transfers[]` / `id`. Razorpay returns a collection (`items[]`). | A transfer that Razorpay *created* was recorded as nothing; a retry would have **paid the owner twice**. | Parse `items`; reconcile by listing the payment's transfers before any retry. |
| 4 | Transfer marked `TRANSFERRED` immediately on create. | Fake success: a transfer that later failed showed as paid. | Ledger is `INITIATED` until Razorpay reports `processed` (webhook / fetch). |
| 5 | Webhook handled only payment events. | `transfer.*` and Route product status never reached ParkShare. | Added `transfer.processed/failed/reversed`, `product.route.*`, `account.*`. |
| 6 | Route transfers used `owner_payment_accounts.razorpay_settlement_enabled`, which nothing ever set from Razorpay data, and was not mode-scoped. | Eligibility could not be trusted; a test-mode account could be targeted with live keys. | Eligibility = the owner's **mode-scoped** record is VERIFIED **and** Razorpay product `activated` **and** account not suspended. |
| 7 | Two captures on two orders of one booking (customer retried after a slow first attempt) created two earnings. | Owner paid twice. | Booking row locked; the second capture is flagged `DUPLICATE_REFUND_REQUIRED` (no earning, no transfer) and listed for refund. New orders first reconcile earlier open orders with Razorpay. |
| 8 | Owner name blank on the owner side: `listByOwner` sent `ownerName: null`; an offline session restore left `user` null ("Hi, "). | Owner dashboard/listings without a name. | Backend fills the name from `users`; `/owner/earnings` returns `ownerName`; Flutter falls back to it and to the cached session user. |
| 9 | Tests were already out of date (positional field indexes / missing required fields). | `owner_payment_setup_test` and two backend tests could not pass against the current form. | Rewritten with keyed fields and complete fixtures. |

## 3. Owner onboarding (Route) — implemented flow

Official Razorpay order, each step persisted the moment Razorpay accepts it:

| Step | API | ParkShare mapping |
|---|---|---|
| 1 Linked Account | `POST /v2/accounts` | `email`, `phone`, `type: "route"`, `legal_business_name` (letters/digits/spaces only, 4–200), `business_type` (form value; all 10 dropdown values are in Razorpay's allowed list), `contact_name`, `profile.category = transport`, `profile.subcategory = parking_lots_and_garages`, `profile.business_model`, `profile.addresses.registered` + `.operation` (`street1`, `street2`, `city`, `state`, `postal_code`, `country: IN`), `legal_info.pan` **only** for an entity PAN (4th char C/H/F/A/T/B/J/G/L). No bank data. `reference_id` is **not** sent (needs Razorpay's `route_code_support` feature). |
| 2 Stakeholder | `POST /v2/accounts/{id}/stakeholders` | `name` (as on PAN), `email`, `phone.primary`, `addresses.residential` (`street` 10–255, `city`, `state`, `postal_code`, `country`), `kyc.pan` (personal PAN). |
| 3 Route product | `POST /v2/accounts/{id}/products` | `product_name: route`, `tnc_accepted: true` — sent only when the owner ticked the Route terms on this save (timestamp + version stored). |
| 4 Bank settlement | `PATCH /v2/accounts/{id}/products/{pid}` | `settlements.account_number`, `settlements.ifsc_code`, `settlements.beneficiary_name`, `tnc_accepted`. |
| 5 Status | `GET /v2/accounts/{id}`, `GET /v2/accounts/{id}/products/{pid}` | Stored verbatim, then mapped (below). |

### Status mapping (`RouteStatusMapper.derive`)

| Razorpay says | UI status | Payouts |
|---|---|---|
| no setup saved | NOT_STARTED | off |
| saved; steps running / product `requested` | PENDING | off |
| product or account `under_review`, or edits locked for review | UNDER_REVIEW | off |
| `needs_clarification`, open `requirements`, or an owner-data error (invalid IFSC, name mismatch, email already used…) | ACTION_REQUIRED (with the exact requirement / message) | off |
| product `activated` **and** account, stakeholder, product, bank step all exist | VERIFIED | **on** |
| account or product `suspended` / `rejected` | REJECTED | off |
| timeout / 5xx / Razorpay-side configuration error | FAILED (Retry offered) | off |

The database enforces it too: `settlement_enabled` cannot be TRUE unless the
record is VERIFIED with all four provider ids/steps present (CHECK constraint).

### Idempotency & retry

* One record per `(owner, mode)`; ids are reused on every retry.
* A per-owner **lease** (row column, 2 min) stops two submits running at once.
* Stakeholder: list first, create only if none exists; "only one stakeholder"
  error → re-list and adopt.
* Unchanged details (keyed HMAC fingerprint) are not re-sent; changed details
  are PATCHed. Email / business type cannot change after creation (Razorpay
  rule) → ACTION_REQUIRED.
* Linked Account create timed out and the retry says "email already exists":
  the id is **not guessed**. Status ACTION_REQUIRED (`LINKED_ACCOUNT_RECOVERY_REQUIRED`);
  an admin looks it up in the Dashboard and calls
  `POST /api/admin/route-accounts/{ownerId}/attach` — which re-fetches the
  account from Razorpay and refuses it unless it is a Route account with the
  owner's email and not used by another owner. Your other project's Linked
  Accounts can therefore never be attached by accident.
* Unique indexes: one Linked Account / stakeholder / product per owner.

## 4. Customer payment

Unchanged security model (server amount, HMAC + server fetch, captured only),
plus: duplicate-capture guard and earlier-order reconciliation (problem 7).
Abandoned Checkout: the order stays CREATED; the next order for the booking
first asks Razorpay about it (captured → booking confirmed, no second charge;
authorized → "still processing"), then retires it. `payment.failed` marks the
attempt failed and never overwrites a SUCCESS.

## 5. Commission & transfers

* Commission from `PARKSHARE_COMMISSION_PERCENT` (0–100, up to 2 decimals),
  converted to basis points; `fee = round_half_up(gross × bp / 10000)`,
  `owner = gross − fee` — integers only; DB CHECK enforces `fee + owner = gross`.
* Transfer only when: Route enabled, payment SUCCESS + captured, payment mode ==
  server mode, owner eligible (section 3), amount ≥ 100 paise, not settled
  manually. Linked Account id always read from the DB.
* Claim → `INITIATING` (one worker), reconcile (`GET /payments/{id}/transfers`,
  matched by the `parkshare_payment_transfer_id` note) → create → `INITIATED`
  with the real `trf_` id and provider status → `PROCESSED` / `FAILED` /
  `REVERSED` from webhook or `GET /transfers/{id}`. Never moves backwards.
* Triggers: right after payment verification, when an owner becomes VERIFIED
  (pending earnings are sent), and `POST /api/admin/transfers/retry`.
* A manual payout is refused while a Route transfer exists (code + DB CHECK).

## 6. Webhooks

`POST /api/webhooks/razorpay`, raw bytes → strict UTF-8 → HMAC with
`RAZORPAY_WEBHOOK_SECRET` → JSON. Idempotent on `x-razorpay-event-id`
(fallback: event + entity id + status). Failed handling leaves the event
unprocessed so Razorpay's retry re-runs it. Route/transfer events re-fetch the
authoritative state from Razorpay; the signed payload is only a fallback and
can never overwrite a newer state. Stored payloads keep ids/status/amount only
(no notes, contacts, card/bank data). Events for orders, transfers or accounts
that are not ParkShare's (e.g. your other project on the same merchant) are
ignored.

## 7. Data exposed to the app

Owner app receives: status, Razorpay status words, curated messages,
requirement field names, step booleans, bank last-4, PAN as `XXXXXX1234`.
Never: full PAN, account number, IFSC, Linked Account / stakeholder / product
ids, keys or secrets. Owner id always comes from the JWT.

## 8. External actions only you can do

1. **Webhooks**: create Test and Live webhooks to
   `https://<your API host>/api/webhooks/razorpay` with the events in SETUP.md §6.
2. **Public HTTPS URL** for the backend (Razorpay cannot call localhost).
3. **Automatic payment capture** enabled (Test and Live).
4. **Live keys** generated and placed in `.env`; Route confirmed active in Live.
5. **Business category check**: owners are created as
   `transport / parking_lots_and_garages`. If Razorpay support wants another
   category for your marketplace, change the two `.env` variables only.
6. **Owner emails**: Razorpay rejects an email already used by another Linked
   Account on your merchant — including your other project's accounts. Such an
   owner sees "use a different business email".
7. **Live KYC review** of each owner by Razorpay (cannot be automated).
8. **Document requirements** (`document_missing`) are shown to the owner but
   must be uploaded through Razorpay/your support process — the app has no
   document upload.
9. **Refunds** of captures listed by `GET /api/admin/payments/refunds-required`
   are done in the Razorpay Dashboard.
10. Optional: ask Razorpay to enable `route_code_support` if you want a
    `reference_id` on Linked Accounts (not required by this implementation).
