-- Double-entry ledger, brand earmarks, gifts and companion cards.

CREATE TYPE account_type AS ENUM (
  'user_yield_wallet', 'system_yield_pool', 'system_tango_clearing',
  'system_stripe_clearing', 'system_gift_escrow'
);

CREATE TABLE ledger_accounts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID REFERENCES auth.users(id) ON DELETE RESTRICT, -- NULL for system accounts
  type account_type NOT NULL,
  currency CHAR(3) NOT NULL DEFAULT 'USD',
  apy_rate NUMERIC(6, 5) NOT NULL DEFAULT 0.02500,
  cached_balance NUMERIC(18, 6) NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT positive_user_balance CHECK (type <> 'user_yield_wallet' OR cached_balance >= 0)
);
CREATE UNIQUE INDEX one_wallet_per_user ON ledger_accounts(user_id) WHERE type = 'user_yield_wallet';

CREATE TABLE ledger_transactions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key TEXT UNIQUE NOT NULL,
  tx_type TEXT NOT NULL,
  description TEXT,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE ledger_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  transaction_id UUID NOT NULL REFERENCES ledger_transactions(id) ON DELETE RESTRICT,
  account_id UUID NOT NULL REFERENCES ledger_accounts(id) ON DELETE RESTRICT,
  amount NUMERIC(18, 6) NOT NULL CHECK (amount <> 0), -- positive = credit
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_ledger_entries_account ON ledger_entries(account_id, created_at DESC);
CREATE INDEX idx_ledger_entries_tx ON ledger_entries(transaction_id);

CREATE FUNCTION enforce_balanced_transaction() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE tx_sum NUMERIC;
BEGIN
  SELECT COALESCE(SUM(amount), 0) INTO tx_sum FROM ledger_entries WHERE transaction_id = NEW.transaction_id;
  IF tx_sum <> 0 THEN
    RAISE EXCEPTION 'Unbalanced ledger transaction %: sum is %', NEW.transaction_id, tx_sum;
  END IF;
  RETURN NEW;
END $$;
CREATE CONSTRAINT TRIGGER trg_check_balanced_tx AFTER INSERT ON ledger_entries
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION enforce_balanced_transaction();

CREATE FUNCTION prevent_ledger_mutation() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Ledger records are immutable and cannot be updated or deleted';
END $$;
CREATE TRIGGER trg_immutable_entries BEFORE UPDATE OR DELETE ON ledger_entries
  FOR EACH ROW EXECUTE FUNCTION prevent_ledger_mutation();
CREATE TRIGGER trg_immutable_transactions BEFORE UPDATE OR DELETE ON ledger_transactions
  FOR EACH ROW EXECUTE FUNCTION prevent_ledger_mutation();

CREATE FUNCTION update_account_cached_balance() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE ledger_accounts SET cached_balance = cached_balance + NEW.amount, updated_at = NOW()
  WHERE id = NEW.account_id;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_sync_cached_balance AFTER INSERT ON ledger_entries
  FOR EACH ROW EXECUTE FUNCTION update_account_cached_balance();

INSERT INTO ledger_accounts (id, type, apy_rate) VALUES
  ('00000000-0000-0000-0000-000000000001', 'system_yield_pool', 0),
  ('00000000-0000-0000-0000-000000000002', 'system_tango_clearing', 0),
  ('00000000-0000-0000-0000-000000000003', 'system_stripe_clearing', 0),
  ('00000000-0000-0000-0000-000000000004', 'system_gift_escrow', 0);

-- PLACEHOLDER UTIDs carried over from the page mock-up. Replace with the UTIDs
-- in your own Tango catalog (GET /catalogs) before taking real orders.
CREATE TABLE brands (
  utid TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  tag TEXT NOT NULL DEFAULT '',
  accent TEXT NOT NULL DEFAULT 'from-slate-700 to-slate-900',
  active BOOLEAN NOT NULL DEFAULT TRUE
);
INSERT INTO brands (utid, name, tag, accent) VALUES
  ('U654123', 'Starbucks', 'Coffee & Dining', 'from-emerald-600 to-teal-900'),
  ('U881204', 'Amazon.com', 'Everyday & Tech', 'from-amber-500 to-orange-800'),
  ('U310945', 'The Home Depot', 'Home Projects', 'from-orange-600 to-red-900'),
  ('U449812', 'Target', 'Essentials', 'from-rose-600 to-red-950'),
  ('U772310', 'Uber Eats', 'Delivery', 'from-slate-700 to-slate-900');

-- How a wallet is split between brands. Wallet balance minus the sum of
-- earmarks is earned yield that has not been assigned to a brand yet.
CREATE TABLE earmarks (
  account_id UUID NOT NULL REFERENCES ledger_accounts(id),
  utid TEXT NOT NULL REFERENCES brands(utid) ON UPDATE CASCADE,
  balance NUMERIC(18, 2) NOT NULL DEFAULT 0 CHECK (balance >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (account_id, utid)
);

CREATE TABLE gift_transfers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  kind TEXT NOT NULL CHECK (kind IN ('redemption', 'gift')),
  sender_account_id UUID NOT NULL REFERENCES ledger_accounts(id),
  recipient_contact TEXT NOT NULL,
  delivery_channel TEXT CHECK (delivery_channel IN ('email', 'sms', 'link')),
  gift_wrap_theme TEXT NOT NULL DEFAULT 'gold',
  gift_message TEXT,
  amount_usd NUMERIC(18, 2) NOT NULL CHECK (amount_usd > 0),
  tango_utid TEXT NOT NULL REFERENCES brands(utid) ON UPDATE CASCADE,
  tango_reference_order_id TEXT UNIQUE,
  tango_credentials JSONB NOT NULL DEFAULT '{}'::jsonb,
  status TEXT NOT NULL CHECK (status IN ('pending_claim', 'processing', 'minted_tango', 'failed', 'cancelled')),
  failure_reason TEXT,
  attempts INTEGER NOT NULL DEFAULT 0,
  claim_token TEXT UNIQUE NOT NULL DEFAULT replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  idempotency_key TEXT NOT NULL,
  processing_since TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  -- Scoped per wallet: one user must never be able to replay another user's key.
  UNIQUE (sender_account_id, idempotency_key)
);
CREATE INDEX idx_transfers_processing ON gift_transfers(processing_since) WHERE status = 'processing';

CREATE TABLE physical_cards (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  account_id UUID NOT NULL REFERENCES ledger_accounts(id),
  provider_card_id TEXT UNIQUE NOT NULL,
  last4 CHAR(4) NOT NULL,
  activation_code_hash TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'mailed_locked' CHECK (status IN ('mailed_locked', 'active', 'frozen', 'replaced')),
  activated_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Every new user gets a wallet.
CREATE FUNCTION create_wallet_for_new_user() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO ledger_accounts (user_id, type) VALUES (NEW.id, 'user_yield_wallet');
  RETURN NEW;
END $$;
CREATE TRIGGER trg_create_wallet AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION create_wallet_for_new_user();
INSERT INTO ledger_accounts (user_id, type) SELECT id, 'user_yield_wallet' FROM auth.users;
