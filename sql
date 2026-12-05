-- Add credential storage column to gift_transfers for in-app "Digital Bed" display
ALTER TABLE gift_transfers
  ADD COLUMN IF NOT EXISTS tango_credentials JSONB NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS idempotency_key TEXT UNIQUE;

-- 1. Atomic Step: Lock wallet, verify balance, reserve funds into system_tango_clearing
CREATE OR REPLACE FUNCTION reserve_tango_redemption(
  p_user_id UUID,
  p_amount_usd NUMERIC(18, 2),
  p_utid TEXT,
  p_recipient_contact TEXT,
  p_gift_wrap_theme TEXT,
  p_gift_message TEXT,
  p_idempotency_key TEXT
)
RETURNS TABLE (
  transfer_id UUID,
  already_existed BOOLEAN,
  existing_status TEXT,
  existing_order_id TEXT,
  existing_credentials JSONB
) AS $$
DECLARE
  v_wallet_id UUID;
  v_balance NUMERIC(18, 6);
  v_tx_id UUID;
  v_transfer_id UUID;
  v_existing RECORD;
  v_tango_clearing_id UUID := '00000000-0000-0000-0000-000000000002';
BEGIN
  IF p_amount_usd <= 0 THEN
    RAISE EXCEPTION 'Redemption amount must be greater than zero';
  END IF;

  -- Check idempotency first
  SELECT id, status, tango_reference_order_id, tango_credentials
  INTO v_existing
  FROM gift_transfers
  WHERE idempotency_key = p_idempotency_key;

  IF FOUND THEN
    RETURN QUERY SELECT
      v_existing.id,
      TRUE,
      v_existing.status,
      v_existing.tango_reference_order_id,
      v_existing.tango_credentials;
    RETURN;
  END IF;

  -- Lock the buyer's yield wallet row to prevent concurrent double-spends
  SELECT id, cached_balance INTO v_wallet_id, v_balance
  FROM ledger_accounts
  WHERE user_id = p_user_id AND type = 'user_yield_wallet'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'User yield wallet not found';
  END IF;

  IF v_balance < p_amount_usd THEN
    RAISE EXCEPTION 'Insufficient balance: available %, requested %', v_balance, p_amount_usd;
  END IF;

  -- Create immutable double-entry ledger transaction
  INSERT INTO ledger_transactions (idempotency_key, tx_type, description, metadata)
  VALUES (
    'reserve:' || p_idempotency_key,
    'tango_redemption',
    'Reserved funds for Tango gift card (' || p_utid || ')',
    jsonb_build_object('utid', p_utid, 'amount_usd', p_amount_usd)
  )
  RETURNING id INTO v_tx_id;

  INSERT INTO ledger_entries (transaction_id, account_id, amount)
  VALUES
    (v_tx_id, v_wallet_id, -p_amount_usd),
    (v_tx_id, v_tango_clearing_id, p_amount_usd);

  -- Create transfer record in 'processing' state
  INSERT INTO gift_transfers (
    sender_account_id,
    recipient_contact,
    gift_wrap_theme,
    gift_message,
    amount_usd,
    tango_utid,
    status,
    idempotency_key
  )
  VALUES (
    v_wallet_id,
    p_recipient_contact,
    COALESCE(p_gift_wrap_theme, 'classic_gold'),
    p_gift_message,
    p_amount_usd,
    p_utid,
    'processing',
    p_idempotency_key
  )
  RETURNING id INTO v_transfer_id;

  RETURN QUERY SELECT v_transfer_id, FALSE, 'processing'::TEXT, NULL::TEXT, '{}'::JSONB;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 2. Compensating Rollback: Refund user wallet if Tango API deterministically rejects order
CREATE OR REPLACE FUNCTION refund_failed_tango_redemption(
  p_transfer_id UUID,
  p_failure_reason TEXT
)
RETURNS VOID AS $$
DECLARE
  v_transfer RECORD;
  v_tx_id UUID;
  v_tango_clearing_id UUID := '00000000-0000-0000-0000-000000000002';
