-- Phase 15: Razorpay Route owner onboarding state machine + Route transfer
-- ledger hardening.
--
-- SAFETY
--   * Additive only: no DROP TABLE, no DELETE, no TRUNCATE.
--   * Migrations 001-014 are not edited.
--   * Every statement is idempotent (IF NOT EXISTS / DROP CONSTRAINT IF EXISTS).
--   * The only data write is a one-time copy of legacy linked-account metadata
--     (if any) into the new mode-scoped table; nothing is invented.
--
-- WHY A SEPARATE, MODE-SCOPED TABLE
--   Razorpay test-mode and live-mode Linked Accounts are different objects
--   with different ids. A test-mode `acc_...` must never receive a live
--   transfer and vice versa. `razorpay_route_accounts` therefore keys the
--   provider ids by (owner_id, mode). `owner_payment_accounts` keeps the
--   owner-entered form data plus a mirror of the CURRENT mode's summary, so
--   existing readers keep working.
--
-- NOTE ON THE SPLITTER
--   bin/server.dart applies migrations with a line-based splitter that ends a
--   statement at any line ending in ';'. No statement below contains such a
--   line in its middle (no procedural blocks, no multi-line strings).

-- ============================================================
-- 1. OWNER FORM: personal (stakeholder) PAN + payload fingerprints
-- ============================================================

ALTER TABLE owner_payment_accounts
    ADD COLUMN IF NOT EXISTS stakeholder_pan_encrypted TEXT,
    ADD COLUMN IF NOT EXISTS stakeholder_pan_last4 TEXT,
    ADD COLUMN IF NOT EXISTS stakeholder_name TEXT,
    ADD COLUMN IF NOT EXISTS razorpay_route_mode TEXT,
    ADD COLUMN IF NOT EXISTS onboarding_action_message TEXT,
    ADD COLUMN IF NOT EXISTS onboarding_synced_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS route_terms_version TEXT,
    ADD COLUMN IF NOT EXISTS consent_ip TEXT;

ALTER TABLE owner_payment_accounts
    DROP CONSTRAINT IF EXISTS owner_payment_accounts_route_mode_check;

ALTER TABLE owner_payment_accounts
    ADD CONSTRAINT owner_payment_accounts_route_mode_check
    CHECK (razorpay_route_mode IS NULL OR razorpay_route_mode IN ('test', 'live'));

-- ============================================================
-- 2. MODE-SCOPED RAZORPAY ROUTE ONBOARDING STATE
-- ============================================================

CREATE TABLE IF NOT EXISTS razorpay_route_accounts (
    id                          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_id                    UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    mode                        TEXT NOT NULL CHECK (mode IN ('test', 'live')),

    -- Provider ids, written ONLY from a Razorpay response for THIS merchant
    -- (or an admin attach that was verified against Razorpay).
    linked_account_id           TEXT,
    stakeholder_id              TEXT,
    route_product_id            TEXT,

    -- Raw provider states, stored verbatim (lowercase as Razorpay sends them).
    account_status              TEXT,
    product_activation_status   TEXT,
    requirements                JSONB NOT NULL DEFAULT '[]'::jsonb,

    -- ParkShare-level state derived ONLY from the provider states above.
    onboarding_status           TEXT NOT NULL DEFAULT 'PENDING',
    settlement_enabled          BOOLEAN NOT NULL DEFAULT FALSE,

    -- Fingerprints (HMAC) of what was last accepted by Razorpay, so a re-submit
    -- re-sends only what actually changed and an unchanged re-submit is a no-op.
    account_payload_hash        TEXT,
    stakeholder_payload_hash    TEXT,
    settlement_payload_hash     TEXT,

    -- Step timestamps (request = attempt started, created = provider accepted).
    account_requested_at        TIMESTAMPTZ,
    account_created_at          TIMESTAMPTZ,
    stakeholder_created_at      TIMESTAMPTZ,
    product_requested_at        TIMESTAMPTZ,
    settlement_submitted_at     TIMESTAMPTZ,
    activated_at                TIMESTAMPTZ,
    last_synced_at              TIMESTAMPTZ,
    provider_status_at          TIMESTAMPTZ,

    -- Last failure (safe code + curated message only; never a raw provider body).
    last_error_step             TEXT,
    last_error_code             TEXT,
    last_error_message          TEXT,
    last_error_at               TIMESTAMPTZ,
    attempt_count               INTEGER NOT NULL DEFAULT 0,

    -- Short lease so two concurrent submits for one owner can never run the
    -- provider steps at the same time (no DB connection is held across the
    -- Razorpay HTTP calls).
    lease_token                 TEXT,
    lease_until                 TIMESTAMPTZ,

    created_at                 TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at                  TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT razorpay_route_accounts_status_check CHECK (
        onboarding_status IN (
            'NOT_STARTED', 'PENDING', 'UNDER_REVIEW', 'ACTION_REQUIRED',
            'VERIFIED', 'REJECTED', 'FAILED'
        )
    ),
    -- Settlement can only be on for a fully provisioned, verified account.
    CONSTRAINT razorpay_route_accounts_enabled_check CHECK (
        settlement_enabled = FALSE
        OR (
            onboarding_status = 'VERIFIED'
            AND linked_account_id IS NOT NULL
            AND stakeholder_id IS NOT NULL
            AND route_product_id IS NOT NULL
            AND settlement_submitted_at IS NOT NULL
        )
    )
);

-- One onboarding record per owner per mode: re-submits resume it.
CREATE UNIQUE INDEX IF NOT EXISTS uq_route_accounts_owner_mode
    ON razorpay_route_accounts(owner_id, mode);

