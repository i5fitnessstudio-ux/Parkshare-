-- Phase 16: Razorpay gateway fee on the owner earning ledger.
--
-- When RAZORPAY_FEE_BORNE_BY=owner the ACTUAL fee Razorpay charged for the
-- payment (payment.fee, GST included, read from Razorpay) is deducted from the
-- owner's share before the Route transfer:
--     owner_amount = gross - platform_fee - gateway_fee
-- When it is "platform" (default) the fee is only recorded for reporting and
-- the owner share is unchanged.
--
-- Additive only. Existing rows keep gateway_fee_paise NULL (fee not yet read).

ALTER TABLE payment_transfers
    ADD COLUMN IF NOT EXISTS gateway_fee_paise BIGINT,
    ADD COLUMN IF NOT EXISTS gateway_fee_borne_by TEXT;

ALTER TABLE payment_transfers
    DROP CONSTRAINT IF EXISTS payment_transfers_gateway_fee_borne_by_check;

ALTER TABLE payment_transfers
    ADD CONSTRAINT payment_transfers_gateway_fee_borne_by_check
    CHECK (gateway_fee_borne_by IS NULL OR gateway_fee_borne_by IN ('owner', 'platform')) NOT VALID;

-- The split must still add up exactly to the gross, now including an
-- owner-borne gateway fee.
ALTER TABLE payment_transfers
    DROP CONSTRAINT IF EXISTS payment_transfers_amounts_check;

ALTER TABLE payment_transfers
    ADD CONSTRAINT payment_transfers_amounts_check
    CHECK (
        gross_amount_paise >= 0
        AND platform_fee_paise >= 0
        AND owner_amount_paise >= 0
        AND COALESCE(gateway_fee_paise, 0) >= 0
        AND platform_fee_paise + owner_amount_paise
            + CASE WHEN gateway_fee_borne_by = 'owner'
                   THEN COALESCE(gateway_fee_paise, 0) ELSE 0 END
            = gross_amount_paise
    ) NOT VALID;