BEGIN
  SELECT * INTO v_transfer
  FROM gift_transfers
  WHERE id = p_transfer_id
  FOR UPDATE;

  IF NOT FOUND OR v_transfer.status <> 'processing' THEN
    RETURN;
  END IF;

  INSERT INTO ledger_transactions (idempotency_key, tx_type, description, metadata)
  VALUES (
    'refund:' || v_transfer.id::text,
    'tango_redemption_refund',
    'Compensating refund for failed Tango order',
    jsonb_build_object('transfer_id', v_transfer.id, 'reason', p_failure_reason)
  )
  RETURNING id INTO v_tx_id;

  INSERT INTO ledger_entries (transaction_id, account_id, amount)
  VALUES
    (v_tx_id, v_tango_clearing_id, -v_transfer.amount_usd),
    (v_tx_id, v_transfer.sender_account_id, v_transfer.amount_usd);

  UPDATE gift_transfers
  SET status = 'failed',
      tango_credentials = jsonb_build_object('error', p_failure_reason)
  WHERE id = p_transfer_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER; ALTER TABLE ledger_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE gift_transfers ENABLE ROW LEVEL SECURITY;
ALTER TABLE physical_cards ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users view own wallet"
  ON ledger_accounts FOR SELECT
  USING (auth.uid() = user_id);

CREATE POLICY "Users view own ledger entries"
  ON ledger_entries FOR SELECT
  USING (
    account_id IN (SELECT id FROM ledger_accounts WHERE user_id = auth.uid())
  );

CREATE POLICY "Users view own physical card"
  ON physical_cards FOR SELECTCREATE OR REPLACE FUNCTION accrue_daily_interest(p_accrual_date DATE DEFAULT CURRENT_DATE)
RETURNS INTEGER AS $$
DECLARE
  v_wallet RECORD;
  v_interest NUMERIC(18, 6);
  v_tx_id UUID;
  v_idem_key TEXT;
  v_processed_count INTEGER := 0;
  v_yield_pool_id UUID := '00000000-0000-0000-0000-000000000001';
BEGIN
  FOR v_wallet IN
    SELECT id, user_id, cached_balance, apy_rate
    FROM ledger_accounts
    WHERE type = 'user_yield_wallet'
      AND cached_balance > 0
      AND apy_rate > 0
    FOR UPDATE
  LOOP
    -- Daily compound calculation rounded to 6 decimal places (micro-dollars)
    v_interest := ROUND((v_wallet.cached_balance * v_wallet.apy_rate) / 365.0, 6);

    IF v_interest >= 0.000001 THEN
      v_idem_key := 'daily_interest:' || v_wallet.id::text || ':' || p_accrual_date::text;

      -- Skip if already accrued for this wallet and date
      INSERT INTO ledger_transactions (idempotency_key, tx_type, description, metadata)
      VALUES (
        v_idem_key,
        'daily_interest',
        'Daily yield accrual for ' || p_accrual_date::text,
        jsonb_build_object(
          'accrual_date', p_accrual_date,
          'principal_snapshot', v_wallet.cached_balance,
          'apy_rate', v_wallet.apy_rate
        )
      )
      ON CONFLICT (idempotency_key) DO NOTHING
      RETURNING id INTO v_tx_id;

      IF v_tx_id IS NOT NULL THEN
        -- Double-entry posting: Debit system yield pool, Credit user wallet
        INSERT INTO ledger_entries (transaction_id, account_id, amount)
        VALUES
          (v_tx_id, v_yield_pool_id, -v_interest),
          (v_tx_id, v_wallet.id, v_interest);

        v_processed_count := v_processed_count + 1;
      END IF;
    END IF;
  END LOOP;

  RETURN v_processed_count;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Schedule to run automatically every night at 00:05 UTC via pg_cron
SELECT cron.schedule(
  'cardbed-daily-interest-accrual',
  '5 0 * * *',
  $$SELECT accrue_daily_interest(CURRENT_DATE);$$
);
  USING (auth.uid() = user_id); -- Enable required extensions
CREATE EXTENSION IF NOT EXISTS "pgcrypto";
CREATE EXTENSION IF NOT EXISTS "pg_cron";

-- 1. Account Types (System vs. User Wallets)
CREATE TYPE account_type AS ENUM (
  'user_yield_wallet',      -- Buyer's interest-earning "Digital Bed" balance
  'system_yield_pool',      -- Cardbed's institutional yield reserve account
  'system_tango_clearing',  -- Funds swept out to pay Tango Card API orders
  'system_stripe_clearing'  -- Incoming cash from Stripe deposits
);

-- 2. Ledger Accounts
CREATE TABLE ledger_accounts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID REFERENCES auth.users(id) ON DELETE RESTRICT, -- NULL for system accounts
  type account_type NOT NULL,
  currency CHAR(3) NOT NULL DEFAULT 'USD',
  apy_rate NUMERIC(6, 5) NOT NULL DEFAULT 0.02500, -- e.g. 0.02500 = 2.500% APY
  cached_balance NUMERIC(18, 6) NOT NULL DEFAULT 0.000000,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT positive_user_balance CHECK (
    type <> 'user_yield_wallet' OR cached_balance >= 0
  )
);

