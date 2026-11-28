-- Phase 13: Razorpay Route onboarding metadata.
-- Additive migration only. Does not delete or rewrite existing data.

ALTER TABLE owner_payment_accounts
    ADD COLUMN IF NOT EXISTS razorpay_stakeholder_id TEXT,
    ADD COLUMN IF NOT EXISTS razorpay_route_product_id TEXT,
    ADD COLUMN IF NOT EXISTS razorpay_route_product_status TEXT,
    ADD COLUMN IF NOT EXISTS razorpay_route_tnc_accepted_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS razorpay_route_requested_at TIMESTAMPTZ;

COMMENT ON COLUMN owner_payment_accounts.razorpay_route_tnc_accepted_at IS
    'Timestamp when the owner explicitly accepted Razorpay Route terms';

COMMENT ON COLUMN owner_payment_accounts.razorpay_route_product_status IS
    'Razorpay Route product configuration status; not proof of activation';