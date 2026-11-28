-- Owner payment setup addresses and Razorpay legal metadata.
-- All address and PAN values are application-encrypted before persistence.
ALTER TABLE owner_payment_accounts
  ADD COLUMN IF NOT EXISTS registered_address_encrypted TEXT,
  ADD COLUMN IF NOT EXISTS operating_address_encrypted TEXT,
  ADD COLUMN IF NOT EXISTS residential_address_encrypted TEXT,
  ADD COLUMN IF NOT EXISTS business_type TEXT,
  ADD COLUMN IF NOT EXISTS legal_pan_encrypted TEXT;