-- A Linked Account / stakeholder / product can belong to exactly one owner.
CREATE UNIQUE INDEX IF NOT EXISTS uq_route_accounts_linked_account
    ON razorpay_route_accounts(linked_account_id)
    WHERE linked_account_id IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_route_accounts_stakeholder
    ON razorpay_route_accounts(stakeholder_id)
    WHERE stakeholder_id IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_route_accounts_product
    ON razorpay_route_accounts(route_product_id)
    WHERE route_product_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_route_accounts_status
    ON razorpay_route_accounts(mode, onboarding_status);

-- Copy any legacy linked-account metadata (written by an older build) into the
-- mode-scoped table. Legacy rows carry no mode; they are labelled with the
-- mode recorded on the owner row, or skipped when unknown. Nothing is marked
-- verified: the next sync reads the real state from Razorpay.
INSERT INTO razorpay_route_accounts (
    owner_id, mode, linked_account_id, stakeholder_id, route_product_id,
    product_activation_status, onboarding_status, settlement_enabled
)
SELECT opa.owner_id, opa.razorpay_route_mode, opa.razorpay_linked_account_id,
       opa.razorpay_stakeholder_id, opa.razorpay_route_product_id,
       opa.razorpay_route_product_status, 'PENDING', FALSE
FROM owner_payment_accounts opa
WHERE opa.razorpay_linked_account_id IS NOT NULL
  AND opa.razorpay_route_mode IN ('test', 'live')
ON CONFLICT DO NOTHING;

-- ============================================================
-- 3. ROUTE TRANSFER LEDGER HARDENING
-- ============================================================
--
-- transfer_status lifecycle (ParkShare):
--   PENDING      earning recorded, no transfer attempted / not yet eligible
--   INITIATING   a worker claimed the row and is calling Razorpay
--   INITIATED    Razorpay accepted the transfer (provider status created/pending)
--   PROCESSED    Razorpay reports the transfer processed (webhook or fetch)
--   FAILED       Razorpay rejected / failed the transfer
--   REVERSED     Razorpay reversed the transfer
-- Legacy value TRANSFERRED (older build) is kept valid for existing rows.

ALTER TABLE payment_transfers
    ADD COLUMN IF NOT EXISTS razorpay_transfer_status TEXT,
    ADD COLUMN IF NOT EXISTS transfer_attempts INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS last_attempt_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS transfer_initiated_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS transfer_processed_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS transfer_error_code TEXT,
    ADD COLUMN IF NOT EXISTS transfer_mode TEXT,
    ADD COLUMN IF NOT EXISTS provider_status_at TIMESTAMPTZ;

ALTER TABLE payment_transfers
    DROP CONSTRAINT IF EXISTS payment_transfers_transfer_status_check;

ALTER TABLE payment_transfers
    ADD CONSTRAINT payment_transfers_transfer_status_check
    CHECK (transfer_status IN (
        'PENDING', 'INITIATING', 'INITIATED', 'PROCESSED',
        'FAILED', 'REVERSED', 'TRANSFERRED'
    )) NOT VALID;

ALTER TABLE payment_transfers
    DROP CONSTRAINT IF EXISTS payment_transfers_settlement_status_check;

ALTER TABLE payment_transfers
    ADD CONSTRAINT payment_transfers_settlement_status_check
    CHECK (settlement_status IN ('PENDING', 'SETTLED')) NOT VALID;

ALTER TABLE payment_transfers
    DROP CONSTRAINT IF EXISTS payment_transfers_amounts_check;

ALTER TABLE payment_transfers
    ADD CONSTRAINT payment_transfers_amounts_check
    CHECK (
        gross_amount_paise >= 0
        AND platform_fee_paise >= 0
        AND owner_amount_paise >= 0
        AND platform_fee_paise + owner_amount_paise = gross_amount_paise
    ) NOT VALID;

-- A manual payout and a Route transfer are mutually exclusive for one earning.
-- Constraints on this pre-existing table are NOT VALID: they bind every new or
-- updated row without risking a failed boot on historic data.
ALTER TABLE payment_transfers
    DROP CONSTRAINT IF EXISTS payment_transfers_manual_xor_route_check;

ALTER TABLE payment_transfers
    ADD CONSTRAINT payment_transfers_manual_xor_route_check
    CHECK (manual_payout_reference IS NULL OR razorpay_transfer_id IS NULL) NOT VALID;

CREATE INDEX IF NOT EXISTS idx_payment_transfers_transfer_status
    ON payment_transfers(transfer_status);

CREATE INDEX IF NOT EXISTS idx_payment_transfers_owner_status
    ON payment_transfers(owner_id, transfer_status);

-- ============================================================
-- 4. WEBHOOK EVENT LOG: generic entity reference + processing outcome
-- ============================================================

ALTER TABLE razorpay_webhook_events
    ADD COLUMN IF NOT EXISTS entity_id TEXT,
    ADD COLUMN IF NOT EXISTS handled_as TEXT,
    ADD COLUMN IF NOT EXISTS processing_error TEXT,
    ADD COLUMN IF NOT EXISTS attempts INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS event_created_at TIMESTAMPTZ;

CREATE INDEX IF NOT EXISTS idx_razorpay_webhook_entity
    ON razorpay_webhook_events(entity_id);

CREATE INDEX IF NOT EXISTS idx_razorpay_webhook_unprocessed
    ON razorpay_webhook_events(created_at)
    WHERE processed_at IS NULL;