CREATE INDEX idx_ledger_accounts_user ON ledger_accounts(user_id);

-- 3. Ledger Transactions (Journal Headers)
CREATE TABLE ledger_transactions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key TEXT UNIQUE NOT NULL,
  tx_type TEXT NOT NULL, -- 'deposit', 'daily_interest', 'gift_split', 'tango_redemption'
  description TEXT,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 4. Ledger Entries (Immutable Double-Entry Postings)
CREATE TABLE ledger_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  transaction_id UUID NOT NULL REFERENCES ledger_transactions(id) ON DELETE RESTRICT,
  account_id UUID NOT NULL REFERENCES ledger_accounts(id) ON DELETE RESTRICT,
  amount NUMERIC(18, 6) NOT NULL, -- Positive = credit to user wallet, Negative = debit
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT non_zero_entry CHECK (amount <> 0)
);

CREATE INDEX idx_ledger_entries_account ON ledger_entries(account_id, created_at DESC);
CREATE INDEX idx_ledger_entries_tx ON ledger_entries(transaction_id);

-- 5. Enforce Double-Entry Zero-Sum & Immutability
CREATE OR REPLACE FUNCTION enforce_balanced_transaction()
RETURNS TRIGGER AS $$
DECLARE
  tx_sum NUMERIC(18, 6);
BEGIN
  SELECT COALESCE(SUM(amount), 0) INTO tx_sum
  FROM ledger_entries
  WHERE transaction_id = NEW.transaction_id;

  IF tx_sum <> 0 THEN
    RAISE EXCEPTION 'Unbalanced ledger transaction %: sum is %', NEW.transaction_id, tx_sum;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE CONSTRAINT TRIGGER trg_check_balanced_tx
AFTER INSERT ON ledger_entries
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION enforce_balanced_transaction();

CREATE OR REPLACE FUNCTION prevent_ledger_mutation()
RETURNS TRIGGER AS $$
BEGIN
  RAISE EXCEPTION 'Ledger entries are immutable and cannot be updated or deleted';
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_immutable_entries
BEFORE UPDATE OR DELETE ON ledger_entries
FOR EACH ROW EXECUTE FUNCTION prevent_ledger_mutation();

-- 6. Automatically Sync Cached Balance on Entry Insert
CREATE OR REPLACE FUNCTION update_account_cached_balance()
RETURNS TRIGGER AS $$
BEGIN
  UPDATE ledger_accounts
  SET cached_balance = cached_balance + NEW.amount,
      updated_at = NOW()
  WHERE id = NEW.account_id;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_sync_cached_balance
AFTER INSERT ON ledger_entries
FOR EACH ROW EXECUTE FUNCTION update_account_cached_balance();

-- 7. Fractional Gift-Wrapped Transfers & Tango Card Redemptions
CREATE TABLE gift_transfers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sender_account_id UUID NOT NULL REFERENCES ledger_accounts(id),
  recipient_contact TEXT NOT NULL, -- Email, phone, or Venmo/CashApp handle
  gift_wrap_theme TEXT NOT NULL DEFAULT 'classic_gold',
  gift_message TEXT,
  amount_usd NUMERIC(18, 2) NOT NULL CHECK (amount_usd > 0),
  tango_utid TEXT, -- Selected merchant brand UTID (NULL if recipient chooses later)
  tango_reference_order_id TEXT UNIQUE,
  status TEXT NOT NULL DEFAULT 'pending_claim', -- 'pending_claim', 'minted_tango', 'paid_venmo', 'expired'
  claim_token TEXT UNIQUE NOT NULL DEFAULT encode(gen_random_bytes(16), 'hex'),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 8. Mailed Activation-Locked Physical Companion Card
CREATE TABLE physical_cards (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  account_id UUID NOT NULL REFERENCES ledger_accounts(id),
  provider_card_id TEXT UNIQUE NOT NULL, -- Stripe Issuing / Lithic card token
  last4 CHAR(4) NOT NULL,
  activation_code_hash TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'mailed_locked', -- 'mailed_locked', 'active', 'frozen', 'replaced'
  activated_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Seed Required System Clearing Accounts
INSERT INTO ledger_accounts (id, user_id, type, apy_rate)
VALUES
  ('00000000-0000-0000-0000-000000000001', NULL, 'system_yield_pool', 0),
  ('00000000-0000-0000-0000-000000000002', NULL, 'system_tango_clearing', 0),
  ('00000000-0000-0000-0000-000000000003', NULL, 'system_stripe_clearing', 0)
ON CONFLICT DO NOTHING;
